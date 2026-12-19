import Foundation

struct StripePaymentIntent: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let latestCharge: ChargeObservation
    let refundStatus: StripePaymentIndex.Status
    private let capture: Capture?
    var description: String { "StripePaymentIntent(<redacted>)" }
    var debugDescription: String { description }

    private struct Identity: Decodable {
        let object, id: String
        let livemode: Bool
        let latest_charge: ChargeObservation
    }

    private struct RefundAmount: Decodable {
        struct Amount: Decodable { let amount_refunded: Int64 }
        let latest_charge: Amount
    }

    private struct Capture: Decodable {
        let status, currency: String
        let amount, amount_received, amount_capturable: Int64
        let latest_charge: Charge
    }

    // A malformed field cannot erase an independent reason to stop. Only the
    // complete Capture can establish that all required flags were present.
    struct ChargeObservation: Decodable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let object, id, payment_intent: String
        let livemode: Bool
        let disputed: Bool?
        let refunds: StripePaymentIndex.Status
        var description: String { "StripePaymentIntent.ChargeObservation(<redacted>)" }
        var debugDescription: String { description }

        private enum Fields: String, CodingKey {
            case object, id, payment_intent, livemode, disputed, refunded, refunds
        }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: Fields.self)
            object = try fields.decode(String.self, forKey: .object)
            id = try fields.decode(String.self, forKey: .id)
            payment_intent = try fields.decode(String.self, forKey: .payment_intent)
            livemode = try fields.decode(Bool.self, forKey: .livemode)
            do { disputed = try fields.decode(Bool.self, forKey: .disputed) }
            catch is DecodingError { disputed = nil }
            let refunded: Bool?
            do { refunded = try fields.decode(Bool.self, forKey: .refunded) }
            catch is DecodingError { refunded = nil }
            if refunded == true {
                refunds = .observed
            } else if !fields.contains(.refunds) {
                refunds = .noneReported
            } else {
                do {
                    let page = try fields.decode(StripePaymentIndex.self, forKey: .refunds)
                    refunds = page.status(paymentID: payment_intent, chargeID: id)
                } catch is DecodingError {
                    refunds = .unknown
                }
            }
        }
    }

    struct Charge: Decodable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let object, id, status, currency, payment_intent: String
        let livemode, paid, captured, refunded, disputed: Bool
        let amount, amount_captured, amount_refunded: Int64
        var description: String { "StripePaymentIntent.Charge(<redacted>)" }
        var debugDescription: String { description }

        static func amountPaths(in field: String) -> [[String]] {
            ["amount", "amount_captured", "amount_refunded"].map { [field, $0] }
        }

        // Refund has no livemode field. Require the expanded charge for every
        // response that can affect stock, including replies to a POST.
        func verifyIdentity(paymentID: String) throws {
            try StripePaymentIntent.verifyCharge(object: object, id: id, livemode: livemode,
                                                 paymentIntent: payment_intent, expected: paymentID)
        }

        func verifyCaptured(for order: CheckoutOrder) throws {
            guard !disputed, paid, captured, status == "succeeded", amount_captured == amount,
                  amount == order.totalMinor, currency.utf8.elementsEqual(order.currency.lowercased().utf8) else {
                throw InventoryError.unavailable
            }
        }
    }

    private static func verifyCharge(object: String, id: String, livemode: Bool,
                                     paymentIntent: String, expected: String) throws {
        guard object == "charge", CheckoutAttempt.validID(id, prefix: "ch_"),
              !livemode, paymentIntent.utf8.elementsEqual(expected.utf8) else {
            throw InventoryError.unavailable
        }
    }

    static func retrieve(_ paymentID: String, using transport: any StripeTransport) async throws -> Self {
        guard CheckoutAttempt.validID(paymentID, prefix: "pi_") else { throw InventoryError.unavailable }
        let request = StripeRequest(get: "/v1/payment_intents/" + paymentID + "?expand%5B0%5D=latest_charge")
        let response = try await transport.validatedResponse(request, unsignedIntegersAt: [])
        let intent = try response.decode(Identity.self)
        guard intent.object == "payment_intent", intent.id.utf8.elementsEqual(paymentID.utf8), !intent.livemode else {
            throw InventoryError.unavailable
        }
        let charge = intent.latest_charge
        try verifyCharge(object: charge.object, id: charge.id, livemode: charge.livemode,
                         paymentIntent: charge.payment_intent, expected: paymentID)

        // Verify the integer spelling on the same bytes even if a different
        // money field is corrupt. JSONDecoder alone also accepts 1.0 and 1e0.
        var refunds = charge.refunds
        do {
            let amount = try response.decode(RefundAmount.self, unsignedIntegersAt: [["latest_charge", "amount_refunded"]])
            if amount.latest_charge.amount_refunded > 0 { refunds = .observed }
        } catch InventoryError.unavailable {
            if refunds != .observed { refunds = .unknown }
        }
        let capture: Capture?
        do {
            capture = try response.decode(Capture.self, unsignedIntegersAt:
                [["amount"], ["amount_received"], ["amount_capturable"]] + Charge.amountPaths(in: "latest_charge"))
        } catch InventoryError.unavailable {
            capture = nil
        }
        return Self(latestCharge: charge, refundStatus: refunds, capture: capture)
    }

    func verifyCaptured(for order: CheckoutOrder) throws {
        guard refundStatus == .noneReported, let capture, capture.status == "succeeded",
              capture.amount == order.totalMinor, capture.amount_received == capture.amount,
              capture.amount_capturable == 0, capture.currency.utf8.elementsEqual(order.currency.lowercased().utf8),
              !capture.latest_charge.refunded, capture.latest_charge.amount_refunded == 0 else {
            throw InventoryError.unavailable
        }
        try capture.latest_charge.verifyCaptured(for: order)
    }
}
