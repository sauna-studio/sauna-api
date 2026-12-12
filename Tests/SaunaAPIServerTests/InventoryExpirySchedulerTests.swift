import Foundation
import SaunaAPIIdentity
@testable import SaunaAPIServer
import Testing

struct InventoryExpirySchedulerTests {
    private enum PollError: Error { case transient, stop }

    @Test func expiryRequiresBothAConfiguredFacilityAndLocalAuthentication() throws {
        let id = UUID()
        #expect(try InventoryExpiryScheduler.localFacilityID(nil, localAuth: true) == nil)
        #expect(try InventoryExpiryScheduler.localFacilityID(nil, localAuth: false) == nil)
        #expect(try InventoryExpiryScheduler.localFacilityID(id.uuidString, localAuth: true) == id)
        #expect(throws: AuthenticationError.invalidInput) {
            try InventoryExpiryScheduler.localFacilityID(id.uuidString, localAuth: false)
        }
        for invalid in ["", "all", id.uuidString + "," + UUID().uuidString] {
            #expect(throws: AuthenticationError.invalidInput) {
                try InventoryExpiryScheduler.localFacilityID(invalid, localAuth: true)
            }
        }
    }

    @Test func workerBacksOffAfterFailuresAndEmptyPollsThenDrainsAvailableWork() async {
        actor Queue {
            var attempts = 0
            var pauses: [Int] = []
            func next() throws -> Bool {
                attempts += 1
                if attempts == 1 { throw PollError.transient }
                return attempts == 3 || attempts == 4
            }
            func pause() throws {
                pauses.append(attempts)
                if pauses.count == 3 { throw PollError.stop }
            }
        }
        let queue = Queue()
        let worker = InventoryExpiryScheduler(
            expireNext: { try await queue.next() },
            sleep: { delay in
                #expect(delay == .seconds(5))
                try await queue.pause()
            }
        )
        await #expect(throws: PollError.stop) { try await worker.run() }
        #expect(await queue.pauses == [1, 2, 5])
    }

    @Test func sustainedBacklogStillYieldsBetweenBatches() async {
        actor Queue {
            var attempts = 0
            func next() -> Bool {
                attempts += 1
                return attempts < 100
            }
        }
        let queue = Queue()
        let worker = InventoryExpiryScheduler(
            expireNext: { await queue.next() },
            sleep: { _ in throw PollError.stop }
        )
        await #expect(throws: PollError.stop) { try await worker.run() }
        #expect(await queue.attempts == 32)
    }

    @Test func cancellationInterruptsIdleWaitWithoutAnotherPoll() async throws {
        actor Queue {
            var attempts = 0
            func next() -> Bool {
                attempts += 1
                return false
            }
        }
        let queue = Queue()
        let (idle, signal) = AsyncStream<Void>.makeStream()
        let worker = InventoryExpiryScheduler(
            expireNext: { await queue.next() },
            sleep: { _ in
                signal.yield(())
                try await Task.sleep(for: .seconds(30))
                Issue.record("Cancellation did not end the wait")
            }
        )
        let task = Task { try await worker.run() }
        for await _ in idle { break }
        task.cancel()
        try await task.value
        signal.finish()
        #expect(await queue.attempts == 1)
    }
}
