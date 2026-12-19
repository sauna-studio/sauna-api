import Foundation
@testable import SaunaAPIDatabase
@testable import SaunaAPIServer

private actor SweepTransport: StripeTransport {
    private var routes: [String: StripeRefundFixture] = [:]
    private var current: StripeRefundFixture?
    private let stall: AsyncStream<Void>.Continuation?
    private(set) var events: [String] = []
    private(set) var cancelled = false
    private(set) var invalidMethod = false

    init(stall: AsyncStream<Void>.Continuation? = nil) { self.stall = stall }

    func respond(to candidate: CheckoutConfirmationCandidate, with replies: StripeRefundFixture) {
        routes[candidate.eventID] = replies
    }

    func send(_ request: StripeRequest) async throws -> StripeResponse {
        guard request.method == .get else {
            invalidMethod = true
            throw LocalDatabaseError.unavailable
        }
        let prefix = "/v1/events/"
        if request.path.hasPrefix(prefix) {
            let id = String(request.path.dropFirst(prefix.count))
            events.append(id)
            if events.count == 1, let stall {
                stall.yield(())
                do {
                    try await Task.sleep(for: .seconds(20))
                } catch {
                    cancelled = Task.isCancelled
                    throw error
                }
            }
            current = routes.removeValue(forKey: id)
        }
        guard let current else { throw LocalDatabaseError.unavailable }
        return try await current.send(request)
    }
}

struct ConfirmationSweep {
    private typealias Candidate = CheckoutConfirmationCandidate
    private typealias Runner = CheckoutConfirmationRunner
    let store, peer, unassigned: CheckoutConfirmationStore

    private func runner(_ transport: SweepTransport, for target: CheckoutConfirmationStore,
                        timeout: Duration = .seconds(10)) throws -> Runner {
        let verifier = try CheckoutConfirmationVerifier(
            transport: transport, reservationPage: URL(string: StripeSessionFixture.page)!,
            settlement: { CheckoutSettlement(reference: $0, paidMicroseconds: 1_577_836_800_000_000) })
        return Runner(store: target, verifier: verifier, attemptTimeout: timeout)
    }

    private func cancellation() async throws {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let blocking = SweepTransport(stall: signal)
        let worker = try CheckoutConfirmationScheduler(runner: runner(blocking, for: store))
        let task = Task {
            defer { signal.finish() }
            try await worker.run()
        }
        let active = await started.first(where: { _ in true }) != nil
        task.cancel()
        try await task.value
        guard active, await blocking.cancelled, await blocking.events == ["evt_a1"] else {
            throw LocalDatabaseError.unavailable
        }

        let stalled = SweepTransport(stall: AsyncStream<Void>.makeStream().continuation)
        let batch = try await runner(stalled, for: store, timeout: .milliseconds(100)).reconcile()
        guard await stalled.cancelled, batch.attempted == 32, batch.failed == 32, batch.next != nil,
              await stalled.events.count == 32, await stalled.events.last == "evt_a1_a11" else {
            throw LocalDatabaseError.unavailable
        }
    }

