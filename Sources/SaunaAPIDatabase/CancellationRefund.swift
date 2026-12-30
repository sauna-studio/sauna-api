import Foundation

struct CancellationRefundRequest: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    let facilityID, reservationID, requestID: UUID
    var description: String { "CancellationRefundRequest(<redacted>)" }
    var debugDescription: String { description }
}

struct CancellationRefundPlan: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let request: CancellationRefundRequest
    let key, createKey: UUID
    let sessionID, paymentID, currency: String
    let amountMinor, startedMicroseconds, checkoutMicroseconds, expiresMicroseconds, paidMicroseconds: Int64
    var description: String { "CancellationRefundPlan(<redacted>)" }
    var debugDescription: String { description }

    func matches(_ other: Self) -> Bool {
        request == other.request && key == other.key && createKey == other.createKey &&
            sessionID.utf8.elementsEqual(other.sessionID.utf8) && paymentID.utf8.elementsEqual(other.paymentID.utf8) &&
            currency.utf8.elementsEqual(other.currency.utf8) && amountMinor == other.amountMinor &&
            startedMicroseconds == other.startedMicroseconds && checkoutMicroseconds == other.checkoutMicroseconds &&
            expiresMicroseconds == other.expiresMicroseconds && paidMicroseconds == other.paidMicroseconds
    }

    func target(at now: Int64) throws -> CheckoutRefundTarget {
        guard key != request.requestID, key != createKey,
              CheckoutAttempt.validID(sessionID, prefix: "cs_test_"),
              CheckoutAttempt.validID(paymentID, prefix: "pi_"),
              checkoutMicroseconds > 0, checkoutMicroseconds <= startedMicroseconds,
              expiresMicroseconds > checkoutMicroseconds, expiresMicroseconds % 1_000_000 == 0,
              expiresMicroseconds < 253_402_300_800_000_000,
              paidMicroseconds >= checkoutMicroseconds - checkoutMicroseconds % 1_000_000,
              paidMicroseconds < expiresMicroseconds, paidMicroseconds <= startedMicroseconds,
              startedMicroseconds <= now else { throw InventoryError.unavailable }
        let order = CheckoutOrder(facilityID: request.facilityID, reservationID: request.reservationID,
            currency: currency, totalMinor: amountMinor,
            expiresAt: Date(timeIntervalSince1970: Double(expiresMicroseconds / 1_000_000)), createKey: createKey)
        return CheckoutRefundTarget(order: order, sessionID: sessionID, paymentID: paymentID, key: key)
    }
}

struct CancellationRefundPreparation: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let plan: CancellationRefundPlan
    let chargeDigest: Data?
    let stopped: Bool
    var description: String { "CancellationRefundPreparation(<redacted>)" }
    var debugDescription: String { description }
}

struct CancellationRefundReceipt: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let request: CancellationRefundRequest
    let key: UUID
    let refundID: String?
    let resolvedMicroseconds: Int64?
    let stopped: Bool
    var description: String { "CancellationRefundReceipt(<redacted>)" }
    var debugDescription: String { description }
}

enum CancellationRefundStop: String, Error {
    case otherRefund = "other_refund"
    case dispute, conflict, failed
}

enum CancellationRefundResult: String, Sendable {
    case pending, succeeded, stopped
}

enum CancellationRefundObservation: String, Sendable {
    case identified = "pending"
    case succeeded, failed
}

protocol CancellationRefundRecording: Sendable {
    func prepare(_ request: CancellationRefundRequest) async throws -> CancellationRefundPreparation?
    func receipt(for plan: CancellationRefundPlan) async throws -> CancellationRefundReceipt
    // True is reserved for a newly inserted permit with a successful
    // COMMIT response. Reading a permit can never recover this right.
    func authorizeOnce(_ plan: CancellationRefundPlan, chargeDigest: Data) async throws -> Bool
    func stop(_ plan: CancellationRefundPlan, reason: CancellationRefundStop) async throws
    func record(_ plan: CancellationRefundPlan, chargeDigest: Data, refundID: String,
                observation: CancellationRefundObservation) async throws -> CancellationRefundResult
    /// Only after a complete lookup of a recorded success. Otherwise a gap in the lookups would go unnoticed.
    func markChecked(_ plan: CancellationRefundPlan) async throws
}
