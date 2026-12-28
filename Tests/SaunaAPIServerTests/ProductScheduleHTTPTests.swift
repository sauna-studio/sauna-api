import Foundation
import HTTPTypes
import HummingbirdTesting
import NIOCore
import PostgresNIO
import SaunaAPIIdentity
import Testing

private struct Hours: Decodable, Equatable { let opensMinute, closesMinute: Int }
private struct Rule: Decodable, Equatable { var slotMinutes, checkInMinute, checkOutMinute: Int? }
private struct Schedule: Decodable {
    struct Day: Decodable { let day: String; let opensMinute, closesMinute: Int }
    let kind: String
    let revision: Int
    let today: String
    let rule: Rule?
    let openDays: [Day]
    var listed: [String] { openDays.map { "\($0.day) \($0.opensMinute)-\($0.closesMinute)" } }
}
private struct Result: Decodable, Equatable { let revision: Int; let remainingAllocations: Int? }
private struct Changes: Decodable {
    struct Change: Decodable {
        struct RuleChange: Decodable { let previous: Rule?; let current: Rule }
        struct Day: Decodable { let day: String; let previous, current: Hours? }
        let revision: Int
        let recordedAt: String
        let rule: RuleChange?
        let days: [Day]
    }
    let changes: [Change]
    let next: Int?
}

