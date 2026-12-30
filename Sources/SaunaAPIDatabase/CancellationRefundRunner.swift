package import Foundation

/// Sends the refunds of accepted cancellations and looks up their results, or checks recorded successes again, one page at a time.
package struct CancellationRefundRunner: Sendable {
    typealias Outcome = CancellationRefundCoordinator.Outcome

    static let pageSize = 32
    /// The provider still works on it, or the only permitted send left no trace. Look again, but never send again.
    static let resultInterval = Duration.seconds(300)
    static let failureInterval = Duration.seconds(60)
    static let ineligibleInterval = Duration.seconds(600)
    /// A recorded success is looked up once a day at most, so nothing about it is urgent.
    static let checkInterval = Duration.seconds(3600)

    private let waits: (result: Duration, failure: Duration, ineligible: Duration)
    private let pending: @Sendable (UUID?, Int) async throws -> [CancellationRefundRequest]
    private let process: @Sendable (CancellationRefundRequest) async throws -> Outcome

    init(store: CancellationRefundStore, coordinator: CancellationRefundCoordinator) {
        self.init(pending: { try await store.pending(after: $0, limit: $1) }, process: { try await coordinator.process($0) })
    }

    /// Finds refunds that failed or were disputed after their recorded success. Sends nothing.
    init(checking store: CancellationRefundStore, coordinator: CancellationRefundCoordinator) {
        self.init(checks: { try await store.dueChecks(after: $0, limit: $1) }, check: { try await coordinator.check($0) })
    }

    init(checks: @escaping @Sendable (UUID?, Int) async throws -> [CancellationRefundRequest],
         check: @escaping @Sendable (CancellationRefundRequest) async throws -> Outcome) {
        self.init(pending: checks, process: check, waits: (Self.checkInterval, Self.ineligibleInterval, Self.checkInterval))
    }

    init(pending: @escaping @Sendable (UUID?, Int) async throws -> [CancellationRefundRequest],
         process: @escaping @Sendable (CancellationRefundRequest) async throws -> Outcome,
         waits: (result: Duration, failure: Duration, ineligible: Duration) = (resultInterval, failureInterval, ineligibleInterval)) {
        self.pending = pending
        self.process = process
        self.waits = waits
    }

    package func processNext(after reservationID: UUID?, skipping: Set<UUID> = []) async throws -> CancellationBatch {
        let found = try await pending(reservationID, Self.pageSize + 1)
        let page = found.prefix(Self.pageSize)
        var batch = CancellationBatch(next: found.count > page.count ? page.last?.reservationID : nil)
        for request in page where !skipping.contains(request.reservationID) {
            // A recorded stop leaves the list. A shutdown must not discard the only report of it.
            if Task.isCancelled { break }
            do {
                switch try await process(request) {
                case .recorded(.succeeded): batch.finished += 1
                case .recorded(.pending): batch.waits[request.reservationID] = waits.result
                case .awaitingEvidence:
                    batch.needsPerson += 1
                    batch.waits[request.reservationID] = waits.result
                // A dispute recorded elsewhere stops a refund without taking it off the list.
                case .recorded(.stopped), .noTarget:
                    batch.needsPerson += 1
                    batch.waits[request.reservationID] = waits.ineligible
                }
            } catch {
                if Task.isCancelled { break }
                batch.failed += 1
                batch.waits[request.reservationID] = waits.failure
            }
        }
        return batch
    }
}
