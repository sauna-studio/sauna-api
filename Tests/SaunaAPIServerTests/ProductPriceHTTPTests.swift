import Foundation
import HTTPTypes
import HummingbirdTesting
import Logging
import NIOCore
import PostgresNIO
import SaunaAPIDatabase
import SaunaAPIIdentity
import Testing

private struct Price: Decodable, Equatable {
    let currency, unitPriceMinor: String
    let revision: Int
    let matchesHistory: Bool?
}
private struct Changes: Decodable {
    struct Change: Decodable, Equatable {
        let revision: Int
        let currency, previousMinor, priceMinor, recordedAt: String
        let followsPrevious: Bool
    }
    let changes: [Change]
    let next: Int?
}

private func body(_ price: String, from expected: String = "200", revision: String = "0", extra: String = "") -> String {
    #"{"unitPriceMinor":"\#(price)","expectedUnitPriceMinor":"\#(expected)","expectedRevision":\#(revision)\#(extra)}"#
}

private extension CartFixture {
    var priced: String { "/staff/facilities/\(facility)/products/\(shared)/price" }

    func put(_ client: any TestClientProtocol, _ payload: String?, as grant: SessionGrant? = nil, path: String? = nil,
             headers: HTTPFields? = nil) async throws -> TestResponse {
        try await client.execute(uri: path ?? priced, method: .put, headers: headers ?? base.headers(grant ?? base.manager),
                                 body: payload.map { ByteBuffer(string: $0) })
    }
    func get(_ client: any TestClientProtocol, _ suffix: String = "", as grant: SessionGrant? = nil) async throws -> TestResponse {
        try await client.execute(uri: priced + suffix, method: .get, headers: base.headers(grant ?? base.staff))
    }
    func decode<Value: Decodable>(_ response: TestResponse, as type: Value.Type = Value.self) throws -> Value {
        let status = response.status.code
        try #require(status == 200, "Product price HTTP status \(status)")
        #expect(response.headers[.cacheControl] == "no-store")
        let text = String(buffer: response.body)
        #expect(!text.uppercased().contains(base.managerID.uuidString))
        return try JSONDecoder().decode(type, from: Data(text.utf8))
    }
    func numbers(_ query: PostgresQuery) async throws -> [Int64] {
        var found: [Int64] = []
        for try await value in try await base.pool.query(query).decode(Int64.self) { found.append(value) }
        return found
    }
    /// Starts each request only after the preceding one waits, so that they run in this order.
    /// Locks the product, because a price change does not lock the facility.
    func queueBehindProduct(_ requests: [@Sendable () async throws -> HTTPResponse.Status],
                            beforeUnlock: @escaping @Sendable () async throws -> Void = {}) async throws -> [HTTPResponse.Status] {
        let logger = Logger(label: "ProductPrice") { _ in SwiftLogNoOpLogHandler() }
        return try await withThrowingTaskGroup(of: (Int, HTTPResponse.Status).self) { group in
            try await base.pool.withTransaction(logger: logger) { blocker in
                var pid: Int32 = 0
                let locked = try await blocker.query("SELECT pg_backend_pid() FROM public.products WHERE facility_id=\(facility) AND id=\(shared) FOR UPDATE", logger: logger)
                for try await value in locked.decode(Int32.self) { pid = value }
                for (index, request) in requests.enumerated() {
                    group.addTask { (index, try await request()) }
                    var waiting: Int64 = 0
                    let deadline = ContinuousClock.now + .seconds(5)
                    repeat {
                        waiting = try await numbers("""
                            WITH RECURSIVE blocked(pid) AS (SELECT \(pid)::integer UNION
                                SELECT a.pid FROM pg_stat_activity a JOIN blocked b ON b.pid=ANY(pg_blocking_pids(a.pid)) WHERE a.wait_event_type='Lock')
                            SELECT count(*)-1 FROM blocked
                            """).first ?? 0
                        try await Task.sleep(for: .milliseconds(20))
                    } while waiting < index + 1 && ContinuousClock.now < deadline
                    try #require(waiting == index + 1)
                }
                try await beforeUnlock()
            }
            var results = [HTTPResponse.Status?](repeating: nil, count: requests.count)
            for try await (index, status) in group { results[index] = status }
            return results.compactMap { $0 }
        }
    }
    func hold(_ client: any TestClientProtocol, quote: QuoteResponse) async throws -> HTTPResponse.Status {
        var headers = headers
        headers[HTTPField.Name("Idempotency-Key")!] = UUID().uuidString
        return try await client.execute(uri: "/facilities/\(facility)/inventory-holds", method: .post, headers: headers,
                                        body: .init(string: #"{"quoteID":"\#(quote.quoteID)"}"#)).status
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
struct ProductPriceHTTPTests {
    @Test func changesApplyOnlyToThePriceThatWasReadAndAreRecorded() async throws {
        try await withCart { f, client in
            let start: Price = try f.decode(await f.get(client))
            #expect(start == Price(currency: "JPY", unitPriceMinor: "200", revision: 0, matchesHistory: nil))
            let none: Changes = try f.decode(await f.get(client, "-changes"))
            #expect(none.changes.isEmpty && none.next == nil)

            let raised: Price = try f.decode(await f.put(client, body("300")))
            #expect(raised == Price(currency: "JPY", unitPriceMinor: "300", revision: 1, matchesHistory: true))
            // A repeated request cannot apply twice or undo what others did later.
            checkFailure(try await f.put(client, body("300")), .conflict)
            _ = try f.decode(await f.put(client, body("200", from: "300", revision: "1")), as: Price.self)
            checkFailure(try await f.put(client, body("300")), .conflict)
            checkFailure(try await f.put(client, body("300", from: "300", revision: "2")), .conflict)
            // The same price is not a change.
            let same: Price = try f.decode(await f.put(client, body("200", from: "200", revision: "2")))
            #expect(same.revision == 2 && same.unitPriceMinor == "200")

            let first: Changes = try f.decode(await f.get(client, "-changes?limit=1"))
            #expect(first.next == 2 && first.changes.map(\.revision) == [2])
            let rest: Changes = try f.decode(await f.get(client, "-changes?limit=1&before=2"))
            #expect(rest.next == nil && rest.changes.map(\.priceMinor) == ["300"])
            #expect((first.changes + rest.changes).allSatisfy { $0.followsPrevious && $0.currency == "JPY" && $0.recordedAt.utf8.count == 27 })
            var actors: [UUID] = []
            for try await actor in try await f.base.pool.query("SELECT user_id FROM public.product_price_changes WHERE facility_id=\(f.facility)").decode(UUID.self) { actors.append(actor) }
            #expect(actors == [f.base.managerID, f.base.managerID])
        }
    }

    @Test func savedPricesSurviveAChangeAndOldQuotesDoNot() async throws {
        try await withCart(holdLifetime: 300) { f, client in
            let other = try await f.customer(for: f.base.staff.session.subject.userID)
            let held = try await f.hold(client)
            // Leave room for a second customer.
            let small = #"{"people":1,"items":[\#(f.saunaItem)]}"#
            let stale = try await f.create(client, as: other, payload: small)
            let totals = try await f.numbers("SELECT total_minor FROM public.cart_quotes WHERE facility_id=\(f.facility) AND id=\(held.quoteID)")
            _ = try f.decode(await f.put(client, body("999")), as: Price.self)

            let reservation = try decodeReservation(await f.reserve(client, held.holdID))
            #expect([Int64(reservation.totalMinor)!] == totals)
            #expect(try await f.numbers("SELECT unit_price_minor FROM public.reservation_items WHERE facility_id=\(f.facility) AND product_id=\(f.shared)") == [200])

            var headers = customerHeaders(other)
            checkFailure(try await client.execute(uri: f.path + "/\(stale.quoteID)", method: .get, headers: headers), .notFound)
            headers[HTTPField.Name("Idempotency-Key")!] = UUID().uuidString
            checkFailure(try await client.execute(uri: "/facilities/\(f.facility)/inventory-holds", method: .post, headers: headers,
                                                  body: .init(string: #"{"quoteID":"\#(stale.quoteID)"}"#)), .notFound)
            let fresh = try await f.create(client, as: other, payload: small)
            #expect(fresh.items.map(\.unitPriceMinor) == ["999"])
        }
    }

    @Test(arguments: [true, false])
    func aHoldAndAChangeFollowTheirOrder(holdFirst: Bool) async throws {
        try await withCart(holdLifetime: 300, setup: .ahc(.http)) { f, client in
            let quote = try await f.create(client)
            let hold: @Sendable () async throws -> HTTPResponse.Status = { try await f.hold(client, quote: quote) }
            let change: @Sendable () async throws -> HTTPResponse.Status = { try await f.put(client, body("999")).status }
            let results = try await f.queueBehindProduct(holdFirst ? [hold, change] : [change, hold])
            #expect(results == (holdFirst ? [.ok, .ok] : [.ok, .notFound]))
            #expect(try await f.numbers("SELECT count(*) FROM public.inventory_holds WHERE facility_id=\(f.facility)") == [holdFirst ? 1 : 0])
            #expect(try await f.numbers("SELECT count(*) FROM public.inventory_claims WHERE facility_id=\(f.facility)") == [holdFirst ? 5 : 0])
            #expect(try await f.numbers("SELECT unit_price_minor FROM public.products WHERE facility_id=\(f.facility) AND id=\(f.shared)") == [999])
        }
    }

    @Test func onlyOneOfTwoSimultaneousChangesApplies() async throws {
        try await withCart(setup: .ahc(.http)) { f, client in
            let results = try await withThrowingTaskGroup(of: HTTPResponse.Status.self) { group in
                for price in ["300", "400", "500", "600"] { group.addTask { try await f.put(client, body(price)).status } }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(results.filter { $0 == .ok }.count == 1 && results.filter { $0 == .conflict }.count == 3)
            let price: Price = try f.decode(await f.get(client))
            #expect(price.revision == 1 && price.matchesHistory == true)
        }
    }

    @Test func otherRolesAndFacilitiesAreRefusedAlike() async throws {
        try await withCart { f, client in
            checkFailure(try await f.put(client, body("300"), as: f.base.staff), .notFound)
            checkFailure(try await f.put(client, body("300"), as: f.base.owner), .notFound)
            for suffix in ["", "-changes"] { checkFailure(try await f.get(client, suffix, as: f.base.owner), .notFound) }
            let foreign = "/staff/facilities/\(f.facility)/products/\(f.base.onlyB)/price"
            checkFailure(try await f.put(client, body("300", from: "1000"), path: foreign), .notFound)
            let own = "/staff/facilities/\(f.base.facilityB)/products/\(f.base.onlyB)/price"
            let changed: Price = try f.decode(await f.put(client, body("1100", from: "1000"), as: f.base.owner, path: own))
            #expect(changed.revision == 1)

            var headers = f.base.headers(f.base.manager)
            headers[HTTPField.Name("X-Sauna-CSRF")!] = nil
            checkFailure(try await f.put(client, body("300"), headers: headers), .unauthorized)
            headers[HTTPField.Name("X-Sauna-CSRF")!] = String(repeating: "A", count: 43)
            checkFailure(try await f.put(client, body("300"), headers: headers), .unauthorized)
            checkFailure(try await f.put(client, body("300"), headers: f.headers), .forbidden)
            let price: Price = try f.decode(await f.get(client))
            #expect(price.revision == 0 && price.unitPriceMinor == "200")
        }
    }

    @Test func malformedAmountsAndRequestsChangeNothing() async throws {
        try await withCart { f, client in
            for payload in ["1000000001", "-1", "+1", "01", "1.0", "1e3", "", " 1", "9223372036854775808"].map({ body($0) })
                + [body("300", from: "0200"), body("300", revision: "-1"), body("300", revision: "0.0"), body("300", revision: "0e0"),
                   body("300", revision: #""0""#), body("300", revision: "null"), body("300", revision: "2147483647"),
                   body("300", extra: #","currency":"USD""#), body("300", extra: #","unitPriceMinor":"1""#),
                   body("300", extra: #","unitPrice\u004dinor":"1""#), #"{"unitPriceMinor":"300"}"#, "{}", "[]"] {
                checkFailure(try await f.put(client, payload), .badRequest)
            }
            checkFailure(try await f.put(client, nil), .badRequest)
            checkFailure(try await f.put(client, body("300"), path: f.priced + "?force=true"), .badRequest)
            var keyed = f.base.headers(f.base.manager)
            keyed[HTTPField.Name("Idempotency-Key")!] = UUID().uuidString
            checkFailure(try await f.put(client, body("300"), headers: keyed), .badRequest)
            for suffix in ["?x=1", "-changes?limit=0", "-changes?limit=101", "-changes?before=0", "-changes?before=x", "-changes?limit=1&limit=1"] {
                checkFailure(try await f.get(client, suffix), .badRequest)
            }
            #expect(try await f.numbers("SELECT count(*) FROM public.product_price_changes WHERE facility_id=\(f.facility)") == [0])
            let limit: Price = try f.decode(await f.put(client, body("1000000000")))
            #expect(limit.unitPriceMinor == "1000000000")
            let free: Price = try f.decode(await f.put(client, body("0", from: "1000000000", revision: "1")))
            #expect(free.unitPriceMinor == "0" && free.revision == 2)
        }
    }

    @Test func unrecordedChangesAreMarked() async throws {
        try await withCart { f, client in
            _ = try f.decode(await f.put(client, body("300")), as: Price.self)
            try await f.execute("UPDATE public.products SET unit_price_minor=350 WHERE facility_id=\(f.facility) AND id=\(f.shared)")
            let drifted: Price = try f.decode(await f.get(client))
            #expect(drifted.unitPriceMinor == "350" && drifted.revision == 1 && drifted.matchesHistory == false)
            checkFailure(try await f.put(client, body("400", from: "300", revision: "1")), .conflict)
            _ = try f.decode(await f.put(client, body("400", from: "350", revision: "1")), as: Price.self)
            let page: Changes = try f.decode(await f.get(client, "-changes"))
            #expect(page.changes.map(\.followsPrevious) == [false, true])
        }
    }

    @Test(arguments: ["session", "role"], ["300", "200", "conflict"])
    func accessLostWhileWaitingIsRefusedForEveryRequest(change: String, price: String) async throws {
        try await withCart { f, client in
            // The same price and a stale revision must not reveal the current state either.
            let payload = price == "conflict" ? body("300", revision: "7") : body(price)
            let results = try await f.queueBehindProduct([{ try await f.put(client, payload).status }]) {
                try await f.execute(change == "session"
                    ? "UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE user_id=\(f.base.managerID)"
                    : "UPDATE public.facility_memberships SET role='staff' WHERE facility_id=\(f.facility) AND user_id=\(f.base.managerID)")
            }
            #expect(results == [.notFound])
            #expect(try await f.numbers("SELECT unit_price_minor FROM public.products WHERE facility_id=\(f.facility) AND id=\(f.shared)") == [200])
            #expect(try await f.numbers("SELECT count(*) FROM public.product_price_changes WHERE facility_id=\(f.facility)") == [0])
        }
    }

    @Test(arguments: ["revoked", "expired"])
    func anEndedSessionIsRefused(change: String) async throws {
        try await withCart { f, client in
            for user in [f.base.managerID, f.base.staff.session.subject.userID] {
                try await f.execute(change == "revoked"
                    ? "UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE user_id=\(user)"
                    : "UPDATE public.auth_sessions SET created_at=clock_timestamp()-interval '2 hours',expires_at=clock_timestamp()-interval '1 hour' WHERE user_id=\(user)")
            }
            for suffix in ["", "-changes"] { checkFailure(try await f.get(client, suffix), .unauthorized) }
            checkFailure(try await f.put(client, body("300")), .unauthorized)
            #expect(try await f.numbers("SELECT count(*) FROM public.product_price_changes WHERE facility_id=\(f.facility)") == [0])
        }
    }

    @Test func checkoutChargesThePriceSavedBeforeTheChange() async throws {
        let gateway = CheckoutStub()
        try await withCart(holdLifetime: 300, checkoutGateway: gateway) { f, client in
            let booking = try decodeReservation(await f.reserve(client, await f.hold(client).holdID))
            _ = try f.decode(await f.put(client, body("999")), as: Price.self)
            #expect(try await f.checkout(client, booking).status == .ok)
            #expect(await gateway.orders.map(\.totalMinor) == [Int64(booking.totalMinor)])
        }
    }
}
