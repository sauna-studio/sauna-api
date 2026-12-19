import Crypto
import Foundation
@testable import SaunaAPIDatabase
import Testing

func sampleRefund(session: String = "cs_test_sample", payment: String = "pi_Ksample",
                  key: UUID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!) -> CheckoutRefundTarget {
    .init(order: fixtureOrder(), sessionID: session, paymentID: payment, key: key)
}

actor StripeRefundFixture: StripeTransport {
    enum Payload: Sendable {
        case empty, session, intent, list(String), multiple, refund(String)
        case intentWithPendingRefund, refundedIntent
        case event(String, String), disputes(Bool)
    }
    enum Reply: Sendable {
        case body(Payload, replacing: String = "", with: String = "", disputed: Bool = false)
        case lost, cancelled, error(Int)
    }
    enum Failure: Error { case unexpected, disconnected }
    static let preflight: [Reply] = [.body(.empty), .body(.session), .body(.intent)]
    static let knownReference = "tuLpT5SV2wleRedHJ-VtXt2UeeEeLhVPxOPAe70dXHk"
    private var replies: [Reply]
    let target: CheckoutRefundTarget
    let refundID: String
    let chargeID: String
    private let created, amount: Int64
    private let reference: String
    private let checkoutReference: String
    private let session: StripeSessionFixture
    private var onIntent: (@Sendable () async throws -> Void)?
    private(set) var requests: [StripeRequest] = []

    init(_ replies: [Reply], target: CheckoutRefundTarget = sampleRefund(), refundID: String = "re_Ksample",
         created: Int64 = 2_000_000_000, cancellation: UUID? = nil) {
        self.replies = replies
        self.target = target
        self.created = created
        amount = target.order.totalMinor
        self.refundID = refundID
        self.chargeID = "ch_" + target.paymentID.dropFirst(3)
        let order = target.order
        let checkout = Self.digest(["sauna-checkout-v1", order.facilityID.uuidString, order.reservationID.uuidString,
                                    order.createKey.uuidString, order.currency, String(order.totalMinor),
                                    String(Int64(order.expiresAt.timeIntervalSince1970))])
        checkoutReference = checkout
        let purpose = cancellation.map { ["sauna-cancel-v1", $0.uuidString] } ?? ["sauna-refund-v1"]
        reference = Self.digest(purpose + [checkout, target.key.uuidString, target.sessionID, target.paymentID])
        session = StripeSessionFixture([], id: target.sessionID, paymentID: target.paymentID, reference: checkout)
    }

    private static func digest(_ fields: [String]) -> String {
        Data(SHA256.hash(data: Data(fields.joined(separator: "|").utf8))).base64EncodedString()
            .replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }

    nonisolated func gateway() throws -> StripeCheckoutGateway {
        try StripeCheckoutGateway(transport: self, reservationPage: URL(string: StripeSessionFixture.page)!)
    }

    func whenFetchingIntent(_ operation: @escaping @Sendable () async throws -> Void) { onIntent = operation }

    func send(_ request: StripeRequest) async throws -> StripeResponse {
        requests.append(request)
        guard !replies.isEmpty else { throw Failure.unexpected }
        switch replies.removeFirst() {
        case .lost: throw Failure.disconnected
        case .cancelled: throw CancellationError()
        case .error(let status): return .init(status: status, body: Data("synthetic diagnostic".utf8))
        case .body(let payload, let old, let new, let disputed):
            var body: String
            switch payload {
            case .event(let id, let type):
                let event = CheckoutEventFixture(eventID: id, sessionID: target.sessionID, kind: type,
                                                 paymentID: target.paymentID, amount: String(amount))
                body = event.json.replacing("\"mode\":\"payment\"",
                    with: "\"mode\":\"payment\",\"client_reference_id\":\"\(checkoutReference)\"")
            case .disputes(let present):
                let entry = """
                {"object":"dispute","id":"dp_fixture","payment_intent":"\(target.paymentID)","livemode":false}
                """
                body = """
                {"object":"list","url":"/v1/disputes","has_more":false,"data":[\(present ? entry : "")]}
                """
            case .empty: body = page("")
            case .session: body = await session.sessionBody(.paid, created: created, amount: amount)
            case .intent, .intentWithPendingRefund, .refundedIntent:
                if let onIntent {
                    self.onIntent = nil
                    try await onIntent()
                }
                body = """
                {"object":"payment_intent","id":"\(target.paymentID)","status":"succeeded","livemode":false,
                 "amount":\(amount),"currency":"jpy","amount_received":\(amount),"amount_capturable":0,
                 "latest_charge":\(charge(false))}
                """
                if case .refundedIntent = payload {
                    body = body.replacing(charge(false), with: charge(true))
                }
                if case .intentWithPendingRefund = payload {
                    let refunds = """
                    {"object":"list","url":"/v1/charges/\(chargeID)/refunds","has_more":false,
                     "data":[\(refund("pending", expanded: false))]}
                    """
                    body = body.replacing(#""refunded":false"#, with: "\"refunded\":false,\"refunds\":" + refunds)
                }
            case .list(let status): body = page(refund(status, expanded: false))
            case .multiple: body = page([refund("pending", expanded: false), refund("succeeded", expanded: false)].joined(separator: ","))
            case .refund(let status): body = refund(status, expanded: true)
            }
            if disputed { body = body.replacing("\"disputed\":false", with: "\"disputed\":true") }
            if !old.isEmpty {
                guard body.contains(old) else {
                    Issue.record("Requested field missing in the refund fixture")
                    throw Failure.unexpected
                }
                body = body.replacing(old, with: new)
            }
            return .init(status: 200, body: Data(body.utf8))
        }
    }

    private func page(_ entry: String) -> String {
        """
        {"object":"list","url":"/v1/refunds","has_more":false,"data":[\(entry)]}
        """
    }

    private func charge(_ full: Bool) -> String {
        """
        {"object":"charge","id":"\(chargeID)","livemode":false,"payment_intent":"\(target.paymentID)",
         "status":"succeeded","paid":true,"captured":true,"disputed":false,"amount":\(amount),
         "currency":"jpy","amount_captured":\(amount),"amount_refunded":\(full ? amount : 0),"refunded":\(full)}
        """
    }

    private func refund(_ status: String, expanded: Bool) -> String {
        let linkedCharge = expanded ? charge(status == "succeeded") : "\"\(chargeID)\""
        return """
        {"object":"refund","id":"\(refundID)","status":"\(status)","amount":\(amount),"currency":"jpy",
         "payment_intent":"\(target.paymentID)","metadata":{"sauna_refund":"\(reference)"},
         "charge":\(linkedCharge)}
        """
    }
}
