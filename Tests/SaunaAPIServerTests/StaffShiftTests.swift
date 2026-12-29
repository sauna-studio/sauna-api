import Foundation
import Logging
import PostgresNIO
import SaunaAPIDatabase
@testable import SaunaAPIIdentity
import Testing

private let day = Date(timeIntervalSince1970: 4_102_444_800) // 2100-01-01T00:00:00Z

private func hours(_ start: Double, _ end: Double, from base: Date = day) throws -> InventoryInterval {
    try .init(startsAt: base.addingTimeInterval(start * 3600), endsAt: base.addingTimeInterval(end * 3600))
}

private func rejects<Value>(_ expected: InventoryError, _ operation: () async throws -> Value) async {
    do { _ = try await operation(); Issue.record("Expected a rejected staff operation") }
    catch { #expect(error as? InventoryError == expected) }
}

private extension FacilityHTTPFixture {
    var staffID: UUID { staff.session.subject.userID }

    func service(_ grant: SessionGrant) -> InventoryService { .init(client: pool, token: grant.token, relyingParty: .staff) }

    func register(_ interval: InventoryInterval, _ category: StaffLeaveCategory? = nil, for person: UUID? = nil,
                  request: UUID = UUID(), as grant: SessionGrant? = nil) async throws -> StaffShift {
        let grant = grant ?? manager
        return try await service(grant).registerStaffShift(facilityID: facilityA, personID: person ?? staffID,
            plan: .init(interval: interval, leaveCategory: category), requestID: request, csrfToken: grant.session.csrfToken)
    }

    func change(_ shift: StaffShift, _ interval: InventoryInterval, _ category: StaffLeaveCategory? = nil, revision: Int? = nil,
                as grant: SessionGrant? = nil) async throws -> StaffShift {
        let grant = grant ?? manager
        return try await service(grant).changeStaffShift(facilityID: facilityA, id: shift.id,
            to: .init(interval: interval, leaveCategory: category), revision: revision ?? shift.revision ?? 0, csrfToken: grant.session.csrfToken)
    }

    func cancel(_ shift: StaffShift, revision: Int? = nil, as grant: SessionGrant? = nil) async throws -> StaffShift {
        let grant = grant ?? manager
        return try await service(grant).cancelStaffShift(facilityID: facilityA, id: shift.id, revision: revision ?? shift.revision ?? 0,
                                                         csrfToken: grant.session.csrfToken)
    }

    func list(_ grant: SessionGrant, _ interval: InventoryInterval? = nil, after: StaffShiftCursor? = nil, limit: Int = 100) async throws
        -> (shifts: [StaffShift], next: StaffShiftCursor?) {
        try await service(grant).staffShifts(facilityID: facilityA, overlapping: interval ?? hours(-24, 24 * 30), after: after, limit: limit)
    }

    func execute(_ query: PostgresQuery) async throws { _ = try await pool.query(query).collect() }

    func awaitWaiter(for pid: Int32) async throws {
        var waiting = false
        let deadline = ContinuousClock.now + .seconds(5)
        while !waiting && ContinuousClock.now < deadline {
            for try await value in try await pool.query("SELECT EXISTS (SELECT FROM pg_stat_activity WHERE \(pid)=ANY(pg_blocking_pids(pid)))").decode(Bool.self) { waiting = value }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(waiting)
    }

    func counts() async throws -> [Int] {
        var result: [Int] = []
        for try await (shifts, changes) in try await pool.query("""
            SELECT (SELECT count(*) FROM public.staff_shifts WHERE facility_id=\(facilityA)),
                   (SELECT count(*) FROM public.staff_shift_changes WHERE facility_id=\(facilityA))
            """).decode((Int, Int).self) { result = [shifts, changes] }
        return result
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
struct StaffShiftTests {
    @Test func staffSeeEveryoneButOnlyManagersDecideAndReadLeaveCategories() async throws {
        try await withFacilityHTTPFixture { f in
            let work = try await f.register(hours(9, 17))
            let leave = try await f.register(hours(0, 24), .special, for: f.managerID)
            let own = try await f.register(hours(24, 48), .paid)
            #expect(work.kind == .work && work.revision == 1 && work.isMember && !work.isCancelled && work.name == nil)
            #expect(leave.kind == .leave(.special))
            _ = try await f.service(f.manager).setStaffName(facilityID: f.facilityA, personID: f.staffID, to: StaffName("佐藤"), revision: 0,
                                                            csrfToken: f.manager.session.csrfToken)

            let managed = try await f.list(f.manager).shifts
            #expect(managed.map(\.id) == [leave.id, work.id, own.id] && managed.map(\.name) == [nil, "佐藤", "佐藤"])
            #expect(managed.map(\.kind) == [.leave(.special), .work, .leave(.paid)])
            let seen = try await f.list(f.staff).shifts
            #expect(seen.map(\.kind) == [.leave(nil), .work, .leave(.paid)] && seen.map(\.id) == managed.map(\.id))
            // A number that grows would tell staff that a colleague's leave was edited.
            #expect(managed.map(\.revision) == [1, 1, 1] && seen.map(\.revision) == [nil, nil, nil])

            await rejects(.notAvailable) { try await f.register(hours(50, 51), as: f.staff) }
            await rejects(.notAvailable) { try await f.change(work, hours(10, 17), as: f.staff) }
            await rejects(.notAvailable) { try await f.cancel(work, as: f.staff) }
            await rejects(.notAvailable) { try await f.service(f.staff).staffMembers(facilityID: f.facilityA) }
            await rejects(.notAvailable) { try await f.service(f.staff).staffShiftChanges(facilityID: f.facilityA, id: work.id) }
            // The owner of the other facility learns nothing, not even with a known ID.
            await rejects(.notAvailable) { try await f.list(f.owner) }
            await rejects(.notAvailable) { try await f.cancel(work, as: f.owner) }
            await rejects(.notAvailable) { try await f.register(hours(50, 51), as: f.owner) }
            await rejects(.notAvailable) { try await f.register(hours(50, 51), for: f.owner.session.subject.userID) }
            await #expect(throws: AuthenticationError.self) { try await f.list(f.customer) }
            await #expect(throws: AuthenticationError.self) {
                try await f.service(f.manager).cancelStaffShift(facilityID: f.facilityA, id: work.id, revision: 1, csrfToken: f.staff.session.csrfToken)
            }
            let stored = try await f.counts()
            #expect(stored == [3, 3])
        }
    }

    @Test func aRepeatedRegistrationReturnsTheEntryEvenAfterItChanged() async throws {
        try await withFacilityHTTPFixture { f in
            let request = UUID(), period = try hours(9, 17)
            let first = try await f.register(period, request: request)
            let repeated = try await f.register(period, request: request)
            #expect(repeated == first)
            let moved = try await f.change(first, hours(10, 18))
            let afterChange = try await f.register(period, request: request)
            #expect(afterChange == moved)
            // The time is taken again by another entry. The retry still finds its own.
            let cancelled = try await f.cancel(moved)
            #expect(cancelled.isCancelled && cancelled.revision == 3)
            _ = try await f.register(period)
            let afterCancel = try await f.register(period, request: request)
            #expect(afterCancel == cancelled)
            await rejects(.conflict) { try await f.register(hours(9, 16), request: request) }
            try await f.execute("UPDATE public.facility_memberships SET role='staff' WHERE facility_id=\(f.facilityA) AND user_id=\(f.managerID)")
            await rejects(.notAvailable) { try await f.register(period, request: request) }
            try await f.execute("UPDATE public.facility_memberships SET role='manager' WHERE facility_id=\(f.facilityA) AND user_id=\(f.managerID)")
            await rejects(.conflict) { try await f.register(period, .paid, request: request) }
            await rejects(.conflict) { try await f.register(period, for: f.managerID, request: request) }
            let stored = try await f.counts()
            #expect(stored == [2, 4])

            let history = try await f.service(f.manager).staffShiftChanges(facilityID: f.facilityA, id: first.id)
            #expect(history.changes.map(\.revision) == [3, 2, 1] && history.changes.map(\.isCancelled) == [true, false, false])
            let recorded = try [hours(10, 18), hours(10, 18), period]
            #expect(history.changes.map(\.interval) == recorded && history.next == nil)
            #expect(history.changes.allSatisfy { $0.changedBy == f.managerID && $0.changedByName == nil })
            let page = try await f.service(f.manager).staffShiftChanges(facilityID: f.facilityA, id: first.id, before: 3, limit: 1)
            #expect(page.changes.map(\.revision) == [2] && page.next == 2)
        }
    }

    @Test func entriesOfOnePersonNeverOverlapAndStaleChangesAreRefused() async throws {
        try await withFacilityHTTPFixture { f in
            let work = try await f.register(hours(9, 17))
            let evening = try await f.register(hours(17, 20))
            _ = try await f.register(hours(9, 17), for: f.managerID)
            await rejects(.conflict) { try await f.register(hours(16, 18)) }
            await rejects(.conflict) { try await f.register(hours(0, 24), .paid) }
            await rejects(.conflict) { try await f.change(evening, hours(16, 20)) }
            let unchanged = try await f.change(evening, hours(17, 20))
            #expect(unchanged == evening)
            let later = try await f.change(evening, hours(18, 20))
            #expect(later.revision == 2)
            await rejects(.conflict) { try await f.change(evening, hours(19, 20)) }
            await rejects(.conflict) { try await f.cancel(evening) }
            await rejects(.invalidInput) { try await f.change(later, hours(18, 20), .paid) }
            _ = try await f.cancel(work)
            await rejects(.conflict) { try await f.cancel(work, revision: 2) }
            await rejects(.conflict) { try await f.change(work, hours(9, 10), revision: 2) }
            let leave = try await f.register(hours(0, 18), .paid)
            let recategorized = try await f.change(leave, hours(0, 18), .other).kind
            #expect(recategorized == .leave(.other))
            await rejects(.notAvailable) {
                try await f.service(f.manager).cancelStaffShift(facilityID: f.facilityA, id: UUID(), revision: 1, csrfToken: f.manager.session.csrfToken)
            }
        }
    }

    @Test func onlyEntriesThatAreNotOverCanBeWritten() async throws {
        try await withFacilityHTTPFixture { f in
            let now = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.down) * 60)
            await rejects(.invalidInput) { try await f.register(hours(-2, -1, from: now)) }
            let running = try await f.register(hours(-2, 2, from: now))
            await rejects(.conflict) { try await f.change(running, hours(-1, 2, from: now)) }
            await rejects(.invalidInput) { try await f.change(running, hours(-2, -1, from: now)) }
            let longer = try await f.change(running, hours(-2, 3, from: now))
            #expect(longer.revision == 2)
            try await f.execute("UPDATE public.staff_shifts SET starts_at=starts_at-interval '6 hours',ends_at=ends_at-interval '6 hours' WHERE facility_id=\(f.facilityA) AND id=\(running.id)")
            await rejects(.conflict) { try await f.cancel(longer) }
            // Its start stays the same, so only the end that has passed can refuse this.
            await rejects(.conflict) { try await f.change(longer, hours(-8, 2, from: now)) }
            let stored = try await f.counts()
            #expect(stored == [1, 2])
        }
    }

    @Test func entriesOfADepartedMemberCanOnlyBeCancelledByManagers() async throws {
        try await withFacilityHTTPFixture { f in
            let left = try await f.register(hours(9, 17), for: f.managerID)
            // A second manager stays, so that somebody can clean up.
            try await f.execute("UPDATE public.facility_memberships SET role='owner' WHERE facility_id=\(f.facilityA) AND user_id=\(f.staffID)")
            try await f.execute("UPDATE public.facility_memberships SET status='revoked' WHERE facility_id=\(f.facilityA) AND user_id=\(f.managerID)")
            let memberships = try await f.list(f.staff).shifts.map(\.isMember)
            #expect(memberships == [false])
            let remaining = try await f.service(f.staff).staffMembers(facilityID: f.facilityA).members.map(\.personID)
            #expect(remaining == [f.staffID])
            await rejects(.notAvailable) { try await f.list(f.manager) }
            await rejects(.conflict) { try await f.change(left, hours(10, 17), as: f.staff) }
            await rejects(.notAvailable) { try await f.register(hours(20, 21), for: f.managerID, as: f.staff) }
            await rejects(.notAvailable) {
                try await f.service(f.staff).setStaffName(facilityID: f.facilityA, personID: f.managerID, to: StaffName("山田"), revision: 0,
                                                          csrfToken: f.staff.session.csrfToken)
            }
            try await f.execute("UPDATE public.facility_memberships SET role='staff' WHERE facility_id=\(f.facilityA) AND user_id=\(f.staffID)")
            let hidden = try await f.list(f.staff).shifts.isEmpty
            #expect(hidden)
            try await f.execute("UPDATE public.facility_memberships SET role='owner' WHERE facility_id=\(f.facilityA) AND user_id=\(f.staffID)")
            let removed = try await f.cancel(left, as: f.staff).isCancelled
            #expect(removed)
        }
    }

    @Test func simultaneousRegistrationsTakeTurnsAndExactlyOneWins() async throws {
        try await withFacilityHTTPFixture { f in
            for round in 0..<5 {
                let results = await withTaskGroup(of: InventoryError?.self) { group in
                    for index in 0..<6 {
                        group.addTask {
                            do { _ = try await f.register(hours(Double(round * 24), Double(round * 24 + 6 + index))); return nil }
                            catch { return error as? InventoryError ?? .unavailable }
                        }
                    }
                    return await group.reduce(into: [InventoryError?]()) { $0.append($1) }
                }
                #expect(results.filter { $0 == nil }.count == 1 && results.compactMap { $0 }.allSatisfy { $0 == .conflict })
            }
            let stored = try await f.counts()
            #expect(stored == [5, 5])
        }
    }

    @Test func oneRequestCannotRegisterTwoPeopleAtOnce() async throws {
        try await withFacilityHTTPFixture { f in
            for round in 0..<5 {
                let request = UUID(), period = try hours(Double(round), Double(round + 1))
                let results = await withTaskGroup(of: InventoryError?.self) { group in
                    for person in [f.staffID, f.managerID] {
                        group.addTask {
                            do { _ = try await f.register(period, for: person, request: request); return nil }
                            catch { return error as? InventoryError ?? .unavailable }
                        }
                    }
                    return await group.reduce(into: [InventoryError?]()) { $0.append($1) }
                }
                #expect(results.filter { $0 == nil }.count == 1 && results.compactMap { $0 } == [.conflict])
            }
            let stored = try await f.counts()
            #expect(stored == [5, 5])
        }
    }

    /// The write itself waits here, so its own conditions were already met. Only the last check can notice.
    @Test func accessThatEndsDuringTheWriteUndoesIt() async throws {
        try await withFacilityHTTPFixture { f in
            let kept = try await f.register(hours(9, 17), for: f.managerID), request = UUID()
            let logger = Logger(label: "StaffShift") { _ in SwiftLogNoOpLogHandler() }
            let failure = try await withThrowingTaskGroup(of: InventoryError?.self) { group in
                do {
                    try await f.pool.withTransaction(logger: logger) { blocker in
                        var pid: Int32 = 0
                        for try await value in try await blocker.query("SELECT pg_backend_pid()", logger: logger).decode(Int32.self) { pid = value }
                        let shift = UUID()
                        _ = try await blocker.query("INSERT INTO public.staff_shifts(facility_id,id,user_id,kind,starts_at,ends_at) SELECT facility_id,\(shift),user_id,kind,starts_at+interval '1 day',ends_at+interval '1 day' FROM public.staff_shifts WHERE id=\(kept.id)", logger: logger).collect()
                        _ = try await blocker.query("INSERT INTO public.staff_shift_changes(facility_id,shift_id,revision,request_id,user_id,starts_at,ends_at,cancelled) SELECT facility_id,id,1,\(request),user_id,starts_at,ends_at,false FROM public.staff_shifts WHERE id=\(shift)", logger: logger).collect()
                        group.addTask {
                            do { _ = try await f.register(hours(20, 21), request: request); return nil }
                            catch { return error as? InventoryError ?? .unavailable }
                        }
                        try await f.awaitWaiter(for: pid)
                        try await f.execute("UPDATE public.facility_memberships SET role='staff' WHERE facility_id=\(f.facilityA) AND user_id=\(f.managerID)")
                        throw CancellationError()
                    }
                } catch let error as PostgresTransactionError where error.closureError is CancellationError {}
                return try await group.next() ?? nil
            }
            #expect(failure == .notAvailable)
            let stored = try await f.counts()
            #expect(stored == [1, 1])
        }
    }

    @Test func accessThatEndsDuringTheWaitStopsTheWrite() async throws {
        try await withFacilityHTTPFixture { f in
            let kept = try await f.register(hours(9, 17))
            let logger = Logger(label: "StaffShift") { _ in SwiftLogNoOpLogHandler() }
            // The last two prove the check right after the wait. The change is stale, which only a manager may learn.
            for operation in 0..<5 {
                let failure = try await withThrowingTaskGroup(of: InventoryError?.self) { group in
                    try await f.pool.withTransaction(logger: logger) { blocker in
                        var pid: Int32 = 0
                        for try await value in try await blocker.query("""
                            SELECT pg_backend_pid() FROM pg_advisory_xact_lock(hashtextextended(\(f.facilityA)::uuid::text || ':' || \(f.staffID)::uuid::text,320))
                            """, logger: logger).decode(Int32.self) { pid = value }
                        // A hold keeps the facility locked for a while. Entries must not wait for it.
                        _ = try await blocker.query("SELECT 1 FROM public.facilities WHERE id=\(f.facilityA) FOR UPDATE", logger: logger).collect()
                        _ = try await f.register(hours(Double(operation), Double(operation + 1)), for: f.managerID)
                        group.addTask {
                            do {
                                switch operation {
                                case 0: _ = try await f.register(hours(20, 21))
                                case 1: _ = try await f.change(kept, hours(10, 17))
                                case 2: _ = try await f.cancel(kept)
                                default: _ = try await f.change(kept, hours(10, 17), revision: 9)
                                }
                                return nil
                            } catch { return error as? InventoryError ?? .unavailable }
                        }
                        try await f.awaitWaiter(for: pid)
                        if operation == 4 {
                            try await f.execute("UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE token_hash=\(f.manager.token.digest)")
                        } else {
                            try await f.execute("UPDATE public.facility_memberships SET role='staff' WHERE facility_id=\(f.facilityA) AND user_id=\(f.managerID)")
                        }
                    }
                    return try await group.next() ?? nil
                }
                #expect(failure == .notAvailable)
                try await f.execute("UPDATE public.facility_memberships SET role='manager' WHERE facility_id=\(f.facilityA) AND user_id=\(f.managerID)")
                try await f.execute("UPDATE public.auth_sessions SET revoked_at=NULL WHERE token_hash=\(f.manager.token.digest)")
            }
            let stored = try await f.counts()
            #expect(stored == [6, 6])
            let keptEntry = try await f.list(f.manager).shifts.contains(kept)
            #expect(keptEntry)
        }
    }

    @Test func aPeriodIsReadInPagesOrderedByStart() async throws {
        try await withFacilityHTTPFixture { f in
            var expected: [UUID] = []
            for index in 0..<5 { expected.append(try await f.register(hours(Double(index * 2), Double(index * 2 + 2))).id) }
            _ = try await f.cancel(f.register(hours(20, 21)))
            var seen: [UUID] = [], next: StaffShiftCursor?
            repeat {
                let page = try await f.list(f.staff, after: next, limit: 2)
                seen += page.shifts.map(\.id)
                next = page.next
            } while next != nil && seen.count < 10
            #expect(seen == expected)
            // The entry at the end of a page moves away before the next page is read.
            let start = try await f.list(f.staff, limit: 2)
            let moved = try await f.list(f.manager).shifts[1]
            _ = try await f.change(moved, hours(12, 14))
            let rest = try await f.list(f.staff, after: start.next)
            #expect(rest.shifts.map(\.id) == Array(expected[2...]) + [expected[1]])
            _ = try await f.change(moved, hours(2, 4), revision: 2)
            // The end is exclusive on both sides.
            let middle = try await f.list(f.staff, hours(2, 4)).shifts.map(\.id)
            #expect(middle == [expected[1]])
            let nothing = try await f.list(f.staff, hours(10, 11)).shifts.isEmpty
            #expect(nothing)
            await rejects(.invalidInput) { try await f.list(f.staff, hours(0, 24 * 62 + 1)) }
            for limit in [0, 101] { await rejects(.invalidInput) { try await f.list(f.staff, limit: limit) } }
        }
    }

    @Test func namesBelongToOneFacilityAndStaleNamesAreRefused() async throws {
        try await withFacilityHTTPFixture { f in
            func rename(_ text: String, _ revision: Int, _ person: UUID? = nil, as grant: SessionGrant? = nil) async throws -> StaffMember {
                let grant = grant ?? f.manager
                return try await f.service(grant).setStaffName(facilityID: f.facilityA, personID: person ?? f.staffID, to: StaffName(text),
                                                               revision: revision, csrfToken: grant.session.csrfToken)
            }
            let added = try await rename("佐藤", 0)
            #expect(added.personID == f.staffID && added.role == .staff && added.name == "佐藤" && added.nameRevision == 1)
            let sameName = try await rename("佐藤", 1).nameRevision
            #expect(sameName == 1)
            let newName = try await rename("佐藤（受付）", 1).nameRevision
            #expect(newName == 2)
            await rejects(.conflict) { try await rename("鈴木", 1) }
            await rejects(.conflict) { try await rename("鈴木", 0) }
            await rejects(.notAvailable) { try await rename("鈴木", 0, UUID()) }
            await rejects(.notAvailable) { try await rename("鈴木", 2, as: f.staff) }
            await rejects(.notAvailable) { try await rename("鈴木", 2, as: f.owner) }
            let first = try await f.service(f.manager).staffMembers(facilityID: f.facilityA, limit: 1)
            let second = try await f.service(f.manager).staffMembers(facilityID: f.facilityA, after: first.next, limit: 1)
            #expect(Set((first.members + second.members).map(\.name)) == [nil, "佐藤（受付）"] && first.next != nil && second.next == nil)
            let elsewhere = try await f.service(f.manager).staffMembers(facilityID: f.emptyFacility).members.map(\.name)
            #expect(elsewhere == [nil])
        }
    }
}
