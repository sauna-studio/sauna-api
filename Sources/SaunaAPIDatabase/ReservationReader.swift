package import Foundation
import Logging
import PostgresNIO
import SaunaAPIIdentity

package struct CustomerReservation: Sendable {
    package let reservationID: UUID
    package let facilityID: UUID
    package let holdID: UUID
    package let status: String
    package let createdAt: Date
    package let expiresAt: Date
    package let currency: String
    package let totalMinor: Int64
}

package struct CustomerReservationLine: Sendable {
    package let productID: UUID
    package let productName: String
    package let startsAt: Date
    package let endsAt: Date
    package let quantity: Int
    package let unitPriceMinor: Int64
    package let totalMinor: Int64
}

struct ReservationReader: Sendable {
    let cart: CartQuoteStore
    private typealias Summary = InventoryQueries.CustomerReservationsRow
    private var userID: UUID { cart.subject.userID }

    func requireCancellationOwner(id: UUID) async throws {
        let reader = try await lockReader()
        let rows = try await query(InventoryQueries.cancellationOwner(facilityID: cart.facilityID,
            reservationID: id, userID: userID))
        _ = try await checkTime(reader)
        guard rows.count == 1, try InventoryQueries.CancellationOwnerRow(row: rows[0]).id == id else {
            throw InventoryError.notAvailable
        }
    }

    func cancellationBasis(id: UUID) async throws -> (basis: CustomerCancellationBasis, now: Date) {
        let reader = try await lockReader()
        let rows = try await query(InventoryQueries.customerCancellationBasis(facilityID: cart.facilityID,
            userID: userID, reservationID: id)).map(CustomerCancellationBasis.Row.init(row:))
        let now = try await checkTime(reader)
        return (try CustomerCancellationBasis(rows: rows), now)
    }

    func page(before: UUID?, limit: Int) async throws -> (reservations: [CustomerReservation], nextBefore: UUID?) {
        guard (1...20).contains(limit) else { throw FacilityStoreError.invalidInput }
        let reader = try await lockReader()
        let rows = try await summaries(id: nil, anchor: before, size: limit + (before == nil ? 1 : 2))
        let now = try await checkTime(reader)
        if let before, rows.first?.id != before { throw FacilityStoreError.notAvailable }
        let candidates = rows.dropFirst(before == nil ? 0 : 1)
        let reservations = candidates.prefix(limit).map { summary($0, now: now) }
        return (reservations, candidates.count > limit ? reservations.last?.reservationID : nil)
    }

    func detail(id: UUID) async throws -> (reservation: CustomerReservation, items: [CustomerReservationLine]) {
        let reader = try await lockReader()
        guard let row = try await summaries(id: id, anchor: nil, size: 1).first else {
            throw FacilityStoreError.notAvailable
        }
        let rows = try await query(InventoryQueries.customerReservationItems(
            facilityID: cart.facilityID, userID: userID, reservationID: id))
        let now = try await checkTime(reader)
        // Checkout may have started between the summary and the item query.
        guard !rows.isEmpty else { throw FacilityStoreError.notAvailable }
        var total: Int64 = 0
        let items = try rows.enumerated().map { index, raw in
            let item = try InventoryQueries.CustomerReservationItemsRow(row: raw)
            try validateProductResponseName(item.productNameSnapshot)
            guard item.savedCount == rows.count, item.quotedCount == rows.count else {
                throw FacilityStoreError.unavailable
            }
            let (amount, overflow) = item.unitPriceMinor.multipliedReportingOverflow(by: Int64(item.quantity))
            guard item.position == index, !overflow, amount >= 0, amount <= row.totalMinor - total else {
                throw FacilityStoreError.unavailable
            }
            total += amount
            return CustomerReservationLine(productID: item.productID, productName: item.productNameSnapshot,
                startsAt: item.startsAt, endsAt: item.endsAt, quantity: item.quantity,
                unitPriceMinor: item.unitPriceMinor, totalMinor: amount)
        }
        guard total == row.totalMinor else { throw FacilityStoreError.unavailable }
        return (summary(row, now: now), items)
    }

    private func summaries(id: UUID?, anchor: UUID?, size: Int) async throws -> [Summary] {
        try await query(InventoryQueries.customerReservations(reservationID: id, anchorID: anchor, pageSize: size,
            facilityID: cart.facilityID, userID: userID)).map(Summary.init(row:))
    }

    private func summary(_ row: Summary, now: Date) -> CustomerReservation {
        let overdue = row.status == "pending_payment" && row.expiresAt <= now
        return CustomerReservation(reservationID: row.id, facilityID: cart.facilityID,
            holdID: row.holdID, status: overdue ? "expired" : row.status, createdAt: row.createdAt,
            expiresAt: row.expiresAt, currency: row.currency, totalMinor: row.totalMinor)
    }

    private func lockReader() async throws -> InventoryQueries.LockReservationReaderRow {
        guard let row = try await query(InventoryQueries.lockReservationReader(tokenHash: cart.token.digest,
            userID: userID, origin: LocalPasskeyRelyingParty.customer.origin)).first else {
            throw AuthenticationError.rejected
        }
        let reader = try InventoryQueries.LockReservationReaderRow(row: row)
        _ = try await checkTime(reader)
        return reader
    }

    private func checkTime(_ reader: InventoryQueries.LockReservationReaderRow) async throws -> Date {
        let now = try await cart.clock()
        guard reader.createdAt <= now, now < reader.expiresAt else { throw AuthenticationError.rejected }
        return now
    }

    private func query(_ sql: PostgresQuery) async throws -> [PostgresRow] {
        try Task.checkCancellation()
        let logger = Logger(label: "SaunaReservation") { _ in SwiftLogNoOpLogHandler() }
        return try await cart.connection.query(sql, logger: logger).collect()
    }
}
