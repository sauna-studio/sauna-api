package import Foundation

package struct CheckoutLink: Sendable, CustomStringConvertible {
    package let checkoutURL: String
    package let expiresAt: Date
    package var description: String { "CheckoutLink(<redacted>)" }
}

package struct CheckoutTerms: Sendable, CustomStringConvertible {
    package let currency: String
    package let totalMinor: Int64
    package let expiresAt: Date

    package init(currency: String, totalMinor: Int64, expiresAt: Date) {
        self.currency = currency
        self.totalMinor = totalMinor
        self.expiresAt = expiresAt
    }

    package var description: String { "CheckoutTerms(<redacted>)" }
}

package struct CheckoutOrder: Sendable, Equatable, CustomStringConvertible {
    package let facilityID: UUID
    package let reservationID: UUID
    package let currency: String
    package let totalMinor: Int64
    package let expiresAt: Date
    package let createKey: UUID
    package var terms: CheckoutTerms { .init(currency: currency, totalMinor: totalMinor, expiresAt: expiresAt) }
    package var description: String { "CheckoutOrder(<redacted>)" }
}

package struct CheckoutSnapshot: Sendable, CustomStringConvertible {
    package enum State: Sendable, CustomStringConvertible {
        case open(url: String?)
        case expiredUnpaid
        case paid(paymentID: String, paidAt: Date?)
        case paymentUnresolved
        case unknown

        package var description: String { "CheckoutSnapshot.State(<redacted>)" }
    }

    package let order: CheckoutOrder
    package let sessionID: String
    package let liveMode: Bool
    package let state: State
    package var description: String { "CheckoutSnapshot(<redacted>)" }
}

package struct CheckoutRefundTarget: Sendable, CustomStringConvertible {
    package let order: CheckoutOrder
    package let sessionID: String
    package let paymentID: String
    package let key: UUID
    package var description: String { "CheckoutRefundTarget(<redacted>)" }
}

package enum CheckoutRefundLookup: Sendable, CustomStringConvertible {
    case found(CheckoutRefund)
    // Only a completed lookup can prepare a submission for the verified
    // charge. The coordinator still has to lock the order again before use.
    case unrefunded(chargeID: String, submit: @Sendable () async throws -> CheckoutRefund)
    package var description: String { "CheckoutRefundLookup(<redacted>)" }
}

package struct CheckoutRefund: Sendable, CustomStringConvertible {
    package enum State: Sendable { case succeeded, pending, failed }

    package let refundID: String?
    package let chargeID: String
    package let paymentID: String
    package let currency: String
    package let amountMinor: Int64
    package let liveMode: Bool
    package let state: State
    /// Only reported together with a failure. Any other disputed refund is an error.
    package var disputed = false
    package var description: String { "CheckoutRefund(<redacted>)" }
}

// Only tests supply a gateway. Checkout URLs may contain secrets and must
// never be persisted, even when recovering a previously created session.
package protocol CheckoutGateway: Sendable {
    // Local judgement of saved terms, without network access. There is no
    // default because one provider's limits must not apply to another.
    func canStart(_ terms: CheckoutTerms) -> Bool
    func create(_ order: CheckoutOrder) async throws -> CheckoutSnapshot
    func retrieve(sessionID: String, for order: CheckoutOrder) async throws -> CheckoutSnapshot
    func recover(_ order: CheckoutOrder, createdAt: Date,
                 onCompletion: @Sendable () async throws -> Void) async throws -> CheckoutSnapshot?
    func expire(sessionID: String, for order: CheckoutOrder) async throws -> CheckoutSnapshot
    func findRefund(for target: CheckoutRefundTarget,
                    onRefund: @escaping @Sendable () async throws -> Void) async throws -> CheckoutRefundLookup
    func retrieveRefund(refundID: String, for target: CheckoutRefundTarget) async throws -> CheckoutRefund
}
