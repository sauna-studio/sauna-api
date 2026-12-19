import Crypto
import Foundation

struct StripeRefunds: Sendable, CustomStringConvertible {
    private static let refunds = "/v1/refunds"
    private let transport: any StripeTransport
    private let target: CheckoutRefundTarget
    private let orderReference: String
    var description: String { "StripeRefunds(<redacted>)" }

    init(transport: any StripeTransport, target: CheckoutRefundTarget, orderReference: String) throws {
        guard CheckoutAttempt.validID(target.sessionID, prefix: "cs_test_"),
              CheckoutAttempt.validID(target.paymentID, prefix: "pi_"), target.key != target.order.createKey else {
            throw InventoryError.unavailable
        }
        self.transport = transport
        self.target = target
        self.orderReference = orderReference
    }

    func find(using gateway: StripeCheckoutGateway,
              onRefund: @escaping @Sendable () async throws -> Void) async throws -> CheckoutRefundLookup {
        // Any second or unrelated refund makes automatic full compensation
        // unsafe. Do not search past it for a convenient match.
        let path = Self.refunds + "?payment_intent=" + target.paymentID + "&limit=1"
        let response = try await transport.validatedResponse(StripeRequest(get: path),
            unsignedIntegersAt: [["data", "amount"]])
        // Even a manual or partial refund without our metadata rules out
        // another submission. Persist that before interpreting its outcome.
        let index = try response.decode(RefundIndex.self)
        if index.object == "list", index.url == Self.refunds, index.data.contains(where: { $0.matches(target.paymentID) }) {
            try await onRefund()
        }
        let page = try response.decode(RefundPage.self)
        guard page.object == "list", page.url == Self.refunds, !page.has_more, page.data.count <= 1 else {
            throw InventoryError.unavailable
        }
        if let listed = page.data.first {
            try validate(listed, chargeID: listed.charge)
            let refund = try await retrieve(id: listed.id, expectedCharge: listed.charge)
            guard listed.state == .pending || listed.state == refund.state else { throw InventoryError.unavailable }
            return .found(refund)
        }

        let session = try await gateway.retrieve(sessionID: target.sessionID, for: target.order)
        guard case .paid(let id, _) = session.state, id.utf8.elementsEqual(target.paymentID.utf8) else {
            throw InventoryError.unavailable
        }
        let payment = StripeRequest(get: "/v1/payment_intents/" + target.paymentID + "?expand%5B0%5D=latest_charge")
        let intent = try await transport.decode(payment, as: Intent.self,
            unsignedIntegersAt: [["amount"], ["amount_received"], ["amount_capturable"]] + Self.chargeAmounts(in: "latest_charge"))
        guard intent.object == "payment_intent", intent.id.utf8.elementsEqual(target.paymentID.utf8), !intent.livemode else {
            throw InventoryError.unavailable
        }
        let charge = intent.latest_charge
        try verifyIdentity(charge)
        if charge.amount_refunded > 0 || charge.refunded {
            try await onRefund()
            throw InventoryError.unavailable
        }
        guard intent.status == "succeeded", matches(amount: intent.amount, currency: intent.currency),
              intent.amount_received == intent.amount, intent.amount_capturable == 0 else { throw InventoryError.unavailable }
        try verifyCaptured(charge)

        // Use the persisted intent in the form. A new read of latest_charge
        // must not change the payload associated with this idempotency key.
        let request = try StripeRequest(post: Self.refunds, idempotencyKey: target.key.uuidString, fields: [
            ("payment_intent", target.paymentID), ("amount", String(target.order.totalMinor)),
            ("metadata[sauna_refund]", reference), ("expand[0]", "charge"),
        ])
        let chargeID = charge.id
        return .unrefunded(chargeID: chargeID) {
            try await send(request, expectedID: nil, expectedCharge: chargeID, onRefund: onRefund)
        }
    }

    func retrieve(id: String, expectedCharge: String? = nil) async throws -> CheckoutRefund {
        guard CheckoutAttempt.validID(id, prefix: "re_") else { throw InventoryError.unavailable }
        let request = StripeRequest(get: Self.refunds + "/" + id + "?expand%5B0%5D=charge")
        return try await send(request, expectedID: id, expectedCharge: expectedCharge)
    }

