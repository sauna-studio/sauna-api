// A verified refund or dispute must survive a malformed sibling or pagination
// field. Only an explicitly empty, complete list can support submission.
struct StripePaymentIndex: Decodable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Kind: String {
        case refund, dispute
        var path: String { "/v1/" + rawValue + "s" }
        var prefix: String { self == .refund ? "re_" : "dp_" }
    }

    enum Status { case observed, noneReported, unknown }
    private let object: String
    private let data: [Entry]
    private let page: Page?
    var description: String { "StripePaymentIndex(<redacted>)" }
    var debugDescription: String { description }

    private enum Fields: String, CodingKey { case object, data }
    private struct Page: Decodable {
        let url: String
        let has_more: Bool
    }

    private struct Entry: Decodable {
        struct Identity: Decodable {
            let object, id, payment_intent: String
            let livemode: Bool?
        }
        let identity: Identity?
        let charge: String?
        let refund: StripeRefunds.Refund<String>?
        private enum Fields: String, CodingKey { case charge }

        init(from decoder: any Decoder) throws {
            do { identity = try Identity(from: decoder) }
            catch is DecodingError { identity = nil }
            do { charge = try decoder.container(keyedBy: Fields.self).decode(String.self, forKey: .charge) }
            catch is DecodingError { charge = nil }
            do { refund = try StripeRefunds.Refund<String>(from: decoder) }
            catch is DecodingError { refund = nil }
        }
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: Fields.self)
        object = try fields.decode(String.self, forKey: .object)
        data = try fields.decode([Entry].self, forKey: .data)
        do { page = try Page(from: decoder) }
        catch is DecodingError { page = nil }
    }

    func embeddedRefund(for chargeID: String) throws -> StripeRefunds.Refund<String>? {
        guard let page, !page.has_more, page.url.utf8.elementsEqual(("/v1/charges/" + chargeID + "/refunds").utf8),
              object == "list" else { throw CancellationRefundStop.otherRefund }
        guard !data.isEmpty else { return nil }
        guard data.count == 1, let refund = data[0].refund, refund.charge.utf8.elementsEqual(chargeID.utf8) else {
            throw CancellationRefundStop.otherRefund
        }
        return refund
    }

    func hasConflictingIdentity(_ kind: Kind, paymentID: String) -> Bool {
        object == "list" && data.contains { entry in
            guard let record = entry.identity, record.object == kind.rawValue,
                  CheckoutAttempt.validID(record.id, prefix: kind.prefix) else { return false }
            return record.livemode == true || !record.payment_intent.utf8.elementsEqual(paymentID.utf8)
        }
    }

    func status(_ kind: Kind = .refund, paymentID: String, chargeID: String? = nil) -> Status {
        guard object == "list" else { return .unknown }
        if data.contains(where: { entry in
            guard let record = entry.identity, record.object == kind.rawValue,
                  kind == .refund ? record.livemode != true : record.livemode == false,
                  CheckoutAttempt.validID(record.id, prefix: kind.prefix),
                  record.payment_intent.utf8.elementsEqual(paymentID.utf8) else { return false }
            guard let chargeID else { return true }
            return entry.charge?.utf8.elementsEqual(chargeID.utf8) == true
        }) { return .observed }
        let url = chargeID.map { "/v1/charges/" + $0 + "/refunds" } ?? kind.path
        guard data.isEmpty, let page, !page.has_more, page.url.utf8.elementsEqual(url.utf8) else {
            return .unknown
        }
        return .noneReported
    }
}
