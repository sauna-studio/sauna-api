public import Foundation
import PostgresNIO
import SaunaAPIIdentity

public enum InventoryBlockReason: String, Sendable, CaseIterable {
    case maintenance, flood, weather, other
}

/// A period in which one resource, or the whole facility, takes no new bookings.
public struct InventoryBlock: Sendable, Equatable {
    public struct Registration: Sendable, Equatable {
        public let requestID: UUID
        public let userID: UUID
        public let reason: InventoryBlockReason
        public let recordedAt: Date
    }
    public struct Release: Sendable, Equatable {
        public let releasedAt: Date
        /// Missing when the block was released without a record.
        public let userID: UUID?
        /// When the database stored the record. It differs from `releasedAt` if that time was not set by this service.
        public let recordedAt: Date?
    }
    public let facilityID: UUID
    public let id: UUID
    public let resourceID: UUID?
    public let interval: InventoryInterval
    /// Missing for blocks that were written without a record.
    public let registration: Registration?
    public let release: Release?
}

public struct InventoryBlockPage: Sendable, Equatable {
    public let blocks: [InventoryBlock]
    /// Pass this block to read the rest.
    public let next: UUID?
}

/// Unreleased allocations of one hold, or one allocation made by staff.
public struct BlockedBooking: Sendable, Equatable {
    public struct Allocation: Sendable, Equatable {
        public let productID: UUID
        public let productKind: ProductKind
        public let resourceID: UUID
        public let interval: InventoryInterval
        /// People for a shared sauna, otherwise 1.
        public let count: Int
    }
    public let id: UUID
    public let holdID: UUID?
    public let holdState: String?
    public let reservationID: UUID?
    /// A cancellation that the customer already made can still appear as confirmed.
    public let reservationStatus: String?
    public let expiresAt: Date?
    /// The deadline has passed and the allocation only awaits cleanup.
    public let expired: Bool
    public let allocations: [Allocation]
}

public struct BlockedBookingPage: Sendable, Equatable {
    public let bookings: [BlockedBooking]
    public let next: UUID?
}

extension InventoryService {
    /// Keep `requestID` for retries. A repeated request returns the original block, even after its release.
    public func registerBlock(facilityID: UUID, resourceID: UUID?, interval: InventoryInterval, reason: InventoryBlockReason,
                              requestID: UUID, csrfToken: String) async throws -> InventoryBlock {
        try token.verifyCSRF(csrfToken)
        return try await withStore {
            try await $0.registerBlock(facilityID: facilityID, resourceID: resourceID, interval: interval, reason: reason, requestID: requestID)
        }
    }

    /// Releasing a block again returns the first release.
    public func releaseBlock(facilityID: UUID, id: UUID, csrfToken: String) async throws -> InventoryBlock {
        try token.verifyCSRF(csrfToken)
        return try await withStore { try await $0.releaseBlock(facilityID: facilityID, id: id) }
    }

    public func blocks(facilityID: UUID, overlapping interval: InventoryInterval, after: UUID? = nil, limit: Int = 100) async throws -> InventoryBlockPage {
        try await withStore { try await $0.blocks(facilityID: facilityID, overlapping: interval, after: after, limit: limit) }
    }

    /// Allocations that still occupy the blocked period. Registering a block does not change them.
    public func blockedBookings(facilityID: UUID, blockID: UUID, after: UUID? = nil, limit: Int = 100) async throws -> BlockedBookingPage {
        try await withStore { try await $0.blockedBookings(facilityID: facilityID, blockID: blockID, after: after, limit: limit) }
    }
}

extension InventoryStore {
    func lockFacility(_ id: UUID) async throws {
        let rows = try await query(InventoryQueries.lockManagedFacility(facilityID: id, subjectID: subjectID, sessionHash: sessionHash, origin: origin))
        guard try await !rows.collect().isEmpty else { throw InventoryError.notAvailable }
    }

    func registerBlock(facilityID: UUID, resourceID: UUID?, interval: InventoryInterval, reason: InventoryBlockReason, requestID: UUID) async throws -> InventoryBlock {
        // Whole minutes match the opening hours and compare exactly on a retry.
        guard [interval.startsAt, interval.endsAt].allSatisfy({ $0.timeIntervalSince1970.remainder(dividingBy: 60) == 0 }) else {
            throw InventoryError.invalidInput
        }
        // Reject dates that a reply could not repeat. Otherwise the block would be stored but never shown.
        guard interval.startsAt.timeIntervalSince1970 >= 946_684_800, interval.endsAt.timeIntervalSince1970 < 253_402_300_800 else {
            throw InventoryError.invalidInput
        }
        try await lockFacility(facilityID)
        // A retry may arrive after the period has ended, so look for it first.
        if let prior = try await readBlocks(facilityID: facilityID, requestID: requestID).first {
            guard prior.resourceID == resourceID, prior.interval == interval, prior.registration?.reason == reason,
                  prior.registration?.userID == subjectID else { throw InventoryError.conflict }
            return prior
        }
        if let resourceID { _ = try await lockResource(facilityID: facilityID, id: resourceID, requireEnabled: false) }
        guard let clock = try await query(CatalogQueries.cartClock()).collect().first,
              try CatalogQueries.CartClockRow(row: clock).sampledAt < interval.endsAt else { throw InventoryError.invalidInput }
        let id = UUID()
        let rows = try await query(InventoryQueries.registerInventoryBlock(requestID: requestID, subjectID: subjectID,
            reason: reason.rawValue, blockID: id, resourceID: resourceID, startsAt: interval.startsAt, endsAt: interval.endsAt,
            facilityID: facilityID, sessionHash: sessionHash, origin: origin))
        guard try await rows.collect().count == 1 else { throw InventoryError.notAvailable }
        return try await block(facilityID: facilityID, id: id)
    }

