import Foundation
import PostgresNIO
@testable import SaunaAPIDatabase
@testable import SaunaAPIServer
import Testing

private typealias Reconciler = CheckoutReconciliationStore
private enum PollError: Error { case unavailable, stop }

struct CheckoutReconciliationSchedulerTests {
    @Test func idleAndFailedPollsWaitBeforeReadingAgain() async {
        actor Polls {
            var reads = 0
            var waits: [Int] = []
            func read() throws -> Reconciler.Batch {
                reads += 1
                if reads == 1 { throw PollError.unavailable }
                return .init(attempted: 0, failed: 0, next: nil)
            }
            func pause() throws {
                waits.append(reads)
                if waits.count == 2 { throw PollError.stop }
            }
        }
        let polls = Polls()
        let scheduler = CheckoutReconciliationScheduler(reconcile: { _ in try await polls.read() }, sleep: { delay in
            #expect(delay == .seconds(5))
            try await polls.pause()
        })
        await #expect(throws: PollError.stop) { try await scheduler.run() }
        #expect(await polls.waits == [1, 2])
    }

    @Test func cancellationDuringIdleWaitStopsTheScheduler() async throws {
        actor Polls {
            var count = 0
            func read() { count += 1 }
        }
        let polls = Polls()
        let (idle, signal) = AsyncStream<Void>.makeStream()
        let scheduler = CheckoutReconciliationScheduler(reconcile: { _ in
            await polls.read()
            return .init(attempted: 0, failed: 0, next: nil)
        }, sleep: { _ in
            signal.yield(())
            try await Task.sleep(for: .seconds(30))
            Issue.record("Idle wait did not respond to cancellation")
        })
        let worker = Task {
            defer { signal.finish() }
            try await scheduler.run()
        }
        let waiting = await idle.first(where: { _ in true }) != nil
        worker.cancel()
        try await worker.value
        #expect(waiting)
        #expect(await polls.count == 1)
    }
}

private extension CartFixture {
    func creatingCheckouts(ids: [UUID], users: [UUID]) async throws {
        try await execute("INSERT INTO public.users(id) SELECT unnest(\(users)::uuid[])")
        try await execute("""
            INSERT INTO public.cart_quotes(facility_id,id,user_id,currency,total_minor,issued_at,expires_at)
            SELECT \(facility),id,user_id,'JPY',100,now(),now()+interval '15 minutes'
            FROM unnest(\(ids)::uuid[],\(users)::uuid[]) AS orders(id,user_id)
            """)
        try await execute("""
            INSERT INTO public.inventory_holds(facility_id,id,user_id,quote_id,request_id,created_at,expires_at,state)
            SELECT facility_id,id,user_id,id,gen_random_uuid(),issued_at,expires_at,'pending_payment'
            FROM public.cart_quotes WHERE facility_id=\(facility)
            """)
        try await execute("""
            INSERT INTO public.reservations(facility_id,id,user_id,status,currency,total_minor)
            SELECT facility_id,id,user_id,'pending_payment',currency,total_minor
            FROM public.cart_quotes WHERE facility_id=\(facility)
            """)
        try await execute("""
            INSERT INTO public.reservation_holds(facility_id,reservation_id,user_id,hold_id,reservation_status)
            SELECT facility_id,id,user_id,id,status FROM public.reservations WHERE facility_id=\(facility)
            """)
        try await execute("""
            INSERT INTO public.checkout_attempts(facility_id,reservation_id,user_id,reservation_status,create_key,
                refund_key,currency,total_minor,expires_at,created_at)
            SELECT facility_id,id,user_id,'pending_payment',gen_random_uuid(),gen_random_uuid(),
                   currency,total_minor,expires_at,issued_at
            FROM public.cart_quotes WHERE facility_id=\(facility)
            """)
    }
}

private func withCreatingCheckouts(
    count: UInt8, _ body: @escaping @Sendable (CartFixture, [UUID], CheckoutStub) async throws -> Void
) async throws {
    try await withFacilityHTTPFixture { base in
        let f = CartFixture(base: base)
        let ids = (0..<count).map { UUID(uuid: (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,$0)) }
        let users = ids.map { _ in UUID() }
        func cleanup() async throws {
            try await f.cleanup()
            try await f.execute("DELETE FROM public.users WHERE id=ANY(\(users)::uuid[])")
        }
        do {
            try await f.creatingCheckouts(ids: ids.reversed(), users: users)
            try await body(f, ids, CheckoutStub())
        } catch {
            try await cleanup()
            throw error
        }
        try await cleanup()
    }
}

