import Foundation
import Logging
import PostgresNIO
@testable import SaunaAPIDatabase
@testable import SaunaAPIIdentity
import Testing

extension CartFixture {
    // The ordinary app cannot assign payment_status. The dedicated integration
    // fixture can exercise both cascading checks without granting that access in replay.
    fileprivate func confirmFixture(_ booking: ReservationResponse) async throws {
        let logger = Logger(label: "CheckoutConstraintFixture") { _ in SwiftLogNoOpLogHandler() }
        try await base.pool.withTransaction(logger: logger) { connection in
            try await PasskeyChallengeRetention.requireDisposableDatabase(connection)
            let paid = try await connection.query("""
                UPDATE public.reservation_holds SET payment_status='paid'
                WHERE facility_id=\(facility) AND reservation_id=\(booking.reservationID)
                  AND hold_id=\(booking.holdID) AND payment_status='not_started'
                RETURNING 1
                """, logger: logger).collect()
            try #require(paid.count == 1)
            let booked = try await connection.query("""
                UPDATE public.reservations SET status='confirmed'
                WHERE facility_id=\(facility) AND id=\(booking.reservationID) AND status='pending_payment'
                RETURNING 1
                """, logger: logger).collect()
            try #require(booked.count == 1)
            let held = try await connection.query("""
                UPDATE public.inventory_holds SET state='confirmed'
                WHERE facility_id=\(facility) AND id=\(booking.holdID) AND state='pending_payment'
                RETURNING 1
                """, logger: logger).collect()
            try #require(held.count == 1)
        }
    }

    fileprivate func expectRejectedConfirmation(_ booking: ReservationResponse, state: String) async throws {
        try await checkCheckout(booking, state: state)
        do {
            try await confirmFixture(booking)
            Issue.record("Checkout allowed confirmation without an on-time payment")
        } catch let failure as PostgresTransactionError {
            let sql = failure.closureError as? PSQLError
            #expect(sql?.serverInfo?[.sqlState] == "23514")
            #expect(sql?.serverInfo?[.constraintName] == "checkout_release_valid")
            #expect(failure.rollbackError == nil)
        }
        try await checkCheckout(booking, state: state)
    }
}

extension CheckoutHTTPTests {
    @Test func onlyAnOnTimePaymentCanCascadeConfirmationToTheAttemptAndReservationLink() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            try await f.expectRejectedConfirmation(booking, state: "open")
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: nil))
            try await reconcile(deadline)
            try await f.expectRejectedConfirmation(booking, state: "payment_unresolved")
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline.addingTimeInterval(-1)))
            try await reconcile(deadline.addingTimeInterval(10))
            try await f.checkCheckout(booking, state: "paid_on_time")
            try await f.confirmFixture(booking)
            do {
                try await f.execute("""
                    UPDATE public.checkout_attempts SET state='open', payment_id=NULL, paid_at=NULL
                    WHERE facility_id=\(f.facility) AND reservation_id=\(booking.reservationID)
                    """)
                Issue.record("A confirmed checkout returned to an unpaid state")
            } catch let failure as PSQLError {
                #expect(failure.serverInfo?[.sqlState] == "23514")
                #expect(failure.serverInfo?[.constraintName] == "checkout_release_valid")
            }
            try await f.checkAggregate(booking.holdID, hold: "confirmed", reservation: "confirmed", payment: "paid")
            let rows = try await f.base.pool.query("""
                SELECT 1 FROM public.checkout_attempts a
                JOIN public.reservation_holds l USING (facility_id, reservation_id, user_id)
                WHERE a.facility_id=\(f.facility) AND a.reservation_id=\(booking.reservationID)
                  AND a.reservation_status='confirmed' AND l.reservation_status='confirmed'
                  AND a.state='paid_on_time' AND a.paid_at < a.expires_at
                """).collect()
            #expect(rows.count == 1)
            try await f.counts(holds: 1, claims: 5)
        }
    }

    @Test func paymentAtTheDeadlineCannotCascadeConfirmationEvenIfTheLinkIsMarkedPaid() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.setRefund(.pending)
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            try await reconcile(deadline)
            try await f.expectRejectedConfirmation(booking, state: "refund_pending")
            #expect(await gateway.refundCount == 1)
        }
    }
}
