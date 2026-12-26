import Crypto
import Foundation
import Logging
import PostgresNIO
import SaunaAPIIdentity

struct CheckoutAttempt: Sendable {
    let order: CheckoutOrder
    let row: InventoryQueries.LockCheckoutAttemptRow
    let holdID: UUID
    let userID: UUID

    var paymentProtected: Bool { row.state == "payment_unresolved" || row.completionObserved }

    func verify(_ remote: CheckoutSnapshot) throws {
        // Synthesized equality treats canonically equivalent Unicode strings
        // as equal, even when the provider did not return the ASCII code.
        guard !remote.liveMode, order == remote.order,
              remote.order.currency.utf8.elementsEqual(order.currency.utf8),
              Self.validID(remote.sessionID, prefix: "cs_test_"),
              row.sessionID == nil || row.sessionID == remote.sessionID else { throw InventoryError.unavailable }
    }

    static func validID(_ id: String, prefix: String) -> Bool {
        id.hasPrefix(prefix) && id.utf8.count > prefix.utf8.count && id.utf8.count <= 255 &&
        id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
            (97...122).contains($0) || $0 == 95 || $0 == 45 }
    }
}

struct CheckoutTransaction: Sendable {
    let connection: PostgresConnection
    let facilityID: UUID
    let reservationID: UUID

    func query(_ sql: PostgresQuery) async throws -> [PostgresRow] {
        try await Self.query(sql, on: connection)
    }

    static func query(_ sql: PostgresQuery, on connection: PostgresConnection) async throws -> [PostgresRow] {
        try Task.checkCancellation()
        let logger = Logger(label: "SaunaCheckout") { _ in SwiftLogNoOpLogHandler() }
        return try await connection.query(sql, logger: logger).collect()
    }

    func apply(_ sql: PostgresQuery) async throws {
        guard try await query(sql).count == 1 else { throw InventoryError.conflict }
    }

    private struct Context {
        let link: InventoryQueries.LockCheckoutFacilityRow
        let hold: InventoryQueries.LockReservationHoldRow
        let reservation: InventoryQueries.LockLinkedReservationRow
    }

    private func lock(userID: UUID?) async throws -> Context {
        guard let facility = try await query(InventoryQueries.lockCheckoutFacility(
            facilityID: facilityID, reservationID: reservationID, userID: userID)).first else {
            throw InventoryError.notAvailable
        }
        let link = try InventoryQueries.LockCheckoutFacilityRow(row: facility)
        guard let held = try await query(InventoryQueries.lockReservationHold(facilityID: facilityID,
                holdID: link.holdID, userID: link.userID)).first,
              let booking = try await query(InventoryQueries.lockLinkedReservation(facilityID: facilityID,
                holdID: link.holdID, userID: link.userID)).first else { throw InventoryError.conflict }
        let hold = try InventoryQueries.LockReservationHoldRow(row: held)
        let reservation = try InventoryQueries.LockLinkedReservationRow(row: booking)
        guard reservation.id == reservationID, reservation.currency == hold.currency, reservation.totalMinor > 0,
              reservation.totalMinor == hold.totalMinor, reservation.status == hold.state,
              reservation.paymentStatus == (hold.state == "confirmed" ? "paid" : "not_started") else {
            throw InventoryError.conflict
        }
        return Context(link: link, hold: hold, reservation: reservation)
    }

    private func load(_ context: Context) async throws -> CheckoutAttempt {
        guard let source = try await query(InventoryQueries.lockCheckoutAttempt(facilityID: facilityID,
            reservationID: reservationID, userID: context.link.userID)).first else { throw InventoryError.conflict }
        let row = try InventoryQueries.LockCheckoutAttemptRow(row: source)
        guard row.currency == context.hold.currency, row.totalMinor == context.hold.totalMinor,
              row.expiresAt == context.hold.expiresAt else { throw InventoryError.conflict }
        let order = CheckoutOrder(facilityID: facilityID, reservationID: reservationID, currency: row.currency,
                                  totalMinor: row.totalMinor, expiresAt: row.expiresAt, createKey: row.createKey)
        return CheckoutAttempt(order: order, row: row, holdID: context.link.holdID, userID: context.link.userID)
    }

    func prepare(cart: CartQuoteStore, gateway: any CheckoutGateway,
                 response: CheckoutSnapshot? = nil) async throws -> CheckoutAttempt {
        let context = try await lock(userID: cart.subject.userID)
        guard context.hold.state == "pending_payment" else { throw InventoryError.conflict }
        let holdID = context.link.holdID
        _ = try await ReservationStore(cart: cart, holdID: holdID).validate(context.hold)
        if !context.reservation.checkoutStarted {
            guard response == nil else { throw InventoryError.conflict }
            // A saved attempt blocks cancellation and expiry because it may
            // have reached the provider. Do not save one that cannot be sent,
            // and do not apply this to an attempt that already exists.
            let terms = CheckoutTerms(currency: context.hold.currency, totalMinor: context.hold.totalMinor,
                                      expiresAt: context.hold.expiresAt)
            guard gateway.canStart(terms) else { throw InventoryError.conflict }
            try await apply(InventoryQueries.beginCheckout(createKey: UUID(), refundKey: UUID(),
                facilityID: facilityID, reservationID: reservationID, userID: cart.subject.userID))
        }
        let attempt = try await load(context)
        guard !attempt.paymentProtected, attempt.row.state == "creating" || attempt.row.state == "open" else {
            throw InventoryError.conflict
        }
        if let response {
            try attempt.verify(response)
            guard attempt.row.state == "open" else { throw InventoryError.conflict }
        }
        // The client may have lost its session while the external request
        // was pending. Never disclose a link until all lock waits have ended.
        guard try await !query(InventoryQueries.liveReservationOwner(facilityID: facilityID, holdID: holdID,
            userID: cart.subject.userID, tokenHash: cart.token.digest,
            origin: LocalPasskeyRelyingParty.customer.origin)).isEmpty else { throw InventoryError.conflict }
        return attempt
    }

