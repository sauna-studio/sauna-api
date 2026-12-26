import Foundation
import SaunaAPIDatabase
import SaunaAPIIdentity
public import SaunaAPIContract

extension ServiceAPI {
    private func blockService() throws -> (InventoryService, AuthRequestContext) {
        let (_, context) = try facilityService()
        guard let client = authenticationClient else { throw AuthenticationError.unavailable }
        return (.init(client: client, token: try context.token(), relyingParty: context.relyingParty), context)
    }

    private func blockChange() throws -> (InventoryService, String) {
        let (service, context) = try blockService()
        guard let csrf = context.csrfToken else { throw AuthenticationError.rejected }
        return (service, csrf)
    }

    private func blockPeriod(_ start: String, _ end: String) throws -> InventoryInterval {
        try .init(startsAt: availabilityMinute(start), endsAt: availabilityMinute(end))
    }

    public func staffListInventoryBlocks(_ input: Operations.StaffListInventoryBlocks.Input) async throws
        -> Operations.StaffListInventoryBlocks.Output {
        do {
            let (service, _) = try blockService()
            let page = try await service.blocks(facilityID: CancellationWire.identifier(input.path.facilityID),
                overlapping: blockPeriod(input.query.startsAt, input.query.endsAt),
                after: input.query.after.map { try CancellationWire.identifier($0) }, limit: input.query.limit ?? 100)
            return .ok(.init(body: .json(.init(blocks: try page.blocks.map(blockResponse), next: page.next?.uuidString))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffRegisterInventoryBlock(_ input: Operations.StaffRegisterInventoryBlock.Input) async throws
        -> Operations.StaffRegisterInventoryBlock.Output {
        do {
            let body: Components.Schemas.InventoryBlockRequest
            switch input.body { case .json(let value): body = value }
            let (service, csrf) = try blockChange()
            // Never read a forgotten resource as a closure of the whole facility.
            guard (body.scope == .resource) == (body.resourceID != nil),
                  let reason = InventoryBlockReason(rawValue: body.reason.rawValue) else { throw InventoryError.invalidInput }
            let block = try await service.registerBlock(facilityID: CancellationWire.identifier(input.path.facilityID),
                resourceID: body.resourceID.map { try CancellationWire.identifier($0) },
                interval: blockPeriod(body.startsAt, body.endsAt), reason: reason,
                requestID: CancellationWire.identifier(input.headers.idempotencyKey), csrfToken: csrf)
            return .ok(.init(body: .json(try blockResponse(block))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffReleaseInventoryBlock(_ input: Operations.StaffReleaseInventoryBlock.Input) async throws
        -> Operations.StaffReleaseInventoryBlock.Output {
        do {
            let (service, csrf) = try blockChange()
            let block = try await service.releaseBlock(facilityID: CancellationWire.identifier(input.path.facilityID),
                id: CancellationWire.identifier(input.path.blockID), csrfToken: csrf)
            return .ok(.init(body: .json(try blockResponse(block))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffListAffectedBookings(_ input: Operations.StaffListAffectedBookings.Input) async throws
        -> Operations.StaffListAffectedBookings.Output {
        do {
            let (service, _) = try blockService()
            let page = try await service.blockedBookings(facilityID: CancellationWire.identifier(input.path.facilityID),
                blockID: CancellationWire.identifier(input.path.blockID),
                after: input.query.after.map { try CancellationWire.identifier($0) }, limit: input.query.limit ?? 100)
            return .ok(.init(body: .json(.init(bookings: try page.bookings.map(affectedBooking), next: page.next?.uuidString))))
        } catch { throw inventoryHTTPError(error) }
    }

    /// Leaves out who registered or released the block.
    private func blockResponse(_ block: InventoryBlock) throws -> Components.Schemas.InventoryBlock {
        let registration = try block.registration.map { record in
            guard let reason = Components.Schemas.InventoryBlockReason(rawValue: record.reason.rawValue) else {
                throw InventoryError.unavailable
            }
            return Components.Schemas.InventoryBlockRegistration(reason: reason, recordedAt: try recordedInstant(record.recordedAt))
        }
        let release = try block.release.map { record in
            Components.Schemas.InventoryBlockRelease(releasedAt: try recordedInstant(record.releasedAt),
                                                     recordedAt: try record.recordedAt.map(recordedInstant))
        }
        return .init(id: block.id.uuidString, facilityID: block.facilityID.uuidString,
                     scope: block.resourceID == nil ? .facility : .resource, resourceID: block.resourceID?.uuidString,
                     startsAt: try recordedInstant(block.interval.startsAt), endsAt: try recordedInstant(block.interval.endsAt),
                     registration: registration, release: release)
    }

    private func affectedBooking(_ booking: BlockedBooking) throws -> Components.Schemas.AffectedBooking {
        var hold: Components.Schemas.AffectedHold?
        if let id = booking.holdID {
            guard let state = booking.holdState.flatMap(Components.Schemas.AffectedHold.StatePayload.init(rawValue:)) else {
                throw InventoryError.unavailable
            }
            hold = .init(id: id.uuidString, state: state)
        }
        var reservation: Components.Schemas.AffectedReservation?
        if let id = booking.reservationID {
            guard let status = booking.reservationStatus.flatMap(Components.Schemas.AffectedReservation.StatusPayload.init(rawValue:)) else {
                throw InventoryError.unavailable
            }
            reservation = .init(id: id.uuidString, status: status)
        }
        let allocations = try booking.allocations.map { value -> Components.Schemas.AffectedAllocation in
            guard let kind = Components.Schemas.ProductKind(rawValue: value.productKind.rawValue) else { throw InventoryError.unavailable }
            return .init(productID: value.productID.uuidString, productKind: kind, resourceID: value.resourceID.uuidString,
                         startsAt: try recordedInstant(value.interval.startsAt), endsAt: try recordedInstant(value.interval.endsAt),
                         count: value.count)
        }
        return .init(id: booking.id.uuidString, hold: hold, reservation: reservation,
                     expiresAt: try booking.expiresAt.map(recordedInstant), expired: booking.expired, allocations: allocations)
    }

    private func recordedInstant(_ date: Date) throws -> String {
        // The database allows any finite time. One row beyond four-digit years must not hide the others.
        let seconds = min(max(date.timeIntervalSince1970, -62_135_596_800), 253_402_300_799)
        return try CancellationWire.acceptedAt(Int64((seconds * 1_000_000).rounded()))
    }
}
