import Foundation
import NIOCore
import PostgresNIO
@testable import SaunaAPIDatabase

struct ConfirmationScenarios {
    private typealias Candidate = CheckoutConfirmationCandidate
    private typealias Outcome = CheckoutConfirmationOutcome
    private typealias Store = CheckoutConfirmationStore
    private typealias Reply = StripeRefundFixture.Reply

    private let store, peer, unassigned: Store
    private let run: String
    private let pending = Outcome(status: .pending, refundObserved: false, disputeObserved: false)
    private let confirmed = Outcome(status: .confirmed, refundObserved: false, disputeObserved: false)

    init(client: PostgresClient, peer: PostgresClient, east: UUID, west: UUID, run: String) {
        self.run = run
        store = Store(client: client, facilityID: east)
        self.peer = Store(client: peer, facilityID: east)
        unassigned = Store(client: client, facilityID: west)
    }

    private func backend(_ connection: PostgresConnection) async throws -> Int32 {
        let rows = try await CheckoutTransaction.query("""
            SELECT pg_backend_pid()
            WHERE current_user=session_user AND session_user='sauna_checkout_east'
              AND current_database()='sauna_confirmation_worker_test'
              AND current_setting('sauna.disposable_confirmation',true)='on'
              AND current_setting('sauna.confirmation_run',true)=\(run)
            """, on: connection)
        guard rows.count == 1 else { throw LocalDatabaseError.invalidConfiguration }
        return try rows[0].decode(Int32.self)
    }

    private func backend(_ store: Store) async throws -> Int32 {
        try await store.client.withConnection { try await backend($0) }
    }

    private func awaitDisconnect(_ pid: Int32) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            let gone = try await peer.client.withConnection { connection in
                try await CheckoutTransaction.query("""
                    SELECT 1 WHERE NOT EXISTS (SELECT FROM pg_stat_activity WHERE pid=\(pid))
                    """, on: connection).count == 1
            }
            if gone { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw LocalDatabaseError.unavailable
    }

    // A second idempotent write would produce the same booking. Check the
    // server's function counters before doing our own verification reads.
    private func counts() async throws -> (writes: Int64, reads: Int64) {
        for client in [store.client, peer.client] {
            try await client.withConnection { connection in
                _ = try await CheckoutTransaction.query("SELECT pg_stat_force_next_flush()", on: connection)
            }
        }
        return try await peer.client.withConnection { connection in
            let rows = try await CheckoutTransaction.query("""
                SELECT coalesce(sum(calls) FILTER (WHERE funcname='apply'),0)::bigint,
                       coalesce(sum(calls) FILTER (WHERE funcname='outcome'),0)::bigint
                FROM pg_stat_user_functions WHERE schemaname='checkout_confirmation'
                """, on: connection)
            guard rows.count == 1 else { throw LocalDatabaseError.unavailable }
            return try rows[0].decode((Int64, Int64).self)
        }
    }

    static func responses(_ candidate: CheckoutConfirmationCandidate,
                          intent: StripeRefundFixture.Reply = .body(.intent),
                          refunds: StripeRefundFixture.Reply = .body(.empty),
                          disputes: StripeRefundFixture.Reply = .body(.disputes(false))) -> StripeRefundFixture {
        let order = CheckoutOrder(facilityID: candidate.facilityID, reservationID: candidate.reservationID,
            currency: candidate.currency, totalMinor: candidate.totalMinor,
            expiresAt: Date(timeIntervalSince1970: Double(candidate.expiresMicroseconds / 1_000_000)),
            createKey: candidate.createKey)
        let target = CheckoutRefundTarget(order: order, sessionID: candidate.sessionID,
                                          paymentID: candidate.paymentID, key: UUID())
        return StripeRefundFixture([
            .body(.event(candidate.eventID, candidate.eventType)), .body(.session), intent, refunds, disputes,
        ], target: target, created: candidate.createdMicroseconds / 1_000_000)
    }

