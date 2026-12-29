package import Foundation
import PostgresNIO
import SaunaAPIIdentity
import Synchronization

/// What the facility sees before it cancels a booking. Leaves out the customer and the payment identifiers.
package struct FacilityCancellationPreview: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    package enum State: Sendable, Equatable {
        /// Seats of `uncovered` allocations return to sale after the refund. The stops together leave a part of their period open.
        case available(uncovered: Int)
        case accepted(refundMinor: Int64, acceptedMicroseconds: Int64, byFacility: Bool)
        case unpaid, inactive, started, ownBooking, needsReview
    }
    package let currency: String
    package let totalMinor: Int64
    package let firstUse: Date?
    package let state: State

    package var description: String { "FacilityCancellationPreview(<redacted>)" }
    package var debugDescription: String { description }

    init(_ row: InventoryQueries.PreviewFacilityCancellationRow) throws {
        guard row.totalMinor >= 0 else { throw InventoryError.unavailable }
        // An unexpected combination means that the installed function differs from this build.
        state = switch (row.state, row.refundMinor, row.acceptedMicroseconds, row.byFacility, row.unblockedClaims) {
        case let ("available", refund?, nil, nil, uncovered?) where refund == row.totalMinor && refund > 0 && uncovered >= 0:
            .available(uncovered: uncovered)
        case let ("accepted", refund?, accepted?, byFacility?, nil) where (0...row.totalMinor).contains(refund):
            .accepted(refundMinor: refund, acceptedMicroseconds: accepted, byFacility: byFacility)
        case ("unpaid", nil, nil, nil, nil): .unpaid
        case ("inactive", nil, nil, nil, nil): .inactive
        case ("started", nil, nil, nil, nil): .started
        case ("own_booking", nil, nil, nil, nil): .ownBooking
        case ("needs_review", nil, nil, nil, nil): .needsReview
        default: throw InventoryError.unavailable
        }
        currency = row.currency
        totalMinor = row.totalMinor
        firstUse = row.firstUse
    }
}

package struct FacilityCancellationReceipt: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    package let currency: String
    package let refundMinor: Int64
    package let reason: InventoryBlockReason
    package let acceptedMicroseconds: Int64

    package var description: String { "FacilityCancellationReceipt(<redacted>)" }
    package var debugDescription: String { description }

    init(_ row: InventoryQueries.AcceptFacilityCancellationRow) throws {
        guard row.refundMinor > 0, let reason = InventoryBlockReason(rawValue: row.reason) else { throw InventoryError.unavailable }
        currency = row.currency
        refundMinor = row.refundMinor
        self.reason = reason
        acceptedMicroseconds = row.acceptedMicroseconds
    }
}

/// One booking and the member of the facility who asked about it.
struct FacilityCancellationRequest: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    struct Decision: Sendable {
        let reason: InventoryBlockReason
        let currency: String
        let refundMinor: Int64
    }
    let facilityID, reservationID: UUID
    fileprivate let subjectID: UUID
    fileprivate let proof: Data

    var description: String { "FacilityCancellationRequest(<redacted>)" }
    var debugDescription: String { description }
}

extension CustomerCancellationStore {
    func preview(_ request: FacilityCancellationRequest) async throws -> FacilityCancellationPreview? {
        try await readFacility(request) { connection in
            try await Self.single(InventoryQueries.previewFacilityCancellation(facilityID: request.facilityID,
                reservationID: request.reservationID, subjectID: request.subjectID, tokenHash: request.proof), on: connection)
                .map { try FacilityCancellationPreview(.init(row: $0)) }
        }
    }

