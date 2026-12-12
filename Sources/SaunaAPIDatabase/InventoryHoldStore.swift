package import Foundation
import Logging
import PostgresNIO
import SaunaAPIIdentity

package struct InventoryHold: Sendable, Equatable {
    package let facilityID: UUID
    package let quoteID: UUID
    package let holdID: UUID
    package let createdAt: Date
    package let expiresAt: Date
}

struct InventoryHoldStore: Sendable {
    let cart: CartQuoteStore
    private var facilityID: UUID { cart.facilityID }
    private var userID: UUID { cart.subject.userID }

    func create(quoteID: UUID, requestID: UUID, lifetimeSeconds: Int) async throws -> InventoryHold {
        guard (1...86_400).contains(lifetimeSeconds) else { throw InventoryError.invalidInput }
        guard try await !query(InventoryQueries.lockHoldFacility(facilityID: facilityID,
            quoteID: quoteID, userID: userID)).isEmpty else { throw FacilityStoreError.notAvailable }

        // A retry can outlive its quote and its own claims can occupy the last available seats.
        let prior = try await query(InventoryQueries.findCustomerHold(facilityID: facilityID,
            userID: userID, requestID: requestID, quoteID: quoteID)).map(InventoryQueries.FindCustomerHoldRow.init(row:))
        if let row = prior.first {
            guard prior.count == 1, row.requestID == requestID, row.quoteID == quoteID,
                  row.state == "held" else { throw InventoryError.conflict }
            try await requireActive(id: row.id)
            return InventoryHold(facilityID: facilityID, quoteID: quoteID, holdID: row.id,
                                 createdAt: row.createdAt, expiresAt: row.expiresAt)
        }

        _ = try await query(InventoryQueries.lockHoldProducts(facilityID: facilityID, quoteID: quoteID))
        let locked = try await query(InventoryQueries.lockHoldResources(facilityID: facilityID, quoteID: quoteID))
        let resources = try Set(locked.map { try InventoryQueries.LockHoldResourcesRow(row: $0).id })
        _ = try await query(InventoryQueries.expireUnpaidHolds(facilityID: facilityID))
        guard try await query(InventoryQueries.activeCustomerHold(facilityID: facilityID, userID: userID)).isEmpty
            else { throw InventoryError.conflict }
        let quote = try await cart.revalidate(quoteID: quoteID, forHold: true)
        var choices: [[HoldCandidate]] = []
        for item in quote.items {
            choices.append(try await candidates(item: item, locked: resources))
        }
        let allocations = try HoldAllocation.plan(items: quote.items, candidates: choices)
        let now = try await cart.clock()
        let start = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        guard let earliest = quote.items.map({ $0.request.interval.startsAt }).min(), now < quote.expiresAt else {
            throw FacilityStoreError.notAvailable
        }
        let hold = InventoryHold(facilityID: facilityID, quoteID: quoteID, holdID: UUID(),
            createdAt: start, expiresAt: min(earliest, start.addingTimeInterval(TimeInterval(lifetimeSeconds))))
        _ = try await query(InventoryQueries.insertInventoryHold(facilityID: facilityID, id: hold.holdID,
            userID: userID, quoteID: quoteID, requestID: requestID, createdAt: start, expiresAt: hold.expiresAt))
        for allocation in allocations { try await assign(allocation, to: hold) }
        try await cart.requireLiveOwner(quoteID: quoteID)
        try await requireActive(id: hold.holdID)
        return hold
    }

    private func candidates(item: BookingQuote, locked: Set<UUID>) async throws -> [HoldCandidate] {
        let rows = try await query(InventoryQueries.holdCandidates(endsAt: item.request.interval.endsAt,
            startsAt: item.request.interval.startsAt, facilityID: facilityID, productID: item.productID))
        guard rows.count <= 8192 else { throw InventoryError.unavailable }
        var occupied: [UUID: Set<Int>] = [:]
        var capacity: [UUID: Int] = [:]
        for source in rows {
            let row = try InventoryQueries.HoldCandidatesRow(row: source)
            guard locked.contains(row.id) else { throw InventoryError.conflict }
            capacity[row.id] = row.capacity
            if row.occupied >= 0 { occupied[row.id, default: []].insert(row.occupied) }
        }
        return capacity.map { HoldCandidate(resourceID: $0.key, capacity: $0.value,
                                             occupiedSeats: occupied[$0.key] ?? []) }
            .sorted { $0.resourceID < $1.resourceID }
    }

    private func assign(_ allocation: HoldAllocation, to hold: InventoryHold) async throws {
        let claimID = UUID()
        let rows = try await query(InventoryQueries.assignHoldClaim(claimID: claimID, seat: allocation.seat,
            resourceID: allocation.resourceID, facilityID: facilityID, quoteID: hold.quoteID,
            itemPosition: allocation.position))
        guard rows.count == 1 else { throw InventoryError.conflict }
        _ = try await query(InventoryQueries.linkHoldClaim(facilityID: facilityID, holdID: hold.holdID,
            quoteID: hold.quoteID, itemPosition: allocation.position, claimID: claimID))
        _ = try await query(InventoryQueries.setHoldExpiry(facilityID: facilityID, claimID: claimID,
            expiresAt: hold.expiresAt))
    }

    private func requireActive(id: UUID) async throws {
        guard try await !query(InventoryQueries.liveHoldOwner(facilityID: facilityID, holdID: id,
            userID: userID, tokenHash: cart.token.digest, origin: LocalPasskeyRelyingParty.customer.origin)).isEmpty
            else { throw InventoryError.conflict }
    }

    private func query(_ sql: PostgresQuery) async throws -> [PostgresRow] {
        try Task.checkCancellation()
        let logger = Logger(label: "SaunaInventoryHold") { _ in SwiftLogNoOpLogHandler() }
        return try await cart.connection.query(sql, logger: logger).collect()
    }
}
