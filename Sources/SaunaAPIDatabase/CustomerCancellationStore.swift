import Foundation
import PostgresNIO
import SaunaAPIIdentity
import Synchronization

enum CustomerCancellationAction: Sendable {
    case accept(CancellationSnapshot.Estimate)
    case outcome
}

struct CustomerCancellationReceipt: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    let amount: CancellationSnapshot.Estimate
    let acceptedMicroseconds: Int64

    var description: String { "CustomerCancellationReceipt(<redacted>)" }
    var debugDescription: String { description }

    fileprivate init(_ row: InventoryQueries.AcceptCancellationRow) throws {
        let amount = CancellationSnapshot.Estimate.calculated(currency: row.currency, feeMinor: row.feeMinor,
                                                               refundMinor: row.refundMinor)
        guard amount.isCustomerCancellationAmount,
              (-62_135_596_800_000_000..<253_402_300_800_000_000).contains(row.acceptedMicroseconds) else {
            throw InventoryError.unavailable
        }
        self.amount = amount
        acceptedMicroseconds = row.acceptedMicroseconds
    }
}

extension CancellationSnapshot.Estimate {
    var isCustomerCancellationAmount: Bool {
        guard case let .calculated(currency, fee, refund) = self else { return false }
        return currency.utf8.count == 3 && currency.utf8.allSatisfy { (65...90).contains($0) } &&
            ((fee > 0 && refund == 0) || (fee == 0 && refund > 0))
    }
}

protocol CustomerCancellationProcessing: Sendable {
    func process(_ request: CustomerCancellationRequest) async throws -> CustomerCancellationReceipt?
}

struct CustomerCancellationStore: CustomerCancellationProcessing {
    let client: PostgresClient
    let facilityID: UUID

    func process(_ request: CustomerCancellationRequest) async throws -> CustomerCancellationReceipt? {
        guard request.facilityID == facilityID else { throw InventoryError.invalidInput }
        switch request.action {
        case .accept(let amount): return try await accept(request, amount: amount)
        case .outcome: return try await outcome(request)
        }
    }

    private func accept(_ request: CustomerCancellationRequest,
                        amount: CancellationSnapshot.Estimate) async throws -> CustomerCancellationReceipt? {
        let awaitingCommit = Mutex<CustomerCancellationReceipt?>(nil)
        do {
            return try await authenticationDeadline {
                try await authenticationTransaction(client) { connection -> CustomerCancellationReceipt? in
                    guard let receipt = try await Self.read(request.acceptQuery(),
                        as: InventoryQueries.AcceptCancellationRow.self, on: connection) else { return nil }
                    guard receipt.amount == amount else { throw InventoryError.unavailable }
                    awaitingCommit.withLock { $0 = receipt }
                    return receipt
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            // A missing COMMIT reply cannot establish a rollback. Only the
            // same receipt, read on a fresh lease, can confirm this request.
            guard let pending = awaitingCommit.withLock({ $0 }),
                  try await outcome(request) == pending else { throw InventoryError.unavailable }
            return pending
        }
    }

    private func outcome(_ request: CustomerCancellationRequest) async throws -> CustomerCancellationReceipt? {
        do {
            return try await authenticationDeadline {
                try await authenticationConnection(client) { connection in
                    try await Self.read(request.outcomeQuery(), as: InventoryQueries.CancellationOutcomeRow.self,
                                        on: connection)
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw InventoryError.unavailable
        }
    }

    private static func read(_ sql: PostgresQuery, as type: InventoryQueries.AcceptCancellationRow.Type,
                             on connection: PostgresConnection) async throws -> CustomerCancellationReceipt? {
        let rows = try await CheckoutTransaction.query(sql, on: connection)
        guard let row = rows.first else { return nil }
        guard rows.count == 1 else { throw InventoryError.unavailable }
        return try CustomerCancellationReceipt(type.init(row: row))
    }
}