    private func attempt(_ candidate: Candidate, on store: Store, intent: Reply = .body(.intent),
                         refunds: Reply = .body(.empty), disputes: Reply = .body(.disputes(false)),
                         paid: Int64 = 1_577_836_800_000_000) async throws -> Outcome {
        let transport = Self.responses(candidate, intent: intent, refunds: refunds, disputes: disputes)
        // The pool is deliberately limited to a single connection. A lease
        // held across the external lookup would prevent this read.
        await transport.whenFetchingIntent { _ = try await store.candidates(limit: 1) }
        let verifier = try CheckoutConfirmationVerifier(
            transport: transport, reservationPage: URL(string: StripeSessionFixture.page)!,
            settlement: { CheckoutSettlement(reference: $0, paidMicroseconds: paid) })
        do {
            let result = try await store.process(candidate, using: verifier)
            let requests = await transport.requests
            guard requests.count == 5, requests.allSatisfy({ $0.method == .get }) else {
                throw LocalDatabaseError.unavailable
            }
            return result
        } catch {
            let requests = await transport.requests
            guard requests.allSatisfy({ $0.method == .get }),
                  candidate.facilityID == store.facilityID || requests.isEmpty else {
                throw LocalDatabaseError.unavailable
            }
            throw error
        }
    }

    private func unavailable(_ operation: () async throws -> Outcome) async throws {
        do {
            _ = try await operation()
        } catch InventoryError.unavailable {
            return
        }
        throw LocalDatabaseError.unavailable
    }

    private func verifyBinding(_ candidate: Candidate, incomplete: Candidate) async throws {
        do {
            _ = try await attempt(candidate, on: unassigned)
            throw LocalDatabaseError.unavailable
        } catch InventoryError.invalidInput {}
        do {
            _ = try await unassigned.outcome(for: candidate)
            throw LocalDatabaseError.unavailable
        } catch InventoryError.invalidInput {}
        try await unavailable { try await attempt(candidate, on: store, paid: 1_577_836_800_000_001) }
        try await unavailable { try await attempt(candidate, on: store, refunds: .lost) }
        let stale = Candidate(facilityID: candidate.facilityID, reservationID: candidate.reservationID,
            holdID: candidate.holdID, quoteID: candidate.quoteID, createKey: candidate.createKey,
            eventID: candidate.eventID, eventType: candidate.eventType, sessionID: candidate.sessionID,
            paymentID: candidate.paymentID, currency: candidate.currency, totalMinor: candidate.totalMinor,
            createdMicroseconds: candidate.createdMicroseconds, expiresMicroseconds: candidate.expiresMicroseconds,
            paidMicroseconds: candidate.paidMicroseconds + 1)
        try await unavailable { try await attempt(stale, on: store, paid: 1_577_836_800_000_001) }
        try await unavailable { try await store.outcome(for: stale) }
        try await unavailable { try await attempt(incomplete, on: store, paid: incomplete.paidMicroseconds) }
        guard try await peer.outcome(for: incomplete) == pending, try await peer.outcome(for: candidate) == pending else {
            throw LocalDatabaseError.unavailable
        }
    }

    private func verifyConcurrent(_ first: Candidate, _ other: Candidate) async throws {
        let pid = try await backend(store)
        guard try await backend(peer) != pid else { throw LocalDatabaseError.unavailable }
        async let left = attempt(first, on: store, paid: 1_577_836_800_000_001)
        async let right = attempt(other, on: peer, paid: 1_577_836_800_000_001)
        let results = try await [left, right]
        guard results == [confirmed, confirmed], try await peer.outcome(for: first) == confirmed,
              try await attempt(other, on: store, paid: 1_577_836_800_000_001) == confirmed else {
            throw LocalDatabaseError.unavailable
        }
        let review = Outcome(status: .confirmed, refundObserved: false, disputeObserved: true)
        guard try await attempt(first, on: peer, disputes: .body(.disputes(true))) == review,
              try await store.outcome(for: other) == review, review.needsReview else {
            throw LocalDatabaseError.unavailable
        }
    }

