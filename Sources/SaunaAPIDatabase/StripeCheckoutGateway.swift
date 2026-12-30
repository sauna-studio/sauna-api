import Crypto
import Foundation

struct StripeCheckoutGateway: CheckoutGateway {
    private static let sessions = "/v1/checkout/sessions"
    private let transport: any StripeTransport
    private let reservationPage: String
    private let now: @Sendable () -> Date

    init(transport: any StripeTransport, reservationPage: URL, now: @escaping @Sendable () -> Date = Date.init) throws {
        guard let page = URLComponents(url: reservationPage, resolvingAgainstBaseURL: false),
              page.scheme == "https", let host = page.host, !host.isEmpty, page.port == nil,
              page.user == nil, page.password == nil, page.percentEncodedPath == "/reservations",
              page.query == nil, page.fragment == nil else { throw InventoryError.invalidInput }
        self.reservationPage = reservationPage.absoluteString
        self.transport = transport
        self.now = now
    }

    func canStart(_ terms: CheckoutTerms) -> Bool {
        Self.expirySecond(of: terms) != nil && now() < terms.expiresAt
    }

    func create(_ order: CheckoutOrder) async throws -> CheckoutSnapshot {
        let reference = try reference(for: order)
        // The 15-minute hold is shorter than Stripe's minimum of 30 minutes.
        // An explicit expire followed by a fresh read closes the session.
        let request = try StripeRequest(post: Self.sessions, idempotencyKey: order.createKey.uuidString, fields: [
            ("mode", "payment"), ("ui_mode", "hosted_page"),
            ("allowed_payment_method_types[0]", "card"), ("adaptive_pricing[enabled]", "false"),
            ("client_reference_id", reference),
            ("line_items[0][quantity]", "1"), ("line_items[0][price_data][currency]", order.currency.lowercased()),
            ("line_items[0][price_data][unit_amount]", String(order.totalMinor)),
            ("line_items[0][price_data][product_data][name]", "Sauna Studio"),
            ("success_url", reservationPage), ("cancel_url", reservationPage),
        ])
        guard canStart(order.terms) else { throw InventoryError.conflict }
        return try await send(request, order: order, reference: reference, expectedID: nil)
    }

    func retrieve(sessionID: String, for order: CheckoutOrder) async throws -> CheckoutSnapshot {
        let request = StripeRequest(get: try sessionPath(sessionID))
        return try await send(request, order: order, reference: reference(for: order), expectedID: sessionID)
    }

    func expire(sessionID: String, for order: CheckoutOrder) async throws -> CheckoutSnapshot {
        let reference = try reference(for: order)
        let request = try StripeRequest(post: sessionPath(sessionID) + "/expire",
                                        idempotencyKey: "expire-" + reference, fields: [])
        return try await send(request, order: order, reference: reference, expectedID: sessionID)
    }

    private func sessionPath(_ id: String) throws -> String {
        guard CheckoutAttempt.validID(id, prefix: "cs_test_") else { throw InventoryError.unavailable }
        return Self.sessions + "/" + id
    }

    private static func expirySecond(of terms: CheckoutTerms) -> Int64? {
        guard (1...99_999_999_999_999).contains(terms.totalMinor),
              terms.currency.utf8.count == 3, terms.currency.utf8.allSatisfy({ (65...90).contains($0) }),
              let expiry = Int64(exactly: terms.expiresAt.timeIntervalSince1970), expiry > 0 else { return nil }
        return expiry
    }

    func reference(for order: CheckoutOrder) throws -> String {
        // Lookups and refunds must still work after the deadline, so the
        // clock is not consulted here.
        guard let expiry = Self.expirySecond(of: order.terms) else { throw InventoryError.unavailable }
        // Correlate a response with the locked order after a restart without
        // putting our individual identifiers into customer-visible fields.
        let values = ["sauna-checkout-v1", order.facilityID.uuidString, order.reservationID.uuidString,
                      order.createKey.uuidString, order.currency, String(order.totalMinor), String(expiry)]
        let digest = SHA256.hash(data: Data(values.joined(separator: "|").utf8))
        return Data(digest).base64EncodedString()
            .replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }

