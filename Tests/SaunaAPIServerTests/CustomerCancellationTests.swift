import Foundation
import HTTPTypes
import HummingbirdTesting
import PostgresNIO
@testable import SaunaAPIDatabase
@testable import SaunaAPIIdentity
import Testing

private struct ConfirmationProbe: CheckoutConfirmationReading {
    typealias Result = CheckoutConfirmationOutcome
    static let confirmed = Result(status: .confirmed, refundObserved: false, disputeObserved: false)
    static let unexpected = Self { _ in
        Issue.record("A request without an eligible booking reached the confirmation reader")
        throw InventoryError.unavailable
    }

    let read: @Sendable (CheckoutConfirmationCandidate) async throws -> Result
    func outcome(for candidate: CheckoutConfirmationCandidate) async throws -> Result { try await read(candidate) }
}

private extension CartFixture {
    func estimate(_ booking: ReservationResponse, grant: SessionGrant? = nil, party: LocalPasskeyRelyingParty = .customer,
                  site: UUID? = nil, csrf: String? = nil,
                  using probe: ConfirmationProbe = .init { _ in ConfirmationProbe.confirmed })
        async throws -> CancellationSnapshot.Estimate {
        let owner = grant ?? base.customer
        return try await FacilityService(client: base.pool, token: owner.token, relyingParty: party)
            .customerCancellationEstimate(facilityID: site ?? facility, reservationID: booking.reservationID,
                csrfToken: csrf ?? owner.session.csrfToken, confirmation: probe)
    }
}

