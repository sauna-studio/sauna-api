import Foundation
import SaunaAPIIdentity

/// A snapshot issued for the single test account. A delivery timestamp or
/// event creation time cannot establish when a payment actually succeeded.
struct CheckoutEvent: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    // A change to the outgoing request version does not upgrade stored events.
    private static let acceptedVersion = "2026-12-16.endive"
    let eventID: String
    let eventType: String
    let sessionID: String
    let paymentID: String?
    let paid: Bool
    let currency: String
    let totalMinor: Int64

    var description: String { "CheckoutEvent(<redacted>)" }
    var debugDescription: String { description }

    init(_ delivery: SignedStripeDelivery) throws {
        let envelope: Envelope
        do {
            try rejectDuplicateJSONProperties(delivery.body, unsignedIntegersAt: [["data", "object", "amount_total"]])
            envelope = try JSONDecoder().decode(Envelope.self, from: delivery.body)
        } catch {
            // Decoding errors can include untrusted keys and parts of the body.
            throw SignedStripeDelivery.Failure.rejected
        }
        try self.init(envelope)
    }

    static func retrieve(_ id: String, reference: String, using transport: any StripeTransport) async throws -> Self {
        guard CheckoutAttempt.validID(id, prefix: "evt_") else { throw InventoryError.unavailable }
        let envelope = try await transport.decode(StripeRequest(get: "/v1/events/" + id), as: Envelope.self,
            unsignedIntegersAt: [["data", "object", "amount_total"]])
        guard envelope.id.utf8.elementsEqual(id.utf8),
              envelope.data.object.client_reference_id?.utf8.elementsEqual(reference.utf8) == true else {
            throw InventoryError.unavailable
        }
        return try Self(envelope)
    }

    private init(_ envelope: Envelope) throws {
        let session = envelope.data.object
        guard envelope.object == "event", envelope.api_version == Self.acceptedVersion,
              envelope.account == nil, envelope.context == nil, !envelope.livemode, !session.livemode,
              session.object == "checkout.session", session.mode == "payment",
              CheckoutAttempt.validID(envelope.id, prefix: "evt_"),
              CheckoutAttempt.validID(session.id, prefix: "cs_test_"),
              session.amount_total > 0, session.currency.utf8.count == 3,
              session.currency.utf8.allSatisfy({ (97...122).contains($0) }) else {
            throw SignedStripeDelivery.Failure.rejected
        }
        if let id = session.payment_intent, !CheckoutAttempt.validID(id, prefix: "pi_") {
            throw SignedStripeDelivery.Failure.rejected
        }
        switch (envelope.type, session.status, session.payment_status) {
        case ("checkout.session.completed", "complete", "paid"),
             ("checkout.session.async_payment_succeeded", "complete", "paid"):
            guard session.payment_intent != nil else { throw SignedStripeDelivery.Failure.rejected }
            paid = true
        case ("checkout.session.completed", "complete", "unpaid"),
             ("checkout.session.async_payment_failed", "complete", "unpaid"),
             ("checkout.session.expired", "expired", "unpaid"):
            paid = false
        default:
            throw SignedStripeDelivery.Failure.rejected
        }
        eventID = envelope.id
        eventType = envelope.type
        sessionID = session.id
        paymentID = session.payment_intent
        currency = session.currency.uppercased()
        totalMinor = session.amount_total
    }

    private struct Envelope: Decodable {
        let object, id, type, api_version: String
        let livemode: Bool
        let account, context: String?
        let data: Payload

        struct Payload: Decodable {
            let object: Session
        }

        struct Session: Decodable {
            let object, id, mode, status, payment_status, currency: String
            let livemode: Bool
            let payment_intent, client_reference_id: String?
            let amount_total: Int64
        }
    }
}
