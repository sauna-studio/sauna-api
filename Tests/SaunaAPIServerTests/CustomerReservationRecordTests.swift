import Foundation
import PostgresNIO
@testable import SaunaAPIDatabase
@testable import SaunaAPIServer
import Testing

struct CustomerReservationRecordTests {
    private let deadline = Date(timeIntervalSince1970: 2_000_000_900)

    private func record(_ status: String, _ payment: String, refund: String = "none", review: Bool = false,
                        checkout: String = "none", cancellation: String = "none",
                        total: Int64 = 3200, byFacility: Bool = false, handling: String? = nil) throws -> CustomerReservationRecord {
        try CustomerReservationRecord(reservationID: UUID(), holdID: UUID(), createdAt: deadline.addingTimeInterval(-900),
            terms: CheckoutTerms(currency: "JPY", totalMinor: total, expiresAt: deadline), status: status, payment: payment,
            refund: refund, needsReview: review, checkoutAction: checkout, cancellationAction: cancellation,
            byFacility: byFacility, handling: handling)
    }

    private func stripe(at time: Double = 2_000_000_000) throws -> StripeCheckoutGateway {
        try StripeSessionFixture([]).gateway(now: { Date(timeIntervalSince1970: time) })
    }

    @Test func checkoutIsOfferedOnlyWithAGatewayThatAcceptsTheSavedTerms() throws {
        let start = try record("pending_payment", "not_started", checkout: "start", cancellation: "cancel_hold")
        #expect(start.actions(checkout: nil, holds: true, cancellation: true) == [.cancelHold])
        #expect(start.actions(checkout: CheckoutStub(), holds: true, cancellation: true) == [.startCheckout, .cancelHold])
        #expect(try start.actions(checkout: stripe(), holds: true, cancellation: true) == [.startCheckout, .cancelHold])
        #expect(try start.actions(checkout: stripe(at: 2_000_000_900), holds: true, cancellation: true) == [.cancelHold])
        let resume = try record("pending_payment", "checkout_started", checkout: "resume")
        #expect(resume.actions(checkout: nil, holds: true, cancellation: true).isEmpty)
        #expect(try resume.actions(checkout: stripe(), holds: true, cancellation: true) == [.resumeCheckout])
        #expect(try resume.actions(checkout: stripe(at: 2_000_000_900), holds: true, cancellation: true).isEmpty)
        let excessive = try record("pending_payment", "not_started", checkout: "start", cancellation: "cancel_hold",
                                   total: 100_000_000_000_000)
        #expect(try excessive.actions(checkout: stripe(), holds: true, cancellation: true) == [.cancelHold])
        #expect(excessive.actions(checkout: CheckoutStub(), holds: true, cancellation: true) == [.startCheckout, .cancelHold])
    }

    @Test func cancellationPreviewDoesNotDependOnCheckout() throws {
        let confirmed = try record("confirmed", "paid", cancellation: "preview")
        #expect(confirmed.actions(checkout: nil, holds: true, cancellation: true) == [.previewCancellation])
        #expect(confirmed.actions(checkout: CheckoutStub(), holds: true, cancellation: false).isEmpty)
        let pending = try record("pending_payment", "not_started", checkout: "start", cancellation: "cancel_hold")
        #expect(pending.actions(checkout: nil, holds: true, cancellation: false) == [.cancelHold])
        #expect(pending.actions(checkout: nil, holds: false, cancellation: true).isEmpty)
        #expect(pending.actions(checkout: CheckoutStub(), holds: false, cancellation: true) == [.startCheckout])
    }

    @Test func aVerifiedRefundRemainsVisibleWhenStaffMustReviewTheBooking() throws {
        let cancelled = try record("cancelled", "paid", refund: "succeeded", review: true)
        #expect(cancelled.refund == .succeeded)
        #expect(cancelled.needsReview)
        #expect(cancelled.actions(checkout: CheckoutStub(), holds: true, cancellation: true).isEmpty)
    }

    @Test func aStatementByTheFacilityLeavesTheRefundUnconfirmed() throws {
        let handled = try record("cancelled", "paid", refund: "failed", review: true, handling: "facility_refund")
        #expect(handled.handling == .facilityRefund && handled.refund == .failed && handled.needsReview)
        #expect(try record("cancelled", "paid", refund: "pending", handling: "facility_checked").handling == .facilityChecked)
        #expect(try record("cancelled", "paid", refund: "pending").handling == nil)
    }