extension CheckoutHTTPTests {
    @Test func missingNotificationKeepsOnTimePaymentAndFreesConnectionsBeforeLookup() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, _ in
            let pool = f.base.pool
            let store = Reconciler(client: pool, facilityID: f.facility, gateway: gateway,
                                   clock: { deadline.addingTimeInterval(120) })
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline.addingTimeInterval(-1)))
            await gateway.whenRetrieving {
                let locked = try await pool.query("""
                    SELECT 1 FROM public.facilities f
                    JOIN public.reservation_holds l ON l.facility_id=f.id
                    JOIN public.inventory_holds h ON h.facility_id=f.id AND h.id=l.hold_id
                    JOIN public.reservations r ON r.facility_id=f.id AND r.id=l.reservation_id
                    JOIN public.checkout_attempts a ON a.facility_id=f.id AND a.reservation_id=r.id
                    WHERE f.id=\(f.facility) AND r.id=\(booking.reservationID)
                    FOR UPDATE OF f,h,r,a NOWAIT
                    """).collect()
                #expect(locked.count == 1)
            }
            // The fixture has four connections. The provider callback needs the last one.
            let batch = try await pool.withConnection { _ in
                try await pool.withConnection { _ in
                    try await pool.withConnection { _ in try await store.reconcile() }
                }
            }
            #expect(batch.attempted == 1)
            #expect(batch.failed == 0)
            try await f.checkCheckout(booking, state: "paid_on_time")
            try await f.checkReceipts(booking, count: 0)
            let done = try await store.reconcile()
            #expect(done.attempted == 0)
            #expect(await gateway.retrievals == 1)
            #expect(await gateway.refundCount == 0)
        }
    }

    @Test func delayedAndReorderedNotificationsCannotReverseAReconciledPayment() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, _ in
            let store = Reconciler(client: f.base.pool, facilityID: f.facility, gateway: gateway, clock: { deadline })
            let inbox = CheckoutEventStore(client: f.base.pool)
            let paid = CheckoutEventFixture(sessionID: gateway.sessionID,
                kind: "checkout.session.async_payment_succeeded", paymentID: gateway.paymentID)
            let unpaid = CheckoutEventFixture(sessionID: gateway.sessionID, paid: false, paymentID: gateway.paymentID)
            await gateway.whenRetrieving {
                let receipt = try await inbox.record(paid.signed())
                #expect(receipt == .recorded)
            }
            let stale = try await store.reconcile()
            #expect(stale.attempted == 1)
            #expect(stale.failed == 0)
            try await f.checkCheckout(booking, state: "payment_unresolved")
            #expect(await gateway.expirations == 0)
            #expect(try await inbox.record(unpaid.signed()) == .recorded)
            await gateway.setSession(.expiredUnpaid)
            let expired = try await store.reconcile()
            #expect(expired.attempted == 1)
            #expect(expired.failed == 0)
            #expect(await gateway.retrievals == 2)
            try await f.checkCheckout(booking, state: "payment_unresolved")
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline.addingTimeInterval(-1)))
            let settled = try await store.reconcile()
            #expect(settled.failed == 0)
            #expect(try await inbox.record(paid.signed()) == .duplicate)
            try await f.checkReceipts(booking, count: 2)
            try await f.checkCheckout(booking, state: "paid_on_time")
            #expect(await gateway.refundCount == 0)
        }
    }

    @Test func missingLatePaymentAndLostRefundResponseConvergeWithoutResending() async throws {
        actor Rounds {
            var attempts: [Int] = []
            var failures: [Int] = []
            var pauses = 0
            func record(_ batch: Reconciler.Batch) {
                attempts.append(batch.attempted)
                failures.append(batch.failed)
            }
            func pause() -> Int {
                pauses += 1
                #expect(attempts.count == pauses)
                return pauses
            }
        }
        try await withOpenCheckout { f, booking, gateway, deadline, _ in
            let store = Reconciler(client: f.base.pool, facilityID: f.facility, gateway: gateway, clock: { deadline })
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            await gateway.setRefund(.pending, fault: .lostResponse)
            let rounds = Rounds()
            let scheduler = CheckoutReconciliationScheduler(reconcile: { cursor in
                let batch = try await store.reconcile(after: cursor)
                await rounds.record(batch)
                return batch
            }, sleep: { delay in
                #expect(delay == .seconds(5))
                switch await rounds.pause() {
                case 1:
                    try await f.checkCheckout(booking, state: "refunding")
                    await gateway.allowRecovery()
                    await gateway.setRefund(.pending)
                case 2:
                    try await f.checkCheckout(booking, state: "refund_pending")
                    await gateway.setRefund(.succeeded)
                case 3:
                    try await f.checkCheckout(booking, state: "refunded", released: true)
                default:
                    throw PollError.stop
                }
            })
            await #expect(throws: PollError.stop) { try await scheduler.run() }
            #expect(await rounds.attempts == [1, 1, 1, 0])
            #expect(await rounds.failures == [1, 0, 0, 0])
            try await f.checkCheckout(booking, state: "refunded", released: true)
            try await f.checkRefundHistory(booking, ["open -> refunding", "refunding -> refund_pending",
                                                     "refund_pending -> refunded"])
            try await f.checkReceipts(booking, count: 0)
            #expect(await gateway.refundCount == 1)
            #expect(await gateway.refundLookups == 1)
        }
    }

    @Test func failedRefundLeavesTheSweepAndKeepsAllClaimsForStaff() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, _ in
            let store = Reconciler(client: f.base.pool, facilityID: f.facility, gateway: gateway,
                                   clock: { deadline.addingTimeInterval(5) })
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline.addingTimeInterval(1)))
            await gateway.setRefund(.failed)
            let failed = try await store.reconcile()
            #expect(failed.attempted == 1)
            #expect(failed.failed == 0)
            let done = try await store.reconcile()
            #expect(done.attempted == 0)
            try await f.checkCheckout(booking, state: "refund_failed")
            #expect(await gateway.refundCount == 1)
            #expect(await gateway.refundLookups == 0)
        }
    }

    @Test func unknownPaymentRetainsInventoryUntilFinalUnpaidExpiry() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, _ in
            let store = Reconciler(client: f.base.pool, facilityID: f.facility, gateway: gateway, clock: { deadline })
            await gateway.setSession(.unknown)
            let unknown = try await store.reconcile()
            #expect(unknown.attempted == 1)
            #expect(unknown.failed == 0)
            #expect(await gateway.retrievals == 1)
            try await f.checkCheckout(booking, state: "open")
            await gateway.setSession(.open(url: gateway.url))
            let resolved = try await store.reconcile()
            #expect(resolved.failed == 0)
            #expect(await gateway.expirations == 1)
            try await f.checkCheckout(booking, state: "expired", released: true)
            try await f.checkRefundHistory(booking, [])
            let done = try await store.reconcile()
            #expect(done.attempted == 0)
        }
    }

    @Test(arguments: [31, 32])
    func reconciliationRestartsWhenTheCursorOrLookaheadSettles(settledIndex: Int) async throws {
        try await withCreatingCheckouts(count: 33) { f, ids, gateway in
            let store = Reconciler(client: f.base.pool, facilityID: f.facility, gateway: gateway)
            let other = Reconciler(client: f.base.pool, facilityID: f.base.facilityB, gateway: gateway)
            await gateway.whenRecovering { throw PollError.unavailable }
            let first = try await store.reconcile()
            #expect(first.attempted == 32)
            #expect(first.failed == 1)
            let cursor = try #require(first.next)
            let ordered = await gateway.recoveredInOrder(Array(ids.prefix(32)))
            #expect(ordered)
            await #expect(throws: InventoryError.invalidInput) { try await other.reconcile(after: cursor) }
            let foreign = try await other.reconcile()
            #expect(foreign.attempted == 0)
            #expect(await gateway.recoveries == 32)

            let settled = ids[settledIndex]
            try await f.execute("""
                UPDATE public.checkout_attempts SET state='paid_on_time',paid_at=created_at,
                    session_id=\(gateway.sessionID),payment_id=\(gateway.paymentID)
                WHERE facility_id=\(f.facility) AND reservation_id=\(settled)
                """)
            let tail = try await store.reconcile(after: cursor)
            let remaining = settledIndex == 31 ? 1 : 0
            #expect(tail.attempted == remaining)
            #expect(tail.failed == 0)
            #expect(tail.next == nil)
            let visited = Array(ids.prefix(32 + remaining))
            let allVisited = await gateway.recoveredInOrder(visited)
            #expect(allVisited)
            let restarted = try await store.reconcile(after: tail.next)
            #expect(restarted.attempted == 32)
            #expect(restarted.next == nil)
            let visitedAgain = await gateway.recoveredInOrder(visited + ids.filter { $0 != settled })
            #expect(visitedAgain)
        }
    }

    @Test func scheduledReconciliationRetainsItsPageAfterLookupFailureAndThenWraps() async throws {
        actor Cycle {
            var polls = 0
            var pauses = 0
            func start() throws {
                polls += 1
                if polls == 2 { throw PollError.unavailable }
            }
            func pause() throws {
                pauses += 1
                if pauses == 4 { throw PollError.stop }
            }
        }
        try await withCreatingCheckouts(count: 33) { f, ids, gateway in
            let cycle = Cycle()
            let store = Reconciler(client: f.base.pool, facilityID: f.facility, gateway: gateway)
            let scheduler = CheckoutReconciliationScheduler(reconcile: { cursor in
                try await cycle.start()
                return try await store.reconcile(after: cursor)
            }, sleep: { delay in
                #expect(delay == .seconds(5))
                try await cycle.pause()
            })
            await #expect(throws: PollError.stop) { try await scheduler.run() }
            #expect(await cycle.polls == 4)
            let resumed = await gateway.recoveredInOrder(ids + ids.prefix(32))
            #expect(resumed)
        }
    }

    @Test func stalledAndIndividuallyCancelledReadsAllowTheNextBookingToProceed() async throws {
        try await withCreatingCheckouts(count: 2) { f, ids, gateway in
            let store = Reconciler(client: f.base.pool, facilityID: f.facility, gateway: gateway,
                                   clock: nil, attemptTimeout: .seconds(1))
            await gateway.whenRecovering { try await Task.sleep(for: .seconds(4)) }
            let timedOut = try await store.reconcile()
            #expect(timedOut.failed == 1)
            await gateway.whenRecovering { throw CancellationError() }
            let cancelled = try await store.reconcile()
            #expect(cancelled.failed == 1)
            let continued = await gateway.recoveredInOrder(ids + ids)
            #expect(continued)
        }
    }

    @Test func cancellingTheSweepDuringRecoveryPreventsAllFollowingRequests() async throws {
        try await withCreatingCheckouts(count: 2) { f, _, gateway in
            let pause = GatewayPause()
            let store = Reconciler(client: f.base.pool, facilityID: f.facility, gateway: gateway)
            await gateway.whenRecovering { await pause.waitForCancellation() }
            await pause.cancelDuringRequest { _ = try await store.reconcile() }
            #expect(await gateway.recoveries == 1)
            #expect(await gateway.createCount == 0)
            let next = try await store.reconcile()
            #expect(next.attempted == 2)
            #expect(next.failed == 0)
            #expect(await gateway.recoveries == 3)
        }
    }

    @Test func stoppingTheSchedulerCancelsTheInFlightReadWithoutStartingAnother() async throws {
        try await withCreatingCheckouts(count: 2) { f, _, gateway in
            let (started, signal) = AsyncStream<Void>.makeStream()
            await gateway.whenRecovering {
                signal.yield(())
                try await Task.sleep(for: .seconds(60))
            }
            let store = Reconciler(client: f.base.pool, facilityID: f.facility, gateway: gateway)
            let scheduler = CheckoutReconciliationScheduler(store: store)
            let worker = Task {
                defer { signal.finish() }
                try await scheduler.run()
            }
            let requested = await started.first(where: { _ in true }) != nil
            worker.cancel()
            try await worker.value
            #expect(requested)
            #expect(await gateway.recoveries == 1)
        }
    }
}
