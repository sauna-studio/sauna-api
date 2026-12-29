package import Foundation

/// Sends the refunds of accepted cancellations and looks up their results, one page at a time.
package struct CancellationRefundRunner: Sendable {
    typealias Outcome = CancellationRefundCoordinator.Outcome

    static let pageSize = 32
    /// The provider still works on it, or the only permitted send left no trace. Look again, but never send again.
    static let resultInterval = Duration.seconds(300)
    static let failureInterval = Duration.seconds(60)
    static let ineligibleInterval = Duration.seconds(600)

    private let pending: @Sendable (UUID?, Int) async throws -> [CancellationRefundRequest]
    private let process: @Sendable (CancellationRefundRequest) async throws -> Outcome

    init(store: CancellationRefundStore, coordinator: CancellationRefundCoordinator) {
        self.init(pending: { try await store.pending(after: $0, limit: $1) }, process: { try await coordinator.process($0) })
    }

    init(pending: @escaping @Sendable (UUID?, Int) async throws -> [CancellationRefundRequest],
         process: @escaping @Sendable (CancellationRefundRequest) async throws -> Outcome) {
        self.pending = pending
        self.process = process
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
                case .recorded(.pending): batch.waits[request.reservationID] = Self.resultInterval
                case .awaitingEvidence:
                    batch.needsPerson += 1
                    batch.waits[request.reservationID] = Self.resultInterval
                // A dispute recorded elsewhere stops a refund without taking it off the list.
                case .recorded(.stopped), .noTarget:
                    batch.needsPerson += 1
                    batch.waits[request.reservationID] = Self.ineligibleInterval
                }
            } catch {
                if Task.isCancelled { break }
                batch.failed += 1
                batch.waits[request.reservationID] = Self.failureInterval
            }
        }
        return batch
    }
}
