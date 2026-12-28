public import Foundation
import PostgresNIO
import SaunaAPIIdentity

/// A calendar day in Japan, written as `YYYY-MM-DD`. The text sorts by date.
public struct ScheduleDay: Sendable, Hashable, Comparable {
    public let text: String

    /// Accepts real days from 2000 to 2100. Never normalizes a day such as 2027-02-29.
    public init(_ text: String) throws {
        let parts = text.utf8.split(separator: 45, omittingEmptySubsequences: false)
        guard text.utf8.count == 10, parts.map(\.count) == [4, 2, 2],
              parts.allSatisfy({ $0.allSatisfy { (48...57).contains($0) } }),
              let year = Int(text.prefix(4)), let month = Int(text.dropFirst(5).prefix(2)), let day = Int(text.suffix(2)),
              (2000...2100).contains(year), (1...12).contains(month) else { throw InventoryError.invalidInput }
        let leap = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
        let length = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
        guard (1...length).contains(day) else { throw InventoryError.invalidInput }
        self.text = text
    }

    public static func < (left: Self, right: Self) -> Bool { left.text < right.text }
}

/// Minutes from midnight in Japan. The end may be the following midnight.
public struct OpeningHours: Sendable, Equatable {
    public let opensMinute: Int
    public let closesMinute: Int

    public init(opensMinute: Int, closesMinute: Int) throws {
        guard opensMinute >= 0, opensMinute < closesMinute, closesMinute <= 1440 else { throw InventoryError.invalidInput }
        self.opensMinute = opensMinute
        self.closesMinute = closesMinute
    }
}

public struct SalesRule: Sendable, Equatable {
    public let slotMinutes: Int?
    public let checkInMinute: Int?
    public let checkOutMinute: Int?

    public init(slotMinutes: Int? = nil, checkInMinute: Int? = nil, checkOutMinute: Int? = nil) {
        self.slotMinutes = slotMinutes
        self.checkInMinute = checkInMinute
        self.checkOutMinute = checkOutMinute
    }

    /// Each kind of product uses its own fields and no others.
    func fits(_ kind: ProductKind) -> Bool {
        switch kind {
        case .privateSauna, .sharedSauna:
            slotMinutes.map((1...1440).contains) == true && checkInMinute == nil && checkOutMinute == nil
        case .dayTent:
            slotMinutes == nil && checkInMinute == nil && checkOutMinute == nil
        case .overnightTent:
            slotMinutes == nil && checkInMinute.map((0..<1440).contains) == true && checkOutMinute.map((0..<1440).contains) == true
        }
    }
}

public struct ProductSchedule: Sendable, Equatable {
    public let kind: ProductKind
    /// Number of the newest recorded change, or 0. A change must name it.
    public let revision: Int
    public let rule: SalesRule?
    public let today: ScheduleDay
    /// Open days in the requested range. Other days are closed.
    public let days: [ScheduleDay: OpeningHours]
}

public struct ScheduleResult: Sendable, Equatable {
    public let revision: Int
    /// Holds and staff allocations that still overlap the changed days. They stay as they are. Missing if nothing changed.
    public let remainingAllocations: Int?
}

public struct ScheduleChange: Sendable, Equatable {
    public struct Rule: Sendable, Equatable {
        public let previous: SalesRule?
        public let current: SalesRule
    }
    public struct Day: Sendable, Equatable {
        public let day: ScheduleDay
        public let previous: OpeningHours?
        public let current: OpeningHours?
    }
    public let revision: Int
    public let recordedAt: Date
    public let rule: Rule?
    public let days: [Day]
}

extension InventoryService {
    public func schedule(facilityID: UUID, productID: UUID, from: ScheduleDay, through: ScheduleDay) async throws -> ProductSchedule {
        try await withStore { try await $0.schedule(facilityID: facilityID, productID: productID, from: from, through: through).schedule }
    }

    /// Applies everything or nothing. A missing value in `days` closes that day. Reservations are not changed.
    public func changeSchedule(facilityID: UUID, productID: UUID, revision: Int, rule: SalesRule?, days: [ScheduleDay: OpeningHours?],
                               csrfToken: String) async throws -> ScheduleResult {
        try token.verifyCSRF(csrfToken)
        return try await withStore {
            try await $0.changeSchedule(facilityID: facilityID, productID: productID, revision: revision, rule: rule, days: days)
        }
    }

    /// Newest first. A change is never split between pages.
    public func scheduleChanges(facilityID: UUID, productID: UUID, before: Int? = nil, limit: Int = 10) async throws
        -> (changes: [ScheduleChange], next: Int?) {
        try await withStore { try await $0.scheduleChanges(facilityID: facilityID, productID: productID, before: before, limit: limit) }
    }
}