    func current() async throws -> CheckoutAttempt? {
        let context = try await lock(userID: nil)
        guard context.hold.state == "pending_payment", context.reservation.checkoutStarted else { return nil }
        return try await load(context)
    }

    func receiptTarget(reportedPaymentID: String?) async throws -> CheckoutAttempt {
        let context = try await lock(userID: nil)
        guard context.reservation.checkoutStarted else { throw InventoryError.conflict }
        switch context.hold.state {
        case "pending_payment", "expired":
            return try await load(context)
        case "confirmed":
            // An unpaid event stored before confirmation may describe another
            // payment. Check even an exact redelivery against the final payment.
            let attempt = try await load(context)
            guard attempt.row.state == "paid_on_time", let paidAt = attempt.row.paidAt,
                  paidAt.timeIntervalSince1970 >= attempt.row.createdAt.timeIntervalSince1970.rounded(.down),
                  paidAt < attempt.order.expiresAt,
                  let known = attempt.row.paymentID, CheckoutAttempt.validID(known, prefix: "pi_"),
                  reportedPaymentID == nil || reportedPaymentID == known,
                  let clock = try await query(CatalogQueries.cartClock()).first,
                  paidAt <= (try CatalogQueries.CartClockRow(row: clock)).sampledAt else {
                throw InventoryError.conflict
            }
            return attempt
        default:
            throw InventoryError.conflict
        }
    }

    func recordSession(_ snapshot: CheckoutSnapshot, for attempt: CheckoutAttempt) async throws {
        if attempt.row.state == "creating" {
            try await apply(InventoryQueries.recordCheckoutSession(sessionID: snapshot.sessionID, facilityID: facilityID,
                reservationID: reservationID, createKey: attempt.order.createKey))
        }
    }

    func observeRefund(for attempt: CheckoutAttempt) async throws {
        guard !attempt.row.refundObserved else { return }
        try await apply(InventoryQueries.addCheckoutRefundEvidence(kind: "observed", chargeDigest: nil,
            facilityID: facilityID, reservationID: reservationID, refundKey: attempt.row.refundKey,
            paymentID: attempt.row.paymentID))
    }

    static func refundChargeDigest(_ id: String) throws -> Data {
        guard CheckoutAttempt.validID(id, prefix: "ch_") else { throw InventoryError.unavailable }
        // Compare across facilities without storing the raw provider ID.
        return Data(SHA256.hash(data: Data(("sauna-test-charge-v1|" + id).utf8)))
    }

    func bindRefundCharge(_ id: String, for attempt: CheckoutAttempt) async throws {
        let digest = try Self.refundChargeDigest(id)
        if let stored = attempt.row.chargeDigest {
            guard stored == digest else { throw InventoryError.unavailable }
            return
        }
        // Pending refunds created before charge tracking require staff review.
        guard attempt.row.state == "refunding" else { throw InventoryError.unavailable }
        try await apply(InventoryQueries.addCheckoutRefundEvidence(kind: "charge", chargeDigest: digest,
            facilityID: facilityID, reservationID: reservationID, refundKey: attempt.row.refundKey,
            paymentID: attempt.row.paymentID))
    }

    func appendRefundHistory(_ state: String, for attempt: CheckoutAttempt) async throws {
        // A recovered session is already open in this transaction while
        // the in-memory attempt still says creating. Read the locked row.
        try await apply(InventoryQueries.appendCheckoutRefundHistory(nextState: state, facilityID: facilityID,
            reservationID: reservationID, userID: attempt.userID, createKey: attempt.order.createKey,
            refundKey: attempt.row.refundKey))
    }

    func release(_ attempt: CheckoutAttempt) async throws {
        try await apply(InventoryQueries.expireCheckoutBooking(facilityID: facilityID,
            reservationID: reservationID, userID: attempt.userID))
        try await apply(InventoryQueries.transitionReservationHold(nextState: "expired", facilityID: facilityID,
            holdID: attempt.holdID, userID: attempt.userID, previousState: "pending_payment"))
        _ = try await query(InventoryQueries.releaseHoldClaims(facilityID: facilityID, holdID: attempt.holdID))
    }
}

extension CheckoutTransaction {
    func preservePayment(_ paymentID: String?, sessionID: String, attempt: CheckoutAttempt) async throws {
        let known = paymentID.flatMap { CheckoutAttempt.validID($0, prefix: "pi_") ? $0 : nil }
        try await apply(InventoryQueries.preserveUnresolvedPayment(paymentID: known,
            facilityID: facilityID, reservationID: reservationID,
            createKey: attempt.order.createKey, sessionID: sessionID))
    }
}
