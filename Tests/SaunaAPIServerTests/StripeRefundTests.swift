import Foundation
@testable import SaunaAPIDatabase
import Testing

struct StripeRefundTests {
    typealias Reply = StripeRefundFixture.Reply
    private let list = "/v1/refunds?payment_intent=pi_Ksample&limit=1"
    private let session = "/v1/checkout/sessions/cs_test_sample"
    private let intent = "/v1/payment_intents/pi_Ksample?expand%5B0%5D=latest_charge"
    private let detail = "/v1/refunds/re_Ksample?expand%5B0%5D=charge"
    private let target = sampleRefund()

    private actor Observations {
        var count = 0
        func record() { count += 1 }
    }

    private func requirePreflightReads(_ fixture: StripeRefundFixture) async {
        let requests = await fixture.requests
        let exact = requests.map(\.path) == [list, session, intent] &&
            requests.allSatisfy { $0.method == .get && $0.body.isEmpty }
        #expect(exact)
    }

    @Test func aPendingRefundOnTheLatestChargeBlocksANewSubmission() async throws {
        let transport = StripeRefundFixture([.body(.empty), .body(.session), .body(.intentWithPendingRefund)])
        let observations = Observations()
        await expectUnavailable {
            _ = try await transport.gateway().findRefund(for: target) { await observations.record() }
        }
        let count = await observations.count
        #expect(count == 1)
        await requirePreflightReads(transport)
    }

    private func submit(_ fixture: StripeRefundFixture) async throws -> CheckoutRefund {
        let lookup = try await fixture.gateway().findRefund(for: target, onRefund: {})
        guard case .unrefunded(_, let send) = lookup else { throw StripeRefundFixture.Failure.unexpected }
        return try await send()
    }

    @Test func retriesSendTheSameFullRefundForTheVerifiedPayment() async throws {
        let ready = StripeRefundFixture.preflight
        let fixture = StripeRefundFixture(ready + [.lost] + ready + [.body(.refund("succeeded"))])
        await expectUnavailable { _ = try await submit(fixture) }
        let result = try await submit(fixture)
        let complete = result.state == .succeeded && result.amountMinor == 3200 && result.currency == "JPY"
            && result.refundID == fixture.refundID && result.chargeID == fixture.chargeID
            && result.paymentID == target.paymentID && !result.liveMode
        #expect(complete)
        let requests = await fixture.requests
        try #require(requests.count == 8)
        let expected = [list, session, intent, "/v1/refunds"]
        let paths = requests.map(\.path) == expected + expected
        #expect(paths)
        let body = "payment_intent=pi_Ksample&amount=3200&metadata%5Bsauna_refund%5D="
            + StripeRefundFixture.knownReference + "&expand%5B0%5D=charge"
        for (i, request) in requests.enumerated() {
            if i == 3 || i == 7 {
                let exact = request.method == .post && request.body == Data(body.utf8)
                    && request.headers == ["Stripe-Version": "2026-12-16.endive",
                        "Content-Type": "application/x-www-form-urlencoded", "Idempotency-Key": target.key.uuidString]
                #expect(exact)
            } else {
                let read = request.method == .get && request.body.isEmpty
                    && request.headers == ["Stripe-Version": "2026-12-16.endive"]
                #expect(read)
            }
        }
        for value: any CustomStringConvertible in [requests[3], target, result, CheckoutRefundLookup.found(result)] {
            let hidden = [String(describing: value), String(reflecting: value)].allSatisfy {
                $0.contains("<redacted>") && !$0.contains(target.key.uuidString)
                    && !$0.contains(target.paymentID) && !$0.contains(fixture.refundID)
            }
            #expect(hidden)
        }
    }

    @Test func aReplayedReplyMustMatchTheChargeVerifiedBeforeSubmission() async throws {
        let fixture = StripeRefundFixture(StripeRefundFixture.preflight + [.lost, .body(.empty), .body(.session),
            .body(.intent, replacing: "ch_Ksample", with: "ch_other"), .body(.refund("succeeded"))])
        for _ in 0..<2 { await expectUnavailable { _ = try await submit(fixture) } }
        let posts = await fixture.requests.filter { $0.method == .post }
        try #require(posts.count == 2)
        let identical = posts[0].body == posts[1].body && posts[0].headers == posts[1].headers
        #expect(identical)
    }

