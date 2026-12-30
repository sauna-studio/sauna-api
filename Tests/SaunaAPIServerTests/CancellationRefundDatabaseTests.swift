import Foundation
import PostgresNIO
@testable import SaunaAPIDatabase
@testable import SaunaAPIIdentity

private actor DispatchRendezvous {
    let signal = AsyncStream<Void>.makeStream()
    var arrived = 0

    func meet() async throws {
        arrived += 1
        if arrived == 2 { signal.continuation.finish() }
        for await _ in signal.stream {}
        try Task.checkCancellation()
    }
}

extension CancellationScenarios {
    private typealias Reply = StripeRefundFixture.Reply
    private var preflight: [Reply] { StripeRefundFixture.preflight + [.body(.disputes(false))] }
    private var success: [Reply] {
        [.body(.refund("succeeded")), .body(.list("succeeded")), .body(.session),
         .body(.refundedIntent), .body(.disputes(false))]
    }
    private var dispatch: CancellationRefundStore { .init(client: sender, facilityID: east) }
    private var another: CancellationRefundStore { .init(client: observer, facilityID: east) }

    private func application(_ number: Int) -> CancellationRefundRequest {
        .init(facilityID: east, reservationID: id(1, number), requestID: id(3, number))
    }

    /// The executable accepted this application over HTTP. Its refund continues from there.
    static let acceptedByExecutable = 19

    private func prepared(_ number: Int) async throws -> CancellationRefundPlan {
        let request = application(number)
        if number != Self.acceptedByExecutable, try await dispatch.prepare(request) != nil { throw LocalDatabaseError.unavailable }
        guard let accepted = try await submit(number, .accept(full)), accepted.amount == full else {
            throw LocalDatabaseError.unavailable
        }
        async let first = dispatch.prepare(request)
        async let second = another.prepare(request)
        let (left, right) = try await (first, second)
        guard let left, let right, left.plan.matches(right.plan), left.plan.request == request,
              !left.stopped, !right.stopped, left.chargeDigest == nil, right.chargeDigest == nil else {
            throw LocalDatabaseError.unavailable
        }
        let plan = left.plan
        guard plan.startedMicroseconds >= accepted.acceptedMicroseconds,
              plan.checkoutMicroseconds == plan.paidMicroseconds + 1,
              plan.expiresMicroseconds == plan.paidMicroseconds + 3_600_000_000,
              plan.sessionID == "cs_test_accepted_\(number)", plan.paymentID == "pi_accepted_\(number)",
              plan.amountMinor == 1000, plan.currency == "JPY" else { throw LocalDatabaseError.unavailable }
        return plan
    }

    private func fixture(_ plan: CancellationRefundPlan, _ replies: [Reply]) throws -> StripeRefundFixture {
        let target = try plan.target(at: plan.startedMicroseconds)
        return StripeRefundFixture(replies, target: target, refundID: "re_" + plan.paymentID.dropFirst(3),
                                   created: plan.checkoutMicroseconds / 1_000_000, cancellation: plan.request.requestID)
    }

    private func coordinator(_ plan: CancellationRefundPlan, _ transport: StripeRefundFixture,
                             using store: CancellationRefundStore) throws -> CancellationRefundCoordinator {
        guard let url = URL(string: StripeSessionFixture.page) else { throw LocalDatabaseError.invalidConfiguration }
        return try CancellationRefundCoordinator(store: store, transport: transport, reservationPage: url,
            microseconds: { plan.startedMicroseconds + 60_000_000 })
    }

