import Crypto
import Foundation
import SaunaAPIIdentity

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
        guard now() < order.expiresAt else { throw InventoryError.conflict }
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

    private func reference(for order: CheckoutOrder) throws -> String {
        guard (1...99_999_999_999_999).contains(order.totalMinor),
              order.currency.utf8.count == 3, order.currency.utf8.allSatisfy({ (65...90).contains($0) }),
              let expiry = Int64(exactly: order.expiresAt.timeIntervalSince1970), expiry > 0 else {
            throw InventoryError.unavailable
        }
        // Correlate a response with the locked order after a restart without
        // putting our individual identifiers into customer-visible fields.
        let values = ["sauna-checkout-v1", order.facilityID.uuidString, order.reservationID.uuidString,
                      order.createKey.uuidString, order.currency, String(order.totalMinor), String(expiry)]
        let digest = SHA256.hash(data: Data(values.joined(separator: "|").utf8))
        return Data(digest).base64EncodedString()
            .replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }

    private func send(_ request: StripeRequest, order: CheckoutOrder, reference: String,
                      expectedID: String?) async throws -> CheckoutSnapshot {
        do {
            try Task.checkCancellation()
            let response = try await transport.send(request)
            try Task.checkCancellation()
            guard response.status == 200 else { throw InventoryError.unavailable }
            try rejectDuplicateJSONProperties(response.body, unsignedIntegersAt: [["amount_total"], ["created"], ["expires_at"]])
            let session = try JSONDecoder().decode(Session.self, from: response.body)
            guard session.object == "checkout.session", !session.livemode, session.mode == "payment",
                  session.ui_mode == "hosted_page", session.payment_method_types == ["card"],
                  session.allowed_payment_method_types == ["card"], !session.adaptive_pricing.enabled,
                  session.success_url.utf8.elementsEqual(reservationPage.utf8),
                  session.cancel_url.utf8.elementsEqual(reservationPage.utf8),
                  session.client_reference_id.utf8.elementsEqual(reference.utf8),
                  CheckoutAttempt.validID(session.id, prefix: "cs_test_"),
                  expectedID == nil || session.id == expectedID,
                  session.amount_total == order.totalMinor, session.currency.utf8.elementsEqual(order.currency.lowercased().utf8),
                  session.created > 0, session.expires_at >= session.created else {
                throw InventoryError.unavailable
            }
            return .init(order: order, sessionID: session.id, liveMode: false, state: try session.state())
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            // Neither upstream errors nor decoder diagnostics are safe to log.
            throw InventoryError.unavailable
        }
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

    // No search or refund transport is configured. In particular, a missing
    // refund lookup must never be mistaken for permission to issue a refund.
    func recover(_ order: CheckoutOrder) async throws -> CheckoutSnapshot? { throw InventoryError.unavailable }
    func findRefund(key: UUID) async throws -> CheckoutRefund? { throw InventoryError.unavailable }
    func refund(paymentID: String, currency: String, amountMinor: Int64, key: UUID) async throws -> CheckoutRefund {
        throw InventoryError.unavailable
    }
    func retrieveRefund(refundID: String) async throws -> CheckoutRefund { throw InventoryError.unavailable }
}
