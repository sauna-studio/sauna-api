import Foundation
import PostgresNIO
@testable import SaunaAPIDatabase
import Synchronization
import Testing

extension CheckoutHTTPTests {
    private func withLatePayment(
        _ replies: [StripeRefundFixture.Reply],
        _ test: @escaping @Sendable (CartFixture, ReservationResponse, StripeRefundFixture,
                                    Date, @escaping @Sendable (Date) async throws -> Void) async throws -> Void
    ) async throws {
        try await withOpenCheckout { fixture, booking, stub, deadline, reconcile in
            // A checkout response does not supply the payment instant. Start
            // from the same late-payment fixture as the reconciliation tests.
            await stub.setSession(.paid(paymentID: stub.paymentID, paidAt: deadline))
            await stub.whenRefundNotFound { throw InventoryError.unavailable }
            await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
            try await fixture.checkCheckout(booking, state: "refunding")
            try await fixture.checkRefundHistory(booking, ["open -> refunding"])
            #expect(await stub.refundCount == 0)
            guard let order = await stub.orders.first, let key = await stub.refundSearchKeys.first else {
                Issue.record("Missing checkout target")
                return
            }
            let target = CheckoutRefundTarget(order: order, sessionID: stub.sessionID, paymentID: stub.paymentID, key: key)
            let stripe = StripeRefundFixture(replies, target: target, refundID: "re_" + UUID().uuidString)
            let worker = try CheckoutCoordinator(client: fixture.base.pool, gateway: stripe.gateway())
            try await test(fixture, booking, stripe, deadline) { time in
                try await worker.reconcile(facilityID: fixture.facility, reservationID: booking.reservationID,
                                           clock: { time })
            }
        }
    }

    @Test func lostStripeRefundResponseRecoversByListThenPollsTheSameRefundOnly() async throws {
        try await withLatePayment(StripeRefundFixture.preflight + [
            .lost, .body(.list("pending")), .body(.refund("pending")),
            .body(.refund("requires_action")), .body(.refund("succeeded")),
        ]) { f, booking, stripe, deadline, reconcile in
            await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
            try await f.checkCheckout(booking, state: "refunding")
            let later = deadline.addingTimeInterval(24 * 3600)
            for _ in 0..<2 {
                try await reconcile(later)
                try await f.checkCheckout(booking, state: "refund_pending")
                try await f.checkRefundHistory(booking, ["open -> refunding", "refunding -> refund_pending"])
            }
            try await reconcile(later)
            try await reconcile(later)
            try await f.checkCheckout(booking, state: "refunded", released: true)
            try await f.checkRefundHistory(booking, [
                "open -> refunding", "refunding -> refund_pending", "refund_pending -> refunded",
            ])
            let requests = await stripe.requests
            try #require(requests.count == 8)
            let saved = requests[3].headers["Idempotency-Key"] == stripe.target.key.uuidString
            #expect(saved)
            let read = "/v1/refunds/" + stripe.refundID + "?expand%5B0%5D=charge"
            let exact = requests.map(\.method) == [.get, .get, .get, .post, .get, .get, .get, .get]
                && requests[0].path == requests[4].path && requests.suffix(3).allSatisfy { $0.path == read }
            #expect(exact)
        }
    }

    @Test func ambiguousStripeResultsKeepAllClaimsUntilAConsistentFullRefundIsConfirmed() async throws {
        try await withLatePayment([
            .body(.list("succeeded"), replacing: "3200", with: "1000"),
            .body(.empty), .body(.session),
            .body(.intent, replacing: "\"amount_refunded\":0", with: "\"amount_refunded\":100"),
            .body(.empty), .body(.session), .body(.intent),
            .body(.list("succeeded")), .body(.refund("succeeded"), replacing: "\"livemode\":false", with: "\"livemode\":true"),
            .body(.list("succeeded")), .body(.refund("succeeded")),
        ]) { f, booking, stripe, deadline, reconcile in
            for step in 0..<4 {
                if step == 2 {
                    try await reconcile(deadline)
                } else {
                    await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
                }
                try await f.checkCheckout(booking, state: "refunding")
                try await f.checkRefundHistory(booking, ["open -> refunding"])
            }
            try await reconcile(deadline)
            try await f.checkCheckout(booking, state: "refunded", released: true)
            try await f.checkRefundHistory(booking, ["open -> refunding", "refunding -> refunded"])
            let posts = await stripe.requests.filter { $0.method == .post }
            #expect(posts.isEmpty)
        }
    }

