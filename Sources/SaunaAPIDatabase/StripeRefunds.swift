import Crypto
import Foundation

struct StripeRefunds: Sendable, CustomStringConvertible {
    private typealias Charge = StripePaymentIntent.Charge
    private static let refunds = "/v1/refunds"
    private let transport: any StripeTransport
    private let target: CheckoutRefundTarget
    private let orderReference: String
    private let application: UUID?
    var description: String { "StripeRefunds(<redacted>)" }

    init(transport: any StripeTransport, target: CheckoutRefundTarget, orderReference: String,
         cancellation application: UUID? = nil) throws {
        guard CheckoutAttempt.validID(target.sessionID, prefix: "cs_test_"),
              CheckoutAttempt.validID(target.paymentID, prefix: "pi_"), target.key != target.order.createKey else {
            throw InventoryError.unavailable
        }
        self.transport = transport
        self.target = target
        self.orderReference = orderReference
        self.application = application
    }

    func find(using gateway: StripeCheckoutGateway,
              onRefund: @escaping @Sendable () async throws -> Void) async throws -> CheckoutRefundLookup {
        guard application == nil else { throw InventoryError.unavailable }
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
        let request = try submission()
        let chargeID = charge.id
        return .unrefunded(chargeID: chargeID) {
            try await send(request, expectedID: nil, expectedCharge: chargeID, onRefund: onRefund)
        }
    }

    private func submission() throws -> StripeRequest {
        let prefix = application == nil ? "" : "sauna-cancel-v1-"
        return try StripeRequest(post: Self.refunds, idempotencyKey: prefix + target.key.uuidString, fields: [
            ("payment_intent", target.paymentID), ("amount", String(target.order.totalMinor)),
            ("metadata[sauna_refund]", reference), ("expand[0]", "charge"),
        ])
    }

    func submitCancellation(chargeID: String) async throws -> CheckoutRefund {
        guard application != nil else { throw InventoryError.unavailable }
        return try await send(submission(), expectedID: nil, expectedCharge: chargeID)
    }

    struct Listed: Sendable, CustomStringConvertible {
        let id, chargeID: String
        let state: CheckoutRefund.State
        var description: String { "StripeRefunds.Listed(<redacted>)" }
    }

    func embeddedCancellation(in page: StripePaymentIndex, chargeID: String,
                              known: String?) throws -> Listed? {
        guard application != nil else { throw InventoryError.unavailable }
        guard let entry = try page.embeddedRefund(for: chargeID) else { return nil }
        let listed = try verifiedListing(entry)
        if let known, !listed.id.utf8.elementsEqual(known.utf8) { throw CancellationRefundStop.otherRefund }
        return listed
    }

    private func verifiedListing(_ entry: Refund<String>) throws -> Listed {
        do {
            try validate(entry, chargeID: entry.charge)
            guard let state = entry.state else { throw CancellationRefundStop.otherRefund }
            return Listed(id: entry.id, chargeID: entry.charge, state: state)
        } catch is InventoryError {
            throw CancellationRefundStop.otherRefund
        }
    }