    func verifyPayment(sessionID: String, paymentID: String, order: CheckoutOrder,
                       createdBetween: ClosedRange<Int64>, forCancellation: Bool = false) async throws {
        let snapshot = try await send(StripeRequest(get: sessionPath(sessionID)), order: order,
            reference: reference(for: order), expectedID: sessionID, createdBetween: createdBetween,
            cancellationPayment: forCancellation ? paymentID : nil)
        guard case .paid(let id, _) = snapshot.state, id.utf8.elementsEqual(paymentID.utf8) else {
            throw InventoryError.unavailable
        }
    }

    private func send(_ request: StripeRequest, order: CheckoutOrder, reference: String,
                      expectedID: String?, listed: ListedSession? = nil,
                      createdBetween: ClosedRange<Int64>? = nil,
                      cancellationPayment: String? = nil) async throws -> CheckoutSnapshot {
        let session = try await transport.decode(request, as: Session.self,
            unsignedIntegersAt: [["amount_total"], ["created"], ["expires_at"]])
        if let cancellationPayment, let actual = session.payment_intent.value,
           !actual.utf8.elementsEqual(cancellationPayment.utf8) {
            throw CancellationRefundStop.conflict
        }
        guard session.object == "checkout.session", !session.livemode, session.mode == "payment",
              session.ui_mode == "hosted_page", session.payment_method_types == ["card"],
              session.allowed_payment_method_types == ["card"], !session.adaptive_pricing.enabled,
              // Our page may move while old refunds are still looked up. The reference and the IDs bind the order.
              cancellationPayment != nil || (session.success_url.utf8.elementsEqual(reservationPage.utf8)
                  && session.cancel_url.utf8.elementsEqual(reservationPage.utf8)),
              session.client_reference_id.utf8.elementsEqual(reference.utf8),
              CheckoutAttempt.validID(session.id, prefix: "cs_test_"),
              expectedID == nil || session.id == expectedID,
              session.amount_total == order.totalMinor, session.currency.utf8.elementsEqual(order.currency.lowercased().utf8),
              session.created > 0, session.expires_at >= session.created,
              createdBetween?.contains(session.created) != false else {
            if cancellationPayment != nil { throw CancellationRefundStop.conflict }
            throw InventoryError.unavailable
        }
        var state = try session.state()
        if let listed {
            guard session.created == listed.created else { throw InventoryError.unavailable }
            // An older GET must not turn a completed checkout into an
            // expirable or releasable one. Only the GET can supply a payment ID.
            if listed.indicatesCompletion {
                switch state {
                case .open, .expiredUnpaid: state = .paymentUnresolved
                case .paymentUnresolved, .paid, .unknown: break
                }
            }
        }
        return .init(order: order, sessionID: session.id, liveMode: false, state: state)
    }

    private struct Session: Decodable {
        struct Pricing: Decodable { let enabled: Bool }
        // A missing property cannot establish that creating another session
        // from an expired link is disabled.
        struct RequiredNull: Decodable {
            init(from decoder: any Decoder) throws {
                guard try decoder.singleValueContainer().decodeNil() else { throw InventoryError.unavailable }
            }
        }
        struct RequiredNullableString: Decodable {
            let value: String?
            init(from decoder: any Decoder) throws {
                let container = try decoder.singleValueContainer()
                value = container.decodeNil() ? nil : try container.decode(String.self)
            }
        }
        let id, object, mode, ui_mode, status, payment_status, currency, client_reference_id: String
        let success_url, cancel_url: String
        let amount_total, created, expires_at: Int64
        let livemode: Bool
        let allowed_payment_method_types, payment_method_types: [String]
        let adaptive_pricing: Pricing
        let after_expiration, recovered_from: RequiredNull
        let url, payment_intent: RequiredNullableString

