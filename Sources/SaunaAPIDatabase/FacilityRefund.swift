package import Foundation
import PostgresNIO
import SaunaAPIIdentity

/// An accepted cancellation and what is recorded about its refund. Leaves out every person and payment identifier.
package struct FacilityRefund: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    package enum State: Sendable, Equatable {
        case notRequired, pending, failed
        case succeeded(resolvedMicroseconds: Int64)
    }
    /// Why somebody has to look at the payment.
    package enum Attention: String, Sendable { case failed, dispute, needsReview = "needs_review", delayed }

    package let position: FacilityRefundCursor
    package let byFacility: Bool
    package let firstUse: Date
    /// Finds the payment at the provider, together with the amount.
    package let paidAt: Date
    package let currency: String
    package let totalMinor, refundMinor: Int64
    package let state: State
    package let attention: Attention?

    package var description: String { "FacilityRefund(<redacted>)" }
    package var debugDescription: String { description }

    init(_ row: InventoryQueries.FacilityRefundsRow) throws {
        // An unexpected combination means that the installed function differs from this build.
        state = switch (row.refundState, row.resolvedMicroseconds) {
        case ("not_required", nil) where row.refundMinor == 0: .notRequired
        case ("pending", nil) where row.refundMinor > 0: .pending
        case ("failed", nil) where row.refundMinor > 0 && row.attention == Attention.failed.rawValue: .failed
        case let ("succeeded", resolved?) where row.refundMinor > 0 && resolved >= row.acceptedMicroseconds: .succeeded(resolvedMicroseconds: resolved)
        default: throw InventoryError.unavailable
        }
        attention = try row.attention.map {
            guard let reason = Attention(rawValue: $0) else { throw InventoryError.unavailable }
            return reason
        }
        guard (0...row.totalMinor).contains(row.refundMinor) else { throw InventoryError.unavailable }
        position = try .init(microseconds: row.acceptedMicroseconds, reservationID: row.bookingID)
        byFacility = row.byFacility
        firstUse = row.firstUse
        paidAt = row.paidAt
        currency = row.currency
        totalMinor = row.totalMinor
        refundMinor = row.refundMinor
    }
}

/// Position of an entry in the list, which starts with the latest acceptance.
package struct FacilityRefundCursor: Sendable, Equatable {
    package let microseconds: Int64
    package let reservationID: UUID

    package init(microseconds: Int64, reservationID: UUID) throws {
        guard (1..<9_007_199_254_740_992).contains(microseconds) else { throw InventoryError.invalidInput }
        self.microseconds = microseconds
        self.reservationID = reservationID
    }
}

extension CustomerCancellationStore {
    func refunds(for subjectID: UUID, proof: Data, onlyAttention: Bool, after: FacilityRefundCursor?,
                 limit: Int) async throws -> [FacilityRefund] {
        do {
            return try await authenticationDeadline {
                try await authenticationConnection(client) { connection in
                    try await CheckoutTransaction.query(InventoryQueries.facilityRefunds(facilityID: facilityID, subjectID: subjectID,
                        tokenHash: proof, onlyAttention: onlyAttention, afterMicroseconds: after?.microseconds,
                        afterReservation: after?.reservationID, pageSize: limit), on: connection)
                        .map { try FacilityRefund(.init(row: $0)) }
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            // The person lost access after the check on the ordinary connection.
            if (error as? PSQLError)?.serverInfo?[.sqlState] == "P0002" { throw InventoryError.notAvailable }
            throw InventoryError.unavailable
        }
    }
}

extension InventoryService {
    /// Latest acceptance first. Refunds change on their own, so pages are not one snapshot.
    package func refunds(facilityID: UUID, onlyAttention: Bool, after: FacilityRefundCursor?, limit: Int,
                         using connection: CustomerCancellationConnection?) async throws
        -> (refunds: [FacilityRefund], next: FacilityRefundCursor?) {
        guard (1...50).contains(limit) else { throw InventoryError.invalidInput }
        let subjectID = try await withStore { store in
            try await store.requireReader(facilityID)
            return store.subjectID
        }
        try Task.checkCancellation()
        guard let connection, connection.serves(facilityID) else { throw InventoryError.unavailable }
        let found = try await connection.store.refunds(for: subjectID, proof: token.digest, onlyAttention: onlyAttention,
                                                       after: after, limit: limit + 1)
        let page = Array(found.prefix(limit))
        return (page, found.count > limit ? page.last?.position : nil)
    }
}
