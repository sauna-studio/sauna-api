import Foundation
@testable import SaunaAPIDatabase
import Synchronization
import Testing

private actor RefundLedger: CancellationRefundRecording {
    enum Permit { case issue, rolledBack, missingReply, cancelAfterCommit, race }
    let plan: CancellationRefundPlan
    let permit: Permit
    let pair = AsyncStream<Void>.makeStream()
    let committed = AsyncStream<Void>.makeStream()
    private(set) var attempts = 0
    private(set) var issued = 0
    private(set) var reason: CancellationRefundStop?
    private(set) var charge: Data?
    private(set) var id: String?
    private(set) var successes = 0
    private(set) var checks = 0
    private(set) var disputed = false
    private var losesChecks = false
    private var losesStops = false
    private(set) var observations: [CancellationRefundObservation] = []
    private var receiptOverride: CancellationRefundReceipt?
    private var concurrentPermit: Data?
    private var loseRecordReply = false
    private var missing = false

    init(_ plan: CancellationRefundPlan, permit: Permit = .issue, digest: Data? = nil, id: String? = nil, succeeded: Bool = false) {
        self.plan = plan
        self.permit = permit
        self.charge = digest
        self.id = id
        successes = succeeded ? 1 : 0
    }

    func markChecked(_ plan: CancellationRefundPlan) throws {
        guard plan.matches(self.plan), successes > 0, !losesChecks else { throw InventoryError.unavailable }
        checks += 1
    }

    func loseNextReply() { loseRecordReply = true }
    func loseChecks() { losesChecks = true }
    func loseStops() { losesStops = true }
    func reject() { missing = true }
    func permitAfterFirstRead(_ digest: Data) { concurrentPermit = digest }
    func substitute(_ receipt: CancellationRefundReceipt) { receiptOverride = receipt }

    func prepare(_ request: CancellationRefundRequest) -> CancellationRefundPreparation? {
        if missing { return nil }
        if let concurrentPermit {
            defer { charge = concurrentPermit; self.concurrentPermit = nil }
            return .init(plan: plan, chargeDigest: nil, stopped: false)
        }
        return .init(plan: plan, chargeDigest: charge, stopped: reason != nil || successes > 0)
    }

    func receipt(for plan: CancellationRefundPlan) throws -> CancellationRefundReceipt {
        guard plan.matches(self.plan), charge != nil else { throw InventoryError.unavailable }
        if let receiptOverride { return receiptOverride }
        return .init(request: plan.request, key: plan.key, refundID: id,
                     resolvedMicroseconds: successes == 0 ? nil : plan.startedMicroseconds + 100, stopped: reason != nil)
    }

    func authorizeOnce(_ plan: CancellationRefundPlan, chargeDigest: Data) async throws -> Bool {
        guard plan.matches(self.plan) else { throw InventoryError.unavailable }
        attempts += 1
        if permit == .race {
            if attempts == 2 { pair.continuation.finish() }
            for await _ in pair.stream {}
            try Task.checkCancellation()
        }
        guard charge == nil, reason == nil else { return false }
        if permit == .rolledBack { throw StripeRefundFixture.Failure.disconnected }
        issued += 1
        charge = chargeDigest
        switch permit {
        case .missingReply: throw StripeRefundFixture.Failure.disconnected
        case .cancelAfterCommit:
            committed.continuation.finish()
            for await _ in pair.stream {}
        default: break
        }
        return true
    }

    func stop(_ plan: CancellationRefundPlan, reason: CancellationRefundStop) throws {
        guard plan.matches(self.plan) else { throw InventoryError.unavailable }
        if losesStops { throw StripeRefundFixture.Failure.disconnected }
        if reason == .dispute { disputed = true }
        self.reason = self.reason ?? reason
    }

    func record(_ plan: CancellationRefundPlan, chargeDigest: Data, refundID: String,
                observation: CancellationRefundObservation) throws -> CancellationRefundResult {
        guard plan.matches(self.plan), charge != nil else { throw InventoryError.unavailable }
        guard charge == chargeDigest, id == nil || id == refundID else {
            reason = .conflict
            return .stopped
        }
        id = refundID
        observations.append(observation)
        if observation == .failed { reason = .failed }
        if reason != nil { return .stopped }
        if observation == .succeeded && successes == 0 { successes += 1 }
        if loseRecordReply {
            loseRecordReply = false
            throw StripeRefundFixture.Failure.disconnected
        }
        return successes > 0 ? .succeeded : .pending
    }
}

struct CancellationRefundTests {
    private typealias Reply = StripeRefundFixture.Reply
    private typealias Coordinator = CancellationRefundCoordinator
    private let application = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
    private let reference = "m6On8n8eKhNEN4-HL-K6bS26cZDkLSUJ71mukBpyhLI"
    private let preflight: [Reply] = [.body(.empty), .body(.session), .body(.intent), .body(.disputes(false))]
    private let knownSuccess: [Reply] = [
        .body(.refund("succeeded")), .body(.list("succeeded")), .body(.session),
        .body(.refundedIntent), .body(.disputes(false)),
    ]
    private let detail = "/v1/refunds/re_Ksample?expand%5B0%5D=charge"
    private let list = "/v1/refunds?payment_intent=pi_Ksample&limit=1"
    private let session = "/v1/checkout/sessions/cs_test_sample"
    private let intent = "/v1/payment_intents/pi_Ksample?expand%5B0%5D=latest_charge"
    private let disputes = "/v1/disputes?payment_intent=pi_Ksample&limit=1"

