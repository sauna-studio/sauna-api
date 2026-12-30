package import Foundation
import Logging
package import SaunaAPIDatabase
package import ServiceLifecycle

/// Polls one kind of work on cancellations: sending refunds, checking them again or releasing seats.
package struct CancellationScheduler: Service {
    private let processNext: @Sendable (UUID?, Set<UUID>) async throws -> CancellationBatch
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> ContinuousClock.Instant
    private let logger: Logger
    private let pause: Duration

    package init(releases runner: CancellationReleaseRunner) {
        self.init(label: "SaunaCancellationRelease") { try await runner.releaseNext(after: $0, skipping: $1) }
    }

    package init(refunds runner: CancellationRefundRunner) {
        self.init(label: "SaunaCancellationRefund") { try await runner.processNext(after: $0, skipping: $1) }
    }

    /// Separate from the refunds, so that a long list of old ones cannot delay a new one.
    package init(refundChecks runner: CancellationRefundRunner) {
        self.init(label: "SaunaCancellationRefundCheck", pause: .seconds(60)) { try await runner.processNext(after: $0, skipping: $1) }
    }

    private init(label: String, pause: Duration = .seconds(5),
                 processNext: @escaping @Sendable (UUID?, Set<UUID>) async throws -> CancellationBatch) {
        self.init(processNext: processNext, sleep: { try await Task.sleep(for: $0) }, now: { .now }, logger: Logger(label: label), pause: pause)
    }

    init(processNext: @escaping @Sendable (UUID?, Set<UUID>) async throws -> CancellationBatch,
         sleep: @escaping @Sendable (Duration) async throws -> Void,
         now: @escaping @Sendable () -> ContinuousClock.Instant,
         logger: Logger, pause: Duration = .seconds(5)) {
        self.processNext = processNext
        self.sleep = sleep
        self.now = now
        self.logger = logger
        self.pause = pause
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
                    try await sleep(pause)
                } catch is CancellationError where Task.isCancelled {
                    return
                }
            }
        }
    }
}
