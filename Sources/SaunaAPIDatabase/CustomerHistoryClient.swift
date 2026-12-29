import Foundation
package import PostgresNIO
import SaunaAPIIdentity

/// One facility's dedicated login, limited to the disposable cancellation database.
/// The login is shared with cancellation requests. The executable passes them on only when it is told to.
package struct CustomerHistoryClient: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Setting: String, CaseIterable {
        case passwordFile = "SAUNA_HISTORY_PASSWORD_FILE"
        case facilityID = "SAUNA_HISTORY_FACILITY_ID"
        case runID = "SAUNA_HISTORY_RUN_ID"
    }
    static let database = "sauna_cancellation_worker_test"
    static let login = "sauna_cancel_east"
    static let passwordFile = "cancellation-password"

    private let application: PostgresClient
    package let pool: PostgresClient
    package let connection: CustomerCancellationConnection
    private let facilityID: UUID
    private let runID: String

    package var description: String { "CustomerHistoryClient(<redacted>)" }
    package var debugDescription: String { description }

    init(application: PostgresClient, pool: PostgresClient, facilityID: UUID, runID: String) {
        self.application = application
        self.pool = pool
        self.facilityID = facilityID
        self.runID = runID
        connection = CustomerCancellationConnection(client: pool, facilityID: facilityID)
    }

    package static func isRequested(_ environment: [String: String]) -> Bool {
        Setting.allCases.contains { environment[$0.rawValue] != nil }
    }

    package func verifyConnections(acceptingCancellations: Bool = false) async throws {
        try await authenticationDeadline {
            for (client, login) in [(application, "sauna_app"), (pool, Self.login)] {
                try await authenticationConnection(client) { connection in
                    let rows = try await CheckoutTransaction.query(InventoryQueries.checkCustomerHistoryConnection(
                        login: login, databaseName: Self.database, runID: runID, accepting: acceptingCancellations), on: connection)
                    guard rows.count == 1 else { throw LocalDatabaseError.unavailable }
                    if login == Self.login { try await verifyFacility(on: connection) }
                }
            }
        }
        try Task.checkCancellation()
    }

    /// The login cannot read its own facility binding. The history function
    /// checks the binding first, so an unknown session distinguishes a served
    /// facility from a wrong one without reading or locking any booking.
    private func verifyFacility(on connection: PostgresConnection) async throws {
        let proof = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
        do {
            _ = try await CheckoutTransaction.query(InventoryQueries.customerReservationHistory(facilityID: facilityID,
                userID: UUID(), tokenHash: proof, reservationID: nil, anchorID: nil, pageSize: 1), on: connection)
        } catch let error as PSQLError where error.serverInfo?[.sqlState] == "28000" {
            return
        }
        throw LocalDatabaseError.unavailable
    }
}