    private func plan(_ target: CheckoutRefundTarget = sampleRefund(), requestID: UUID? = nil,
                      created: Int64 = 2_000_000_000_500_000, expires: Int64 = 2_000_000_900_000_000,
                      paid: Int64 = 2_000_000_001_000_000, started: Int64 = 2_000_001_000_000_000) -> CancellationRefundPlan {
        let order = target.order
        return .init(request: .init(facilityID: order.facilityID, reservationID: order.reservationID,
                                    requestID: requestID ?? application),
                     key: target.key, createKey: order.createKey, sessionID: target.sessionID, paymentID: target.paymentID,
                     currency: order.currency, amountMinor: order.totalMinor, startedMicroseconds: started,
                     checkoutMicroseconds: created, expiresMicroseconds: expires, paidMicroseconds: paid)
    }

    private func fixture(_ replies: [Reply]) -> StripeRefundFixture {
        StripeRefundFixture(replies, cancellation: application)
    }

    private func coordinator(_ store: RefundLedger, _ transport: StripeRefundFixture) throws -> Coordinator {
        let page = try #require(URL(string: StripeSessionFixture.page))
        return try Coordinator(store: store, transport: transport, reservationPage: page,
                               microseconds: { 2_000_002_000_000_000 })
    }

    private func digest() throws -> Data {
        try CheckoutTransaction.refundChargeDigest("ch_Ksample")
    }

    @Test func theFixedKeyAndReferenceOnlySendOnceBeforeIndependentSuccessChecks() async throws {
        let target = plan()
        let store = RefundLedger(target)
        let transport = fixture(preflight + [.body(.refund("succeeded"))] + knownSuccess)
        let worker = try coordinator(store, transport)
        #expect(try await worker.process(target.request) == .recorded(.succeeded))
        #expect(try await worker.process(target.request) == .recorded(.succeeded))
        let requests = await transport.requests
        let pathMatches = requests.map(\.path) == [list, session, intent, disputes, "/v1/refunds",
                                                   detail, list, session, intent, disputes]
        try #require(pathMatches)
        let posts = requests.filter { $0.method == .post }
        try #require(posts.count == 1)
        let body = "payment_intent=pi_Ksample&amount=3200&metadata%5Bsauna_refund%5D=" + reference +
            "&expand%5B0%5D=charge"
        let exact = posts[0].body == Data(body.utf8) &&
            posts[0].headers["Idempotency-Key"] == "sauna-cancel-v1-" + target.key.uuidString &&
            posts[0].headers["Stripe-Version"] == StripeRequest.version
        #expect(exact)
        #expect(await store.issued == 1)
        #expect(await store.successes == 1)
        #expect(await store.observations == [.identified, .succeeded])
        let bound = try await store.charge == digest()
        #expect(bound)
        try await store.stop(target, reason: .dispute)
        #expect(try await worker.process(target.request) == .recorded(.stopped))
        #expect(await store.successes == 1)
        #expect(await transport.requests.count == requests.count)
    }

    @Test func aLostPostReplyAndAnEmptyReadOnlyAllowLaterDiscovery() async throws {
        let target = plan()
        let store = RefundLedger(target)
        let recovery: [Reply] = [.body(.list("pending")), .body(.refund("succeeded")),
                                 .body(.session), .body(.refundedIntent), .body(.disputes(false))]
        let transport = fixture(preflight + [.lost] + preflight + recovery)
        let worker = try coordinator(store, transport)
        await expectUnavailable { _ = try await worker.process(target.request) }
        #expect(try await worker.process(target.request) == .awaitingEvidence)
        #expect(try await worker.process(target.request) == .recorded(.succeeded))
        let requests = await transport.requests
        #expect(requests.filter { $0.method == .post }.count == 1)
        #expect(await store.attempts == 1)
        #expect(await store.successes == 1)
        let recovered = await store.id == "re_Ksample"
        #expect(recovered)
    }

    @Test func aStoredRefundIDIsReadDirectlyEvenIfItsBindingReplyWasLost() async throws {
        for lose in [false, true] {
            let store = RefundLedger(plan())
            if lose { await store.loseNextReply() }
            let transport = fixture(preflight + [.body(.refund("requires_action"))] + knownSuccess)
            let worker = try coordinator(store, transport)
            if lose {
                await expectUnavailable { _ = try await worker.process(plan().request) }
            } else {
                #expect(try await worker.process(plan().request) == .recorded(.pending))
            }
            #expect(try await worker.process(plan().request) == .recorded(.succeeded))
            let requests = await transport.requests
            let direct = requests.count == 10 && requests[5].path == detail && requests[5].method == .get
            #expect(direct)
            #expect(requests.filter { $0.method == .post }.count == 1)
        }
    }
}

