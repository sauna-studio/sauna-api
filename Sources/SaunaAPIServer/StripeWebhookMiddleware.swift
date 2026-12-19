import Foundation
import HTTPTypes
import OpenAPIRuntime
public import SaunaAPIContract
import SaunaAPIDatabase
import SaunaAPIIdentity

struct StripeWebhookMiddleware: ServerMiddleware {
    let receiver: StripeCheckoutWebhook?

    func intercept(
        _ request: HTTPRequest, body: HTTPBody?, metadata: ServerRequestMetadata, operationID: String,
        next: @concurrent @Sendable (HTTPRequest, HTTPBody?, ServerRequestMetadata) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        guard operationID == Operations.ReceiveStripeCheckoutEvent.id else {
            return try await next(request, body, metadata)
        }
        guard let receiver else { return AuthHTTPFailure(status: .serviceUnavailable).response() }
        let fields = request.headerFields
        let signatures = fields.filter { $0.name == HTTPField.Name("Stripe-Signature")! }.map(\.value)
        let types = fields.filter { $0.name == .contentType }
        guard request.method == .post, request.path == "/webhooks/stripe/checkout",
              signatures.count == 1, signatures[0].utf8.count <= 8192,
              types.count == 1, Self.acceptsJSON(types[0].value),
              fields[.contentEncoding] == nil, let body else {
            return AuthHTTPFailure(status: .badRequest).response()
        }

        do {
            let bytes = try await Self.collect(body)
            try await receiver.receive(body: bytes, signatureHeaders: signatures)
            try Task.checkCancellation()
            return (.init(status: .noContent, headerFields: [
                .cacheControl: "no-store", HTTPField.Name("X-Content-Type-Options")!: "nosniff",
            ]), nil)
        } catch StripeCheckoutWebhook.Failure.rejected {
            return AuthHTTPFailure(status: .badRequest).response()
        } catch let failure as AuthHTTPFailure where failure.status == .contentTooLarge {
            return AuthHTTPFailure(status: .contentTooLarge).response()
        } catch {
            // The runtime can attach request headers to thrown errors, including cancellation.
            return AuthHTTPFailure(status: .serviceUnavailable).response()
        }
    }

    private static func acceptsJSON(_ field: String) -> Bool {
        guard field.utf8.allSatisfy({ (32...126).contains($0) || $0 == 9 }) else { return false }
        let parts = field.lowercased().split(separator: ";", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return parts == ["application/json"] || parts == ["application/json", "charset=utf-8"]
    }

    static func collect(_ body: HTTPBody) async throws -> Data {
        if case .known(let length) = body.length, length > StripeCheckoutWebhook.maximumBytes {
            throw AuthHTTPFailure(status: .contentTooLarge)
        }
        return try await authenticationDeadline {
            var bytes = Data()
            for try await chunk in body {
                try Task.checkCancellation()
                guard chunk.count <= StripeCheckoutWebhook.maximumBytes - bytes.count else {
                    throw AuthHTTPFailure(status: .contentTooLarge)
                }
                bytes.append(contentsOf: chunk)
            }
            return bytes
        }
    }
}

extension ServiceAPI {
    public func receiveStripeCheckoutEvent(
        _ input: Operations.ReceiveStripeCheckoutEvent.Input
    ) async throws -> Operations.ReceiveStripeCheckoutEvent.Output {
        // A decoded value cannot prove a signature over the original bytes.
        throw AuthHTTPFailure(status: .serviceUnavailable)
    }
}