    func accept(_ request: FacilityCancellationRequest, id: UUID,
                _ decision: FacilityCancellationRequest.Decision) async throws -> FacilityCancellationReceipt? {
        guard request.facilityID == facilityID else { throw InventoryError.unavailable }
        let awaitingCommit = Mutex<FacilityCancellationReceipt?>(nil)
        do {
            return try await authenticationDeadline {
                try await authenticationTransaction(client) { connection -> FacilityCancellationReceipt? in
                    guard let row = try await Self.single(InventoryQueries.acceptFacilityCancellation(
                        facilityID: request.facilityID, reservationID: request.reservationID, requestID: id,
                        subjectID: request.subjectID, tokenHash: request.proof, reason: decision.reason.rawValue,
                        currency: decision.currency, refundMinor: decision.refundMinor), on: connection) else { return nil }
                    let receipt = try FacilityCancellationReceipt(.init(row: row))
                    guard receipt.currency == decision.currency, receipt.refundMinor == decision.refundMinor,
                          receipt.reason == decision.reason else { throw InventoryError.unavailable }
                    awaitingCommit.withLock { $0 = receipt }
                    return receipt
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            // A missing COMMIT reply cannot establish a rollback. Only the
            // same receipt, read on a fresh lease, can confirm this request.
            guard let pending = awaitingCommit.withLock({ $0 }),
                  try await outcome(request, id: id) == pending else { throw InventoryError.unavailable }
            return pending
        }
    }

    func outcome(_ request: FacilityCancellationRequest, id: UUID) async throws -> FacilityCancellationReceipt? {
        try await readFacility(request) { connection in
            try await Self.single(InventoryQueries.facilityCancellationOutcome(facilityID: request.facilityID,
                reservationID: request.reservationID, requestID: id, subjectID: request.subjectID,
                tokenHash: request.proof), on: connection)
                .map { try FacilityCancellationReceipt(.init(row: $0)) }
        }
    }

    private func readFacility<Value: Sendable>(_ request: FacilityCancellationRequest,
        _ operation: @escaping @concurrent @Sendable (PostgresConnection) async throws -> Value) async throws -> Value {
        guard request.facilityID == facilityID else { throw InventoryError.unavailable }
        do {
            return try await authenticationDeadline { try await authenticationConnection(client, operation: operation) }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw InventoryError.unavailable
        }
    }

    private static func single(_ query: PostgresQuery, on connection: PostgresConnection) async throws -> PostgresRow? {
        let rows = try await CheckoutTransaction.query(query, on: connection)
        guard rows.count <= 1 else { throw InventoryError.unavailable }
        return rows.first
    }
}

extension InventoryService {
    /// Checks the person on the ordinary connection, then lets go of it. The protected functions check again.
    func cancellationRequest(facilityID: UUID, reservationID: UUID, deciding: Bool,
                             csrfToken: String) async throws -> FacilityCancellationRequest {
        try token.verifyCSRF(csrfToken)
        let subjectID = try await withStore { store in
            if deciding { try await store.requireManager(facilityID) } else { try await store.requireReader(facilityID) }
            return store.subjectID
        }
        try Task.checkCancellation()
        return .init(facilityID: facilityID, reservationID: reservationID, subjectID: subjectID, proof: token.digest)
    }

    package func cancellationPreview(facilityID: UUID, reservationID: UUID, csrfToken: String,
                                     using connection: CustomerCancellationConnection?) async throws -> FacilityCancellationPreview {
        let request = try await cancellationRequest(facilityID: facilityID, reservationID: reservationID,
                                                    deciding: false, csrfToken: csrfToken)
        guard let connection else { throw InventoryError.unavailable }
        guard let preview = try await connection.store.preview(request) else { throw InventoryError.notAvailable }
        return preview
    }

    /// Cancels the whole booking and owes the customer the whole payment. Keep `requestID` for retries.
    package func cancelBooking(facilityID: UUID, reservationID: UUID, requestID: UUID, reason: InventoryBlockReason,
                               currency: String, refundMinor: Int64, csrfToken: String,
                               using connection: CustomerCancellationConnection?) async throws -> FacilityCancellationReceipt {
        guard refundMinor > 0, currency.utf8.count == 3, currency.utf8.allSatisfy({ (65...90).contains($0) }) else {
            throw InventoryError.invalidInput
        }
        let request = try await cancellationRequest(facilityID: facilityID, reservationID: reservationID,
                                                    deciding: true, csrfToken: csrfToken)
        guard let connection else { throw InventoryError.unavailable }
        guard let receipt = try await connection.store.accept(request, id: requestID,
            .init(reason: reason, currency: currency, refundMinor: refundMinor)) else { throw InventoryError.conflict }
        return receipt
    }

    package func cancellationReceipt(facilityID: UUID, reservationID: UUID, requestID: UUID, csrfToken: String,
                                     using connection: CustomerCancellationConnection?) async throws -> FacilityCancellationReceipt {
        let request = try await cancellationRequest(facilityID: facilityID, reservationID: reservationID,
                                                    deciding: false, csrfToken: csrfToken)
        guard let connection else { throw InventoryError.unavailable }
        guard let receipt = try await connection.store.outcome(request, id: requestID) else { throw InventoryError.notAvailable }
        return receipt
    }
}

extension InventoryStore {
    func requireManager(_ facilityID: UUID) async throws {
        let member = try await query(InventoryQueries.manageableFacility(facilityID: facilityID, subjectID: subjectID,
            sessionHash: sessionHash, origin: origin))
        guard try await !member.collect().isEmpty else { throw InventoryError.notAvailable }
    }
}