@Suite(.serialized, .enabled(if: isolatedPasskeyDatabase, "Requires isolated PostgreSQL fixture database"))
struct CustomerCancellationTests {
    private func confirmed(rule: String? = "before_start", closure: String = "full_refund", freeStay: Bool = false,
        expectedPositions: Int = 2, expectedTerms: Int = 1,
        _ test: @escaping @Sendable (CartFixture, ReservationResponse, CheckoutStub) async throws -> Void
    ) async throws {
        let gateway = CheckoutStub()
        try await withCart(holdLifetime: 180, checkoutGateway: gateway) { f, client in
            if let rule {
                try await f.execute("""
                    INSERT INTO public.facility_cancellation_policies VALUES
                      (\(f.facility),'2001-01-01T00:00Z',\(rule),\(closure))
                    """)
            }
            if freeStay {
                try await f.execute("""
                    UPDATE public.products SET unit_price_minor=0 WHERE facility_id=\(f.facility) AND id=\(f.stay)
                    """)
            }
            let booking = try await f.booking(client)
            let status = try await f.checkout(client, booking).status.code
            try #require(status == 200)
            let paidAt = try await f.firstPaymentSecond(booking)
            let receipt = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID,
                                               amount: booking.totalMinor)
            try await withWebhook(f.base.pool) { receiver in
                try await deliver(receiver, Data(receipt.json.utf8), expecting: .noContent)
            }
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: paidAt))
            let worker = CheckoutCoordinator(client: f.base.pool, gateway: gateway)
            let deadline = try Date.ISO8601FormatStyle().parse(booking.expiresAt)
            try await worker.reconcile(facilityID: f.facility, reservationID: booking.reservationID, clock: { deadline })
            try await f.confirmFixture(booking)
            try await test(f, booking, gateway)
            try await f.checkAggregate(booking.holdID, hold: "confirmed", reservation: "confirmed", payment: "paid",
                                       expectedPositions: expectedPositions, expectedTerms: expectedTerms)
            try await f.counts(holds: 1, claims: 5)
            #expect(await gateway.refundCount == 0)
        }
    }

    @Test func onlyTheCustomerCanQuoteAndNoLeaseIsHeldDuringTheProtectedRead() async throws {
        try await confirmed { f, booking, gateway in
            let other = try await f.customer(for: f.base.managerID)
            await #expect(throws: InventoryError.notAvailable) {
                try await f.estimate(booking, grant: other, using: .unexpected)
            }
            await #expect(throws: InventoryError.notAvailable) {
                try await f.estimate(booking, site: f.base.facilityB, using: .unexpected)
            }
            await #expect(throws: AuthenticationError.rejected) {
                try await f.estimate(booking, grant: f.base.staff, party: .staff, using: .unexpected)
            }
            await #expect(throws: AuthenticationError.rejected) {
                try await f.estimate(booking, grant: f.base.staff, using: .unexpected)
            }
            await #expect(throws: AuthenticationError.rejected) {
                try await f.estimate(booking, csrf: other.session.csrfToken, using: .unexpected)
            }
            let second = CheckoutEventFixture(sessionID: gateway.sessionID, kind: "checkout.session.async_payment_succeeded",
                                               paymentID: gateway.paymentID)
            try await withWebhook(f.base.pool) { receiver in
                try await deliver(receiver, Data(second.json.utf8), expecting: .noContent)
            }
            let pool = f.base.pool
            let probe = ConfirmationProbe { candidate in
                let matches = candidate.facilityID == f.facility && candidate.reservationID == booking.reservationID &&
                    candidate.holdID == booking.holdID && candidate.paymentID == gateway.paymentID &&
                    candidate.sessionID == gateway.sessionID && candidate.totalMinor == 3200
                #expect(matches)
                try await f.checkReceipts(booking, count: 2)
                return ConfirmationProbe.confirmed
            }
            let result = try await authenticationDeadline {
                try await pool.withConnection { _ in
                    try await pool.withConnection { _ in
                        try await pool.withConnection { _ in try await f.estimate(booking, using: probe) }
                    }
                }
            }
            #expect(result == .calculated(currency: "JPY", feeMinor: 0, refundMinor: 3200))
            try await f.checkReceipts(booking, count: 2)
        }
    }

    @Test func unpaidAndUnconfirmedBookingsDoNotReachTheProtectedReader() async throws {
        let gateway = CheckoutStub()
        try await withCart(holdLifetime: 180, checkoutGateway: gateway) { f, client in
            let booking = try await f.booking(client)
            await #expect(throws: InventoryError.notAvailable) { try await f.estimate(booking, using: .unexpected) }
            let status = try await f.checkout(client, booking).status.code
            try #require(status == 200)
            await #expect(throws: InventoryError.notAvailable) { try await f.estimate(booking, using: .unexpected) }
            try await f.checkCheckout(booking, state: "open")
        }
    }

    @Test func aPendingOrStoppedOutcomeHasNoAmountAndAnUnavailableReaderNeverApproves() async throws {
        try await confirmed { f, booking, _ in
            for outcome: CheckoutConfirmationOutcome in [
                .init(status: .pending, refundObserved: false, disputeObserved: false),
                .init(status: .inconsistent, refundObserved: false, disputeObserved: false),
                .init(status: .confirmed, refundObserved: true, disputeObserved: false),
                .init(status: .confirmed, refundObserved: false, disputeObserved: true),
            ] {
                let result = try await f.estimate(booking, using: .init { _ in outcome })
                #expect(result == .needsReview)
            }
            await #expect(throws: InventoryError.unavailable) {
                try await f.estimate(booking, using: .init { _ in throw InventoryError.unavailable })
            }
            let pause = GatewayPause()
            await pause.cancelDuringRequest {
                _ = try await f.estimate(booking, using: .init { _ in
                    await pause.waitForCancellation()
                    return ConfirmationProbe.confirmed
                })
            }
        }
    }
}

extension CustomerCancellationTests {
    @Test(arguments: [true, false])
    func sessionOrCredentialRevocationDuringConfirmationStopsTheQuote(credential: Bool) async throws {
        try await confirmed { f, booking, _ in
            let revoke = ConfirmationProbe { _ in
                let owner = f.base.customer
                if credential {
                    try await f.execute("""
                        UPDATE public.passkey_credentials SET revoked_at=clock_timestamp()
                        WHERE user_id=\(owner.session.subject.userID)
                        """)
                } else {
                    try await SessionStore(client: f.base.pool, relyingParty: .customer)
                        .revoke(token: owner.token, csrfToken: owner.session.csrfToken)
                }
                return ConfirmationProbe.confirmed
            }
            await #expect(throws: AuthenticationError.rejected) { try await f.estimate(booking, using: revoke) }
            await #expect(throws: AuthenticationError.rejected) { try await f.estimate(booking, using: .unexpected) }
        }
    }