extension CancellationRefundTests {
    @Test(.timeLimit(.minutes(1)))
    func aCancellationAfterThePermitCommitStillSendsOnceAndSavesItsID() async throws {
        let target = plan()
        let store = RefundLedger(target, permit: .cancelAfterCommit)
        let transport = fixture(preflight + [.body(.refund("succeeded"))] + knownSuccess)
        let worker = try coordinator(store, transport)
        let running = Task { try await worker.process(target.request) }
        for await _ in store.committed.stream {}
        running.cancel()
        store.pair.continuation.finish()
        // The send completes. The lookup after it does not start.
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(await store.id == "re_Ksample")
        #expect(await transport.requests.count == preflight.count + 1)
        #expect(try await worker.process(target.request) == .recorded(.succeeded))
        #expect(await store.issued == 1)
        #expect(await store.attempts == 1)
        #expect(await transport.requests.filter { $0.method == .post }.count == 1)
    }

    /// A process that was paused after the permit must not send when somebody may already have paid in another way.
    @Test(arguments: [(60, true), (61, false), (86_400, false), (-1, false)])
    func aPermitIsUsedAtOnceOrNever(paused seconds: Int64, sends: Bool) async throws {
        let store = RefundLedger(plan())
        let transport = fixture(preflight + (sends ? [.body(.refund("pending"))] : []) + (sends ? [] : preflight))
        let reads = Mutex(0)
        let page = try #require(URL(string: StripeSessionFixture.page))
        let worker = try Coordinator(store: store, transport: transport, reservationPage: page, microseconds: {
            // The third reading is the first one after the permit.
            2_000_002_000_000_000 + (reads.withLock { $0 += 1; return $0 } >= 3 ? seconds * 1_000_000 : 0)
        })
        #expect(try await worker.process(plan().request) == (sends ? .recorded(.pending) : .awaitingEvidence))
        #expect(await store.issued == 1)
        #expect(await transport.requests.filter { $0.method == .post }.count == (sends ? 1 : 0))
        guard !sends else { return }
        // The permit is used up, so later attempts only look.
        #expect(try await worker.process(plan().request) == .awaitingEvidence)
        #expect(await store.attempts == 1)
        #expect(await transport.requests.allSatisfy { $0.method == .get })
    }

    @Test(.timeLimit(.minutes(1)))
    func aCancellationBeforeThePermitLeavesItUnused() async throws {
        let target = plan()
        let store = RefundLedger(target)
        let transport = fixture(preflight)
        let fetching = AsyncStream<Void>.makeStream(), cancelled = AsyncStream<Void>.makeStream()
        await transport.whenFetchingIntent {
            fetching.continuation.finish()
            // Ends when this task is cancelled.
            for await _ in cancelled.stream {}
        }
        let worker = try coordinator(store, transport)
        let running = Task { try await worker.process(target.request) }
        for await _ in fetching.stream {}
        running.cancel()
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(await transport.requests.count == 3)
        #expect(await store.attempts == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSilentRequestTimesOutWithoutStoppingTheCaller() async throws {
        struct Silent: StripeTransport {
            let requestTimeout = Duration.milliseconds(20)
            func send(_ request: StripeRequest) async throws -> StripeResponse {
                try await Task.sleep(for: .seconds(3600))
                throw StripeRefundFixture.Failure.unexpected
            }
        }
        await expectUnavailable { _ = try await Silent().validatedResponse(StripeRequest(get: "/v1/refunds"), unsignedIntegersAt: []) }
        #expect(!Task.isCancelled)
    }