    private func verifyConcurrentSend() async throws {
        let plan = try await prepared(16)
        let rendezvous = DispatchRendezvous()
        let left = try fixture(plan, preflight + [.body(.refund("pending"))])
        let right = try fixture(plan, preflight + [.body(.refund("pending"))])
        await left.whenFetchingIntent { try await rendezvous.meet() }
        await right.whenFetchingIntent { try await rendezvous.meet() }
        let a = try coordinator(plan, left, using: dispatch)
        let b = try coordinator(plan, right, using: another)
        async let first = a.process(plan.request)
        async let second = b.process(plan.request)
        let results = try await [first, second]
        let requests = await left.requests + right.requests
        let pending = try await another.receipt(for: plan)
        let digest = try CheckoutTransaction.refundChargeDigest("ch_accepted_16")
        guard results.contains(.awaitingEvidence), results.contains(.recorded(.pending)),
              requests.filter({ $0.method == .post }).count == 1, pending.refundID == "re_accepted_16",
              !pending.stopped, pending.resolvedMicroseconds == nil,
              try await dispatch.prepare(plan.request)?.chargeDigest == digest else { throw LocalDatabaseError.unavailable }

        try await verifyNoRelease(16)
        let lookup = try fixture(plan, success)
        let recovery = try coordinator(plan, lookup, using: another)
        guard try await recovery.process(plan.request) == .recorded(.succeeded),
              try await recovery.process(plan.request) == .recorded(.succeeded),
              let resolved = try await dispatch.receipt(for: plan).resolvedMicroseconds,
              resolved >= plan.startedMicroseconds, try await another.receipt(for: plan).resolvedMicroseconds == resolved,
              try await submit(16, .outcome)?.amount == full else { throw LocalDatabaseError.unavailable }
        let reads = await lookup.requests
        guard reads.count == success.count, reads.first?.path == "/v1/refunds/re_accepted_16?expand%5B0%5D=charge",
              reads.allSatisfy({ $0.method == .get }) else { throw LocalDatabaseError.unavailable }

        try await dispatch.stop(plan, reason: .dispute)
        let stopped = try await another.receipt(for: plan)
        guard stopped.stopped, stopped.resolvedMicroseconds == resolved,
              try await recovery.process(plan.request) == .recorded(.stopped),
              await lookup.requests.count == reads.count else { throw LocalDatabaseError.unavailable }
    }

    private func verifyPostLoss() async throws {
        let plan = try await prepared(17)
        let transport = try fixture(plan, preflight + [.lost, .body(.list("pending")), .lost] + success)
        let worker = try coordinator(plan, transport, using: dispatch)
        do {
            _ = try await worker.process(plan.request)
            throw LocalDatabaseError.unavailable
        } catch InventoryError.unavailable {}
        let unknown = try await another.receipt(for: plan)
        guard unknown.refundID == nil, unknown.resolvedMicroseconds == nil, !unknown.stopped else {
            throw LocalDatabaseError.unavailable
        }
        try await verifyNoRelease(17)
        let next = try coordinator(plan, transport, using: another)
        do {
            _ = try await next.process(plan.request)
            throw LocalDatabaseError.unavailable
        } catch InventoryError.unavailable {}
        let identified = try await dispatch.receipt(for: plan)
        guard identified.refundID == "re_accepted_17", identified.resolvedMicroseconds == nil, !identified.stopped,
              try await worker.process(plan.request) == .recorded(.succeeded) else { throw LocalDatabaseError.unavailable }
        let requests = await transport.requests
        guard requests.count == 12, requests.filter({ $0.method == .post }).count == 1,
              requests[6].path == requests[7].path, requests[7].path == "/v1/refunds/re_accepted_17?expand%5B0%5D=charge"
        else { throw LocalDatabaseError.unavailable }
    }
}

extension CancellationScenarios {
    func dispatchCounts() async throws -> (permits: Int64, records: Int64) {
        for client in [sender, observer] {
            try await client.withConnection { connection in
                _ = try await CheckoutTransaction.query("SELECT pg_stat_force_next_flush()", on: connection)
            }
        }
        return try await observer.withConnection { connection in
            let rows = try await CheckoutTransaction.query("""
                SELECT coalesce(sum(calls) FILTER (WHERE funcname='authorize_once'),0)::bigint,
                       coalesce(sum(calls) FILTER (WHERE funcname='record_verified'),0)::bigint
                FROM pg_stat_user_functions WHERE schemaname='cancellation_refund'
                """, on: connection)
            guard rows.count == 1 else { throw LocalDatabaseError.unavailable }
            return try rows[0].decode((Int64, Int64).self)
        }
    }