    private func send(_ request: StripeRequest, expectedID: String?, expectedCharge: String?,
                      onRefund: (@Sendable () async throws -> Void)? = nil) async throws -> CheckoutRefund {
        let response = try await transport.validatedResponse(request,
            unsignedIntegersAt: [["amount"]] + Self.chargeAmounts(in: "charge"))
        if let onRefund, try response.decode(RefundIdentity.self).matches(target.paymentID) {
            try await onRefund()
        }
        let result = try response.decode(Refund<Charge>.self)
        let charge = result.charge
        try validate(result, chargeID: charge.id)
        try verifyIdentity(charge)
        try verifyCaptured(charge)
        guard expectedID == nil || expectedID == result.id,
              expectedCharge == nil || expectedCharge == charge.id,
              charge.amount_refunded == 0 || charge.amount_refunded == charge.amount,
              charge.refunded == (charge.amount_refunded == charge.amount),
              let state = result.state else { throw InventoryError.unavailable }
        switch state {
        case .succeeded:
            guard charge.refunded, charge.amount_refunded == result.amount else { throw InventoryError.unavailable }
        case .failed:
            guard !charge.refunded, charge.amount_refunded == 0 else { throw InventoryError.unavailable }
        case .pending: break
        }
        return CheckoutRefund(refundID: result.id, chargeID: charge.id,
                              paymentID: result.payment_intent, currency: target.order.currency,
                              amountMinor: result.amount, liveMode: charge.livemode, state: state)
    }

    private func matches(amount: Int64, currency: String) -> Bool {
        amount == target.order.totalMinor && currency.utf8.elementsEqual(target.order.currency.lowercased().utf8)
    }

    private var reference: String {
        let fields = ["sauna-refund-v1", orderReference, target.key.uuidString, target.sessionID, target.paymentID]
        let digest = SHA256.hash(data: Data(fields.joined(separator: "|").utf8))
        return Data(digest).base64EncodedString()
            .replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }

    private func validate<T>(_ refund: Refund<T>, chargeID: String) throws {
        guard refund.object == "refund", CheckoutAttempt.validID(refund.id, prefix: "re_"),
              CheckoutAttempt.validID(chargeID, prefix: "ch_"), refund.payment_intent.utf8.elementsEqual(target.paymentID.utf8),
              refund.metadata.sauna_refund.utf8.elementsEqual(reference.utf8),
              matches(amount: refund.amount, currency: refund.currency), refund.state != nil else {
            throw InventoryError.unavailable
        }
    }

    private static func chargeAmounts(in field: String) -> [[String]] {
        ["amount", "amount_captured", "amount_refunded"].map { [field, $0] }
    }

    private func verifyIdentity(_ charge: Charge) throws {
        // Refund has no livemode field. Require the expanded charge for every
        // response that can affect stock, including replies to a POST.
        guard charge.object == "charge", CheckoutAttempt.validID(charge.id, prefix: "ch_"),
              !charge.livemode, charge.payment_intent.utf8.elementsEqual(target.paymentID.utf8) else {
            throw InventoryError.unavailable
        }
    }

    private func verifyCaptured(_ charge: Charge) throws {
        guard !charge.disputed, charge.paid, charge.captured, charge.status == "succeeded",
              matches(amount: charge.amount, currency: charge.currency), charge.amount_captured == charge.amount else {
            throw InventoryError.unavailable
        }
    }

    private struct Intent: Decodable {
        let object, id, status, currency: String
        let livemode: Bool
        let amount, amount_received, amount_capturable: Int64
        let latest_charge: Charge
    }

    private struct Charge: Decodable {
        let object, id, status, currency, payment_intent: String
        let livemode, paid, captured, refunded, disputed: Bool
        let amount, amount_captured, amount_refunded: Int64
    }

    private struct RefundIdentity: Decodable {
        let object, id: String
        let payment_intent: String?

        func matches(_ paymentID: String) -> Bool {
            object == "refund" && CheckoutAttempt.validID(id, prefix: "re_")
                && payment_intent?.utf8.elementsEqual(paymentID.utf8) == true
        }
    }

    private struct RefundIndex: Decodable {
        let object, url: String
        let data: [RefundIdentity]
    }

    private struct RefundPage: Decodable {
        let object, url: String
        let has_more: Bool
        let data: [Refund<String>]
    }

    private struct Metadata: Decodable {
        let sauna_refund: String
    }

    private struct Refund<T: Decodable & Sendable>: Decodable, Sendable {
        let object, id, currency, payment_intent, status: String
        let amount: Int64
        let charge: T
        let metadata: Metadata

        var state: CheckoutRefund.State? {
            switch status {
            case "succeeded": .succeeded
            case "pending", "requires_action": .pending
            case "failed", "canceled": .failed
            default: nil
            }
        }
    }
}
