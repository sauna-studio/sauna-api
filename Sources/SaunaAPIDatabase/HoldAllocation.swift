import Foundation

struct HoldCandidate: Sendable {
    let resourceID: UUID
    let capacity: Int
    let occupiedSeats: Set<Int>
}

struct HoldAllocation: Sendable, Equatable {
    let position: Int
    let resourceID: UUID
    let seat: Int?

    static func plan(items: [BookingQuote], candidates: [[HoldCandidate]]) throws -> [HoldAllocation] {
        try Task.checkCancellation()
        guard (1...16).contains(items.count), items.count == candidates.count else {
            throw InventoryError.invalidInput
        }
        var total = 0
        var counts: [Int] = []
        for item in items {
            let count = switch item.kind {
            case .privateSauna: 1
            case .sharedSauna: item.request.people
            case .dayTent, .overnightTent: item.request.tents
            }
            guard count > 0, count <= 256 - total else { throw InventoryError.conflict }
            counts.append(count)
            total += count
        }
        var search = HoldSearch(items: items)
        let options = try items.indices.map { position in
            try search.choices(at: position, candidates: candidates[position], limit: total)
        }
        guard items.indices.allSatisfy({ options[$0].count >= counts[$0] }) else {
            throw InventoryError.conflict
        }
        let order = items.indices.sorted { options[$0].count - counts[$0] < options[$1].count - counts[$1] }
        guard try search.assign(order[...], options: options, counts: counts) else {
            throw InventoryError.conflict
        }
        return search.selected.sorted { $0.position < $1.position }
    }
}

private struct HoldSearch {
    let items: [BookingQuote]
    var selected: [HoldAllocation] = []
    private var capacities: [UUID: Int] = [:]
    // An incomplete search is a service failure, never evidence that stock is sold out.
    private var budget = 262_144

    init(items: [BookingQuote]) { self.items = items }

    private mutating func spend(_ cost: Int = 1) throws {
        try Task.checkCancellation()
        guard cost <= budget else { throw InventoryError.unavailable }
        budget -= cost
    }

    mutating func choices(at position: Int, candidates: [HoldCandidate], limit: Int) throws -> [HoldAllocation] {
        try spend(candidates.count)
        var result: [HoldAllocation] = []
        var seen: Set<UUID> = []
        for resource in candidates {
            let id = resource.resourceID
            try spend(resource.occupiedSeats.count)
            guard seen.insert(id).inserted, resource.capacity > 0,
                  capacities[id] == nil || capacities[id] == resource.capacity,
                  resource.occupiedSeats.allSatisfy({ (0..<resource.capacity).contains($0) }) else {
                throw InventoryError.unavailable
            }
            capacities[id] = resource.capacity
            if items[position].kind == .sharedSauna {
                // At most limit - 1 other assignments can compete for this seat.
                var available = 0
                for seat in 0..<resource.capacity where !resource.occupiedSeats.contains(seat) {
                    try spend()
                    result.append(.init(position: position, resourceID: id, seat: seat))
                    available += 1
                    if available == limit { break }
                }
            } else if resource.occupiedSeats.isEmpty {
                result.append(.init(position: position, resourceID: id, seat: nil))
            }
        }
        return result
    }

    mutating func assign(_ remaining: ArraySlice<Int>, options: [[HoldAllocation]], counts: [Int]) throws -> Bool {
        guard let position = remaining.first else { return true }
        let item = items[position]
        let interval = item.request.interval
        try spend(selected.count + options[position].count)
        var blocked: Set<UUID> = []
        var occupied: [UUID: Set<Int>] = [:]
        for claim in selected {
            let other = items[claim.position].request.interval
            guard other.startsAt < interval.endsAt, interval.startsAt < other.endsAt else { continue }
            if item.kind == .sharedSauna, let seat = claim.seat {
                occupied[claim.resourceID, default: []].insert(seat)
            } else {
                blocked.insert(claim.resourceID)
            }
        }
        let free = options[position].filter { option in
            !blocked.contains(option.resourceID) &&
                !(option.seat.map { occupied[option.resourceID]?.contains($0) == true } ?? false)
        }
        let needed = counts[position]
        guard free.count >= needed else { return false }

        // Guests in one line are interchangeable. Permuting the same seats would repeat identical work.
        var indices = Array(0..<needed)
        while true {
            try spend(needed)
            for index in indices { selected.append(free[index]) }
            if try assign(remaining.dropFirst(), options: options, counts: counts) { return true }
            selected.removeLast(needed)
            guard let pivot = indices.indices.last(where: { indices[$0] < free.count - needed + $0 }) else {
                return false
            }
            indices[pivot] += 1
            for i in (pivot + 1)..<needed { indices[i] = indices[i - 1] + 1 }
        }
    }
}
