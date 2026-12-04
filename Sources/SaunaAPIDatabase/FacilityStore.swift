public import Foundation
import Logging
public import PostgresNIO
public import SaunaAPIIdentity

public enum FacilityStoreError: Error, Equatable, CustomStringConvertible {
    /// Deliberately does not distinguish missing resources from denied access.
    case notAvailable
    case invalidInput
    case unavailable

    public var description: String {
        switch self {
        case .notAvailable: "The requested resource is not available."
        case .invalidInput: "The product input is invalid."
        case .unavailable: "The product service is unavailable."
        }
    }
}

/// A small internal staff catalog projection, not a public API response.
public struct FacilityProduct: Sendable, Equatable {
    public let id: UUID
    public let name: String
}

/// Facility-scoped database access. Every operation rechecks active membership
/// and the relevant role in the same SQL statement as the data access.
///
/// READ COMMITTED semantics apply: a revocation committed before the next
/// statement is visible; this is not global serialization with concurrent
/// revocations. Workspace employment verification and public HTTP endpoints are
/// separate requirements and are not enabled by this database-layer foundation.
public struct FacilityStore: Sendable {
    private enum Executor: Sendable {
        case client(PostgresClient)
        case connection(PostgresConnection)
    }

    private let executor: Executor
    private let subject: VerifiedSubject
    private let facilityID: UUID
    private let sessionHash: Data?
    private let sessionOrigin: String?

    public init(client: PostgresClient, subject: VerifiedSubject, facilityID: UUID) {
        self.executor = .client(client)
        self.subject = subject
        self.facilityID = facilityID
        self.sessionHash = nil
        self.sessionOrigin = nil
    }

    // Database-layer fixture tests use this unbound transaction executor; HTTP
    // cannot use it because FacilityService requires the session-bound overload.
    init(connection: PostgresConnection, subject: VerifiedSubject, facilityID: UUID) {
        self.executor = .connection(connection)
        self.subject = subject
        self.facilityID = facilityID
        self.sessionHash = nil
        self.sessionOrigin = nil
    }

    init(connection: PostgresConnection, subject: VerifiedSubject, facilityID: UUID,
         sessionToken: AuthSessionToken, relyingParty: LocalPasskeyRelyingParty) {
        self.executor = .connection(connection)
        self.subject = subject
        self.facilityID = facilityID
        self.sessionHash = sessionToken.digest
        self.sessionOrigin = relyingParty.origin
    }

    public func listProducts(limit: Int = 100) async throws -> [FacilityProduct] {
        guard (1...100).contains(limit) else { throw FacilityStoreError.invalidInput }
        do {
            // The membership-side row remains for an authorized empty catalog;
            // zero rows mean denied access rather than a successful empty list.
            let rows = try await query(FacilityQueries.listProducts(facilityID: facilityID, subjectID: subject.userID, unbound: sessionHash == nil, sessionHash: sessionHash, sessionOrigin: sessionOrigin, limit: limit))
            var authorized = false
            var products: [FacilityProduct] = []
            for try await row in rows {
                let value = try FacilityQueries.ListProductsRow(row: row)
                authorized = true
                if let id = value.id, let name = value.name { products.append(try productResponse(id: id, name: name)) }
            }
            guard authorized else { throw FacilityStoreError.notAvailable }
            return products
        } catch { throw mapped(error) }
    }

    public func product(id: UUID) async throws -> FacilityProduct {
        do {
            let rows = try await query(FacilityQueries.product(facilityID: facilityID, id: id, subjectID: subject.userID, unbound: sessionHash == nil, sessionHash: sessionHash, sessionOrigin: sessionOrigin))
            for try await row in rows {
                let value = try FacilityQueries.ProductRow(row: row)
                return try productResponse(id: value.id, name: value.name)
            }
            throw FacilityStoreError.notAvailable
        } catch { throw mapped(error) }
    }

    public func renameProduct(id: UUID, name: String) async throws -> FacilityProduct {
        guard name.unicodeScalars.count <= 200 else { throw FacilityStoreError.invalidInput }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.unicodeScalars.count <= 200, !name.contains("\0") else {
            throw FacilityStoreError.invalidInput
        }
        do {
            let rows = try await query(FacilityQueries.renameProduct(name: name, facilityID: facilityID, id: id, subjectID: subject.userID, unbound: sessionHash == nil, sessionHash: sessionHash, sessionOrigin: sessionOrigin))
            for try await row in rows {
                let value = try FacilityQueries.RenameProductRow(row: row)
                return try productResponse(id: value.id, name: value.name)
            }
            throw FacilityStoreError.notAvailable
        } catch { throw mapped(error) }
    }

    private func productResponse(id: UUID, name: String) throws -> FacilityProduct {
        try validateProductResponseName(name)
        return .init(id: id, name: name)
    }

    private func query(_ query: PostgresQuery) async throws -> PostgresRowSequence {
        switch executor {
        case .client(let client): return try await client.query(query)
        case .connection(let connection):
            let logger = Logger(label: "SaunaFacilityStore") { _ in SwiftLogNoOpLogHandler() }
            return try await connection.query(query, logger: logger)
        }
    }

    private func mapped(_ error: any Error) -> any Error {
        if error is CancellationError || Task.isCancelled { return CancellationError() }
        if let error = error as? FacilityStoreError { return error }
        // Never stringify a raw driver error, SQL or query bindings.
        return FacilityStoreError.unavailable
    }
}
