import Logging
import SaunaAPIDatabase
import ServiceLifecycle

struct CheckoutReconciliationScheduler: Service {
    typealias Cursor = CheckoutReconciliationStore.Cursor
    typealias Batch = CheckoutReconciliationStore.Batch
    private let reconcile: @Sendable (Cursor?) async throws -> Batch
    private let sleep: @Sendable (Duration) async throws -> Void

    init(store: CheckoutReconciliationStore) {
        self.init(reconcile: { try await store.reconcile(after: $0) }, sleep: { try await Task.sleep(for: $0) })
    }

    init(reconcile: @escaping @Sendable (Cursor?) async throws -> Batch,
         sleep: @escaping @Sendable (Duration) async throws -> Void) {
        self.reconcile = reconcile
        self.sleep = sleep
    }

    func run() async throws {
        try await cancelWhenGracefulShutdown {
            let logger = Logger(label: "SaunaCheckoutReconciliation")
            var cursor: Cursor?
            while !Task.isCancelled {
                do {
                    let batch = try await reconcile(cursor)
                    cursor = batch.next
                    if batch.failed > 0 {
                        logger.warning("Checkout reconciliation failed for \(batch.failed) of \(batch.attempted) attempts.")
                    }
                } catch {
                    if Task.isCancelled { return }
                    logger.warning("Checkout candidate lookup failed. Will poll again after backoff.")
                }
                if Task.isCancelled { return }
                do {
                    try await sleep(.seconds(5))
                } catch is CancellationError where Task.isCancelled {
                    return
                }
            }
        }
    }
}
