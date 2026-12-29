import Foundation
import SaunaAPIIdentity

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

    func decode<T: Decodable>(_ type: T.Type, unsignedIntegersAt paths: [[String]] = []) throws -> T {
        do {
            if !paths.isEmpty {
                try rejectDuplicateJSONProperties(body, unsignedIntegersAt: paths)
            }
            let value = try JSONDecoder().decode(type, from: body)
            try Task.checkCancellation()
            return value
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw InventoryError.unavailable
        }
    }
}

protocol StripeTransport: Sendable {
    /// One silent request must not hold up every other refund or a shutdown.
    var requestTimeout: Duration { get }
    /// Has to return soon after its task is cancelled. The timeout depends on that.
    func send(_ request: StripeRequest) async throws -> StripeResponse
}

extension StripeTransport {
    var requestTimeout: Duration { .seconds(30) }

    /// A timed out POST may still have arrived. Its caller has to look for the result and must not repeat it.
    private func sendInTime(_ request: StripeRequest) async throws -> StripeResponse {
        let limit = requestTimeout
        return try await withThrowingTaskGroup(of: StripeResponse.self) { tasks in
            tasks.addTask { try await send(request) }
            tasks.addTask { try await Task.sleep(for: limit); throw InventoryError.unavailable }
            defer { tasks.cancelAll() }
            guard let response = try await tasks.next() else { throw InventoryError.unavailable }
            return response
        }
    }

    func decode<Response: Decodable & Sendable>(
        _ request: StripeRequest, as type: Response.Type, maximumBytes: Int = 65_536,
        unsignedIntegersAt paths: [[String]]
    ) async throws -> Response {
        try await validatedResponse(request, maximumBytes: maximumBytes, unsignedIntegersAt: paths).decode(type)
    }

    func validatedResponse(
        _ request: StripeRequest, maximumBytes: Int = 65_536, unsignedIntegersAt paths: [[String]]
    ) async throws -> StripeResponse {
        do {
            try Task.checkCancellation()
            let response = try await sendInTime(request)
            try Task.checkCancellation()
            guard response.status == 200 else { throw InventoryError.unavailable }
            try rejectDuplicateJSONProperties(response.body, maximumBytes: maximumBytes, unsignedIntegersAt: paths)
            try Task.checkCancellation()
            return response
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            // Neither upstream errors nor decoder diagnostics are safe to log.
            throw InventoryError.unavailable
        }
    }
}
