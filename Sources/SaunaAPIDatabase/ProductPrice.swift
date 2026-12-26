public import Foundation
import PostgresNIO
import SaunaAPIIdentity

/// The current unit price and the number of recorded changes so far.
public struct ProductPrice: Sendable, Equatable {
    /// Catches slips in the number of digits. It is not a pricing policy.
    public static let maximumMinor: Int64 = 1_000_000_000

    public let currency: String
    public let unitPriceMinor: Int64
    public let revision: Int
    /// Whether the newest recorded change has this price. Always false without changes.
    public let isRecorded: Bool
}

public struct ProductPriceChange: Sendable, Equatable {
    public let revision: Int
    public let currency: String
    public let previousMinor: Int64
    public let priceMinor: Int64
    public let recordedAt: Date
    /// False when the price changed without a record since the preceding entry.
    public let followsPrevious: Bool
}

extension InventoryService {
    public func price(facilityID: UUID, productID: UUID) async throws -> ProductPrice {
        try await withStore { try await $0.price(facilityID: facilityID, productID: productID) }
    }

    /// Applies only to the price that the person saw. Holds and reservations keep their saved prices.
    public func changePrice(facilityID: UUID, productID: UUID, to minor: Int64, expected: Int64, revision: Int,
                            csrfToken: String) async throws -> ProductPrice {
        try token.verifyCSRF(csrfToken)
        return try await withStore {
            try await $0.changePrice(facilityID: facilityID, productID: productID, to: minor, expected: expected, revision: revision)
        }
    }

    /// Newest first. Pass the last revision to read older changes.
    public func priceChanges(facilityID: UUID, productID: UUID, before: Int? = nil, limit: Int = 100) async throws
        -> (changes: [ProductPriceChange], next: Int?) {
        try await withStore { try await $0.priceChanges(facilityID: facilityID, productID: productID, before: before, limit: limit) }
    }
}

extension InventoryStore {
    func price(facilityID: UUID, productID: UUID) async throws -> ProductPrice {
        let rows = try await query(CatalogQueries.productPrice(facilityID: facilityID, productID: productID, subjectID: subjectID,
            sessionHash: sessionHash, origin: origin)).collect()
        guard let source = rows.first else { throw InventoryError.notAvailable }
        let row = try CatalogQueries.ProductPriceRow(row: source)
        return .init(currency: row.currency, unitPriceMinor: row.unitPriceMinor, revision: row.revision, isRecorded: row.recorded)
    }

    func changePrice(facilityID: UUID, productID: UUID, to minor: Int64, expected: Int64, revision: Int) async throws -> ProductPrice {
        guard (0...ProductPrice.maximumMinor).contains(minor), expected >= 0, (0..<Int(Int32.max)).contains(revision) else {
            throw InventoryError.invalidInput
        }
        // The first statement may wait with an old view of the person's role. The second one checks it again.
        for _ in 0..<2 {
            let locked = try await query(CatalogQueries.lockProductPrice(facilityID: facilityID, productID: productID,
                subjectID: subjectID, sessionHash: sessionHash, origin: origin)).collect()
            guard !locked.isEmpty else { throw InventoryError.notAvailable }
        }
        let current = try await price(facilityID: facilityID, productID: productID)
        guard current.unitPriceMinor == expected, current.revision == revision else { throw InventoryError.conflict }
        guard minor != expected else { return current }
        let changed = try await query(CatalogQueries.changeProductPrice(expectedRevision: revision, subjectID: subjectID,
            expectedMinor: expected, priceMinor: minor, facilityID: facilityID, productID: productID,
            sessionHash: sessionHash, origin: origin)).collect()
        // The row is locked and matched above, so only lost access can stop this statement.
        guard changed.count == 1 else { throw InventoryError.notAvailable }
        return try await price(facilityID: facilityID, productID: productID)
    }

    func priceChanges(facilityID: UUID, productID: UUID, before: Int?, limit: Int) async throws
        -> (changes: [ProductPriceChange], next: Int?) {
        guard (1...100).contains(limit), before.map({ (1...Int(Int32.max)).contains($0) }) ?? true else {
            throw InventoryError.invalidInput
        }
        let rows = try await query(CatalogQueries.productPriceChanges(facilityID: facilityID, productID: productID, before: before,
            subjectID: subjectID, sessionHash: sessionHash, origin: origin, limit: limit + 1)).collect()
        // No rows could also mean that access ended.
        _ = try await price(facilityID: facilityID, productID: productID)
        let found = try rows.map { source in
            let row = try CatalogQueries.ProductPriceChangesRow(row: source)
            return ProductPriceChange(revision: row.revision, currency: row.currency, previousMinor: row.previousMinor,
                priceMinor: row.priceMinor, recordedAt: row.recordedAt, followsPrevious: row.follows)
        }
        let listed = Array(found.prefix(limit))
        return (listed, found.count > limit ? listed.last?.revision : nil)
    }
}
