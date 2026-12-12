import Foundation
import Logging
import PostgresNIO
import SaunaAPIIdentity

struct ProductCatalogStore: Sendable {
    private let connection: PostgresConnection
    private let subjectID: UUID?
    private let sessionHash: Data?
    private let origin: String?

    init(connection: PostgresConnection) {
        self.connection = connection
        subjectID = nil
        sessionHash = nil
        origin = nil
    }
    init(connection: PostgresConnection, subject: VerifiedSubject, token: AuthSessionToken, party: LocalPasskeyRelyingParty) {
        self.connection = connection
        subjectID = subject.userID
        sessionHash = token.digest
        origin = party.origin
    }

    func publishedProducts(facilityID: UUID, kind: ProductKind?, limit: Int) async throws -> [CatalogProduct] {
        try validateLimit(limit)
        return try await products(CatalogQueries.publishedProducts(facilityID: facilityID, kind: kind?.rawValue, limit: limit), as: CatalogQueries.PublishedProductsRow.self)
    }
    func publishedProduct(facilityID: UUID, id: UUID) async throws -> CatalogProduct {
        let values = try await products(CatalogQueries.publishedProduct(facilityID: facilityID, id: id), as: CatalogQueries.PublishedProductRow.self)
        guard let value = values.first else { throw FacilityStoreError.notAvailable }
        return value
    }

    func availability(facilityID: UUID, productID: UUID, interval: InventoryInterval,
                      people: Int) async throws -> ProductAvailability {
        let rows = try await query(CatalogQueries.productAvailability(asOf: nil, endsAt: interval.endsAt,
            startsAt: interval.startsAt, facilityID: facilityID, productID: productID))
        let snapshot = try await rows.collect().map(CatalogQueries.ProductAvailabilityRow.init(row:))
        return try ProductAvailability(rows: snapshot, interval: interval, people: people)
    }

    func quote(schedule: BookingSchedule, request: BookingRequest) async throws -> BookingQuote {
        let kind = schedule.rule.kind
        let rows = try await query(CatalogQueries.publishedPrice(
            facilityID: schedule.facilityID, id: schedule.productID, kind: kind.rawValue))
        guard let source = try await rows.collect().first else { throw FacilityStoreError.notAvailable }
        let row = try CatalogQueries.PublishedPriceRow(row: source)
        let conditions = try ProductConditions(kind: kind, capacity: row.capacity,
            minimumDurationMinutes: row.minimumDurationMinutes, maximumDurationMinutes: row.maximumDurationMinutes,
            minimumNights: row.minimumNights, maximumNights: row.maximumNights)
        return try schedule.quote(request, conditions: conditions, currency: row.currency,
                                  unitPriceMinor: row.unitPriceMinor, issuedAt: row.issuedAt)
    }

    func staffProducts(facilityID: UUID, kind: ProductKind?, published: Bool?, limit: Int) async throws -> [CatalogProduct] {
        try validateLimit(limit)
        let rows = try await query(CatalogQueries.staffProducts(kind: kind?.rawValue, published: published, facilityID: facilityID, subjectID: subjectID, sessionHash: sessionHash, origin: origin, limit: limit))
        var authorized = false
        var values: [CatalogProduct] = []
        for try await source in rows {
            let row = try CatalogQueries.StaffProductsRow(row: source)
            authorized = true
            if let facility = row.facilityID, let id = row.id, let name = row.name, let publication = row.published,
               let kind = row.kind, let capacity = row.capacity, let minimumDuration = row.minimumDurationMinutes,
               let maximumDuration = row.maximumDurationMinutes, let minimumNights = row.minimumNights, let maximumNights = row.maximumNights {
                values.append(try product(facility, id, name, publication, kind, capacity, minimumDuration, maximumDuration, minimumNights, maximumNights))
            }
        }
        guard authorized else { throw FacilityStoreError.notAvailable }
        return values
    }

    func staffProduct(facilityID: UUID, id: UUID) async throws -> CatalogProduct {
        let values = try await products(CatalogQueries.staffProduct(facilityID: facilityID, id: id, subjectID: subjectID, sessionHash: sessionHash, origin: origin), as: CatalogQueries.StaffProductRow.self)
        guard let value = values.first else { throw FacilityStoreError.notAvailable }
        return value
    }

    func setOffering(facilityID: UUID, id: UUID, conditions: ProductConditions, published: Bool) async throws -> CatalogProduct {
        let values = try await products(CatalogQueries.setOffering(facilityID: facilityID, id: id, kind: conditions.kind.rawValue, subjectID: subjectID, sessionHash: sessionHash, origin: origin, capacity: conditions.capacity, minimumDurationMinutes: conditions.minimumDurationMinutes, maximumDurationMinutes: conditions.maximumDurationMinutes, minimumNights: conditions.minimumNights, maximumNights: conditions.maximumNights, published: published), as: CatalogQueries.SetOfferingRow.self)
        guard let value = values.first else { throw FacilityStoreError.notAvailable }
        return value
    }

    private func validateLimit(_ value: Int) throws {
        guard (1...100).contains(value) else { throw FacilityStoreError.invalidInput }
    }
    private func products(_ sql: PostgresQuery, as rowType: CatalogQueries.PublishedProductsRow.Type) async throws -> [CatalogProduct] {
        var values: [CatalogProduct] = []
        let rows = try await query(sql)
        for try await source in rows {
            let row = try rowType.init(row: source)
            values.append(try product(row.facilityID,row.id,row.name,row.published,row.kind,row.capacity,row.minimumDurationMinutes,row.maximumDurationMinutes,row.minimumNights,row.maximumNights))
        }
        return values
    }
    private func product(_ facility: UUID, _ id: UUID, _ name: String, _ published: Bool, _ rawKind: String,
                         _ capacity: Int, _ minDuration: Int, _ maxDuration: Int, _ minNights: Int, _ maxNights: Int) throws -> CatalogProduct {
        guard let kind = ProductKind(rawValue: rawKind) else { throw FacilityStoreError.unavailable }
        try validateProductResponseName(name)
        do {
            return .init(facilityID: facility, id: id, name: name, published: published,
                         conditions: try .init(kind: kind, capacity: capacity, minimumDurationMinutes: minDuration,
                                               maximumDurationMinutes: maxDuration, minimumNights: minNights, maximumNights: maxNights))
        } catch { throw FacilityStoreError.unavailable }
    }
    private func query(_ sql: PostgresQuery) async throws -> PostgresRowSequence {
        try Task.checkCancellation()
        let logger = Logger(label: "SaunaCatalog") { _ in SwiftLogNoOpLogHandler() }
        return try await connection.query(sql, logger: logger)
    }
}