    @Test func neitherARollbackNorAnUnknownPermitCommitAllowsAPost() async throws {
        for mode in [RefundLedger.Permit.rolledBack, .missingReply] {
            let store = RefundLedger(plan(), permit: mode)
            let transport = fixture(preflight + preflight)
            let worker = try coordinator(store, transport)
            await expectUnavailable { _ = try await worker.process(plan().request) }
            if mode == .missingReply {
                #expect(try await worker.process(plan().request) == .awaitingEvidence)
                #expect(await store.attempts == 1)
            } else {
                await expectUnavailable { _ = try await worker.process(plan().request) }
                #expect(await store.issued == 0)
            }
            let reads = await transport.requests.allSatisfy { $0.method == .get }
            #expect(reads)
            #expect(await store.successes == 0)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func twoIndependentEmptyLookupsCanCommitOnlyOnePost() async throws {
        let target = plan()
        let store = RefundLedger(target, permit: .race)
        let left = fixture(preflight + [.body(.refund("pending"))])
        let right = fixture(preflight + [.body(.refund("pending"))])
        let a = try coordinator(store, left)
        let b = try coordinator(store, right)
        async let first = a.process(target.request)
        async let second = b.process(target.request)
        let results = try await [first, second]
        #expect(results.contains(.recorded(.pending)))
        #expect(results.contains(.awaitingEvidence))
        #expect(await store.attempts == 2)
        #expect(await store.issued == 1)
        let requests = await left.requests + right.requests
        #expect(requests.filter { $0.method == .post }.count == 1)
    }

    @Test func anIncompleteOrStoppedLookupCannotObtainAPermit() async throws {
        let cases: [([Reply], CancellationRefundStop?)] = [
            ([.body(.multiple)], .otherRefund),
            ([.body(.list("pending"))], .otherRefund),
            ([.body(.list("succeeded"), replacing: reference, with: StripeRefundFixture.knownReference)], .otherRefund),
            ([.body(.empty), .body(.session), .body(.intentWithPendingRefund)], .otherRefund),
            ([.body(.empty), .body(.session), .body(.intent, replacing: #""amount_received":3200"#,
                                                    with: #""amount_received":3200.0"#, disputed: true)], .dispute),
            ([.body(.empty), .body(.session), .body(.intent), .body(.disputes(true))], .dispute),
            ([.body(.empty), .body(.session), .body(.intent), .body(.disputes(false),
                replacing: #""has_more":false"#, with: #""has_more":true"#)], nil),
            ([.body(.empty), .body(.session), .body(.intent), .lost], nil),
            ([.body(.empty), .body(.session, replacing: "pi_Ksample", with: "pi_other")], .conflict),
            ([.body(.empty, replacing: #""has_more":false"#, with: #""has_more":true"#)], nil),
            ([.error(403)], nil), ([.cancelled], nil),
        ]
        for (replies, reason) in cases {
            let store = RefundLedger(plan())
            let transport = fixture(replies)
            let worker = try coordinator(store, transport)
            if let reason {
                #expect(try await worker.process(plan().request) == .recorded(.stopped))
                #expect(await store.reason == reason)
                #expect(try await worker.process(plan().request) == .recorded(.stopped))
            } else if case .cancelled = replies.first {
                await #expect(throws: CancellationError.self) { try await worker.process(plan().request) }
            } else {
                await expectUnavailable { _ = try await worker.process(plan().request) }
            }
            #expect(await store.attempts == 0)
            let reads = await transport.requests.allSatisfy { $0.method == .get }
            #expect(reads)
        }
    }

    @Test func stoppingDuringLookupPreventsSubmissionAndLaterEmptyReadsCannotUndoIt() async throws {
        let target = plan()
        let store = RefundLedger(target)
        let transport = fixture(preflight)
        let worker = try coordinator(store, transport)
        await transport.whenFetchingIntent { try await store.stop(target, reason: .otherRefund) }
        #expect(try await worker.process(target.request) == .awaitingEvidence)
        #expect(try await worker.process(target.request) == .recorded(.stopped))
        #expect(await store.issued == 0)
        let reads = await transport.requests.allSatisfy { $0.method == .get }
        #expect(reads)
    }
}

extension CancellationRefundTests {
    @Test func mismatchedFacilitiesApplicationsAndInvalidTimesNeverStartLookup() async throws {
        let target = plan()
        let id = target.request
        let otherFacility = CancellationRefundRequest(facilityID: UUID(), reservationID: id.reservationID,
                                                       requestID: id.requestID)
        let otherBooking = CancellationRefundRequest(facilityID: id.facilityID, reservationID: UUID(),
                                                      requestID: id.requestID)
        let otherRequest = CancellationRefundRequest(facilityID: id.facilityID, reservationID: id.reservationID,
                                                      requestID: UUID())
        let transport = fixture([])
        for wrong in [otherFacility, otherBooking, otherRequest] {
            let store = RefundLedger(target)
            let worker = try coordinator(store, transport)
            await expectUnavailable { _ = try await worker.process(wrong) }
            let dispatched = RefundLedger(target, digest: try digest())
            await dispatched.substitute(.init(request: wrong, key: target.key, refundID: "re_Ksample",
                                               resolvedMicroseconds: target.startedMicroseconds, stopped: false))
            let recovery = try coordinator(dispatched, transport)
            await expectUnavailable { _ = try await recovery.process(id) }
        }
        for invalid in [
            plan(created: .min), plan(created: .max), plan(expires: 2_000_000_900_000_001),
            plan(paid: 1_999_999_999_999_999), plan(paid: target.expiresMicroseconds),
            plan(started: target.paidMicroseconds - 1), plan(started: .max), plan(requestID: target.key),
            plan(sampleRefund(session: "cs_live_sample")), plan(sampleRefund(payment: "pi_Ksample")),
            plan(sampleRefund(key: target.createKey)),
        ] {
            let store = RefundLedger(invalid)
            let worker = try coordinator(store, transport)
            await expectUnavailable { _ = try await worker.process(invalid.request) }
            #expect(await store.attempts == 0)
        }
        let store = RefundLedger(target)
        await store.reject()
        let worker = try coordinator(store, transport)
        #expect(try await worker.process(id) == .noTarget)
        #expect(await transport.requests.isEmpty)
    }

    @Test func aValidRefundForAnotherApplicationOrOriginalOrderIsNotOurs() async throws {
        let target = sampleRefund()
        let other = "66666666-6666-4666-8666-666666666666"
        for order in [fixtureOrder(facility: other), fixtureOrder(booking: other), fixtureOrder(key: other),
                      target.order] {
            let altered = CheckoutRefundTarget(order: order, sessionID: target.sessionID,
                                               paymentID: target.paymentID, key: target.key)
            let key = order == target.order ? UUID() : application
            let transport = StripeRefundFixture([.body(.list("succeeded"))], target: altered, cancellation: key)
            let store = RefundLedger(plan(), digest: try digest())
            let worker = try coordinator(store, transport)
            #expect(try await worker.process(plan().request) == .recorded(.stopped))
            #expect(await store.reason == .otherRefund)
            #expect(await store.successes == 0)
            #expect(await transport.requests.count == 1)
        }
    }

    @Test func anAlteredOrDisputedRefundNeverSatisfiesTheRecordedCharge() async throws {
        let success: Reply = .body(.refund("succeeded"))
        let listed: Reply = .body(.list("succeeded"))
        let charge: [Reply] = [success, listed, .body(.session)]
        let cases: [[Reply]] = [
            [.body(.refund("canceled"))], [.body(.refund("failed"))],
            [.body(.refund("succeeded"), disputed: true)],
            [.body(.refund("succeeded"), replacing: "re_Ksample", with: "re_other")],
            [.body(.refund("succeeded"), replacing: "ch_Ksample", with: "ch_other")],
            [.body(.refund("succeeded"), replacing: "jpy", with: "usd")],
            [.body(.refund("succeeded"), replacing: #""amount":3200"#, with: #""amount":3200.0"#)],
            [.body(.refund("succeeded"), replacing: #""amount_refunded":3200"#, with: #""amount_refunded":3199"#)],
            [.body(.refund("succeeded"), replacing: #""livemode":false"#, with: #""livemode":true"#)],
            [.body(.refund("succeeded"), replacing: reference, with: StripeRefundFixture.knownReference)],
            [success, .body(.multiple)],
            [success, .body(.list("succeeded"), replacing: "re_Ksample", with: "re_other")],
            [success, .body(.list("succeeded"), replacing: #""has_more":false"#, with: #""has_more":true"#)],
            charge + [.body(.refundedIntent, disputed: true)],
            charge + [.body(.refundedIntent, replacing: "ch_Ksample", with: "ch_elsewhere")],
            charge + [.body(.refundedIntent), .body(.disputes(true))],
            charge + [.body(.intentWithPendingRefund, replacing: "re_Ksample", with: "re_other")],
        ]
        for replies in cases {
            let store = RefundLedger(plan(), digest: try digest(), id: "re_Ksample")
            let transport = fixture(replies)
            let worker = try coordinator(store, transport)
            #expect(try await worker.process(plan().request) == .recorded(.stopped))
            #expect(try await worker.process(plan().request) == .recorded(.stopped))
            #expect(await store.successes == 0)
            let reads = await transport.requests.allSatisfy { $0.method == .get }
            #expect(reads)
        }
    }

    @Test func knownPendingMayMatchOneEmbeddedRefundButNeverASecondOrAnIncompletePage() async throws {
        let pending: [Reply] = [.body(.refund("pending")), .body(.list("pending")), .body(.session)]
        let cases: [([Reply], CancellationRefundResult)] = [
            ([.body(.intentWithPendingRefund), .body(.disputes(false))], .pending),
            ([.body(.intentWithPendingRefund, replacing: "re_Ksample", with: "re_other")], .stopped),
            ([.body(.intentWithPendingRefund, replacing: #""has_more":false"#, with: #""has_more":true"#)], .stopped),
        ]
        for (replies, expected) in cases {
            let transport = fixture(pending + replies)
            let store = RefundLedger(plan(), digest: try digest(), id: "re_Ksample")
            let worker = try coordinator(store, transport)
            #expect(try await worker.process(plan().request) == .recorded(expected))
            #expect(await store.successes == 0)
            #expect(await store.attempts == 0)
        }
    }

    @Test func theOriginalChargeIsRequiredEvenWhenTheRefundAndPaymentAgreeWithEachOther() async throws {
        let store = RefundLedger(plan(), digest: try CheckoutTransaction.refundChargeDigest("ch_other"), id: "re_Ksample")
        let transport = fixture([.body(.refund("succeeded"))])
        let worker = try coordinator(store, transport)
        #expect(try await worker.process(plan().request) == .recorded(.stopped))
        #expect(await store.reason == .conflict)
        #expect(await store.successes == 0)
        #expect(await transport.requests.count == 1)
    }
}

extension CancellationRefundTests {
    @Test func readablePaymentContradictionsStopBeforeAnyFurtherReadOrPermit() async throws {
        let cases: [[Reply]] = [
            [.body(.empty), .body(.session, replacing: "pi_Ksample", with: "pi_other")],
            [.body(.empty), .body(.session, replacing: #""amount_total":3200"#, with: #""amount_total":3199"#)],
            [.body(.empty), .body(.session), .body(.intent, replacing: "pi_Ksample", with: "pi_other")],
            [.body(.empty), .body(.session), .body(.intent, replacing: #""amount_received":3200"#,
                                                    with: #""amount_received":3199"#)],
            [.body(.empty), .body(.session), .body(.intent, replacing: "jpy", with: "usd")],
        ]
        for replies in cases {
            let store = RefundLedger(plan())
            let transport = fixture(replies + preflight)
            let worker = try coordinator(store, transport)
            #expect(try await worker.process(plan().request) == .recorded(.stopped))
            #expect(try await worker.process(plan().request) == .recorded(.stopped))
            #expect(await store.reason == .conflict)
            #expect(await transport.requests.count == replies.count)
            #expect(await store.attempts == 0)
        }
    }

    @Test func aVerifiedFailedListEntrySurvivesAnUnavailableDetail() async throws {
        let store = RefundLedger(plan(), digest: try digest())
        let transport = fixture([.body(.list("failed")), .lost])
        let worker = try coordinator(store, transport)
        #expect(try await worker.process(plan().request) == .recorded(.stopped))
        #expect(await store.reason == .failed)
        let bound = await store.id == "re_Ksample"
        #expect(bound)
        #expect(try await worker.process(plan().request) == .recorded(.stopped))
        #expect(await transport.requests.count == 1)
        #expect(await store.successes == 0)
    }

    @Test func anEmbeddedRefundWithTheSameIDCannotContradictTheAmountOrOutcome() async throws {
        let row = """
        {"object":"refund","id":"re_Ksample","payment_intent":"pi_Ksample","charge":"ch_Ksample",
         "amount":3200,"currency":"jpy","status":"succeeded","metadata":{"sauna_refund":"\(reference)"}}
        """
        let variants = [row.replacing("succeeded", with: "failed"), row.replacing("3200", with: "1"),
                        row.replacing("jpy", with: "usd"), row.replacing(reference, with: "other"),
                        row.replacing("3200", with: "3200.0")]
        for entry in variants {
            let content = """
            "refunded":true,"refunds":{"object":"list","url":"/v1/charges/ch_Ksample/refunds","has_more":false,
            "data":[\(entry)]}
            """
            let store = RefundLedger(plan(), digest: try digest(), id: "re_Ksample")
            let replies: [Reply] = [.body(.refund("succeeded")), .body(.list("succeeded")), .body(.session),
                .body(.refundedIntent, replacing: #""refunded":true"#, with: content), .body(.disputes(false))]
            let transport = fixture(replies)
            let worker = try coordinator(store, transport)
            let outcome = try await worker.process(plan().request)
            #expect(outcome == .recorded(.stopped))
            #expect(await store.successes == 0)
        }
    }
}

extension CancellationRefundTests {
    @Test func aListBindsTheOnlyVerifiedIDBeforeTheDetailCanFail() async throws {
        let store = RefundLedger(plan(), digest: try digest())
        let transport = fixture([.body(.list("pending")), .lost] + knownSuccess)
        let worker = try coordinator(store, transport)
        await expectUnavailable { _ = try await worker.process(plan().request) }
        let identified = await store.id == "re_Ksample"
        #expect(identified)
        #expect(await store.observations == [.identified])
        #expect(try await worker.process(plan().request) == .recorded(.succeeded))
        let paths = await transport.requests.map(\.path)
        let exact = paths == [list, detail, detail, list, session, intent, disputes]
        #expect(exact)
    }

    @Test func evenALaterIncompleteCaptureCannotEraseAnEmbeddedDifferentID() async throws {
        let store = RefundLedger(plan(), digest: try digest(), id: "re_Ksample")
        let row = """
        "amount_received":3200.0,"other":"synthetic"
        """
        let prefix: [Reply] = [.body(.refund("pending")), .body(.list("pending")), .body(.session)]
        let transport = fixture(prefix + [
            .body(.intent, replacing: #""amount_received":3200,"amount_capturable":0"#,
                with: row + #","amount_capturable":0"#),
        ])
        let worker = try coordinator(store, transport)
        await expectUnavailable { _ = try await worker.process(plan().request) }
        #expect(await store.reason == nil)
        let page = """
        "amount_refunded":0,"refunds":{"object":"list","url":"/v1/charges/ch_Ksample/refunds","has_more":false,
        "data":[{"object":"refund","id":"re_other","payment_intent":"pi_Ksample","charge":"ch_Ksample"}]}
        """
        let second = fixture(prefix + [
            .body(.intent, replacing: #""amount_captured":3200,"amount_refunded":0"#,
                with: #""amount_captured":3200.0,"# + page),
        ])
        let retry = try coordinator(store, second)
        #expect(try await retry.process(plan().request) == .recorded(.stopped))
        #expect(await store.reason == .otherRefund)
        #expect(await store.successes == 0)
    }

    @Test func emptySearchAfterAPermitStillChecksTheLatestCharge() async throws {
        let cases: [(Reply, CancellationRefundStop)] = [
            (.body(.intent, replacing: "jpy", with: "usd"), .conflict),
            (.body(.intent, replacing: #""amount_refunded":0"#, with: #""amount_refunded":100"#), .conflict),
            (.body(.intentWithPendingRefund, replacing: "pending", with: "failed"), .failed),
            (.body(.intentWithPendingRefund, replacing: reference, with: "other"), .otherRefund),
            (.body(.intentWithPendingRefund, replacing: #""has_more":false"#, with: #""has_more":true"#), .otherRefund),
        ]
        for (reply, reason) in cases {
            let store = RefundLedger(plan(), digest: try digest())
            let transport = fixture([.body(.empty), .body(.session), reply])
            let worker = try coordinator(store, transport)
            #expect(try await worker.process(plan().request) == .recorded(.stopped))
            #expect(await store.reason == reason)
            #expect(await store.successes == 0)
            #expect(await store.attempts == 0)
        }
        let store = RefundLedger(plan(), digest: try digest())
        let transport = fixture([.body(.empty), .body(.session), .body(.intentWithPendingRefund),
                                 .body(.disputes(false))] + knownSuccess)
        let worker = try coordinator(store, transport)
        #expect(try await worker.process(plan().request) == .awaitingEvidence)
        #expect(await store.observations == [.identified])
        #expect(try await worker.process(plan().request) == .recorded(.succeeded))
        let requests = await transport.requests
        let direct = requests.count == 9 && requests[4].path == detail && requests.allSatisfy { $0.method == .get }
        #expect(direct)
    }

    @Test func anOverlappingPermitMustMatchTheObservedChargeAndID() async throws {
        let issued = try digest()
        for replies: [Reply] in [[.body(.list("pending"))], [.body(.empty), .body(.session), .body(.intentWithPendingRefund)]] {
            for mismatch in [true, false] {
                let store = RefundLedger(plan())
                let other = try CheckoutTransaction.refundChargeDigest("ch_elsewhere")
                await store.permitAfterFirstRead(mismatch ? other : issued)
                let transport = fixture(replies)
                let worker = try coordinator(store, transport)
                let result = try await worker.process(plan().request)
                #expect(result == .recorded(mismatch ? .stopped : .pending))
                #expect(await store.observations == (mismatch ? [] : [.identified]))
                #expect(await store.reason == (mismatch ? .conflict : nil))
                #expect(await store.attempts == 0)
            }
        }
        let existing = RefundLedger(plan(), id: "re_other")
        await existing.permitAfterFirstRead(issued)
        let worker = try coordinator(existing, fixture([.body(.list("pending"))]))
        #expect(try await worker.process(plan().request) == .recorded(.stopped))
        #expect(await existing.reason == .conflict)
        let preserved = await existing.id == "re_other"
        #expect(preserved)
    }

    @Test func aRecordedSuccessIsLookedUpAgainWithoutSendingAnything() async throws {
        let store = RefundLedger(plan(), digest: try digest(), id: "re_Ksample", succeeded: true)
        let transport = fixture(knownSuccess)
        let worker = try coordinator(store, transport)
        // The schedule for new refunds leaves it alone.
        #expect(try await worker.process(plan().request) == .recorded(.succeeded))
        #expect(await transport.requests.isEmpty)
        #expect(try await worker.check(plan().request) == .recorded(.succeeded))
        #expect(await transport.requests.map(\.path) == [detail, list, session, intent, disputes])
        #expect(await transport.requests.allSatisfy { $0.method == .get })
        #expect(await store.reason == nil)
        #expect(await store.checks == 1)
        #expect(await store.attempts == 0)
    }

    @Test func aLaterFailureDisputeOrOtherRefundEndsARecordedSuccess() async throws {
        let unsettled = Array(knownSuccess.dropLast())
        let cases: [([Reply], CancellationRefundStop)] = [
            ([.body(.refund("failed"))], .failed),
            // Neither a dispute nor a second refund of the same charge may hide the failure.
            ([.body(.refund("failed"), disputed: true)], .failed),
            ([.body(.refund("failed"), replacing: #""amount_refunded":0,"refunded":false"#, with: #""amount_refunded":3200,"refunded":true"#)], .failed),
            ([.body(.refund("canceled"))], .failed),
            ([.body(.refund("succeeded"), disputed: true)], .dispute),
            (unsettled + [.body(.disputes(true))], .dispute),
            ([.body(.refund("succeeded")), .body(.list("succeeded"), replacing: "\"has_more\":false", with: "\"has_more\":true")], .otherRefund),
        ]
        for (replies, reason) in cases {
            let store = RefundLedger(plan(), digest: try digest(), id: "re_Ksample", succeeded: true)
            // Not even a lost reply about the time of the lookup may hide the only report.
            await store.loseChecks()
            let transport = fixture(replies)
            #expect(try await coordinator(store, transport).check(plan().request) == .recorded(.stopped))
            #expect(await store.reason == reason)
            if case .body(_, _, _, disputed: true) = replies[0] { #expect(await store.disputed) }
            #expect(await transport.requests.count == replies.count)
            #expect(await transport.requests.allSatisfy { $0.method == .get })
        }
    }

    @Test func aFailedReplyToTheSendKeepsItsDispute() async throws {
        let store = RefundLedger(plan())
        let transport = fixture(preflight + [.body(.refund("failed"), disputed: true)])
        #expect(try await coordinator(store, transport).process(plan().request) == .recorded(.stopped))
        #expect(await store.reason == .failed)
        #expect(await store.disputed)
    }

    @Test func aLostDisputeDoesNotHideTheFailure() async throws {
        let store = RefundLedger(plan(), digest: try digest(), id: "re_Ksample", succeeded: true)
        await store.loseStops()
        let transport = fixture([.body(.refund("failed"), disputed: true)])
        #expect(try await coordinator(store, transport).check(plan().request) == .recorded(.stopped))
        #expect(await store.reason == .failed)
        #expect(await store.disputed == false)
    }

    @Test func anIncompleteLookupIsNotACheck() async throws {
        for replies: [Reply] in [[.lost], [.error(500)], Array(knownSuccess.dropLast()) + [.lost]] {
            let store = RefundLedger(plan(), digest: try digest(), id: "re_Ksample", succeeded: true)
            let worker = try coordinator(store, fixture(replies))
            await #expect(throws: InventoryError.unavailable) { try await worker.check(plan().request) }
            #expect(await store.checks == 0)
            #expect(await store.reason == nil)
        }
        for detail in ["succeeded", "pending"] {
            let store = RefundLedger(plan(), digest: try digest(), id: "re_Ksample", succeeded: true)
            let transport = fixture([.body(.refund(detail)), .body(.list("pending")), .body(.session), .body(.refundedIntent), .body(.disputes(false))])
            #expect(try await coordinator(store, transport).check(plan().request) == .awaitingEvidence)
            #expect(await store.checks == 0)
        }
    }

    @Test func aMovedReservationPageDoesNotStopAnOldRefund() async throws {
        let store = RefundLedger(plan(), digest: try digest(), id: "re_Ksample", succeeded: true)
        let page = try #require(URL(string: "https://moved.sauna.test/reservations"))
        let worker = try Coordinator(store: store, transport: fixture(knownSuccess), reservationPage: page,
                                     microseconds: { 2_000_002_000_000_000 })
        #expect(try await worker.check(plan().request) == .recorded(.succeeded))
        #expect(await store.checks == 1)
        #expect(await store.reason == nil)
    }

    @Test func aRefundWithoutARecordedSuccessIsNeverChecked() async throws {
        for store in [RefundLedger(plan()), RefundLedger(plan(), digest: try digest(), id: "re_Ksample")] {
            let transport = fixture([])
            #expect(try await coordinator(store, transport).check(plan().request) == .noTarget)
            #expect(await transport.requests.isEmpty)
            #expect(await store.attempts == 0)
            #expect(await store.checks == 0)
        }
    }

    @Test func aNewerPendingListDoesNotConfirmAnEarlierSuccess() async throws {
        let store = RefundLedger(plan(), digest: try digest(), id: "re_Ksample")
        let transport = fixture([.body(.refund("succeeded")), .body(.list("pending")), .body(.session),
                                 .body(.refundedIntent), .body(.disputes(false))] + knownSuccess)
        let worker = try coordinator(store, transport)
        #expect(try await worker.process(plan().request) == .awaitingEvidence)
        #expect(await store.successes == 0)
        #expect(try await worker.process(plan().request) == .recorded(.succeeded))
        #expect(await store.successes == 1)
    }

    @Test func conflictingPaymentReferencesInSearchCannotBecomeAnEmptyLookup() async throws {
        let cases: [[Reply]] = [
            [.body(.list("pending"), replacing: "pi_Ksample", with: "pi_other")],
            StripeRefundFixture.preflight + [.body(.disputes(true), replacing: "pi_Ksample", with: "pi_other")],
            StripeRefundFixture.preflight + [.body(.disputes(true), replacing: "false", with: "true")],
        ]
        for replies in cases {
            let store = RefundLedger(plan())
            let transport = fixture(replies + preflight)
            let worker = try coordinator(store, transport)
            #expect(try await worker.process(plan().request) == .recorded(.stopped))
            #expect(try await worker.process(plan().request) == .recorded(.stopped))
            #expect(await store.reason == .conflict)
            #expect(await transport.requests.count == replies.count)
        }
    }
}

extension CancellationRefundTests {
    @Test func laterProgressOrAnEmptyEmbeddedPageNeedsAnotherRead() async throws {
        let entry = """
        {"object":"refund","id":"re_Ksample","payment_intent":"pi_Ksample","charge":"ch_Ksample",
         "amount":3200,"currency":"jpy","status":"succeeded","metadata":{"sauna_refund":"\(reference)"}}
        """
        func page(_ row: String) -> String {
            """
            "refunded":true,"refunds":{"object":"list","url":"/v1/charges/ch_Ksample/refunds","has_more":false,
            "data":[\(row)]}
            """
        }
        let cases: [[Reply]] = [
            [.body(.refund("pending")), .body(.list("succeeded")), .body(.session),
             .body(.refundedIntent, replacing: #""refunded":true"#, with: page(entry))],
            [.body(.refund("succeeded")), .body(.list("succeeded")), .body(.session), .body(.intentWithPendingRefund)],
            [.body(.refund("succeeded")), .body(.list("succeeded")), .body(.session),
             .body(.refundedIntent, replacing: #""refunded":true"#, with: page(""))],
            [.body(.refund("succeeded")), .body(.list("succeeded")), .body(.session),
             .body(.refundedIntent, replacing: #""refunded":true"#, with: #""refunded":true,"refunds":null"#)],
            [.body(.refund("succeeded"), replacing: #""refunded":true"#, with: #""refunded":true,"refunds":null"#),
             .body(.list("succeeded")), .body(.session), .body(.refundedIntent)],
        ]
        for replies in cases {
            let store = RefundLedger(plan(), digest: try digest(), id: "re_Ksample")
            let transport = fixture(replies + [.body(.disputes(false))] + knownSuccess)
            let worker = try coordinator(store, transport)
            #expect(try await worker.process(plan().request) == .awaitingEvidence)
            #expect(await store.successes == 0)
            #expect(await store.reason == nil)
            #expect(try await worker.process(plan().request) == .recorded(.succeeded))
            #expect(await store.successes == 1)
        }
    }

    @Test func aPartialRefundSurvivesAnIndependentInvalidCaptureField() async throws {
        let store = RefundLedger(plan(), digest: try digest())
        let transport = fixture([.body(.empty), .body(.session),
            .body(.intent, replacing: #""amount_captured":3200,"amount_refunded":0"#,
                with: #""amount_captured":3200.0,"amount_refunded":100"#), .body(.disputes(false))])
        let worker = try coordinator(store, transport)
        #expect(try await worker.process(plan().request) == .recorded(.stopped))
        #expect(await store.reason == .conflict)
        #expect(await transport.requests.count == 3)
        #expect(await store.observations.isEmpty)
    }
}
