import Foundation
@testable import SaunaAPIDatabase
import Testing

actor StripeSessionFixture: StripeTransport {
    enum Status: Sendable { case open, expired, paid, processing }
    enum Listing: Sendable {
        case candidate(Status, id: String? = nil)
        case other(String, created: Int64 = 2_000_000_000)
    }
    enum Reply: Sendable {
        case session(Status, replacing: String = "", with: String = "")
        case list([Listing], more: Bool = false, replacing: String = "", with: String = "", padding: Int = 0)
        case error(Int), disconnected, cancelled, validBody(status: Int, bytes: Int)
    }
    enum Failure: Error { case unexpectedRequest, lostReply }
    static let page = "https://book.sauna.test/reservations"
    static let sessions = "/v1/checkout/sessions"
    static let knownReference = "9vjWYrDkn7POXfLa63RCvt9JoF7_I9e0155GjCHO8GU"
    let id: String
    let paymentID: String
    nonisolated var url: String { "https://checkout.stripe.com/c/pay/" + id + "#synthetic-fragment" }
    private var replies: [Reply]
    private var onRead: (@Sendable () async throws -> Void)?
    private var onList: (@Sendable () async throws -> Void)?
    private var reference: String
    private(set) var requests: [StripeRequest] = []

    init(_ replies: [Reply], id: String = "cs_test_" + UUID().uuidString,
         paymentID: String = "pi_" + UUID().uuidString, reference: String = knownReference) {
        self.replies = replies
        self.id = id
        self.paymentID = paymentID
        self.reference = reference
    }

    nonisolated func gateway(now: @escaping @Sendable () -> Date = Date.init) throws -> StripeCheckoutGateway {
        try StripeCheckoutGateway(transport: self, reservationPage: URL(string: Self.page)!, now: now)
    }

    func whenReading(_ operation: @escaping @Sendable () async throws -> Void) { onRead = operation }
    func whenListing(_ operation: @escaping @Sendable () async throws -> Void) { onList = operation }

    func send(_ request: StripeRequest) async throws -> StripeResponse {
        requests.append(request)
        guard !replies.isEmpty else { throw Failure.unexpectedRequest }
        if request.method == .post && request.path == Self.sessions {
            let fields = String(decoding: request.body, as: UTF8.self).split(separator: "&")
            guard let value = fields.first(where: { $0.hasPrefix("client_reference_id=") }) else {
                throw Failure.unexpectedRequest
            }
            reference = String(value.dropFirst("client_reference_id=".count))
        }
        let reply = replies.removeFirst()
        if request.method == .get, request.path.hasPrefix(Self.sessions + "?"), let onList {
            self.onList = nil
            try await onList()
        }
        if request.method == .get, request.path == Self.sessions + "/" + id, let onRead {
            self.onRead = nil
            try await onRead()
        }
        switch reply {
        case .disconnected: throw Failure.lostReply
        case .cancelled: throw CancellationError()
        case .error(let status): return .init(status: status, body: Data("synthetic-payment-error".utf8))
        case .validBody(let status, let bytes):
            var data = Data(sessionBody(.expired).utf8)
            guard data.count <= bytes else { throw Failure.unexpectedRequest }
            data.append(Data(repeating: 32, count: bytes - data.count))
            return .init(status: status, body: data)
        case .list(let items, let more, let original, let replacement, let padding):
            let data = items.map { item in
                switch item {
                case .candidate(let kind, let otherID): sessionBody(kind).replacing(id, with: otherID ?? id)
                case .other(let otherID, let created):
                    """
                    {"id":"\(otherID)","object":"checkout.session","livemode":false,"created":\(created),
                     "client_reference_id":null,"amount_total":null,"status":null,"payment_status":"no_payment_required",
                     "customer_details":{"name":"ignored"}}
                    """
                }
            }.joined(separator: ",")
            let list = """
            {"object":"list","url":"\(Self.sessions)","data":[\(data)],"has_more":\(more)}
            """
            var body = try dataForReply(list, original, replacement)
            if padding > body.count { body.append(Data(repeating: 32, count: padding - body.count)) }
            return .init(status: 200, body: body)
        case .session(let kind, let original, let replacement):
            return .init(status: 200, body: try dataForReply(sessionBody(kind), original, replacement))
        }
    }

    private func dataForReply(_ body: String, _ original: String, _ replacement: String) throws -> Data {
        guard !original.isEmpty else { return Data(body.utf8) }
        guard body.contains(original) else {
            Issue.record("Missing fixture field")
            throw Failure.unexpectedRequest
        }
        return Data(body.replacing(original, with: replacement).utf8)
    }

    func sessionBody(_ kind: Status, created: Int64 = 2_000_000_000, amount: Int64 = 3200) -> String {
        let status = switch kind {
        case .open: "open"
        case .expired: "expired"
        case .paid, .processing: "complete"
        }
        let intent = kind == .paid ? "\"\(paymentID)\"" : "null"
        let link = kind == .open ? "\"\(url)\"" : "null"
        return """
        {"id":"\(id)","object":"checkout.session","livemode":false,"mode":"payment",
         "ui_mode":"hosted_page","allowed_payment_method_types":["card"],"payment_method_types":["card"],
         "adaptive_pricing":{"enabled":false},"after_expiration":null,"recovered_from":null,
         "client_reference_id":"\(reference)","success_url":"\(Self.page)","cancel_url":"\(Self.page)",
         "created":\(created),"expires_at":\(created + 86_400),"amount_total":\(amount),"currency":"jpy",
         "payment_status":"\(kind == .paid ? "paid" : "unpaid")","payment_intent":\(intent),
         "status":"\(status)","url":\(link)}
        """
    }
}

