public import Foundation
import PostgresNIO
import SaunaAPIIdentity

public enum StaffLeaveCategory: String, Sendable, CaseIterable {
    case paid, special, absence, other
}

public struct StaffMember: Sendable, Equatable {
    public let personID: UUID
    public let role: FacilityRole
    /// Missing until an owner or manager enters one.
    public let name: String?
    public let nameRevision: Int
}

public struct StaffShift: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case work
        /// The category is missing when the reader may not see it.
        case leave(StaffLeaveCategory?)
    }
    public let id: UUID
    public let personID: UUID
    public let name: String?
    /// False once the person no longer belongs to the facility. Only owners and managers see such entries.
    public let isMember: Bool
    public let kind: Kind
    public let interval: InventoryInterval
    public let isCancelled: Bool
    /// The number of the newest change, for owners and managers. Send it back to change or cancel the entry.
    public let revision: Int?
}

/// The position after an entry. It keeps its place even if that entry moves before the next page is read.
public struct StaffShiftCursor: Sendable, Equatable {
    public let startsAt: Date
    public let id: UUID

    /// Entries start on whole minutes within these years. Converting other dates for the database could trap.
    public init(startsAt: Date, id: UUID) throws {
        let seconds = startsAt.timeIntervalSince1970
        guard (946_684_800..<253_402_300_800).contains(seconds), seconds.remainder(dividingBy: 60) == 0 else {
            throw InventoryError.invalidInput
        }
        self.startsAt = startsAt
        self.id = id
    }
}

/// The entry after one change. The preceding revision is the state before it.
public struct StaffShiftChange: Sendable, Equatable {
    public let revision: Int
    public let changedBy: UUID
    /// Their current name at this facility.
    public let changedByName: String?
    public let interval: InventoryInterval
    public let leaveCategory: StaffLeaveCategory?
    public let isCancelled: Bool
    public let recordedAt: Date
}

/// Work, or leave with its category, for one period in whole minutes.
public struct StaffShiftPlan: Sendable, Equatable {
    public let interval: InventoryInterval
    /// Missing for work.
    public let leaveCategory: StaffLeaveCategory?

    public init(interval: InventoryInterval, leaveCategory: StaffLeaveCategory?) throws {
        let limit: TimeInterval = leaveCategory == nil ? 86_400 : 93 * 86_400
        guard [interval.startsAt, interval.endsAt].allSatisfy({ $0.timeIntervalSince1970.remainder(dividingBy: 60) == 0 }),
              interval.endsAt.timeIntervalSince(interval.startsAt) <= limit,
              // Reject dates that a reply could not repeat.
              interval.startsAt.timeIntervalSince1970 >= 946_684_800, interval.endsAt.timeIntervalSince1970 < 253_402_300_800 else {
            throw InventoryError.invalidInput
        }
        self.interval = interval
        self.leaveCategory = leaveCategory
    }
}

extension InventoryService {
    /// Active members, for owners and managers.
    public func staffMembers(facilityID: UUID, after: UUID? = nil, limit: Int = 100) async throws -> (members: [StaffMember], next: UUID?) {
        try await withStore { try await $0.staffMembers(facilityID: facilityID, after: after, limit: limit) }
    }

    /// Applies only to the name that the person saw. Send 0 when there was none.
    public func setStaffName(facilityID: UUID, personID: UUID, to name: StaffName, revision: Int, csrfToken: String) async throws -> StaffMember {
        try token.verifyCSRF(csrfToken)
        return try await withStore { try await $0.setStaffName(facilityID: facilityID, personID: personID, to: name, revision: revision) }
    }

    /// Entries that overlap the period, ordered by start.
    public func staffShifts(facilityID: UUID, overlapping interval: InventoryInterval, after: StaffShiftCursor? = nil, limit: Int = 100) async throws
        -> (shifts: [StaffShift], next: StaffShiftCursor?) {
        try await withStore { try await $0.staffShifts(facilityID: facilityID, overlapping: interval, after: after, limit: limit) }
    }