    @Test func paymentTimeDriftReplacementReceiptsAndRefundEvidenceInvalidateTheFirstRead() async throws {
        try await confirmed { f, booking, gateway in
            let id = booking.reservationID
            try await f.execute("""
                UPDATE public.checkout_attempts SET paid_at=created_at
                WHERE facility_id=\(f.facility) AND reservation_id=\(id)
                """)
            let drift = ConfirmationProbe { _ in
                try await f.execute("""
                    UPDATE public.checkout_attempts SET paid_at=paid_at+interval '1 microsecond'
                    WHERE facility_id=\(f.facility) AND reservation_id=\(id)
                    """)
                return ConfirmationProbe.confirmed
            }
            #expect(try await f.estimate(booking, using: drift) == .needsReview)
            let replace = ConfirmationProbe { _ in
                try await f.execute("""
                    DELETE FROM public.checkout_event_receipts
                    WHERE facility_id=\(f.facility) AND reservation_id=\(id)
                    """)
                let event = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID)
                try await withWebhook(f.base.pool) { receiver in
                    try await deliver(receiver, Data(event.json.utf8), expecting: .noContent)
                }
                return ConfirmationProbe.confirmed
            }
            #expect(try await f.estimate(booking, using: replace) == .needsReview)
            let stop = ConfirmationProbe { _ in
                try await f.execute("""
                    INSERT INTO public.checkout_refund_evidence(facility_id,reservation_id,kind)
                    VALUES (\(f.facility),\(id),'observed')
                    """)
                return ConfirmationProbe.confirmed
            }
            await #expect(throws: InventoryError.notAvailable) { try await f.estimate(booking, using: stop) }
        }
    }

    @Test func aConflictingPaidReceiptOrNoPaidReceiptCannotReachTheConfirmationReader() async throws {
        try await confirmed { f, booking, gateway in
            try await f.execute("""
                INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
                VALUES (\("evt_" + UUID().uuidString),\(f.facility),\(booking.reservationID),\(gateway.sessionID),
                        'checkout.session.completed',true,\("pi_" + UUID().uuidString))
                """)
            await #expect(throws: InventoryError.notAvailable) { try await f.estimate(booking, using: .unexpected) }
            try await f.execute("DELETE FROM public.checkout_event_receipts WHERE facility_id=\(f.facility)")
            await #expect(throws: InventoryError.notAvailable) { try await f.estimate(booking, using: .unexpected) }
        }
    }

    @Test func missingLegacyUnconfiguredAndManualRulesNeverPromiseAnAmount() async throws {
        for rule: String? in [nil, "manual_review"] {
            try await confirmed(rule: rule, expectedTerms: 0) { f, booking, _ in
                #expect(try await f.estimate(booking) == .needsReview)
                try await f.execute("""
                    DELETE FROM public.reservation_cancellation_terms
                    WHERE facility_id=\(f.facility) AND reservation_id=\(booking.reservationID)
                    """)
                #expect(try await f.estimate(booking) == .needsReview)
            }
        }
    }

    @Test func aNewerPolicyAfterBookingDoesNotReplaceTheOriginalButBackdatingRequiresReview() async throws {
        try await confirmed(rule: "at_least_24_hours_before") { f, booking, _ in
            try await f.execute("""
                INSERT INTO public.facility_cancellation_policies VALUES
                    (\(f.facility),clock_timestamp()+interval '1 hour','manual_review','manual_review')
                """)
            #expect(try await f.estimate(booking) == .calculated(currency: "JPY", feeMinor: 0, refundMinor: 3200))
            let backdate = ConfirmationProbe { _ in
                try await f.execute("""
                    INSERT INTO public.facility_cancellation_policies VALUES
                        (\(f.facility),'2002-01-01T00:00Z','at_least_24_hours_before','full_refund')
                    """)
                return ConfirmationProbe.confirmed
            }
            #expect(try await f.estimate(booking, using: backdate) == .needsReview)
            #expect(try await f.estimate(booking) == .needsReview)
        }
    }

    @Test func aSavedMVPBookingKeepsManualClosureReviewSeparateFromTheCustomerEstimate() async throws {
        try await confirmed(rule: "at_least_24_hours_before", closure: "manual_review", freeStay: true) { f, booking, _ in
            try await f.checkTerms(booking, customer: "at_least_24_hours_before", closure: "manual_review")
            let total = try #require(Int64(booking.totalMinor))
            #expect(total == 1_200)
            #expect(try await f.estimate(booking) == .calculated(currency: "JPY", feeMinor: 0, refundMinor: total))
            try await f.checkTerms(booking, customer: "at_least_24_hours_before", closure: "manual_review")
        }
    }

    @Test func aFreeFirstLineStillRequiresItsOriginalQuantityPositionAndPeriod() async throws {
        try await confirmed(freeStay: true, expectedPositions: 1) { f, booking, _ in
            let result = try await f.estimate(booking)
            let total = try #require(Int64(booking.totalMinor))
            #expect(result == .calculated(currency: "JPY", feeMinor: 0, refundMinor: total))
            let change = ConfirmationProbe { _ in
                try await f.execute("""
                    UPDATE public.reservation_items SET quantity=quantity+1
                    WHERE facility_id=\(f.facility) AND product_id=\(f.stay)
                    """)
                return ConfirmationProbe.confirmed
            }
            await #expect(throws: InventoryError.unavailable) { try await f.estimate(booking, using: change) }
            try await f.execute("""
                UPDATE public.reservation_items SET quantity=quantity-1,ends_at=ends_at+interval '1 microsecond'
                WHERE facility_id=\(f.facility) AND product_id=\(f.stay)
                """)
            await #expect(throws: InventoryError.unavailable) { try await f.estimate(booking, using: .unexpected) }
            try await f.execute("""
                UPDATE public.reservation_items SET ends_at=ends_at-interval '1 microsecond'
                WHERE facility_id=\(f.facility) AND product_id=\(f.stay)
                """)
            #expect(try await f.estimate(booking) == result)
            try await f.execute("""
                DELETE FROM public.reservation_item_positions WHERE facility_id=\(f.facility) AND position=0
                """)
            await #expect(throws: InventoryError.unavailable) { try await f.estimate(booking, using: .unexpected) }
        }
    }

    @Test func aMismatchInOriginalAllocationsOrQuoteExpiryBlocksTheAmount() async throws {
        try await confirmed(freeStay: true) { f, booking, _ in
            let rows = try await f.base.pool.query("""
                DELETE FROM public.inventory_hold_claims
                WHERE facility_id=\(f.facility) AND position=0 RETURNING quote_id,claim_id
                """).collect()
            try #require(rows.count == 2)
            await #expect(throws: InventoryError.unavailable) { try await f.estimate(booking, using: .unexpected) }
            for row in rows {
                let (quote, claim) = try row.decode((UUID, UUID).self)
                try await f.execute("""
                    INSERT INTO public.inventory_hold_claims(facility_id,hold_id,quote_id,position,claim_id)
                    VALUES (\(f.facility),\(booking.holdID),\(quote),0,\(claim))
                    """)
            }
            let total = try #require(Int64(booking.totalMinor))
            #expect(try await f.estimate(booking) == .calculated(currency: "JPY", feeMinor: 0, refundMinor: total))
            let expired = ConfirmationProbe { _ in
                try await f.execute("""
                    UPDATE public.cart_quotes AS q SET expires_at=(
                        SELECT min(starts_at)+interval '1 microsecond' FROM public.cart_quote_items
                        WHERE facility_id=q.facility_id AND quote_id=q.id
                    ) WHERE q.facility_id=\(f.facility)
                    """)
                return ConfirmationProbe.confirmed
            }
            await #expect(throws: InventoryError.unavailable) { try await f.estimate(booking, using: expired) }
        }
    }
}

