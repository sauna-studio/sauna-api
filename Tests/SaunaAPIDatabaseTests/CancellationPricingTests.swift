import Foundation
import Testing
@testable import SaunaAPIDatabase

struct CancellationPricingTests {
    private let facility = UUID()
    private let booking = UUID()
    private let start = Date(timeIntervalSince1970: 4_102_444_800)
    private var created: Date { start.addingTimeInterval(-172_800) }
    private var deadline: Date { created.addingTimeInterval(900) }

    private func item(_ position: Int = 0, facilityID: UUID? = nil, reservationID: UUID? = nil,
                      at: Date? = nil, units: Int = 1, price: Int64 = 3_200) -> CancellationSnapshot.Item {
        .init(facilityID: facilityID ?? facility, reservationID: reservationID ?? booking,
              position: position, startsAt: at ?? start, quantity: units, unitPriceMinor: price)
    }

    private func snapshot(_ policy: CancellationPolicy? = nil, items: [CancellationSnapshot.Item]? = nil,
                          count: Int = 1, total: Int64 = 3_200, currency: String = "JPY",
                          issued: Date? = nil, expires: Date? = nil) throws -> CancellationSnapshot {
        let reservation = PendingReservation(reservationID: booking, facilityID: facility, holdID: UUID(),
                                             expiresAt: expires ?? deadline, currency: currency, totalMinor: total)
        return try CancellationSnapshot(reservation: reservation, createdAt: issued ?? created,
                                        expectedItemCount: count, items: items ?? [item()], policy: policy)
    }

    private func payment(facilityID: UUID? = nil, reservationID: UUID? = nil, currency: String = "JPY",
                         amount: Int64 = 3_200, at: Date? = nil) -> CancellationSnapshot.ConfirmedPayment {
        .init(facilityID: facilityID ?? facility, reservationID: reservationID ?? booking,
              currency: currency, amountMinor: amount, paidAt: at ?? created.addingTimeInterval(60))
    }

    @Test func firstUseIncludesFreeItemsEvenWhenThePaidItemWasSelectedFirst() throws {
        let policy = CancellationPolicy(facilityID: facility, customer: .beforeStart, facilityClosure: nil)
        let later = start.addingTimeInterval(86_400)
        let saved = try snapshot(policy, items: [item(at: later, units: 4, price: 800), item(1, price: 0)], count: 2)
        let earlier = try saved.estimate(payment: payment(), reason: .customer, requestedAt: start.addingTimeInterval(-0.01))
        #expect(earlier == .calculated(currency: "JPY", feeMinor: 0, refundMinor: 3_200))
        for time in [start, start.addingTimeInterval(0.01), later] {
            let result = try saved.estimate(payment: payment(), reason: .customer, requestedAt: time)
            #expect(result == .calculated(currency: "JPY", feeMinor: 3_200, refundMinor: 0))
        }
    }

