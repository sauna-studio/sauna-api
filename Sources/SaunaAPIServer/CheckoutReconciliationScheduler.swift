import Logging
import SaunaAPIDatabase
import ServiceLifecycle

protocol CheckoutPollBatch: Sendable {
    associatedtype Cursor: Sendable
    var next: Cursor? { get }
    func report(to logger: Logger)
}

extension CheckoutReconciliationStore.Batch: CheckoutPollBatch {
    func report(to logger: Logger) {
        if failed > 0 {
            logger.warning("Checkout reconciliation failed for \(failed) of \(attempted) attempts.")
        }
    }
}

extension CheckoutConfirmationRunner.Batch: CheckoutPollBatch {
    func report(to logger: Logger) {
        if failed > 0 || needsReview > 0 {
            logger.warning("Checkout confirmation attempted \(attempted), confirmed \(confirmed), failed \(failed), requiring review \(needsReview).")
        }
    }
}

extension CheckoutReceiptRecovery.Batch: CheckoutPollBatch {
    func report(to logger: Logger) {
        if failed > 0 || missingReference > 0 {
            logger.warning("Checkout receipt recovery attempted \(attempted), missing a reference \(missingReference), failed \(failed).")
        }
    }
}

typealias CheckoutReconciliationScheduler = CheckoutScheduler<CheckoutReconciliationStore.Batch>
typealias CheckoutReceiptRecoveryScheduler = CheckoutScheduler<CheckoutReceiptRecovery.Batch>
typealias CheckoutConfirmationScheduler = CheckoutScheduler<CheckoutConfirmationRunner.Batch>

struct CheckoutScheduler<Batch: CheckoutPollBatch>: Service {
    typealias Cursor = Batch.Cursor
    private let reconcile: @Sendable (Cursor?) async throws -> Batch
    private let sleep: @Sendable (Duration) async throws -> Void

    init(store: CheckoutReconciliationStore) where Batch == CheckoutReconciliationStore.Batch {
        self.init(reconcile: { try await store.reconcile(after: $0) }, sleep: { try await Task.sleep(for: $0) })
    }

    init(runner: CheckoutConfirmationRunner) where Batch == CheckoutConfirmationRunner.Batch {
        self.init(reconcile: { try await runner.reconcile(after: $0) }, sleep: { try await Task.sleep(for: $0) })
    }

    init(recovery: CheckoutReceiptRecovery) where Batch == CheckoutReceiptRecovery.Batch {
        self.init(reconcile: { try await recovery.reconcile(after: $0) }, sleep: { try await Task.sleep(for: $0) })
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
                    batch.report(to: logger)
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
