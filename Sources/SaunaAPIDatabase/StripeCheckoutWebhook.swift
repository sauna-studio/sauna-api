import Crypto
package import Foundation
package import PostgresNIO

package struct StripeCheckoutWebhook: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    package enum Failure: Error { case rejected, unavailable }
    package static let maximumBytes = 65_536

    private let store: CheckoutEventStore
    private let key: SymmetricKey
    private let currentTime: @Sendable () -> Int64

    package var description: String { "StripeCheckoutWebhook(<redacted>)" }
    package var debugDescription: String { description }

    package init(client: PostgresClient, endpointKey: Data,
                 currentTime: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) }) throws {
        guard !endpointKey.isEmpty else { throw Failure.unavailable }
        store = CheckoutEventStore(client: client)
        key = SymmetricKey(data: endpointKey)
        self.currentTime = currentTime
    }

    package func receive(body: Data, signatureHeaders: [String]) async throws {
        try Task.checkCancellation()
        guard body.count <= Self.maximumBytes else { throw Failure.rejected }
        do {
            let delivery = try SignedStripeDelivery(body: body, signatureHeaders: signatureHeaders,
                                                    endpointKey: key, now: currentTime())
            guard !body.contains(0), String(validating: body, as: UTF8.self) != nil else {
                throw SignedStripeDelivery.Failure.rejected
            }
            _ = try await store.record(delivery)
        } catch is CancellationError {
            throw CancellationError()
        } catch is SignedStripeDelivery.Failure {
            throw Failure.rejected
        } catch {
            // A missing session, a conflicting receipt or an uncertain commit needs redelivery.
            throw Failure.unavailable
        }
    }
}
