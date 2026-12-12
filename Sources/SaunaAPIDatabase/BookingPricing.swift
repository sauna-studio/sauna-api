package import Foundation

package struct BookingRequest: Sendable {
    package let interval: InventoryInterval
    package let people: Int
    package let tents: Int

    package init(interval: InventoryInterval, people: Int, tents: Int) {
        self.interval = interval
        self.people = people
        self.tents = tents
    }
}

package struct BookingQuote: Sendable {
    package let facilityID: UUID
    package let productID: UUID
    package let kind: ProductKind
    package let request: BookingRequest
    package let currency: String
    package let unitPriceMinor: Int64
    package let units: Int64
    package let totalMinor: Int64
    package let issuedAt: Date
    package let expiresAt: Date

    package func isValid(at time: Date) -> Bool {
        issuedAt <= time && time < expiresAt
    }
}

package struct BookingSchedule: Sendable {
    package enum Rule: Sendable {
        case privateSauna(slotMinutes: Int)
        case sharedSauna(slotMinutes: Int)
        case dayTent
        case overnightTent(checkInMinute: Int, checkOutMinute: Int)

        var kind: ProductKind {
            switch self {
            case .privateSauna: .privateSauna
            case .sharedSauna: .sharedSauna
            case .dayTent: .dayTent
            case .overnightTent: .overnightTent
            }
        }
    }

    package let facilityID: UUID
    package let productID: UUID
    var rule: Rule { sales.rule }
    private let sales: SalesCalendar
    private let quoteLifetimeSeconds: Int

    package init(facilityID: UUID, productID: UUID, rule: Rule, hours: [InventoryInterval],
                 quoteLifetimeSeconds: Int) throws {
        guard quoteLifetimeSeconds > 0 else { throw FacilityStoreError.invalidInput }
        self.facilityID = facilityID
        self.productID = productID
        self.sales = try SalesCalendar(rule: rule, hours: hours)
        self.quoteLifetimeSeconds = quoteLifetimeSeconds
    }

    func quote(_ request: BookingRequest, conditions: ProductConditions, currency: String,
               unitPriceMinor: Int64, issuedAt: Date) throws -> BookingQuote {
        let interval = request.interval
        guard issuedAt.timeIntervalSinceReferenceDate.isFinite, issuedAt < interval.startsAt,
              unitPriceMinor >= 0, (1...conditions.capacity).contains(request.people) else {
            throw FacilityStoreError.invalidInput
        }
        let periods = try sales.periods(for: interval, conditions: conditions)
        let count: Int
        switch rule {
        case .privateSauna, .sharedSauna:
            guard request.tents == 0 else { throw FacilityStoreError.invalidInput }
            count = rule.kind == .privateSauna ? 1 : request.people
        case .dayTent, .overnightTent:
            count = request.tents
        }
        let units = try units(count: count, periods: periods)
        let (total, overflow) = unitPriceMinor.multipliedReportingOverflow(by: units)
        let expiry = min(interval.startsAt, issuedAt.addingTimeInterval(TimeInterval(quoteLifetimeSeconds)))
        guard !overflow, issuedAt < expiry else { throw FacilityStoreError.invalidInput }
        return BookingQuote(facilityID: facilityID, productID: productID, kind: rule.kind, request: request,
                            currency: currency, unitPriceMinor: unitPriceMinor, units: units, totalMinor: total,
                            issuedAt: issuedAt, expiresAt: expiry)
    }

    private func units(count: Int, periods: Int) throws -> Int64 {
        let (value, overflow) = Int64(count).multipliedReportingOverflow(by: Int64(periods))
        guard count > 0, !overflow else { throw FacilityStoreError.invalidInput }
        return value
    }
}

struct SalesCalendar: Sendable {
    let rule: BookingSchedule.Rule
    private let calendar: Calendar
    private let openings: [Date: InventoryInterval]

    init(rule: BookingSchedule.Rule, hours: [InventoryInterval]) throws {
        guard let zone = TimeZone(identifier: "Asia/Tokyo") else { throw FacilityStoreError.unavailable }
        switch rule {
        case .privateSauna(let slot), .sharedSauna(let slot):
            guard slot > 0 else { throw FacilityStoreError.invalidInput }
        case .overnightTent(let arrival, let departure):
            guard (0..<1440).contains(arrival), (0..<1440).contains(departure) else {
                throw FacilityStoreError.invalidInput
            }
        case .dayTent: break
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var openings: [Date: InventoryInterval] = [:]
        for hours in hours {
            guard Self.wholeMinutes(hours),
                  let day = calendar.dateInterval(of: .day, for: hours.startsAt),
                  day.start <= hours.startsAt, hours.endsAt <= day.end, openings[day.start] == nil else {
                throw FacilityStoreError.invalidInput
            }
            openings[day.start] = hours
        }
        self.rule = rule
        self.calendar = calendar
        self.openings = openings
    }

    private static func wholeMinutes(_ interval: InventoryInterval) -> Bool {
        interval.startsAt.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 60) == 0 &&
        interval.endsAt.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 60) == 0
    }

    func periods(for interval: InventoryInterval, conditions: ProductConditions) throws -> Int {
        let start = interval.startsAt
        let end = interval.endsAt
        guard conditions.kind == rule.kind, Self.wholeMinutes(interval),
              let minutes = Int(exactly: end.timeIntervalSince(start) / 60),
              (conditions.minimumDurationMinutes...conditions.maximumDurationMinutes).contains(minutes) else {
            throw FacilityStoreError.invalidInput
        }
        let first = calendar.startOfDay(for: start)
        guard let hours = openings[first], hours.startsAt <= start, start < hours.endsAt else {
            throw FacilityStoreError.notAvailable
        }
        switch rule {
        case .privateSauna(let slot), .sharedSauna(let slot):
            guard end <= hours.endsAt,
                  let offset = Int(exactly: start.timeIntervalSince(hours.startsAt) / 60),
                  offset.isMultiple(of: slot), minutes.isMultiple(of: slot) else {
                throw FacilityStoreError.invalidInput
            }
            return minutes / slot
        case .dayTent:
            guard end <= hours.endsAt else { throw FacilityStoreError.invalidInput }
            return 1
        case .overnightTent(let arrival, let departure):
            let last = calendar.startOfDay(for: end)
            guard let checkout = openings[last], checkout.startsAt <= end, end <= checkout.endsAt,
                  clockMinute(start) == arrival, clockMinute(end) == departure,
                  let nights = calendar.dateComponents([.day], from: first, to: last).day,
                  (conditions.minimumNights...conditions.maximumNights).contains(nights) else {
                throw FacilityStoreError.invalidInput
            }
            // A missing middle date closes the stay even if both endpoints are open.
            guard nights < openings.count else { throw FacilityStoreError.notAvailable }
            for offset in 1..<nights {
                guard let day = calendar.date(byAdding: .day, value: offset, to: first), openings[day] != nil else {
                    throw FacilityStoreError.notAvailable
                }
            }
            return nights
        }
    }

    private func clockMinute(_ time: Date) -> Int {
        calendar.component(.hour, from: time) * 60 + calendar.component(.minute, from: time)
    }
}
