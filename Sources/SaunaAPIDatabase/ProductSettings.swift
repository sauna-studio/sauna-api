public import Foundation
import PostgresNIO
import SaunaAPIIdentity

public struct ProductSettings: Sendable, Equatable {
    /// What the product would sell for and when. Publishing names the version that the person saw.
    public struct Sale: Sendable, Equatable {
        public let unitPriceMinor: Int64
        public let priceRevision: Int
        public let scheduleRevision: Int

        public init(unitPriceMinor: Int64, priceRevision: Int, scheduleRevision: Int) {
            self.unitPriceMinor = unitPriceMinor
            self.priceRevision = priceRevision
            self.scheduleRevision = scheduleRevision
        }
    }

    public let kind: ProductKind
    /// Number of the newest recorded change, or 0. A change must name it.
    public let revision: Int
    /// Whether the newest recorded change has these values. Always false without changes.
    public let isRecorded: Bool
    public let name: String
    public let published: Bool
    public let limits: ProductLimits?
    public let currency: String
    public let sale: Sale
}

/// The conditions of a product without its kind, which cannot change.
public struct ProductLimits: Sendable, Equatable {
    public let capacity: Int
    public let minimumDurationMinutes: Int
    public let maximumDurationMinutes: Int
    public let minimumNights: Int
    public let maximumNights: Int

    public init(capacity: Int, minimumDurationMinutes: Int, maximumDurationMinutes: Int, minimumNights: Int, maximumNights: Int) {
        self.capacity = capacity
        self.minimumDurationMinutes = minimumDurationMinutes
        self.maximumDurationMinutes = maximumDurationMinutes
        self.minimumNights = minimumNights
        self.maximumNights = maximumNights
    }

    fileprivate init?(_ values: [Int?]) {
        let values = values.compactMap { $0 }
        guard values.count == 5 else { return nil }
        self.init(capacity: values[0], minimumDurationMinutes: values[1], maximumDurationMinutes: values[2],
                  minimumNights: values[3], maximumNights: values[4])
    }

    fileprivate func check(for kind: ProductKind) throws {
        do {
            _ = try ProductConditions(kind: kind, capacity: capacity, minimumDurationMinutes: minimumDurationMinutes,
                maximumDurationMinutes: maximumDurationMinutes, minimumNights: minimumNights, maximumNights: maximumNights)
        } catch { throw InventoryError.invalidInput }
    }
}

/// Values that are missing stay as they are.
public struct ProductSettingsRequest: Sendable {
    public let revision: Int
    public let name: ProductName?
    public let limits: ProductLimits?
    public let published: Bool?
    /// Required for publishing and refused otherwise.
    public let sale: ProductSettings.Sale?

    public init(revision: Int, name: ProductName?, limits: ProductLimits?, published: Bool?, sale: ProductSettings.Sale?) throws {
        guard (0..<Int(Int32.max)).contains(revision), name != nil || limits != nil || published != nil,
              (published == true) == (sale != nil) else { throw InventoryError.invalidInput }
        self.revision = revision
        self.name = name
        self.limits = limits
        self.published = published
        self.sale = sale
    }
}

public struct ProductSettingsChange: Sendable, Equatable {
    public struct Values: Sendable, Equatable {
        public let name: String
        public let published: Bool
        public let limits: ProductLimits?
    }
    public let revision: Int
    public let recordedAt: Date
    public let previous: Values
    public let current: Values
    /// False when the settings changed without a record since the preceding entry.
    public let followsPrevious: Bool
}

extension InventoryService {
    public func settings(facilityID: UUID, productID: UUID) async throws -> ProductSettings {
        try await withStore { try await $0.settings(facilityID: facilityID, productID: productID) }
    }

    /// Applies everything or nothing. Holds, reservations and payments are not changed.
    public func changeSettings(facilityID: UUID, productID: UUID, _ request: ProductSettingsRequest,
                               csrfToken: String) async throws -> ProductSettings {
        try token.verifyCSRF(csrfToken)
        return try await withStore { try await $0.changeSettings(facilityID: facilityID, productID: productID, request) }
    }

    /// Newest first. Pass the last revision to read older changes.
    public func settingsChanges(facilityID: UUID, productID: UUID, before: Int? = nil, limit: Int = 100) async throws
        -> (changes: [ProductSettingsChange], next: Int?) {
        try await withStore { try await $0.settingsChanges(facilityID: facilityID, productID: productID, before: before, limit: limit) }
    }
}

