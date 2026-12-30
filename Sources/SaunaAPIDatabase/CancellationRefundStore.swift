import Foundation
import PostgresNIO
import SaunaAPIIdentity

struct CancellationRefundStore: CancellationRefundRecording, CustomStringConvertible, CustomDebugStringConvertible {
    let client: PostgresClient
    let facilityID: UUID
    var description: String { "CancellationRefundStore(<redacted>)" }
    var debugDescription: String { description }

    /// Refunds without a recorded success or stop, in booking order. Being listed permits nothing.
    func pending(after reservationID: UUID?, limit: Int) async throws -> [CancellationRefundRequest] {
        try await list {
            try InventoryQueries.pendingRefunds(facilityID: facilityID, afterReservation: reservationID, pageSize: limit)
        } decode: { source in
            let row = try InventoryQueries.PendingRefundsRow(row: source)
            return (row.reservationID, row.requestID)
        }
    }

    /// Recorded successes whose next lookup is due, in booking order.
    func dueChecks(after reservationID: UUID?, limit: Int) async throws -> [CancellationRefundRequest] {
        try await list {
            try InventoryQueries.dueRefundChecks(facilityID: facilityID, afterReservation: reservationID, pageSize: limit)
        } decode: { source in
            let row = try InventoryQueries.DueRefundChecksRow(row: source)
            return (row.reservationID, row.requestID)
        }
    }

    private func list(_ query: @escaping @Sendable () throws -> PostgresQuery,
                      decode: @escaping @Sendable (PostgresRow) throws -> (UUID, UUID)) async throws -> [CancellationRefundRequest] {
        do {
            return try await authenticationDeadline {
                try await authenticationConnection(client) { connection in
                    try await CheckoutTransaction.query(query(), on: connection).map { source in
                        let (reservationID, requestID) = try decode(source)
                        return CancellationRefundRequest(facilityID: facilityID, reservationID: reservationID, requestID: requestID)
                    }
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw InventoryError.unavailable
        }
    }

    func markChecked(_ plan: CancellationRefundPlan) async throws {
        let request = plan.request
        try await execute(request, query: {
            try InventoryQueries.recordRefundCheck(facilityID: request.facilityID,
                reservationID: request.reservationID, requestID: request.requestID, refundKey: plan.key)
        }) { row in
            guard let row, try InventoryQueries.RecordRefundCheckRow(row: row).recorded else {
                throw InventoryError.unavailable
            }
        }
    }

    func prepare(_ request: CancellationRefundRequest) async throws -> CancellationRefundPreparation? {
        try await execute(request, query: {
            try InventoryQueries.prepareCancellationRefund(facilityID: request.facilityID,
                reservationID: request.reservationID, requestID: request.requestID)
        }) { row in
            guard let row else { return nil }
            let result = try InventoryQueries.PrepareCancellationRefundRow(row: row)
            let plan = CancellationRefundPlan(request: request, key: result.refundKey, createKey: result.createKey,
                sessionID: result.sessionID, paymentID: result.paymentID, currency: result.currency,
                amountMinor: result.refundMinor, startedMicroseconds: result.startedMicroseconds,
                checkoutMicroseconds: result.checkoutMicroseconds, expiresMicroseconds: result.expiresMicroseconds,
                paidMicroseconds: result.paidMicroseconds)
            return CancellationRefundPreparation(plan: plan, chargeDigest: result.chargeDigest, stopped: result.stopped)
        }
    }

    func receipt(for plan: CancellationRefundPlan) async throws -> CancellationRefundReceipt {
        let request = plan.request
        return try await execute(request, query: {
            try InventoryQueries.cancellationRefundReceipt(facilityID: request.facilityID,
                reservationID: request.reservationID, requestID: request.requestID, refundKey: plan.key)
        }) { row in
            guard let row else { throw InventoryError.unavailable }
            let result = try InventoryQueries.CancellationRefundReceiptRow(row: row)
            return CancellationRefundReceipt(request: request, key: plan.key, refundID: result.refundID,
                resolvedMicroseconds: result.resolvedMicroseconds, stopped: result.stopped)
        }
    }

    func authorizeOnce(_ plan: CancellationRefundPlan, chargeDigest: Data) async throws -> Bool {
        let request = plan.request
        // A refusal can also persist a conflict. Throwing would undo the stop.
        // A later receipt cannot recover the right to send after a lost COMMIT.
        return try await execute(request, query: {
            try InventoryQueries.authorizeCancellationRefund(facilityID: request.facilityID,
                reservationID: request.reservationID, requestID: request.requestID, refundKey: plan.key,
                startedMicroseconds: plan.startedMicroseconds, createKey: plan.createKey, sessionID: plan.sessionID,
                paymentID: plan.paymentID, currency: plan.currency, refundMinor: plan.amountMinor,
                checkoutMicroseconds: plan.checkoutMicroseconds, expiresMicroseconds: plan.expiresMicroseconds,
                paidMicroseconds: plan.paidMicroseconds, chargeDigest: chargeDigest)
        }) { row in
            guard let row else { throw InventoryError.unavailable }
            return try InventoryQueries.AuthorizeCancellationRefundRow(row: row).authorized
        }
    }

    func stop(_ plan: CancellationRefundPlan, reason: CancellationRefundStop) async throws {
        let request = plan.request
        try await execute(request, query: {
            try InventoryQueries.stopCancellationRefund(facilityID: request.facilityID,
                reservationID: request.reservationID, requestID: request.requestID,
                refundKey: plan.key, paymentID: plan.paymentID, reason: reason.rawValue)
        }) { row in
            guard let row, try InventoryQueries.StopCancellationRefundRow(row: row).stopped else {
                throw InventoryError.unavailable
            }
        }
    }

    func record(_ plan: CancellationRefundPlan, chargeDigest: Data, refundID: String,
                observation: CancellationRefundObservation) async throws -> CancellationRefundResult {
        let request = plan.request
        return try await execute(request, query: {
            try InventoryQueries.recordCancellationRefund(facilityID: request.facilityID,
                reservationID: request.reservationID, requestID: request.requestID, refundKey: plan.key,
                paymentID: plan.paymentID, chargeDigest: chargeDigest, currency: plan.currency,
                refundMinor: plan.amountMinor, refundID: refundID, observation: observation.rawValue)
        }) { row in
            guard let row, let raw = try InventoryQueries.RecordCancellationRefundRow(row: row).result,
                  let result = CancellationRefundResult(rawValue: raw) else { throw InventoryError.unavailable }
            return result
        }
    }

    private func execute<Value: Sendable>(_ request: CancellationRefundRequest,
        query: @escaping @Sendable () throws -> PostgresQuery,
        decode: @escaping @Sendable (PostgresRow?) throws -> Value) async throws -> Value {
        guard request.facilityID == facilityID else { throw InventoryError.invalidInput }
        do {
            return try await authenticationDeadline {
                try await authenticationTransaction(client) { connection in
                    let rows = try await CheckoutTransaction.query(query(), on: connection)
                    guard rows.count <= 1 else { throw InventoryError.unavailable }
                    return try decode(rows.first)
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw InventoryError.unavailable
        }
    }
}
