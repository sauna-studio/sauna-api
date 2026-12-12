import Foundation

package struct ProductAvailability: Sendable {
    package let remaining: Int
    package let unit: String
    package let status: String

    init(rows: [CatalogQueries.ProductAvailabilityRow], interval: InventoryInterval, people: Int) throws {
        guard let first = rows.first else { throw FacilityStoreError.notAvailable }
        guard let kind = ProductKind(rawValue: first.kind), (0...9_007_199_254_740_991).contains(first.remaining) else {
            throw FacilityStoreError.unavailable
        }
        unit = kind == .sharedSauna ? "seats" : "resources"
        guard first.sampledAt < interval.startsAt, !first.facilityClosed, first.ruleKind == first.kind,
              try Self.sales(rows, kind: kind)?.isOpen(interval) == true else {
            remaining = 0
            status = "closed"
            return
        }
        remaining = Int(first.remaining)
        if people > first.capacity {
            status = "party_too_large"
        } else {
            let required = kind == .sharedSauna ? people : 1
            status = remaining < required ? "sold_out" : "available"
        }
    }

    struct Sales {
        let rule: BookingSchedule.Rule
        let hours: [InventoryInterval]
        let conditions: ProductConditions

        func isOpen(_ interval: InventoryInterval) throws -> Bool {
            let calendar = try SalesCalendar(rule: rule, hours: hours)
            do {
                _ = try calendar.periods(for: interval, conditions: conditions)
                return true
            } catch FacilityStoreError.notAvailable {
                return false
            } catch FacilityStoreError.invalidInput {
                return false
            }
        }
    }

    static func sales(_ rows: [CatalogQueries.ProductAvailabilityRow], kind: ProductKind) throws -> Sales? {
        guard let first = rows.first, first.ruleKind == kind.rawValue else { return nil }
        let rule: BookingSchedule.Rule
        switch kind {
        case .privateSauna, .sharedSauna:
            guard let slot = first.slotMinutes else { throw FacilityStoreError.unavailable }
            rule = kind == .privateSauna ? .privateSauna(slotMinutes: slot) : .sharedSauna(slotMinutes: slot)
        case .dayTent:
            rule = .dayTent
        case .overnightTent:
            guard let arrival = first.checkInMinute, let departure = first.checkOutMinute else {
                throw FacilityStoreError.unavailable
            }
            rule = .overnightTent(checkInMinute: arrival, checkOutMinute: departure)
        }
        var hours: [InventoryInterval] = []
        for row in rows {
            guard let open = row.opensAt, let close = row.closesAt else { return nil }
            hours.append(try InventoryInterval(startsAt: open, endsAt: close))
        }
        let conditions = try ProductConditions(kind: kind, capacity: first.capacity,
            minimumDurationMinutes: first.minimumDurationMinutes, maximumDurationMinutes: first.maximumDurationMinutes,
            minimumNights: first.minimumNights, maximumNights: first.maximumNights)
        return Sales(rule: rule, hours: hours, conditions: conditions)
    }
}