    @Test func aPartialRefundBlocksLaterSubmissionEvenWhenTheNextSearchIsStale() async throws {
        for first in [[StripeRefundFixture.Reply.body(.list("pending"), replacing: "3200", with: "1000")],
                      [.body(.list("pending"), replacing: #""data":["#, with: #""data":[{"amount":1.5},"#)],
                      [.body(.list("pending"), replacing: "\"metadata\":", with: "\"other\":")],
                      [.body(.multiple)],
                      [.body(.empty), .body(.session), .body(.intentWithPendingRefund)],
                      [.body(.empty), .body(.session),
                       .body(.intentWithPendingRefund, replacing: #""amount_capturable":0"#, with: #""amount_capturable":0.0"#)],
                      [.body(.list("pending")), .lost],
                      [.body(.empty), .body(.session),
                       .body(.intent, replacing: "\"amount_refunded\":0", with: "\"amount_refunded\":1000",
                             disputed: true)],
                      [.body(.empty), .body(.session),
                       .body(.intent, replacing: "\"amount_refunded\":0", with: "\"amount_refunded\":1000")]] {
            try await withLatePayment(first + StripeRefundFixture.preflight + [
                .body(.list("succeeded")), .body(.refund("succeeded")),
            ]) { f, booking, stripe, deadline, reconcile in
                await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
                try await reconcile(deadline)
                let allReads = await stripe.requests.allSatisfy { $0.method == .get }
                #expect(allReads)
                try await f.checkCheckout(booking, state: "refunding")
                try await f.checkRefundHistory(booking, ["open -> refunding"])
                try await reconcile(deadline)
                try await f.checkCheckout(booking, state: "refunded", released: true)
                #expect(await stripe.requests.allSatisfy { $0.method == .get })
            }
        }
    }

    @Test func aPartialPostReplySurvivesAStaleEmptyList() async throws {
        for reply in [
            .body(.refund("succeeded"), replacing: "\"amount_refunded\":3200", with: "\"amount_refunded\":1000"),
            .body(.refund("succeeded"), replacing: #""amount":3200"#, with: #""amount":3200.0"#),
        ] as [StripeRefundFixture.Reply] {
            let responses = StripeRefundFixture.preflight + [reply] + StripeRefundFixture.preflight
            try await withLatePayment(responses) { f, booking, stripe, deadline, reconcile in
                await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
                try await reconcile(deadline)
                #expect(await stripe.requests.filter { $0.method == .post }.count == 1)
                try await f.checkCheckout(booking, state: "refunding")
            }
        }
    }

    @Test func concurrentObservationPreventsSendingAfterTheFinalLookup() async throws {
        try await withLatePayment(StripeRefundFixture.preflight + [.body(.list("pending")), .body(.refund("succeeded"))]) {
            f, booking, stripe, deadline, reconcile in
            await stripe.whenFetchingIntent {
                let other = StripeRefundFixture([.body(.list("pending"), replacing: "3200", with: "1000")],
                                                target: stripe.target, refundID: stripe.refundID)
                let concurrent = try CheckoutCoordinator(client: f.base.pool, gateway: other.gateway())
                await #expect(throws: InventoryError.unavailable) {
                    try await concurrent.reconcile(facilityID: f.facility, reservationID: booking.reservationID,
                                                   clock: { deadline })
                }
            }
            try await reconcile(deadline)
            try await f.checkCheckout(booking, state: "refunding")
            try await reconcile(deadline)
            try await f.checkCheckout(booking, state: "refunded", released: true)
            #expect(await stripe.requests.allSatisfy { $0.method == .get })
        }
    }

    @Test func losingAReplyDoesNotAllowAReplacementChargeOnRetry() async throws {
        try await withLatePayment(StripeRefundFixture.preflight + [
            .lost, .body(.empty), .body(.session),
            .body(.intent, replacing: "\"id\":\"ch_", with: "\"id\":\"ch_other_"),
            .body(.list("pending")), .body(.refund("succeeded")),
        ]) { f, booking, stripe, deadline, reconcile in
            for _ in 0..<2 {
                await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
                try await f.checkCheckout(booking, state: "refunding")
            }
            try await reconcile(deadline)
            try await f.checkCheckout(booking, state: "refunded", released: true)
            #expect(await stripe.requests.filter { $0.method == .post }.count == 1)
        }
    }

    @Test func aDifferentChargeCannotCompleteAPendingRefund() async throws {
        try await withLatePayment(StripeRefundFixture.preflight + [
            .body(.refund("pending")),
            .body(.refund("succeeded"), replacing: "\"id\":\"ch_", with: "\"id\":\"ch_other_"),
            .body(.refund("succeeded")),
        ]) { f, booking, stripe, deadline, reconcile in
            try await reconcile(deadline)
            try await f.checkCheckout(booking, state: "refund_pending")
            await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
            try await f.checkCheckout(booking, state: "refund_pending")
            try await reconcile(deadline)
            try await f.checkCheckout(booking, state: "refunded", released: true)
            #expect(await stripe.requests.count == 6)
        }
    }

    @Test func pendingRefundWithoutTheOriginalChargeRequiresManualReview() async throws {
        try await withLatePayment(StripeRefundFixture.preflight + [.body(.refund("pending")), .body(.refund("succeeded"))]) {
            f, booking, stripe, deadline, reconcile in
            try await reconcile(deadline)
            try await f.checkCheckout(booking, state: "refund_pending")
            let rows = try await f.base.pool.query("""
                DELETE FROM public.checkout_refund_evidence WHERE facility_id=\(f.facility)
                AND reservation_id=\(booking.reservationID) AND kind='charge' RETURNING 1
                """).collect()
            try #require(rows.count == 1)
            await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
            try await f.checkCheckout(booking, state: "refund_pending")
            try await f.checkRefundHistory(booking, ["open -> refunding", "refunding -> refund_pending"])
            #expect(await stripe.requests.count == 5)
        }
    }

    @Test func terminalStripeFailureKeepsTheRefundIDAndDoesNotRetry() async throws {
        try await withLatePayment(StripeRefundFixture.preflight + [.body(.refund("failed"))]) {
            f, booking, stripe, deadline, reconcile in
            try await reconcile(deadline)
            try await reconcile(deadline.addingTimeInterval(10))
            try await f.checkCheckout(booking, state: "refund_failed")
            try await f.checkRefundHistory(booking, ["open -> refunding", "refunding -> refund_failed"])
            let rows = try await f.base.pool.query("""
                SELECT 1 FROM public.checkout_attempts WHERE facility_id=\(f.facility)
                AND reservation_id=\(booking.reservationID) AND refund_id=\(stripe.refundID)
                """).collect()
            #expect(rows.count == 1)
            #expect(await stripe.requests.count == 4)
        }
    }

    @Test func stripePreflightCrossingTheDeadlineOrAnotherWorkersResultNeverSends() async throws {
        for anotherWorker in [false, true] {
            try await withLatePayment(StripeRefundFixture.preflight) { f, booking, stripe, deadline, _ in
                let clock = Mutex(deadline)
                let worker = try CheckoutCoordinator(client: f.base.pool, gateway: stripe.gateway())
                await stripe.whenFetchingIntent {
                    if anotherWorker {
                        let other = StripeRefundFixture([.body(.list("pending")), .body(.refund("pending"))],
                                                        target: stripe.target, refundID: stripe.refundID)
                        let concurrent = try CheckoutCoordinator(client: f.base.pool, gateway: other.gateway())
                        try await concurrent.reconcile(facilityID: f.facility, reservationID: booking.reservationID,
                                                       clock: { deadline })
                    } else {
                        clock.withLock { $0 = deadline.addingTimeInterval(23 * 3600) }
                    }
                }
                try await worker.reconcile(facilityID: f.facility, reservationID: booking.reservationID,
                                           clock: { clock.withLock { $0 } })
                let requests = await stripe.requests
                #expect(requests.count == 3)
                #expect(requests.allSatisfy { $0.method == .get })
                try await f.checkCheckout(booking, state: anotherWorker ? "refund_pending" : "refunding")
            }
        }
    }
}
