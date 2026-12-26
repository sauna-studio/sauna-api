import Foundation
import SaunaAPIDatabase
public import SaunaAPIContract

extension ServiceAPI {
    public func staffListFacilities(_ input: Operations.StaffListFacilities.Input) async throws
        -> Operations.StaffListFacilities.Output {
        do {
            let (service, _) = try staffInventory()
            let page = try await service.facilities(after: input.query.after.map { try CancellationWire.identifier($0) },
                                                    limit: input.query.limit ?? 100)
            let facilities = try page.facilities.map { value -> Components.Schemas.StaffFacility in
                guard let role = Components.Schemas.StaffFacility.RolePayload(rawValue: value.role.rawValue) else {
                    throw InventoryError.unavailable
                }
                return .init(id: value.id.uuidString, name: value.name, role: role)
            }
            return .ok(.init(body: .json(.init(facilities: facilities, next: page.next?.uuidString))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffListResources(_ input: Operations.StaffListResources.Input) async throws
        -> Operations.StaffListResources.Output {
        do {
            let (service, _) = try staffInventory()
            let page = try await service.resources(facilityID: CancellationWire.identifier(input.path.facilityID),
                after: input.query.after.map { try CancellationWire.identifier($0) }, limit: input.query.limit ?? 100)
            let resources = try page.resources.map { value -> Components.Schemas.FacilityResource in
                guard let kind = Components.Schemas.FacilityResource.KindPayload(rawValue: value.kind.rawValue) else {
                    throw InventoryError.unavailable
                }
                return .init(id: value.id.uuidString, kind: kind, name: value.name, capacity: value.capacity, enabled: value.enabled)
            }
            return .ok(.init(body: .json(.init(resources: resources, next: page.next?.uuidString))))
        } catch { throw inventoryHTTPError(error) }
    }
}
