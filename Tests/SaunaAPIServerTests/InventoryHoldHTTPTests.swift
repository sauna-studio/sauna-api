import Foundation
import HTTPTypes
import HummingbirdTesting
import Logging
import NIOCore
import PostgresNIO
import SaunaAPIDatabase
import SaunaAPIIdentity
import Testing
@testable import SaunaAPIServer

private let holdKey = HTTPField.Name("Idempotency-Key")!

struct HoldResponse: Decodable, Equatable {
    let facilityID, quoteID, holdID: UUID
    let createdAt, expiresAt: String
}

private struct HoldRequest: Sendable {
    let quote: UUID
    let customer: SessionGrant
    let key: UUID

    init(_ quote: QuoteResponse, _ customer: SessionGrant, key: UUID = UUID()) {
        self.quote = quote.quoteID
        self.customer = customer
        self.key = key
    }

    var headers: HTTPFields {
        var result = customerHeaders(customer)
        result[holdKey] = key.uuidString
        return result
    }

    var body: String { #"{"quoteID":"\#(quote)"}"# }
}

private func decodeHold(_ response: TestResponse) throws -> HoldResponse {
    let status = response.status.code
    try #require(status == HTTPResponse.Status.ok.code, "Inventory hold HTTP status \(status)")
    #expect(response.headers[.cacheControl] == "no-store")
    let noCookie = response.headers[.setCookie] == nil
    #expect(noCookie)
    let data = Data(response.body.readableBytesView)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(Set(object.keys) == ["facilityID", "quoteID", "holdID", "createdAt", "expiresAt"])
    return try JSONDecoder().decode(HoldResponse.self, from: data)
}

private extension CartFixture {
    var holdPath: String { "/facilities/\(facility)/inventory-holds" }

    func single(_ item: String, people: Int = 3) -> String {
        #"{"people":\#(people),"items":[\#(item)]}"#
    }

    func enableExclusiveSauna() async throws {
        try await execute("UPDATE public.products SET published=true WHERE facility_id=\(facility) AND id=\(base.product)")
        try await execute("""
            INSERT INTO public.product_offerings(facility_id,product_id,kind,capacity,
                minimum_duration_minutes,maximum_duration_minutes,minimum_nights,maximum_nights)
            VALUES (\(facility),\(base.product),'private_sauna',4,60,240,0,0)
            """)
        try await execute("""
            INSERT INTO public.product_sales_rules(facility_id,product_id,kind,slot_minutes)
            VALUES (\(facility),\(base.product),'private_sauna',60)
            """)
        try await execute("""
            INSERT INTO public.product_openings(facility_id,product_id,opens_at,closes_at)
            SELECT facility_id,\(base.product),opens_at,closes_at FROM public.product_openings
            WHERE facility_id=\(facility) AND product_id=\(shared)
            """)
        try await execute("""
            INSERT INTO public.inventory_product_resources(facility_id,product_id,product_kind,resource_id,resource_kind)
            SELECT facility_id,\(base.product),'private_sauna',id,kind
            FROM public.inventory_resources WHERE facility_id=\(facility) AND kind='sauna'
            """)
    }

    func send(_ client: any TestClientProtocol, _ request: HoldRequest,
              uri: String? = nil, headers: HTTPFields? = nil, payload: String? = nil) async throws -> TestResponse {
        try await client.execute(uri: uri ?? holdPath, method: .post, headers: headers ?? request.headers,
                                 body: .init(string: payload ?? request.body))
    }

    func race(_ client: any TestClientProtocol, _ first: HoldRequest, _ second: HoldRequest) async throws -> [TestResponse] {
        try await raceBehindFacilityLock({ try await self.send(client, first) }, { try await self.send(client, second) })
    }
}

extension CartFixture {
    func hold(_ client: any TestClientProtocol, as customer: SessionGrant? = nil,
              payload: String? = nil) async throws -> HoldResponse {
        let quote = try await create(client, as: customer, payload: payload)
        return try await decodeHold(send(client, HoldRequest(quote, customer ?? base.customer)))
    }

