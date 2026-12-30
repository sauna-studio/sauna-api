package import Foundation
import PostgresNIO
import SaunaAPIIdentity

/// An accepted cancellation and what is recorded about its refund. Leaves out the customer and every payment identifier.
package struct FacilityRefund: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    package enum State: Sendable, Equatable {
        case notRequired, pending, failed
        case succeeded(resolvedMicroseconds: Int64)
    }
    /// Why somebody has to look at the payment.
    package enum Attention: String, Sendable { case failed, dispute, needsReview = "needs_review", delayed }
    package enum Problem: String, Sendable {
        case conflict, delayed, dispute, duplicate, failed, otherPayment = "other_payment", otherRefund = "other_refund"
    }
    package enum Outcome: String, Sendable {
        case refundedInStripe = "refunded_in_stripe", refundedOtherwise = "refunded_otherwise", notNeeded = "not_needed", reopened
    }
    /// Whether the cancelled booking still keeps its seats from others.
    package enum Seats: String, Sendable { case held, releasing, released }
    /// What a person stated. It proves no refund.
    package struct Resolution: Sendable, Equatable {
        package let outcome: Outcome
        /// Whether the person knew every problem that is known now.
        package let covered: Bool
        package let recordedAt: Date
        package let recordedBy: UUID
        package let name: String?
    }

    package let position: FacilityRefundCursor
    package let byFacility: Bool
    package let firstUse: Date
    /// Finds the payment at the provider, together with the amount.
    package let paidAt: Date
    package let currency: String
    package let totalMinor, refundMinor: Int64
    package let state: State
    package let attention: Attention?
    package let problems: [Problem]
    /// Number of the latest resolution or 0.
    package let revision: Int
    /// Missing after it was reopened.
    package let resolution: Resolution?
    package let seats: Seats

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
        problems = try row.problems.split(separator: ",").map {
            guard let problem = Problem(rawValue: String($0)) else { throw InventoryError.unavailable }
            return problem
        }
        guard (attention == nil) == problems.isEmpty, (attention == .delayed) == problems.contains(.delayed),
              attention != .delayed || problems.count == 1 else { throw InventoryError.unavailable }
        switch (row.revision, row.outcome.flatMap(Outcome.init), row.recordedAt, row.recordedBy) {
        case (0, nil, nil, nil) where row.outcome == nil && !row.covered: resolution = nil
        case (2..., .reopened?, _?, _?) where !row.covered: resolution = nil
        case let (1..., outcome?, recordedAt?, person?) where outcome != .reopened:
            resolution = .init(outcome: outcome, covered: row.covered, recordedAt: recordedAt, recordedBy: person, name: row.recordedName)
        default: throw InventoryError.unavailable
        }
        revision = row.revision
        guard let seats = Seats(rawValue: row.seats) else { throw InventoryError.unavailable }
        self.seats = seats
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

extension CustomerCancellationStore {
    /// Records nothing and returns nil when the person may not decide or when something changed.
    func resolve(_ request: FacilityCancellationRequest, revision: Int, problems: [FacilityRefund.Problem],
                 outcome: FacilityRefund.Outcome) async throws -> (revision: Int, recordedAt: Date)? {
        guard request.facilityID == facilityID else { throw InventoryError.unavailable }
        do {
            return try await authenticationDeadline {
                try await authenticationTransaction(client) { connection in
                    let rows = try await CheckoutTransaction.query(InventoryQueries.resolveFacilityRefund(facilityID: facilityID,
                        reservationID: request.reservationID, subjectID: request.subjectID, tokenHash: request.proof, seenRevision: revision,
                        seenProblems: problems.map(\.rawValue).joined(separator: ","), decision: outcome.rawValue), on: connection)
                    guard let source = rows.first else { return nil }
                    let row = try InventoryQueries.ResolveFacilityRefundRow(row: source)
                    guard rows.count == 1, row.revision == revision + 1 else { throw InventoryError.unavailable }
                    return (row.revision, row.recordedAt)
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            // The commit may have succeeded. The list shows it, and the same revision cannot record twice.
            throw InventoryError.unavailable
        }
    }

    /// Decides that the seats may go. The release login frees them later. Returns nil when something changed.
    func releaseSeats(_ request: FacilityCancellationRequest, revision: Int) async throws -> Date? {
        guard request.facilityID == facilityID else { throw InventoryError.unavailable }
        do {
            return try await authenticationDeadline {
                try await authenticationTransaction(client) { connection in
                    let rows = try await CheckoutTransaction.query(InventoryQueries.releaseFacilitySeats(facilityID: facilityID,
                        reservationID: request.reservationID, subjectID: request.subjectID, tokenHash: request.proof, seenRevision: revision),
                        on: connection)
                    guard rows.count <= 1 else { throw InventoryError.unavailable }
                    return try rows.first.map { try InventoryQueries.ReleaseFacilitySeatsRow(row: $0).decidedAt }
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            // The commit may have succeeded. The list shows it, and a booking has only one decision.
            throw InventoryError.unavailable
        }
    }
}

extension InventoryService {
    package func releaseSeats(facilityID: UUID, reservationID: UUID, revision: Int, csrfToken: String,
                              using connection: CustomerCancellationConnection?) async throws -> Date {
        guard (0...1000).contains(revision) else { throw InventoryError.invalidInput }
        let request = try await cancellationRequest(facilityID: facilityID, reservationID: reservationID, deciding: true, csrfToken: csrfToken)
        guard let connection else { throw InventoryError.unavailable }
        guard let decided = try await connection.store.releaseSeats(request, revision: revision) else { throw InventoryError.conflict }
        return decided
    }

    package func resolveRefund(facilityID: UUID, reservationID: UUID, revision: Int, problems: [FacilityRefund.Problem],
                               outcome: FacilityRefund.Outcome, csrfToken: String,
                               using connection: CustomerCancellationConnection?) async throws -> (revision: Int, recordedAt: Date) {
        guard (0...999).contains(revision), Set(problems).count == problems.count else { throw InventoryError.invalidInput }
        let request = try await cancellationRequest(facilityID: facilityID, reservationID: reservationID, deciding: true, csrfToken: csrfToken)
        guard let connection else { throw InventoryError.unavailable }
        guard let result = try await connection.store.resolve(request, revision: revision, problems: problems, outcome: outcome) else {
            throw InventoryError.conflict
        }
        return result
    }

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
