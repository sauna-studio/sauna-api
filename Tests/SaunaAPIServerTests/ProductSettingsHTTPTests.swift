import Foundation
import HTTPTypes
import HummingbirdTesting
import Logging
import NIOCore
import PostgresNIO
import Testing
@testable import SaunaAPIDatabase
@testable import SaunaAPIIdentity

private struct Limits: Decodable, Equatable {
    var capacity = 6, minimumDurationMinutes = 60, maximumDurationMinutes = 240, minimumNights = 0, maximumNights = 0
    var json: String {
        #"{"capacity":\#(capacity),"minimumDurationMinutes":\#(minimumDurationMinutes),"maximumDurationMinutes":\#(maximumDurationMinutes),"minimumNights":\#(minimumNights),"maximumNights":\#(maximumNights)}"#
    }
}
private struct Settings: Decodable, Equatable {
    struct Sale: Decodable, Equatable { let unitPriceMinor: String; let priceRevision, scheduleRevision: Int }
    let kind: String
    let revision: Int
    let matchesHistory: Bool?
    let name: String
    let published: Bool
    let conditions: Limits?
    let currency: String
    let sale: Sale
}
private struct Changes: Decodable {
    struct Values: Decodable, Equatable { let name: String; let published: Bool; let conditions: Limits? }
    struct Change: Decodable { let revision: Int; let recordedAt: String; let previous, current: Values; let followsPrevious: Bool }
    let changes: [Change]
    let next: Int?
}

