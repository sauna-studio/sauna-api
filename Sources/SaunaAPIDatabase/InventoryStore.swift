import Foundation
import Logging
import PostgresNIO
import SaunaAPIIdentity

struct InventoryStore: Sendable {
    private let connection: PostgresConnection
    let subjectID: UUID
    let sessionHash: Data
    let origin: String

    init(connection: PostgresConnection, subject: VerifiedSubject, token: AuthSessionToken, party: LocalPasskeyRelyingParty) {
        self.connection = connection
        subjectID = subject.userID
        sessionHash = token.digest
        origin = party.origin
    }

    func createResource(facilityID: UUID, id: UUID, kind: InventoryResourceKind, name: String, capacity: Int) async throws -> InventoryResource {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.unicodeScalars.count <= 200, !name.contains("\0"), (1...Int(Int32.max)).contains(capacity) else {
            throw InventoryError.invalidInput
        }
        let rows = try await query(InventoryQueries.createResource(facilityID: facilityID, id: id, kind: kind.rawValue, name: name, capacity: capacity, subjectID: subjectID, sessionHash: sessionHash, origin: origin))
        return try await resourceRow(rows, as: InventoryQueries.CreateResourceRow.self)
    }

    func resource(facilityID: UUID, id: UUID) async throws -> InventoryResource {
        let rows = try await query(InventoryQueries.resource(facilityID: facilityID, id: id, subjectID: subjectID, sessionHash: sessionHash, origin: origin))
        return try await resourceRow(rows, as: InventoryQueries.ResourceRow.self)
    }

    func lockResource(facilityID: UUID, id: UUID, requireEnabled: Bool) async throws -> InventoryResource {
        let rows = try await query(InventoryQueries.lockResource(facilityID: facilityID, id: id, requireEnabled: requireEnabled, subjectID: subjectID, sessionHash: sessionHash, origin: origin))
        return try await resourceRow(rows, as: InventoryQueries.LockResourceRow.self)
    }

    func setEnabled(facilityID: UUID, id: UUID, enabled: Bool) async throws -> InventoryResource {
        _ = try await lockResource(facilityID: facilityID, id: id, requireEnabled: false)
        // A lock predicate evaluated before waiting is not fresh authorization.
        // This new statement rechecks the session/member after the lock is held.
        let rows = try await query(InventoryQueries.setEnabled(enabled: enabled, facilityID: facilityID, id: id, subjectID: subjectID, sessionHash: sessionHash, origin: origin))
        return try await resourceRow(rows, as: InventoryQueries.SetEnabledRow.self)
    }

    func linkProduct(facilityID: UUID, resourceID: UUID, productID: UUID) async throws {
        _ = try await lockResource(facilityID: facilityID, id: resourceID, requireEnabled: false)
        let rows = try await query(InventoryQueries.linkProduct(facilityID: facilityID, resourceID: resourceID, productID: productID, subjectID: subjectID, sessionHash: sessionHash, origin: origin))
        for try await row in rows { _ = try InventoryQueries.LinkProductRow(row: row); return }
        throw InventoryError.notAvailable
    }

    func allocate(facilityID: UUID, resourceID: UUID, productID: UUID, interval: InventoryInterval, seats: InventorySeats) async throws -> InventoryClaim {
        // Registering a block takes the same facility lock, so neither can miss the other.
        try await lockFacility(facilityID)
        let resource = try await lockResource(facilityID: facilityID, id: resourceID, requireEnabled: true)
        let slot: Int?
        switch seats {
        case .wholeResource: slot = nil
        case .sharedSeat(let value):
            guard value >= 0, value < resource.capacity else { throw InventoryError.invalidInput }
            slot = value
        }
        let rows = try await query(InventoryQueries.allocate(startsAt: interval.startsAt, endsAt: interval.endsAt, slot: slot, slotUpper: slot.map { $0 + 1 }, facilityID: facilityID, resourceID: resourceID, productID: productID, subjectID: subjectID, sessionHash: sessionHash, origin: origin))
        return try await claimRow(rows, as: InventoryQueries.AllocateRow.self)
    }

    func claim(facilityID: UUID, id: UUID) async throws -> InventoryClaim {
        let rows = try await query(InventoryQueries.claim(facilityID: facilityID, id: id, subjectID: subjectID, sessionHash: sessionHash, origin: origin))
        return try await claimRow(rows, as: InventoryQueries.ClaimRow.self)
    }

    func release(facilityID: UUID, id: UUID) async throws -> InventoryClaim {
        // A scoped read finds the lock target; it never substitutes for the
        // mutation's fresh session/member check after acquiring that resource.
        let existing = try await claim(facilityID: facilityID, id: id)
        _ = try await lockResource(facilityID: facilityID, id: existing.resourceID, requireEnabled: false)
        let rows = try await query(InventoryQueries.release(facilityID: facilityID, id: id, resourceID: existing.resourceID, subjectID: subjectID, sessionHash: sessionHash, origin: origin))
        return try await claimRow(rows, as: InventoryQueries.ReleaseRow.self)
    }

    private func resourceRow(_ rows: PostgresRowSequence, as rowType: InventoryQueries.CreateResourceRow.Type) async throws -> InventoryResource {
        for try await source in rows {
            let row = try rowType.init(row: source)
            guard let kind = InventoryResourceKind(rawValue: row.kind) else { throw InventoryError.unavailable }
            return .init(facilityID: row.facilityID,id: row.id,kind: kind,name: row.name,capacity: row.capacity,enabled: row.enabled)
        }
        throw InventoryError.notAvailable
    }
    private func claimRow(_ rows: PostgresRowSequence, as rowType: InventoryQueries.AllocateRow.Type) async throws -> InventoryClaim {
        for try await source in rows {
            let row = try rowType.init(row: source)
            guard let kind = ProductKind(rawValue: row.productKind) else { throw InventoryError.unavailable }
            let seats: InventorySeats
            if kind == .sharedSauna {
                guard let lower = row.seatLower, let upper = row.seatUpper, lower >= 0, upper <= row.resourceCapacity, upper-lower == 1 else {
                    throw InventoryError.unavailable
                }
                seats = .sharedSeat(lower)
            } else {
                guard row.seatLower == nil, row.seatUpper == nil else { throw InventoryError.unavailable }
                seats = .wholeResource
            }
            return .init(facilityID: row.facilityID,id: row.id,productID: row.productID,productKind: kind,resourceID: row.resourceID,
                         capacity: row.resourceCapacity,interval: try .init(startsAt: row.startsAt,endsAt: row.endsAt),seats: seats,releasedAt: row.releasedAt)
        }
        throw InventoryError.notAvailable
    }
    func query(_ query: PostgresQuery) async throws -> PostgresRowSequence {
        try Task.checkCancellation()
        let logger = Logger(label: "SaunaInventory") { _ in SwiftLogNoOpLogHandler() }
        return try await connection.query(query, logger: logger)
    }
}
