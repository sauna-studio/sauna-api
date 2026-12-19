import Foundation
import PostgresNIO
import SaunaAPIIdentity

package struct CheckoutReceiptRecovery: Sendable {
    struct Target: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
        let facilityID, reservationID: UUID
        let sessionID, paymentID: String
        var description: String { "CheckoutReceiptRecovery.Target(<redacted>)" }
        var debugDescription: String { description }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.facilityID == rhs.facilityID && lhs.reservationID == rhs.reservationID &&
                lhs.sessionID.utf8.elementsEqual(rhs.sessionID.utf8) && lhs.paymentID.utf8.elementsEqual(rhs.paymentID.utf8)
        }
    }

    struct Association: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let target: Target
        let eventID: String
        var description: String { "CheckoutReceiptRecovery.Association(<redacted>)" }
        var debugDescription: String { description }
    }

    package struct Cursor: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        fileprivate let facilityID, afterID: UUID
        package var description: String { "CheckoutReceiptRecovery.Cursor(<redacted>)" }
        package var debugDescription: String { description }
    }

    package struct Batch: Sendable {
        package let attempted, recovered, alreadyReceived, missingReference, failed: Int
        package let next: Cursor?
    }

    private enum Result: Sendable { case recovered, alreadyReceived, missingReference }
    private typealias Candidate = InventoryQueries.MissingCheckoutReceiptsRow
    typealias Locate = @Sendable (Target) async throws -> [Association]
    private static let batchSize = 32
    private let client: PostgresClient
    private let facilityID: UUID
    private let transport: any StripeTransport
    private let gateway: StripeCheckoutGateway
    private let locate: Locate

    init(client: PostgresClient, facilityID: UUID, transport: any StripeTransport, reservationPage: URL,
         locate: @escaping Locate) throws {
        self.client = client
        self.facilityID = facilityID
        self.transport = transport
        self.gateway = try StripeCheckoutGateway(transport: transport, reservationPage: reservationPage)
        self.locate = locate
    }

    package func reconcile(after cursor: Cursor? = nil) async throws -> Batch {
        try Task.checkCancellation()
        if let cursor, cursor.facilityID != facilityID { throw InventoryError.invalidInput }
        let rows: [Candidate]
        do {
            rows = try await authenticationDeadline {
                try await authenticationConnection(client) { connection in
                    let query = try InventoryQueries.missingCheckoutReceipts(
                        facilityID: facilityID, afterID: cursor?.afterID, onlyID: nil, pageSize: Self.batchSize + 1)
                    return try await CheckoutTransaction.query(query, on: connection).map { try Candidate(row: $0) }
                }
            }
        } catch {
            try Task.checkCancellation()
            throw InventoryError.unavailable
        }
        let page = rows.prefix(Self.batchSize)
        var recovered = 0, alreadyReceived = 0, missingReference = 0, failed = 0
        for candidate in page {
            try Task.checkCancellation()
            do {
                let result = try await authenticationDeadline { try await recover(candidate) }
                switch result {
                case .recovered: recovered += 1
                case .alreadyReceived: alreadyReceived += 1
                case .missingReference: missingReference += 1
                }
            } catch {
                try Task.checkCancellation()
                failed += 1
            }
        }
        try Task.checkCancellation()
        let next = rows.count > page.count ? page.last.map { Cursor(facilityID: facilityID, afterID: $0.reservationID) } : nil
        return Batch(attempted: page.count, recovered: recovered, alreadyReceived: alreadyReceived,
                     missingReference: missingReference, failed: failed, next: next)
    }

    private func recover(_ candidate: Candidate) async throws -> Result {
        try Task.checkCancellation()
        guard facilityID == candidate.facilityID, candidate.expiresMicroseconds % 1_000_000 == 0,
              CheckoutAttempt.validID(candidate.sessionID, prefix: "cs_test_"),
              CheckoutAttempt.validID(candidate.paymentID, prefix: "pi_") else { throw InventoryError.conflict }
        let target = Target(facilityID: facilityID, reservationID: candidate.reservationID,
                            sessionID: candidate.sessionID, paymentID: candidate.paymentID)
        let order = CheckoutOrder(facilityID: facilityID, reservationID: candidate.reservationID,
            currency: candidate.currency, totalMinor: candidate.totalMinor,
            expiresAt: Date(timeIntervalSince1970: Double(candidate.expiresMicroseconds / 1_000_000)),
            createKey: candidate.createKey)
        let reference = try gateway.reference(for: order)
        let matches = try await locate(target)
        try Task.checkCancellation()
        if matches.isEmpty { return .missingReference }
        guard matches.count == 1, let match = matches.first, match.target == target,
              CheckoutAttempt.validID(match.eventID, prefix: "evt_") else { throw InventoryError.conflict }
        let event = try await CheckoutEvent.retrieve(match.eventID, reference: reference, using: transport)
        guard event.paid, event.sessionID == candidate.sessionID, event.paymentID == candidate.paymentID,
              event.totalMinor == candidate.totalMinor, event.currency.utf8.elementsEqual(candidate.currency.utf8)
        else { throw InventoryError.conflict }
        try Task.checkCancellation()
        return try await authenticationTransaction(client) { connection in
            let tx = CheckoutTransaction(connection: connection, facilityID: facilityID,
                                         reservationID: candidate.reservationID)
            _ = try await tx.query(InventoryQueries.boundExpiryLockWait())
            guard let attempt = try await tx.current(), attempt.row.state == "paid_on_time",
                  attempt.userID == candidate.userID, attempt.holdID == candidate.holdID,
                  attempt.order == order else { throw InventoryError.conflict }

            // A different worker or the webhook receiver may have committed
            // during the lookup or while the reservation locks were pending.
            let recheck = try InventoryQueries.missingCheckoutReceipts(
                facilityID: facilityID, afterID: nil, onlyID: candidate.reservationID, pageSize: 1)
            guard let row = try await tx.query(recheck).first, try candidate.matches(Candidate(row: row)) else {
                throw InventoryError.conflict
            }
            let insert = try InventoryQueries.insertRecoveredReceipt(
                eventID: event.eventID, eventType: event.eventType, facilityID: facilityID,
                reservationID: candidate.reservationID, sessionID: candidate.sessionID, paymentID: candidate.paymentID)
            if try await !tx.query(insert).isEmpty { return .recovered }
            let duplicate = try InventoryQueries.matchCheckoutReceipt(
                eventID: event.eventID, facilityID: facilityID, reservationID: candidate.reservationID,
                sessionID: candidate.sessionID, eventType: event.eventType, paid: true, paymentID: candidate.paymentID)
            guard try await !tx.query(duplicate).isEmpty else { throw InventoryError.conflict }
            return .alreadyReceived
        }
    }
}

private extension InventoryQueries.MissingCheckoutReceiptsRow {
    func matches(_ other: Self) -> Bool {
        facilityID == other.facilityID && reservationID == other.reservationID && userID == other.userID &&
            holdID == other.holdID && quoteID == other.quoteID && createKey == other.createKey &&
            currency == other.currency && totalMinor == other.totalMinor &&
            sessionID == other.sessionID && paymentID == other.paymentID &&
            createdMicroseconds == other.createdMicroseconds && expiresMicroseconds == other.expiresMicroseconds &&
            paidMicroseconds == other.paidMicroseconds
    }
}
