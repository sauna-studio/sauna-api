import Foundation
import Testing
@testable import SaunaAPIDatabase

struct BookingPricingTests {
    private let midnight = Date(timeIntervalSince1970: 4_102_444_800 - 9 * 3600) // 2100-01-01 in Tokyo
    private let day = 1440

    private func at(_ minute: Int) -> Date { midnight.addingTimeInterval(TimeInterval(minute) * 60) }

    private func interval(_ start: Int, _ end: Int) throws -> InventoryInterval {
        try InventoryInterval(startsAt: at(start), endsAt: at(end))
    }

    private func schedule(_ rule: BookingSchedule.Rule, _ hours: [InventoryInterval], ttl: Int = 600) throws -> BookingSchedule {
        try BookingSchedule(facilityID: UUID(), productID: UUID(), rule: rule, hours: hours, quoteLifetimeSeconds: ttl)
    }

    private func quote(_ schedule: BookingSchedule, _ interval: InventoryInterval,
                       people: Int = 2, tents: Int = 0, price: Int64 = 125, issuedAt: Date? = nil,
                       minutes: ClosedRange<Int> = 1...10_000, nights: ClosedRange<Int> = 1...3) throws -> BookingQuote {
        let range = schedule.rule.kind == .overnightTent ? nights : 0...0
        let terms = try ProductConditions(kind: schedule.rule.kind, capacity: 4, minimumDurationMinutes: minutes.lowerBound,
                                          maximumDurationMinutes: minutes.upperBound, minimumNights: range.lowerBound,
                                          maximumNights: range.upperBound)
        return try schedule.quote(.init(interval: interval, people: people, tents: tents), conditions: terms,
                                  currency: "JPY", unitPriceMinor: price, issuedAt: issuedAt ?? at(-day))
    }

    @Test func privateSlotsAndSharedPersonSlotsAreCountedFromOpening() throws {
        let hours = try interval(555, 735)
        let session = try interval(615, 735)
        let exclusive = try schedule(.privateSauna(slotMinutes: 60), [hours])
        let shared = try schedule(.sharedSauna(slotMinutes: 60), [hours])
        let flat = try quote(exclusive, session, people: 3, minutes: 120...120)
        let perPerson = try quote(shared, session, people: 3)
        #expect(flat.units == 2 && flat.totalMinor == 250)
        #expect(perPerson.units == 6 && perPerson.totalMinor == 750)
        #expect(try quote(shared, hours, people: 4, price: 0).totalMinor == 0)
        for people in [0, -1, 5, Int.max] {
            #expect(throws: FacilityStoreError.invalidInput) { try quote(shared, session, people: people) }
        }
        #expect(throws: FacilityStoreError.invalidInput) { try quote(exclusive, session, tents: 1) }
        #expect(throws: FacilityStoreError.invalidInput) { try quote(shared, session, minutes: 121...180) }
        #expect(throws: FacilityStoreError.invalidInput) { try quote(shared, session, minutes: 1...119) }
    }

    @Test func pricesNeverRoundPartialSlotsOrSubMinuteEndpoints() throws {
        let slots = try schedule(.privateSauna(slotMinutes: 60), [interval(540, 720)])
        let fractional = try InventoryInterval(startsAt: at(540).addingTimeInterval(0.125),
                                               endsAt: at(600).addingTimeInterval(0.125))
        for request in try [interval(540, 599), interval(541, 601), interval(540, 601), fractional, interval(660, 780)] {
            #expect(throws: FacilityStoreError.invalidInput) { try quote(slots, request) }
        }
        #expect(throws: FacilityStoreError.notAvailable) { try quote(slots, interval(480, 540)) }
        #expect(throws: FacilityStoreError.notAvailable) { try quote(slots, interval(720, 780)) }
        #expect(throws: FacilityStoreError.invalidInput) { try schedule(.dayTent, [fractional]) }
    }

    @Test func dayUseEndsAtTokyoMidnightAndNeverExtendsIntoNextDay() throws {
        let date = try schedule(.dayTent, [interval(0, day), interval(day, 2 * day)])
        let evening = try quote(date, interval(23 * 60, day), tents: 3)
        #expect(evening.units == 3 && evening.totalMinor == 375)
        let morning = try quote(date, interval(0, 600), tents: 1)
        #expect(morning.units == 1)
        #expect(throws: FacilityStoreError.invalidInput) { try quote(date, interval(1380, day + 1), tents: 1) }
        #expect(throws: FacilityStoreError.notAvailable) { try quote(date, interval(2 * day, 2 * day + 30), tents: 1) }
        for count in [-1, 0] {
            #expect(throws: FacilityStoreError.invalidInput) { try quote(date, interval(30, 90), tents: count) }
        }
    }