    /// Keep `requestID` for retries. A repeated request returns the entry as it is now.
    public func registerStaffShift(facilityID: UUID, personID: UUID, plan: StaffShiftPlan, requestID: UUID, csrfToken: String) async throws -> StaffShift {
        try token.verifyCSRF(csrfToken)
        return try await withStore {
            try await $0.registerStaffShift(facilityID: facilityID, personID: personID, plan: plan, requestID: requestID)
        }
    }

    /// Work stays work and leave stays leave. Once the entry has begun, only its end and category can change.
    public func changeStaffShift(facilityID: UUID, id: UUID, to plan: StaffShiftPlan, revision: Int, csrfToken: String) async throws -> StaffShift {
        try token.verifyCSRF(csrfToken)
        return try await withStore { try await $0.changeStaffShift(facilityID: facilityID, id: id, to: plan, revision: revision) }
    }

    /// Cannot be undone.
    public func cancelStaffShift(facilityID: UUID, id: UUID, revision: Int, csrfToken: String) async throws -> StaffShift {
        try token.verifyCSRF(csrfToken)
        return try await withStore { try await $0.cancelStaffShift(facilityID: facilityID, id: id, revision: revision) }
    }

    /// Newest first, for owners and managers. Pass the last revision to read older changes.
    public func staffShiftChanges(facilityID: UUID, id: UUID, before: Int? = nil, limit: Int = 100) async throws
        -> (changes: [StaffShiftChange], next: Int?) {
        try await withStore { try await $0.staffShiftChanges(facilityID: facilityID, id: id, before: before, limit: limit) }
    }
}

extension InventoryStore {
    func staffMembers(facilityID: UUID, after: UUID?, limit: Int) async throws -> (members: [StaffMember], next: UUID?) {
        guard (1...100).contains(limit) else { throw InventoryError.invalidInput }
        let found = try await readMembers(facilityID: facilityID, after: after, limit: limit + 1)
        // A manager is a member, so an empty first page can only mean that access ended.
        try await requireManager(facilityID)
        let listed = Array(found.prefix(limit))
        return (listed, found.count > limit ? listed.last?.personID : nil)
    }

    func setStaffName(facilityID: UUID, personID: UUID, to name: StaffName, revision: Int) async throws -> StaffMember {
        guard (0..<Int(Int32.max)).contains(revision) else { throw InventoryError.invalidInput }
        guard let current = try await readMembers(facilityID: facilityID, personID: personID).first else { throw InventoryError.notAvailable }
        guard current.nameRevision == revision else { throw InventoryError.conflict }
        guard current.name != name.text else { return current }
        let statement = revision == 0
            ? try FacilityQueries.addStaffName(name: name.text, subjectID: subjectID, facilityID: facilityID, personID: personID,
                                               sessionHash: sessionHash, origin: origin)
            : try FacilityQueries.changeStaffName(name: name.text, subjectID: subjectID, facilityID: facilityID, personID: personID,
                                                  expectedRevision: revision, sessionHash: sessionHash, origin: origin)
        let changed = try await query(statement).collect().count == 1
        // The statement may have waited for another change. Check the access again before anything else.
        try await requireManager(facilityID)
        guard let member = try await readMembers(facilityID: facilityID, personID: personID).first else { throw InventoryError.notAvailable }
        guard changed else { throw InventoryError.conflict }
        return member
    }

    func staffShifts(facilityID: UUID, overlapping interval: InventoryInterval, after: StaffShiftCursor?, limit: Int) async throws
        -> (shifts: [StaffShift], next: StaffShiftCursor?) {
        guard (1...100).contains(limit), interval.endsAt.timeIntervalSince(interval.startsAt) <= 62 * 86_400 else {
            throw InventoryError.invalidInput
        }
        let found = try await readShifts(facilityID: facilityID, interval: interval, after: after, limit: limit + 1)
        try await requireReader(facilityID)
        let listed = Array(found.prefix(limit))
        return (listed, found.count > limit ? try listed.last.map { try .init(startsAt: $0.interval.startsAt, id: $0.id) } : nil)
    }

