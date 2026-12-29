import Foundation
import HTTPTypes
import HummingbirdTesting
import Logging
import NIOCore
import PostgresNIO
import SaunaAPIDatabase
import Testing
@testable import SaunaAPIIdentity
@testable import SaunaAPIServer

let cartCSRF = HTTPField.Name("X-Sauna-CSRF")!
private let cartOrigin = "http://localhost:5173"

func customerHeaders(_ grant: SessionGrant) -> HTTPFields {
    [.origin: cartOrigin, .cookie: "__Host-sauna-customer-session=" + grant.token.encoded,
     cartCSRF: grant.session.csrfToken, .contentType: "application/json"]
}

struct CartFixture: Sendable {
    let base: FacilityHTTPFixture
    let shared = UUID(), stay = UUID()
    var facility: UUID { base.facilityA }
    var path: String { "/facilities/\(facility)/cart-quotes" }
    var headers: HTTPFields { customerHeaders(base.customer) }
    var saunaItem: String {
        #"{"productID":"\#(shared)","startsAt":"2100-01-02T00:00:00Z","endsAt":"2100-01-02T02:00:00Z","tents":0}"#
    }
    var stayItem: String {
        #"{"productID":"\#(stay)","startsAt":"2100-01-01T06:00:00Z","endsAt":"2100-01-03T01:00:00Z","tents":2}"#
    }
    var body: String { #"{"people":3,"items":[\#(stayItem),\#(saunaItem)]}"# }

    func execute(_ query: PostgresQuery) async throws {
        _ = try await base.pool.query(query).collect()
    }

    func prepare() async throws {
        try await execute("""
            INSERT INTO public.products(facility_id,id,kind,name,published,currency,unit_price_minor)
            VALUES (\(facility),\(shared),'shared_sauna','Synthetic shared sauna',true,'JPY',200),
                   (\(facility),\(stay),'overnight_tent','Synthetic overnight tent',true,'JPY',500)
            """)
        try await execute("""
            INSERT INTO public.product_offerings(facility_id,product_id,kind,capacity,
                minimum_duration_minutes,maximum_duration_minutes,minimum_nights,maximum_nights)
            VALUES (\(facility),\(shared),'shared_sauna',6,60,240,0,0),
                   (\(facility),\(stay),'overnight_tent',6,60,4320,1,3)
            """)
        try await execute("""
            INSERT INTO public.product_sales_rules(facility_id,product_id,kind,slot_minutes,check_in_minute,check_out_minute)
            VALUES (\(facility),\(shared),'shared_sauna',60,NULL,NULL),
                   (\(facility),\(stay),'overnight_tent',NULL,900,600)
            """)
        try await execute("""
            INSERT INTO public.product_openings(facility_id,product_id,opens_at,closes_at)
            SELECT facility_id,product_id,'2100-01-01 00:00Z'::timestamptz + n * interval '24 hours',
                   '2100-01-01 09:00Z'::timestamptz + n * interval '24 hours'
            FROM public.product_sales_rules CROSS JOIN generate_series(0,3) AS n WHERE facility_id=\(facility)
            """)
        try await execute("""
            INSERT INTO public.inventory_resources(facility_id,kind,name,capacity,enabled)
            VALUES (\(facility),'sauna','Sauna',4,true),(\(facility),'tent','First',6,true),(\(facility),'tent','Second',6,true)
            """)
        try await execute("""
            INSERT INTO public.inventory_product_resources(facility_id,product_id,product_kind,resource_id,resource_kind)
            SELECT o.facility_id,o.product_id,o.kind,r.id,r.kind
            FROM public.product_offerings o JOIN public.inventory_resources r ON r.facility_id=o.facility_id
            WHERE o.facility_id=\(facility) AND r.kind=CASE WHEN o.kind='shared_sauna' THEN 'sauna' ELSE 'tent' END
            """)
    }

    func cleanup() async throws {
        try await execute("DELETE FROM public.checkout_refund_history WHERE facility_id=\(facility)")
        try await execute("DELETE FROM public.checkout_event_receipts WHERE facility_id=\(facility)")
        try await execute("DELETE FROM public.checkout_completion_observations WHERE facility_id=\(facility)")
        try await execute("DELETE FROM public.checkout_refund_evidence WHERE facility_id=\(facility)")
        try await execute("""
            WITH removed AS (DELETE FROM public.refund_bindings WHERE facility_id=\(facility))
            DELETE FROM public.checkout_attempts WHERE facility_id=\(facility)
            """)
        try await execute("DELETE FROM public.booking_messages WHERE facility_id=\(facility)")
        try await execute("DELETE FROM public.booking_conversations WHERE facility_id=\(facility)")
        try await execute("DELETE FROM public.reservation_item_positions WHERE facility_id=\(facility)")
        try await execute("DELETE FROM public.reservation_holds WHERE facility_id=\(facility)")
        try await execute("DELETE FROM public.reservation_items WHERE facility_id=\(facility)")
        try await execute("DELETE FROM public.reservation_cancellation_terms WHERE facility_id=\(facility)")
        try await execute("DELETE FROM public.facility_cancellation_policies WHERE facility_id IN (\(facility),\(base.facilityB))")
        try await execute("DELETE FROM public.reservations WHERE facility_id=\(facility)")
        try await execute("DELETE FROM public.inventory_hold_expirations WHERE facility_id=\(facility)")
        try await execute("DELETE FROM public.inventory_hold_claims WHERE facility_id=\(facility)")
        try await execute("DELETE FROM public.inventory_claims WHERE facility_id IN (\(facility),\(base.facilityB))")
        try await execute("DELETE FROM public.inventory_holds WHERE facility_id=\(facility)")
        try await execute("DELETE FROM public.cart_quote_items WHERE facility_id=\(facility)")
        try await execute("DELETE FROM public.cart_quotes WHERE facility_id=\(facility)")
        try await execute("DELETE FROM public.inventory_block_releases WHERE facility_id IN (\(facility),\(base.facilityB))")
        try await execute("DELETE FROM public.inventory_block_registrations WHERE facility_id IN (\(facility),\(base.facilityB))")
        try await execute("DELETE FROM public.inventory_blocks WHERE facility_id IN (\(facility),\(base.facilityB))")
        try await execute("DELETE FROM public.inventory_product_resources WHERE facility_id IN (\(facility),\(base.facilityB))")
        try await execute("DELETE FROM public.inventory_resources WHERE facility_id IN (\(facility),\(base.facilityB))")
        for table in ["product_settings_changes", "product_rule_changes", "product_day_changes", "product_schedule_changes"] {
            try await execute(.init(unsafeSQL: "DELETE FROM public.\(table) WHERE facility_id=$1", binds: {
                var binds = PostgresBindings(); binds.append(facility); return binds
            }()))
        }
        try await execute("DELETE FROM public.product_openings WHERE facility_id=\(facility)")
        try await execute("DELETE FROM public.product_sales_rules WHERE facility_id=\(facility)")
        try await execute("DELETE FROM public.product_price_changes WHERE facility_id IN (\(facility),\(base.facilityB))")
    }

    func checkRows(quotes: Int, items: Int) async throws {
        let rows = try await base.pool.query("""
            SELECT (SELECT count(*) FROM public.cart_quotes WHERE facility_id=\(facility)),
                   (SELECT count(*) FROM public.cart_quote_items WHERE facility_id=\(facility)),
                   (SELECT count(*) FROM public.inventory_claims WHERE facility_id=\(facility))
            """)
        var counts: [[Int]] = []
        for try await (q, i, held) in rows.decode((Int, Int, Int).self) { counts.append([q, i, held]) }
        #expect(counts == [[quotes, items, 0]])
    }

    func waitForExpiryBehindSessionLock(
        watch: @escaping @Sendable (Int32) -> PostgresQuery,
        request: @escaping @Sendable () async throws -> TestResponse
    ) async throws -> TestResponse {
        let logger = Logger(label: "CartQuoteFixture") { _ in SwiftLogNoOpLogHandler() }
        return try await withThrowingTaskGroup(of: TestResponse.self) { group in
            try await base.pool.withTransaction(logger: logger) { blocker in
                let locks = try await blocker.query("""
                    SELECT pg_backend_pid() FROM public.auth_sessions
                    WHERE token_hash=\(base.customer.token.digest) FOR UPDATE
                    """, logger: logger)
                var pids = [Int32]()
                for try await pid in locks.decode(Int32.self) { pids.append(pid) }
                let blockerPID = try #require(pids.first)
                group.addTask { try await request() }
                var waitedBeforeExpiry = false, waitedThroughExpiry = false
                let deadline = ContinuousClock.now + .seconds(6)
                while ContinuousClock.now < deadline {
                    let rows = try await base.pool.query(watch(blockerPID))
                    for try await (expired, waiting) in rows.decode((Bool, Bool).self) where waiting {
                        if expired { waitedThroughExpiry = true } else { waitedBeforeExpiry = true }
                    }
                    if waitedThroughExpiry { break }
                    try await Task.sleep(for: .milliseconds(30))
                }
                #expect(waitedBeforeExpiry)
                #expect(waitedThroughExpiry)
            }
            let result = try await group.next()
            return try #require(result)
        }
    }

    func customer(for user: UUID) async throws -> SessionGrant {
        let rows = try await base.pool.query("SELECT id FROM public.passkey_credentials WHERE user_id=\(user)")
        var credentials = [Data]()
        for try await id in rows.decode(Data.self) { credentials.append(id) }
        let credential = try #require(credentials.first)
        return try await base.pool.withConnection { connection in
            try await SessionStore.issue(on: connection, userID: user, credentialID: credential,
                                         relyingParty: .customer, ttlSeconds: 300)
        }
    }

    func create(_ client: any TestClientProtocol, as customer: SessionGrant? = nil,
                payload: String? = nil) async throws -> QuoteResponse {
        let response = try await client.execute(uri: path, method: .post, headers: customerHeaders(customer ?? base.customer),
                                                body: .init(string: payload ?? body))
        return try decodeQuote(response)
    }

    func reject(_ client: any TestClientProtocol, _ status: HTTPResponse.Status,
                uri: String? = nil, headers alternate: HTTPFields? = nil, body payload: String? = nil) async throws {
        let response = try await client.execute(uri: uri ?? path, method: payload == nil ? .get : .post,
                                                headers: alternate ?? headers, body: payload.map { ByteBuffer(string: $0) })
        checkFailure(response, status)
    }
}

// Each fixture owns a separate four-connection pool. Run one fixture
// per suite at a time, keeping concurrent requests within each race.
func withCart(lifetime: Int? = 300, holdLifetime: Int? = nil, setup: TestingSetup = .live,
              checkoutGateway: (any CheckoutGateway)? = nil,
              _ body: @escaping @Sendable (CartFixture, any TestClientProtocol) async throws -> Void) async throws {
    try await withFacilityHTTPFixture { base in
        let fixture = CartFixture(base: base)
        do {
            try await fixture.prepare()
            let app = try makeApplication(configuration: .init(), api: .init(authenticationClient: base.pool,
                cartQuoteLifetimeSeconds: lifetime, inventoryHoldLifetimeSeconds: holdLifetime,
                checkoutGateway: checkoutGateway))
            try await app.test(setup) { client in try await body(fixture, client) }
        } catch {
            try await fixture.cleanup()
            throw error
        }
        try await fixture.cleanup()
    }
}

struct QuoteResponse: Decodable, Equatable {
    struct Line: Decodable, Equatable {
        let productID: UUID
        let kind, startsAt, endsAt: String
        let tents: Int
        let unitPriceMinor, units, totalMinor: String
    }
    let facilityID, quoteID: UUID
    let people: Int
    let issuedAt, expiresAt, currency, totalMinor: String
    let guaranteed: Bool
    let items: [Line]
}

private func decodeQuote(_ response: TestResponse) throws -> QuoteResponse {
    let status = response.status.code
    try #require(status == HTTPResponse.Status.ok.code, "Quote HTTP status \(status)")
    #expect(response.headers[.cacheControl] == "no-store")
    let noCookie = response.headers[.setCookie] == nil
    #expect(noCookie)
    let data = Data(response.body.readableBytesView)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(Set(object.keys) == ["facilityID","quoteID","people","issuedAt","expiresAt","currency","totalMinor","guaranteed","items"])
    for line in try #require(object["items"] as? [[String: Any]]) {
        #expect(Set(line.keys) == ["productID","kind","startsAt","endsAt","tents","unitPriceMinor","units","totalMinor"])
    }
    return try JSONDecoder().decode(QuoteResponse.self, from: data)
}