    @Test func overnightUsesCalendarNightsAndChecksTheWholeStay() throws {
        let rule = BookingSchedule.Rule.overnightTent(checkInMinute: 900, checkOutMinute: 600)
        let arrival = try interval(600, 1080)
        let middle = try interval(day + 540, day + 1080)
        let departure = try interval(2 * day + 540, 2 * day + 600)
        let open = try schedule(rule, [arrival, middle, departure])
        let one = try quote(open, interval(900, day + 600), tents: 2)
        #expect(one.units == 2 && one.totalMinor == 250)
        let stay = try interval(900, 2 * day + 600)
        let two = try quote(open, stay, tents: 3, nights: 2...2)
        #expect(two.units == 6 && two.totalMinor == 750)
        #expect(throws: FacilityStoreError.invalidInput) { try quote(open, stay, tents: 1, nights: 1...1) }
        #expect(throws: FacilityStoreError.invalidInput) { try quote(open, stay, tents: 1, nights: 3...4) }
        #expect(throws: FacilityStoreError.invalidInput) { try quote(open, stay, tents: 1, minutes: 2880...3000) }
        let closed = try schedule(rule, [arrival, departure, interval(3 * day, 4 * day)])
        #expect(throws: FacilityStoreError.notAvailable) { try quote(closed, stay, tents: 1) }
        #expect(throws: FacilityStoreError.invalidInput) { try quote(open, interval(900, 3 * day + 600), tents: 1) }
        for delta in [-1, 1] {
            #expect(throws: FacilityStoreError.invalidInput) { try quote(open, interval(900 + delta, day + 600), tents: 1) }
            #expect(throws: FacilityStoreError.invalidInput) { try quote(open, interval(900, day + 600 + delta), tents: 1) }
        }
    }

    @Test func midnightCheckoutUsesDepartureDateAcrossTheNewYear() throws {
        let rule = BookingSchedule.Rule.overnightTent(checkInMinute: 900, checkOutMinute: 0)
        let hours = try schedule(rule, [interval(-day, 0), interval(0, day)])
        #expect(try quote(hours, interval(-540, 0), tents: 1).units == 1)
        let closed = try schedule(rule, [interval(-day, 0)])
        #expect(throws: FacilityStoreError.invalidInput) { try quote(closed, interval(-540, 0), tents: 1) }
    }

    @Test func checkInAndCheckOutMustBeOpenEvenWhenTheirClockTimesMatch() throws {
        let rule = BookingSchedule.Rule.overnightTent(checkInMinute: 900, checkOutMinute: 600)
        let stay = try interval(900, day + 600)
        let lateOpening = try schedule(rule, [interval(901, 1080), interval(day, day + 600)])
        let earlyClosing = try schedule(rule, [interval(900, 1080), interval(day, day + 599)])
        #expect(throws: FacilityStoreError.notAvailable) { try quote(lateOpening, stay, tents: 1) }
        #expect(throws: FacilityStoreError.invalidInput) { try quote(earlyClosing, stay, tents: 1) }
        let sameDay = try schedule(.overnightTent(checkInMinute: 540, checkOutMinute: 900), [interval(540, 900)])
        #expect(throws: FacilityStoreError.invalidInput) { try quote(sameDay, interval(540, 900), tents: 1) }
    }

    @Test func noDefaultsForMissingDaysOrInvalidConfiguration() throws {
        let hours = try interval(540, 720)
        let closed = try schedule(.dayTent, [])
        #expect(throws: FacilityStoreError.notAvailable) { try quote(closed, hours, tents: 1) }
        #expect(throws: FacilityStoreError.invalidInput) { try schedule(.dayTent, [hours, hours]) }
        #expect(throws: FacilityStoreError.invalidInput) { try schedule(.dayTent, [interval(540, day + 1)]) }
        #expect(throws: FacilityStoreError.invalidInput) { try schedule(.dayTent, [hours], ttl: 0) }
        #expect(throws: FacilityStoreError.invalidInput) { try schedule(.privateSauna(slotMinutes: 0), [hours]) }
        #expect(throws: FacilityStoreError.invalidInput) { try schedule(.sharedSauna(slotMinutes: -1), [hours]) }
        for time in [-1, day] {
            #expect(throws: FacilityStoreError.invalidInput) {
                try schedule(.overnightTent(checkInMinute: time, checkOutMinute: 0), [hours])
            }
            #expect(throws: FacilityStoreError.invalidInput) {
                try schedule(.overnightTent(checkInMinute: 0, checkOutMinute: time), [hours])
            }
        }
    }

    @Test func issuedAtIsInclusiveAndTheEarlierOfExpiryOrStartIsExclusive() throws {
        let interval = try interval(540, 600)
        let slots = try schedule(.privateSauna(slotMinutes: 60), [interval])
        let early = try quote(slots, interval, issuedAt: at(510))
        #expect(!early.isValid(at: at(509)))
        #expect(early.isValid(at: at(510)))
        #expect(early.isValid(at: at(520).addingTimeInterval(-0.001)))
        #expect(!early.isValid(at: at(520)))
        let late = try quote(slots, interval, issuedAt: at(539))
        #expect(late.expiresAt == interval.startsAt)
        #expect(!late.isValid(at: interval.startsAt))
        #expect(throws: FacilityStoreError.invalidInput) { try quote(slots, interval, issuedAt: at(540)) }
        #expect(throws: FacilityStoreError.invalidInput) { try quote(slots, interval, issuedAt: at(541)) }
    }

    @Test func integerMoneyAndQuantityOverflowCannotWrapOrProduceDiscounts() throws {
        let slots = try schedule(.sharedSauna(slotMinutes: 60), [interval(540, 720)])
        let session = try interval(540, 600)
        #expect(try quote(slots, session, people: 1, price: .max).totalMinor == Int64.max)
        #expect(throws: FacilityStoreError.invalidInput) { try quote(slots, session, price: .max) }
        #expect(throws: FacilityStoreError.invalidInput) { try quote(slots, session, price: -1) }
        let overnight = try schedule(.overnightTent(checkInMinute: 900, checkOutMinute: 600),
                                     [interval(0, day), interval(day, 2 * day), interval(2 * day, 3 * day)])
        #expect(throws: FacilityStoreError.invalidInput) {
            try quote(overnight, interval(900, 2 * day + 600), tents: Int.max, price: 0)
        }
    }
}
