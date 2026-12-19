import Foundation

// The transport owns authentication. Only a non-network test transport is
// supplied, so neither the request nor its diagnostics need a credential.
struct StripeRequest: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    static let version = "2026-12-16.endive"
    enum Method: String, Sendable { case get = "GET", post = "POST" }
    let method: Method
    let path: String
    let headers: [String: String]
    let body: Data
    var description: String { "StripeRequest(<redacted>)" }
    var debugDescription: String { description }

    init(get path: String) {
        method = .get
        self.path = path
        headers = ["Stripe-Version": Self.version]
        body = Data()
    }

    init(post path: String, idempotencyKey: String, fields: [(String, String)]) throws {
        method = .post
        self.path = path
        headers = [
            "Stripe-Version": Self.version, "Idempotency-Key": idempotencyKey,
            "Content-Type": "application/x-www-form-urlencoded",
        ]
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let form = try fields.map { name, value in
            guard let key = name.addingPercentEncoding(withAllowedCharacters: unreserved),
                  let encoded = value.addingPercentEncoding(withAllowedCharacters: unreserved) else {
                throw InventoryError.unavailable
            }
            return key + "=" + encoded
        }.joined(separator: "&")
        body = Data(form.utf8)
    }
}

struct StripeResponse: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let status: Int
    let body: Data
    var description: String { "StripeResponse(<redacted>)" }
    var debugDescription: String { description }
}

protocol StripeTransport: Sendable {
    func send(_ request: StripeRequest) async throws -> StripeResponse
}