/// The names are the ones that `AppendDayChanges` reads.
private struct DayRecord: Encodable {
    let day: String
    let previousOpens, previousCloses, opens, closes: Int?
}

extension InventoryStore {
    /// Waits for holds and other changes of the product, then checks the person's role again in a new statement.
    func lockProduct(facilityID: UUID, id: UUID) async throws {
        for _ in 0..<2 {
            let locked = try await query(CatalogQueries.lockManagedProduct(facilityID: facilityID, productID: id,
                subjectID: subjectID, sessionHash: sessionHash, origin: origin)).collect()
            guard !locked.isEmpty else { throw InventoryError.notAvailable }
        }
    }

    func schedule(facilityID: UUID, productID: UUID, from: ScheduleDay, through: ScheduleDay) async throws
        -> (schedule: ProductSchedule, offered: Bool) {
        guard let start = instant(from), let end = instant(through), start <= end, end.timeIntervalSince(start) <= 365 * 86_400 else {
            throw InventoryError.invalidInput
        }
        return try await readSchedule(facilityID: facilityID, productID: productID, from: from, through: through)
    }

    private func readSchedule(facilityID: UUID, productID: UUID, from: ScheduleDay, through: ScheduleDay) async throws
        -> (schedule: ProductSchedule, offered: Bool) {
        let rows = try await query(CatalogQueries.productSchedule(firstDay: from.text, lastDay: through.text, facilityID: facilityID,
            productID: productID, subjectID: subjectID, sessionHash: sessionHash, origin: origin)).collect()
            .map(CatalogQueries.ProductScheduleRow.init(row:))
        guard let first = rows.first else { throw InventoryError.notAvailable }
        guard let kind = ProductKind(rawValue: first.kind) else { throw InventoryError.unavailable }
        var days: [ScheduleDay: OpeningHours] = [:]
        for row in rows {
            guard let day = row.day else { continue }
            days[try ScheduleDay(day)] = try hours(row.opensMinute, row.closesMinute)
        }
        let rule = first.hasRule ? SalesRule(slotMinutes: first.slotMinutes, checkInMinute: first.checkInMinute,
                                             checkOutMinute: first.checkOutMinute) : nil
        return (.init(kind: kind, revision: first.revision, rule: rule, today: try .init(first.today), days: days), first.offered)
    }