    func listedCancellation() async throws -> Listed? {
        guard application != nil else { throw InventoryError.unavailable }
        let path = Self.refunds + "?payment_intent=" + target.paymentID + "&limit=1"
        let response = try await transport.validatedResponse(StripeRequest(get: path), unsignedIntegersAt: [])
        let index = try response.decode(StripePaymentIndex.self)
        switch index.status(paymentID: target.paymentID) {
        case .noneReported: return nil
        case .unknown:
            if index.hasConflictingIdentity(.refund, paymentID: target.paymentID) { throw CancellationRefundStop.conflict }
            throw InventoryError.unavailable
        case .observed: break
        }
        do {
            let page = try response.decode(RefundPage.self, unsignedIntegersAt: [["data", "amount"]])
            guard page.object == "list", page.url == Self.refunds, !page.has_more,
                  page.data.count == 1, let listed = page.data.first else {
                throw CancellationRefundStop.otherRefund
            }
            return try verifiedListing(listed)
        } catch is InventoryError {
            // A verified external refund remains a stop even if its
            // amount, metadata, siblings or pagination cannot be trusted.
            throw CancellationRefundStop.otherRefund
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
        do {
            return try decoded(response, expectedID: expectedID, expectedCharge: expectedCharge)
        } catch is InventoryError where application != nil {
            guard try response.decode(RefundIdentity.self).matches(target.paymentID) else {
                throw CancellationRefundStop.conflict
            }
            throw CancellationRefundStop.otherRefund
        }
    }

    private func decoded(_ response: StripeResponse, expectedID: String?, expectedCharge: String?) throws -> CheckoutRefund {
        let nested = application == nil ? [] : [["charge", "refunds", "data", "amount"]]
        let result = try response.decode(Refund<Charge>.self,
            unsignedIntegersAt: [["amount"]] + Charge.amountPaths(in: "charge") + nested)
        let charge = result.charge
        try validate(result, chargeID: charge.id)
        try charge.verifyIdentity(paymentID: target.paymentID)
        guard var state = result.state else { throw InventoryError.unavailable }
        if application != nil, state == .failed {
            // A dispute or a second refund can change the charge after the failure. Neither may hide it.
            guard expectedID == nil || expectedID == result.id,
                  expectedCharge == nil || expectedCharge == charge.id else { throw InventoryError.unavailable }
            return CheckoutRefund(refundID: result.id, chargeID: charge.id,
                                  paymentID: result.payment_intent, currency: target.order.currency,
                                  amountMinor: result.amount, liveMode: charge.livemode, state: .failed,
                                  disputed: charge.disputed)
        }
        if application != nil {
            try charge.verifyCancellationRefund(state: state)
            let observed = try response.decode(Expanded.self).charge
            if observed.includesPage {
                let entry = try observed.page.flatMap {
                    try embeddedCancellation(in: $0, chargeID: charge.id, known: result.id)
                }
                if entry?.state == .failed { state = .failed }
                if state == .succeeded && entry?.state != .succeeded { state = .pending }
            }
        }
        try charge.verifyCaptured(for: target.order)
        guard expectedID == nil || expectedID == result.id,
              expectedCharge == nil || expectedCharge == charge.id,
              charge.amount_refunded == 0 || charge.amount_refunded == charge.amount,
              charge.refunded == (charge.amount_refunded == charge.amount) else { throw InventoryError.unavailable }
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
        let purpose = application.map { ["sauna-cancel-v1", $0.uuidString] } ?? ["sauna-refund-v1"]
        let fields = purpose + [orderReference, target.key.uuidString, target.sessionID, target.paymentID]
        let digest = SHA256.hash(data: Data(fields.joined(separator: "|").utf8))
        return Data(digest).base64EncodedString()
            .replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }

    private func validate<T>(_ refund: Refund<T>, chargeID: String) throws {
        guard refund.object == "refund", refund.livemode != true, CheckoutAttempt.validID(refund.id, prefix: "re_"),
              CheckoutAttempt.validID(chargeID, prefix: "ch_"), refund.payment_intent.utf8.elementsEqual(target.paymentID.utf8),
              refund.metadata.sauna_refund.utf8.elementsEqual(reference.utf8),
              matches(amount: refund.amount, currency: refund.currency), refund.state != nil else {
            throw InventoryError.unavailable
        }
    }

    private struct Expanded: Decodable {
        let charge: StripePaymentIntent.ChargeObservation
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

    struct Metadata: Decodable, CustomStringConvertible, CustomDebugStringConvertible {
        let sauna_refund: String
        var description: String { "StripeRefunds.Metadata(<redacted>)" }
        var debugDescription: String { description }
    }

    struct Refund<T: Decodable & Sendable>: Decodable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        var description: String { "StripeRefunds.Refund(<redacted>)" }
        var debugDescription: String { description }
        let object, id, currency, payment_intent, status: String
        let livemode: Bool?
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