    func releaseBlock(facilityID: UUID, id: UUID) async throws -> InventoryBlock {
        try await lockFacility(facilityID)
        let current = try await block(facilityID: facilityID, id: id)
        guard current.release == nil else { return current }
        let rows = try await query(InventoryQueries.releaseInventoryBlock(subjectID: subjectID, facilityID: facilityID, blockID: id,
            sessionHash: sessionHash, origin: origin))
        guard try await rows.collect().count == 1 else { throw InventoryError.notAvailable }
        return try await block(facilityID: facilityID, id: id)
    }

    func blocks(facilityID: UUID, overlapping interval: InventoryInterval, after: UUID?, limit: Int) async throws -> InventoryBlockPage {
        guard (1...100).contains(limit) else { throw InventoryError.invalidInput }
        if let after { _ = try await block(facilityID: facilityID, id: after) }
        let found = try await readBlocks(facilityID: facilityID, interval: interval, after: after, limit: limit + 1)
        try await requireReader(facilityID)
        let blocks = Array(found.prefix(limit))
        return .init(blocks: blocks, next: found.count > limit ? blocks.last?.id : nil)
    }

    func blockedBookings(facilityID: UUID, blockID: UUID, after: UUID?, limit: Int) async throws -> BlockedBookingPage {
        guard (1...100).contains(limit) else { throw InventoryError.invalidInput }
        let rows = try await query(InventoryQueries.blockedAllocations(facilityID: facilityID, blockID: blockID, subjectID: subjectID,
            sessionHash: sessionHash, origin: origin, after: after, limit: limit + 1)).collect()
        // No rows could also mean that access ended. A readable block rules that out.
        _ = try await block(facilityID: facilityID, id: blockID)
        var bookings: [BlockedBooking] = []
        for source in rows {
            let row = try InventoryQueries.BlockedAllocationsRow(row: source)
            guard let kind = ProductKind(rawValue: row.productKind) else { throw InventoryError.unavailable }
            let allocation = BlockedBooking.Allocation(productID: row.productID, productKind: kind, resourceID: row.resourceID,
                interval: try .init(startsAt: row.startsAt, endsAt: row.endsAt), count: row.claims)
            let earlier = bookings.last?.id == row.bookingID ? bookings.removeLast().allocations : []
            bookings.append(.init(id: row.bookingID, holdID: row.holdID, holdState: row.holdState, reservationID: row.reservationID,
                reservationStatus: row.reservationStatus, expiresAt: row.expiresAt, expired: row.expired, allocations: earlier + [allocation]))
        }
        let listed = Array(bookings.prefix(limit))
        return .init(bookings: listed, next: bookings.count > limit ? listed.last?.id : nil)
    }

    /// Call after a read. No rows could also mean that access ended.
    func requireReader(_ facilityID: UUID) async throws {
        let member = try await query(InventoryQueries.readableFacility(facilityID: facilityID, subjectID: subjectID,
            sessionHash: sessionHash, origin: origin))
        guard try await !member.collect().isEmpty else { throw InventoryError.notAvailable }
    }

    private func block(facilityID: UUID, id: UUID) async throws -> InventoryBlock {
        guard let block = try await readBlocks(facilityID: facilityID, id: id).first else { throw InventoryError.notAvailable }
        return block
    }

    private func readBlocks(facilityID: UUID, id: UUID? = nil, requestID: UUID? = nil, interval: InventoryInterval? = nil,
                            after: UUID? = nil, limit: Int = 1) async throws -> [InventoryBlock] {
        let rows = try await query(InventoryQueries.inventoryBlocks(facilityID: facilityID, blockID: id, requestID: requestID,
            startsAt: interval?.startsAt, endsAt: interval?.endsAt, after: after, subjectID: subjectID, sessionHash: sessionHash,
            origin: origin, limit: limit)).collect()
        return try rows.map { source in
            let row = try InventoryQueries.InventoryBlocksRow(row: source)
            var registration: InventoryBlock.Registration?
            if let requestID = row.requestID {
                guard let userID = row.registeredBy, let reason = row.reason.flatMap(InventoryBlockReason.init(rawValue:)),
                      let recordedAt = row.registeredAt else { throw InventoryError.unavailable }
                registration = .init(requestID: requestID, userID: userID, reason: reason, recordedAt: recordedAt)
            }
            return .init(facilityID: row.facilityID, id: row.id, resourceID: row.resourceID,
                         interval: try .init(startsAt: row.startsAt, endsAt: row.endsAt), registration: registration,
                         release: row.releasedAt.map { .init(releasedAt: $0, userID: row.releasedBy, recordedAt: row.releaseRecordedAt) })
        }
    }
}