    private func verifyStops(_ first: Candidate, _ other: Candidate) async throws {
        let refund = Outcome(status: .pending, refundObserved: true, disputeObserved: false)
        let both = Outcome(status: .pending, refundObserved: true, disputeObserved: true)
        do {
            _ = try await attempt(first, on: store, intent: .body(.intentWithPendingRefund), refunds: .cancelled)
            throw LocalDatabaseError.unavailable
        } catch is CancellationError {}
        guard try await peer.outcome(for: other) == refund, try await attempt(other, on: peer) == refund,
              try await attempt(first, on: store, refunds: .body(.list("pending")),
                                disputes: .body(.disputes(true))) == both,
              try await attempt(other, on: peer, intent: .body(.intentWithPendingRefund, disputed: true)) == both,
              try await store.outcome(for: first) == both else { throw LocalDatabaseError.unavailable }
    }

    private func verifyLostReply(_ candidate: Candidate, point: ConfirmationReplyLoss.Point, expected: Outcome,
                                 intent: Reply = .body(.intent), addsHistory: Bool = true) async throws {
        let loss = ConfirmationReplyLoss(point)
        let before = try await counts()
        let (original, closed) = try await store.client.withConnection { connection in
            let id = try await backend(connection)
            try await loss.arm(on: connection)
            return (id, connection.closeFuture)
        }
        switch point {
        case .apply:
            try await unavailable { try await attempt(candidate, on: store, intent: intent) }
        case .commit:
            guard try await attempt(candidate, on: store, intent: intent) == expected else { throw LocalDatabaseError.unavailable }
        }
        guard loss.didDrop, point != .commit || loss.delayedAfterDisconnect else {
            throw LocalDatabaseError.unavailable
        }
        try await closed.get()
        try await awaitDisconnect(original)
        let after = try await counts()
        // apply calls outcome before any change and again after a change.
        // Only losing the COMMIT reply adds a separate read by the store.
        let internalReads: Int64 = addsHistory ? 2 : 1
        guard after.writes - before.writes == 1,
              after.reads - before.reads == internalReads + (point == .commit ? 1 : 0),
              try await backend(store) != original,
              try await peer.outcome(for: candidate) == expected,
              try await store.outcome(for: candidate) == expected else { throw LocalDatabaseError.unavailable }
    }

    func verify() async throws {
        let first = try await store.candidates()
        guard let incomplete = first.first, let last = first.last else { throw LocalDatabaseError.unavailable }
        let second = try await store.candidates(after: .init(last))
        func target(_ n: Int, alternate: Bool = false) throws -> Candidate {
            let id = alternate ? "evt_again_\(n)" : "evt_effect_\(n)"
            guard let candidate = second.first(where: { $0.eventID == id }) else { throw LocalDatabaseError.unavailable }
            return candidate
        }
        try await verifyBinding(target(1), incomplete: incomplete)
        try await verifyConcurrent(target(2), target(2, alternate: true))
        try await verifyStops(target(3), target(3, alternate: true))
        try await verifyLostReply(target(4), point: .apply, expected: pending)
        try await verifyLostReply(target(5), point: .commit, expected: confirmed)
        let stopped = Outcome(status: .pending, refundObserved: true, disputeObserved: true)
        try await verifyLostReply(target(3), point: .commit, expected: stopped, addsHistory: false)
        try await verifyLostReply(target(6), point: .commit, expected: stopped,
                                  intent: .body(.intentWithPendingRefund, disputed: true))
        guard try await attempt(target(6, alternate: true), on: peer) == stopped else {
            throw LocalDatabaseError.unavailable
        }
        let remaining = try await store.candidates(after: .init(last))
        let completed = try [target(2), target(3), target(5), target(6)].map(\.reservationID)
        guard remaining.allSatisfy({ !completed.contains($0.reservationID) }),
              remaining.contains(where: { $0.eventID == "evt_effect_4" }) else {
            throw LocalDatabaseError.unavailable
        }
        try await ConfirmationSweep(store: store, peer: peer, unassigned: unassigned).verify(
            start: target(7, alternate: true), retry: target(4))
    }
}
