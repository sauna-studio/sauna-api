import Foundation
import PostgresNIO
import SaunaAPIIdentity
import Synchronization

struct CancellationReleaseRequest: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Path: String, Sendable { case withoutRefund = "without_refund", afterRefund = "after_refund", decision }
    let facilityID, reservationID, requestID: UUID
    let path: Path
    var description: String { "CancellationReleaseRequest(<redacted>)" }
    var debugDescription: String { description }
}

struct CancellationReleaseReceipt: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    let request: CancellationReleaseRequest
    let resolvedMicroseconds, releasedMicroseconds: Int64
    var description: String { "CancellationReleaseReceipt(<redacted>)" }
    var debugDescription: String { description }
}

struct CancellationReleaseStore: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let client: PostgresClient
    let facilityID: UUID
    var description: String { "CancellationReleaseStore(<redacted>)" }
    var debugDescription: String { description }

    func complete(_ request: CancellationReleaseRequest) async throws -> CancellationReleaseReceipt? {
        guard request.facilityID == facilityID else { throw InventoryError.invalidInput }
        let awaitingCommit = Mutex<CancellationReleaseReceipt?>(nil)
        do {
            return try await authenticationDeadline {
                try await authenticationTransaction(client) { connection in
                    let result = try await Self.read(request, action: .complete, on: connection)
                    awaitingCommit.withLock { $0 = result }
                    return result
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            // An absent row on a new lease cannot establish that COMMIT
            // failed. Only an exact historical match confirms completion.
            guard let previous = awaitingCommit.withLock({ $0 }),
                  try await outcome(for: request) == previous else { throw InventoryError.unavailable }
            return previous
        }
    }

    func outcome(for request: CancellationReleaseRequest) async throws -> CancellationReleaseReceipt? {
        guard request.facilityID == facilityID else { throw InventoryError.invalidInput }
        do {
            return try await authenticationDeadline {
                try await authenticationConnection(client) { connection in
                    try await Self.read(request, action: .lookup, on: connection)
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw InventoryError.unavailable
        }
    }

    /// Cancellations that may be ready, in booking order. Being listed permits nothing.
    func pending(after reservationID: UUID?, limit: Int) async throws -> [CancellationReleaseRequest] {
        do {
            return try await authenticationDeadline {
                try await authenticationConnection(client) { connection in
                    try await CheckoutTransaction.query(InventoryQueries.pendingReleases(facilityID: facilityID,
                        afterReservation: reservationID, pageSize: limit), on: connection).map { source in
                        let row = try InventoryQueries.PendingReleasesRow(row: source)
                        guard let path = CancellationReleaseRequest.Path(rawValue: row.path) else { throw InventoryError.unavailable }
                        return CancellationReleaseRequest(facilityID: facilityID, reservationID: row.reservationID,
                                                          requestID: row.requestID, path: path)
                    }
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw InventoryError.unavailable
        }
    }

    private enum Action { case complete, lookup }

    private static func read(_ request: CancellationReleaseRequest, action: Action,
                             on connection: PostgresConnection) async throws -> CancellationReleaseReceipt? {
        let query: (UUID, UUID, UUID) throws -> PostgresQuery
        let type: InventoryQueries.CompleteWithoutRefundRow.Type
        switch (request.path, action) {
        case (.withoutRefund, .complete):
            query = InventoryQueries.completeWithoutRefund
            type = InventoryQueries.CompleteWithoutRefundRow.self
        case (.withoutRefund, .lookup):
            query = InventoryQueries.releaseWithoutRefundOutcome
            type = InventoryQueries.ReleaseWithoutRefundOutcomeRow.self
        case (.afterRefund, .complete):
            query = InventoryQueries.completeAfterRefund
            type = InventoryQueries.CompleteAfterRefundRow.self
        case (.afterRefund, .lookup):
            query = InventoryQueries.refundedReleaseOutcome
            type = InventoryQueries.RefundedReleaseOutcomeRow.self
        case (.decision, .complete):
            query = InventoryQueries.completeByDecision
            type = InventoryQueries.CompleteByDecisionRow.self
        case (.decision, .lookup):
            query = InventoryQueries.decidedReleaseOutcome
            type = InventoryQueries.DecidedReleaseOutcomeRow.self
        }
        let sql = try query(request.facilityID, request.reservationID, request.requestID)
        let rows = try await CheckoutTransaction.query(sql, on: connection)
        guard let row = rows.first else { return nil }
        guard rows.count == 1 else { throw InventoryError.unavailable }
        let result = try type.init(row: row)
        guard result.resolvedMicroseconds > 0, result.resolvedMicroseconds <= result.releasedMicroseconds,
              request.path != .withoutRefund || result.resolvedMicroseconds == result.releasedMicroseconds else {
            throw InventoryError.unavailable
        }
        return CancellationReleaseReceipt(request: request, resolvedMicroseconds: result.resolvedMicroseconds,
                                          releasedMicroseconds: result.releasedMicroseconds)
    }
}