    func registerStaffShift(facilityID: UUID, personID: UUID, plan: StaffShiftPlan, requestID: UUID) async throws -> StaffShift {
        try await lockEntries(facilityID: facilityID, personID: personID)
        // A retry may arrive after the entry was changed, cancelled or over, so look for it first.
        if let source = try await query(FacilityQueries.staffShiftRequest(facilityID: facilityID, requestID: requestID, subjectID: subjectID,
            sessionHash: sessionHash, origin: origin)).collect().first {
            let prior = try FacilityQueries.StaffShiftRequestRow(row: source)
            guard prior.registeredBy == subjectID, prior.personID == personID, prior.startsAt == plan.interval.startsAt,
                  prior.endsAt == plan.interval.endsAt, prior.leaveCategory == plan.leaveCategory?.rawValue else {
                throw InventoryError.conflict
            }
            return try await staffShift(facilityID: facilityID, id: prior.shiftID)
        }
        try await requireFuture(plan.interval.endsAt)
        let id = UUID()
        let rows = try await query(FacilityQueries.registerStaffShift(requestID: requestID, subjectID: subjectID, shiftID: id,
            kind: plan.leaveCategory == nil ? "work" : "leave", startsAt: plan.interval.startsAt, endsAt: plan.interval.endsAt,
            leaveCategory: plan.leaveCategory?.rawValue, facilityID: facilityID, personID: personID, sessionHash: sessionHash, origin: origin))
        guard try await rows.collect().count == 1 else { throw InventoryError.notAvailable }
        try await requireManager(facilityID)
        return try await staffShift(facilityID: facilityID, id: id)
    }

    func changeStaffShift(facilityID: UUID, id: UUID, to plan: StaffShiftPlan, revision: Int) async throws -> StaffShift {
        let current = try await lockShift(facilityID: facilityID, id: id, revision: revision)
        switch (current.kind, plan.leaveCategory) {
        case (.work, nil), (.leave, .some): break
        default: throw InventoryError.invalidInput
        }
        let unchanged: Bool = if case .leave(let category) = current.kind { category == plan.leaveCategory } else { true }
        guard !unchanged || current.interval != plan.interval else { return current }
        try await requireFuture(plan.interval.endsAt)
        let rows = try await query(FacilityQueries.changeStaffShift(expectedRevision: revision, subjectID: subjectID,
            startsAt: plan.interval.startsAt, endsAt: plan.interval.endsAt, leaveCategory: plan.leaveCategory?.rawValue,
            facilityID: facilityID, shiftID: id, sessionHash: sessionHash, origin: origin))
        return try await finish(facilityID: facilityID, id: id, changed: rows.collect().count == 1)
    }

    func cancelStaffShift(facilityID: UUID, id: UUID, revision: Int) async throws -> StaffShift {
        _ = try await lockShift(facilityID: facilityID, id: id, revision: revision)
        let rows = try await query(FacilityQueries.cancelStaffShift(expectedRevision: revision, subjectID: subjectID, facilityID: facilityID,
            shiftID: id, sessionHash: sessionHash, origin: origin))
        return try await finish(facilityID: facilityID, id: id, changed: rows.collect().count == 1)
    }

    func staffShiftChanges(facilityID: UUID, id: UUID, before: Int?, limit: Int) async throws -> (changes: [StaffShiftChange], next: Int?) {
        guard (1...100).contains(limit), before.map({ (1...Int(Int32.max)).contains($0) }) ?? true else { throw InventoryError.invalidInput }
        let rows = try await query(FacilityQueries.staffShiftChanges(facilityID: facilityID, shiftID: id, before: before, subjectID: subjectID,
            sessionHash: sessionHash, origin: origin, limit: limit + 1)).collect()
        try await requireManager(facilityID)
        _ = try await staffShift(facilityID: facilityID, id: id)
        let found = try rows.map { source -> StaffShiftChange in
            let row = try FacilityQueries.StaffShiftChangesRow(row: source)
            return .init(revision: row.revision, changedBy: row.changedBy, changedByName: row.changedByName,
                         interval: try .init(startsAt: row.startsAt, endsAt: row.endsAt),
                         leaveCategory: try category(row.leaveCategory), isCancelled: row.cancelled, recordedAt: row.recordedAt)
        }
        let listed = Array(found.prefix(limit))
        return (listed, found.count > limit ? listed.last?.revision : nil)
    }