    @Test(arguments: [false, true])
    func mvpDeadlineIncludesTheFreeVisitAndNeverDecidesAClosure(freeFirst: Bool) throws {
        let policy = CancellationPolicy(facilityID: facility, customer: .atLeast24HoursBefore,
                                        facilityClosure: .manualReview)
        let later = start.addingTimeInterval(86_400)
        let lines = freeFirst
            ? [item(price: 0), item(1, at: later)]
            : [item(at: later), item(1, price: 0)]
        let saved = try snapshot(policy, items: lines, count: 2)
        let cutoff = start.addingTimeInterval(-86_400)
        for delta in [-0.000001, 0, 0.000001] {
            let instant = cutoff.addingTimeInterval(delta)
            let estimate = try saved.estimate(payment: payment(), reason: .customer, requestedAt: instant)
            #expect(estimate == .calculated(currency: "JPY", feeMinor: delta > 0 ? 3_200 : 0,
                                            refundMinor: delta > 0 ? 0 : 3_200))
            #expect(try saved.estimate(payment: payment(), reason: .facilityClosure, requestedAt: instant) == .needsReview)
        }
    }

    @Test func exactlyTwentyFourHoursIsRefundableAndSavingNewRulesCannotMoveTheCutoff() throws {
        var policy = CancellationPolicy(facilityID: facility, customer: .atLeast24HoursBefore, facilityClosure: .fullRefund)
        let saved = try snapshot(policy)
        policy = CancellationPolicy(facilityID: facility, customer: .beforeStart, facilityClosure: .manualReview)
        let changed = try snapshot(policy)
        let cutoff = start.addingTimeInterval(-86_400)
        for time in [cutoff.addingTimeInterval(-0.01), cutoff] {
            let result = try saved.estimate(payment: payment(), reason: .customer, requestedAt: time)
            #expect(result == .calculated(currency: "JPY", feeMinor: 0, refundMinor: 3_200))
        }
        let later = cutoff.addingTimeInterval(0.01)
        #expect(try saved.estimate(payment: payment(), reason: .customer, requestedAt: later)
                == .calculated(currency: "JPY", feeMinor: 3_200, refundMinor: 0))
        #expect(try changed.estimate(payment: payment(), reason: .customer, requestedAt: later)
                == .calculated(currency: "JPY", feeMinor: 0, refundMinor: 3_200))
        #expect(try saved.estimate(payment: payment(), reason: .facilityClosure, requestedAt: start)
                == .calculated(currency: "JPY", feeMinor: 0, refundMinor: 3_200))
        #expect(try changed.estimate(payment: payment(), reason: .facilityClosure, requestedAt: start) == .needsReview)
    }

    @Test func unsetRulesLeaveTheAmountUndecidedForEachReasonIndependently() throws {
        let missing = try snapshot()
        let customerOnly = try snapshot(.init(facilityID: facility, customer: .beforeStart, facilityClosure: nil))
        let closureOnly = try snapshot(.init(facilityID: facility, customer: nil, facilityClosure: .fullRefund))
        for saved in [missing, closureOnly] {
            #expect(try saved.estimate(payment: payment(), reason: .customer, requestedAt: start) == .needsReview)
        }
        for saved in [missing, customerOnly] {
            #expect(try saved.estimate(payment: payment(), reason: .facilityClosure, requestedAt: start) == .needsReview)
        }
    }

    @Test func exactMaximumAmountAndCurrencySurviveBothOutcomes() throws {
        let saved = try snapshot(.init(facilityID: facility, customer: .beforeStart, facilityClosure: .fullRefund),
                                 items: [item(price: .max)], total: .max, currency: "USD")
        let paid = payment(currency: "USD", amount: .max, at: created)
        #expect(try saved.estimate(payment: paid, reason: .customer, requestedAt: created)
                == .calculated(currency: "USD", feeMinor: 0, refundMinor: .max))
        #expect(try saved.estimate(payment: paid, reason: .customer, requestedAt: start)
                == .calculated(currency: "USD", feeMinor: .max, refundMinor: 0))
    }

    @Test func mismatchedPoliciesLinesAndPositionsCannotChangeTheFirstUse() {
        #expect(throws: FacilityStoreError.invalidInput) {
            try snapshot(.init(facilityID: UUID(), customer: .beforeStart, facilityClosure: .fullRefund))
        }
        for line in [item(facilityID: UUID()), item(reservationID: UUID()), item(1), item(-1)] {
            #expect(throws: FacilityStoreError.invalidInput) { try snapshot(items: [line]) }
        }
        #expect(throws: FacilityStoreError.invalidInput) { try snapshot(items: [], count: 0) }
        #expect(throws: FacilityStoreError.invalidInput) { try snapshot(items: [item()], count: 2) }
        #expect(throws: FacilityStoreError.invalidInput) { try snapshot(items: [item(1)], count: 2) }
        #expect(throws: FacilityStoreError.invalidInput) { try snapshot(items: [item(), item(price: 0)], count: 2) }
        let tooMany = (0...16).map { item($0, price: $0 == 0 ? 3_200 : 0) }
        #expect(throws: FacilityStoreError.invalidInput) { try snapshot(items: tooMany, count: tooMany.count) }
    }

    @Test func badUnitsOverflowAndMismatchedTotalsNeverProduceAnEstimate() {
        for line in [item(units: 0), item(units: -1, price: -3_200), item(price: 3_199), item(price: 3_201),
                     item(units: 2, price: .max)] {
            #expect(throws: FacilityStoreError.invalidInput) { try snapshot(items: [line]) }
        }
        #expect(throws: FacilityStoreError.invalidInput) {
            try snapshot(items: [item(price: .max), item(1, price: 1)], count: 2, total: .max)
        }
        for invalidTotal in [Int64.zero, -1, .min] {
            #expect(throws: FacilityStoreError.invalidInput) {
                try snapshot(items: [item(price: invalidTotal)], total: invalidTotal)
            }
        }
        let tooManyUnits = Int(Int32.max) + 1
        #expect(throws: FacilityStoreError.invalidInput) {
            try snapshot(items: [item(units: tooManyUnits, price: 1)], total: Int64(tooManyUnits))
        }
        for currency in ["jpy", "JP", "JPY ", "123"] {
            #expect(throws: FacilityStoreError.invalidInput) { try snapshot(currency: currency) }
        }
    }

    @Test func currencyCodesRequireIdenticalBytesEvenWhenUnicodeTreatsTheLettersAsEqual() throws {
        let saved = try snapshot(.init(facilityID: facility, customer: .beforeStart, facilityClosure: nil),
                                 currency: "KRW")
        #expect(throws: FacilityStoreError.invalidInput) {
            try saved.estimate(payment: payment(currency: "\u{212A}RW"), reason: .customer, requestedAt: start)
        }
    }

    @Test func paymentMustMatchThisReservationAndPrecedeTheHoldDeadline() throws {
        let saved = try snapshot(.init(facilityID: facility, customer: .beforeStart, facilityClosure: .fullRefund))
        for invalid in [payment(facilityID: UUID()), payment(reservationID: UUID()), payment(currency: "USD"),
                        payment(amount: 3_199), payment(amount: 3_201), payment(at: created.addingTimeInterval(-1)),
                        payment(at: deadline), payment(at: deadline.addingTimeInterval(1))] {
            #expect(throws: FacilityStoreError.invalidInput) {
                try saved.estimate(payment: invalid, reason: .facilityClosure, requestedAt: start)
            }
        }
        let onTime = payment(at: deadline.addingTimeInterval(-0.01))
        #expect(try saved.estimate(payment: onTime, reason: .customer, requestedAt: deadline)
                == .calculated(currency: "JPY", feeMinor: 0, refundMinor: 3_200))
        #expect(throws: FacilityStoreError.invalidInput) {
            try saved.estimate(payment: onTime, reason: .customer, requestedAt: created)
        }
    }

    @Test func aWholeSecondPaymentMayTruncateTheCreationTimeButNeverTheCancellationTime() throws {
        let issued = created.addingTimeInterval(0.8)
        let saved = try snapshot(.init(facilityID: facility, customer: .beforeStart, facilityClosure: nil),
                                 issued: issued)
        let rounded = payment(at: created)
        #expect(try saved.estimate(payment: rounded, reason: .customer, requestedAt: issued)
                == .calculated(currency: "JPY", feeMinor: 0, refundMinor: 3_200))
        let earlier = created.addingTimeInterval(0.7)
        #expect(throws: FacilityStoreError.invalidInput) {
            try saved.estimate(payment: payment(at: earlier), reason: .customer, requestedAt: issued)
        }
        #expect(throws: FacilityStoreError.invalidInput) {
            try saved.estimate(payment: rounded, reason: .customer, requestedAt: earlier)
        }
    }

    @Test func invalidDatesCannotSteerTheRefundDecision() throws {
        let saved = try snapshot()
        #expect(throws: FacilityStoreError.invalidInput) { try snapshot(issued: deadline) }
        #expect(throws: FacilityStoreError.invalidInput) { try snapshot(expires: start.addingTimeInterval(1)) }
        #expect(throws: FacilityStoreError.invalidInput) {
            try snapshot(items: [item(at: start.addingTimeInterval(1))])
        }
        for value in [Double.nan, .infinity, -.infinity] {
            let invalid = Date(timeIntervalSince1970: value)
            #expect(throws: FacilityStoreError.invalidInput) { try snapshot(issued: invalid) }
            #expect(throws: FacilityStoreError.invalidInput) { try snapshot(expires: invalid) }
            #expect(throws: FacilityStoreError.invalidInput) { try snapshot(items: [item(at: invalid)]) }
            #expect(throws: FacilityStoreError.invalidInput) {
                try saved.estimate(payment: payment(at: invalid), reason: .customer, requestedAt: start)
            }
            #expect(throws: FacilityStoreError.invalidInput) {
                try saved.estimate(payment: payment(), reason: .customer, requestedAt: invalid)
            }
        }
    }
}
