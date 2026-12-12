package import Foundation
import Logging
package import SaunaAPIDatabase
import SaunaAPIIdentity
package import ServiceLifecycle

package struct InventoryExpiryScheduler: Service {
    private let expireNext: @Sendable () async throws -> Bool
    private let sleep: @Sendable (Duration) async throws -> Void

    package static func localFacilityID(_ raw: String?, localAuth: Bool) throws -> UUID? {
        guard let raw else { return nil }
        guard localAuth, let id = UUID(uuidString: raw) else { throw AuthenticationError.invalidInput }
        return id
    }

    package init(store: InventoryExpiryStore) {
        self.init(expireNext: { try await store.expireNext() }, sleep: { try await Task.sleep(for: $0) })
    }

    init(
        expireNext: @escaping @Sendable () async throws -> Bool,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.expireNext = expireNext
        self.sleep = sleep
    }

    package func run() async throws {
        try await cancelWhenGracefulShutdown {
            while !Task.isCancelled {
                do {
                    for _ in 0..<32 {
                        try Task.checkCancellation()
                        guard try await expireNext() else { break }
                    }
                } catch {
                    // A lost commit response is ambiguous. Poll the database again
                    // after backoff instead of retrying a previous hold directly.
                    if Task.isCancelled { return }
                    Logger(label: "SaunaInventoryExpiry").warning("Expiry poll failed. Retrying after backoff.")
                }
                do {
                    try await sleep(.seconds(5))
                } catch is CancellationError where Task.isCancelled {
                    return
                }
            }
        }
    }
}
