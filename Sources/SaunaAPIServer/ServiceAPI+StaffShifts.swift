import Foundation
import SaunaAPIDatabase
import SaunaAPIIdentity
public import SaunaAPIContract

extension ServiceAPI {
    private func staffChange() throws -> (InventoryService, String) {
        let (service, context) = try staffInventory()
        guard let csrf = context.csrfToken else { throw AuthenticationError.rejected }
        return (service, csrf)
    }

    private func shiftPlan(_ start: String, _ end: String, _ category: Components.Schemas.StaffLeaveCategory?) throws -> StaffShiftPlan {
        let category = try category.map { value -> StaffLeaveCategory in
            guard let category = StaffLeaveCategory(rawValue: value.rawValue) else { throw InventoryError.invalidInput }
            return category
        }
        return try .init(interval: .init(startsAt: availabilityMinute(start), endsAt: availabilityMinute(end)), leaveCategory: category)
    }

    public func staffListShifts(_ input: Operations.StaffListShifts.Input) async throws -> Operations.StaffListShifts.Output {
        do {
            let (service, _) = try staffInventory()
            var after: StaffShiftCursor?
            if let id = input.query.after, let start = input.query.afterStartsAt {
                after = try .init(startsAt: availabilityMinute(start), id: CancellationWire.identifier(id))
            }
            let page = try await service.staffShifts(facilityID: CancellationWire.identifier(input.path.facilityID),
                overlapping: .init(startsAt: availabilityMinute(input.query.startsAt), endsAt: availabilityMinute(input.query.endsAt)),
                after: after, limit: input.query.limit ?? 100)
            let next = try page.next.map { Components.Schemas.StaffShiftPosition(after: $0.id.uuidString, afterStartsAt: try minute($0.startsAt)) }
            return .ok(.init(body: .json(.init(shifts: try page.shifts.map(shiftResponse), next: next))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffRegisterShift(_ input: Operations.StaffRegisterShift.Input) async throws -> Operations.StaffRegisterShift.Output {
        do {
            let body: Components.Schemas.StaffShiftRegistration
            switch input.body { case .json(let value): body = value }
            let (service, csrf) = try staffChange()
            // Never read leave with a forgotten category as work.
            guard (body.kind == .leave) == (body.leaveCategory != nil) else { throw InventoryError.invalidInput }
            let shift = try await service.registerStaffShift(facilityID: CancellationWire.identifier(input.path.facilityID),
                personID: CancellationWire.identifier(body.personID), plan: shiftPlan(body.startsAt, body.endsAt, body.leaveCategory),
                requestID: CancellationWire.identifier(input.headers.idempotencyKey), csrfToken: csrf)
            return .ok(.init(body: .json(try shiftResponse(shift))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffChangeShift(_ input: Operations.StaffChangeShift.Input) async throws -> Operations.StaffChangeShift.Output {
        do {
            let body: Components.Schemas.StaffShiftChangeRequest
            switch input.body { case .json(let value): body = value }
            let (service, csrf) = try staffChange()
            let shift = try await service.changeStaffShift(facilityID: CancellationWire.identifier(input.path.facilityID),
                id: CancellationWire.identifier(input.path.shiftID), to: shiftPlan(body.startsAt, body.endsAt, body.leaveCategory),
                revision: body.expectedRevision, csrfToken: csrf)
            return .ok(.init(body: .json(try shiftResponse(shift))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffCancelShift(_ input: Operations.StaffCancelShift.Input) async throws -> Operations.StaffCancelShift.Output {
        do {
            let body: Components.Schemas.StaffShiftCancellation
            switch input.body { case .json(let value): body = value }
            let (service, csrf) = try staffChange()
            let shift = try await service.cancelStaffShift(facilityID: CancellationWire.identifier(input.path.facilityID),
                id: CancellationWire.identifier(input.path.shiftID), revision: body.expectedRevision, csrfToken: csrf)
            return .ok(.init(body: .json(try shiftResponse(shift))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffListShiftChanges(_ input: Operations.StaffListShiftChanges.Input) async throws -> Operations.StaffListShiftChanges.Output {
        do {
            let (service, _) = try staffInventory()
            let page = try await service.staffShiftChanges(facilityID: CancellationWire.identifier(input.path.facilityID),
                id: CancellationWire.identifier(input.path.shiftID), before: input.query.before, limit: input.query.limit ?? 100)
            let changes = try page.changes.map { change -> Components.Schemas.StaffShiftChange in
                .init(revision: change.revision, changedBy: change.changedBy.uuidString, changedByName: change.changedByName,
                      leaveCategory: try change.leaveCategory.map(categoryResponse), startsAt: try minute(change.interval.startsAt),
                      endsAt: try minute(change.interval.endsAt), cancelled: change.isCancelled, recordedAt: try recordedInstant(change.recordedAt))
            }
            return .ok(.init(body: .json(.init(changes: changes, next: page.next))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffListMembers(_ input: Operations.StaffListMembers.Input) async throws -> Operations.StaffListMembers.Output {
        do {
            let (service, _) = try staffInventory()
            let page = try await service.staffMembers(facilityID: CancellationWire.identifier(input.path.facilityID),
                after: input.query.after.map { try CancellationWire.identifier($0) }, limit: input.query.limit ?? 100)
            return .ok(.init(body: .json(.init(members: try page.members.map(memberResponse), next: page.next?.uuidString))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffSetMemberName(_ input: Operations.StaffSetMemberName.Input) async throws -> Operations.StaffSetMemberName.Output {
        do {
            let body: Components.Schemas.StaffMemberNameRequest
            switch input.body { case .json(let value): body = value }
            let (service, csrf) = try staffChange()
            let member = try await service.setStaffName(facilityID: CancellationWire.identifier(input.path.facilityID),
                personID: CancellationWire.identifier(input.path.personID), to: StaffName(body.name), revision: body.expectedRevision, csrfToken: csrf)
            return .ok(.init(body: .json(try memberResponse(member))))
        } catch { throw inventoryHTTPError(error) }
    }

    private func minute(_ date: Date) throws -> String {
        try CancellationWire.firstUseAt(Int64((date.timeIntervalSince1970 * 1_000_000).rounded()))
    }

    private func categoryResponse(_ category: StaffLeaveCategory) throws -> Components.Schemas.StaffLeaveCategory {
        guard let value = Components.Schemas.StaffLeaveCategory(rawValue: category.rawValue) else { throw InventoryError.unavailable }
        return value
    }

    private func shiftResponse(_ shift: StaffShift) throws -> Components.Schemas.StaffShift {
        var kind = Components.Schemas.StaffShift.KindPayload.work
        var category: Components.Schemas.StaffLeaveCategory?
        if case .leave(let value) = shift.kind {
            kind = .leave
            category = try value.map(categoryResponse)
        }
        return .init(id: shift.id.uuidString, personID: shift.personID.uuidString, name: shift.name, currentMember: shift.isMember, kind: kind,
                     leaveCategory: category, startsAt: try minute(shift.interval.startsAt), endsAt: try minute(shift.interval.endsAt),
                     cancelled: shift.isCancelled, revision: shift.revision)
    }

    private func memberResponse(_ member: StaffMember) throws -> Components.Schemas.StaffMember {
        guard let role = Components.Schemas.StaffMember.RolePayload(rawValue: member.role.rawValue) else { throw InventoryError.unavailable }
        return .init(personID: member.personID.uuidString, role: role, name: member.name, nameRevision: member.nameRevision)
    }
}
