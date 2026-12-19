import Foundation
import HTTPTypes
import HummingbirdTesting
import Logging
import PostgresNIO
import Testing
@testable import SaunaAPIDatabase
import SaunaAPIIdentity

extension CartFixture {
    func checkTerms(_ booking: ReservationResponse, customer: String?, closure: String?, count: Int = 1) async throws {
        let rows = try await base.pool.query("""
            SELECT t.customer_rule,t.closure_rule,t.policy_effective_at IS NOT NULL,
                   t.reservation_created_at=r.created_at AND t.user_id=r.user_id AND
                     (t.policy_effective_at IS NULL OR t.policy_effective_at<=r.created_at)
            FROM public.reservation_cancellation_terms t
            JOIN public.reservations r ON r.facility_id=t.facility_id AND r.id=t.reservation_id
            WHERE t.facility_id=\(facility) AND t.reservation_id=\(booking.reservationID)
              AND r.user_id=\(base.customer.session.subject.userID)
            """)
        var found = 0
        for try await (customerRule, closureRule, hasVersion, matches) in rows.decode((String?, String?, Bool, Bool).self) {
            #expect(customerRule == customer)
            #expect(closureRule == closure)
            #expect(hasVersion == (customer != nil))
            #expect(matches)
            found += 1
        }
        #expect(found == count)
    }
}

@Suite(.serialized, .enabled(if: isolatedPasskeyDatabase, "Requires isolated PostgreSQL fixture database"))
struct ReservationCancellationTermsTests {
    @Test(arguments: ["full_refund", "manual_review"])
    func concurrentReservationsSeeThePolicyCommittedWhileBothWaitedForTheFacility(closure: String) async throws {
        try await withCart(holdLifetime: 180, setup: .ahc()) { f, client in
            let hold = try await f.hold(client)
            try await f.execute("""
                INSERT INTO public.facility_cancellation_policies VALUES
                    (\(f.facility),'2001-01-01T00:00:00Z','before_start','manual_review'),
                    (\(f.facility),'2099-01-01T00:00:00Z','manual_review','manual_review')
                """)
            let publish: PostgresQuery = """
                INSERT INTO public.facility_cancellation_policies VALUES
                    (\(f.facility),statement_timestamp(),'at_least_24_hours_before',\(closure))
                """
            let responses = try await f.raceBehindFacilityLock(beforeUnlock: publish,
                { try await f.reserve(client, hold.holdID) }, { try await f.reserve(client, hold.holdID) })
            let bookings = try responses.map(decodeReservation)
            try #require(bookings.count == 2)
            #expect(bookings[0] == bookings[1])
            try await f.checkTerms(bookings[0], customer: "at_least_24_hours_before", closure: closure)
            try await f.checkAggregate(hold.holdID, hold: "pending_payment", reservation: "pending_payment",
                                       payment: "not_started")
            let cancelled = try await f.cancel(client, hold.holdID)
            #expect(cancelled.status == .noContent)
            try await f.checkTerms(bookings[0], customer: "at_least_24_hours_before", closure: closure)
        }
    }

