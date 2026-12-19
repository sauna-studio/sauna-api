import Foundation
@testable import SaunaAPIDatabase
import Testing

private extension CheckoutConfirmationVerifier {
    func verify(_ candidate: CheckoutConfirmationCandidate) async throws -> CheckoutConfirmationEvidence {
        try await process(candidate) { $0 }
    }
}

struct CheckoutConfirmationTests {
    private typealias Reply = StripeRefundFixture.Reply
    private typealias Decision = CheckoutConfirmationEvidence.Decision
    private static let start: Int64 = 2_000_000_000_000_000
    private static let deadline: Int64 = start + 900_000_000
    private static let event = StripeRefundFixture.Payload.event("evt_Ksample", "checkout.session.completed")
    private static let normal: [Reply] = [.body(event), .body(.session), .body(.intent), .body(.empty), .body(.disputes(false))]

    private func candidate(order: CheckoutOrder = fixtureOrder(), event: String = "evt_Ksample",
                           type: String = "checkout.session.completed", session: String = "cs_test_sample",
                           payment: String = "pi_Ksample", created: Int64 = start + 123_456,
                           expires: Int64 = deadline, paid: Int64 = start) -> CheckoutConfirmationCandidate {
        CheckoutConfirmationCandidate(facilityID: order.facilityID, reservationID: order.reservationID,
            holdID: UUID(), quoteID: UUID(), createKey: order.createKey,
            eventID: event, eventType: type, sessionID: session, paymentID: payment,
            currency: order.currency, totalMinor: order.totalMinor,
            createdMicroseconds: created, expiresMicroseconds: expires, paidMicroseconds: paid)
    }

    private func verifier(_ transport: StripeRefundFixture, now: Int64 = deadline + 1,
                          settlement: @escaping CheckoutConfirmationVerifier.SettlementLookup = {
                              CheckoutSettlement(reference: $0, paidMicroseconds: start)
                          }) throws -> CheckoutConfirmationVerifier {
        try CheckoutConfirmationVerifier(transport: transport, reservationPage: URL(string: StripeSessionFixture.page)!,
                                         settlement: settlement, microseconds: { now })
    }

    private func changed(_ index: Int, _ replacement: Reply) -> [Reply] {
        var replies = Self.normal
        replies[index] = replacement
        return replies
    }

    private func requireReadOnly(_ transport: StripeRefundFixture) async {
        let requests = await transport.requests
        let readOnly = requests.allSatisfy {
            $0.method == .get && $0.body.isEmpty && $0.headers == ["Stripe-Version": "2026-12-16.endive"]
        }
        #expect(readOnly)
    }

    @Test func anObservedStopAndAConfirmedBookingAreIndependentFacts() {
        let unknown = CheckoutConfirmationOutcome(status: .pending, refundObserved: false, disputeObserved: false)
        #expect(!unknown.resolves(.confirm))
        #expect(!unknown.resolves(.refund))
        let stopped = CheckoutConfirmationOutcome(status: .pending, refundObserved: true, disputeObserved: false)
        #expect(stopped.resolves(.confirm))
        #expect(stopped.status != .confirmed)
        #expect(stopped.needsReview)
        #expect(!stopped.resolves(.dispute))
        #expect(!stopped.resolves(.refundAndDispute))
        let damaged = CheckoutConfirmationOutcome(status: .inconsistent, refundObserved: false, disputeObserved: true)
        #expect(!damaged.resolves(.confirm))
        #expect(damaged.needsReview)
        #expect(damaged.resolves(.dispute))
        #expect(!damaged.resolves(.refund))
        #expect(!damaged.resolves(.refundAndDispute))
        let late = CheckoutConfirmationOutcome(status: .confirmed, refundObserved: true, disputeObserved: true)
        #expect(late.needsReview)
        #expect(late.resolves(.confirm))
        #expect(late.resolves(.refundAndDispute))
    }

