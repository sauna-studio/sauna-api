import Foundation

struct StripePaymentIntent: Decodable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let object, id, status, currency: String
    let livemode: Bool
    let amount, amount_received, amount_capturable: Int64
    private let latest_charge: ExpandedCharge
    var latestCharge: Charge { latest_charge.charge }
    var refundStatus: RefundStatus { latest_charge.refunds }
    var description: String { "StripePaymentIntent(<redacted>)" }
    var debugDescription: String { description }

    typealias RefundStatus = StripeRefundIndex.Status

    // A missing expansion adds no information to the separate refund
    // lookup. A present but incomplete list cannot authorize a new payment
    // decision, or erase an independently observed refund.
    private struct ExpandedCharge: Decodable {
        let charge: Charge
        let refunds: RefundStatus

        private enum Fields: String, CodingKey { case refunds }

        init(from decoder: any Decoder) throws {
            let charge = try Charge(from: decoder)
            self.charge = charge
            if charge.amount_refunded > 0 || charge.refunded {
                refunds = .observed
                return
            }
            let fields = try decoder.container(keyedBy: Fields.self)
            guard fields.contains(.refunds) else {
                refunds = .noneReported
                return
            }
            do {
                let page = try fields.decode(StripeRefundIndex.self, forKey: .refunds)
                refunds = page.status(paymentID: charge.payment_intent, chargeID: charge.id)
            } catch is DecodingError {
                refunds = .unknown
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
            guard object == "charge", CheckoutAttempt.validID(id, prefix: "ch_"),
                  !livemode, payment_intent.utf8.elementsEqual(paymentID.utf8) else {
                throw InventoryError.unavailable
            }
        }

        func verifyCaptured(for order: CheckoutOrder) throws {
            guard !disputed, paid, captured, status == "succeeded", amount_captured == amount,
                  amount == order.totalMinor, currency.utf8.elementsEqual(order.currency.lowercased().utf8) else {
                throw InventoryError.unavailable
            }
        }
    }

    // Verify whose charge this is before inspecting refund or dispute flags.
    // Even an incomplete capture can carry a reason to stop automation.
    static func retrieve(_ paymentID: String, using transport: any StripeTransport) async throws -> Self {
        guard CheckoutAttempt.validID(paymentID, prefix: "pi_") else { throw InventoryError.unavailable }
        let request = StripeRequest(get: "/v1/payment_intents/" + paymentID + "?expand%5B0%5D=latest_charge")
        let intent = try await transport.decode(request, as: Self.self, unsignedIntegersAt:
            [["amount"], ["amount_received"], ["amount_capturable"]] + Charge.amountPaths(in: "latest_charge"))
        guard intent.object == "payment_intent", intent.id.utf8.elementsEqual(paymentID.utf8), !intent.livemode else {
            throw InventoryError.unavailable
        }
        try intent.latestCharge.verifyIdentity(paymentID: paymentID)
        return intent
    }

    func verifyCaptured(for order: CheckoutOrder) throws {
        guard refundStatus == .noneReported, status == "succeeded", amount == order.totalMinor, amount_received == amount,
              amount_capturable == 0, currency.utf8.elementsEqual(order.currency.lowercased().utf8) else {
            throw InventoryError.unavailable
        }
        try latestCharge.verifyCaptured(for: order)
    }
}
