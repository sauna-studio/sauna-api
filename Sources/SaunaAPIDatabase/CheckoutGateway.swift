package import Foundation

package struct CheckoutLink: Sendable, CustomStringConvertible {
    package let checkoutURL: String
    package let expiresAt: Date
    package var description: String { "CheckoutLink(<redacted>)" }
}

package struct CheckoutOrder: Sendable, Equatable, CustomStringConvertible {
    package let facilityID: UUID
    package let reservationID: UUID
    package let currency: String
    package let totalMinor: Int64
    package let expiresAt: Date
    package let createKey: UUID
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

package struct CheckoutRefund: Sendable {
    package enum State: Sendable { case succeeded, pending, failed }

    package let refundID: String?
    package let paymentID: String
    package let currency: String
    package let amountMinor: Int64
    package let liveMode: Bool
    package let state: State
}

// Only tests supply a gateway. Checkout URLs may contain secrets and must
// never be persisted, even when recovering a previously created session.
package protocol CheckoutGateway: Sendable {
    func create(_ order: CheckoutOrder) async throws -> CheckoutSnapshot
    func retrieve(sessionID: String, for order: CheckoutOrder) async throws -> CheckoutSnapshot
    func recover(_ order: CheckoutOrder, createdAt: Date,
                 onCompletion: @Sendable () async throws -> Void) async throws -> CheckoutSnapshot?
    // A nil result can authorize another refund request. An unavailable
    // or inconclusive search must throw, never default to a missing refund.
    func findRefund(key: UUID) async throws -> CheckoutRefund?
    func expire(sessionID: String, for order: CheckoutOrder) async throws -> CheckoutSnapshot
    func refund(paymentID: String, currency: String, amountMinor: Int64, key: UUID) async throws -> CheckoutRefund
    func retrieveRefund(refundID: String) async throws -> CheckoutRefund
}
