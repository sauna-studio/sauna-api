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
        private enum Fields: String, CodingKey { case charge }

        init(from decoder: any Decoder) throws {
            do { identity = try Identity(from: decoder) }
            catch is DecodingError { identity = nil }
            do { charge = try decoder.container(keyedBy: Fields.self).decode(String.self, forKey: .charge) }
            catch is DecodingError { charge = nil }
        }
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: Fields.self)
        object = try fields.decode(String.self, forKey: .object)
        data = try fields.decode([Entry].self, forKey: .data)
        do { page = try Page(from: decoder) }
        catch is DecodingError { page = nil }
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