    /// Takes a turn among the writers of this person's entries. Access may end during the wait.
    private func lockEntries(facilityID: UUID, personID: UUID) async throws {
        try await requireManager(facilityID)
        _ = try await query(FacilityQueries.lockStaffEntries(facilityID: facilityID, personID: personID)).collect()
        try await requireManager(facilityID)
    }

    private func lockShift(facilityID: UUID, id: UUID, revision: Int) async throws -> StaffShift {
        guard (1..<Int(Int32.max)).contains(revision) else { throw InventoryError.invalidInput }
        try await requireManager(facilityID)
        // The person never changes, so this read can choose the lock.
        try await lockEntries(facilityID: facilityID, personID: staffShift(facilityID: facilityID, id: id).personID)
        let current = try await staffShift(facilityID: facilityID, id: id)
        guard current.revision == revision, !current.isCancelled else { throw InventoryError.conflict }
        return current
    }

    /// The write checks this again.
    private func requireFuture(_ end: Date) async throws {
        guard let clock = try await query(CatalogQueries.cartClock()).collect().first,
              try CatalogQueries.CartClockRow(row: clock).sampledAt < end else { throw InventoryError.invalidInput }
    }

    /// An unchanged entry is over, has begun, or belongs to a person who left.
    private func finish(facilityID: UUID, id: UUID, changed: Bool) async throws -> StaffShift {
        try await requireManager(facilityID)
        guard changed else { throw InventoryError.conflict }
        return try await staffShift(facilityID: facilityID, id: id)
    }

    private func staffShift(facilityID: UUID, id: UUID) async throws -> StaffShift {
        guard let shift = try await readShifts(facilityID: facilityID, id: id).first else { throw InventoryError.notAvailable }
        return shift
    }

    private func readShifts(facilityID: UUID, id: UUID? = nil, interval: InventoryInterval? = nil, after: StaffShiftCursor? = nil,
                            limit: Int = 1) async throws -> [StaffShift] {
        let rows = try await query(FacilityQueries.staffShifts(facilityID: facilityID, subjectID: subjectID, shiftID: id,
            endsAt: interval?.endsAt, startsAt: interval?.startsAt, afterID: after?.id, afterStartsAt: after?.startsAt, sessionHash: sessionHash, origin: origin, limit: limit)).collect()
        return try rows.map { source in
            let row = try FacilityQueries.StaffShiftsRow(row: source)
            let kind: StaffShift.Kind = switch (row.kind, row.leaveCategory) {
            case ("work", nil): .work
            case ("leave", let value): .leave(try category(value))
            default: throw InventoryError.unavailable
            }
            return .init(id: row.id, personID: row.personID, name: row.name, isMember: row.member, kind: kind,
                         interval: try .init(startsAt: row.startsAt, endsAt: row.endsAt), isCancelled: row.cancelled, revision: row.revision)
        }
    }

    private func readMembers(facilityID: UUID, personID: UUID? = nil, after: UUID? = nil, limit: Int = 1) async throws -> [StaffMember] {
        let rows = try await query(FacilityQueries.staffMembers(facilityID: facilityID, personID: personID, after: after, subjectID: subjectID,
            sessionHash: sessionHash, origin: origin, limit: limit)).collect()
        return try rows.map { source in
            let row = try FacilityQueries.StaffMembersRow(row: source)
            guard let role = FacilityRole(rawValue: row.role) else { throw InventoryError.unavailable }
            return .init(personID: row.personID, role: role, name: row.name, nameRevision: row.nameRevision)
        }
    }

    private func category(_ value: String?) throws -> StaffLeaveCategory? {
        guard let value else { return nil }
        guard let category = StaffLeaveCategory(rawValue: value) else { throw InventoryError.unavailable }
        return category
    }
}