    private func verifyPermitLoss(_ number: Int, at point: ConfirmationReplyLoss.Point) async throws {
        let plan = try await prepared(number)
        let before = try await dispatchCounts().permits
        let loss = ConfirmationReplyLoss(point)
        let (original, closed) = try await sender.withConnection { connection in
            (try await backend(connection, user: "sauna_dispatch_east"), connection.closeFuture)
        }
        let transport = try fixture(plan, preflight + preflight)
        let worker = try coordinator(plan, transport, using: dispatch)
        // The first transaction prepares the plan. Only the next transaction
        // grants permission, and the sole lease must be free during the GET.
        await transport.whenFetchingIntent {
            try await sender.withConnection { connection in
                guard try await backend(connection, user: "sauna_dispatch_east") == original else {
                    throw LocalDatabaseError.unavailable
                }
                try await loss.arm(on: connection)
            }
        }
        do {
            _ = try await worker.process(plan.request)
            throw LocalDatabaseError.unavailable
        } catch InventoryError.unavailable {}
        guard loss.didDrop, point != .commit || loss.delayedAfterDisconnect else { throw LocalDatabaseError.unavailable }
        try await closed.get()
        try await awaitDisconnect(original)
        let current = try await sender.withConnection { try await backend($0, user: "sauna_dispatch_east") }
        guard current != original, try await dispatchCounts().permits - before == 1,
              let result = try await another.prepare(plan.request),
              result.plan.matches(plan), !result.stopped else { throw LocalDatabaseError.unavailable }
        switch point {
        case .apply:
            guard result.chargeDigest == nil else { throw LocalDatabaseError.unavailable }
            do {
                _ = try await another.receipt(for: plan)
                throw LocalDatabaseError.unavailable
            } catch InventoryError.unavailable {}
        case .commit:
            let receipt = try await another.receipt(for: plan)
            guard result.chargeDigest != nil, receipt.refundID == nil, !receipt.stopped,
                  receipt.resolvedMicroseconds == nil, try await worker.process(plan.request) == .awaitingEvidence,
                  try await dispatchCounts().permits - before == 1 else { throw LocalDatabaseError.unavailable }
        }
        let requests = await transport.requests
        guard requests.count == (point == .commit ? 8 : 4),
              requests.allSatisfy({ $0.method == .get }) else { throw LocalDatabaseError.unavailable }
    }

    private func verifyDispatchStops() async throws {
        let otherBooking = try await prepared(2)
        let used = try CheckoutTransaction.refundChargeDigest("ch_accepted_16")
        guard try await dispatch.authorizeOnce(otherBooking, chargeDigest: used) == false,
              let conflict = try await another.prepare(otherBooking.request),
              conflict.stopped, conflict.chargeDigest == nil else { throw LocalDatabaseError.unavailable }

        let plan = try await prepared(23)
        let transport = try fixture(plan, preflight + [.body(.refund("failed"))])
        let worker = try coordinator(plan, transport, using: dispatch)
        guard try await worker.process(plan.request) == .recorded(.stopped) else { throw LocalDatabaseError.unavailable }
        let failed = try await another.receipt(for: plan)
        guard failed.stopped, failed.refundID == "re_accepted_23", failed.resolvedMicroseconds == nil,
              try await worker.process(plan.request) == .recorded(.stopped),
              await transport.requests.count == 5 else { throw LocalDatabaseError.unavailable }

        let unissued = try await prepared(24)
        let wrong = CancellationRefundStore(client: sender, facilityID: west)
        let digest = try CheckoutTransaction.refundChargeDigest("ch_accepted_24")
        do {
            _ = try await wrong.authorizeOnce(unissued, chargeDigest: digest)
            throw LocalDatabaseError.unavailable
        } catch InventoryError.invalidInput {}
        do {
            _ = try await dispatch.record(unissued, chargeDigest: digest, refundID: "re_accepted_24",
                                          observation: .succeeded)
            throw LocalDatabaseError.unavailable
        } catch InventoryError.unavailable {}
        let external = try fixture(unissued, [.body(.list("pending"))])
        let stopped = try coordinator(unissued, external, using: another)
        guard try await stopped.process(unissued.request) == .recorded(.stopped),
              try await stopped.process(unissued.request) == .recorded(.stopped),
              let saved = try await dispatch.prepare(unissued.request), saved.stopped, saved.chargeDigest == nil,
              await external.requests.count == 1 else { throw LocalDatabaseError.unavailable }
    }