extension InventoryStore {
    func settings(facilityID: UUID, productID: UUID) async throws -> ProductSettings {
        let rows = try await query(CatalogQueries.productSettings(facilityID: facilityID, productID: productID, subjectID: subjectID,
            sessionHash: sessionHash, origin: origin)).collect()
        guard let source = rows.first else { throw InventoryError.notAvailable }
        let row = try CatalogQueries.ProductSettingsRow(row: source)
        guard let kind = ProductKind(rawValue: row.kind) else { throw InventoryError.unavailable }
        return .init(kind: kind, revision: row.revision, isRecorded: row.recorded, name: row.name, published: row.published,
            limits: .init([row.capacity, row.minimumDurationMinutes, row.maximumDurationMinutes, row.minimumNights, row.maximumNights]),
            currency: row.currency, sale: .init(unitPriceMinor: row.unitPriceMinor, priceRevision: row.priceRevision,
                                                scheduleRevision: row.scheduleRevision))
    }

    func changeSettings(facilityID: UUID, productID: UUID, _ request: ProductSettingsRequest) async throws -> ProductSettings {
        try await lockProduct(facilityID: facilityID, id: productID)
        let current = try await settings(facilityID: facilityID, productID: productID)
        guard request.revision == current.revision, request.sale.map({ $0 == current.sale }) ?? true else { throw InventoryError.conflict }
        try request.limits?.check(for: current.kind)
        let name = request.name?.text ?? current.name
        let limits = request.limits ?? current.limits
        let published = request.published ?? current.published
        // Older data may be marked as published without conditions. Setting them must not publish by accident.
        if current.limits == nil, request.limits != nil, current.published, request.published == nil { throw InventoryError.invalidInput }
        if request.published == true, limits == nil { throw InventoryError.invalidInput }
        // Swift treats composed and decomposed text as equal, but the database does not.
        let renamed = !name.unicodeScalars.elementsEqual(current.name.unicodeScalars)
        guard renamed || limits != current.limits || published != current.published else { return current }

        // Each statement checks the person again. No row means that access ended.
        func apply(_ statement: PostgresQuery) async throws {
            guard try await query(statement).collect().count == 1 else { throw InventoryError.notAvailable }
        }
        try await apply(CatalogQueries.appendSettingsChange(expectedRevision: request.revision, subjectID: subjectID, name: name,
            published: published, capacity: limits?.capacity, minimumDurationMinutes: limits?.minimumDurationMinutes,
            maximumDurationMinutes: limits?.maximumDurationMinutes, minimumNights: limits?.minimumNights,
            maximumNights: limits?.maximumNights, facilityID: facilityID, productID: productID, sessionHash: sessionHash, origin: origin))
        if let limits, limits != current.limits {
            try await apply(CatalogQueries.setProductConditions(capacity: limits.capacity,
                minimumDurationMinutes: limits.minimumDurationMinutes, maximumDurationMinutes: limits.maximumDurationMinutes,
                minimumNights: limits.minimumNights, maximumNights: limits.maximumNights, facilityID: facilityID, productID: productID,
                subjectID: subjectID, sessionHash: sessionHash, origin: origin))
        }
        if renamed || published != current.published {
            try await apply(CatalogQueries.setProductNameAndPublication(name: name, published: published, facilityID: facilityID,
                productID: productID, subjectID: subjectID, sessionHash: sessionHash, origin: origin))
        }
        return try await settings(facilityID: facilityID, productID: productID)
    }

    func settingsChanges(facilityID: UUID, productID: UUID, before: Int?, limit: Int) async throws
        -> (changes: [ProductSettingsChange], next: Int?) {
        guard (1...100).contains(limit), before.map({ (1...Int(Int32.max)).contains($0) }) ?? true else { throw InventoryError.invalidInput }
        let rows = try await query(CatalogQueries.productSettingsChanges(facilityID: facilityID, productID: productID, before: before,
            subjectID: subjectID, sessionHash: sessionHash, origin: origin, limit: limit + 1)).collect()
        // No rows could also mean that access ended.
        _ = try await settings(facilityID: facilityID, productID: productID)
        let found = try rows.map { source in
            let row = try CatalogQueries.ProductSettingsChangesRow(row: source)
            return ProductSettingsChange(revision: row.revision, recordedAt: row.recordedAt,
                previous: .init(name: row.previousName, published: row.previousPublished, limits: .init([row.previousCapacity,
                    row.previousMinimumDurationMinutes, row.previousMaximumDurationMinutes, row.previousMinimumNights, row.previousMaximumNights])),
                current: .init(name: row.name, published: row.published, limits: .init([row.capacity, row.minimumDurationMinutes,
                    row.maximumDurationMinutes, row.minimumNights, row.maximumNights])),
                followsPrevious: row.follows)
        }
        let listed = Array(found.prefix(limit))
        return (listed, found.count > limit ? listed.last?.revision : nil)
    }
}