    func raceBehindFacilityLock(
        beforeUnlock: PostgresQuery? = nil,
        _ first: @escaping @Sendable () async throws -> TestResponse,
        _ second: @escaping @Sendable () async throws -> TestResponse
    ) async throws -> [TestResponse] {
        let logger = Logger(label: "InventoryHoldFixture") { _ in SwiftLogNoOpLogHandler() }
        return try await withThrowingTaskGroup(of: TestResponse.self) { group in
            try await base.pool.withTransaction(logger: logger) { blocker in
                let locks = try await blocker.query("""
                    SELECT pg_backend_pid() FROM public.facilities WHERE id=\(facility) FOR UPDATE
                    """, logger: logger)
                var pids = [Int32]()
                for try await pid in locks.decode(Int32.self) { pids.append(pid) }
                let blockerPID = try #require(pids.first)
                group.addTask { try await first() }
                group.addTask { try await second() }
                // The second waiter can queue behind the first instead of directly behind our lock.
                var waiting = 0
                let deadline = ContinuousClock.now + .seconds(5)
                repeat {
                    let rows = try await base.pool.query("""
                        WITH RECURSIVE blocked(pid) AS (
                            SELECT \(blockerPID)::integer
                            UNION
                            SELECT a.pid FROM pg_stat_activity a JOIN blocked b ON b.pid=ANY(pg_blocking_pids(a.pid))
                            WHERE a.datname=current_database() AND a.usename=current_user AND a.wait_event_type='Lock'
                        )
                        SELECT count(*) - 1 FROM blocked
                        """)
                    for try await count in rows.decode(Int.self) { waiting = count }
                    if waiting == 2 { break }
                    try await Task.sleep(for: .milliseconds(20))
                } while ContinuousClock.now < deadline
                try #require(waiting == 2)
                if let beforeUnlock {
                    _ = try await blocker.query(beforeUnlock, logger: logger).collect()
                }
            }
            var responses: [TestResponse] = []
            for try await response in group { responses.append(response) }
            return responses
        }
    }

    func counts(holds: Int, claims: Int, released: Int = 0) async throws {
        let rows = try await base.pool.query("""
            SELECT (SELECT count(*) FROM public.inventory_holds WHERE facility_id=\(facility)),
                   (SELECT count(*) FROM public.inventory_hold_claims WHERE facility_id=\(facility)),
                   (SELECT count(*) FROM public.inventory_claims WHERE facility_id=\(facility) AND released_at IS NULL),
                   (SELECT count(*) FROM public.inventory_claims WHERE facility_id=\(facility) AND released_at IS NOT NULL)
            """)
        var actual = [[Int]]()
        for try await (h, linked, active, old) in rows.decode((Int, Int, Int, Int).self) {
            actual.append([h, linked, active, old])
        }
        #expect(actual == [[holds, claims + released, claims, released]])
    }

    func checkSeats(_ client: any TestClientProtocol, remaining: Int) async throws {
        let query = "startsAt=2100-01-02T00:00:00Z&endsAt=2100-01-02T02:00:00Z"
        let response = try await client.execute(uri: "/facilities/\(facility)/products/\(shared)/availability?" + query, method: .get)
        try #require(response.status == .ok)
        let data = Data(response.body.readableBytesView)
        let result = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(result["remaining"] as? Int == remaining)
        #expect(result["status"] as? String == (remaining == 0 ? "sold_out" : "available"))
        #expect(result["guaranteed"] as? Bool == false)
    }

