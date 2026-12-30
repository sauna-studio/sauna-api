package import Foundation
import PostgresNIO
import SaunaAPIIdentity
import Synchronization

package struct CustomerReservationRecord: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    package enum Status: String, Sendable {
        case pendingPayment = "pending_payment", processing, awaitingConfirmation = "awaiting_confirmation"
        case confirmed, expired, cancelled, underReview = "under_review"
    }
    package enum Payment: String, Sendable {
        case notStarted = "not_started", checkoutStarted = "checkout_started", processing, paid, expired, unknown
    }
    package enum Refund: String, Sendable { case none, notRequired = "not_required", pending, succeeded, failed }
    package enum Handling: String, Sendable { case facilityRefund = "facility_refund", facilityChecked = "facility_checked" }
    package enum Action: Sendable { case startCheckout, resumeCheckout, cancelHold, previewCancellation }

    package let reservationID, holdID: UUID
    package let createdAt: Date
    package let terms: CheckoutTerms
    package let status: Status
    package let payment: Payment
    package let refund: Refund
    package let needsReview: Bool
    /// What the facility states about a refund that it handles by hand. It confirms nothing.
    package let handling: Handling?
    package let cancelledByFacility: Bool
    private let candidates: [Action]

    package var description: String { "CustomerReservationRecord(<redacted>)" }
    package var debugDescription: String { description }

    init(reservationID: UUID, holdID: UUID, createdAt: Date, terms: CheckoutTerms, status: String, payment: String,
         refund: String, needsReview: Bool, checkoutAction: String, cancellationAction: String,
         byFacility: Bool, handling: String? = nil) throws {
        guard let status = Status(rawValue: status), let payment = Payment(rawValue: payment),
              let refund = Refund(rawValue: refund), terms.totalMinor >= 0 else { throw FacilityStoreError.unavailable }
        guard (status == .underReview) == (payment == .unknown),
              needsReview || (status != .underReview && refund != .failed),
              // The facility always returns the whole amount of a paid booking.
              !byFacility || (status == .cancelled && payment == .paid && refund != .none && refund != .notRequired) else { throw FacilityStoreError.unavailable }
        self.handling = try handling.map {
            // A confirmed refund says more than a statement, and a kept booking has nothing to handle.
            guard let handling = Handling(rawValue: $0), status == .cancelled, refund == .pending || refund == .failed else {
                throw FacilityStoreError.unavailable
            }
            return handling
        }
        // The database selects the candidates. An unexpected pair means that
        // the installed functions differ from this build, so offer nothing.
        let checkout: Action? = switch (checkoutAction, status, payment) {
        case ("none", _, _): nil
        case ("start", .pendingPayment, .notStarted): .startCheckout
        case ("resume", .pendingPayment, .checkoutStarted): .resumeCheckout
        default: throw FacilityStoreError.unavailable
        }
        let cancellation: Action? = switch (cancellationAction, status, payment) {
        case ("none", _, _): nil
        case ("cancel_hold", .pendingPayment, .notStarted): .cancelHold
        case ("preview", .confirmed, .paid): .previewCancellation
        default: throw FacilityStoreError.unavailable
        }
        candidates = [checkout, cancellation].compactMap { $0 }
        guard candidates.isEmpty || !needsReview else { throw FacilityStoreError.unavailable }
        self.reservationID = reservationID
        self.holdID = holdID
        self.createdAt = createdAt
        self.terms = terms
        self.status = status
        self.payment = payment
        self.refund = refund
        self.needsReview = needsReview
        cancelledByFacility = byFacility
    }

    fileprivate init(_ row: InventoryQueries.CustomerReservationHistoryRow) throws {
        try self.init(reservationID: row.bookingID, holdID: row.holdID, createdAt: row.bookedAt,
            terms: CheckoutTerms(currency: row.currency, totalMinor: row.totalMinor, expiresAt: row.expiresAt),
            status: row.reservationState, payment: row.paymentState, refund: row.refundState,
            needsReview: row.needsReview, checkoutAction: row.checkoutAction, cancellationAction: row.cancellationAction,
            byFacility: row.byFacility, handling: row.refundHandling)
    }

    /// Resuming also depends on the terms: the gateway validates them before
    /// it reads or recreates a checkout, so an unacceptable order cannot succeed.
    package func actions(checkout gateway: (any CheckoutGateway)?, holds: Bool, cancellation: Bool) -> [Action] {
        candidates.filter { action in
            switch action {
            case .startCheckout, .resumeCheckout: gateway?.canStart(terms) == true
            case .cancelHold: holds
            case .previewCancellation: cancellation
            }
        }
    }
}