func checkFailure(_ response: TestResponse, _ status: HTTPResponse.Status) {
    #expect(response.status == status)
    #expect(response.headers[.cacheControl] == "no-store")
    #expect(response.headers[.contentType] == "application/problem+json")
    let noCookie = response.headers[.setCookie] == nil
    #expect(noCookie)
    if status == .notFound {
        let fixed = String(decoding: response.body.readableBytesView, as: UTF8.self)
            == #"{"type":"about:blank","title":"Not Found","status":404}"#
        #expect(fixed)
    }
}

@Suite(.serialized)
struct CartQuoteHTTPTests {
    @Test func serverUsesTenMinutesUnlessAnExplicitLifetimeIsConfigured() {
        #expect(ServerConfiguration.parseCartQuoteLifetime("1") == 1)
        #expect(ServerConfiguration.parseCartQuoteLifetime("86400") == 86400)
        #expect(ServerConfiguration.parseCartQuoteLifetime(nil) == 600)
        let invalid: [String?] = ["", "-1", "0", " 1", "1.0", "86401", "999999999999999999999"]
        for value in invalid {
            #expect(ServerConfiguration.parseCartQuoteLifetime(value) == nil)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func twoNightsAndNextDaySaunaUseTheSamePartyAndDoNotHoldInventory() async throws {
        try await withCart { f, client in
            let quote = try await f.create(client)
            #expect(quote.facilityID == f.facility)
            #expect(quote.people == 3)
            #expect(quote.currency == "JPY")
            #expect(quote.totalMinor == "3200")
            #expect(!quote.guaranteed)
            #expect(quote.items == [
                .init(productID: f.stay, kind: "overnight_tent", startsAt: "2100-01-01T06:00:00Z",
                      endsAt: "2100-01-03T01:00:00Z", tents: 2, unitPriceMinor: "500", units: "4", totalMinor: "2000"),
                .init(productID: f.shared, kind: "shared_sauna", startsAt: "2100-01-02T00:00:00Z",
                      endsAt: "2100-01-02T02:00:00Z", tents: 0, unitPriceMinor: "200", units: "6", totalMinor: "1200")
            ])
            let format = Date.ISO8601FormatStyle()
            let start = try format.parse(quote.issuedAt)
            let end = try format.parse(quote.expiresAt)
            #expect(end.timeIntervalSince(start) == 300)
            var readHeaders = f.headers
            readHeaders[cartCSRF] = nil
            let response = try await client.execute(uri: f.path + "/\(quote.quoteID)", method: .get, headers: readHeaders)
            let current = try decodeQuote(response)
            #expect(current == quote)
            try await f.checkRows(quotes: 1, items: 2)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func onlyTheCustomerCanReadTheirQuoteWithinItsFacilityAndSessionLifetime() async throws {
        try await withCart { f, client in
            let quote = try await f.create(client)
            let path = f.path + "/\(quote.quoteID)"
            let other = try await f.customer(for: f.base.managerID)
            try await f.reject(client, .notFound, uri: path, headers: customerHeaders(other))
            try await f.reject(client, .notFound, uri: "/facilities/\(f.base.facilityB)/cart-quotes/\(quote.quoteID)")
            try await f.reject(client, .notFound, uri: f.path + "/\(UUID())")
            try await f.reject(client, .unauthorized, uri: path, headers: [.origin: cartOrigin])
            try await f.reject(client, .forbidden, uri: path, headers: f.base.headers(f.base.manager))
            try await f.reject(client, .forbidden, headers: f.base.headers(f.base.manager), body: f.body)
            try await f.reject(client, .unauthorized, headers: customerHeaders(f.base.manager), body: f.body)
            var missing = f.headers
            missing[cartCSRF] = nil
            try await f.reject(client, .unauthorized, headers: missing, body: f.body)
            var wrong = f.headers
            wrong[cartCSRF] = other.session.csrfToken
            try await f.reject(client, .unauthorized, headers: wrong, body: f.body)
            try await f.execute("UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE user_id=\(f.base.customer.session.subject.userID)")
            try await f.reject(client, .unauthorized, uri: path)
            try await f.reject(client, .unauthorized, body: f.body)
            try await f.checkRows(quotes: 1, items: 2)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func clientPricesAndAmbiguousInputCannotCreateOrAlterAQuote() async throws {
        try await withCart { f, client in
            let tooMany = Array(repeating: f.saunaItem, count: 17).joined(separator: ",")
            for payload in [
                #"{"people":3,"items":[]}"#,
                #"{"people":3,"items":[\#(tooMany)]}"#,
                f.body.replacing(#""people":3"#, with: #""people":3,"totalMinor":"1""#),
                f.body.replacing(#""people":3"#, with: #""people":3,"pe\u006fple":3"#),
                f.body.replacing(#""people":3"#, with: #""people":0"#),
                f.body.replacing(#""tents":0"#, with: #""tents":0,"unitPriceMinor":"1""#),
                f.body.replacing(#""tents":0"#, with: #""tents":0,"t\u0065nts":0"#),
                f.body.replacing(#""tents":0"#, with: #""tents":0,"people":2"#),
                f.body.replacing(#""tents":2"#, with: #""tents":2,"facilityID":"\#(f.base.facilityB)""#),
                f.body.replacing("2100-01-02T00:00:00Z", with: "2100-01-02T00:00:01Z"),
                f.body.replacing("2100-01-02", with: "2100-02-29")
            ] {
                try await f.reject(client, .badRequest, body: payload)
            }
            try await f.reject(client, .badRequest, uri: f.path + "?totalMinor=1", body: f.body)
            try await f.reject(client, .notFound, body: f.body.replacing(f.shared.uuidString, with: f.base.onlyB.uuidString))
            try await f.checkRows(quotes: 0, items: 0)
            let quote = try await f.create(client)
            let path = f.path + "/\(quote.quoteID)"
            try await f.reject(client, .badRequest, uri: path + "?expiresAt=2100")
            let request = try await client.execute(uri: path, method: .get, headers: f.headers, body: .init(string: "{}"))
            checkFailure(request, .badRequest)
            try await f.checkRows(quotes: 1, items: 2)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func priceDigitsSurviveBeyondJavaScriptPrecisionAndEqualTotalsCannotMaskLineChanges() async throws {
        try await withCart { f, client in
            try await f.execute("UPDATE public.products SET unit_price_minor=9007199254740993 WHERE facility_id=\(f.facility) AND id=\(f.shared)")
            let quote = try await f.create(client)
            #expect(quote.items.last?.unitPriceMinor == "9007199254740993")
            #expect(quote.items.last?.totalMinor == "54043195528445958")
            #expect(quote.totalMinor == "54043195528447958")
            try await f.execute("""
                UPDATE public.products
                SET unit_price_minor=CASE WHEN id=\(f.shared) THEN 9007199254740995 ELSE 497 END
                WHERE facility_id=\(f.facility) AND id IN (\(f.shared),\(f.stay))
                """)
            try await f.reject(client, .notFound, uri: f.path + "/\(quote.quoteID)")
            let replacement = try await f.create(client)
            #expect(replacement.totalMinor == quote.totalMinor)
            #expect(replacement.items != quote.items)
            try await f.checkRows(quotes: 2, items: 4)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func changedPricesSuspendedSalesAndExpiryInvalidateTheOriginalQuote() async throws {
        try await withCart { f, client in
            let quote = try await f.create(client)
            let path = f.path + "/\(quote.quoteID)"
            try await f.execute("UPDATE public.products SET unit_price_minor=201 WHERE facility_id=\(f.facility) AND id=\(f.shared)")
            try await f.reject(client, .notFound, uri: path)
            try await f.execute("UPDATE public.products SET unit_price_minor=200,published=false WHERE facility_id=\(f.facility) AND id=\(f.shared)")
            try await f.reject(client, .notFound, uri: path)
            try await f.reject(client, .notFound, body: f.body)
            try await f.execute("UPDATE public.products SET published=true WHERE facility_id=\(f.facility) AND id=\(f.shared)")
            try await f.execute("""
                INSERT INTO public.inventory_blocks(facility_id,starts_at,ends_at)
                VALUES (\(f.facility),'2100-01-02 00:00Z','2100-01-02 01:00Z')
                """)
            try await f.reject(client, .notFound, uri: path)
            try await f.reject(client, .notFound, body: f.body)
            try await f.execute("DELETE FROM public.inventory_blocks WHERE facility_id=\(f.facility)")
            try await f.execute("""
                UPDATE public.cart_quotes SET issued_at=date_trunc('second',statement_timestamp())-interval '5 minutes',
                    expires_at=date_trunc('second',statement_timestamp())
                WHERE facility_id=\(f.facility) AND id=\(quote.quoteID)
                """)
            try await f.reject(client, .notFound, uri: path)
            try await f.checkRows(quotes: 1, items: 2)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func quoteExpiringWhileTheFinalSessionLockIsBlockedCannotBeReturned() async throws {
        try await withCart(lifetime: 3) { f, client in
            let quote = try await f.create(client)
            let response = try await f.waitForExpiryBehindSessionLock(watch: { blockerPID in
                """
                SELECT clock_timestamp() >= expires_at,
                       EXISTS (SELECT 1 FROM pg_stat_activity
                               WHERE datname=current_database() AND usename=current_user
                                 AND wait_event_type='Lock' AND \(blockerPID)=ANY(pg_blocking_pids(pid))
                                 AND query LIKE '%public.cart_quotes%FOR SHARE%')
                FROM public.cart_quotes WHERE facility_id=\(f.facility) AND id=\(quote.quoteID)
                """
            }) {
                try await client.execute(uri: f.path + "/\(quote.quoteID)", method: .get, headers: f.headers)
            }
            checkFailure(response, .notFound)
            try await f.checkRows(quotes: 1, items: 2)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func insufficientSeatsOrTentsRejectTheEntireCart() async throws {
        try await withCart { f, client in
            try await f.reject(client, .notFound, body: f.body.replacing(#""people":3"#, with: #""people":5"#))
            try await f.reject(client, .notFound, body: f.body.replacing(#""tents":2"#, with: #""tents":3"#))
            try await f.checkRows(quotes: 0, items: 0)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func absentLifetimeNeverIssuesAQuote() async throws {
        try await withCart(lifetime: nil) { f, client in
            try await f.reject(client, .serviceUnavailable, body: f.body)
            try await f.checkRows(quotes: 0, items: 0)
        }
    }
}
