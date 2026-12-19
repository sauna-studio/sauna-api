import Foundation
import Logging
import PostgresNIO
@testable import SaunaAPIDatabase
import Testing

extension CartFixture {
    func checkRefundHistory(_ booking: ReservationResponse, _ expected: [String]) async throws {
        let rows = try await base.pool.query("""
            SELECT previous_state, state, isfinite(recorded_at)
            FROM public.checkout_refund_history
            WHERE facility_id=\(facility) AND reservation_id=\(booking.reservationID)
            ORDER BY CASE state WHEN 'refunding' THEN 1 WHEN 'refund_pending' THEN 2 ELSE 3 END
            """)
        var transitions: [String] = []
        for try await (previous, state, finite) in rows.decode((String, String, Bool).self) {
            #expect(finite)
            transitions.append("\(previous) -> \(state)")
        }
        #expect(transitions == expected)
    }
}

extension CheckoutHTTPTests {
    @Test func aLockedRefundIDDelaysRecordingAndReleaseWithoutRepeatingTheRefund() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            await gateway.setRefund(.succeeded)
            let logger = Logger(label: "RefundBindingFixture") { _ in SwiftLogNoOpLogHandler() }
            try await f.base.pool.withTransaction(logger: logger) { blocker in
                _ = try await blocker.query("""
                    SELECT pg_advisory_xact_lock(hashtextextended(\(gateway.refundID)::text,200))
                    """, logger: logger).collect()
                await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
            }
            try await f.checkCheckout(booking, state: "refunding")
            try await f.checkRefundHistory(booking, ["open -> refunding"])
            #expect(await gateway.refundCount == 1)
            await gateway.allowRecovery()
            try await reconcile(deadline.addingTimeInterval(30))
            try await f.checkCheckout(booking, state: "refunded", released: true)
            try await f.checkRefundHistory(booking, ["open -> refunding", "refunding -> refunded"])
            #expect(await gateway.refundCount == 1)
            #expect(await gateway.refundSearchKeys.count == 2)
        }
    }

    @Test func aConflictingStartRecordPreventsBothTheRefundAndThePaymentUpdate() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            try await f.execute("""
                INSERT INTO public.checkout_refund_history(facility_id,reservation_id,previous_state,state)
                VALUES (\(f.facility),\(booking.reservationID),'open','refunding')
                """)
            await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
            try await f.checkCheckout(booking, state: "open")
            let searchCount = await gateway.refundSearchKeys.count
            #expect(searchCount == 0)
            #expect(await gateway.refundCount == 0)
            try await f.execute("""
                DELETE FROM public.checkout_refund_history WHERE facility_id=\(f.facility)
                    AND reservation_id=\(booking.reservationID) AND state='refunding'
                """)
            try await reconcile(deadline)
            try await f.checkCheckout(booking, state: "refunded", released: true)
            try await f.checkRefundHistory(booking, ["open -> refunding", "refunding -> refunded"])
            #expect(await gateway.refundCount == 1)
        }
    }

    @Test(arguments: [false, true])
    func aConflictingOutcomeKeepsInventoryUntilTheSameRefundIsLocated(pending: Bool) async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            if pending {
                await gateway.setRefund(.pending)
                try await reconcile(deadline)
                try await f.checkCheckout(booking, state: "refund_pending")
            }
            let previous = pending ? "refund_pending" : "refunding"
            let before = ["open -> refunding"] + (pending ? ["refunding -> refund_pending"] : [])
            let conflict: @Sendable () async throws -> Void = {
                try await f.checkRefundHistory(booking, before)
                try await f.execute("""
                    INSERT INTO public.checkout_refund_history(facility_id,reservation_id,previous_state,state)
                    VALUES (\(f.facility),\(booking.reservationID),\(previous),'refund_failed')
                    """)
            }
            if pending { await gateway.whenLookingUpRefund(conflict) }
            else { await gateway.whenRefunding(conflict) }
            await gateway.setRefund(.succeeded)
            await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
            try await f.checkCheckout(booking, state: previous)
            try await f.checkRefundHistory(booking, before + ["\(previous) -> refund_failed"])
            #expect(await gateway.refundCount == 1)
            try await f.execute("""
                DELETE FROM public.checkout_refund_history WHERE facility_id=\(f.facility)
                    AND reservation_id=\(booking.reservationID) AND state='refund_failed'
                """)
            await gateway.allowRecovery()
            try await reconcile(deadline.addingTimeInterval(30))
            try await f.checkCheckout(booking, state: "refunded", released: true)
            try await f.checkRefundHistory(booking, before + ["\(previous) -> refunded"])
            #expect(await gateway.refundCount == 1)
            #expect(await gateway.refundLookups == (pending ? 2 : 0))
            #expect(await gateway.refundSearchKeys.count == (pending ? 1 : 2))
        }
    }

    @Test func aPaymentConflictRollsBackTheHistoryWithTheAttempt() async throws {
        try await withOpenCheckout { a, original, first, deadline, reconcile in
            await first.setSession(.paid(paymentID: first.paymentID, paidAt: deadline.addingTimeInterval(-1)))
            try await reconcile(deadline)
            try await withOpenCheckout { b, other, second, nextDeadline, _ in
                let store = CheckoutReconciliationStore(client: b.base.pool, facilityID: b.facility, gateway: second,
                                                        clock: { nextDeadline })
                await second.setSession(.paid(paymentID: first.paymentID, paidAt: nextDeadline))
                let batch = try await store.reconcile()
                #expect(batch.failed == 1)
                #expect(await second.retrievals == 1)
                try await b.checkCheckout(other, state: "open")
                try await b.checkRefundHistory(other, [])
                let searchCount = await second.refundSearchKeys.count
                #expect(searchCount == 0)
                #expect(await second.refundCount == 0)
                await second.setSession(.paid(paymentID: second.paymentID, paidAt: nextDeadline))
                let recovered = try await store.reconcile()
                #expect(recovered.failed == 0)
                try await b.checkCheckout(other, state: "refunded", released: true)
                try await b.checkRefundHistory(other, ["open -> refunding", "refunding -> refunded"])
            }
            try await a.checkCheckout(original, state: "paid_on_time")
            try await a.checkRefundHistory(original, [])
        }
    }

    @Test func aLateResponseMustMatchTheFirstRecordedRefundID() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            await gateway.setRefund(.succeeded)
            let first = "re_" + UUID().uuidString
            await gateway.whenRefunding {
                try await f.installPendingRefund(first, for: booking)
                try await f.execute("""
                    INSERT INTO public.checkout_refund_history(facility_id,reservation_id,previous_state,state)
                    VALUES (\(f.facility),\(booking.reservationID),'refunding','refund_pending')
                    """)
            }
            await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
            let retained = try await f.base.pool.query("""
                SELECT 1 FROM public.checkout_attempts WHERE facility_id=\(f.facility)
                  AND reservation_id=\(booking.reservationID) AND refund_id=\(first)
                """).collect()
            #expect(retained.count == 1)
            try await f.checkRefundHistory(booking, ["open -> refunding", "refunding -> refund_pending"])
            try await f.checkCheckout(booking, state: "refund_pending")
            #expect(await gateway.refundCount == 1)
            #expect(await gateway.refundLookups == 0)
        }
    }

    @Test func aPendingRefundFromBeforeHistoryOnlyRecordsItsNewOutcome() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            await gateway.setRefund(.pending)
            try await reconcile(deadline)
            try await f.checkRefundHistory(booking, ["open -> refunding", "refunding -> refund_pending"])
            try await f.execute("""
                DELETE FROM public.checkout_refund_history
                WHERE facility_id=\(f.facility) AND reservation_id=\(booking.reservationID)
                """)
            await gateway.setRefund(.pending, fault: .wrongAmount)
            await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
            try await f.checkRefundHistory(booking, [])
            await gateway.setRefund(.pending)
            try await reconcile(deadline)
            #expect(await gateway.refundLookups == 2)
            try await f.checkRefundHistory(booking, [])
            await gateway.setRefund(.failed)
            try await reconcile(deadline)
            try await f.checkRefundHistory(booking, ["refund_pending -> refund_failed"])
            try await f.checkCheckout(booking, state: "refund_failed")
        }
    }
}