    func changeSchedule(facilityID: UUID, productID: UUID, revision: Int, rule: SalesRule?,
                        days: [ScheduleDay: OpeningHours?]) async throws -> ScheduleResult {
        guard (0..<Int(Int32.max)).contains(revision), rule != nil || !days.isEmpty, days.count <= 366 else {
            throw InventoryError.invalidInput
        }
        try await lockProduct(facilityID: facilityID, id: productID)
        let ordered = days.keys.sorted()
        let anyDay = try ScheduleDay("2000-01-01")
        let (current, offered) = try await readSchedule(facilityID: facilityID, productID: productID,
                                                        from: ordered.first ?? anyDay, through: ordered.last ?? anyDay)
        guard current.revision == revision else { throw InventoryError.conflict }
        guard ordered.first.map({ $0 >= current.today }) ?? true, rule?.fits(current.kind) ?? true else { throw InventoryError.invalidInput }

        let changedRule = rule == current.rule ? nil : rule
        let changedDays = ordered.filter { days[$0]! != current.days[$0] }
        guard changedRule != nil || !changedDays.isEmpty else { return .init(revision: revision, remainingAllocations: nil) }
        // Opening hours refer to a rule, and a rule refers to the product's conditions.
        let opens = changedDays.contains { days[$0]! != nil }
        guard changedRule == nil || offered, !opens || rule != nil || current.rule != nil else { throw InventoryError.invalidInput }

        let header = try await query(CatalogQueries.appendScheduleChange(expectedRevision: revision, subjectID: subjectID,
            facilityID: facilityID, productID: productID, sessionHash: sessionHash, origin: origin)).collect()
        guard let source = header.first else { throw InventoryError.notAvailable }
        let next = try CatalogQueries.AppendScheduleChangeRow(row: source).revision
        // Each statement checks the person again. Fewer rows than expected mean that access ended.
        func apply(_ statement: PostgresQuery, rows expected: Int) async throws {
            guard try await query(statement).collect().count == expected else { throw InventoryError.notAvailable }
        }
        if let changedRule {
            try await apply(CatalogQueries.appendRuleChange(revision: next, previouslySet: current.rule != nil,
                previousSlot: current.rule?.slotMinutes, previousCheckIn: current.rule?.checkInMinute,
                previousCheckOut: current.rule?.checkOutMinute, slot: changedRule.slotMinutes, checkIn: changedRule.checkInMinute,
                checkOut: changedRule.checkOutMinute, facilityID: facilityID, productID: productID, subjectID: subjectID,
                sessionHash: sessionHash, origin: origin), rows: 1)
            try await apply(CatalogQueries.setSalesRule(slot: changedRule.slotMinutes, checkIn: changedRule.checkInMinute,
                checkOut: changedRule.checkOutMinute, facilityID: facilityID, productID: productID, subjectID: subjectID,
                sessionHash: sessionHash, origin: origin), rows: 1)
        }
        if !changedDays.isEmpty {
            let records = changedDays.map { day in
                DayRecord(day: day.text, previousOpens: current.days[day]?.opensMinute, previousCloses: current.days[day]?.closesMinute,
                          opens: days[day]!?.opensMinute, closes: days[day]!?.closesMinute)
            }
            let closed = records.count { $0.opens == nil }
            try await apply(CatalogQueries.appendDayChanges(revision: next,
                days: String(decoding: JSONEncoder().encode(records), as: UTF8.self), facilityID: facilityID, productID: productID,
                subjectID: subjectID, sessionHash: sessionHash, origin: origin), rows: records.count)
            // The recorded days are the source of the change, so the two cannot differ.
            try await apply(CatalogQueries.closeProductDays(facilityID: facilityID, productID: productID, revision: next,
                subjectID: subjectID, sessionHash: sessionHash, origin: origin), rows: closed)
            try await apply(CatalogQueries.openProductDays(facilityID: facilityID, productID: productID, revision: next,
                subjectID: subjectID, sessionHash: sessionHash, origin: origin), rows: records.count - closed)
        }
        let remaining = try await query(CatalogQueries.remainingAllocations(revision: next, facilityID: facilityID,
            productID: productID, subjectID: subjectID, sessionHash: sessionHash, origin: origin)).collect()
        guard let row = remaining.first else { throw InventoryError.notAvailable }
        let count = Int(try CatalogQueries.RemainingAllocationsRow(row: row).remaining)
        return .init(revision: next, remainingAllocations: count)
    }

    func scheduleChanges(facilityID: UUID, productID: UUID, before: Int?, limit: Int) async throws
        -> (changes: [ScheduleChange], next: Int?) {
        guard (1...10).contains(limit), before.map({ (1...Int(Int32.max)).contains($0) }) ?? true else { throw InventoryError.invalidInput }
        let rows = try await query(CatalogQueries.productScheduleChanges(facilityID: facilityID, productID: productID, before: before,
            subjectID: subjectID, sessionHash: sessionHash, origin: origin, limit: limit + 1)).collect()
            .map(CatalogQueries.ProductScheduleChangesRow.init(row:))
        // No rows could also mean that access ended.
        let anyDay = try ScheduleDay("2000-01-01")
        _ = try await readSchedule(facilityID: facilityID, productID: productID, from: anyDay, through: anyDay)
        var changes: [ScheduleChange] = []
        for row in rows {
            var days: [ScheduleChange.Day] = []
            if let day = row.day {
                days = [.init(day: try .init(day), previous: try hours(row.previousOpensMinute, row.previousClosesMinute),
                              current: try hours(row.opensMinute, row.closesMinute))]
            }
            if let last = changes.last, last.revision == row.revision {
                changes.removeLast()
                days = last.days + days
            }
            let previous = row.previouslySet == true ? SalesRule(slotMinutes: row.previousSlotMinutes,
                checkInMinute: row.previousCheckInMinute, checkOutMinute: row.previousCheckOutMinute) : nil
            let rule = row.changesRule ? ScheduleChange.Rule(previous: previous, current: .init(slotMinutes: row.slotMinutes,
                checkInMinute: row.checkInMinute, checkOutMinute: row.checkOutMinute)) : nil
            changes.append(.init(revision: row.revision, recordedAt: row.recordedAt, rule: rule, days: days))
        }
        let listed = Array(changes.prefix(limit))
        return (listed, changes.count > limit ? listed.last?.revision : nil)
    }

    private func hours(_ opens: Int?, _ closes: Int?) throws -> OpeningHours? {
        guard let opens, let closes else { return nil }
        do { return try .init(opensMinute: opens, closesMinute: closes) } catch { throw InventoryError.unavailable }
    }

    /// Only for measuring the length of a range.
    private func instant(_ day: ScheduleDay) -> Date? {
        try? Date(day.text + "T00:00:00Z", strategy: .iso8601)
    }
}
