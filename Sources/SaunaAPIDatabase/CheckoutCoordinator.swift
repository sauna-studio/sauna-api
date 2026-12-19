import Foundation
import PostgresNIO
import SaunaAPIIdentity

// Reconciliation consumes verified snapshots. Delivery time alone cannot
// distinguish a delayed notification from payment after the hold deadline.
struct CheckoutCoordinator: Sendable {
    let client: PostgresClient
    let gateway: any CheckoutGateway

    func remember(_ response: CheckoutSnapshot, for original: CheckoutAttempt) async throws {
        let target = Target(client: client, facilityID: original.order.facilityID,
                            reservationID: original.order.reservationID, clock: nil)
        try await target.transaction { store in
            guard let latest = try await store.current() else { throw InventoryError.conflict }
            if latest.row.state == "payment_unresolved" {
                // A concurrent lookup can protect this session while an
                // in-flight expiry reply carries its first payment ID.
                guard case .paid(let id, _) = response.state, CheckoutAttempt.validID(id, prefix: "pi_"),
                      latest.row.sessionID == response.sessionID else { throw InventoryError.conflict }
                try latest.verifySession(response, for: original)
                try await store.preservePayment(id, sessionID: response.sessionID, attempt: latest)
                return
            }
            guard !latest.paymentProtected, latest.row.state == "creating" || latest.row.state == "open" else {
                throw InventoryError.conflict
            }
            try latest.verifySession(response, for: original)
            try await store.recordSession(response, for: latest)
            switch response.state {
            case .paid(let paymentID, _):
                try await store.preservePayment(paymentID, sessionID: response.sessionID, attempt: latest)
            case .paymentUnresolved:
                try await store.preservePayment(nil, sessionID: response.sessionID, attempt: latest)
            case .open, .expiredUnpaid, .unknown: break
            }
        }
    }

    func reconcile(facilityID: UUID, reservationID: UUID, clock: (@Sendable () -> Date)? = nil) async throws {
        let target = Target(client: client, facilityID: facilityID, reservationID: reservationID, clock: clock)
        let (current, now) = try await target.transaction { store in
            let attempt = try await store.current()
            let now = try await target.sampleTime(store)
            return (attempt, now)
        }
        guard let current else { return }
        switch current.row.state {
        case "creating", "open", "payment_unresolved":
            try await reconcileSession(current, target: target, now: now)
        case "refunding", "refund_pending":
            try await reconcileRefund(current, target: target, now: now)
        default:
            // Paid orders await the verified confirmation flow. Failed
            // refunds require staff intervention and must not be resubmitted.
            return
        }
    }

    private func reconcileSession(_ attempt: CheckoutAttempt, target: Target, now: Date) async throws {
        var snapshot: CheckoutSnapshot
        try Task.checkCancellation()
        if let id = attempt.row.sessionID {
            guard CheckoutAttempt.validID(id, prefix: "cs_test_") else { throw InventoryError.unavailable }
            snapshot = try await gateway.retrieve(sessionID: id, for: attempt.order)
        } else {
            // Recovery must not create another payable session after expiry.
            let recovered = try await gateway.recover(attempt.order, createdAt: attempt.row.createdAt) {
                try await protectCompletion(for: attempt, target: target)
            }
            try Task.checkCancellation()
            guard let recovered else { return }
            snapshot = recovered
        }
        try Task.checkCancellation()
        try attempt.verify(snapshot)
        if case .open = snapshot.state, now >= attempt.order.expiresAt, !attempt.paymentProtected {
            guard try await prepareExpiry(snapshot, for: attempt, target: target) else { return }
            try Task.checkCancellation()
            let reply: CheckoutSnapshot?
            do {
                reply = try await gateway.expire(sessionID: snapshot.sessionID, for: attempt.order)
            } catch {
                // Expire can fail because a payment won the race. Only the
                // subsequent provider read can establish the outcome.
                if error is CancellationError { throw error }
                reply = nil
            }
            if let reply {
                guard reply.sessionID == snapshot.sessionID else { throw InventoryError.unavailable }
                try attempt.verify(reply)
                switch reply.state {
                case .paid, .paymentUnresolved:
                    // A failed or stale follow-up read must not erase payment
                    // evidence. A failure to persist it is not a network error.
                    try await remember(reply, for: attempt)
                case .expiredUnpaid, .open, .unknown: break
                }
            }
            try Task.checkCancellation()
            let final = try await gateway.retrieve(sessionID: snapshot.sessionID, for: attempt.order)
            try Task.checkCancellation()
            guard final.sessionID == snapshot.sessionID else { throw InventoryError.unavailable }
            try attempt.verify(final)
            snapshot = final
        }
        let verified = snapshot
        let refund: CheckoutAttempt? = try await target.transaction { store in
            guard let latest = try await store.current(),
                  ["open", "creating", "payment_unresolved"].contains(latest.row.state) else { return nil }
            try latest.verifySession(verified, for: attempt)
            try await store.recordSession(verified, for: latest)
            switch verified.state {
            case .open, .unknown:
                return nil
            case .paymentUnresolved:
                try await store.preservePayment(nil, sessionID: verified.sessionID, attempt: latest)
                return nil
            case .expiredUnpaid:
                guard !latest.paymentProtected, now >= latest.order.expiresAt else { return nil }
                let checkedAt = try await target.sampleTime(store)
                guard checkedAt >= latest.order.expiresAt else { return nil }
                try await store.apply(InventoryQueries.markCheckoutExpired(facilityID: target.facilityID,
                    reservationID: target.reservationID, createKey: latest.order.createKey, sessionID: verified.sessionID))
                try await store.release(latest)
                return nil
            case .paid(let paymentID, let paidAt):
                if let known = latest.row.paymentID, !paymentID.utf8.elementsEqual(known.utf8) {
                    throw InventoryError.unavailable
                }
                let createdSecond = latest.row.createdAt.timeIntervalSince1970.rounded(.down)
                guard let paidAt, paidAt.timeIntervalSince1970 >= createdSecond, paidAt <= now,
                      CheckoutAttempt.validID(paymentID, prefix: "pi_") else {
                    try await store.preservePayment(paymentID, sessionID: verified.sessionID, attempt: latest)
                    return nil
                }
                let late = paidAt >= latest.order.expiresAt
                let state = late ? "refunding" : "paid_on_time"
                if late { try await store.appendRefundHistory(state, for: latest) }
                try await store.apply(InventoryQueries.recordCheckoutPayment(paymentID: paymentID, paidAt: paidAt,
                    nextState: state, refundStartedAt: late ? now : nil,
                    facilityID: target.facilityID, reservationID: target.reservationID,
                    createKey: latest.order.createKey, sessionID: verified.sessionID))
                guard late else { return nil }
                return try await store.current()
            }
        }
        if let refund { try await reconcileRefund(refund, target: target, now: now) }
    }

