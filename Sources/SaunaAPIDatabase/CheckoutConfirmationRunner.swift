import Foundation
import SaunaAPIIdentity
import Synchronization

package struct CheckoutConfirmationRunner: Sendable {
    package typealias Cursor = CheckoutConfirmationStore.Cursor

    package struct Batch: Sendable {
        package let attempted, failed, confirmed, needsReview: Int
        package let next: Cursor?
    }

    private static let batchSize = 32
    private let store: CheckoutConfirmationStore
    private let verifier: CheckoutConfirmationVerifier
    private let attemptTimeout: Duration

    init(store: CheckoutConfirmationStore, verifier: CheckoutConfirmationVerifier,
         attemptTimeout: Duration = .seconds(10)) {
        self.store = store
        self.verifier = verifier
        self.attemptTimeout = attemptTimeout
    }

    package func reconcile(after cursor: Cursor? = nil) async throws -> Batch {
        let candidates = try await store.candidates(after: cursor, limit: Self.batchSize + 1)
        let page = candidates.prefix(Self.batchSize)
        var attempted = 0, failed = 0, confirmed = 0, needsReview = 0
        var resolved: UUID?
        for candidate in page {
            try Task.checkCancellation()
            guard candidate.reservationID != resolved else { continue }
            attempted += 1
            // A stop can commit before the next list request times out.
            // Keep the acknowledged outcome even if that request fails.
            let committed = Mutex<CheckoutConfirmationOutcome?>(nil)
            do {
                try await authenticationDeadline(timeout: attemptTimeout) {
                    _ = try await store.process(candidate, using: verifier) { outcome in
                        committed.withLock { $0 = outcome }
                    }
                }
            } catch {
                try Task.checkCancellation()
                failed += 1
            }
            guard let result = committed.withLock({ $0 }) else { continue }
            if result.needsReview {
                needsReview += 1
            } else if result.status == .confirmed {
                confirmed += 1
            }
            if result.status == .confirmed || result.disputeObserved || result.refundObserved {
                resolved = candidate.reservationID
            }
        }
        try Task.checkCancellation()
        let next = candidates.count > page.count ? page.last.map(Cursor.init) : nil
        return Batch(attempted: attempted, failed: failed, confirmed: confirmed, needsReview: needsReview, next: next)
    }
}
