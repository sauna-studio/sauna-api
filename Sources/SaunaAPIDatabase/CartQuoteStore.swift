import Foundation
import Logging
import PostgresNIO
import SaunaAPIIdentity

struct CartQuoteStore: Sendable {
    let connection: PostgresConnection
    let facilityID: UUID
    let subject: VerifiedSubject
    let token: AuthSessionToken

    func create(people: Int, items: [CartItemRequest], lifetimeSeconds: Int) async throws -> CartQuote {
        guard (1...16).contains(items.count), (1...Int(Int32.max)).contains(people),
              (1...86_400).contains(lifetimeSeconds) else { throw FacilityStoreError.invalidInput }
        let now = try await clock()
        let quote = try await calculate(id: UUID(), people: people, requests: items, sampledAt: now,
                                        issuedAt: Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down)), lifetime: lifetimeSeconds)
        _ = try await query(CatalogQueries.insertCartQuote(facilityID: facilityID, id: quote.quoteID,
            userID: subject.userID, currency: quote.currency, totalMinor: quote.totalMinor,
            issuedAt: quote.issuedAt, expiresAt: quote.expiresAt))
        for (position, item) in quote.items.enumerated() {
            let interval = item.request.interval
            _ = try await query(CatalogQueries.insertCartItem(facilityID: facilityID, quoteID: quote.quoteID,
                itemPosition: position, productID: item.productID, kind: item.kind.rawValue,
                startsAt: interval.startsAt, endsAt: interval.endsAt, people: people, tents: item.request.tents,
                unitPriceMinor: item.unitPriceMinor, units: item.units, totalMinor: item.totalMinor))
        }
        return quote
    }

    func revalidate(quoteID: UUID, forHold: Bool = false) async throws -> CartQuote {
        let rows = try await query(CatalogQueries.ownedCartItems(facilityID: facilityID, quoteID: quoteID,
            userID: subject.userID)).map(CatalogQueries.OwnedCartItemsRow.init(row:))
        guard let first = rows.first, rows.count <= 16,
              let lifetime = Int(exactly: first.expiresAt.timeIntervalSince(first.issuedAt)),
              (1...86_400).contains(lifetime) else { throw FacilityStoreError.notAvailable }
        let requests = try rows.enumerated().map { index, row in
            guard row.itemPosition == index, row.people == first.people else { throw FacilityStoreError.notAvailable }
            return try CartItemRequest(productID: row.productID,
                interval: InventoryInterval(startsAt: row.startsAt, endsAt: row.endsAt), tents: row.tents)
        }
        let quote: CartQuote
        do {
            quote = try await calculate(id: quoteID, people: first.people, requests: requests,
                sampledAt: clock(), issuedAt: first.issuedAt, lifetime: lifetime, forHold: forHold)
        } catch FacilityStoreError.invalidInput {
            throw FacilityStoreError.notAvailable
        }
        guard quote.expiresAt == first.expiresAt, quote.currency == first.currency,
              quote.totalMinor == first.quoteTotal else { throw FacilityStoreError.notAvailable }
        for (item, saved) in zip(quote.items, rows) {
            guard item.kind.rawValue == saved.kind, item.unitPriceMinor == saved.unitPriceMinor,
                  item.units == saved.units, item.totalMinor == saved.totalMinor else {
                throw FacilityStoreError.notAvailable
            }
        }
        return quote
    }

    private func calculate(id: UUID, people: Int, requests: [CartItemRequest], sampledAt: Date,
                           issuedAt: Date, lifetime: Int, forHold: Bool = false) async throws -> CartQuote {
        var items: [BookingQuote] = []
        for request in requests {
            let interval = request.interval
            guard interval.endsAt.timeIntervalSince(interval.startsAt) <= 366 * 86_400,
                  (0...Int(Int32.max)).contains(request.tents) else { throw FacilityStoreError.invalidInput }
            let rows = try await query(CatalogQueries.productAvailability(asOf: sampledAt,
                endsAt: interval.endsAt, startsAt: interval.startsAt, facilityID: facilityID,
                productID: request.productID)).map(CatalogQueries.ProductAvailabilityRow.init(row:))
            guard let first = rows.first, let kind = ProductKind(rawValue: first.kind),
                  !first.facilityClosed, sampledAt < interval.startsAt, people <= first.capacity,
                  let sales = try ProductAvailability.sales(rows, kind: kind) else {
                throw FacilityStoreError.notAvailable
            }
            let schedule = try BookingSchedule(facilityID: facilityID, productID: request.productID,
                rule: sales.rule, hours: sales.hours, quoteLifetimeSeconds: lifetime)
            let item = try schedule.quote(.init(interval: interval, people: people, tents: request.tents),
                conditions: sales.conditions, currency: first.currency, unitPriceMinor: first.unitPriceMinor,
                issuedAt: issuedAt)
            let required = kind == .sharedSauna ? people : max(1, request.tents)
            guard first.remaining >= required else {
                if forHold { throw InventoryError.conflict }
                throw FacilityStoreError.notAvailable
            }
            items.append(item)
        }
        return try CartQuote(quoteID: id, items: items)
    }

    // A snapshot alone could miss a credential revoked during a long cart calculation.
    func requireLiveOwner(quoteID: UUID) async throws {
        let rows = try await query(CatalogQueries.liveCartOwner(facilityID: facilityID, quoteID: quoteID,
            userID: subject.userID, tokenHash: token.digest, origin: LocalPasskeyRelyingParty.customer.origin))
        guard let row = rows.first, try CatalogQueries.LiveCartOwnerRow(row: row).id == quoteID else {
            throw FacilityStoreError.notAvailable
        }
    }

    func clock() async throws -> Date {
        guard let row = try await query(CatalogQueries.cartClock()).first else { throw FacilityStoreError.unavailable }
        return try CatalogQueries.CartClockRow(row: row).sampledAt
    }

    private func query(_ sql: PostgresQuery) async throws -> [PostgresRow] {
        try Task.checkCancellation()
        let logger = Logger(label: "SaunaCart") { _ in SwiftLogNoOpLogHandler() }
        return try await connection.query(sql, logger: logger).collect()
    }
}
