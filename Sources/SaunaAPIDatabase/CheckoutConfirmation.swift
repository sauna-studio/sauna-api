import Foundation

struct CheckoutConfirmationCandidate: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let facilityID, reservationID, holdID, quoteID, createKey: UUID
    let eventID, eventType, sessionID, paymentID, currency: String
    let totalMinor, createdMicroseconds, expiresMicroseconds, paidMicroseconds: Int64

    var description: String { "CheckoutConfirmationCandidate(<redacted>)" }
    var debugDescription: String { description }

    func matches(_ other: Self) -> Bool {
        facilityID == other.facilityID && reservationID == other.reservationID && holdID == other.holdID &&
            quoteID == other.quoteID && createKey == other.createKey && totalMinor == other.totalMinor &&
            createdMicroseconds == other.createdMicroseconds && expiresMicroseconds == other.expiresMicroseconds &&
            paidMicroseconds == other.paidMicroseconds && eventID.utf8.elementsEqual(other.eventID.utf8) &&
            eventType.utf8.elementsEqual(other.eventType.utf8) && sessionID.utf8.elementsEqual(other.sessionID.utf8) &&
            paymentID.utf8.elementsEqual(other.paymentID.utf8) && currency.utf8.elementsEqual(other.currency.utf8)
    }

    fileprivate func order(at now: Int64) throws -> CheckoutOrder {
        guard CheckoutAttempt.validID(eventID, prefix: "evt_"),
              eventType == "checkout.session.completed" || eventType == "checkout.session.async_payment_succeeded",
              CheckoutAttempt.validID(sessionID, prefix: "cs_test_"),
              CheckoutAttempt.validID(paymentID, prefix: "pi_"),
              createdMicroseconds > 0, createdMicroseconds <= now,
              expiresMicroseconds > createdMicroseconds, expiresMicroseconds % 1_000_000 == 0,
              paidMicroseconds >= createdMicroseconds - createdMicroseconds % 1_000_000,
              paidMicroseconds < expiresMicroseconds, paidMicroseconds <= now else {
            throw InventoryError.unavailable
        }
        return CheckoutOrder(facilityID: facilityID, reservationID: reservationID, currency: currency,
            totalMinor: totalMinor, expiresAt: Date(timeIntervalSince1970: Double(expiresMicroseconds / 1_000_000)),
            createKey: createKey)
    }
}

// A time source receives lookup identifiers only. It must establish the
// settlement time independently of the attempt, the event and the browser.
struct CheckoutChargeReference: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let sessionID, paymentID, chargeID: String
    var description: String { "CheckoutChargeReference(<redacted>)" }
    var debugDescription: String { description }

    fileprivate func matches(_ other: Self) -> Bool {
        sessionID.utf8.elementsEqual(other.sessionID.utf8) &&
            paymentID.utf8.elementsEqual(other.paymentID.utf8) &&
            chargeID.utf8.elementsEqual(other.chargeID.utf8)
    }
}

struct CheckoutSettlement: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let reference: CheckoutChargeReference
    let paidMicroseconds: Int64
    var description: String { "CheckoutSettlement(<redacted>)" }
    var debugDescription: String { description }
}

struct CheckoutConfirmationEvidence: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Decision: String, Sendable {
        case confirm
        case refund = "refund_observed"
        case dispute = "dispute_observed"
        case refundAndDispute = "refund_and_dispute_observed"
    }

    let candidate: CheckoutConfirmationCandidate
    let decision: Decision
    var description: String { "CheckoutConfirmationEvidence(<redacted>)" }
    var debugDescription: String { description }

    fileprivate init(_ candidate: CheckoutConfirmationCandidate, _ decision: Decision) {
        self.candidate = candidate
        self.decision = decision
    }
}

