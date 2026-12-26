public import Foundation
import PostgresNIO
import SaunaAPIIdentity

public enum FacilityRole: String, Sendable, CaseIterable {
    case owner, manager, staff
}

/// A facility the signed-in person belongs to. The role may change at any time,
/// so every operation still checks it in the database.
public struct StaffFacility: Sendable, Equatable {
    public let id: UUID
    public let name: String
    public let role: FacilityRole
}

extension InventoryService {
    public func facilities(after: UUID? = nil, limit: Int = 100) async throws -> (facilities: [StaffFacility], next: UUID?) {
        try await withStore { try await $0.facilities(after: after, limit: limit) }
    }

    /// Includes disabled resources.
    public func resources(facilityID: UUID, after: UUID? = nil, limit: Int = 100) async throws -> (resources: [InventoryResource], next: UUID?) {
        try await withStore { try await $0.resources(facilityID: facilityID, after: after, limit: limit) }
    }
}

extension InventoryStore {
    func facilities(after: UUID?, limit: Int) async throws -> (facilities: [StaffFacility], next: UUID?) {
        guard (1...100).contains(limit) else { throw InventoryError.invalidInput }
        let rows = try await query(FacilityQueries.staffFacilities(after: after, limit: limit + 1, sessionHash: sessionHash,
            sessionOrigin: origin, subjectID: subjectID)).collect()
        // A person without a facility still has one row. No row means that the session ended.
        guard !rows.isEmpty else { throw AuthenticationError.rejected }
        let found = try rows.compactMap { source -> StaffFacility? in
            let row = try FacilityQueries.StaffFacilitiesRow(row: source)
            guard let id = row.id else { return nil }
            guard let name = row.name, let role = row.role.flatMap(FacilityRole.init(rawValue:)) else { throw InventoryError.unavailable }
            return .init(id: id, name: name, role: role)
        }
        let listed = Array(found.prefix(limit))
        return (listed, found.count > limit ? listed.last?.id : nil)
    }

    func resources(facilityID: UUID, after: UUID?, limit: Int) async throws -> (resources: [InventoryResource], next: UUID?) {
        guard (1...100).contains(limit) else { throw InventoryError.invalidInput }
        let rows = try await query(InventoryQueries.facilityResources(facilityID: facilityID, after: after, subjectID: subjectID,
            sessionHash: sessionHash, origin: origin, limit: limit + 1)).collect()
        try await requireReader(facilityID)
        let found = try rows.map { source -> InventoryResource in
            let row = try InventoryQueries.FacilityResourcesRow(row: source)
            guard let kind = InventoryResourceKind(rawValue: row.kind) else { throw InventoryError.unavailable }
            return .init(facilityID: facilityID, id: row.id, kind: kind, name: row.name, capacity: row.capacity, enabled: row.enabled)
        }
        let listed = Array(found.prefix(limit))
        return (listed, found.count > limit ? listed.last?.id : nil)
    }
}