func fixtureOrder(
    facility: String = "11111111-1111-4111-8111-111111111111",
    booking: String = "22222222-2222-4222-8222-222222222222",
    key: String = "33333333-3333-4333-8333-333333333333",
    currency: String = "JPY", total: Int64 = 3200, expiry: Double = 2_000_000_900
) -> CheckoutOrder {
    CheckoutOrder(facilityID: UUID(uuidString: facility)!, reservationID: UUID(uuidString: booking)!,
                  currency: currency, totalMinor: total, expiresAt: Date(timeIntervalSince1970: expiry),
                  createKey: UUID(uuidString: key)!)
}

func expectUnavailable(_ operation: () async throws -> Void) async {
    do { try await operation(); Issue.record("An untrusted response was accepted") }
    catch { #expect(error as? InventoryError == .unavailable) }
}

struct StripeCheckoutGatewayTests {
    @Test func frozenFormAndVersionUseOnlyTheServerOrderAndStableKeys() async throws {
        let transport = StripeSessionFixture([.disconnected, .session(.open), .session(.open), .session(.expired)])
        let order = fixtureOrder()
        let gateway = try transport.gateway(now: { Date(timeIntervalSince1970: 2_000_000_000) })
        await expectUnavailable { _ = try await gateway.create(order) }
        let session = try await transport.gateway(now: { Date(timeIntervalSince1970: 2_000_000_010) }).create(order)
        guard case .open(let link) = session.state else { Issue.record("Missing open session"); return }
        let correct = session.order == order && session.sessionID == transport.id && link == transport.url
        #expect(correct)
        _ = try await gateway.retrieve(sessionID: transport.id, for: order)
        _ = try await gateway.expire(sessionID: transport.id, for: order)
        let requests = await transport.requests
        try #require(requests.count == 4)
        let expected = [
            "mode=payment", "ui_mode=hosted_page", "allowed_payment_method_types%5B0%5D=card",
            "adaptive_pricing%5Benabled%5D=false", "client_reference_id=" + StripeSessionFixture.knownReference,
            "line_items%5B0%5D%5Bquantity%5D=1", "line_items%5B0%5D%5Bprice_data%5D%5Bcurrency%5D=jpy",
            "line_items%5B0%5D%5Bprice_data%5D%5Bunit_amount%5D=3200",
            "line_items%5B0%5D%5Bprice_data%5D%5Bproduct_data%5D%5Bname%5D=Sauna%20Studio",
            "success_url=https%3A%2F%2Fbook.sauna.test%2Freservations",
            "cancel_url=https%3A%2F%2Fbook.sauna.test%2Freservations",
        ].joined(separator: "&")
        for create in requests.prefix(2) {
            let matches = create.method == .post && create.path == StripeSessionFixture.sessions
                && create.headers == ["Stripe-Version": "2026-12-16.endive",
                                      "Content-Type": "application/x-www-form-urlencoded",
                                      "Idempotency-Key": order.createKey.uuidString]
                && create.body == Data(expected.utf8)
            #expect(matches)
        }
        let path = StripeSessionFixture.sessions + "/" + transport.id
        let get = requests[2], expire = requests[3]
        let readOnly = get.method == .get && get.path == path && get.body.isEmpty
            && get.headers == ["Stripe-Version": "2026-12-16.endive"]
        let separateKey = expire.method == .post && expire.path == path + "/expire" && expire.body.isEmpty
            && expire.headers["Stripe-Version"] == "2026-12-16.endive"
            && expire.headers["Idempotency-Key"] == "expire-" + StripeSessionFixture.knownReference
        #expect(readOnly)
        #expect(separateKey)
        for value: any CustomStringConvertible in [requests[0], session, order, session.state,
            StripeResponse(status: 200, body: Data(transport.url.utf8)),
            CheckoutLink(checkoutURL: transport.url, expiresAt: order.expiresAt)] {
            let hidden = [String(describing: value), String(reflecting: value)].allSatisfy {
                $0.contains("<redacted>") && !$0.contains(transport.id) && !$0.contains(order.createKey.uuidString)
            }
            #expect(hidden)
        }
    }

    @Test func invalidOrdersAndPathsNeverReachTransport() async throws {
        let transport = StripeSessionFixture([])
        let gateway = try transport.gateway(now: { Date(timeIntervalSince1970: 2_000_000_900) })
        let earlier = try transport.gateway(now: { Date(timeIntervalSince1970: 2_000_000_000) })
        for invalid in [fixtureOrder(total: 0), fixtureOrder(total: -1), fixtureOrder(total: 100_000_000_000_000),
                        fixtureOrder(currency: "jpy"), fixtureOrder(currency: "\u{212A}RW"),
                        fixtureOrder(expiry: .infinity), fixtureOrder(expiry: .nan),
                        fixtureOrder(expiry: 2_000_000_900.5), fixtureOrder(expiry: 1e30)] {
            #expect(!earlier.canStart(invalid.terms))
            await expectUnavailable { _ = try await gateway.create(invalid) }
            await expectUnavailable { _ = try await gateway.retrieve(sessionID: transport.id, for: invalid) }
        }
        for invalid in ["cs_live_x", "cs_test_", "cs_test_a/b", "cs_test_x?", "cs_test_..", "cs_test_x%00",
                        "cs_test_a\n", "cs_test_\u{212A}", "cs_test_" + String(repeating: "a", count: 248)] {
            await expectUnavailable { _ = try await gateway.retrieve(sessionID: invalid, for: fixtureOrder()) }
            await expectUnavailable { _ = try await gateway.expire(sessionID: invalid, for: fixtureOrder()) }
        }
        for seconds in [2_000_000_899, 2_000_000_900] {
            #expect(!gateway.canStart(fixtureOrder(expiry: Double(seconds)).terms))
            await #expect(throws: InventoryError.conflict) {
                _ = try await gateway.create(fixtureOrder(expiry: Double(seconds)))
            }
        }
        for page in ["http://book.sauna.test/reservations", "https://user@book.sauna.test/reservations",
                     "https://book.sauna.test/reservations?next=/", "https://book.sauna.test/other"] {
            #expect(throws: InventoryError.invalidInput) {
                try StripeCheckoutGateway(transport: transport, reservationPage: URL(string: page)!)
            }
        }
        #expect(await transport.requests.isEmpty)
    }

    @Test func maximumUnitAmountIsSentExactlyAndOpenExpiryIsBounded() async throws {
        let transport = StripeSessionFixture([
            .session(.open, replacing: "\"amount_total\":3200", with: "\"amount_total\":99999999999999"),
            .session(.open, replacing: "2000086400", with: "2000001800"),
            .session(.open, replacing: "2000086400", with: "2000001799"),
            .session(.open, replacing: "2000086400", with: "2000086401"),
        ])
        let gateway = try transport.gateway(now: { Date(timeIntervalSince1970: 2_000_000_000) })
        _ = try await gateway.create(fixtureOrder(total: 99_999_999_999_999))
        let request = try #require(await transport.requests.first)
        let exact = String(decoding: request.body, as: UTF8.self).contains("unit_amount%5D=99999999999999&")
        #expect(exact)
        _ = try await gateway.create(fixtureOrder())
        for _ in 0..<2 {
            await expectUnavailable { _ = try await gateway.create(fixtureOrder()) }
        }
        #expect(await transport.requests.count == 4)
    }

    @Test func termsAreAcceptedUpToTheAmountLimitAndBeforeTheDeadlineWithoutARequest() async throws {
        let transport = StripeSessionFixture([])
        let gateway = try transport.gateway(now: { Date(timeIntervalSince1970: 2_000_000_899) })
        for total: Int64 in [1, 3200, 99_999_999_999_999] {
            #expect(gateway.canStart(fixtureOrder(total: total).terms))
        }
        #expect(!gateway.canStart(fixtureOrder(total: 100_000_000_000_000).terms))
        let hidden = String(reflecting: fixtureOrder().terms) == "CheckoutTerms(<redacted>)"
        #expect(hidden)
        #expect(await transport.requests.isEmpty)
    }

    @Test func responsesMustMatchEveryPartOfTheOriginalOrderAndSession() async throws {
        for wrong in [fixtureOrder(facility: UUID().uuidString), fixtureOrder(booking: UUID().uuidString),
                      fixtureOrder(key: UUID().uuidString), fixtureOrder(expiry: 2_000_000_899),
                      fixtureOrder(total: 3201), fixtureOrder(currency: "USD")] {
            let transport = StripeSessionFixture([.session(.expired)])
            await expectUnavailable { _ = try await transport.gateway().retrieve(sessionID: transport.id, for: wrong) }
        }
        let mismatch = StripeSessionFixture([.session(.expired), .session(.expired)])
        await expectUnavailable { _ = try await mismatch.gateway().retrieve(sessionID: "cs_test_other", for: fixtureOrder()) }
        await expectUnavailable { _ = try await mismatch.gateway().expire(sessionID: "cs_test_other", for: fixtureOrder()) }
        for (before, after) in [
            ("3200", "3199"), ("3200", "-3200"), ("3200", "3200.00000000000000001"),
            ("3200", "3.2e3"), ("3200", "\"3200\""), ("3200", "3200,\"amount_\\u0074otal\":3200"),
            ("\"jpy\"", "\"JPY\""), ("\"jpy\"", "\"usd\""), ("\"jpy\"", "\"jp\\u0000\""),
            ("\"livemode\":false", "\"livemode\":true"), ("\"checkout.session\"", "\"payment_intent\""),
            ("\"hosted_page\"", "\"embedded_page\""), ("\"payment\"", "\"setup\""),
            ("\"payment_method_types\":[\"card\"]", "\"payment_method_types\":[\"link\"]"),
            ("\"enabled\":false", "\"enabled\":true"), ("\"unpaid\"", "\"no_payment_required\""),
            ("\"unpaid\"", "\"paid\""), ("\"expired\"", "\"other\""),
            ("\"expires_at\":2000086400", "\"expires_at\":1"), ("\"created\":2000000000", "\"created\":0"),
            ("\"url\":null", "\"url\":null,\"url\":null"),
            ("\"success_url\":\"https://book.", "\"success_url\":\"https://other."),
            (StripeSessionFixture.knownReference, "another-reference"),
        ] {
            let transport = StripeSessionFixture([.session(.expired, replacing: before, with: after)])
            await expectUnavailable { _ = try await transport.gateway().retrieve(sessionID: transport.id, for: fixtureOrder()) }
        }
    }

    @Test func incompletePaymentEvidenceNeverSuppliesAPaymentTime() async throws {
        let transport = StripeSessionFixture([.session(.paid), .session(.processing), .cancelled])
        let gateway = try transport.gateway()
        let paid = try await gateway.retrieve(sessionID: transport.id, for: fixtureOrder())
        guard case .paid(let id, nil) = paid.state else { Issue.record("Expected payment without settlement time"); return }
        let correct = id == transport.paymentID
        #expect(correct)
        let pending = try await gateway.retrieve(sessionID: transport.id, for: fixtureOrder())
        guard case .paymentUnresolved = pending.state else { Issue.record("Expected unresolved payment"); return }
        await #expect(throws: CancellationError.self) {
            _ = try await gateway.retrieve(sessionID: transport.id, for: fixtureOrder())
        }
        #expect(await transport.requests.count == 3)
    }

    @Test func responseStatusAndByteLimitApplyIndependentlyOfTheJSONFields() async throws {
        let failures: [StripeSessionFixture.Reply] = [201, 302, 400, 429, 500].map {
            .validBody(status: $0, bytes: 65_536)
        } + [.validBody(status: 200, bytes: 65_537)]
        let transport = StripeSessionFixture([.validBody(status: 200, bytes: 65_536)] + failures)
        let gateway = try transport.gateway()
        let result = try await gateway.retrieve(sessionID: transport.id, for: fixtureOrder())
        guard case .expiredUnpaid = result.state else { Issue.record("Valid control failed"); return }
        for _ in failures {
            await expectUnavailable { _ = try await gateway.retrieve(sessionID: transport.id, for: fixtureOrder()) }
        }
        #expect(await transport.requests.count == failures.count + 1)
    }

    @Test func onlyAnExplicitlyUnpaidClosedSessionCanReleaseAfterEarlyExpiration() async throws {
        let transport = StripeSessionFixture([
            .session(.expired, replacing: "2000086400", with: "2000000900"),
            .session(.expired, replacing: "2000086400", with: "2000000900"),
        ])
        let gateway = try transport.gateway()
        let order = fixtureOrder()
        _ = try await gateway.expire(sessionID: transport.id, for: order)
        let result = try await gateway.retrieve(sessionID: transport.id, for: order)
        guard case .expiredUnpaid = result.state else { Issue.record("Expected verified expiry"); return }
    }

    @Test func inconsistentOrMalformedExpiryCannotAuthorizeRelease() async throws {
        for (before, after) in [
            ("2000000000", "2e9"), ("2000000000", "2000000000.0"),
            ("2000086400", "2000086400.00000001"), ("2000086400", "20000864e2"),
            ("2000086400", "2000086401"), ("2000086400", "9223372036854775807"),
            ("\"payment_intent\":null,", ""), (",\"url\":null", ""),
            ("\"after_expiration\":null,", ""), ("\"recovered_from\":null,", ""),
            ("\"after_expiration\":null", "\"after_expiration\":{\"recovery\":{\"enabled\":true}}"),
            ("\"recovered_from\":null", "\"recovered_from\":\"cs_test_other\""),
            ("\"url\":null", "\"url\":\"https://checkout.stripe.com/c/pay/cs_test_active\""),
            ("\"payment_intent\":null", "\"payment_intent\":\"malformed\""),
            ("\"allowed_payment_method_types\":[\"card\"]", "\"allowed_payment_method_types\":[\"card\",\"link\"]"),
        ] {
            let transport = StripeSessionFixture([.session(.expired, replacing: before, with: after)])
            let gateway = try transport.gateway()
            await expectUnavailable { _ = try await gateway.retrieve(sessionID: transport.id, for: fixtureOrder()) }
        }
    }
}
