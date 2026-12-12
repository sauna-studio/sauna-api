package import Foundation

package struct CartItemRequest: Sendable {
    package let productID: UUID
    package let interval: InventoryInterval
    package let tents: Int

    package init(productID: UUID, interval: InventoryInterval, tents: Int) {
        self.productID = productID
        self.interval = interval
        self.tents = tents
    }
}

package struct CartQuote: Sendable {
    package let facilityID: UUID
    package let quoteID: UUID
    package let people: Int
    package let items: [BookingQuote]
    package let currency: String
    package let totalMinor: Int64
    package let issuedAt: Date
    package let expiresAt: Date

    init(quoteID: UUID, items: [BookingQuote]) throws {
        guard let first = items.first, items.count <= 16,
              (1...Int(Int32.max)).contains(first.request.people),
              let zone = TimeZone(identifier: "Asia/Tokyo") else {
            throw FacilityStoreError.invalidInput
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var total: Int64 = 0
        var earliestExpiry = first.expiresAt
        var visitEnd: Date?
        for line in items.sorted(by: { $0.request.interval.startsAt < $1.request.interval.startsAt }) {
            let interval = line.request.interval
            let startDay = calendar.startOfDay(for: interval.startsAt)
            let (subtotal, overflow) = line.unitPriceMinor.multipliedReportingOverflow(by: line.units)
            let (sum, sumOverflow) = total.addingReportingOverflow(subtotal)
            guard line.facilityID == first.facilityID, line.request.people == first.request.people,
                  line.currency == first.currency, line.issuedAt == first.issuedAt,
                  line.issuedAt < line.expiresAt, line.expiresAt <= interval.startsAt,
                  line.unitPriceMinor >= 0, line.units > 0, !overflow, subtotal == line.totalMinor,
                  !sumOverflow, startDay <= (visitEnd ?? startDay) else {
                throw FacilityStoreError.invalidInput
            }
            // A day visit ending at midnight does not extend the party's stay.
            let lastDay = line.kind == .overnightTent ? calendar.startOfDay(for: interval.endsAt) : startDay
            visitEnd = max(visitEnd ?? lastDay, lastDay)
            earliestExpiry = min(earliestExpiry, line.expiresAt)
            total = sum
        }
        for (position, line) in items.enumerated() {
            let range = line.request.interval
            guard !items.prefix(position).contains(where: {
                $0.productID == line.productID && $0.request.interval.startsAt < range.endsAt &&
                    range.startsAt < $0.request.interval.endsAt
            }) else { throw FacilityStoreError.invalidInput }
        }
        self.quoteID = quoteID
        self.items = items
        facilityID = first.facilityID
        people = first.request.people
        currency = first.currency
        totalMinor = total
        issuedAt = first.issuedAt
        expiresAt = earliestExpiry
    }
}