        func state() throws -> CheckoutSnapshot.State {
            switch (status, payment_status) {
            case ("open", "unpaid"):
                guard (1_800...86_400).contains(expires_at - created) else { throw InventoryError.unavailable }
                return .open(url: url.value)
            case ("expired", "unpaid"):
                guard expires_at - created <= 86_400, url.value == nil else { throw InventoryError.unavailable }
                if let id = payment_intent.value, !CheckoutAttempt.validID(id, prefix: "pi_") {
                    throw InventoryError.unavailable
                }
                return .expiredUnpaid
            case ("complete", "unpaid"):
                return .paymentUnresolved
            case ("complete", "paid"):
                guard let id = payment_intent.value, CheckoutAttempt.validID(id, prefix: "pi_") else {
                    return .paymentUnresolved
                }
                // Session creation, delivery and expiration times are not the
                // instant of successful payment.
                return .paid(paymentID: id, paidAt: nil)
            default: throw InventoryError.unavailable
            }
        }
    }

    func findRefund(for target: CheckoutRefundTarget,
                    onRefund: @escaping @Sendable () async throws -> Void) async throws -> CheckoutRefundLookup {
        try await StripeRefunds(transport: transport, target: target, orderReference: reference(for: target.order))
            .find(using: self, onRefund: onRefund)
    }

    func retrieveRefund(refundID: String, for target: CheckoutRefundTarget) async throws -> CheckoutRefund {
        try await StripeRefunds(transport: transport, target: target, orderReference: reference(for: target.order))
            .retrieve(id: refundID)
    }
}

extension StripeCheckoutGateway {
    private struct ListedSession: Decodable {
        let id, object, payment_status: String
        let client_reference_id, status: Session.RequiredNullableString
        let created: Int64
        let livemode: Bool

        var indicatesCompletion: Bool { status.value == "complete" || payment_status == "paid" }

        func inScope(since start: Int64) -> Bool {
            object == "checkout.session" && !livemode && created >= start
                && CheckoutAttempt.validID(id, prefix: "cs_test_")
        }

        func matches(_ reference: String) -> Bool {
            client_reference_id.value?.utf8.elementsEqual(reference.utf8) == true
        }
    }

    private struct SessionPage: Decodable {
        let object, url: String
        let has_more: Bool
        let data: [ListedSession]
    }

    func recover(_ order: CheckoutOrder, createdAt: Date,
                 onCompletion: @Sendable () async throws -> Void) async throws -> CheckoutSnapshot? {
        let reference = try reference(for: order)
        guard let start = Int64(exactly: createdAt.timeIntervalSince1970.rounded(.down)),
              start > 0, createdAt < order.expiresAt else { throw InventoryError.unavailable }
        let limit = 10
        let query = Self.sessions + "?created%5Bgte%5D=\(start)&limit=\(limit)"
        var cursor = ""
        var seen = Set<String>()
        var newest = Int64.max
        var candidate: ListedSession?
        for _ in 0..<8 {
            let page = try await transport.decode(StripeRequest(get: query + cursor), as: SessionPage.self,
                maximumBytes: 262_144, unsignedIntegersAt: [["data", "created"]])
            guard page.object == "list", page.url == Self.sessions, page.data.count <= limit,
                  !page.data.isEmpty || (cursor.isEmpty && !page.has_more) else {
                throw InventoryError.unavailable
            }
            // A repeated ID can itself carry the first evidence of payment.
            // Preserve the signal even if uniqueness cannot be established.
            if page.data.contains(where: { $0.inScope(since: start) && $0.matches(reference) && $0.indicatesCompletion }) {
                try await onCompletion()
                try Task.checkCancellation()
            }
            for item in page.data {
                guard item.inScope(since: start), seen.insert(item.id).inserted, item.created <= newest else {
                    throw InventoryError.unavailable
                }
                newest = item.created
                guard item.matches(reference) else { continue }
                guard candidate == nil, let status = item.status.value,
                      ["open", "complete", "expired"].contains(status),
                      ["paid", "unpaid"].contains(item.payment_status) else { throw InventoryError.unavailable }
                candidate = item
            }
            if !page.has_more {
                guard let candidate else { return nil }
                let request = StripeRequest(get: try sessionPath(candidate.id))
                return try await send(request, order: order, reference: reference,
                                      expectedID: candidate.id, listed: candidate)
            }
            guard let last = page.data.last else { throw InventoryError.unavailable }
            cursor = "&starting_after=" + last.id
        }
        // An incomplete search cannot establish that the match is unique.
        throw InventoryError.unavailable
    }
}