    @Test func unknownStatesAndActionsThatContradictThemAreNeverShown() {
        let invalid: [() throws -> CustomerReservationRecord] = [
            { try record("cancelled", "paid", refund: "pending", handling: "refunded_in_stripe") },
            { try record("cancelled", "paid", refund: "succeeded", handling: "facility_refund") },
            { try record("cancelled", "paid", refund: "not_required", handling: "facility_checked") },
            { try record("confirmed", "paid", handling: "facility_refund") },
            { try record("draft", "not_started") },
            { try record("confirmed", "refunded") },
            { try record("cancelled", "paid", refund: "refunded") },
            { try record("confirmed", "paid", checkout: "start") },
            { try record("pending_payment", "not_started", checkout: "resume") },
            { try record("pending_payment", "checkout_started", checkout: "start") },
            { try record("pending_payment", "checkout_started", cancellation: "cancel_hold") },
            { try record("awaiting_confirmation", "paid", cancellation: "preview") },
            { try record("confirmed", "paid", cancellation: "accept") },
            { try record("confirmed", "paid", review: true, cancellation: "preview") },
            { try record("pending_payment", "not_started", review: true, checkout: "start") },
            { try record("confirmed", "paid", total: -1) },
            { try record("under_review", "unknown") },
            { try record("under_review", "paid", review: true) },
            { try record("confirmed", "paid", byFacility: true) },
            { try record("cancelled", "not_started", byFacility: true) },
            { try record("cancelled", "paid", refund: "not_required", byFacility: true) },
            { try record("cancelled", "paid", byFacility: true) },
            { try record("confirmed", "unknown", review: true) },
            { try record("cancelled", "paid", refund: "failed") },
        ]
        for make in invalid {
            #expect(throws: FacilityStoreError.unavailable) { try make() }
        }
    }

    @Test func everyStateReachesTheWireUnderItsOwnName() throws {
        let states: [(status: String, payment: String, refund: String, review: Bool, checkout: String, cancellation: String)] = [
            ("pending_payment", "not_started", "none", false, "start", "cancel_hold"),
            ("pending_payment", "not_started", "none", false, "none", "cancel_hold"),
            ("pending_payment", "not_started", "none", true, "none", "none"),
            ("pending_payment", "checkout_started", "none", false, "resume", "none"),
            ("processing", "processing", "none", false, "none", "none"),
            ("processing", "processing", "none", true, "none", "none"),
            ("processing", "paid", "pending", false, "none", "none"),
            ("processing", "paid", "failed", true, "none", "none"),
            ("awaiting_confirmation", "paid", "none", false, "none", "none"),
            ("awaiting_confirmation", "paid", "none", true, "none", "none"),
            ("confirmed", "paid", "none", false, "none", "preview"),
            ("confirmed", "paid", "none", true, "none", "none"),
            ("expired", "not_started", "none", false, "none", "none"),
            ("expired", "expired", "none", false, "none", "none"),
            ("expired", "paid", "succeeded", false, "none", "none"),
            ("cancelled", "not_started", "none", false, "none", "none"),
            ("cancelled", "paid", "not_required", false, "none", "none"),
            ("cancelled", "paid", "pending", false, "none", "none"),
            ("cancelled", "paid", "succeeded", true, "none", "none"),
            ("cancelled", "paid", "failed", true, "none", "none"),
            ("under_review", "unknown", "none", true, "none", "none"),
        ]
        let names = ["start": "start_checkout", "resume": "resume_checkout", "cancel_hold": "cancel_hold",
                     "preview": "preview_cancellation"]
        let facility = UUID()
        // The connection only identifies the facility here. It is never opened.
        let unused = PostgresClient(configuration: .init(host: "127.0.0.1", port: 1, username: "unused",
                                                         password: nil, database: nil, tls: .disable))
        let cancellation = CustomerCancellationConnection(client: unused, facilityID: facility)
        let api = ServiceAPI(checkoutGateway: CheckoutStub(), cancellationConnection: cancellation)
        for state in states {
            let value = try record(state.status, state.payment, refund: state.refund, review: state.review,
                                   checkout: state.checkout, cancellation: state.cancellation)
            let data = try JSONEncoder().encode(api.historyEntry(value, facility: facility))
            let wire = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(wire["status"] as? String == state.status)
            #expect(wire["paymentStatus"] as? String == state.payment)
            #expect(wire["refundStatus"] as? String == state.refund)
            #expect(wire["needsReview"] as? Bool == state.review)
            #expect(wire["actions"] as? [String] == [state.checkout, state.cancellation].compactMap { names[$0] })
            #expect(wire["totalMinor"] as? String == "3200")
            #expect(wire["cancelledBy"] == nil)
        }
        for refund in ["pending", "succeeded", "failed"] {
            let value = try record("cancelled", "paid", refund: refund, review: refund == "failed", byFacility: true)
            let data = try JSONEncoder().encode(api.historyEntry(value, facility: facility))
            let wire = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(wire["cancelledBy"] as? String == "facility")
            #expect(wire["refundStatus"] as? String == refund)
        }
    }

    @Test func descriptionsDoNotDiscloseTheBooking() throws {
        let value = try record("confirmed", "paid")
        let redacted = [String(describing: value), String(reflecting: value)]
            .allSatisfy { $0 == "CustomerReservationRecord(<redacted>)" }
        #expect(redacted)
    }
}
