package import Foundation
import Logging
package import PostgresNIO
import SaunaAPIIdentity

package struct InventoryExpiryStore: Sendable {
    private let client: PostgresClient
    private let facilityID: UUID
    private let asOf: Date?
    private let beforeRelease: @Sendable () async throws -> Void

    package init(client: PostgresClient, facilityID: UUID) {
        self.client = client
        self.facilityID = facilityID
        self.asOf = nil
        self.beforeRelease = {}
    }

    // The runtime must use the database clock. Only tests inside this module
    // can advance the deadline or interrupt the transaction before releasing.
    init(client: PostgresClient, facilityID: UUID, asOf: Date,
         beforeRelease: @escaping @Sendable () async throws -> Void = {}) {
        self.client = client
        self.facilityID = facilityID
        self.asOf = asOf
        self.beforeRelease = beforeRelease
    }

    package func expireNext() async throws -> Bool {
        // A busy claim may still block after the facility was locked. Bound
        // the whole lease so a stalled worker cannot keep the facility locked.
        try await authenticationDeadline {
            try await expireInTransaction()
        }
    }

    private func expireInTransaction() async throws -> Bool {
        try await authenticationTransaction(client) { connection in
            let logger = Logger(label: "SaunaInventoryExpiry") { _ in SwiftLogNoOpLogHandler() }
            func query(_ sql: PostgresQuery) async throws -> [PostgresRow] {
                try Task.checkCancellation()
                return try await connection.query(sql, logger: logger).collect()
            }

            // A disconnected client may not be noticed while PostgreSQL is
            // waiting for another writer. Bound that wait on the server too.
            _ = try await query(InventoryQueries.boundExpiryLockWait())
            guard try await !query(InventoryQueries.tryLockExpiryFacility(facilityID: facilityID)).isEmpty
            else { return false }
            let due = try await query(InventoryQueries.nextExpiringHold(facilityID: facilityID, asOf: asOf))
            guard let row = due.first else {
                return try await !query(InventoryQueries.expireStandaloneClaim(facilityID: facilityID, asOf: asOf)).isEmpty
            }
            let hold = try InventoryQueries.NextExpiringHoldRow(row: row)
            if hold.state == "pending_payment" {
                let linked = try await query(InventoryQueries.lockLinkedReservation(facilityID: facilityID,
                    holdID: hold.id, userID: hold.userID))
                guard let link = linked.first else { return false }
                let booking = try InventoryQueries.LockLinkedReservationRow(row: link)
                // A payment may have started while we were waiting for the
                // reservation. Check its state again in a fresh statement.
                guard !booking.checkoutStarted, booking.status == "pending_payment", booking.paymentStatus == "not_started",
                      try await query(InventoryQueries.expirePendingReservation(facilityID: facilityID,
                        reservationID: booking.id, userID: hold.userID, holdID: hold.id, asOf: asOf)).count == 1
                else { return false }
            }
            guard try await query(InventoryQueries.expireLockedHold(facilityID: facilityID, holdID: hold.id,
                userID: hold.userID, expectedState: hold.state, asOf: asOf)).count == 1 else {
                throw InventoryError.conflict
            }
            try await beforeRelease()
            _ = try await query(InventoryQueries.releaseHoldClaims(facilityID: facilityID, holdID: hold.id))
            return true
        }
    }
}
