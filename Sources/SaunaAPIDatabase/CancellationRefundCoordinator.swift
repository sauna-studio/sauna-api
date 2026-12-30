import Foundation

struct CancellationRefundCoordinator: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Outcome: Equatable, Sendable {
        case noTarget, awaitingEvidence, recorded(CancellationRefundResult)
    }

    /// A person may pay in another way once the permit is a day old. A process that was paused must not send after that.
    static let permitLifetime = Duration.seconds(60)

    private let store: any CancellationRefundRecording
    private let transport: any StripeTransport
    private let gateway: StripeCheckoutGateway
    private let microseconds: @Sendable () throws -> Int64
    var description: String { "CancellationRefundCoordinator(<redacted>)" }
    var debugDescription: String { description }

    init(store: any CancellationRefundRecording, transport: any StripeTransport, reservationPage: URL,
         microseconds: @escaping @Sendable () throws -> Int64 = {
             guard let now = Int64(exactly: (Date().timeIntervalSince1970 * 1_000_000).rounded(.down)) else {
                 throw InventoryError.unavailable
             }
             return now
         }) throws {
        self.store = store
        self.transport = transport
        gateway = try StripeCheckoutGateway(transport: transport, reservationPage: reservationPage)
        self.microseconds = microseconds
    }

    func process(_ request: CancellationRefundRequest) async throws -> Outcome {
        try await run(request) { prepared, target, refunds in
            let plan = prepared.plan
            if let digest = prepared.chargeDigest {
                let receipt = try await receipt(for: plan)
                // A stored success also makes the request ineligible for
                // submission. Read the independent stop flag first.
                if receipt.stopped { return .recorded(.stopped) }
                if receipt.resolvedMicroseconds != nil { return .recorded(.succeeded) }
                if prepared.stopped { return .recorded(.stopped) }
                return try await reconcile(plan, target, refunds, digest: digest, known: receipt.refundID)
            }
            if prepared.stopped { return .recorded(.stopped) }
            return try await submit(plan, target, refunds)
        }
    }

    /// Looks up a refund again after its recorded success. This never sends a refund.
    func check(_ request: CancellationRefundRequest) async throws -> Outcome {
        try await run(request) { prepared, target, refunds in
            guard let digest = prepared.chargeDigest else { return .noTarget }
            let receipt = try await receipt(for: prepared.plan)
            guard receipt.resolvedMicroseconds != nil else { return .noTarget }
            // Another problem that is already known must not hide a later failure, so the stop flag does not matter here.
            let outcome = try await reconcile(prepared.plan, target, refunds, digest: digest, known: receipt.refundID, rechecking: true)
            switch outcome {
            case .recorded(.succeeded): try await store.markChecked(prepared.plan)
            // A recorded stop ends the lookups by itself. Its only report must not get lost here.
            case .recorded(.stopped): try? await store.markChecked(prepared.plan)
            default: break
            }
            return outcome
        }
    }

    private func run(_ request: CancellationRefundRequest,
                     _ work: (CancellationRefundPreparation, CheckoutRefundTarget, StripeRefunds) async throws -> Outcome) async throws -> Outcome {
        do {
            try Task.checkCancellation()
            guard let prepared = try await store.prepare(request) else { return .noTarget }
            let plan = prepared.plan
            guard request == plan.request, prepared.chargeDigest.map({ $0.count == 32 }) != false else {
                throw InventoryError.unavailable
            }
            let target = try plan.target(at: microseconds())
            let refunds = try StripeRefunds(transport: transport, target: target,
                orderReference: gateway.reference(for: target.order), cancellation: request.requestID)
            do {
                return try await work(prepared, target, refunds)
            } catch let reason as CancellationRefundStop {
                try await store.stop(plan, reason: reason)
                return .recorded(.stopped)
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw InventoryError.unavailable
        }
    }

    private func receipt(for plan: CancellationRefundPlan) async throws -> CancellationRefundReceipt {
        let receipt = try await store.receipt(for: plan)
        guard receipt.request == plan.request, receipt.key == plan.key,
              receipt.refundID.map({ CheckoutAttempt.validID($0, prefix: "re_") }) != false else {
            throw InventoryError.unavailable
        }
        if !receipt.stopped, let resolved = receipt.resolvedMicroseconds {
            guard receipt.refundID != nil, resolved >= plan.startedMicroseconds,
                  resolved <= (try microseconds()) else { throw InventoryError.unavailable }
        }
        return receipt
    }

    private func payment(_ plan: CancellationRefundPlan, _ order: CheckoutOrder) async throws -> StripePaymentIntent {
        try await gateway.verifyPayment(sessionID: plan.sessionID, paymentID: plan.paymentID, order: order,
            createdBetween: (plan.checkoutMicroseconds / 1_000_000)...(plan.paidMicroseconds / 1_000_000),
            forCancellation: true)
        return try await StripePaymentIntent.retrieve(plan.paymentID, using: transport, forCancellation: true)
    }

    private func checkDisputes(_ plan: CancellationRefundPlan) async throws {
        let path = StripePaymentIndex.Kind.dispute.path + "?payment_intent=" + plan.paymentID + "&limit=1"
        let page = try await transport.decode(StripeRequest(get: path), as: StripePaymentIndex.self,
                                              unsignedIntegersAt: [])
        switch page.status(.dispute, paymentID: plan.paymentID) {
        case .observed: throw CancellationRefundStop.dispute
        case .unknown:
            if page.hasConflictingIdentity(.dispute, paymentID: plan.paymentID) { throw CancellationRefundStop.conflict }
            throw InventoryError.unavailable
        case .noneReported: return
        }
    }

    private func bind(_ listed: StripeRefunds.Listed, to plan: CancellationRefundPlan,
                      digest: Data) async throws -> CancellationRefundResult {
        guard try CheckoutTransaction.refundChargeDigest(listed.chargeID) == digest else {
            throw CancellationRefundStop.conflict
        }
        return try await store.record(plan, chargeDigest: digest, refundID: listed.id,
            observation: listed.state == .failed ? .failed : .identified)
    }

    private func observedBeforePermit(_ plan: CancellationRefundPlan, chargeID: String,
                                      listed: StripeRefunds.Listed?) async throws -> Outcome {
        // A parallel caller may have already sent this exact refund.
        // It is never safe to POST from the earlier empty lookup.
        guard let latest = try await store.prepare(plan.request), plan.matches(latest.plan) else {
            throw InventoryError.unavailable
        }
        guard let digest = latest.chargeDigest else { throw CancellationRefundStop.otherRefund }
        guard try CheckoutTransaction.refundChargeDigest(chargeID) == digest else {
            throw CancellationRefundStop.conflict
        }
        if let listed { return .recorded(try await bind(listed, to: plan, digest: digest)) }
        return .awaitingEvidence
    }

    private func submit(_ plan: CancellationRefundPlan, _ target: CheckoutRefundTarget,
                        _ refunds: StripeRefunds) async throws -> Outcome {
        if let listed = try await refunds.listedCancellation() {
            return try await observedBeforePermit(plan, chargeID: listed.chargeID, listed: listed)
        }
        let intent = try await payment(plan, target.order)
        let embedded = try intent.cancellationEvidence(for: target.order, refunds: refunds)
        if intent.refundStatus == .observed {
            return try await observedBeforePermit(plan, chargeID: intent.latestCharge.id, listed: embedded)
        }
        try intent.verifyCaptured(for: target.order)
        try await checkDisputes(plan)
        let charge = intent.latestCharge.id
        let digest = try CheckoutTransaction.refundChargeDigest(charge)
        try Task.checkCancellation()
        // Not a child task. A shutdown between the only permit and its send
        // would leave the refund to a person. It may stop anything else.
        let sent = try await Task { () async throws -> (id: String, saved: CancellationRefundResult, succeeded: Bool)? in
            let requested = ContinuousClock.now, requestedMicroseconds = try microseconds()
            guard try await store.authorizeOnce(plan, chargeDigest: digest) else { return nil }
            // Two clocks, because one of them may stand still while the machine is suspended.
            let limit = Self.permitLifetime, elapsed = try microseconds() - requestedMicroseconds
            guard ContinuousClock.now - requested <= limit, (0...limit.components.seconds * 1_000_000).contains(elapsed) else { return nil }
            let posted = try await refunds.submitCancellation(chargeID: charge)

            // Bind the ID before a second network request. A successful
            // POST alone never establishes release eligibility.
            let id = try verifiedID(posted, digest: digest)
            let saved = try await store.record(plan, chargeDigest: digest, refundID: id,
                observation: posted.state == .failed ? .failed : .identified)
            if posted.disputed { try? await store.stop(plan, reason: .dispute) }
            return (id, saved, posted.state == .succeeded)
        }.value
        guard let sent else { return .awaitingEvidence }
        guard sent.saved == .pending, sent.succeeded else { return .recorded(sent.saved) }
        return try await reconcile(plan, target, refunds, digest: digest, known: sent.id)
    }

    private func verifiedID(_ refund: CheckoutRefund, digest: Data) throws -> String {
        guard let id = refund.refundID, try CheckoutTransaction.refundChargeDigest(refund.chargeID) == digest else {
            throw CancellationRefundStop.conflict
        }
        return id
    }

    private func failed(_ refund: CheckoutRefund, id: String, _ plan: CancellationRefundPlan, digest: Data) async throws -> Outcome {
        // The failure comes first, because any stop ends the lookups. Losing the second one must not hide it.
        let result = try await store.record(plan, chargeDigest: digest, refundID: id, observation: .failed)
        if refund.disputed { try? await store.stop(plan, reason: .dispute) }
        return .recorded(result)
    }

    private func reconcile(_ plan: CancellationRefundPlan, _ target: CheckoutRefundTarget, _ refunds: StripeRefunds,
                           digest: Data, known: String?, rechecking: Bool = false) async throws -> Outcome {
        let detail: CheckoutRefund
        let listed: StripeRefunds.Listed?
        if let known {
            detail = try await refunds.retrieve(id: known)
            _ = try verifiedID(detail, digest: digest)
            if detail.state == .failed { return try await failed(detail, id: known, plan, digest: digest) }
            listed = try await refunds.listedCancellation()
        } else {
            listed = try await refunds.listedCancellation()
            guard let listed else {
                let intent = try await payment(plan, target.order)
                guard try CheckoutTransaction.refundChargeDigest(intent.latestCharge.id) == digest else {
                    throw CancellationRefundStop.conflict
                }
                if let embedded = try intent.cancellationEvidence(for: target.order, refunds: refunds) {
                    let result = try await bind(embedded, to: plan, digest: digest)
                    if result != .pending { return .recorded(result) }
                }
                try await checkDisputes(plan)
                return .awaitingEvidence
            }
            let saved = try await bind(listed, to: plan, digest: digest)
            guard saved == .pending else { return .recorded(saved) }
            detail = try await refunds.retrieve(id: listed.id, expectedCharge: listed.chargeID)
        }
        let id = try verifiedID(detail, digest: digest)
        if detail.state == .failed { return try await failed(detail, id: id, plan, digest: digest) }
        if let listed {
            guard listed.id.utf8.elementsEqual(id.utf8), listed.chargeID.utf8.elementsEqual(detail.chargeID.utf8) else {
                throw CancellationRefundStop.otherRefund
            }
            if listed.state == .failed { return .recorded(try await bind(listed, to: plan, digest: digest)) }
        }
        let intent = try await payment(plan, target.order)
        let embedded = try intent.cancellationEvidence(for: target.order, refunds: refunds, detail: detail)
        if let embedded, embedded.state == .failed { return .recorded(try await bind(embedded, to: plan, digest: digest)) }
        let agrees = try intent.agrees(with: detail, embedded: embedded)
        try await checkDisputes(plan)
        guard agrees, let listed else { return .awaitingEvidence }
        if known != nil && listed.state != detail.state { return .awaitingEvidence }
        // The stored success would answer for a refund that is under way again.
        if rechecking && detail.state != .succeeded { return .awaitingEvidence }
        let result = try await store.record(plan, chargeDigest: digest, refundID: id,
            observation: detail.state == .succeeded ? .succeeded : .identified)
        return .recorded(result)
    }
}