private struct CancellationProbe: CustomerCancellationProcessing {
    static let unexpected = Self { _ in
        Issue.record("An unauthorized request reached the cancellation authority")
        throw InventoryError.unavailable
    }

    let perform: @Sendable (CustomerCancellationRequest) async throws -> CustomerCancellationReceipt?
    func process(_ request: CustomerCancellationRequest) async throws -> CustomerCancellationReceipt? {
        try await perform(request)
    }
}

private extension CartFixture {
    func cancellation(_ booking: ReservationResponse, _ action: CustomerCancellationAction,
        grant: SessionGrant? = nil, party: LocalPasskeyRelyingParty = .customer, site: UUID? = nil,
        csrf: String? = nil, using probe: CancellationProbe = .unexpected) async throws -> CustomerCancellationReceipt? {
        let owner = grant ?? base.customer
        return try await FacilityService(client: base.pool, token: owner.token, relyingParty: party)
            .customerCancellation(facilityID: site ?? facility, reservationID: booking.reservationID, requestID: UUID(),
                csrfToken: csrf ?? owner.session.csrfToken, action: action, using: probe)
    }
}

extension CustomerCancellationTests {
    @Test(arguments: [true, false])
    func bothOperationsRequireTheCustomerAndReleaseTheApplicationConnection(accept: Bool) async throws {
        try await confirmed { f, booking, _ in
            let other = try await f.customer(for: f.base.managerID)
            let action: CustomerCancellationAction = accept
                ? .accept(.calculated(currency: "JPY", feeMinor: 0, refundMinor: 3200)) : .outcome
            await #expect(throws: InventoryError.notAvailable) {
                try await f.cancellation(booking, action, grant: other)
            }
            await #expect(throws: InventoryError.notAvailable) {
                try await f.cancellation(booking, action, site: f.base.facilityB)
            }
            await #expect(throws: AuthenticationError.rejected) {
                try await f.cancellation(booking, action, grant: f.base.staff, party: .staff)
            }
            await #expect(throws: AuthenticationError.rejected) {
                try await f.cancellation(booking, action, grant: f.base.staff)
            }
            await #expect(throws: AuthenticationError.rejected) {
                try await f.cancellation(booking, action, csrf: other.session.csrfToken)
            }
            let pool = f.base.pool
            let probe = CancellationProbe { request in
                let redacted = String(describing: request) == "CustomerCancellationRequest(<redacted>)" &&
                    String(reflecting: request) == "CustomerCancellationRequest(<redacted>)"
                #expect(redacted)
                await #expect(throws: InventoryError.invalidInput) {
                    try await CustomerCancellationStore(client: pool, facilityID: f.base.facilityB).process(request)
                }
                try await f.checkReceipts(booking, count: 1)
                throw InventoryError.conflict
            }
            await #expect(throws: InventoryError.conflict) {
                try await authenticationDeadline {
                    try await pool.withConnection { _ in
                        try await pool.withConnection { _ in
                            try await pool.withConnection { _ in try await f.cancellation(booking, action, using: probe) }
                        }
                    }
                }
            }
            let owner = f.base.customer
            try await SessionStore(client: pool, relyingParty: .customer)
                .revoke(token: owner.token, csrfToken: owner.session.csrfToken)
            await #expect(throws: AuthenticationError.rejected) { try await f.cancellation(booking, action) }
        }
    }

    @Test func unpricedAndInvalidAmountsCannotRequestACancellation() async throws {
        try await confirmed { f, booking, _ in
            let invalid: [CancellationSnapshot.Estimate] = [
                .needsReview, .calculated(currency: "jpy", feeMinor: 0, refundMinor: 3200),
                .calculated(currency: "ＪＰＹ", feeMinor: 0, refundMinor: 3200),
                .calculated(currency: "JPY", feeMinor: 0, refundMinor: 0),
                .calculated(currency: "JPY", feeMinor: -1, refundMinor: 3201),
                .calculated(currency: "JPY", feeMinor: 3201, refundMinor: -1),
                .calculated(currency: "JPY", feeMinor: 1600, refundMinor: 1600),
                .calculated(currency: "JPY", feeMinor: .max, refundMinor: 1)
            ]
            for amount in invalid {
                await #expect(throws: InventoryError.invalidInput) { try await f.cancellation(booking, .accept(amount)) }
            }
        }
    }
}