    func elapse(_ id: UUID, pending: Bool = false) async throws {
        let state = pending ? "pending_payment" : "held"
        try await execute("""
            UPDATE public.inventory_holds SET created_at=statement_timestamp()-interval '5 minutes',
                expires_at=statement_timestamp(),state=\(state)
            WHERE facility_id=\(facility) AND id=\(id)
            """)
        try await execute("""
            UPDATE public.inventory_hold_expirations e SET expires_at=statement_timestamp()
            FROM public.inventory_hold_claims c WHERE c.facility_id=e.facility_id AND c.claim_id=e.claim_id
              AND c.facility_id=\(facility) AND c.hold_id=\(id)
            """)
    }
}

@Suite(.serialized)
struct InventoryHoldHTTPTests {
    @Test func defaultLifetimeIsFifteenMinutesAndOverridesAreBounded() {
        #expect(ServerConfiguration.parseInventoryHoldLifetime(nil) == 900)
        #expect(ServerConfiguration.parseInventoryHoldLifetime("1") == 1)
        #expect(ServerConfiguration.parseInventoryHoldLifetime("86400") == 86400)
        let invalid = ["", "0", "-1", "1.5", "86401", " 60"]
        for value in invalid { #expect(ServerConfiguration.parseInventoryHoldLifetime(value) == nil) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func onlyCurrentCustomersMayHoldTheirOwnFacilityQuoteWithCSRFAndOneRequestKey() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let quote = try await f.create(client)
            let other = try await f.customer(for: f.base.managerID)
            let request = HoldRequest(quote, f.base.customer)
            let get = try await client.execute(uri: f.holdPath, method: .get, headers: request.headers)
            #expect(get.status == .notFound || get.status == .methodNotAllowed)
            checkFailure(try await f.send(client, request, uri: f.holdPath + "?people=1"), .badRequest)
            checkFailure(try await f.send(client, request, uri: "/facilities/\(f.base.facilityB)/inventory-holds"), .notFound)
            checkFailure(try await f.send(client, HoldRequest(quote, other)), .notFound)
            checkFailure(try await f.send(client, request, headers: f.base.headers(f.base.staff)), .forbidden)
            for field in [HTTPField.Name.cookie, cartCSRF, holdKey] {
                var headers = request.headers
                headers[field] = nil
                checkFailure(try await f.send(client, request, headers: headers), field == holdKey ? .badRequest : .unauthorized)
            }
            var invalid = request.headers
            invalid[cartCSRF] = other.session.csrfToken
            checkFailure(try await f.send(client, request, headers: invalid), .unauthorized)
            invalid = request.headers
            invalid[holdKey] = "invalid"
            checkFailure(try await f.send(client, request, headers: invalid), .badRequest)
            invalid = request.headers
            invalid.append(.init(name: holdKey, value: UUID().uuidString))
            checkFailure(try await f.send(client, request, headers: invalid), .badRequest)
            for payload in [
                #"{"quoteID":"bad"}"#,
                #"{"quoteID":"\#(quote.quoteID)","expiresAt":"2100-01-01T00:00:00Z"}"#,
                #"{"quoteID":"\#(quote.quoteID)","quote\u0049D":"\#(quote.quoteID)"}"#
            ] {
                checkFailure(try await f.send(client, request, payload: payload), .badRequest)
            }
            try await f.execute("UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE user_id=\(f.base.customer.session.subject.userID)")
            checkFailure(try await f.send(client, request), .unauthorized)
            try await f.counts(holds: 0, claims: 0)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func futureSessionOrQuoteCannotAllocateInventoryUntilValid() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let quote = try await f.create(client)
            let request = HoldRequest(quote, f.base.customer)
            try await f.execute("""
                UPDATE public.auth_sessions
                SET created_at=created_at+interval '1 minute', expires_at=expires_at+interval '1 minute'
                WHERE token_hash=\(f.base.customer.token.digest)
                """)
            checkFailure(try await f.send(client, request), .unauthorized)
            try await f.counts(holds: 0, claims: 0)
            try await f.execute("""
                UPDATE public.auth_sessions
                SET created_at=created_at-interval '1 minute', expires_at=expires_at-interval '1 minute'
                WHERE token_hash=\(f.base.customer.token.digest)
                """)
            try await f.execute("""
                UPDATE public.cart_quotes
                SET issued_at=issued_at+interval '1 minute', expires_at=expires_at+interval '1 minute'
                WHERE facility_id=\(f.facility) AND id=\(quote.quoteID)
                """)
            checkFailure(try await f.send(client, request), .notFound)
            try await f.counts(holds: 0, claims: 0)
            try await f.execute("""
                UPDATE public.cart_quotes
                SET issued_at=issued_at-interval '1 minute', expires_at=expires_at-interval '1 minute'
                WHERE facility_id=\(f.facility) AND id=\(quote.quoteID)
                """)
            _ = try await decodeHold(f.send(client, request))
            try await f.counts(holds: 1, claims: 5)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func missingLifetimePreventsAnyAllocation() async throws {
        try await withCart { f, client in
            let quote = try await f.create(client)
            checkFailure(try await f.send(client, HoldRequest(quote, f.base.customer)), .serviceUnavailable)
            try await f.counts(holds: 0, claims: 0)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func concurrentRetriesShareOneHoldBeyondQuoteExpiryAndClaimsCannotBeReleasedIndividually() async throws {
        try await withCart(holdLifetime: 180, setup: .ahc()) { f, client in
            let quote = try await f.create(client)
            let different = try await f.create(client)
            let request = HoldRequest(quote, f.base.customer)
            let responses = try await f.race(client, request, request)
            let holds = try responses.map(decodeHold)
            try #require(holds.count == 2)
            let hold = holds[0]
            #expect(hold == holds[1])
            #expect(hold.facilityID == f.facility)
            #expect(hold.quoteID == quote.quoteID)
            let format = Date.ISO8601FormatStyle()
            let lifetime = try format.parse(hold.expiresAt).timeIntervalSince(format.parse(hold.createdAt))
            #expect(lifetime == 180)
            checkFailure(try await f.send(client, HoldRequest(different, f.base.customer, key: request.key)), .conflict)
            checkFailure(try await f.send(client, HoldRequest(quote, f.base.customer)), .conflict)
            try await f.execute("""
                UPDATE public.cart_quotes SET issued_at=statement_timestamp()-interval '5 minutes',expires_at=statement_timestamp()
                WHERE facility_id=\(f.facility) AND id=\(quote.quoteID)
                """)
            let retry = try await decodeHold(f.send(client, request))
            #expect(retry == hold)
            let grant = f.base.manager
            let staff = InventoryService(client: f.base.pool, token: grant.token, relyingParty: .staff)
            let rows = try await f.base.pool.query("""
                SELECT claim_id FROM public.inventory_hold_claims WHERE facility_id=\(f.facility) AND hold_id=\(hold.holdID) LIMIT 1
                """)
            var ids = [UUID]()
            for try await id in rows.decode(UUID.self) { ids.append(id) }
            let claimID = try #require(ids.first)
            await #expect(throws: InventoryError.notAvailable) {
                try await staff.release(facilityID: f.facility, id: claimID, csrfToken: grant.session.csrfToken)
            }
            try await f.counts(holds: 1, claims: 5)
            try await f.checkSeats(client, remaining: 1)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func oneCustomerCannotHoldTwoDifferentDatesUntilTheFirstHoldExpires() async throws {
        try await withCart(lifetime: 600, holdLifetime: 900, setup: .ahc()) { f, client in
            let first = try await f.create(client, payload: f.single(f.saunaItem, people: 1))
            let later = f.saunaItem.replacing("2100-01-02", with: "2100-01-03")
            let second = try await f.create(client, payload: f.single(later, people: 1))
            let a = HoldRequest(first, f.base.customer)
            let b = HoldRequest(second, f.base.customer)
            let replies = try await f.race(client, a, b)
            #expect(replies.map { $0.status.code }.sorted() == [200, 409])
            let held = try decodeHold(#require(replies.first { $0.status == .ok }))
            let loser = held.quoteID == a.quote ? b : a
            try await f.counts(holds: 1, claims: 1)
            checkFailure(try await f.send(client, loser), .conflict)
            try await f.elapse(held.holdID)
            let next = try await decodeHold(f.send(client, loser))
            #expect(next.quoteID == loser.quote)
            #expect(next.holdID != held.holdID)
            try await f.counts(holds: 2, claims: 1, released: 1)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func simultaneousExclusiveAndSharedRequestsCannotOversellOnePhysicalSauna() async throws {
        try await withCart(holdLifetime: 180, setup: .ahc()) { f, client in
            try await f.enableExclusiveSauna()
            let other = try await f.customer(for: f.base.managerID)
            let privateItem = f.saunaItem.replacing(f.shared.uuidString, with: f.base.product.uuidString)
            let exclusive = try await f.create(client, payload: f.single(privateItem))
            let shared = try await f.create(client, as: other, payload: f.single(f.saunaItem, people: 4))
            let responses = try await f.race(client, HoldRequest(exclusive, f.base.customer), HoldRequest(shared, other))
            #expect(responses.map { $0.status.code }.sorted() == [200, 409])
            let winner = try decodeHold(#require(responses.first { $0.status == .ok }))
            #expect(winner.quoteID == exclusive.quoteID || winner.quoteID == shared.quoteID)
            try await f.counts(holds: 1, claims: winner.quoteID == exclusive.quoteID ? 1 : 4)
            try await f.checkSeats(client, remaining: 0)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func simultaneousPartiesCannotConsumeTheSameSharedSeats() async throws {
        try await withCart(holdLifetime: 180, setup: .ahc()) { f, client in
            let other = try await f.customer(for: f.base.managerID)
            let one = try await f.create(client, payload: f.single(f.saunaItem))
            let two = try await f.create(client, as: other, payload: f.single(f.saunaItem))
            let responses = try await f.race(client, HoldRequest(one, f.base.customer), HoldRequest(two, other))
            #expect(responses.map { $0.status.code }.sorted() == [200, 409])
            try await f.counts(holds: 1, claims: 3)
            try await f.checkSeats(client, remaining: 1)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func losingOneItemDoesNotLeaveAnyOtherAllocationOrConsumeTheRequestKey() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let other = try await f.customer(for: f.base.managerID)
            let combined = try await f.create(client)
            let sauna = try await f.create(client, as: other, payload: f.single(f.saunaItem, people: 4))
            let request = HoldRequest(combined, f.base.customer)
            _ = try await decodeHold(f.send(client, HoldRequest(sauna, other)))
            checkFailure(try await f.send(client, request), .conflict)
            try await f.counts(holds: 1, claims: 4)
            let tent = try await f.create(client, payload: f.single(f.stayItem))
            _ = try await decodeHold(f.send(client, HoldRequest(tent, f.base.customer, key: request.key)))
            try await f.counts(holds: 2, claims: 6)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func expiredHoldCanBeReallocatedWithoutRevivingItsIdempotencyKey() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let quote = try await f.create(client)
            let request = HoldRequest(quote, f.base.customer)
            let original = try await decodeHold(f.send(client, request))
            try await f.elapse(original.holdID)
            try await f.checkSeats(client, remaining: 4)
            checkFailure(try await f.send(client, request), .conflict)
            let next = try await f.create(client)
            let current = try await decodeHold(f.send(client, HoldRequest(next, f.base.customer)))
            #expect(current.holdID != original.holdID)
            checkFailure(try await f.send(client, request), .conflict)
            try await f.counts(holds: 2, claims: 5, released: 5)
            try await f.checkSeats(client, remaining: 1)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func pendingPaymentStillOccupiesInventoryPastTheOriginalHoldDeadline() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let other = try await f.customer(for: f.base.managerID)
            let first = try await f.create(client, payload: f.single(f.saunaItem, people: 4))
            let next = try await f.create(client, as: other, payload: f.single(f.saunaItem))
            let request = HoldRequest(first, f.base.customer)
            let held = try await decodeHold(f.send(client, request))
            try await f.elapse(held.holdID, pending: true)
            try await f.checkSeats(client, remaining: 0)
            checkFailure(try await f.send(client, request), .conflict)
            checkFailure(try await f.send(client, HoldRequest(next, other)), .conflict)
            let later = f.saunaItem.replacing("2100-01-02", with: "2100-01-03")
            let sameOwner = try await f.create(client, payload: f.single(later))
            checkFailure(try await f.send(client, HoldRequest(sameOwner, f.base.customer)), .conflict)
            let available = try await f.create(client, as: other, payload: f.single(later))
            _ = try await decodeHold(f.send(client, HoldRequest(available, other)))
            try await f.counts(holds: 2, claims: 7)
            try await f.checkSeats(client, remaining: 0)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"),
          arguments: [false, true])
    func expiredStandaloneClaimDoesNotBlockTheOnlySauna(runWorker: Bool) async throws {
        try await withCart(holdLifetime: 180) { f, client in
            try await f.enableExclusiveSauna()
            let orphan = UUID()
            try await f.execute("""
                INSERT INTO public.inventory_claims(facility_id,id,product_id,product_kind,resource_id,resource_capacity,starts_at,ends_at,seat_slots)
                SELECT facility_id,\(orphan),\(f.base.product),'private_sauna',id,capacity,
                       '2100-01-02 00:00Z','2100-01-02 02:00Z','(,)'
                FROM public.inventory_resources WHERE facility_id=\(f.facility) AND kind='sauna'
                """)
            try await f.execute("""
                INSERT INTO public.inventory_hold_expirations(facility_id,claim_id,expires_at)
                VALUES (\(f.facility),\(orphan),statement_timestamp())
                """)
            try await f.checkSeats(client, remaining: 4)
            func checkReleased() async throws {
                let rows = try await f.base.pool.query("""
                    SELECT released_at IS NOT NULL FROM public.inventory_claims
                    WHERE facility_id=\(f.facility) AND id=\(orphan)
                    """)
                var released = [Bool]()
                for try await value in rows.decode(Bool.self) { released.append(value) }
                #expect(released == [true])
            }
            if runWorker {
                let worker = InventoryExpiryStore(client: f.base.pool, facilityID: f.facility)
                #expect(try await worker.expireNext())
                #expect(try await worker.expireNext() == false)
                try await checkReleased()
            }
            let next = try await f.create(client, payload: f.single(f.saunaItem, people: 4))
            _ = try await decodeHold(f.send(client, HoldRequest(next, f.base.customer)))
            try await f.checkSeats(client, remaining: 0)
            try await checkReleased()
        }
    }
}