    private func protectCompletion(for attempt: CheckoutAttempt, target: Target) async throws {
        try await target.transaction { store in
            guard let latest = try await store.current() else { throw InventoryError.conflict }
            try latest.verifyOrder(attempt)
            guard !latest.paymentProtected else { return }
            guard latest.row.state == "creating" || latest.row.state == "open" else { throw InventoryError.conflict }
            try await store.apply(InventoryQueries.observeCheckoutCompletion(facilityID: target.facilityID,
                reservationID: target.reservationID, createKey: latest.order.createKey, userID: latest.userID))
            // A retry may have bound a verified session during pagination.
            if let id = latest.row.sessionID {
                try await store.preservePayment(nil, sessionID: id, attempt: latest)
            }
        }
    }

    private func prepareExpiry(_ snapshot: CheckoutSnapshot, for attempt: CheckoutAttempt,
                               target: Target) async throws -> Bool {
        try await target.transaction { store in
            guard let latest = try await store.current(),
                  latest.row.state == "creating" || latest.row.state == "open" else { return false }
            try latest.verifySession(snapshot, for: attempt)
            // A recovered session must pass the unique ID constraint
            // before a request can expire it at the provider.
            try await store.recordSession(snapshot, for: latest)
            guard !latest.paymentProtected else { return false }
            let checkedAt = try await target.sampleTime(store)
            return checkedAt >= latest.order.expiresAt
        }
    }

