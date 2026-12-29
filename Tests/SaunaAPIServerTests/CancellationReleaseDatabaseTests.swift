import Foundation
import PostgresNIO
@testable import SaunaAPIDatabase
@testable import SaunaAPIIdentity

extension CancellationScenarios {
    private var releases: CancellationReleaseStore { .init(client: release, facilityID: east) }
    private var parallel: CancellationReleaseStore { .init(client: concurrent, facilityID: east) }

    private func request(_ number: Int, _ path: CancellationReleaseRequest.Path,
                         requestID: Int? = nil) -> CancellationReleaseRequest {
        .init(facilityID: east, reservationID: id(1, number), requestID: id(3, requestID ?? number), path: path)
    }

    func verifyReleaseAccess() async throws {
        for client in [app, writer, peer, sender, observer] {
            try await client.withConnection { connection in
                try await denied("SET ROLE sauna_release_east", on: connection)
                try await denied("SET ROLE sauna_release_owner", on: connection)
                try await denied(InventoryQueries.completeAfterRefund(facilityID: east,
                    reservationID: id(1, 1), requestID: id(3, 1)), on: connection)
                try await denied(InventoryQueries.completeWithoutRefund(facilityID: east,
                    reservationID: id(1, 6), requestID: id(3, 6)), on: connection)
                try await denied(InventoryQueries.pendingReleases(facilityID: east, afterReservation: nil, pageSize: 1), on: connection)
            }
        }
        for client in [release, concurrent] {
            try await client.withConnection { connection in
                _ = try await backend(connection, user: "sauna_release_east")
                try await denied("SET ROLE sauna_release_owner", on: connection)
                try await denied("SET ROLE sauna_cancel_east", on: connection)
                try await denied("SET ROLE sauna_dispatch_east", on: connection)
                try await denied("SET ROLE sauna_app", on: connection)
                try await denied("SELECT token_hash FROM public.auth_sessions LIMIT 1", on: connection)
                try await denied("SELECT refund_key FROM public.cancellation_refund_results LIMIT 1", on: connection)
                try await denied("UPDATE public.inventory_claims SET released_at=clock_timestamp() WHERE false", on: connection)
                try await denied("SELECT cancellation_release.require_facility(\(east))", on: connection)
                try await denied(InventoryQueries.prepareCancellationRefund(facilityID: east,
                    reservationID: id(1, 1), requestID: id(3, 1)), on: connection)
                try await denied(InventoryQueries.completeAfterRefund(facilityID: west,
                    reservationID: id(1, 18), requestID: id(3, 18)), on: connection)
                try await denied(InventoryQueries.pendingReleases(facilityID: west, afterReservation: nil, pageSize: 1), on: connection)
            }
        }
        let mismatch = CancellationReleaseStore(client: release, facilityID: west)
        do {
            _ = try await mismatch.complete(request(1, .afterRefund))
            throw LocalDatabaseError.unavailable
        } catch InventoryError.invalidInput {}
        do {
            _ = try await mismatch.outcome(for: request(1, .afterRefund))
            throw LocalDatabaseError.unavailable
        } catch InventoryError.invalidInput {}
    }

    func verifyNoRelease(_ number: Int) async throws {
        for path in [CancellationReleaseRequest.Path.withoutRefund, .afterRefund] {
            let check = request(number, path)
            guard try await releases.complete(check) == nil,
                  try await parallel.outcome(for: check) == nil else { throw LocalDatabaseError.unavailable }
        }
    }

    func releaseCounts() async throws -> (writes: Int64, reads: Int64, updates: Int64) {
        for client in [release, concurrent] {
            try await client.withConnection { connection in
                _ = try await CheckoutTransaction.query("SELECT pg_stat_force_next_flush()", on: connection)
            }
        }
        return try await concurrent.withConnection { connection in
            let rows = try await CheckoutTransaction.query("""
                SELECT coalesce(sum(calls) FILTER (
                           WHERE funcname IN ('complete_without_refund','complete_after_refund')),0)::bigint,
                       coalesce(sum(calls) FILTER (
                           WHERE funcname IN ('outcome','refunded_outcome')),0)::bigint,
                       coalesce(sum(calls) FILTER (WHERE funcname='write_release'),0)::bigint
                FROM pg_stat_user_functions WHERE schemaname='cancellation_release'
                """, on: connection)
            guard rows.count == 1 else { throw LocalDatabaseError.unavailable }
            return try rows[0].decode((Int64, Int64, Int64).self)
        }
    }

