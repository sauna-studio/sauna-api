import Foundation
import Testing
@testable import SaunaAPIDatabase

struct CartQuoteTests {
    private let facility = UUID()
    private let day = 1_440
    private let midnight = Date(timeIntervalSince1970: 4_102_444_800 - 9 * 3_600) // 2100-01-01 in Tokyo

    private func at(_ minute: Int) -> Date {
        midnight.addingTimeInterval(TimeInterval(minute) * 60)
    }

    private func line(_ start: Int = 600, until end: Int? = nil, facilityID: UUID? = nil,
                      product: UUID = UUID(), kind: ProductKind = .privateSauna, people: Int = 2,
                      currency: String = "JPY", price: Int64 = 100, units: Int64 = 1,
                      total: Int64? = nil, issued: Int = -3_600, expiry: Int = -3_590) throws -> BookingQuote {
        let interval = try InventoryInterval(startsAt: at(start), endsAt: at(end ?? start + 60))
        let tents = kind == .dayTent || kind == .overnightTent ? 1 : 0
        return BookingQuote(facilityID: facilityID ?? facility, productID: product, kind: kind,
                            request: .init(interval: interval, people: people, tents: tents),
                            currency: currency, unitPriceMinor: price, units: units,
                            totalMinor: total ?? price * units, issuedAt: at(issued), expiresAt: at(expiry))
    }

    @Test func cartContainsOneToSixteenLines() throws {
        let lines = try (0..<17).map { try line($0 * 60) }
        #expect(throws: FacilityStoreError.invalidInput) { try CartQuote(quoteID: UUID(), items: []) }
        #expect(try CartQuote(quoteID: UUID(), items: [lines[0]]).items.count == 1)
        let sixteen = try CartQuote(quoteID: UUID(), items: Array(lines.prefix(16)))
        #expect(sixteen.items.count == 16)
        #expect(sixteen.totalMinor == 1_600)
        #expect(throws: FacilityStoreError.invalidInput) { try CartQuote(quoteID: UUID(), items: lines) }
    }

    @Test func identityAndPartyAreSharedAndTheEarliestExpiryAppliesInEitherOrder() throws {
        let quoteID = UUID()
        let sauna = try line(600, kind: .sharedSauna, units: 2)
        let tent = try line(660, kind: .dayTent, price: 450, expiry: -3_595)
        for lines in [[sauna, tent], [tent, sauna]] {
            let quote = try CartQuote(quoteID: quoteID, items: lines)
            #expect(quote.quoteID == quoteID)
            #expect(quote.facilityID == facility)
            #expect(quote.people == 2)
            #expect(quote.currency == "JPY")
            #expect(quote.totalMinor == 650)
            #expect(quote.issuedAt == sauna.issuedAt)
            #expect(quote.expiresAt == tent.expiresAt)
            #expect(quote.items.map(\.productID) == lines.map(\.productID))
        }
        for different in try [
            line(660, facilityID: UUID()), line(660, people: 3), line(660, currency: "USD"),
            line(660, issued: -3_599), line(660, expiry: -3_600)
        ] {
            #expect(throws: FacilityStoreError.invalidInput) { try CartQuote(quoteID: quoteID, items: [sauna, different]) }
        }
    }

    @Test func exactLineProductsAndCheckedAdditionPreventUndercharging() throws {
        for invalid in try [
            line(price: 150, units: 2, total: 299),
            line(price: 150, units: 2, total: 301),
            line(price: Int64.max, units: 2, total: 0)
        ] {
            #expect(throws: FacilityStoreError.invalidInput) { try CartQuote(quoteID: UUID(), items: [invalid]) }
        }
        let maximum = try line(price: Int64.max)
        let exact = try CartQuote(quoteID: UUID(), items: [maximum, line(660, price: 0)])
        #expect(exact.totalMinor == Int64.max)
        #expect(throws: FacilityStoreError.invalidInput) {
            try CartQuote(quoteID: UUID(), items: [maximum, line(660, price: 1)])
        }
    }

    @Test func theSameProductMayBeBookedBackToBackButNeverTwiceAtOnce() throws {
        let id = UUID()
        let earlier = try line(600, product: id)
        let later = try line(660, product: id)
        #expect(try CartQuote(quoteID: UUID(), items: [later, earlier]).items.count == 2)
        let overlap = try line(659, product: id)
        for items in [[earlier, earlier], [earlier, overlap], [overlap, earlier]] {
            #expect(throws: FacilityStoreError.invalidInput) { try CartQuote(quoteID: UUID(), items: items) }
        }
    }

    @Test func dayVisitsShareOneTokyoDateIncludingTheMidnightClosingBoundary() throws {
        let early = try line(0)
        let late = try line(day - 60, kind: .dayTent)
        #expect(try CartQuote(quoteID: UUID(), items: [early, late]).items.count == 2)
        let next = try line(day)
        #expect(throws: FacilityStoreError.invalidInput) { try CartQuote(quoteID: UUID(), items: [late, next]) }
    }

    @Test func aStayIncludesArrivalAndDepartureCalendarDaysAcrossTheNewYear() throws {
        let stay = try line(-day + 900, until: day + 600, kind: .overnightTent, units: 2)
        let arrivalMorning = try line(-day + 540)
        let middle = try line(720)
        let departureEvening = try line(day + 1_380)
        let quote = try CartQuote(quoteID: UUID(), items: [departureEvening, stay, arrivalMorning, middle])
        #expect(quote.totalMinor == 500)
        for outside in try [line(-day - 60), line(2 * day)] {
            #expect(throws: FacilityStoreError.invalidInput) {
                try CartQuote(quoteID: UUID(), items: [stay, middle, outside])
            }
        }
    }
}
