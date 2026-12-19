import Foundation
import PostgresNIO
import SaunaAPIIdentity
import Synchronization

struct CheckoutConfirmationOutcome: Sendable, Equatable {
    enum Status: String, Sendable { case pending, confirmed, inconsistent }
    let status: Status
    let refundObserved, disputeObserved: Bool

    var needsReview: Bool { status == .inconsistent || refundObserved || disputeObserved }

    // A stop may have won before confirmation. Its presence resolves the
    // request without implying that the booking was confirmed.
    func resolves(_ decision: CheckoutConfirmationEvidence.Decision) -> Bool {
        switch decision {
        case .confirm: status == .confirmed || (status == .pending && needsReview)
        case .refund: refundObserved
        case .dispute: disputeObserved
        case .refundAndDispute: refundObserved && disputeObserved
        }
    }
}

package struct CheckoutConfirmationStore: Sendable {
    let client: PostgresClient
    let facilityID: UUID

    func process(_ candidate: CheckoutConfirmationCandidate, using verifier: CheckoutConfirmationVerifier,
                 onCommit: @escaping @Sendable (CheckoutConfirmationOutcome) -> Void = { _ in }
    ) async throws -> CheckoutConfirmationOutcome {
        guard candidate.facilityID == facilityID else { throw InventoryError.invalidInput }
        return try await verifier.process(candidate) { evidence in
            let outcome = try await apply(evidence)
            onCommit(outcome)
            return outcome
        }
    }

    private func apply(_ evidence: CheckoutConfirmationEvidence) async throws -> CheckoutConfirmationOutcome {
        let target = evidence.candidate
        guard target.facilityID == facilityID else { throw InventoryError.invalidInput }
        // Only a completed statement can have reached COMMIT. Do not turn a
        // rejected write or a failure before the statement into a success.
        let awaitingCommit = Mutex(false)
        do {
            return try await authenticationDeadline {
                try await authenticationTransaction(client) { connection in
                    let result = try await Self.result(target.applyQuery(evidence.decision),
                                                       as: InventoryQueries.ConfirmationApplyRow.self, on: connection)
                    guard result.resolves(evidence.decision) else { throw InventoryError.unavailable }
                    awaitingCommit.withLock { $0 = true }
                    return result
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            guard awaitingCommit.withLock({ $0 }) else { throw InventoryError.unavailable }
            // The first lease has ended. Its disconnection cannot tell us
            // whether the transaction committed, so never replay the write.
            let current = try await outcome(for: target)
            guard current.resolves(evidence.decision) else { throw InventoryError.unavailable }
            return current
        }
    }

    func outcome(for candidate: CheckoutConfirmationCandidate) async throws -> CheckoutConfirmationOutcome {
        guard candidate.facilityID == facilityID else { throw InventoryError.invalidInput }
        do {
            return try await authenticationDeadline {
                try await authenticationConnection(client) { connection in
                    try await Self.result(candidate.outcomeQuery(),
                                          as: InventoryQueries.ConfirmationOutcomeRow.self, on: connection)
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw InventoryError.unavailable
        }
    }

    private static func result(_ query: PostgresQuery, as rowType: InventoryQueries.ConfirmationApplyRow.Type,
                               on connection: PostgresConnection) async throws -> CheckoutConfirmationOutcome {
        let rows = try await CheckoutTransaction.query(query, on: connection)
        guard rows.count == 1 else { throw InventoryError.unavailable }
        let row = try rowType.init(row: rows[0])
        guard let status = CheckoutConfirmationOutcome.Status(rawValue: row.status) else { throw InventoryError.unavailable }
        return CheckoutConfirmationOutcome(status: status, refundObserved: row.refundObserved, disputeObserved: row.disputeObserved)
    }

    package struct Cursor: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        fileprivate let facilityID, reservationID: UUID
        fileprivate let eventID: String

        package var description: String { "CheckoutConfirmationStore.Cursor(<redacted>)" }
        package var debugDescription: String { description }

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

private extension CheckoutConfirmationCandidate {
    func applyQuery(_ decision: CheckoutConfirmationEvidence.Decision) throws -> PostgresQuery {
        try InventoryQueries.confirmationApply(
            facilityID: facilityID, reservationID: reservationID, holdID: holdID, quoteID: quoteID,
            createKey: createKey, eventID: eventID, eventType: eventType, sessionID: sessionID, paymentID: paymentID,
            currency: currency, totalMinor: totalMinor, createdMicroseconds: createdMicroseconds,
            expiresMicroseconds: expiresMicroseconds, paidMicroseconds: paidMicroseconds, decision: decision.rawValue)
    }

    func outcomeQuery() throws -> PostgresQuery {
        try InventoryQueries.confirmationOutcome(
            facilityID: facilityID, reservationID: reservationID, holdID: holdID, quoteID: quoteID,
            createKey: createKey, eventID: eventID, eventType: eventType, sessionID: sessionID, paymentID: paymentID,
            currency: currency, totalMinor: totalMinor, createdMicroseconds: createdMicroseconds,
            expiresMicroseconds: expiresMicroseconds, paidMicroseconds: paidMicroseconds)
    }
}