    @Test func evenManualRefundsRequireAnObservationBeforeFurtherProcessing() async throws {
        for reply in [Reply.body(.list("pending"), replacing: "\"metadata\":", with: "\"other\":"),
                      .body(.list("pending"), replacing: "\"has_more\":false", with: "\"has_more\":true"),
                      .body(.list("pending"), replacing: #""data":["#, with: #""data":[null,{"id":1},"#),
                      .body(.list("pending"), replacing: #""data":["#, with: #""data":[{"amount":1.5},"#),
                      .body(.list("pending"), replacing: #""data":["#, with: #""data":[{"amount":null},"#),
                      .body(.list("pending"), replacing: #""has_more":false"#, with: #""has_more":"unknown""#),
                      .body(.multiple)] {
            let fixture = StripeRefundFixture([reply])
            await #expect(throws: InventoryError.conflict) {
                _ = try await fixture.gateway().findRefund(for: target) { throw InventoryError.conflict }
            }
            #expect(await fixture.requests.count == 1)
        }
        let unrelated = StripeRefundFixture([.body(.list("pending"), replacing: "pi_Ksample", with: "pi_other")])
        await expectUnavailable {
            _ = try await unrelated.gateway().findRefund(for: target) { throw InventoryError.conflict }
        }
    }

    @Test func lookupReadsTheOnlyListedRefundAndNeverCreatesAnotherOne() async throws {
        for (status, expected) in [("succeeded", CheckoutRefund.State.succeeded), ("pending", .pending),
                                  ("requires_action", .pending), ("failed", .failed), ("canceled", .failed)] {
            let fixture = StripeRefundFixture([.body(.list("pending")), .body(.refund(status))])
            let lookup = try await fixture.gateway().findRefund(for: target, onRefund: {})
            guard case .found(let refund) = lookup else { Issue.record("Expected an existing refund"); return }
            #expect(refund.state == expected)
            let requests = await fixture.requests
            let read = requests.map(\.path) == [list, detail] && requests.allSatisfy { $0.method == .get }
            #expect(read)
        }
    }

    @Test func aRefundIDInAPostReplyIsObservedBeforeCheckingTheAmount() async throws {
        let fixture = StripeRefundFixture(StripeRefundFixture.preflight + [
            .body(.refund("succeeded"), replacing: #""amount":3200"#, with: #""amount":3200.0"#),
        ])
        let observations = Observations()
        let lookup = try await fixture.gateway().findRefund(for: target) { await observations.record() }
        guard case .unrefunded(_, let send) = lookup else { Issue.record("Expected preflight"); return }
        await expectUnavailable { _ = try await send() }
        #expect(await observations.count == 1)
    }

    @Test func ambiguousPartialAndForeignRefundsDoNotAuthorizeSubmission() async throws {
        let cases: [[Reply]] = [
            [.body(.multiple)],
            [.body(.empty, replacing: "false", with: "true")],
            [.body(.empty, replacing: "\"list\"", with: "\"other\"")],
            [.body(.empty, replacing: "/v1/refunds", with: "/v1/other")],
            [.body(.empty, replacing: "false", with: "false,\"has_\\u006dore\":false")],
            [.body(.list("failed"), replacing: "false", with: "true")],
            [.body(.list("failed"), replacing: "3200", with: "3199")],
            [.body(.list("pending"), replacing: "3200", with: "3200.0000000000001")],
            [.body(.list("pending"), replacing: "jpy", with: "usd")],
            [.body(.list("pending"), replacing: "pi_Ksample", with: "pi_\\u212Asample")],
            [.body(.list("pending"), replacing: StripeRefundFixture.knownReference, with: "another")],
            [.body(.list("pending"), replacing: "re_Ksample", with: "re_foo/other")],
            [.body(.list("unknown"))],
            [.body(.list("succeeded")), .body(.refund("failed"))],
            [.body(.list("failed")), .body(.refund("succeeded"))],
            [.body(.list("pending")), .body(.refund("succeeded"), replacing: "re_Ksample", with: "re_other")],
            [.body(.list("pending")), .body(.refund("succeeded"), replacing: "ch_Ksample", with: "ch_other")],
            [.body(.list("pending")), .error(404)], [.error(429)], [.lost],
        ]
        for replies in cases {
            let fixture = StripeRefundFixture(replies)
            await expectUnavailable { _ = try await fixture.gateway().findRefund(for: target, onRefund: {}) }
            let requests = await fixture.requests
            let readOnly = requests.count == replies.count && requests.allSatisfy { $0.method == .get }
            #expect(readOnly)
        }
    }

    @Test func aMissingRefundRequiresTheOriginalPaidSessionAndFullyCapturedTestCharge() async throws {
        let mismatches: [Reply] = [
            .body(.session, replacing: "pi_Ksample", with: "pi_other"),
            .body(.session, replacing: "pi_Ksample", with: "pi_\\u212Asample"),
            .body(.session, replacing: StripeSessionFixture.knownReference, with: "foreign"),
            .body(.session, replacing: "\"paid\"", with: "\"unpaid\""),
            .body(.session, replacing: "3200", with: "3199"), .lost,
        ]
        for reply in mismatches {
            let fixture = StripeRefundFixture([.body(.empty), reply])
            await expectUnavailable { _ = try await fixture.gateway().findRefund(for: target, onRefund: {}) }
            #expect(await fixture.requests.count == 2)
        }
        for (old, new) in [
            ("\"payment_intent\",\"id\"", "\"other\",\"id\""), ("pi_Ksample", "pi_\\u212Asample"),
            ("\"payment_intent\":\"pi_Ksample\"", "\"payment_intent\":\"pi_other\""),
            ("\"id\":\"ch_Ksample\"", "\"id\":\"re_wrong\""), ("\"jpy\"", "\"usd\""),
            ("\"amount_received\":3200", "\"amount_received\":0"), ("\"amount_capturable\":0", "\"amount_capturable\":1"),
            ("\"amount_captured\":3200", "\"amount_captured\":3.2e3"),
            ("\"amount_refunded\":0", "\"amount_refunded\":1"), ("\"refunded\":false", "\"refunded\":true"),
            ("\"livemode\":false", "\"livemode\":true"), ("\"paid\":true", "\"paid\":false"),
            ("\"captured\":true", "\"captured\":false"), ("\"disputed\":false", "\"disputed\":true"),
            ("\"succeeded\"", "\"processing\""), ("\"latest_charge\":", "\"latest_charge\":\"ch_Ksample\",\"other\":"),
            (#""currency":"jpy","amount_captured""#, #""currency":"usd","amount_captured""#),
            (#""disputed":false,"amount":3200"#, #""disputed":false,"amount":3000"#),
            ("\"amount\":3200,\n \"currency\":\"jpy\",\"amount_captured\":3200",
             "\"amount\":3000,\n \"currency\":\"jpy\",\"amount_captured\":3000"),
        ] {
            let fixture = StripeRefundFixture([.body(.empty), .body(.session), .body(.intent, replacing: old, with: new)])
            await expectUnavailable { _ = try await fixture.gateway().findRefund(for: target, onRefund: {}) }
            let requests = await fixture.requests
            let readOnly = requests.count == 3 && requests.allSatisfy { $0.method == .get }
            #expect(readOnly)
        }
    }

    @Test func neitherCreationNorReconciliationAcceptsInconsistentSuccess() async throws {
        for (old, new) in [
            ("\"refund\"", "\"charge\""), ("\"status\":\"succeeded\"", "\"status\":\"unknown\""),
            ("\"amount\":3200", "\"amount\":3199"), ("\"amount\":3200", "\"amount\":3.2e3"),
            ("\"amount_captured\":3200", "\"amount_captured\":3199"),
            ("\"amount_refunded\":3200", "\"amount_refunded\":3199"),
            ("\"amount_refunded\":3200", "\"amount_refunded\":3200.00000000001"),
            ("\"amount_refunded\":3200", "\"amount_refunded\":3200,\"amount_ref\\u0075nded\":0"),
            ("\"refunded\":true", "\"refunded\":false"), ("\"livemode\":false", "\"livemode\":true"),
            ("\"disputed\":false", "\"disputed\":true"), ("\"jpy\"", "\"JPY\""),
            ("pi_Ksample", "pi_\\u212Asample"), ("ch_Ksample", "ch_\\u212Asample"),
            ("\"charge\":", "\"charge\":\"ch_Ksample\",\"unused\":"),
            (StripeRefundFixture.knownReference, "another"), ("\"metadata\":", "\"other\":"),
        ] {
            let reply = Reply.body(.refund("succeeded"), replacing: old, with: new)
            let fixture = StripeRefundFixture(StripeRefundFixture.preflight + [reply, reply])
            await expectUnavailable { _ = try await submit(fixture) }
            await expectUnavailable {
                _ = try await fixture.gateway().retrieveRefund(refundID: fixture.refundID, for: target)
            }
            #expect(await fixture.requests.count == 5)
        }
    }

    @Test func invalidTargetsAndPathsAbortBeforeDispatchAndCancellationIsPreserved() async throws {
        let fixture = StripeRefundFixture([.body(.empty), .body(.session), .cancelled])
        let gateway = try fixture.gateway()
        for invalid in [sampleRefund(key: target.order.createKey), sampleRefund(session: "cs_live_example"),
                        sampleRefund(payment: "pi_a&limit=3"), sampleRefund(payment: "pi_\u{212A}sample")] {
            await expectUnavailable { _ = try await gateway.findRefund(for: invalid, onRefund: {}) }
        }
        for id in ["re_", "pi_else", "re_x/../y", "re_x?expand", "re_\u{212A}sample"] {
            await expectUnavailable { _ = try await gateway.retrieveRefund(refundID: id, for: target) }
        }
        #expect(await fixture.requests.isEmpty)
        await #expect(throws: CancellationError.self) { _ = try await gateway.findRefund(for: target, onRefund: {}) }
        #expect(await fixture.requests.count == 3)
    }

    private func embedded(_ page: String, refunded: Int = 0) -> Reply {
        .body(.intent, replacing: #""amount_refunded":0"#, with: "\"amount_refunded\":\(refunded),\"refunds\":" + page)
    }

    private let embeddedEmpty = """
    {"object":"list","url":"/v1/charges/ch_Ksample/refunds","has_more":false,"data":[]}
    """

    @Test func malformedEmbeddedListsCannotAuthorizeSubmissionOrInventAnObservation() async throws {
        let invalid: [Reply] = [
            embedded("null"), embedded("{}"), embedded("[]"),
            embedded(embeddedEmpty.replacing("false", with: "true")),
            embedded(embeddedEmpty.replacing("ch_Ksample", with: "ch_other")),
            embedded(embeddedEmpty.replacing("has_more", with: "unknown")),
            embedded(embeddedEmpty.replacing("list", with: "charge")),
            embedded(embeddedEmpty.replacing("[]", with: "[{}]")),
            .body(.intentWithPendingRefund, replacing: "re_Ksample", with: "unknown"),
            .body(.intentWithPendingRefund, replacing: #""charge":"ch_Ksample""#, with: #""charge":"ch_other""#),
            .body(.intentWithPendingRefund, replacing: #""object":"refund""#, with: #""object":"refund","livemode":true"#),
            .body(.intentWithPendingRefund, replacing: #""payment_intent":"pi_Ksample","metadata""#,
                  with: #""payment_intent":"pi_other","metadata""#),
            .body(.intentWithPendingRefund, replacing: #""livemode":false"#, with: #""livemode":true"#),
            .body(.intent, replacing: #""amount_refunded":0"#, with: #""amount_refunded":1.0"#),
            .body(.intentWithPendingRefund, replacing: #""amount_refunded":0"#, with: #""amount_refunded":0,"amount_refunded":1"#),
            .body(.intentWithPendingRefund, replacing: #""refunds":"#, with: #""refunds":null,"refunds":"#),
        ]
        for reply in invalid {
            let fixture = StripeRefundFixture([.body(.empty), .body(.session), reply])
            await expectUnavailable {
                _ = try await fixture.gateway().findRefund(for: target) { throw InventoryError.conflict }
            }
            await requirePreflightReads(fixture)
        }
    }

    @Test func positiveEvidencePrecedesCaptureChecksAndAnyIncompleteRefundDetails() async throws {
        for reply in [
            embedded("null", refunded: 10),
            embedded("{}", refunded: 1),
            Reply.body(.intentWithPendingRefund, replacing: #""has_more":false"#, with: #""has_more":true"#),
            .body(.intentWithPendingRefund, replacing: #""has_more":false"#, with: #""has_more":"unknown""#),
            .body(.intentWithPendingRefund, replacing: #""data":["#, with: #""data":[null,{"id":1},"#),
            .body(.intentWithPendingRefund, replacing: #""metadata""#, with: #""unrelated""#),
            .body(.intentWithPendingRefund, replacing: #""captured":true"#, with: #""captured":false"#),
            .body(.intentWithPendingRefund, replacing: #""amount_capturable":0"#, with: #""amount_capturable":0.0"#),
            .body(.intentWithPendingRefund, replacing: #""amount_refunded":0"#, with: #""amount_refunded":null"#),
            .body(.intentWithPendingRefund, replacing: #""captured":true"#, with: #""captured":"unknown""#),
        ] {
            let fixture = StripeRefundFixture([.body(.empty), .body(.session), reply])
            await #expect(throws: InventoryError.conflict) {
                _ = try await fixture.gateway().findRefund(for: target) { throw InventoryError.conflict }
            }
            await requirePreflightReads(fixture)
        }
    }

    @Test func anExplicitEmptyListAndTheExistingFullRefundCanBeReconciled() async throws {
        let entry = """
        {"object":"refund","id":"re_Ksample","payment_intent":"pi_Ksample","charge":"ch_Ksample"}
        """
        let page = embeddedEmpty.replacing("[]", with: "[" + entry + "]")
        let completed = Reply.body(.refund("succeeded"), replacing: #""refunded":true"#,
                                   with: "\"refunded\":true,\"refunds\":" + page)
        let transport = StripeRefundFixture([.body(.empty), .body(.session), embedded(embeddedEmpty), completed,
                                            .body(.list("succeeded")), completed])
        let submitted = try await submit(transport)
        #expect(submitted.state == .succeeded)
        let lookup = try await transport.gateway().findRefund(for: target, onRefund: {})
        guard case .found(let existing) = lookup else { Issue.record("Expected the original refund"); return }
        #expect(existing.state == .succeeded)
        let count = await transport.requests.filter { $0.method == .post }.count
        #expect(count == 1)
    }
}