    private func pages(_ start: Candidate) async throws {
        let transport = SweepTransport()
        let worker = try runner(transport, for: store)
        let position = Runner.Cursor(start)
        do {
            _ = try await runner(transport, for: unassigned).reconcile(after: position)
            throw LocalDatabaseError.unavailable
        } catch InventoryError.invalidInput {}
        let page = try await store.candidates(after: position, limit: 33)
        guard await transport.events.isEmpty, page.count == 33, page[0].eventID == "evt_effect_7",
              page[2].eventID == "evt_effect_8", page[3].eventID == "evt_again_9",
              page[5].eventID == "evt_again_10", page[7].eventID == "evt_again_11",
              page[9].eventID == "evt_again_12", page[31].eventID == "evt_again_23",
              page[32].eventID == "evt_effect_23" else { throw LocalDatabaseError.unavailable }
        for index in [0, 2, 7, 32] {
            let replies = ConfirmationScenarios.responses(page[index])
            await replies.whenFetchingIntent { _ = try await store.candidates(limit: 1) }
            await transport.respond(to: page[index], with: replies)
        }
        await transport.respond(to: page[3], with: ConfirmationScenarios.responses(
            page[3], intent: .body(.intentWithPendingRefund), refunds: .cancelled))
        await transport.respond(to: page[5], with: ConfirmationScenarios.responses(
            page[5], disputes: .body(.disputes(true))))
        await transport.respond(to: page[9], with: ConfirmationScenarios.responses(
            page[9], intent: .body(.intentWithPendingRefund), refunds: .lost))
        let first = try await worker.reconcile(after: position)
        // The saved stops for 9 and 12 both need review. Only 9 interrupted
        // the operation. The unknown list for 12 did not override its stop.
        let expected = page.indices.filter { ![4, 6, 8, 10, 32].contains($0) }.map { page[$0].eventID }
        guard let next = first.next, first.attempted == 28, first.failed == 23, first.confirmed == 3,
              first.needsReview == 3, await transport.events == expected,
              try await peer.outcome(for: page[1]).status == .confirmed,
              try await peer.outcome(for: page[4]) == .init(status: .pending, refundObserved: true, disputeObserved: false),
              try await peer.outcome(for: page[6]) == .init(status: .pending, refundObserved: false, disputeObserved: true),
              try await peer.outcome(for: page[8]).status == .confirmed,
              try await peer.outcome(for: page[10]) == .init(status: .pending, refundObserved: true, disputeObserved: false),
              try await peer.outcome(for: page[31]).status == .pending else { throw LocalDatabaseError.unavailable }
        let second = try await worker.reconcile(after: next)
        guard second.next == nil, second.attempted == 21, second.confirmed == 1,
              second.failed == 20, second.needsReview == 0, await transport.events.count == 49,
              await transport.events[28] == "evt_effect_23",
              try await peer.outcome(for: page[31]).status == .confirmed, await !transport.invalidMethod else {
            throw LocalDatabaseError.unavailable
        }
    }

    private enum PollError: Error { case lookup, complete }

    private actor Rounds {
        var polls = 0, waits = 0, completed = 0
        func read(_ runner: Runner, _ cursor: Runner.Cursor?, _ transport: SweepTransport,
                  retry: Candidate) async throws -> Runner.Batch {
            polls += 1
            if polls == 2 { throw PollError.lookup }
            let batch = try await runner.reconcile(after: cursor)
            if batch.next == nil {
                completed += 1
                if completed == 1 {
                    await transport.respond(to: retry, with: ConfirmationScenarios.responses(retry))
                }
            }
            return batch
        }
        func pause(_ duration: Duration) throws {
            waits += 1
            guard waits == polls, duration == .seconds(5), polls <= 10 else { throw LocalDatabaseError.unavailable }
            if completed == 2 { throw PollError.complete }
        }
    }

    private func restart(_ retry: Candidate) async throws {
        let transport = SweepTransport()
        let worker = try runner(transport, for: store)
        let rounds = Rounds()
        let scheduler = CheckoutConfirmationScheduler(reconcile: { cursor in
            try await rounds.read(worker, cursor, transport, retry: retry)
        }, sleep: { try await rounds.pause($0) })
        do {
            try await scheduler.run()
            throw LocalDatabaseError.unavailable
        } catch PollError.complete {}
        let events = await transport.events
        guard events.count > 32, events[31] == "evt_a1_a11", events[32] == "evt_a1_a13",
              events.filter({ $0 == "evt_a1" }).count == 2,
              events.filter({ $0 == retry.eventID }).count == 2,
              !events.contains("evt_effect_9"), !events.contains("evt_again_23"),
              try await peer.outcome(for: retry).status == .confirmed, await !transport.invalidMethod else {
            throw LocalDatabaseError.unavailable
        }
    }

    func verify(start: CheckoutConfirmationCandidate, retry: CheckoutConfirmationCandidate) async throws {
        try await cancellation()
        try await pages(start)
        try await restart(retry)
    }
}
