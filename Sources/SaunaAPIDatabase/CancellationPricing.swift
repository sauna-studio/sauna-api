import Foundation

struct CancellationPolicy: Sendable {
    enum Customer: Sendable { case beforeStart, atLeast24HoursBefore }
    enum FacilityClosure: Sendable { case fullRefund, manualReview }

    let facilityID: UUID
    let customer: Customer?
    let facilityClosure: FacilityClosure?
}

struct CancellationSnapshot: Sendable {
    struct Item: Sendable {
        let facilityID: UUID
        let reservationID: UUID
        let position: Int
        let startsAt: Date
        let quantity: Int
        let unitPriceMinor: Int64
    }

    // For synthetic evaluations only. A checkout event alone is not proof of a
    // confirmed reservation or of the absence of previous refunds (#26, #27).
    struct ConfirmedPayment: Sendable {
        let facilityID: UUID
        let reservationID: UUID
        let currency: String
        let amountMinor: Int64
        let paidAt: Date
    }

    enum Reason: Sendable { case customer, facilityClosure }

    enum Estimate: Sendable, Equatable {
        case needsReview
        case calculated(currency: String, feeMinor: Int64, refundMinor: Int64)
    }

    private let reservation: PendingReservation
    private let createdAt: Date
    private let firstUse: Date
    private let policy: CancellationPolicy?

    init(reservation: PendingReservation, createdAt: Date, expectedItemCount: Int,
         items: [Item], policy: CancellationPolicy?) throws {
        guard policy == nil || policy?.facilityID == reservation.facilityID,
              reservation.currency.utf8.count == 3, reservation.currency.utf8.allSatisfy({ (65...90).contains($0) }),
              reservation.totalMinor > 0,
              Self.valid(createdAt), Self.valid(reservation.expiresAt), createdAt < reservation.expiresAt,
              (1...16).contains(expectedItemCount), items.count == expectedItemCount else {
            throw FacilityStoreError.invalidInput
        }
        var positions = Set<Int>()
        var remaining = reservation.totalMinor
        for item in items {
            guard item.facilityID == reservation.facilityID, item.reservationID == reservation.reservationID,
                  items.indices.contains(item.position), positions.insert(item.position).inserted,
                  Self.valid(item.startsAt), item.startsAt >= reservation.expiresAt,
                  item.startsAt.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 60) == 0,
                  (1...Int(Int32.max)).contains(item.quantity), item.unitPriceMinor >= 0 else {
                throw FacilityStoreError.invalidInput
            }
            let (amount, overflow) = item.unitPriceMinor.multipliedReportingOverflow(by: Int64(item.quantity))
            guard !overflow, amount <= remaining else { throw FacilityStoreError.invalidInput }
            remaining -= amount
        }
        // A zero-price line can determine the deadline even though omitting it
        // would not change the amount. Positions reflect selection order only.
        guard remaining == 0, let firstUse = items.map(\.startsAt).min() else {
            throw FacilityStoreError.invalidInput
        }
        self.reservation = reservation
        self.createdAt = createdAt
        self.firstUse = firstUse
        self.policy = policy
    }

    func estimate(payment: ConfirmedPayment, reason: Reason, requestedAt: Date) throws -> Estimate {
        // A whole-second payment timestamp can omit the fraction of the creation
        // second. There is no tolerance at the hold deadline (ADR-0033).
        guard payment.facilityID == reservation.facilityID, payment.reservationID == reservation.reservationID,
              payment.currency.utf8.elementsEqual(reservation.currency.utf8),
              payment.amountMinor == reservation.totalMinor,
              Self.valid(payment.paidAt), Self.valid(requestedAt),
              payment.paidAt >= createdAt || payment.paidAt.timeIntervalSinceReferenceDate ==
                  createdAt.timeIntervalSinceReferenceDate.rounded(.down),
              payment.paidAt < reservation.expiresAt, requestedAt >= createdAt, requestedAt >= payment.paidAt else {
            throw FacilityStoreError.invalidInput
        }
        let fullRefund: Bool
        switch reason {
        case .customer:
            switch policy?.customer {
            case .beforeStart: fullRefund = requestedAt < firstUse
            case .atLeast24HoursBefore: fullRefund = requestedAt <= firstUse.addingTimeInterval(-86_400)
            case nil: return .needsReview
            }
        case .facilityClosure:
            switch policy?.facilityClosure {
            case .fullRefund: fullRefund = true
            case .manualReview, nil: return .needsReview
            }
        }
        let refund = fullRefund ? reservation.totalMinor : 0
        return .calculated(currency: reservation.currency, feeMinor: reservation.totalMinor - refund,
                           refundMinor: refund)
    }

    private static func valid(_ date: Date) -> Bool {
        // Match the four-digit years supported by the booking contract.
        (-62_135_596_800..<253_402_300_800).contains(date.timeIntervalSince1970)
    }
}