    private func reconcileRefund(_ attempt: CheckoutAttempt, target: Target, now: Date) async throws {
        guard let sessionID = attempt.row.sessionID, CheckoutAttempt.validID(sessionID, prefix: "cs_test_"),
              let paymentID = attempt.row.paymentID, CheckoutAttempt.validID(paymentID, prefix: "pi_"),
              let started = attempt.row.refundStartedAt else {
            throw InventoryError.unavailable
        }
        let refund = CheckoutRefundTarget(order: attempt.order, sessionID: sessionID, paymentID: paymentID,
                                          key: attempt.row.refundKey)
        let lookup: CheckoutRefundLookup
        try Task.checkCancellation()
        if let refundID = attempt.row.refundID {
            guard CheckoutAttempt.validID(refundID, prefix: "re_") else { throw InventoryError.unavailable }
            lookup = .found(try await gateway.retrieveRefund(refundID: refundID, for: refund))
        } else {
            lookup = try await gateway.findRefund(for: refund) {
                try await target.transaction { store in
                    guard let latest = try await store.current(),
                          latest.row.state == "refunding" || latest.row.state == "refund_pending" else { return }
                    try latest.verifyRefundTarget(attempt)
                    try await store.observeRefund(for: latest)
                }
            }
        }
        try Task.checkCancellation()
        let result: CheckoutRefund
        switch lookup {
        case .found(let found): result = found
        case .unrefunded(let chargeID, let submit):
            // Stripe v1 can prune idempotency keys after 24 hours. Beyond
            // the retry window only look up the original result.
            let window = started ..< started.addingTimeInterval(23 * 3600)
            guard window.contains(now) else { return }
            // Another worker may have recorded a result while the search
            // was in flight. Sample the clock again after taking the locks.
            let canSend = try await target.transaction { store in
                guard let latest = try await store.current(),
                      latest.row.state == "refunding", latest.row.refundID == nil else { return false }
                try latest.verifyRefundTarget(attempt)
                guard !latest.row.refundObserved else { return false }
                try await store.bindRefundCharge(chargeID, for: latest)
                let checkedAt = try await target.sampleTime(store)
                return window.contains(checkedAt)
            }
            guard canSend else { return }
            try Task.checkCancellation()
            result = try await submit()
        }
        try Task.checkCancellation()
        // A definitive rejection may precede refund ID allocation. An
        // ambiguous network failure instead leaves the attempt in progress.
        let validID = result.refundID.map { CheckoutAttempt.validID($0, prefix: "re_") }
            ?? (result.state == .failed && attempt.row.refundID == nil)
        guard !result.liveMode, validID,
              result.paymentID.utf8.elementsEqual(paymentID.utf8),
              result.currency.utf8.elementsEqual(attempt.order.currency.utf8),
              result.amountMinor == attempt.order.totalMinor,
              attempt.row.refundID == nil || result.refundID == attempt.row.refundID else {
            throw InventoryError.unavailable
        }
        try await target.transaction { store in
            guard let latest = try await store.current(),
                  latest.row.state == "refunding" || latest.row.state == "refund_pending" else { return }
            try latest.verifyRefundTarget(attempt)
            guard latest.row.refundID == nil || latest.row.refundID == result.refundID else {
                throw InventoryError.unavailable
            }
            try await store.bindRefundCharge(result.chargeID, for: latest)
            let state = switch result.state {
            case .succeeded: "refunded"
            case .pending: "refund_pending"
            case .failed: "refund_failed"
            }
            guard state != latest.row.state else { return }
            if let id = result.refundID {
                try await store.apply(InventoryQueries.lockCheckoutRefundID(refundID: id))
            }
            try await store.appendRefundHistory(state, for: latest)
            try await store.apply(InventoryQueries.recordCheckoutRefund(nextState: state,
                refundID: result.refundID, facilityID: target.facilityID, reservationID: target.reservationID,
                refundKey: latest.row.refundKey, paymentID: paymentID))
            if state == "refunded" { try await store.release(latest) }
        }
    }

    private struct Target: Sendable {
        let client: PostgresClient
        let facilityID: UUID
        let reservationID: UUID
        let clock: (@Sendable () -> Date)?

        func sampleTime(_ store: CheckoutTransaction) async throws -> Date {
            guard let row = try await store.query(CatalogQueries.cartClock()).first else {
                throw InventoryError.unavailable
            }
            let timestamp = try CatalogQueries.CartClockRow(row: row).sampledAt
            return clock?() ?? timestamp
        }

        func transaction<T: Sendable>(
            _ operation: @escaping @concurrent @Sendable (CheckoutTransaction) async throws -> T
        ) async throws -> T {
            do {
                return try await authenticationDeadline {
                    try await authenticationTransaction(client) { connection in
                        let store = CheckoutTransaction(connection: connection, facilityID: facilityID,
                                                        reservationID: reservationID)
                        _ = try await store.query(InventoryQueries.boundExpiryLockWait())
                        return try await operation(store)
                    }
                }
            } catch is PSQLError {
                throw InventoryError.unavailable
            }
        }
    }
}

private extension CheckoutAttempt {
    func verifyOrder(_ original: CheckoutAttempt) throws {
        guard order == original.order, order.currency.utf8.elementsEqual(original.order.currency.utf8),
              userID == original.userID, holdID == original.holdID, row.createdAt == original.row.createdAt,
              original.row.sessionID == nil || row.sessionID == original.row.sessionID else {
            throw InventoryError.unavailable
        }
    }

    func verifySession(_ snapshot: CheckoutSnapshot, for original: CheckoutAttempt) throws {
        try verifyOrder(original)
        try verify(snapshot)
    }

    func verifyRefundTarget(_ other: CheckoutAttempt) throws {
        try verifyOrder(other)
        guard row.sessionID == other.row.sessionID, row.paymentID == other.row.paymentID,
              row.paidAt == other.row.paidAt, row.refundKey == other.row.refundKey,
              row.refundStartedAt == other.row.refundStartedAt else { throw InventoryError.unavailable }
    }
}
