package import Foundation
import Logging
import PostgresNIO
import SaunaAPIIdentity

package struct PendingReservation: Sendable {
    package let reservationID: UUID
    package let facilityID: UUID
    package let holdID: UUID
    package let expiresAt: Date
    package let currency: String
    package let totalMinor: Int64
}

struct ReservationStore: Sendable {
    let cart: CartQuoteStore
    let holdID: UUID
    private var facilityID: UUID { cart.facilityID }
    private var userID: UUID { cart.subject.userID }
    private typealias Hold = InventoryQueries.LockReservationHoldRow
    private typealias Reservation = InventoryQueries.LockLinkedReservationRow

    func create() async throws -> PendingReservation {
        let (hold, prior) = try await lock()
        let reservationID: UUID
        switch (hold.state, prior) {
        case ("held", nil):
            let allocations = try await validate(hold)
            reservationID = UUID()
            guard try await query(InventoryQueries.insertPendingReservation(facilityID: facilityID,
                reservationID: reservationID, userID: userID, currency: hold.currency, totalMinor: hold.totalMinor)).count == 1
            else { throw InventoryError.conflict }
            _ = try await query(InventoryQueries.linkPendingReservation(facilityID: facilityID,
                reservationID: reservationID, userID: userID, holdID: holdID))
            let items = try await query(InventoryQueries.snapshotReservationItems(facilityID: facilityID,
                quoteID: hold.quoteID, reservationID: reservationID))
            guard items.count == allocations.items else { throw InventoryError.conflict }
            try await transition(hold, to: "pending_payment")
        case ("pending_payment", let reservation?):
            try requireUnstarted(reservation, hold: hold)
            _ = try await validate(hold)
            reservationID = reservation.id
        default:
            throw InventoryError.conflict
        }
        try await requireOwner()
        return PendingReservation(reservationID: reservationID, facilityID: facilityID, holdID: holdID,
                                  expiresAt: hold.expiresAt, currency: hold.currency, totalMinor: hold.totalMinor)
    }

    func cancel() async throws {
        let (hold, prior) = try await lock()
        switch (hold.state, prior) {
        case ("cancelled", _):
            if let prior, prior.status != "cancelled" || prior.paymentStatus != "not_started" {
                throw InventoryError.conflict
            }
            try await requireOwner()
            return
        case ("held", nil):
            break
        case ("pending_payment", let reservation?):
            try requireUnstarted(reservation, hold: hold)
            guard try await query(InventoryQueries.cancelPendingReservation(facilityID: facilityID,
                reservationID: reservation.id, userID: userID, holdID: holdID)).count == 1 else {
                throw InventoryError.conflict
            }
        default:
            throw InventoryError.conflict
        }
        let allocations = try await validate(hold)
        try await transition(hold, to: "cancelled")
        let released = try await query(InventoryQueries.releaseHoldClaims(facilityID: facilityID, holdID: holdID))
        guard released.count == allocations.claims else { throw InventoryError.conflict }
        try await requireOwner()
    }

    private func lock() async throws -> (Hold, Reservation?) {
        guard try await !query(InventoryQueries.lockReservationFacility(facilityID: facilityID,
            holdID: holdID, userID: userID)).isEmpty,
            let row = try await query(InventoryQueries.lockReservationHold(facilityID: facilityID,
                holdID: holdID, userID: userID)).first else { throw InventoryError.notAvailable }
        let linked = try await query(InventoryQueries.lockLinkedReservation(facilityID: facilityID,
            holdID: holdID, userID: userID))
        return try (Hold(row: row), linked.first.map(Reservation.init(row:)))
    }

    private func requireUnstarted(_ reservation: Reservation, hold: Hold) throws {
        guard !reservation.checkoutStarted, reservation.status == "pending_payment", reservation.paymentStatus == "not_started",
              reservation.currency == hold.currency, reservation.totalMinor == hold.totalMinor else {
            throw InventoryError.conflict
        }
    }

    func validate(_ hold: InventoryQueries.LockReservationHoldRow) async throws -> (items: Int, claims: Int) {
        let items = try await query(InventoryQueries.reservedAllocations(facilityID: facilityID,
            quoteID: hold.quoteID, holdID: holdID)).map(InventoryQueries.ReservedAllocationsRow.init(row:))
        var total: Int64 = 0
        var count = 0
        for (position, item) in items.enumerated() {
            let (next, overflow) = total.addingReportingOverflow(item.totalMinor)
            guard !overflow, item.position == position, Int32(exactly: item.units) != nil,
                  item.requiredCount == item.assignedCount, item.activeCount == item.assignedCount else {
                throw InventoryError.conflict
            }
            total = next
            count += item.requiredCount
        }
        guard !items.isEmpty, total == hold.totalMinor else { throw InventoryError.conflict }
        return (items.count, count)
    }

    private func transition(_ hold: Hold, to state: String) async throws {
        guard try await query(InventoryQueries.transitionReservationHold(nextState: state, facilityID: facilityID,
            holdID: holdID, userID: userID, previousState: hold.state)).count == 1 else { throw InventoryError.conflict }
    }

    private func requireOwner() async throws {
        guard try await !query(InventoryQueries.liveReservationOwner(facilityID: facilityID, holdID: holdID,
            userID: userID, tokenHash: cart.token.digest, origin: LocalPasskeyRelyingParty.customer.origin)).isEmpty
            else { throw InventoryError.conflict }
    }

    private func query(_ sql: PostgresQuery) async throws -> [PostgresRow] {
        try Task.checkCancellation()
        let logger = Logger(label: "SaunaReservation") { _ in SwiftLogNoOpLogHandler() }
        return try await cart.connection.query(sql, logger: logger).collect()
    }
}
