import Foundation
import PostgresNIO
import SaunaAPIIdentity
import Testing
@testable import SaunaAPIDatabase

@Suite(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil,
                "Requires isolated PostgreSQL fixture database"))
struct CancellationPricingIntegrationTests {
    @Test func previewUsesTheSavedStayAndSaunaWithoutChangingTheReservationOrInventory() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let user = f.base.customer
            let service = FacilityService(client: f.base.pool, token: user.token, relyingParty: .customer)
            let reversed = #"{"people":3,"items":[\#(f.saunaItem),\#(f.stayItem)]}"#
            let hold = try await f.hold(client, payload: reversed)
            let booking = try await service.createReservation(facilityID: f.facility,
                holdID: hold.holdID, csrfToken: user.session.csrfToken)
            try await f.execute("""
                UPDATE public.products SET unit_price_minor=999, published=false WHERE facility_id=\(f.facility)
                """)
            let saved = try await service.customerReservation(facilityID: f.facility,
                reservationID: booking.reservationID)
            let lines = saved.items.enumerated().map { position, item in
                CancellationSnapshot.Item(facilityID: saved.reservation.facilityID,
                    reservationID: saved.reservation.reservationID, position: position, startsAt: item.startsAt,
                    quantity: item.quantity, unitPriceMinor: item.unitPriceMinor)
            }
            let countRows = try await f.base.pool.query("""
                SELECT count(*) FROM public.cart_quote_items
                WHERE facility_id=\(f.facility) AND quote_id=\(hold.quoteID)
                """)
            var counts = [Int]()
            for try await value in countRows.decode(Int.self) { counts.append(value) }
            let count = try #require(counts.first)
            #expect(count == 2)
            let snapshot = try CancellationSnapshot(reservation: booking, createdAt: saved.reservation.createdAt,
                expectedItemCount: count, items: lines, policy: .init(facilityID: f.facility,
                    customer: .atLeast24HoursBefore, facilityClosure: .fullRefund))

            // Only the calculation receives a synthetic settlement. The database
            // must still have a pending reservation with no checkout attempt.
            let payment = CancellationSnapshot.ConfirmedPayment(facilityID: f.facility,
                reservationID: booking.reservationID, currency: "JPY", amountMinor: 3_200,
                paidAt: saved.reservation.createdAt.addingTimeInterval(1))
            let cutoff = try Date.ISO8601FormatStyle().parse("2099-12-31T06:00:00Z")
            let after = cutoff.addingTimeInterval(1)
            let full = CancellationSnapshot.Estimate.calculated(currency: "JPY", feeMinor: 0, refundMinor: 3_200)
            #expect(try snapshot.estimate(payment: payment, reason: .customer, requestedAt: cutoff) == full)
            #expect(try snapshot.estimate(payment: payment, reason: .customer, requestedAt: after)
                    == .calculated(currency: "JPY", feeMinor: 3_200, refundMinor: 0))
            #expect(try snapshot.estimate(payment: payment, reason: .facilityClosure, requestedAt: after) == full)

            try await f.checkAggregate(hold.holdID, hold: "pending_payment", reservation: "pending_payment",
                                       payment: "not_started")
            try await f.counts(holds: 1, claims: 5)
            let attemptRows = try await f.base.pool.query("""
                SELECT count(*) FROM public.checkout_attempts
                WHERE facility_id=\(f.facility) AND reservation_id=\(booking.reservationID)
                """)
            var attempts = [Int]()
            for try await value in attemptRows.decode(Int.self) { attempts.append(value) }
            #expect(attempts == [0])
        }
    }
}