    private func verifyReleaseLoss(_ target: CancellationReleaseRequest, at point: ConfirmationReplyLoss.Point) async throws {
        guard try await parallel.outcome(for: target) == nil else { throw LocalDatabaseError.unavailable }
        let before = try await releaseCounts()
        let loss = ConfirmationReplyLoss(point)
        let (original, closed) = try await release.withConnection { connection in
            let pid = try await backend(connection, user: "sauna_release_east")
            try await loss.arm(on: connection)
            return (pid, connection.closeFuture)
        }
        let result: CancellationReleaseReceipt?
        switch point {
        case .apply:
            do {
                _ = try await releases.complete(target)
                throw LocalDatabaseError.unavailable
            } catch InventoryError.unavailable { result = nil }
        case .commit:
            result = try await releases.complete(target)
            guard result?.request == target else { throw LocalDatabaseError.unavailable }
        }
        guard loss.didDrop, point != .commit || loss.delayedAfterDisconnect else { throw LocalDatabaseError.unavailable }
        try await closed.get()
        try await awaitDisconnect(original)
        let current = try await release.withConnection { try await backend($0, user: "sauna_release_east") }
        // Both completion functions perform one lookup inside the transaction.
        // Only a lost COMMIT reply warrants a second read on a fresh lease.
        let after = try await releaseCounts()
        guard current != original, after.writes - before.writes == 1, after.updates - before.updates == 1,
              after.reads - before.reads == (point == .commit ? 2 : 1),
              try await parallel.outcome(for: target) == result, try await releases.outcome(for: target) == result else {
            throw LocalDatabaseError.unavailable
        }
    }
}

extension CancellationScenarios {
    private func concurrentCompletion(_ target: CancellationReleaseRequest,
                                      expectedResolution: Int64? = nil) async throws -> CancellationReleaseReceipt {
        let before = try await releaseCounts()
        async let left = releases.complete(target)
        async let right = parallel.complete(target)
        let (a, b) = try await (left, right)
        guard let receipt = a, receipt == b, receipt.request == target, receipt.resolvedMicroseconds > 0,
              receipt.resolvedMicroseconds <= receipt.releasedMicroseconds,
              try await releases.outcome(for: target) == receipt,
              try await parallel.complete(target) == receipt,
              try await releaseCounts().updates - before.updates == 1 else { throw LocalDatabaseError.unavailable }
        if target.path == .withoutRefund {
            guard receipt.resolvedMicroseconds == receipt.releasedMicroseconds else { throw LocalDatabaseError.unavailable }
        } else {
            guard receipt.resolvedMicroseconds == expectedResolution else { throw LocalDatabaseError.unavailable }
        }
        return receipt
    }

    func verifyReleases() async throws {
        for number in [2, 3, 16, 19, 21, 23, 24] { try await verifyNoRelease(number) }
        let kept = request(6, .withoutRefund)
        let paid = request(17, .afterRefund)
        // Refunds that are pending, failed or stopped are not listed. One booking per page still reaches the end.
        guard try await releases.pending(after: nil, limit: 100) == [kept, paid],
              try await releases.pending(after: nil, limit: 1) == [kept],
              try await releases.pending(after: kept.reservationID, limit: 1) == [paid],
              try await releases.pending(after: paid.reservationID, limit: 1).isEmpty else { throw LocalDatabaseError.unavailable }
        for size in [0, 101] {
            do {
                _ = try await releases.pending(after: nil, limit: size)
                throw LocalDatabaseError.unavailable
            } catch InventoryError.unavailable {}
        }
        let wrong = [request(6, .afterRefund), request(17, .withoutRefund),
                     request(6, .withoutRefund, requestID: 17), request(17, .afterRefund, requestID: 6)]
        for check in wrong {
            guard try await releases.complete(check) == nil else { throw LocalDatabaseError.unavailable }
        }
        try await verifyReleaseLoss(kept, at: .apply)
        _ = try await concurrentCompletion(kept)
        try await verifyReleaseLoss(paid, at: .commit)
        let refunds = CancellationRefundStore(client: observer, facilityID: east)
        let previous = CancellationRefundRequest(facilityID: east, reservationID: paid.reservationID,
                                                  requestID: paid.requestID)
        guard let plan = try await refunds.prepare(previous)?.plan,
              let confirmed = try await refunds.receipt(for: plan).resolvedMicroseconds,
              let recovered = try await parallel.outcome(for: paid), recovered.resolvedMicroseconds == confirmed,
              try await releases.complete(paid) == recovered else { throw LocalDatabaseError.unavailable }
        for check in wrong {
            guard try await releases.outcome(for: check) == nil,
                  try await parallel.complete(check) == nil else { throw LocalDatabaseError.unavailable }
        }
        let additional = try await additionalRefund()
        let another = request(28, .afterRefund)
        let resolved = try await refunds.receipt(for: additional).resolvedMicroseconds
        let completed = try await concurrentCompletion(another, expectedResolution: resolved)
        try await refunds.stop(additional, reason: .dispute)
        guard try await refunds.receipt(for: additional).stopped,
              try await releases.complete(another) == completed, try await parallel.outcome(for: another) == completed,
              try await submit(28, .outcome)?.amount == full else { throw LocalDatabaseError.unavailable }
    }
}
