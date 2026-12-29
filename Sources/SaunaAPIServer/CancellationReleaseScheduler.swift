package import Foundation
import Logging
package import SaunaAPIDatabase
package import ServiceLifecycle

package struct CancellationReleaseScheduler: Service {
    typealias Batch = CancellationReleaseRunner.Batch
    /// Checking a blocked booking locks its whole facility, so it must not happen on every poll.
    static let blockedInterval = Duration.seconds(600)
    private let releaseNext: @Sendable (UUID?, Set<UUID>) async throws -> Batch
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> ContinuousClock.Instant
    private let logger: Logger

    package init(runner: CancellationReleaseRunner) {
        self.init(releaseNext: { try await runner.releaseNext(after: $0, skipping: $1) },
                  sleep: { try await Task.sleep(for: $0) }, now: { .now })
    }

    init(releaseNext: @escaping @Sendable (UUID?, Set<UUID>) async throws -> Batch,
         sleep: @escaping @Sendable (Duration) async throws -> Void,
         now: @escaping @Sendable () -> ContinuousClock.Instant,
         logger: Logger = Logger(label: "SaunaCancellationRelease")) {
        self.releaseNext = releaseNext
        self.sleep = sleep
        self.now = now
        self.logger = logger
    }

    package func run() async throws {
        try await cancelWhenGracefulShutdown {
            // Kept between polls, so that a long list of blocked bookings cannot hide the ones after it.
            var position: UUID?
            var retries: [UUID: ContinuousClock.Instant] = [:]
            while !Task.isCancelled {
                do {
                    for _ in 0..<8 {
                        try Task.checkCancellation()
                        let instant = now()
                        retries = retries.filter { $0.value > instant }
                        let batch = try await releaseNext(position, Set(retries.keys))
                        position = batch.next
                        for booking in batch.blocked { retries[booking] = instant.advanced(by: Self.blockedInterval) }
                        // Counts only. The bookings and the people behind them stay out of the log.
                        if !batch.blocked.isEmpty || batch.failed > 0 {
                            logger.warning("Some cancelled bookings still hold their seats.",
                                           metadata: ["blocked": "\(batch.blocked.count)", "failed": "\(batch.failed)"])
                        }
                        guard position != nil else { break }
                    }
                } catch {
                    if Task.isCancelled { return }
                    logger.warning("Release poll failed. Retrying after backoff.")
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
