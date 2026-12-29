package import Foundation
package import PostgresNIO
import SaunaAPIIdentity

/// Releases the seats of settled cancellations, one page at a time.
package struct CancellationReleaseRunner: Sendable {
    package struct Batch: Sendable, Equatable {
        package let released, failed: Int
        /// The database refused these. They need a person or a change of their records.
        package let blocked: [UUID]
        /// Continue after this booking. Missing at the end of the list.
        package let next: UUID?

        package init(released: Int, blocked: [UUID], failed: Int, next: UUID?) {
            self.released = released
            self.blocked = blocked
            self.failed = failed
            self.next = next
        }
    }

    static let pageSize = 32
    private let pending: @Sendable (UUID?, Int) async throws -> [CancellationReleaseRequest]
    private let complete: @Sendable (CancellationReleaseRequest) async throws -> Bool

    init(store: CancellationReleaseStore) {
        self.init(pending: { try await store.pending(after: $0, limit: $1) }, complete: { try await store.complete($0) != nil })
    }

    init(pending: @escaping @Sendable (UUID?, Int) async throws -> [CancellationReleaseRequest],
         complete: @escaping @Sendable (CancellationReleaseRequest) async throws -> Bool) {
        self.pending = pending
        self.complete = complete
    }

    /// A booking that cannot be released stays in the list, so the page always moves past it.
    package func releaseNext(after reservationID: UUID?, skipping: Set<UUID> = []) async throws -> Batch {
        let found = try await pending(reservationID, Self.pageSize + 1)
        let page = found.prefix(Self.pageSize)
        var released = 0, blocked: [UUID] = [], failed = 0
        for request in page where !skipping.contains(request.reservationID) {
            try Task.checkCancellation()
            do {
                if try await complete(request) { released += 1 } else { blocked.append(request.reservationID) }
            } catch {
                try Task.checkCancellation()
                failed += 1
            }
        }
        return Batch(released: released, blocked: blocked, failed: failed,
                     next: found.count > page.count ? page.last?.reservationID : nil)
    }
}

/// The release login of one facility, limited to the disposable cancellation database.
package struct CancellationReleaseClient: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    package static let setting = "SAUNA_RELEASE_PASSWORD_FILE"
    static let login = "sauna_release_east"
    static let passwordFile = "release-password"

    package let pool: PostgresClient
    private let store: CancellationReleaseStore
    private let runID: String

    package var description: String { "CancellationReleaseClient(<redacted>)" }
    package var debugDescription: String { description }
    package var runner: CancellationReleaseRunner { .init(store: store) }

    init(pool: PostgresClient, facilityID: UUID, runID: String) {
        self.pool = pool
        self.runID = runID
        store = CancellationReleaseStore(client: pool, facilityID: facilityID)
    }

    package func verifyConnection() async throws {
        try await authenticationDeadline {
            try await authenticationConnection(pool) { connection in
                let rows = try await CheckoutTransaction.query(InventoryQueries.checkReleaseConnection(login: Self.login,
                    databaseName: CustomerHistoryClient.database, runID: runID), on: connection)
                guard rows.count == 1 else { throw LocalDatabaseError.unavailable }
            }
        }
        // The function refuses a facility that this login does not serve.
        _ = try await store.pending(after: nil, limit: 1)
    }
}