private func body(_ revision: Int = 0, name: String? = nil, conditions: Limits? = nil, published: Bool? = nil, sale: String? = nil, extra: String = "") -> String {
    let sale = sale ?? (published == true ? #"{"unitPriceMinor":"200","priceRevision":0,"scheduleRevision":0}"# : nil)
    let parts = [#""expectedRevision":\#(revision)"#, name.map { #""name":"\#($0)""# }, conditions.map { #""conditions":\#($0.json)"# },
                 published.map { #""published":\#($0)"# }, sale.map { #""expectedSale":\#($0)"# }]
    return "{" + parts.compactMap { $0 }.joined(separator: ",") + extra + "}"
}

private extension CartFixture {
    func path(_ product: UUID? = nil) -> String { "/staff/facilities/\(facility)/products/\(product ?? shared)/settings" }
    func change(_ client: any TestClientProtocol, _ payload: String?, product: UUID? = nil, as grant: SessionGrant? = nil,
                path: String? = nil, headers: HTTPFields? = nil) async throws -> TestResponse {
        try await client.execute(uri: path ?? self.path(product) + "-changes", method: .post,
                                 headers: headers ?? base.headers(grant ?? base.manager), body: payload.map { ByteBuffer(string: $0) })
    }
    func get(_ client: any TestClientProtocol, _ suffix: String = "", product: UUID? = nil, as grant: SessionGrant? = nil) async throws -> TestResponse {
        try await client.execute(uri: path(product) + suffix, method: .get, headers: base.headers(grant ?? base.staff))
    }
    func recorded() async throws -> [Int64] {
        try await numbers("SELECT count(*) FROM public.product_settings_changes WHERE facility_id=\(facility)")
    }
    func product(kind: String, published: Bool = false) async throws -> UUID {
        let id = UUID()
        try await execute("INSERT INTO public.products(facility_id,id,kind,name,published,currency,unit_price_minor) VALUES (\(facility),\(id),\(kind),'Synthetic bare',\(published),'JPY',200)")
        return id
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
struct ProductSettingsHTTPTests {
    @Test func changesApplyTogetherAndAreRecorded() async throws {
        try await withCart { f, client in
            let start: Settings = try f.decode(await f.get(client))
            #expect(start == Settings(kind: "shared_sauna", revision: 0, matchesHistory: nil, name: "Synthetic shared sauna", published: true, conditions: Limits(),
                                      currency: "JPY", sale: .init(unitPriceMinor: "200", priceRevision: 0, scheduleRevision: 0)))
            let wider = Limits(capacity: 9, maximumDurationMinutes: 300)
            let first: Settings = try f.decode(await f.change(client, body(name: " 川辺 ", conditions: wider, published: false)))
            #expect(first.revision == 1 && first.matchesHistory == true && first.name == "川辺" && !first.published && first.conditions == wider)
            // Values that are not named stay.
            let second: Settings = try f.decode(await f.change(client, body(1, published: true)))
            #expect(second.revision == 2 && second.name == "川辺" && second.published && second.conditions == wider)

            checkFailure(try await f.change(client, body(1, name: "川辺")), .conflict)
            let same: Settings = try f.decode(await f.change(client, body(2, name: "川辺", conditions: wider, published: true)))
            #expect(same == second)

            let newest: Changes = try f.decode(await f.get(client, "-changes?limit=1"))
            #expect(newest.next == 2 && newest.changes.map(\.revision) == [2])
            let older: Changes = try f.decode(await f.get(client, "-changes?limit=1&before=2"))
            let entry = try #require(older.changes.first)
            #expect(older.next == nil && entry.recordedAt.utf8.count == 27 && entry.followsPrevious)
            #expect(entry.previous == .init(name: "Synthetic shared sauna", published: true, conditions: Limits()))
            #expect(entry.current == .init(name: "川辺", published: false, conditions: wider))
            #expect(try await f.numbers("SELECT count(*) FROM public.product_settings_changes WHERE facility_id=\(f.facility) AND user_id=\(f.base.managerID)") == [2])
        }
    }

    @Test func publishingNeedsConditionsAndThePriceAndScheduleThatWereSeen() async throws {
        try await withCart { f, client in
            let bare = try await f.product(kind: "day_tent")
            checkFailure(try await f.change(client, body(published: true), product: bare), .badRequest)
            checkFailure(try await f.change(client, body(conditions: Limits(), published: true, sale: "null"), product: bare), .badRequest)
            checkFailure(try await f.change(client, #"{"expectedRevision":0,"published":true}"#, product: bare), .badRequest)
            for sale in [#"{"unitPriceMinor":"201","priceRevision":0,"scheduleRevision":0}"#, #"{"unitPriceMinor":"200","priceRevision":1,"scheduleRevision":0}"#,
                         #"{"unitPriceMinor":"200","priceRevision":0,"scheduleRevision":1}"#] {
                checkFailure(try await f.change(client, body(conditions: Limits(), published: true, sale: sale), product: bare), .conflict)
            }
            #expect(try await f.recorded() == [0])
            let published: Settings = try f.decode(await f.change(client, body(conditions: Limits(), published: true), product: bare))
            #expect(published.published && published.conditions == Limits())
            let page: Changes = try f.decode(await f.get(client, "-changes", product: bare))
            #expect(page.changes.map(\.previous) == [.init(name: "Synthetic bare", published: false, conditions: nil)])
        }
    }

    @Test func aStrayPublicationMarkNeverPublishesByItself() async throws {
        try await withCart { f, client in
            let marked = try await f.product(kind: "day_tent", published: true)
            checkFailure(try await f.change(client, body(conditions: Limits()), product: marked), .badRequest)
            // Its name can still be corrected.
            let renamed: Settings = try f.decode(await f.change(client, body(name: "Renamed"), product: marked))
            #expect(renamed.published && renamed.conditions == nil)
            let draft: Settings = try f.decode(await f.change(client, body(1, conditions: Limits(), published: false), product: marked))
            #expect(!draft.published && draft.conditions == Limits())
        }
    }

    @Test func bookingsSurviveAndNewOnesFollowTheSettings() async throws {
        let gateway = CheckoutStub()
        try await withCart(holdLifetime: 300, checkoutGateway: gateway) { f, client in
            let other = try await f.customer(for: f.base.staff.session.subject.userID)
            let small = #"{"people":1,"items":[\#(f.saunaItem)]}"#
            let quote = try await f.create(client, as: other, payload: small)
            let held = try await f.hold(client)
            _ = try f.decode(await f.change(client, body(name: "New name", conditions: Limits(capacity: 1), published: false)), as: Settings.self)
            var headers = customerHeaders(other)
            checkFailure(try await client.execute(uri: f.path + "/\(quote.quoteID)", method: .get, headers: headers), .notFound)
            headers[HTTPField.Name("Idempotency-Key")!] = UUID().uuidString
            let hold: @Sendable (HTTPFields) async throws -> HTTPResponse.Status = { headers in
                try await client.execute(uri: "/facilities/\(f.facility)/inventory-holds", method: .post, headers: headers,
                                         body: .init(string: #"{"quoteID":"\#(quote.quoteID)"}"#)).status
            }
            #expect(try await hold(headers) == .notFound)

            // The hold from before continues, and the reservation takes the name of its creation.
            let booking = try decodeReservation(await f.reserve(client, held.holdID))
            _ = try f.decode(await f.change(client, body(1, name: "Later name", conditions: Limits(), published: true)), as: Settings.self)
            #expect(try await f.checkout(client, booking).status == .ok)
            #expect(try await f.numbers("SELECT count(*) FROM public.reservation_items WHERE facility_id=\(f.facility) AND product_id=\(f.shared) AND product_name_snapshot='New name'") == [1])
            // Restored settings make an unexpired quote usable again.
            #expect(try await hold(headers) == .ok)
        }
    }

    @Test(arguments: [true, false], [body(published: false), body(conditions: Limits(capacity: 2))])
    func aHoldAndAChangeFollowTheirOrder(holdFirst: Bool, payload: String) async throws {
        try await withCart(holdLifetime: 300, setup: .ahc(.http)) { f, client in
            let quote = try await f.create(client)
            let hold: @Sendable () async throws -> HTTPResponse.Status = { try await f.hold(client, quote: quote) }
            let change: @Sendable () async throws -> HTTPResponse.Status = { try await f.change(client, payload).status }
            let results = try await f.queueBehindProduct(holdFirst ? [hold, change] : [change, hold])
            #expect(results == (holdFirst ? [.ok, .ok] : [.ok, .notFound]))
            #expect(try await f.numbers("SELECT count(*) FROM public.inventory_claims WHERE facility_id=\(f.facility)") == [holdFirst ? 5 : 0])
        }
    }

    @Test func aPriceChangeThatWaitedFirstStopsThePublication() async throws {
        try await withCart(setup: .ahc(.http)) { f, client in
            _ = try f.decode(await f.change(client, body(published: false)), as: Settings.self)
            let price: @Sendable () async throws -> HTTPResponse.Status = {
                try await client.execute(uri: "/staff/facilities/\(f.facility)/products/\(f.shared)/price", method: .put, headers: f.base.headers(f.base.manager),
                    body: .init(string: #"{"unitPriceMinor":"0","expectedUnitPriceMinor":"200","expectedRevision":0}"#)).status
            }
            let publish: @Sendable () async throws -> HTTPResponse.Status = { try await f.change(client, body(1, published: true)).status }
            #expect(try await f.queueBehindProduct([price, publish]) == [.ok, .conflict])
            #expect(try f.decode(await f.get(client), as: Settings.self).published == false)
        }
    }

    @Test func onlyOneOfSeveralSimultaneousChangesApplies() async throws {
        try await withCart(setup: .ahc(.http)) { f, client in
            let results = try await withThrowingTaskGroup(of: HTTPResponse.Status.self) { group in
                for name in ["A", "B", "C", "D"] { group.addTask { try await f.change(client, body(name: name)).status } }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(results.filter { $0 == .ok }.count == 1 && results.filter { $0 == .conflict }.count == 3)
            #expect(try await f.recorded() == [1])
        }
    }

    @Test func otherRolesAndFacilitiesAreRefusedAlike() async throws {
        try await withCart { f, client in
            let payload = body(name: "Forbidden")
            checkFailure(try await f.change(client, payload, as: f.base.staff), .notFound)
            checkFailure(try await f.change(client, payload, as: f.base.owner), .notFound)
            checkFailure(try await f.change(client, payload, as: f.base.customer), .unauthorized)
            for suffix in ["", "-changes"] {
                checkFailure(try await f.get(client, suffix, as: f.base.owner), .notFound)
                for product in [f.base.onlyB, UUID()] { checkFailure(try await f.get(client, suffix, product: product), .notFound) }
            }
            checkFailure(try await f.change(client, payload, product: f.base.onlyB), .notFound)
            // Both facilities have a product with this ID.
            _ = try f.decode(await f.change(client, body(name: "Changed A"), product: f.base.product), as: Settings.self)
            var names: [String] = []
            for try await name in try await f.base.pool.query("SELECT name FROM public.products WHERE id=\(f.base.product) ORDER BY name").decode(String.self) { names.append(name) }
            #expect(names == ["Changed A", "Synthetic B"])

            var headers = f.base.headers(f.base.manager)
            headers[HTTPField.Name("X-Sauna-CSRF")!] = nil
            checkFailure(try await f.change(client, payload, headers: headers), .unauthorized)
            headers[HTTPField.Name("X-Sauna-CSRF")!] = String(repeating: "A", count: 43)
            checkFailure(try await f.change(client, payload, headers: headers), .unauthorized)
            checkFailure(try await f.change(client, payload, headers: f.headers), .forbidden)
            #expect(try await f.recorded() == [1])
        }
    }

    @Test func theUnversionedOperationsAreGone() async throws {
        try await withCart { f, client in
            let product = "/staff/facilities/\(f.facility)/products/\(f.shared)"
            for (path, method, payload) in [(product, HTTPRequest.Method.patch, #"{"name":"Unrecorded"}"#), (product + "/offering", .put, #"{"kind":"shared_sauna","published":false}"#)] {
                let response = try await client.execute(uri: path, method: method, headers: f.base.headers(f.base.manager), body: .init(string: payload))
                #expect([404, 405].contains(response.status.code))
            }
            let settings: Settings = try f.decode(await f.get(client))
            #expect(settings.name == "Synthetic shared sauna" && settings.published)
        }
    }

    @Test func malformedRequestsChangeNothing() async throws {
        try await withCart { f, client in
            let limits = Limits().json
            let names = ["", " ", #"a\nb"#, #"\u202eabc"#, #"\ufeff"#, String(repeating: "a", count: 201)].map { body(name: $0) }
            let conditions = [Limits(capacity: 0), Limits(minimumDurationMinutes: 0), Limits(minimumDurationMinutes: 300), Limits(minimumNights: 1, maximumNights: 1),
                              Limits(capacity: 2_147_483_648)].map { body(conditions: $0) }
                + [limits.replacing(#""capacity":6"#, with: #""capacity":6.0"#), limits.replacing(#""capacity":6"#, with: #""capacity":"6""#), limits.replacing(#""capacity":6"#, with: #""capacity":null"#), limits.dropLast() + #","kind":"day_tent"}"#,
                   limits.dropLast() + #","capacity":7}"#, #"{"capacity":6}"#, "null", "[]"].map { #"{"expectedRevision":0,"conditions":\#($0)}"# }
            for payload in names + conditions + [body(), "{}", "[]", body(-1, name: "a"), body(2_147_483_647, name: "a"), #"{"name":"a"}"#, #"{"expectedRevision":0,"name":null}"#,
                #"{"expectedRevision":0,"name":7}"#, #"{"expectedRevision":0,"published":1}"#, #"{"expectedRevision":0,"published":null}"#, #"{"expectedRevision":0.0,"published":false}"#,
                body(name: "a", extra: #","name":"b""#), body(name: "a", extra: #","na\u006de":"b""#), body(name: "a", extra: #","kind":"day_tent""#),
                body(published: false, sale: #"{"unitPriceMinor":"200","priceRevision":0,"scheduleRevision":0}"#), body(name: "a", sale: #"{"unitPriceMinor":"200","priceRevision":0,"scheduleRevision":0}"#),
                body(published: true, sale: #"{"unitPriceMinor":"200","priceRevision":0}"#), body(published: true, sale: #"{"unitPriceMinor":"0200","priceRevision":0,"scheduleRevision":0}"#)] {
                let status = try await f.change(client, payload).status
                #expect(status == .badRequest, "\(payload.prefix(160))")
            }
            checkFailure(try await f.change(client, body(conditions: Limits()), product: f.stay), .badRequest)
            checkFailure(try await f.change(client, nil), .badRequest)
            checkFailure(try await f.change(client, body(name: "a"), path: f.path() + "-changes?force=true"), .badRequest)
            var keyed = f.base.headers(f.base.manager)
            keyed[HTTPField.Name("Idempotency-Key")!] = UUID().uuidString
            checkFailure(try await f.change(client, body(name: "a"), headers: keyed), .badRequest)
            for suffix in ["?x=1", "-changes?limit=0", "-changes?limit=101", "-changes?before=0", "-changes?limit=1&limit=1"] {
                checkFailure(try await f.get(client, suffix), .badRequest)
            }
            #expect(try await f.recorded() == [0])
        }
    }

    @Test func unrecordedChangesAreMarkedAndDecomposedNamesAreRepaired() async throws {
        try await withCart { f, client in
            _ = try f.decode(await f.change(client, body(name: "One")), as: Settings.self)
            try await f.execute("UPDATE public.products SET name=\("Cafe\u{301}") WHERE facility_id=\(f.facility) AND id=\(f.shared)")
            #expect(try f.decode(await f.get(client), as: Settings.self).matchesHistory == false)
            // Swift strings are equal here, but the stored text is not composed yet.
            #expect(try f.decode(await f.change(client, body(1, name: "Caf\u{e9}")), as: Settings.self).revision == 2)
            #expect(try await f.numbers("SELECT length(name) FROM public.products WHERE facility_id=\(f.facility) AND id=\(f.shared)") == [4])
            let page: Changes = try f.decode(await f.get(client, "-changes"))
            #expect(page.changes.map(\.followsPrevious) == [false, true])
        }
    }

    @Test(arguments: ["session", "role"], [body(name: "Forbidden"), body(name: "Synthetic shared sauna"), body(7, name: "Forbidden")])
    func accessLostWhileWaitingIsRefusedForEveryRequest(change: String, payload: String) async throws {
        try await withCart { f, client in
            let results = try await f.queueBehindProduct([{ try await f.change(client, payload).status }]) {
                try await f.execute(change == "session"
                    ? "UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE user_id=\(f.base.managerID)"
                    : "UPDATE public.facility_memberships SET role='staff' WHERE facility_id=\(f.facility) AND user_id=\(f.base.managerID)")
            }
            #expect(results == [.notFound])
            #expect(try await f.recorded() == [0])
        }
    }

    @Test func everyStatementRejectsAStaleSession() async throws {
        try await withCart { f, _ in
            try await f.base.pool.withConnection { connection in
                let store = InventoryStore(connection: connection, subject: f.base.manager.session.subject, token: f.base.manager.token, party: .staff)
                let digest = f.base.manager.token.digest, user = f.base.managerID
                let states: [PostgresQuery] = try [
                    "UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE token_hash=\(digest)",
                    "UPDATE public.auth_sessions SET created_at=clock_timestamp()-interval '1 hour',expires_at=clock_timestamp()-interval '1 second' WHERE token_hash=\(digest)",
                    "UPDATE public.passkey_credentials SET revoked_at=clock_timestamp() WHERE user_id=\(user)",
                    "UPDATE public.auth_sessions SET origin='http://localhost:5173' WHERE token_hash=\(digest)",
                    "UPDATE public.facility_memberships SET status='revoked' WHERE facility_id=\(f.facility) AND user_id=\(user)"
                ]
                for state in states {
                    try await f.execute(state)
                    let request = try ProductSettingsRequest(revision: 0, name: .init("Forbidden"), limits: nil, published: nil, sale: nil)
                    await #expect(throws: InventoryError.notAvailable) { try await store.settings(facilityID: f.facility, productID: f.shared) }
                    await #expect(throws: InventoryError.notAvailable) { try await store.settingsChanges(facilityID: f.facility, productID: f.shared, before: nil, limit: 1) }
                    await #expect(throws: InventoryError.notAvailable) { try await store.changeSettings(facilityID: f.facility, productID: f.shared, request) }
                    try await f.execute("UPDATE public.auth_sessions SET origin='http://localhost:5174',revoked_at=NULL,created_at=clock_timestamp(),expires_at=clock_timestamp()+interval '5 minutes' WHERE token_hash=\(digest)")
                    try await f.execute("UPDATE public.passkey_credentials SET revoked_at=NULL WHERE user_id=\(user)")
                }
            }
            #expect(try await f.recorded() == [0])
        }
    }

    /// The lock refuses first in every other test. These statements must refuse on their own as well.
    @Test func eachWriteChecksThePersonItself() async throws {
        try await withCart { f, _ in
            let user = f.base.managerID, hash = f.base.manager.token.digest, origin = "http://localhost:5174"
            let writes: [PostgresQuery] = try [
                CatalogQueries.appendSettingsChange(expectedRevision: 0, subjectID: user, name: "Direct", published: true, capacity: 6,
                    minimumDurationMinutes: 60, maximumDurationMinutes: 240, minimumNights: 0, maximumNights: 0, facilityID: f.facility,
                    productID: f.shared, sessionHash: hash, origin: origin),
                CatalogQueries.setProductConditions(capacity: 7, minimumDurationMinutes: 60, maximumDurationMinutes: 240, minimumNights: 0,
                    maximumNights: 0, facilityID: f.facility, productID: f.shared, subjectID: user, sessionHash: hash, origin: origin),
                CatalogQueries.setProductNameAndPublication(name: "Direct", published: true, facilityID: f.facility, productID: f.shared,
                    subjectID: user, sessionHash: hash, origin: origin)
            ]
            func rows() async throws -> [Int] {
                var counts: [Int] = []
                for write in writes { counts.append(try await f.base.pool.query(write).collect().count) }
                return counts
            }
            let states: [(PostgresQuery, PostgresQuery)] = try [
                ("UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE token_hash=\(hash)", "UPDATE public.auth_sessions SET revoked_at=NULL WHERE token_hash=\(hash)"),
                ("UPDATE public.passkey_credentials SET revoked_at=clock_timestamp() WHERE user_id=\(user)", "UPDATE public.passkey_credentials SET revoked_at=NULL WHERE user_id=\(user)"),
                ("UPDATE public.auth_sessions SET origin='http://localhost:5173' WHERE token_hash=\(hash)", "UPDATE public.auth_sessions SET origin='http://localhost:5174' WHERE token_hash=\(hash)"),
                ("UPDATE public.facility_memberships SET role='staff' WHERE facility_id=\(f.facility) AND user_id=\(user)", "UPDATE public.facility_memberships SET role='manager' WHERE facility_id=\(f.facility) AND user_id=\(user)"),
                ("UPDATE public.facility_memberships SET status='revoked' WHERE facility_id=\(f.facility) AND user_id=\(user)", "UPDATE public.facility_memberships SET status='active' WHERE facility_id=\(f.facility) AND user_id=\(user)")
            ]
            for (lose, restore) in states {
                try await f.execute(lose)
                #expect(try await rows() == [0, 0, 0])
                try await f.execute(restore)
            }
            #expect(try await f.recorded() == [0])
            // The same statements work with access, so the refusals above came from the person.
            #expect(try await rows() == [1, 1, 1])
        }
    }

    @Test(arguments: ["session", "role"])
    func accessLostDuringTheChangeUndoesAllOfIt(change: String) async throws {
        try await withCart { f, client in
            // Waits at the conditions, after the history was written.
            let payload = body(name: "Forbidden", conditions: Limits(capacity: 9), published: false)
            let results = try await f.queueBehindProduct([{ try await f.change(client, payload).status }], row: .conditions) {
                try await f.execute(change == "session"
                    ? "UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE user_id=\(f.base.managerID)"
                    : "UPDATE public.facility_memberships SET role='staff' WHERE facility_id=\(f.facility) AND user_id=\(f.base.managerID)")
            }
            #expect(results == [.notFound])
            #expect(try await f.recorded() == [0])
            let settings: Settings = try f.decode(await f.get(client))
            #expect(settings.revision == 0 && settings.name == "Synthetic shared sauna" && settings.published && settings.conditions == Limits())
        }
    }

    @Test func ownersMayChangeAndTentsKeepTheirNights() async throws {
        try await withCart { f, client in
            let owned = "/staff/facilities/\(f.base.facilityB)/products/\(f.base.onlyB)/settings-changes"
            let renamed: Settings = try f.decode(await f.change(client, body(name: "Owner's name", conditions: Limits()), as: f.base.owner, path: owned))
            #expect(renamed.revision == 1 && renamed.name == "Owner's name" && renamed.conditions == Limits())
            let nights = Limits(capacity: 4, minimumDurationMinutes: 720, maximumDurationMinutes: 10_080, minimumNights: 1, maximumNights: 7)
            let tent: Settings = try f.decode(await f.change(client, body(conditions: nights), product: f.stay))
            #expect(tent.kind == "overnight_tent" && tent.revision == 1 && tent.conditions == nights && tent.published)
        }
    }

    @Test func anOlderNameStaysUntouchedByOtherChanges() async throws {
        try await withCart { f, client in
            let legacy = "\u{FEFF}" + String(repeating: "a", count: 199) + " "
            try await f.execute("UPDATE public.products SET name=\(legacy) WHERE facility_id=\(f.facility) AND id=\(f.shared)")
            let hidden: Settings = try f.decode(await f.change(client, body(conditions: Limits(capacity: 5), published: false)))
            #expect(Array(hidden.name.unicodeScalars) == Array(legacy.unicodeScalars) && !hidden.published && hidden.matchesHistory == true)
        }
    }

    @Test func aChangeThatWaitsTooLongNeverCommitsLate() async throws {
        try await withCart { f, client in
            let service = InventoryService(client: f.base.pool, token: f.base.manager.token, relyingParty: .staff)
            let request = try ProductSettingsRequest(revision: 0, name: .init("Late"), limits: nil, published: false, sale: nil)
            let logger = Logger(label: "ProductSettings") { _ in SwiftLogNoOpLogHandler() }
            let start = ContinuousClock.now
            try await f.base.pool.withTransaction(logger: logger) { blocker in
                _ = try await blocker.query("SELECT id FROM public.products WHERE facility_id=\(f.facility) AND id=\(f.shared) FOR UPDATE", logger: logger).collect()
                await #expect(throws: AuthenticationError.unavailable) {
                    try await service.changeSettings(facilityID: f.facility, productID: f.shared, request, csrfToken: f.base.manager.session.csrfToken)
                }
            }
            #expect(start.duration(to: .now) < .seconds(15))
            let settings: Settings = try f.decode(await f.get(client))
            #expect(settings.revision == 0 && settings.name == "Synthetic shared sauna" && settings.published)
        }
    }
}