struct CheckoutConfirmationVerifier: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    typealias SettlementLookup = @Sendable (CheckoutChargeReference) async throws -> CheckoutSettlement?
    private let transport: any StripeTransport
    private let gateway: StripeCheckoutGateway
    private let settlement: SettlementLookup
    private let microseconds: @Sendable () throws -> Int64

    var description: String { "CheckoutConfirmationVerifier(<redacted>)" }
    var debugDescription: String { description }

    init(transport: any StripeTransport, reservationPage: URL,
         settlement: @escaping SettlementLookup,
         microseconds: @escaping @Sendable () throws -> Int64 = {
             guard let value = Int64(exactly: (Date().timeIntervalSince1970 * 1_000_000).rounded(.down)) else {
                 throw InventoryError.unavailable
             }
             return value
         }) throws {
        self.transport = transport
        gateway = try StripeCheckoutGateway(transport: transport, reservationPage: reservationPage)
        self.settlement = settlement
        self.microseconds = microseconds
    }

    func process<Value: Sendable>(_ candidate: CheckoutConfirmationCandidate,
                                  apply: @Sendable (CheckoutConfirmationEvidence) async throws -> Value) async throws -> Value {
        do {
            try Task.checkCancellation()
            let order = try candidate.order(at: microseconds())
            let event = try await CheckoutEvent.retrieve(candidate.eventID,
                reference: gateway.reference(for: order), using: transport)
            guard event.paid, event.eventType == candidate.eventType,
                  event.sessionID.utf8.elementsEqual(candidate.sessionID.utf8),
                  event.paymentID?.utf8.elementsEqual(candidate.paymentID.utf8) == true,
                  event.currency.utf8.elementsEqual(candidate.currency.utf8),
                  event.totalMinor == candidate.totalMinor else { throw InventoryError.unavailable }

            try await gateway.verifyPayment(sessionID: candidate.sessionID, paymentID: candidate.paymentID,
                order: order, createdBetween: (candidate.createdMicroseconds / 1_000_000)...(candidate.paidMicroseconds / 1_000_000))
            let intent = try await StripePaymentIntent.retrieve(candidate.paymentID, using: transport)
            let charge = intent.latestCharge
            // Save a stop before the next network operation. A cancelled
            // request must not leave only a later, stale empty list to read.
            var refund = intent.refundStatus == .observed
            let dispute = charge.disputed == true
            var saved: Value?
            if refund || dispute {
                let stop: CheckoutConfirmationEvidence.Decision = refund && dispute ? .refundAndDispute :
                    (refund ? .refund : .dispute)
                saved = try await apply(CheckoutConfirmationEvidence(candidate, stop))
            }
            let refunds = try await history(.refund, for: candidate.paymentID)
            if refunds == .observed && !refund {
                refund = true
                saved = try await apply(CheckoutConfirmationEvidence(candidate, dispute ? .refundAndDispute : .refund))
            }
            let disputes = try await history(.dispute, for: candidate.paymentID)
            if disputes == .observed && !dispute {
                return try await apply(CheckoutConfirmationEvidence(candidate, refund ? .refundAndDispute : .dispute))
            }
            try Task.checkCancellation()
            if let saved { return saved }
            guard !refund, !dispute, refunds == .noneReported, disputes == .noneReported else { throw InventoryError.unavailable }
            try intent.verifyCaptured(for: order)

            let reference = CheckoutChargeReference(sessionID: candidate.sessionID, paymentID: candidate.paymentID,
                                                    chargeID: charge.id)
            guard let paid = try await settlement(reference), reference.matches(paid.reference),
                  paid.paidMicroseconds == candidate.paidMicroseconds else { throw InventoryError.unavailable }
            _ = try candidate.order(at: microseconds())
            try Task.checkCancellation()
            return try await apply(CheckoutConfirmationEvidence(candidate, .confirm))
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw InventoryError.unavailable
        }
    }

    private func history(_ kind: StripePaymentIndex.Kind,
                         for paymentID: String) async throws -> StripePaymentIndex.Status {
        let path = kind.path + "?payment_intent=" + paymentID + "&limit=1"
        do {
            let page = try await transport.decode(StripeRequest(get: path), as: StripePaymentIndex.self,
                                                  unsignedIntegersAt: [])
            return page.status(kind, paymentID: paymentID)
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            // An unavailable list prevents confirmation, but cannot erase an
            // observation from the charge or the other list.
            return .unknown
        }
    }
}