private func open(_ day: String, _ opens: Int = 540, _ closes: Int = 1080) -> String {
    #"{"day":"\#(day)","status":"open","opensMinute":\#(opens),"closesMinute":\#(closes)}"#
}
private func closed(_ day: String) -> String { #"{"day":"\#(day)","status":"closed"}"# }
private func body(_ revision: Int = 0, rule: String? = nil, days: [String]? = nil) -> String {
    let parts = [#""expectedRevision":\#(revision)"#, rule.map { #""rule":\#($0)"# }, days.map { #""days":[\#($0.joined(separator: ","))]"# }]
    return "{" + parts.compactMap { $0 }.joined(separator: ",") + "}"
}

private extension CartFixture {
    func base(_ product: UUID? = nil) -> String { "/staff/facilities/\(facility)/products/\(product ?? shared)/schedule" }
    func change(_ client: any TestClientProtocol, _ payload: String?, product: UUID? = nil, as grant: SessionGrant? = nil,
                path: String? = nil, headers: HTTPFields? = nil) async throws -> TestResponse {
        try await client.execute(uri: path ?? base(product) + "-changes", method: .post,
                                 headers: headers ?? base.headers(grant ?? base.manager), body: payload.map { ByteBuffer(string: $0) })
    }
    func get(_ client: any TestClientProtocol, _ suffix: String = "?from=2100-01-01&through=2100-01-31", product: UUID? = nil,
             as grant: SessionGrant? = nil) async throws -> TestResponse {
        try await client.execute(uri: base(product) + suffix, method: .get, headers: base.headers(grant ?? base.staff))
    }
    func recorded() async throws -> [Int64] {
        try await numbers("SELECT count(*) FROM public.product_schedule_changes WHERE facility_id=\(facility)")
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
struct ProductScheduleHTTPTests {
    @Test func aChangeAppliesTogetherAndIsRecorded() async throws {
        try await withCart { f, client in
            let start: Schedule = try f.decode(await f.get(client))
            #expect(start.kind == "shared_sauna" && start.revision == 0 && start.rule == Rule(slotMinutes: 60))
            #expect(start.listed == (1...4).map { "2100-01-0\($0) 540-1080" })

            let days = [closed("2100-01-02"), open("2100-01-03", 600, 1440), open("2100-01-04"), open("2100-01-05", 0, 1440), closed("2100-01-06")]
            let first: Result = try f.decode(await f.change(client, body(rule: #"{"slotMinutes":120}"#, days: days)))
            #expect(first == Result(revision: 1, remainingAllocations: 0))
            let current: Schedule = try f.decode(await f.get(client))
            #expect(current.revision == 1 && current.rule == Rule(slotMinutes: 120))
            #expect(current.listed == ["2100-01-01 540-1080", "2100-01-03 600-1440", "2100-01-04 540-1080", "2100-01-05 0-1440"])
            #expect(try f.decode(await f.get(client, "?from=2100-01-03&through=2100-01-04"), as: Schedule.self).openDays.count == 2)

            checkFailure(try await f.change(client, body(days: [closed("2100-01-01")])), .conflict)
            // A stale revision is refused even for values that are already current.
            checkFailure(try await f.change(client, body(days: [closed("2100-01-02")])), .conflict)
            let same: Result = try f.decode(await f.change(client, body(1, rule: #"{"slotMinutes":120}"#, days: [closed("2100-01-02")])))
            #expect(same == Result(revision: 1, remainingAllocations: nil))
            let second: Result = try f.decode(await f.change(client, body(1, days: [open("2100-01-02", 1, 2)])))
            #expect(second.revision == 2)

            let newest: Changes = try f.decode(await f.get(client, "-changes?limit=1"))
            #expect(newest.next == 2 && newest.changes.map(\.revision) == [2] && newest.changes[0].rule == nil)
            #expect(newest.changes[0].days.map(\.previous) == [nil] && newest.changes[0].days.map(\.current) == [Hours(opensMinute: 1, closesMinute: 2)])
            let older: Changes = try f.decode(await f.get(client, "-changes?limit=1&before=2"))
            let entry = try #require(older.changes.first)
            #expect(older.next == nil && entry.revision == 1 && entry.recordedAt.utf8.count == 27)
            #expect(entry.rule?.previous == Rule(slotMinutes: 60) && entry.rule?.current == Rule(slotMinutes: 120))
            // Days that kept their value are left out.
            #expect(entry.days.map(\.day) == ["2100-01-02", "2100-01-03", "2100-01-05"])
            #expect(entry.days.map(\.previous) == [Hours(opensMinute: 540, closesMinute: 1080), Hours(opensMinute: 540, closesMinute: 1080), nil])
            #expect(entry.days.map(\.current) == [nil, Hours(opensMinute: 600, closesMinute: 1440), Hours(opensMinute: 0, closesMinute: 1440)])
            #expect(try await f.numbers("SELECT count(*) FROM public.product_schedule_changes WHERE facility_id=\(f.facility) AND user_id=\(f.base.managerID)") == [2])
            // The other product keeps its own revision and days.
            let stay: Schedule = try f.decode(await f.get(client, product: f.stay))
            #expect(stay.revision == 0 && stay.openDays.count == 4 && stay.rule == Rule(checkInMinute: 900, checkOutMinute: 600))
        }
    }

    @Test func aFirstRuleAndAWholeYearCanBeSetAtOnce() async throws {
        try await withCart { f, client in
            let tent = UUID(), bare = UUID()
            try await f.execute("""
                INSERT INTO public.products(facility_id,id,kind,name,published,currency,unit_price_minor)
                VALUES (\(f.facility),\(tent),'day_tent','Synthetic day tent',true,'JPY',100),(\(f.facility),\(bare),'day_tent','Synthetic bare',true,'JPY',100)
                """)
            try await f.execute("""
                INSERT INTO public.product_offerings(facility_id,product_id,kind,capacity,minimum_duration_minutes,maximum_duration_minutes,minimum_nights,maximum_nights)
                VALUES (\(f.facility),\(tent),'day_tent',2,60,600,0,0)
                """)
            #expect(try f.decode(await f.get(client, product: tent), as: Schedule.self).rule == nil)
            // Closing a day that was never open needs no rule and changes nothing.
            #expect(try f.decode(await f.change(client, body(days: [closed("2100-01-01")]), product: tent), as: Result.self) == Result(revision: 0, remainingAllocations: nil))
            checkFailure(try await f.change(client, body(days: [open("2100-01-01")]), product: tent), .badRequest)
            checkFailure(try await f.change(client, body(rule: "{}"), product: bare), .badRequest)

            let calendar = Calendar(identifier: .iso8601), first = try Date("2096-01-01T00:00:00Z", strategy: .iso8601)
            let year = (0..<366).map { String(calendar.date(byAdding: .day, value: $0, to: first)!.formatted(.iso8601).prefix(10)) }
            #expect(year.contains("2096-02-29") && year.last == "2096-12-31")
            let result: Result = try f.decode(await f.change(client, body(rule: "{}", days: year.map { open($0) }), product: tent))
            #expect(result.revision == 1)
            let schedule: Schedule = try f.decode(await f.get(client, "?from=2096-01-01&through=2096-12-31", product: tent))
            #expect(schedule.openDays.map(\.day) == year && schedule.rule == Rule())
            let page: Changes = try f.decode(await f.get(client, "-changes", product: tent))
            #expect(page.changes.count == 1 && page.changes[0].days.count == 366)
            #expect(page.changes[0].rule?.previous == nil && page.changes[0].rule?.current == Rule())
            for range in ["?from=2096-01-01&through=2097-01-01", "?from=2096-01-02&through=2096-01-01"] {
                checkFailure(try await f.get(client, range, product: tent), .badRequest)
            }
        }
    }

    @Test(arguments: [true, false], [body(days: [closed("2100-01-02")]), body(rule: #"{"slotMinutes":120}"#)])
    func aHoldAndAChangeFollowTheirOrder(holdFirst: Bool, payload: String) async throws {
        try await withCart(holdLifetime: 300, setup: .ahc(.http)) { f, client in
            let quote = try await f.create(client)
            let hold: @Sendable () async throws -> HTTPResponse.Status = { try await f.hold(client, quote: quote) }
            let change: @Sendable () async throws -> HTTPResponse.Status = {
                let response = try await f.change(client, payload)
                #expect(try f.decode(response, as: Result.self).remainingAllocations == (holdFirst ? 1 : 0))
                return response.status
            }
            let results = try await f.queueBehindProduct(holdFirst ? [hold, change] : [change, hold])
            #expect(results == (holdFirst ? [.ok, .ok] : [.ok, .notFound]))
            #expect(try await f.numbers("SELECT count(*) FROM public.inventory_claims WHERE facility_id=\(f.facility)") == [holdFirst ? 5 : 0])
        }
    }

    @Test func bookingsSurviveAndAreCountedOnce() async throws {
        let gateway = CheckoutStub()
        try await withCart(holdLifetime: 300, checkoutGateway: gateway) { f, client in
            let held = try await f.hold(client)
            // Three seats of one hold count as one. The next day has none.
            #expect(try f.decode(await f.change(client, body(days: [open("2100-01-03", 0, 60)])), as: Result.self).remainingAllocations == 0)
            #expect(try f.decode(await f.change(client, body(1, days: [closed("2100-01-02")])), as: Result.self).remainingAllocations == 1)
            #expect(try f.decode(await f.change(client, body(2, rule: #"{"slotMinutes":30}"#)), as: Result.self).remainingAllocations == 1)
            // The middle and last day of the stay belong to it. The day after does not.
            for (revision, day, count) in [(0, "2100-01-02", 1), (1, "2100-01-03", 1), (2, "2100-01-04", 0)] {
                #expect(try f.decode(await f.change(client, body(revision, days: [closed(day)]), product: f.stay), as: Result.self).remainingAllocations == count)
            }
            let booking = try decodeReservation(await f.reserve(client, held.holdID))
            #expect(try await f.checkout(client, booking).status == .ok)
            #expect(try await f.numbers("SELECT count(*) FROM public.inventory_claims WHERE facility_id=\(f.facility) AND released_at IS NULL") == [5])
            // A booking keeps its place after the time limit of its hold.
            try await f.execute("UPDATE public.inventory_holds SET created_at=clock_timestamp()-interval '2 hours',expires_at=clock_timestamp()-interval '1 hour' WHERE facility_id=\(f.facility)")
            #expect(try f.decode(await f.change(client, body(3, rule: #"{"slotMinutes":60}"#)), as: Result.self).remainingAllocations == 1)
        }
    }

    @Test func aMidnightCheckOutCountsAndAnExpiredHoldDoesNot() async throws {
        try await withCart(holdLifetime: 300) { f, client in
            let days = (1...4).map { open("2100-01-0\($0)", 0, 1440) }
            _ = try f.decode(await f.change(client, body(rule: #"{"checkInMinute":900,"checkOutMinute":0}"#, days: days), product: f.stay), as: Result.self)
            let stay = #"{"productID":"\#(f.stay)","startsAt":"2100-01-01T06:00:00Z","endsAt":"2100-01-02T15:00:00Z","tents":1}"#
            let quote = try await f.create(client, payload: #"{"people":1,"items":[\#(stay)]}"#)
            #expect(try await f.hold(client, quote: quote) == .ok)
            #expect(try f.decode(await f.change(client, body(1, days: [closed("2100-01-04")]), product: f.stay), as: Result.self).remainingAllocations == 0)
            #expect(try f.decode(await f.change(client, body(2, days: [closed("2100-01-03")]), product: f.stay), as: Result.self).remainingAllocations == 1)
            try await f.execute("UPDATE public.inventory_holds SET created_at=clock_timestamp()-interval '2 hours',expires_at=clock_timestamp()-interval '1 hour' WHERE facility_id=\(f.facility)")
            #expect(try f.decode(await f.change(client, body(3, days: [closed("2100-01-02")]), product: f.stay), as: Result.self).remainingAllocations == 0)
        }
    }

    @Test func staffAllocationsCountUntilTheyEndOrExpire() async throws {
        try await withCart { f, client in
            // Two current ones, one that ended and one that was released.
            try await f.execute("""
                INSERT INTO public.inventory_claims(facility_id,product_id,product_kind,resource_id,resource_capacity,starts_at,ends_at,seat_slots,created_at,released_at)
                SELECT \(f.facility),\(f.shared),'shared_sauna',r.id,r.capacity,v.starts_at,v.starts_at+interval '1 hour',int4range(v.seat,v.seat+1),'2020-01-01 00:00Z',v.released_at
                FROM public.inventory_resources r CROSS JOIN (VALUES (0,'2100-01-02 00:00Z'::timestamptz,NULL::timestamptz),(1,'2100-01-02 00:00Z',NULL),
                    (2,'2020-01-01 00:00Z',NULL),(3,'2100-01-02 00:00Z','2020-01-02 00:00Z')) AS v(seat,starts_at,released_at)
                WHERE r.facility_id=\(f.facility) AND r.kind='sauna'
                """)
            #expect(try f.decode(await f.change(client, body(rule: #"{"slotMinutes":30}"#)), as: Result.self).remainingAllocations == 2)
            #expect(try f.decode(await f.change(client, body(1, days: [closed("2100-01-02")])), as: Result.self).remainingAllocations == 2)
            try await f.execute("""
                INSERT INTO public.inventory_hold_expirations(facility_id,claim_id,expires_at)
                SELECT facility_id,id,clock_timestamp()-interval '1 hour' FROM public.inventory_claims
                WHERE facility_id=\(f.facility) AND released_at IS NULL AND lower(seat_slots)=0
                """)
            #expect(try f.decode(await f.change(client, body(2, rule: #"{"slotMinutes":60}"#)), as: Result.self).remainingAllocations == 1)
        }
    }

    @Test(arguments: ["session", "role"])
    func accessLostDuringTheChangeUndoesAllOfIt(change: String) async throws {
        try await withCart { f, client in
            // Waits at the rule, after the history was written.
            let payload = body(rule: #"{"slotMinutes":30}"#, days: [closed("2100-01-01"), open("2100-01-05")])
            let results = try await f.queueBehindProduct([{ try await f.change(client, payload).status }], row: .salesRule) {
                try await f.execute(change == "session"
                    ? "UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE user_id=\(f.base.managerID)"
                    : "UPDATE public.facility_memberships SET role='staff' WHERE facility_id=\(f.facility) AND user_id=\(f.base.managerID)")
            }
            #expect(results == [.notFound])
            #expect(try await f.recorded() == [0])
            let schedule: Schedule = try f.decode(await f.get(client))
            #expect(schedule.revision == 0 && schedule.rule == Rule(slotMinutes: 60) && schedule.listed == (1...4).map { "2100-01-0\($0) 540-1080" })
        }
    }

    @Test func quotesFollowTheNewSlots() async throws {
        try await withCart(holdLifetime: 300) { f, client in
            let payload = #"{"people":1,"items":[\#(f.saunaItem)]}"#
            let old = try await f.create(client, payload: payload)
            _ = try f.decode(await f.change(client, body(rule: #"{"slotMinutes":120}"#)), as: Result.self)
            #expect(try await f.hold(client, quote: old) == .notFound)
            let new = try await f.create(client, payload: payload)
            #expect(old.items.map(\.units) == ["2"] && new.items.map(\.units) == ["1"])
            #expect(try await f.hold(client, quote: new) == .ok)
        }
    }

    @Test func onlyOneOfSeveralSimultaneousChangesApplies() async throws {
        try await withCart(setup: .ahc(.http)) { f, client in
            let results = try await withThrowingTaskGroup(of: HTTPResponse.Status.self) { group in
                for day in 1...4 { group.addTask { try await f.change(client, body(days: [closed("2100-01-0\(day)")])).status } }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(results.filter { $0 == .ok }.count == 1 && results.filter { $0 == .conflict }.count == 3)
            let schedule: Schedule = try f.decode(await f.get(client))
            #expect(schedule.revision == 1 && schedule.openDays.count == 3)
        }
    }

    @Test func pastDaysAreRefusedAndTodayIsNot() async throws {
        try await withCart { f, client in
            let today = try f.decode(await f.get(client), as: Schedule.self).today
            let noon = try Date(today + "T12:00:00Z", strategy: .iso8601)
            let yesterday = String(noon.addingTimeInterval(-86_400).formatted(.iso8601).prefix(10))
            checkFailure(try await f.change(client, body(days: [open("2100-01-05"), closed(yesterday)])), .badRequest)
            #expect(try await f.recorded() == [0])
            #expect(try f.decode(await f.change(client, body(days: [open(today, 0, 1440)])), as: Result.self).revision == 1)
        }
    }

    @Test func otherRolesAndFacilitiesAreRefusedAlike() async throws {
        try await withCart { f, client in
            let payload = body(days: [closed("2100-01-01")])
            checkFailure(try await f.change(client, payload, as: f.base.staff), .notFound)
            checkFailure(try await f.change(client, payload, as: f.base.owner), .notFound)
            for suffix in ["?from=2100-01-01&through=2100-01-01", "-changes"] { checkFailure(try await f.get(client, suffix, as: f.base.owner), .notFound) }
            for product in [f.base.onlyB, UUID()] {
                checkFailure(try await f.change(client, payload, product: product), .notFound)
                checkFailure(try await f.get(client, product: product), .notFound)
                checkFailure(try await f.get(client, "-changes", product: product), .notFound)
            }
            var headers = f.base.headers(f.base.manager)
            headers[HTTPField.Name("X-Sauna-CSRF")!] = nil
            checkFailure(try await f.change(client, payload, headers: headers), .unauthorized)
            headers[HTTPField.Name("X-Sauna-CSRF")!] = String(repeating: "A", count: 43)
            checkFailure(try await f.change(client, payload, headers: headers), .unauthorized)
            checkFailure(try await f.change(client, payload, headers: f.headers), .forbidden)
            #expect(try await f.recorded() == [0])
            #expect(try f.decode(await f.get(client), as: Schedule.self).openDays.count == 4)
        }
    }

    @Test func malformedRequestsChangeNothing() async throws {
        try await withCart { f, client in
            let day = closed("2100-01-01")
            let days = ["2100-1-01", "2100-02-29", "2099-02-29", "2100-13-01", "2100-00-01", "2100-01-00", "2101-01-01", "1999-12-31", "2100-01-01T00", ""].map { [closed($0)] }
                + [[day, day], [day, open("2100-01-01")], [], [open("2100-01-01", 60, 60)], [open("2100-01-01", 61, 60)], [open("2100-01-01", 0, 1441)],
                   Array(repeating: day, count: 367),
                   [#"{"day":"2100-01-01"}"#], [#"{"day":"2100-01-01","status":"open"}"#], [#"{"day":"2100-01-01","status":"open","opensMinute":60}"#],
                   [#"{"day":"2100-01-01","status":"closed","opensMinute":60,"closesMinute":120}"#], [#"{"day":"2100-01-01","status":"closed","opensMinute":null}"#],
                   [#"{"day":"2100-01-01","status":"maybe"}"#], [#"{"day":"2100-01-01","status":"closed","st\u0061tus":"closed"}"#],
                   [#"{"day":"2100-01-01","status":"open","opensMinute":60.0,"closesMinute":120}"#], [#"{"day":"2100-01-01","status":"open","opensMinute":-1,"closesMinute":120}"#]]
            let rules = ["{}", #"{"slotMinutes":0}"#, #"{"slotMinutes":1441}"#, #"{"slotMinutes":60.0}"#, #"{"slotMinutes":"60"}"#, #"{"slotMinutes":null}"#,
                         #"{"slotMinutes":60,"checkInMinute":0}"#, #"{"checkInMinute":0,"checkOutMinute":0}"#, #"{"slotMinutes":30,"kind":"day_tent"}"#, "null", "[]"]
            for payload in days.map({ body(days: $0) }) + rules.map({ body(rule: $0) }) + [
                body(), "{}", "[]", #"{"days":[\#(day)]}"#, #"{"expectedRevision":-1,"days":[\#(day)]}"#, #"{"expectedRevision":0.0,"days":[\#(day)]}"#,
                #"{"expectedRevision":2147483647,"days":[\#(day)]}"#, #"{"expectedRevision":0,"days":null}"#, #"{"expectedRevision":0,"days":[\#(day)],"force":true}"#,
                #"{"expectedRevision":0,"expectedRevision":0,"days":[\#(day)]}"#] {
                let status = try await f.change(client, payload).status
                #expect(status == .badRequest, "\(payload.prefix(120))")
            }
            checkFailure(try await f.change(client, body(rule: #"{"slotMinutes":60}"#), product: f.stay), .badRequest)
            checkFailure(try await f.change(client, body(rule: #"{"checkInMinute":900}"#), product: f.stay), .badRequest)
            checkFailure(try await f.change(client, nil), .badRequest)
            checkFailure(try await f.change(client, body(days: [day]), path: f.base() + "-changes?force=true"), .badRequest)
            var keyed = f.base.headers(f.base.manager)
            keyed[HTTPField.Name("Idempotency-Key")!] = UUID().uuidString
            checkFailure(try await f.change(client, body(days: [day]), headers: keyed), .badRequest)
            for suffix in ["", "?from=2100-01-01", "?from=2100-01-01&through=x", "?from=2100-01-01&through=2100-01-02&x=1", "-changes?limit=0", "-changes?limit=11",
                           "-changes?before=0", "-changes?limit=1&limit=1"] {
                let status = try await f.get(client, suffix).status
                #expect(status == .badRequest, "\(suffix)")
            }
            #expect(try await f.recorded() == [0])
        }
    }

    @Test(arguments: ["session", "role"], ["change", "same", "conflict"])
    func accessLostWhileWaitingIsRefusedForEveryRequest(change: String, kind: String) async throws {
        try await withCart { f, client in
            // Current values and a stale revision must not reveal the state either.
            let payload = body(kind == "conflict" ? 7 : 0, days: [kind == "same" ? open("2100-01-01") : closed("2100-01-01")])
            let results = try await f.queueBehindProduct([{ try await f.change(client, payload).status }]) {
                try await f.execute(change == "session"
                    ? "UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE user_id=\(f.base.managerID)"
                    : "UPDATE public.facility_memberships SET role='staff' WHERE facility_id=\(f.facility) AND user_id=\(f.base.managerID)")
            }
            #expect(results == [.notFound])
            #expect(try await f.recorded() == [0])
        }
    }
}