    func additionalRefund() async throws -> CancellationRefundPlan {
        let plan = try await prepared(28)
        let transport = try fixture(plan, preflight + [.body(.refund("succeeded"))] + success)
        let worker = try coordinator(plan, transport, using: dispatch)
        // The schedule finds the refund, sends it once and then leaves it alone. The other bookings are not part of this check.
        let others = Set(try await dispatch.pending(after: nil, limit: 100).map(\.reservationID)).subtracting([plan.request.reservationID])
        let store = dispatch
        let all = try await store.pending(after: nil, limit: 100)
        var paged: [CancellationRefundRequest] = []
        while let next = try await store.pending(after: paged.last?.reservationID, limit: 1).first, paged.count < all.count { paged.append(next) }
        guard all.count > 1, paged == all, try await store.pending(after: all.last?.reservationID, limit: 1).isEmpty else {
            throw LocalDatabaseError.unavailable
        }
        let runner = CancellationRefundRunner(pending: { try await store.pending(after: $0, limit: $1) }, process: { try await worker.process($0) })
        guard others.isSuperset(of: [19, 21].map { id(1, $0) }), others.isDisjoint(with: [6, 16, 17, 2, 23, 24].map { id(1, $0) }),
              try await runner.processNext(after: nil, skipping: others) == CancellationBatch(finished: 1),
              try await runner.processNext(after: nil, skipping: others) == CancellationBatch(),
              await transport.requests.filter({ $0.method == .post }).count == 1 else {
            throw LocalDatabaseError.unavailable
        }
        // A later look reads the same refund again, saves the time and sends nothing.
        let checks = try fixture(plan, success)
        let checker = CancellationRefundRunner(pending: { _, _ in [plan.request] },
            process: { [checking = try coordinator(plan, checks, using: dispatch)] in try await checking.check($0) })
        guard try await store.dueChecks(after: nil, limit: 100).isEmpty,
              try await checker.processNext(after: nil) == CancellationBatch(finished: 1),
              await checks.requests.count == success.count, await checks.requests.allSatisfy({ $0.method == .get }),
              try await store.dueChecks(after: nil, limit: 100).isEmpty else {
            throw LocalDatabaseError.unavailable
        }
        return plan
    }

    func verifyDispatch() async throws {
        guard try await dispatch.prepare(application(6)) == nil else { throw LocalDatabaseError.unavailable }
        for size in [0, 101] {
            do {
                _ = try await dispatch.pending(after: nil, limit: size)
                throw LocalDatabaseError.unavailable
            } catch InventoryError.unavailable {}
            do {
                _ = try await dispatch.dueChecks(after: nil, limit: size)
                throw LocalDatabaseError.unavailable
            } catch InventoryError.unavailable {}
        }
        try await verifyConcurrentSend()
        try await verifyPostLoss()
        try await verifyPermitLoss(Self.acceptedByExecutable, at: .apply)
        try await verifyPermitLoss(21, at: .commit)
        try await verifyDispatchStops()
    }
}
