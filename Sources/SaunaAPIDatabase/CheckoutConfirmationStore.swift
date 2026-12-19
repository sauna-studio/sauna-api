import Foundation
import PostgresNIO
import SaunaAPIIdentity

struct CheckoutConfirmationStore: Sendable {
    let client: PostgresClient
    let facilityID: UUID

    struct Cursor: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        fileprivate let facilityID, reservationID: UUID
        fileprivate let eventID: String

        var description: String { "CheckoutConfirmationStore.Cursor(<redacted>)" }
        var debugDescription: String { description }

        init(_ candidate: CheckoutConfirmationCandidate) {
            facilityID = candidate.facilityID
            reservationID = candidate.reservationID
            eventID = candidate.eventID
        }
    }

    func candidates(after cursor: Cursor? = nil, limit: Int = 50) async throws -> [CheckoutConfirmationCandidate] {
        try Task.checkCancellation()
        guard (1...50).contains(limit) else { throw InventoryError.invalidInput }
        if let cursor {
            guard cursor.facilityID == facilityID, CheckoutAttempt.validID(cursor.eventID, prefix: "evt_") else {
                throw InventoryError.invalidInput
            }
        }
        do {
            return try await authenticationDeadline {
                try await authenticationConnection(client) { connection in
                    let query = try InventoryQueries.confirmationCandidates(
                        facilityID: facilityID, afterReservation: cursor?.reservationID,
                        afterEvent: cursor?.eventID, pageSize: limit)
                    let rows = try await CheckoutTransaction.query(query, on: connection)
                    guard rows.count <= limit else { throw InventoryError.unavailable }
                    return try rows.map { row in
                        let record = try InventoryQueries.ConfirmationCandidatesRow(row: row)
                        guard record.facilityID == facilityID else { throw InventoryError.unavailable }
                        return CheckoutConfirmationCandidate(
                            facilityID: record.facilityID, reservationID: record.reservationID, holdID: record.holdID,
                            quoteID: record.quoteID, createKey: record.createKey, eventID: record.eventID,
                            eventType: record.eventType, sessionID: record.sessionID, paymentID: record.paymentID,
                            currency: record.currency, totalMinor: record.totalMinor,
                            createdMicroseconds: record.createdMicroseconds, expiresMicroseconds: record.expiresMicroseconds,
                            paidMicroseconds: record.paidMicroseconds)
                    }
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw InventoryError.unavailable
        }
    }
}
