import Foundation

protocol CheckoutConfirmationReading: Sendable {
    func outcome(for candidate: CheckoutConfirmationCandidate) async throws -> CheckoutConfirmationOutcome
}

extension CheckoutConfirmationStore: CheckoutConfirmationReading {}

struct CustomerCancellationBasis: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    typealias Row = InventoryQueries.CustomerCancellationBasisRow
    private let booking: Row
    private let items: [Row]
    let candidate: CheckoutConfirmationCandidate

    var description: String { "CustomerCancellationBasis(<redacted>)" }
    var debugDescription: String { description }

    init(rows: [Row]) throws {
        guard let first = rows.first else { throw InventoryError.notAvailable }
        guard (1...16).contains(rows.count), first.savedCount == rows.count, first.quotedCount == rows.count,
              first.positionCount == rows.count,
              rows.enumerated().allSatisfy({ $0.offset == $0.element.position }),
              CheckoutAttempt.validID(first.eventID, prefix: "evt_"),
              CheckoutAttempt.validID(first.sessionID, prefix: "cs_test_"),
              CheckoutAttempt.validID(first.paymentID, prefix: "pi_") else { throw InventoryError.unavailable }
        booking = first
        items = rows
        candidate = CheckoutConfirmationCandidate(facilityID: first.facilityID, reservationID: first.reservationID,
            holdID: first.holdID, quoteID: first.quoteID, createKey: first.createKey, eventID: first.eventID,
            eventType: first.eventType, sessionID: first.sessionID, paymentID: first.paymentID,
            currency: first.currency, totalMinor: first.totalMinor, createdMicroseconds: first.createdMicroseconds,
            expiresMicroseconds: first.expiresMicroseconds, paidMicroseconds: first.paidMicroseconds)
    }

    func matches(_ other: Self) -> Bool {
        // The protected outcome identifies the payment, not the customer, rule or lines.
        candidate.matches(other.candidate) && booking.userID == other.booking.userID &&
            booking.bookedMicroseconds == other.booking.bookedMicroseconds &&
            booking.policyMicroseconds == other.booking.policyMicroseconds &&
            booking.customerRule == other.booking.customerRule && booking.closureRule == other.booking.closureRule &&
            items.elementsEqual(other.items) { a, b in
                a.itemID == b.itemID && a.productID == b.productID && a.startsAt == b.startsAt &&
                    a.endsAt == b.endsAt && a.quantity == b.quantity && a.unitPriceMinor == b.unitPriceMinor
            }
    }

    func estimate(at now: Date) throws -> CancellationSnapshot.Estimate {
        let customer: CancellationPolicy.Customer
        switch booking.customerRule {
        case "before_start": customer = .beforeStart
        case "at_least_24_hours_before": customer = .atLeast24HoursBefore
        default: return .needsReview
        }
        let reservation = PendingReservation(reservationID: booking.reservationID, facilityID: booking.facilityID,
            holdID: booking.holdID, expiresAt: date(booking.expiresMicroseconds), currency: booking.currency,
            totalMinor: booking.totalMinor)
        let snapshot = try CancellationSnapshot(reservation: reservation, createdAt: date(booking.bookedMicroseconds),
            expectedItemCount: Int(booking.quotedCount), items: items.map { row in
                .init(facilityID: row.facilityID, reservationID: row.reservationID, position: row.position,
                      startsAt: row.startsAt, quantity: row.quantity, unitPriceMinor: row.unitPriceMinor)
            }, policy: CancellationPolicy(facilityID: booking.facilityID, customer: customer, facilityClosure: nil))
        return try snapshot.estimate(payment: .init(facilityID: candidate.facilityID, reservationID: candidate.reservationID,
            currency: candidate.currency, amountMinor: candidate.totalMinor, paidAt: date(candidate.paidMicroseconds)),
            reason: .customer, requestedAt: now)
    }

    private func date(_ microseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(microseconds) / 1_000_000)
    }
}