protocol CustomerReservationHistoryReading: Sendable {
    func read(_ request: CustomerReservationHistoryRequest) async throws -> [InventoryQueries.CustomerReservationHistoryRow]
}

extension CustomerCancellationStore: CustomerReservationHistoryReading {
    func read(_ request: CustomerReservationHistoryRequest) async throws
        -> [InventoryQueries.CustomerReservationHistoryRow] {
        guard request.facilityID == facilityID else { throw FacilityStoreError.unavailable }
        let answer = Mutex<(any Error)?>(nil)
        do {
            return try await authenticationDeadline {
                // Closing the client socket does not end a backend that waits for
                // a row lock. Bound the wait in the database as well.
                try await authenticationTransaction(client) { connection in
                    _ = try await CheckoutTransaction.query(InventoryQueries.boundExpiryLockWait(), on: connection)
                    do {
                        return try await CheckoutTransaction.query(request.query(), on: connection)
                            .map(InventoryQueries.CustomerReservationHistoryRow.init(row:))
                    } catch let error as PSQLError {
                        // Only the function's own answers have a public meaning. A login
                        // failure can share 28000, so do not translate errors outside the query.
                        let translated: any Error = switch error.serverInfo?[.sqlState] {
                        case "28000": AuthenticationError.rejected
                        case "P0002": FacilityStoreError.notAvailable
                        default: FacilityStoreError.unavailable
                        }
                        answer.withLock { $0 = translated }
                        throw translated
                    }
                }
            }
        } catch {
            // The driver closes the connection after a class 28 error. The
            // rollback then fails and must not replace a rejected session.
            throw catalogError(answer.withLock { $0 } ?? error)
        }
    }
}

extension CustomerCancellationConnection {
    package func reservations(for customer: FacilityService, facilityID: UUID, before: UUID?, limit: Int) async throws
        -> (reservations: [CustomerReservationRecord], nextBefore: UUID?) {
        guard (1...20).contains(limit) else { throw FacilityStoreError.invalidInput }
        let rows = try await customer.customerReservationHistory(facilityID: facilityID,
            selection: .page(before: before, limit: limit), using: store)
        guard rows.count <= limit, Set(rows.map(\.bookingID)).count == rows.count,
              rows.allSatisfy({ $0.itemPosition == nil && $0.hasMore == rows[0].hasMore }) else {
            throw FacilityStoreError.unavailable
        }
        let page = try rows.map(CustomerReservationRecord.init)
        return (page, rows.last?.hasMore == true ? page.last?.reservationID : nil)
    }

    package func reservation(for customer: FacilityService, facilityID: UUID, reservationID: UUID) async throws
        -> (reservation: CustomerReservationRecord, items: [CustomerReservationLine]) {
        let rows = try await customer.customerReservationHistory(facilityID: facilityID,
            selection: .detail(reservationID), using: store)
        guard let first = rows.first, rows.count <= 16, rows.allSatisfy({ $0.bookingID == reservationID }) else {
            throw FacilityStoreError.unavailable
        }
        var total: Int64 = 0
        let items = try rows.enumerated().map { index, row in
            guard row.itemPosition == index, let product = row.productID, let name = row.productName,
                  let start = row.startsAt, let end = row.endsAt, start < end,
                  let quantity = row.quantity, quantity > 0, let price = row.unitPriceMinor else {
                throw FacilityStoreError.unavailable
            }
            try validateProductResponseName(name)
            let (amount, overflow) = price.multipliedReportingOverflow(by: Int64(quantity))
            guard !overflow, amount >= 0, amount <= first.totalMinor - total else { throw FacilityStoreError.unavailable }
            total += amount
            return CustomerReservationLine(productID: product, productName: name, startsAt: start, endsAt: end,
                                           quantity: quantity, unitPriceMinor: price, totalMinor: amount)
        }
        guard total == first.totalMinor else { throw FacilityStoreError.unavailable }
        return (try CustomerReservationRecord(first), items)
    }
}
