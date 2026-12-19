import Crypto
import Foundation

struct StripeRefunds: Sendable, CustomStringConvertible {
    private typealias Charge = StripePaymentIntent.Charge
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
        let response = try await transport.validatedResponse(StripeRequest(get: path), unsignedIntegersAt: [])
        // Even a manual or partial refund without our metadata rules out
        // another submission. Persist that before interpreting its outcome.
        let index = try response.decode(StripePaymentIndex.self)
        switch index.status(paymentID: target.paymentID) {
        case .observed: try await onRefund()
        case .unknown: throw InventoryError.unavailable
        case .noneReported: break
        }
        let page = try response.decode(RefundPage.self, unsignedIntegersAt: [["data", "amount"]])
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
        let intent = try await StripePaymentIntent.retrieve(target.paymentID, using: transport)
        let charge = intent.latestCharge
        switch intent.refundStatus {
        case .observed:
            try await onRefund()
            throw InventoryError.unavailable
        case .unknown: throw InventoryError.unavailable
        case .noneReported: break
        }
        try intent.verifyCaptured(for: target.order)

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
        // An invalid amount cannot establish success. It also cannot make
        // it safe to repeat a POST whose refund ID we already received.
        let response = try await transport.validatedResponse(request, unsignedIntegersAt: [])
        if let onRefund, try response.decode(RefundIdentity.self).matches(target.paymentID) {
            try await onRefund()
        }
        let result = try response.decode(Refund<Charge>.self,
            unsignedIntegersAt: [["amount"]] + Charge.amountPaths(in: "charge"))
        let charge = result.charge
        try validate(result, chargeID: charge.id)
        try charge.verifyIdentity(paymentID: target.paymentID)
        try charge.verifyCaptured(for: target.order)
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

    private struct RefundIdentity: Decodable {
        let object, id: String
        let payment_intent: String?

        func matches(_ paymentID: String) -> Bool {
            object == "refund" && CheckoutAttempt.validID(id, prefix: "re_")
                && payment_intent?.utf8.elementsEqual(paymentID.utf8) == true
        }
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