    @Test func retriesNeverReevaluateSavedTermsOrBackfillALegacyBooking() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            try await f.execute("""
                INSERT INTO public.facility_cancellation_policies VALUES
                    (\(f.facility),'2001-01-01T00:00:00Z','manual_review','full_refund'),
                    (\(f.facility),'2002-01-01T00:00:00Z','before_start','manual_review'),
                    (\(f.base.facilityB),'2003-01-01T00:00:00Z','manual_review','full_refund')
                """)
            let id = try await f.hold(client).holdID
            let first = try await decodeReservation(f.reserve(client, id))
            try await f.checkTerms(first, customer: "before_start", closure: "manual_review")
            // An intentionally backdated fixture would change even a lookup that
            // recomputes the version using the original reservation timestamp.
            try await f.execute("""
                INSERT INTO public.facility_cancellation_policies VALUES
                    (\(f.facility),'2004-01-01T00:00:00Z','manual_review','full_refund')
                """)
            let retry = try await decodeReservation(f.reserve(client, id))
            #expect(retry == first)
            try await f.checkTerms(first, customer: "before_start", closure: "manual_review")
            try await f.execute("""
                DELETE FROM public.reservation_cancellation_terms
                WHERE facility_id=\(f.facility) AND reservation_id=\(first.reservationID)
                """)
            let legacy = try await decodeReservation(f.reserve(client, id))
            #expect(legacy == first)
            try await f.checkTerms(first, customer: nil, closure: nil, count: 0)
        }
    }

    @Test func futureAndCrossFacilityPoliciesLeaveAnExplicitAbsenceEvenAfterPublication() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            try await f.execute("""
                INSERT INTO public.facility_cancellation_policies VALUES
                    (\(f.facility),'2099-01-01T00:00:00Z','before_start','manual_review'),
                    (\(f.base.facilityB),'2003-01-01T00:00:00Z','manual_review','full_refund')
                """)
            let id = try await f.hold(client).holdID
            let first = try await decodeReservation(f.reserve(client, id))
            try await f.checkTerms(first, customer: nil, closure: nil)
            try await f.execute("""
                INSERT INTO public.facility_cancellation_policies VALUES
                    (\(f.facility),statement_timestamp(),'manual_review','full_refund')
                """)
            let retry = try await decodeReservation(f.reserve(client, id))
            #expect(retry == first)
            try await f.checkTerms(first, customer: nil, closure: nil)
            let cancelled = try await f.cancel(client, id)
            try #require(cancelled.status == .noContent)
            let next = try await f.hold(client).holdID
            let latest = try await decodeReservation(f.reserve(client, next))
            try await f.checkTerms(latest, customer: "manual_review", closure: "full_refund")
        }
    }

    @Test func aSnapshotThatMayPredateTheFacilityLockCannotCreateAReservation() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let hold = try await f.hold(client)
            let logger = Logger(label: "CancellationTermsFixture") { _ in SwiftLogNoOpLogHandler() }
            do {
                try await f.base.pool.withTransaction(logger: logger) { connection in
                    _ = try await connection.query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ", logger: logger).collect()
                    let cart = CartQuoteStore(connection: connection, facilityID: f.facility,
                        subject: f.base.customer.session.subject, token: f.base.customer.token)
                    _ = try await ReservationStore(cart: cart, holdID: hold.holdID).create()
                }
                Issue.record("An old snapshot may omit a committed policy")
            } catch let error as PostgresTransactionError {
                #expect(error.closureError as? InventoryError == .conflict)
            }
            try await f.checkAggregate(hold.holdID, hold: "held")
            let recovered = try await decodeReservation(f.reserve(client, hold.holdID))
            try await f.checkTerms(recovered, customer: nil, closure: nil)
        }
    }

    @Test func invalidOrDuplicateVersionsCannotReplaceAValidPolicy() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let version: PostgresQuery = """
                INSERT INTO public.facility_cancellation_policies VALUES
                    (\(f.facility),'2020-01-01T00:00:00Z','before_start','manual_review')
                """
            try await f.execute(version)
            let invalid: [(PostgresQuery, String)] = [
                (version, "23505"),
                ("""
                INSERT INTO public.facility_cancellation_policies VALUES
                    (\(f.facility),'2020-01-01T00:00:00Z','manual_review','full_refund')
                """, "23505"),
                ("""
                INSERT INTO public.facility_cancellation_policies VALUES
                    (\(f.facility),'infinity','before_start','full_refund')
                """, "23514"),
                ("""
                INSERT INTO public.facility_cancellation_policies VALUES
                    (\(f.facility),'2021-01-01T00:00:00Z','full_refund','manual_review')
                """, "23514"),
                ("""
                INSERT INTO public.facility_cancellation_policies VALUES
                    (\(f.facility),'2022-01-01T00:00:00Z','before_start','before_start')
                """, "23514")
            ]
            for (query, expected) in invalid {
                do {
                    try await f.execute(query)
                    Issue.record("Invalid policy version accepted")
                } catch let failure as PSQLError {
                    #expect(failure.serverInfo?[.sqlState] == expected)
                }
            }
            let id = try await f.hold(client).holdID
            let first = try await decodeReservation(f.reserve(client, id))
            try await f.checkTerms(first, customer: "before_start", closure: "manual_review")
        }
    }
}
