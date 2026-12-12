import Foundation
import HTTPTypes
import HummingbirdTesting
import Logging
import PostgresNIO
@testable import SaunaAPIDatabase
import Testing

private enum ExpiryFixtureFailure: Error { case interrupted }

private extension CartFixture {
    var expiry: InventoryExpiryStore { .init(client: base.pool, facilityID: facility) }

    func pendingHold(_ client: any TestClientProtocol) async throws -> HoldResponse {
        let held = try await hold(client)
        let response = try await reserve(client, held.holdID)
        try #require(response.status == .ok)
        return held
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil,
                             "Requires isolated PostgreSQL fixture database"))
struct InventoryExpiryTests {
    @Test func holdExpiresExactlyAtItsOwnDeadlineAndOnlyOnce() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let hold = try await f.hold(client)
            let deadline = try Date.ISO8601FormatStyle().parse(hold.expiresAt)
            let before = InventoryExpiryStore(client: f.base.pool, facilityID: f.facility, asOf: deadline.addingTimeInterval(-0.001))
            let at = InventoryExpiryStore(client: f.base.pool, facilityID: f.facility, asOf: deadline)
            let after = InventoryExpiryStore(client: f.base.pool, facilityID: f.facility, asOf: deadline.addingTimeInterval(0.001))
            let other = InventoryExpiryStore(client: f.base.pool, facilityID: f.base.facilityB, asOf: deadline)
            #expect(try await before.expireNext() == false)
            #expect(try await other.expireNext() == false)
            try await f.checkAggregate(hold.holdID, hold: "held")
            try await f.counts(holds: 1, claims: 5)
            #expect(try await at.expireNext())
            #expect(try await after.expireNext() == false)
            try await f.checkAggregate(hold.holdID, hold: "expired")
            try await f.counts(holds: 1, claims: 0, released: 5)
            try await f.checkSeats(client, remaining: 4)
        }
    }

    @Test func transactionFailureAfterStatusChangeLeavesAllItemsForRetry() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let hold = try await f.pendingHold(client)
            let deadline = try Date.ISO8601FormatStyle().parse(hold.expiresAt)
            let broken = InventoryExpiryStore(client: f.base.pool, facilityID: f.facility, asOf: deadline) {
                throw ExpiryFixtureFailure.interrupted
            }
            await #expect(throws: ExpiryFixtureFailure.interrupted) { try await broken.expireNext() }
            try await f.checkAggregate(hold.holdID, hold: "pending_payment", reservation: "pending_payment", payment: "not_started")
            try await f.counts(holds: 1, claims: 5)
            try await f.checkSeats(client, remaining: 1)
            let retry = InventoryExpiryStore(client: f.base.pool, facilityID: f.facility, asOf: deadline.addingTimeInterval(0.001))
            #expect(try await retry.expireNext())
            #expect(try await retry.expireNext() == false)
            try await f.checkAggregate(hold.holdID, hold: "expired", reservation: "expired", payment: "not_started")
            try await f.counts(holds: 1, claims: 0, released: 5)
            checkFailure(try await f.reserve(client, hold.holdID), .conflict)
        }
    }

    @Test func stalledClaimReleaseTimesOutAndRollsBackBeforeTheNextAttempt() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let hold = try await f.pendingHold(client)
            let deadline = try Date.ISO8601FormatStyle().parse(hold.expiresAt)
            let logger = Logger(label: "ExpiryLockFixture") { _ in SwiftLogNoOpLogHandler() }
            let worker = InventoryExpiryStore(client: f.base.pool, facilityID: f.facility,
                                               asOf: deadline)
            try await f.base.pool.withTransaction(logger: logger) { connection in
                let claims = try await connection.query("""
                    SELECT c.id FROM public.inventory_claims AS c
                    JOIN public.inventory_hold_claims AS l ON l.facility_id=c.facility_id AND l.claim_id=c.id
                    WHERE c.facility_id=\(f.facility) AND l.hold_id=\(hold.holdID)
                    FOR UPDATE OF c
                    """, logger: logger).collect()
                try #require(claims.count == 5)
                do {
                    _ = try await worker.expireNext()
                    Issue.record("Worker unexpectedly released locked claims")
                } catch let error as PSQLError {
                    #expect(error.serverInfo?[.sqlState] == "55P03")
                }
                let unlocked = try await connection.query("""
                    SELECT id FROM public.facilities WHERE id=\(f.facility) FOR UPDATE SKIP LOCKED
                    """, logger: logger).collect()
                #expect(unlocked.count == 1)
                try await f.checkAggregate(hold.holdID, hold: "pending_payment", reservation: "pending_payment", payment: "not_started")
            }
            try await f.counts(holds: 1, claims: 5)
            let retry = InventoryExpiryStore(client: f.base.pool, facilityID: f.facility, asOf: deadline)
            #expect(try await retry.expireNext())
            try await f.counts(holds: 1, claims: 0, released: 5)
        }
    }

    @Test func secondWorkerSkipsUncommittedExpiryThenFindsNothingToRepeat() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let hold = try await f.pendingHold(client)
            try await f.elapse(hold.holdID, pending: true)
            let deadline = try Date.ISO8601FormatStyle().parse(hold.expiresAt)
            let first = InventoryExpiryStore(client: f.base.pool, facilityID: f.facility, asOf: deadline) {
                // Poll from another connection before the first worker commits.
                #expect(try await f.expiry.expireNext() == false)
                try await f.checkAggregate(hold.holdID, hold: "pending_payment", reservation: "pending_payment", payment: "not_started")
                try await f.counts(holds: 1, claims: 5)
            }
            #expect(try await first.expireNext())
            #expect(try await f.expiry.expireNext() == false)
            try await f.checkAggregate(hold.holdID, hold: "expired", reservation: "expired", payment: "not_started")
            try await f.counts(holds: 1, claims: 0, released: 5)
            _ = try await f.hold(client)
            #expect(try await f.expiry.expireNext() == false)
            try await f.counts(holds: 2, claims: 5, released: 5)
        }
    }

    @Test func confirmationThatOwnsTheFacilityLockKeepsAllClaimsDuringAndAfterCommit() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.pendingHold(client).holdID
            try await f.elapse(id, pending: true)
            let logger = Logger(label: "InventoryExpiryFixture") { _ in SwiftLogNoOpLogHandler() }
            try await f.base.pool.withTransaction(logger: logger) { connection in
                _ = try await connection.query("""
                    SELECT id FROM public.facilities WHERE id=\(f.facility) FOR UPDATE
                    """, logger: logger).collect()
                _ = try await connection.query("""
                    UPDATE public.inventory_holds SET state='confirmed' WHERE facility_id=\(f.facility) AND id=\(id)
                    """, logger: logger).collect()
                _ = try await connection.query("""
                    UPDATE public.reservation_holds SET payment_status='paid' WHERE facility_id=\(f.facility) AND hold_id=\(id)
                    """, logger: logger).collect()
                _ = try await connection.query("""
                    UPDATE public.reservations r SET status='confirmed'
                    FROM public.reservation_holds l WHERE l.facility_id=r.facility_id AND l.reservation_id=r.id
                      AND l.facility_id=\(f.facility) AND l.hold_id=\(id)
                    """, logger: logger).collect()
                #expect(try await f.expiry.expireNext() == false)
            }
            #expect(try await f.expiry.expireNext() == false)
            try await f.checkAggregate(id, hold: "confirmed", reservation: "confirmed", payment: "paid")
            try await f.counts(holds: 1, claims: 5)
            try await f.checkSeats(client, remaining: 1)
        }
    }

    @Test func missingReservationOrStartedPaymentCannotBeReleasedByTheClock() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.hold(client).holdID
            try await f.elapse(id, pending: true)
            #expect(try await f.expiry.expireNext() == false)
            try await f.checkAggregate(id, hold: "pending_payment")
            try await f.counts(holds: 1, claims: 5)
        }
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.pendingHold(client).holdID
            try await f.execute("""
                UPDATE public.reservation_holds SET payment_status='initiated'
                WHERE facility_id=\(f.facility) AND hold_id=\(id)
                """)
            try await f.elapse(id, pending: true)
            #expect(try await f.expiry.expireNext() == false)
            try await f.checkAggregate(id, hold: "pending_payment", reservation: "pending_payment", payment: "initiated")
            try await f.counts(holds: 1, claims: 5)
            try await f.checkSeats(client, remaining: 1)
        }
    }

    @Test func staleHeldStateCannotBypassTheReservationLinkOrBlockLaterExpiries() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.pendingHold(client).holdID
            try await f.execute("""
                UPDATE public.reservation_holds SET payment_status='initiated'
                WHERE facility_id=\(f.facility) AND hold_id=\(id)
                """)
            try await f.elapse(id)
            #expect(try await f.expiry.expireNext() == false)
            try await f.checkSeats(client, remaining: 1)
            let other = try await f.customer(for: f.base.managerID)
            let later = f.saunaItem.replacing("2100-01-02", with: "2100-01-03")
            let payload = #"{"people":3,"items":[\#(later)]}"#
            let otherHold = try await f.hold(client, as: other, payload: payload)
            try await f.checkAggregate(id, hold: "held", reservation: "pending_payment", payment: "initiated")
            try await f.counts(holds: 2, claims: 8)
            try await f.elapse(otherHold.holdID)
            #expect(try await f.expiry.expireNext())
            #expect(try await f.expiry.expireNext() == false)
            try await f.checkAggregate(id, hold: "held", reservation: "pending_payment", payment: "initiated")
            try await f.counts(holds: 2, claims: 5, released: 3)
            try await f.checkSeats(client, remaining: 1)
        }
    }
}
