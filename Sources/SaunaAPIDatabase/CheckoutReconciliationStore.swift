package import Foundation
package import PostgresNIO
import SaunaAPIIdentity

package struct CheckoutReconciliationStore: Sendable {
    package struct Cursor: Sendable, CustomStringConvertible {
        fileprivate let facilityID: UUID
        fileprivate let afterID: UUID

        package var description: String { "CheckoutReconciliationStore.Cursor(<redacted>)" }
    }

    package struct Batch: Sendable {
        package let attempted: Int
        package let failed: Int
        package let next: Cursor?
    }

    private static let batchSize = 32
    private let coordinator: CheckoutCoordinator
    private let facilityID: UUID
    private let clock: (@Sendable () -> Date)?
    private let attemptTimeout: Duration

    package init(client: PostgresClient, facilityID: UUID, gateway: any CheckoutGateway) {
        self.init(client: client, facilityID: facilityID, gateway: gateway, clock: nil)
    }

    init(client: PostgresClient, facilityID: UUID, gateway: any CheckoutGateway,
         clock: (@Sendable () -> Date)?, attemptTimeout: Duration = .seconds(10)) {
        self.coordinator = CheckoutCoordinator(client: client, gateway: gateway)
        self.facilityID = facilityID
        self.clock = clock
        self.attemptTimeout = attemptTimeout
    }

    package func reconcile(after cursor: Cursor? = nil) async throws -> Batch {
        try Task.checkCancellation()
        if let cursor, cursor.facilityID != facilityID { throw InventoryError.invalidInput }
        let ids = try await candidates(after: cursor?.afterID)
        let page = ids.prefix(Self.batchSize)
        var failed = 0
        for id in page {
            try Task.checkCancellation()
            do {
                // The gateway must honor cancellation. A detached timeout could
                // leave a request running when the next sweep begins.
                try await authenticationDeadline(timeout: attemptTimeout) {
                    try await coordinator.reconcile(facilityID: facilityID, reservationID: id, clock: clock)
                }
            } catch {
                try Task.checkCancellation()
                failed += 1
            }
        }
        try Task.checkCancellation()
        let next = ids.count > page.count ? page.last.map { Cursor(facilityID: facilityID, afterID: $0) } : nil
        return Batch(attempted: page.count, failed: failed, next: next)
    }

    private func candidates(after id: UUID?) async throws -> [UUID] {
        do {
            return try await authenticationDeadline {
                try await authenticationConnection(coordinator.client) { connection in
                    let query = try InventoryQueries.checkoutReconciliationCandidates(
                        facilityID: facilityID, afterID: id, pageSize: Self.batchSize + 1)
                    let rows = try await CheckoutTransaction.query(query, on: connection)
                    return try rows.map { try InventoryQueries.CheckoutReconciliationCandidatesRow(row: $0).reservationID }
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw InventoryError.unavailable
        }
    }
}
