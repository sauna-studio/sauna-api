package import Foundation
package import PostgresNIO
import SaunaAPIIdentity

/// One page of scheduled work on cancellations.
package struct CancellationBatch: Sendable, Equatable {
    package var finished = 0
    /// The records of these forbid the work. Somebody has to look at them.
    package var needsPerson = 0
    package var failed = 0
    /// How long to leave a booking alone. Others are tried again on the next poll.
    package var waits: [UUID: Duration] = [:]
    /// Continue after this booking. Missing at the end of the list.
    package var next: UUID?

    package init(finished: Int = 0, needsPerson: Int = 0, failed: Int = 0, waits: [UUID: Duration] = [:], next: UUID? = nil) {
        self.finished = finished
        self.needsPerson = needsPerson
        self.failed = failed
        self.waits = waits
        self.next = next
    }
}

/// Releases the seats of settled cancellations, one page at a time.
package struct CancellationReleaseRunner: Sendable {
    /// Checking a blocked booking locks its whole facility, so it must not happen on every poll.
    static let blockedInterval = Duration.seconds(600)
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
    package func releaseNext(after reservationID: UUID?, skipping: Set<UUID> = []) async throws -> CancellationBatch {
        let found = try await pending(reservationID, Self.pageSize + 1)
        let page = found.prefix(Self.pageSize)
        var batch = CancellationBatch(next: found.count > page.count ? page.last?.reservationID : nil)
        // Somebody just decided this, so an earlier refusal of the automatic release does not matter.
        for request in page where request.path == .decision || !skipping.contains(request.reservationID) {
            try Task.checkCancellation()
            do {
                if try await complete(request) {
                    batch.finished += 1
                } else {
                    batch.needsPerson += 1
                    batch.waits[request.reservationID] = Self.blockedInterval
                }
            } catch {
                try Task.checkCancellation()
                batch.failed += 1
            }
        }
        return batch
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