    @Test func bothSuccessEventsRequireIndependentPaymentAndExactOrderReads() async throws {
        for type in ["checkout.session.completed", "checkout.session.async_payment_succeeded"] {
            let transport = StripeRefundFixture(changed(0, .body(.event("evt_Ksample", type))))
            let input = candidate(type: type)
            let verifier = try verifier(transport) { reference in
                let scoped = reference.sessionID == "cs_test_sample" && reference.paymentID == "pi_Ksample" &&
                    reference.chargeID == "ch_Ksample"
                #expect(scoped)
                return CheckoutSettlement(reference: reference, paidMicroseconds: Self.start)
            }
            let evidence = try await verifier.verify(input)
            #expect(evidence.decision == .confirm)
            #expect(evidence.candidate.holdID == input.holdID)
            #expect(evidence.candidate.quoteID == input.quoteID)
            #expect(evidence.candidate.paidMicroseconds == Self.start)
            let paths = await transport.requests.map(\.path)
            #expect(paths == ["/v1/events/evt_Ksample", "/v1/checkout/sessions/cs_test_sample",
                              "/v1/payment_intents/pi_Ksample?expand%5B0%5D=latest_charge",
                              "/v1/refunds?payment_intent=pi_Ksample&limit=1",
                              "/v1/disputes?payment_intent=pi_Ksample&limit=1"])
            await requireReadOnly(transport)
        }
    }

    @Test func invalidIdentifiersAndTimesCannotReachTheTransport() async throws {
        for input in [
            candidate(event: "evt_/sample"), candidate(event: "evt_Ksample"),
            candidate(event: "evt_" + String(repeating: "a", count: 252)),
            candidate(type: "checkout.session.expired"), candidate(session: "cs_live_1"),
            candidate(payment: "pi_Ksample"), candidate(payment: "pi_a?expand"),
            candidate(order: fixtureOrder(currency: "KRW")), candidate(order: fixtureOrder(total: 0)),
            candidate(created: .min), candidate(created: .max), candidate(created: Self.deadline),
            candidate(expires: .min), candidate(expires: .max), candidate(expires: Self.deadline + 1),
            candidate(paid: Self.start - 1), candidate(paid: Self.deadline), candidate(paid: .max),
        ] {
            let transport = StripeRefundFixture(Self.normal)
            await expectUnavailable { _ = try await verifier(transport).verify(input) }
            let count = await transport.requests.count
            #expect(count == 0)
        }
    }

    @Test func proofBindsFacilityBookingOrderAndMicroseconds() async throws {
        for input in [
            candidate(order: fixtureOrder(facility: UUID().uuidString)),
            candidate(order: fixtureOrder(booking: UUID().uuidString)),
            candidate(order: fixtureOrder(key: UUID().uuidString)),
            candidate(order: fixtureOrder(currency: "USD")), candidate(order: fixtureOrder(total: 3199)),
            candidate(expires: Self.deadline - 1_000_000), candidate(paid: Self.start + 1),
        ] {
            await expectUnavailable { _ = try await verifier(StripeRefundFixture(Self.normal)).verify(input) }
        }

        let last = Self.deadline - 1
        let atDeadline = try verifier(StripeRefundFixture(Self.normal), now: last) {
            CheckoutSettlement(reference: $0, paidMicroseconds: last)
        }
        let evidence = try await atDeadline.verify(candidate(paid: last))
        #expect(evidence.decision == .confirm)
        let future = StripeRefundFixture(Self.normal)
        await expectUnavailable { _ = try await verifier(future, now: last - 1).verify(candidate(paid: last)) }
        #expect(await future.requests.isEmpty)
        let missing = try verifier(StripeRefundFixture(Self.normal)) { _ in nil }
        await expectUnavailable { _ = try await missing.verify(candidate()) }
        let unrelated = try verifier(StripeRefundFixture(Self.normal)) { _ in
            let other = CheckoutChargeReference(sessionID: "cs_test_sample", paymentID: "pi_Ksample", chargeID: "ch_Ksample")
            return CheckoutSettlement(reference: other, paidMicroseconds: Self.start)
        }
        await expectUnavailable { _ = try await unrelated.verify(candidate()) }
    }

    @Test func everyWireResponseHasToMatchTheOrder() async throws {
        let event = Self.event
        let mismatch: [(Int, Reply)] = [
            (0, .body(.event("evt_other", "checkout.session.completed"))),
            (0, .body(.event("evt_Ksample", "checkout.session.async_payment_succeeded"))),
            (0, .body(event, replacing: "2026-12-16.endive", with: "unknown")),
            (0, .body(event, replacing: #""object":"event""#, with: #""object":"event","account":"acct_other""#)),
            (0, .body(event, replacing: #""object":"event""#, with: #""object":"event","context":"org""#)),
            (0, .body(event, replacing: #""livemode":false"#, with: #""livemode":true"#)),
            (0, .body(event, replacing: #""payment_status":"paid""#, with: #""payment_status":"unpaid""#)),
            (0, .body(event, replacing: "cs_test_sample", with: "cs_test_other")),
            (0, .body(event, replacing: "pi_Ksample", with: "pi_other")),
            (0, .body(event, replacing: "jpy", with: "usd")),
            (0, .body(event, replacing: "3200", with: "3199")),
            (0, .body(event, replacing: "3200", with: "3200.0")),
            (0, .body(event, replacing: "3200", with: #"3200,"amount_total":3200"#)),
            (0, .body(event, replacing: StripeSessionFixture.knownReference, with: "unrelated")),
            (0, .body(event, replacing: "client_reference_id", with: "missing_reference")),
            (0, .body(event, replacing: "unrelated", with: String(repeating: "x", count: 65_537))),
            (1, .body(.session, replacing: "pi_Ksample", with: "pi_other")),
            (1, .body(.session, replacing: "pi_Ksample", with: "pi_Ksample")),
            (1, .body(.session, replacing: "cs_test_sample", with: "cs_test_other")),
            (1, .body(.session, replacing: StripeSessionFixture.knownReference, with: "unrelated")),
            (1, .body(.session, replacing: "2000000000", with: "1999999999")),
            (1, .body(.session, replacing: "2000000000", with: "2000000001")),
            (1, .body(.session, replacing: #""payment_status":"paid""#, with: #""payment_status":"unpaid""#)),
            (2, .body(.intent, replacing: "pi_Ksample", with: "pi_Ksample")),
            (2, .body(.intent, replacing: #""payment_intent":"pi_Ksample""#, with: #""payment_intent":"pi_other""#)),
            (2, .body(.intent, replacing: "ch_Ksample", with: "ch_Ksample")),
            (2, .body(.intent, replacing: #""livemode":false"#, with: #""livemode":true"#)),
            (2, .body(.intent, replacing: #""captured":true"#, with: #""captured":false"#)),
            (2, .body(.intent, replacing: #""paid":true"#, with: #""paid":false"#)),
            (2, .body(.intent, replacing: "succeeded", with: "processing")),
            (2, .body(.intent, replacing: #""amount_received":3200"#, with: #""amount_received":3100"#)),
            (2, .body(.intent, replacing: #""amount_capturable":0"#, with: #""amount_capturable":1"#)),
            (2, .body(.intent, replacing: #""amount_captured":3200"#, with: #""amount_captured":3199"#)),
            (2, .body(.intent, replacing: #""amount_captured":3200"#, with: #""amount_captured":32e2"#)),
            (2, .body(.intent, replacing: #""amount_refunded":0"#, with: #""amount_refunded":-1"#)),
            (2, .body(.intent, replacing: #""amount_refunded":0"#, with: #""amount_refunded":1.0"#)),
            (2, .body(.intent, replacing: #""amount_refunded":0"#, with: #""amount_refunded":1e0"#)),
            (2, .body(.intentWithPendingRefund, replacing: #""amount_refunded":0"#,
                      with: #""amount_refunded":1,"amount_refunded":0"#, disputed: true)),
            (2, .body(.intentWithPendingRefund, replacing: #""payment_intent":"pi_Ksample""#,
                      with: #""payment_intent":"pi_other""#, disputed: true)),
            (2, .body(.intentWithPendingRefund, replacing: #""livemode":false"#, with: #""livemode":true"#, disputed: true)),
            (2, .body(.intent, replacing: #""amount":3200"#, with: #""amount":3300"#)),
            (2, .body(.intent, replacing: "jpy", with: "usd")),
            (2, .body(.intent, replacing: #""currency":"jpy","amount_captured""#,
                      with: #""currency":"usd","amount_captured""#)),
            (2, .body(.intent, replacing: "\"amount\":3200,\n \"currency\":\"jpy\",\"amount_captured\":3200",
                      with: "\"amount\":3100,\n \"currency\":\"jpy\",\"amount_captured\":3100")),
            (2, .body(.intent, replacing: #""refunded":false"#, with: #""refunded":false,"refunds":null"#)),
            (2, .body(.intentWithPendingRefund, replacing: #""charge":"ch_Ksample""#, with: #""charge":"ch_other""#)),
            (2, .body(.intent, replacing: "disputed", with: "missing")),
            (3, .body(.empty, replacing: "has_more", with: "omitted")),
            (3, .body(.empty, replacing: "false", with: "true")),
            (3, .body(.empty, replacing: "/v1/refunds", with: "/v1/disputes")),
            (3, .body(.list("pending"), replacing: "pi_Ksample", with: "pi_other")),
            (4, .body(.disputes(false), replacing: "false", with: "true")),
            (4, .body(.disputes(false), replacing: "/v1/disputes", with: "/v1/refunds")),
            (4, .body(.disputes(true), replacing: #""livemode":false"#, with: #""livemode":true"#)),
            (4, .body(.disputes(true), replacing: "pi_Ksample", with: "pi_other")),
        ]
        for (index, reply) in mismatch {
            let transport = StripeRefundFixture(changed(index, reply))
            await expectUnavailable { _ = try await verifier(transport).verify(candidate()) }
            await requireReadOnly(transport)
        }
    }

    @Test func verifiedRefundAndDisputeObservationsSurviveOtherMissingEvidence() async throws {
        let partial = Reply.body(.intent, replacing: #""amount_refunded":0"#, with: #""amount_refunded":10"#)
        let disputed = Reply.body(.intent, disputed: true)
        let cases: [(Reply, Reply, Reply, Decision)] = [
            (partial, .body(.empty), .body(.disputes(false)), .refund),
            (.body(.intentWithPendingRefund), .body(.empty), .body(.disputes(false)), .refund),
            (.body(.intentWithPendingRefund, replacing: #""amount_capturable":0"#, with: #""amount_capturable":0.0"#),
             .body(.empty), .body(.disputes(false)), .refund),
            (.body(.intent, replacing: #""amount_captured":3200"#, with: #""amount_captured":null"#, disputed: true),
             .lost, .body(.disputes(false)), .dispute),
            (.body(.intentWithPendingRefund, replacing: #""amount_refunded":0"#, with: #""amount_refunded":null"#, disputed: true),
             .lost, .lost, .refundAndDispute),
            (.body(.intent, replacing: #""amount_received":3200"#, with: #""amount_received":"invalid""#),
             .body(.list("pending")), .body(.disputes(false)), .refund),
            (.body(.intent), .body(.list("pending"), replacing: #""data":["#, with: #""data":[{"amount":null},"#),
             .body(.disputes(false)), .refund),
            (.body(.intentWithPendingRefund), .lost, .body(.disputes(true)), .refundAndDispute),
            (.body(.intent), .lost, .body(.disputes(true), replacing: #""data":["#, with: #""data":[null,"#), .dispute),
            (.body(.intent, replacing: #""refunded":false"#, with: #""refunded":true"#), .lost, .error(429), .refund),
            (disputed, .body(.empty), .lost, .dispute),
            (.body(.intent, replacing: #""amount_refunded":0"#, with: #""amount_refunded":1.0"#, disputed: true),
             .body(.empty), .lost, .dispute),
            (.body(.intent), .body(.list("pending")), .lost, .refund),
            (.body(.intent), .body(.multiple), .body(.disputes(false)), .refund),
            (.body(.intent), .body(.list("requires_action"), replacing: "false", with: "true"), .error(500), .refund),
            (.body(.intent), .error(500), .body(.disputes(true)), .dispute),
            (.body(.intent, replacing: #""captured":true"#, with: #""captured":false"#),
                .body(.list("pending")), .body(.disputes(true)), .refundAndDispute),
            (disputed, .body(.list("succeeded")), .body(.disputes(false)), .refundAndDispute),
            (partial, .error(500), .body(.disputes(true)), .refundAndDispute),
        ]
        for (charge, refunds, disputes, expected) in cases {
            let transport = StripeRefundFixture([.body(Self.event), .body(.session), charge, refunds, disputes])
            let verifier = try verifier(transport) { _ in
                Issue.record("A stop must not depend on a settlement timestamp")
                return nil
            }
            let proof = try await verifier.verify(candidate())
            #expect(proof.decision == expected)
            await requireReadOnly(transport)
        }
    }

    @Test func disconnectionCannotCreateEvidenceAndCancellationPropagates() async throws {
        for step in Self.normal.indices {
            let transport = StripeRefundFixture(changed(step, .lost))
            await expectUnavailable { _ = try await verifier(transport).verify(candidate()) }
            await requireReadOnly(transport)
            let cancelled = StripeRefundFixture(changed(step, .cancelled))
            await #expect(throws: CancellationError.self) {
                _ = try await verifier(cancelled).verify(candidate())
            }
        }
        enum SourceFailure: Error { case unavailable }
        let broken = try verifier(StripeRefundFixture(Self.normal)) { _ in throw SourceFailure.unavailable }
        await expectUnavailable { _ = try await broken.verify(candidate()) }
        let cancelled = try verifier(StripeRefundFixture(Self.normal)) { _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) { _ = try await cancelled.verify(candidate()) }
    }

    @Test func diagnosticsOmitAllOrderAndProviderFields() async throws {
        func requireRedacted(_ value: some CustomStringConvertible & CustomDebugStringConvertible) {
            let redacted = value.description.hasSuffix("(<redacted>)") &&
                String(reflecting: value) == value.description &&
                !value.description.contains("Ksample")
            #expect(redacted)
        }
        let input = candidate()
        let transport = StripeRefundFixture(Self.normal)
        let verifier = try verifier(transport)
        let evidence = try await verifier.verify(input)
        requireRedacted(input)
        requireRedacted(verifier)
        requireRedacted(evidence)
        let intent = try await StripePaymentIntent.retrieve(input.paymentID, using: StripeRefundFixture([.body(.intent)]))
        requireRedacted(intent)
        requireRedacted(intent.latestCharge)
        let reference = CheckoutChargeReference(sessionID: input.sessionID, paymentID: input.paymentID,
                                                chargeID: intent.latestCharge.id)
        requireRedacted(reference)
        requireRedacted(CheckoutSettlement(reference: reference, paidMicroseconds: Self.start))
    }

    private actor Recorder {
        var decisions: [Decision] = []
        func save(_ evidence: CheckoutConfirmationEvidence) {
            decisions.append(evidence.decision)
        }
    }

    @Test func cancellationAfterAnObservationCannotEraseTheStop() async throws {
        let partial = Reply.body(.intent, replacing: #""amount_refunded":0"#, with: #""amount_refunded":1"#)
        let cases: [(Reply, Reply, Reply, [Decision])] = [
            (partial, .cancelled, .body(.disputes(false)), [.refund]),
            (.body(.intentWithPendingRefund), .cancelled, .body(.disputes(false)), [.refund]),
            (.body(.intent, disputed: true), .cancelled, .body(.disputes(false)), [.dispute]),
            (.body(.intent), .body(.list("pending")), .cancelled, [.refund]),
            (.body(.intent, disputed: true), .body(.list("pending")), .cancelled, [.dispute, .refundAndDispute]),
        ]
        for (charge, refunds, disputes, expected) in cases {
            let transport = StripeRefundFixture([.body(Self.event), .body(.session), charge, refunds, disputes])
            let verifier = try verifier(transport)
            let recorder = Recorder()
            await #expect(throws: CancellationError.self) {
                try await verifier.process(candidate()) { await recorder.save($0) }
            }
            let decisions = await recorder.decisions
            #expect(decisions == expected)
            await requireReadOnly(transport)
        }
    }
}
