import Foundation
import Testing
@testable import SaunaAPIDatabase

struct HoldAllocationTests {
    private let facility = UUID()
    private let a = UUID(), b = UUID(), c = UUID()

    private func line(_ kind: ProductKind, people: Int = 2, tents: Int = 0,
                      start: Int = 0, end: Int = 60) throws -> BookingQuote {
        let base = Date(timeIntervalSince1970: 4_102_444_800)
        let interval = try InventoryInterval(startsAt: base.addingTimeInterval(TimeInterval(start) * 60),
                                             endsAt: base.addingTimeInterval(TimeInterval(end) * 60))
        let request = BookingRequest(interval: interval, people: people, tents: tents)
        return BookingQuote(facilityID: facility, productID: UUID(), kind: kind, request: request,
                            currency: "JPY", unitPriceMinor: 100, units: 1, totalMinor: 100,
                            issuedAt: base.addingTimeInterval(-600), expiresAt: base)
    }

    private func room(_ id: UUID, capacity: Int = 4, occupied: Set<Int> = []) -> HoldCandidate {
        HoldCandidate(resourceID: id, capacity: capacity, occupiedSeats: occupied)
    }

    @Test func overlappingWholeProductsBacktrackToTheOnlyFeasibleFirstResource() throws {
        let items = try (0..<3).map { _ in try line(.privateSauna) }
        let result = try HoldAllocation.plan(items: items, candidates: [
            [room(a), room(b)], [room(a), room(c)], [room(a), room(c)]
        ])
        #expect(result.map(\.position) == [0, 1, 2])
        #expect(result.first?.resourceID == b)
        #expect(Set(result.map(\.resourceID)) == [a, b, c])
        #expect(result.allSatisfy { $0.seat == nil })
    }

    @Test func differentSharedProductsUseDistinctSeatsForTheFullInterval() throws {
        let first = try line(.sharedSauna)
        let second = try line(.sharedSauna, start: 59, end: 119)
        let result = try HoldAllocation.plan(items: [first, second], candidates: [
            [room(a, occupied: [1]), room(b, occupied: [1, 2, 3])], [room(a, occupied: [0, 3])]
        ])
        #expect(result.map(\.position) == [0, 0, 1, 1])
        let seats = result.filter { $0.resourceID == a }.compactMap(\.seat)
        #expect(Set(seats).count == seats.count)
        #expect(result.filter { $0.position == 1 }.compactMap(\.seat) == [1, 2])
        #expect(!result.contains { $0.position == 0 && $0.resourceID == a && $0.seat == 1 })
    }

    @Test func aWholeResourceExcludesEverySeatExceptForAdjacentVisits() throws {
        let exclusive = try line(.privateSauna)
        let adjacent = try line(.sharedSauna, start: 60, end: 120)
        let overlap = try line(.sharedSauna, start: 59, end: 120)
        let options = [[room(a)], [room(a)]]
        let result = try HoldAllocation.plan(items: [exclusive, adjacent], candidates: options)
        #expect(result.map(\.seat) == [nil, 0, 1])
        for items in [[exclusive, overlap], [overlap, exclusive]] {
            #expect(throws: InventoryError.conflict) {
                try HoldAllocation.plan(items: items, candidates: options)
            }
        }
        #expect(throws: InventoryError.conflict) {
            try HoldAllocation.plan(items: [exclusive], candidates: [[room(a, occupied: [3])]])
        }
    }

    @Test func tentsUsePhysicalUnitsAcrossBothKindsAndFailAsAGroup() throws {
        let day = try line(.dayTent, tents: 2)
        let stay = try line(.overnightTent, tents: 1, end: 1_440)
        let result = try HoldAllocation.plan(items: [day, stay], candidates: [
            [room(a), room(b), room(c)], [room(a)]
        ])
        #expect(result.map(\.resourceID) == [b, c, a])
        #expect(result.allSatisfy { $0.seat == nil })
        #expect(throws: InventoryError.conflict) {
            try HoldAllocation.plan(items: [day, stay], candidates: [[room(a), room(b)], [room(a)]])
        }
    }

    @Test func severalOverlappingSharedLinesCanReassignEarlierSeats() throws {
        let items = try (0..<3).map { _ in try line(.sharedSauna, people: 1) }
        let options = [[room(a, occupied: [2, 3])], [room(a, occupied: [1, 3])], [room(a, occupied: [1, 3])]]
        let result = try HoldAllocation.plan(items: items, candidates: options)
        #expect(result.map(\.seat) == [1, 0, 2])
    }

    @Test func hugeCapacityNeverRequiresEnumeratingTheEntireSeatRange() throws {
        let large = try line(.sharedSauna, people: 256)
        let options = [room(a, capacity: Int(Int32.max), occupied: [0, 2])]
        let result = try HoldAllocation.plan(items: [large], candidates: [options])
        #expect(result.count == 256)
        #expect(result.first?.seat == 1)
        #expect(result.last?.seat == 257)
        for items in try [[large, line(.sharedSauna, people: Int.max)], [line(.dayTent, tents: 257)]] {
            #expect(throws: InventoryError.conflict) {
                try HoldAllocation.plan(items: items, candidates: items.map { _ in options })
            }
        }
    }

    @Test func brokenCandidateDataCannotMultiplyCapacityOrReportSoldOut() throws {
        let item = try line(.sharedSauna)
        for options in [[room(a), room(a)], [room(a, occupied: [-1])], [room(a, occupied: [4])]] {
            #expect(throws: InventoryError.unavailable) {
                try HoldAllocation.plan(items: [item], candidates: [options])
            }
        }
        #expect(throws: InventoryError.unavailable) {
            try HoldAllocation.plan(items: [item, item], candidates: [[room(a)], [room(a, capacity: 2)]])
        }
        #expect(throws: InventoryError.conflict) {
            try HoldAllocation.plan(items: [item], candidates: [[room(a, occupied: [0, 1, 2])]])
        }
    }

    @Test func boundedSearchFailsClosedWhenBranchingExceedsItsBudget() throws {
        let items = try (0..<11).map { _ in try line(.privateSauna) }
        let rooms = (0..<10).map { _ in room(UUID()) }
        var options = items.map { _ in rooms }
        // A solution exists only if the first line selects its last option.
        options[0][9] = room(UUID())
        #expect(throws: InventoryError.unavailable) {
            try HoldAllocation.plan(items: items, candidates: options)
        }
    }

    @Test func cancellationStopsSearchBeforeAllocating() async throws {
        let item = try line(.sharedSauna)
        let options = [[room(a)]]
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return try HoldAllocation.plan(items: [item], candidates: options)
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
