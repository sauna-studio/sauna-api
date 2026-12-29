package import Foundation
import Logging
package import SaunaAPIDatabase
package import ServiceLifecycle

/// Polls one kind of work on cancellations: sending refunds or releasing seats.
package struct CancellationScheduler: Service {
    private let processNext: @Sendable (UUID?, Set<UUID>) async throws -> CancellationBatch
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> ContinuousClock.Instant
    private let logger: Logger

    package init(releases runner: CancellationReleaseRunner) {
        self.init(label: "SaunaCancellationRelease") { try await runner.releaseNext(after: $0, skipping: $1) }
    }

    package init(refunds runner: CancellationRefundRunner) {
        self.init(label: "SaunaCancellationRefund") { try await runner.processNext(after: $0, skipping: $1) }
    }

    private init(label: String, processNext: @escaping @Sendable (UUID?, Set<UUID>) async throws -> CancellationBatch) {
        self.init(processNext: processNext, sleep: { try await Task.sleep(for: $0) }, now: { .now }, logger: Logger(label: label))
    }

    init(processNext: @escaping @Sendable (UUID?, Set<UUID>) async throws -> CancellationBatch,
         sleep: @escaping @Sendable (Duration) async throws -> Void,
         now: @escaping @Sendable () -> ContinuousClock.Instant,
         logger: Logger) {
        self.processNext = processNext
        self.sleep = sleep
        self.now = now
        self.logger = logger
    }

    package func run() async throws {
        try await cancelWhenGracefulShutdown {
            // Kept between polls, so that a long list of waiting bookings cannot hide the ones after it.
            var position: UUID?
            var retries: [UUID: ContinuousClock.Instant] = [:]
            while !Task.isCancelled {
                do {
                    for _ in 0..<8 {
                        try Task.checkCancellation()
                        let instant = now()
                        retries = retries.filter { $0.value > instant }
                        let batch = try await processNext(position, Set(retries.keys))
                        position = batch.next
                        // The work itself can take a while, so count from its end.
                        let finished = now()
                        for (booking, wait) in batch.waits { retries[booking] = finished.advanced(by: wait) }
                        // Counts only. The bookings and the people behind them stay out of the log.
                        if batch.needsPerson > 0 || batch.failed > 0 {
                            logger.warning("Some cancellations are not settled.",
                                           metadata: ["needsPerson": "\(batch.needsPerson)", "failed": "\(batch.failed)"])
                        }
                        guard position != nil else { break }
                    }
                } catch {
                    if Task.isCancelled { return }
                    logger.warning("Cancellation poll failed. Retrying after backoff.")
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
