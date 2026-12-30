import Foundation
import Logging
@testable import SaunaAPIDatabase
@testable import SaunaAPIServer
import Synchronization
import Testing

struct CancellationSchedulerTests {
    private static func booking(_ number: Int) -> UUID {
        UUID(uuidString: "00000000-0000-4000-8000-" + ("000000000000" + String(number)).suffix(12))!
    }

    private static func requests(_ numbers: some Sequence<Int>) -> [CancellationReleaseRequest] {
        numbers.map { .init(facilityID: booking(0), reservationID: booking($0), requestID: booking($0), path: .withoutRefund) }
    }

    @Test func oneFailureOrBlockedBookingDoesNotStopTheOthersOrThePage() async throws {
        let tried = Mutex<[UUID]>([])
        let runner = CancellationReleaseRunner(pending: { after, limit in
            #expect(limit == 33)
            let all = Self.requests(1...40)
            return Array(all.filter { request in after.map { request.reservationID.uuidString > $0.uuidString } ?? true }.prefix(limit))
        }, complete: { request in
            tried.withLock { $0.append(request.reservationID) }
            if request.reservationID == Self.booking(1) { throw InventoryError.unavailable }
            return request.reservationID != Self.booking(2)
        })
        let first = try await runner.releaseNext(after: nil)
        #expect(first == .init(finished: 30, needsPerson: 1, failed: 1, waits: [Self.booking(2): .seconds(600)], next: Self.booking(32)))
        let second = try await runner.releaseNext(after: first.next)
        #expect(second == .init(finished: 8))
        #expect(tried.withLock { $0 } == (1...40).map(Self.booking))
        // A skipped booking is neither tried nor counted, but the page still ends in the same place.
        let skipped = try await runner.releaseNext(after: nil, skipping: [Self.booking(2), Self.booking(32)])
        #expect(skipped == .init(finished: 29, failed: 1, next: Self.booking(32)))
    }

    @Test func aDecisionDoesNotWaitForAnEarlierRefusal() async throws {
        let request = CancellationReleaseRequest(facilityID: Self.booking(0), reservationID: Self.booking(1), requestID: Self.booking(1), path: .decision)
        let runner = CancellationReleaseRunner(pending: { _, _ in [request] + Self.requests(2...2) }, complete: { $0 == request })
        #expect(try await runner.releaseNext(after: nil, skipping: [Self.booking(1), Self.booking(2)]) == .init(finished: 1))
    }

    @Test func cancellationStopsWithinAPage() async throws {
        let tried = Mutex(0)
        let runner = CancellationReleaseRunner(pending: { _, _ in Self.requests(1...5) }, complete: { _ in
            tried.withLock { $0 += 1 }
            unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
            throw InventoryError.unavailable
        })
        let task = Task { try await runner.releaseNext(after: nil) }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(tried.withLock { $0 } == 1)
    }

    @Test func eachRefundOutcomeHasItsOwnIntervalAndOnlyUnsettledOnesNeedAPerson() async throws {
        let outcomes: [CancellationRefundCoordinator.Outcome?] = [.recorded(.succeeded), .recorded(.stopped), .recorded(.pending), .awaitingEvidence, .noTarget, nil]
        let requests = (1...6).map { CancellationRefundRequest(facilityID: Self.booking(0), reservationID: Self.booking($0), requestID: Self.booking($0)) }
        let runner = CancellationRefundRunner(pending: { _, _ in requests }, process: { request in
            guard let index = requests.firstIndex(of: request), let outcome = outcomes[index] else { throw InventoryError.unavailable }
            return outcome
        })
        let batch = try await runner.processNext(after: nil)
        #expect(batch == .init(finished: 1, needsPerson: 3, failed: 1, waits: [
            Self.booking(2): .seconds(600), Self.booking(3): .seconds(300), Self.booking(4): .seconds(300), Self.booking(5): .seconds(600), Self.booking(6): .seconds(60),
        ]))
        let skipped = try await runner.processNext(after: nil, skipping: Set(batch.waits.keys))
        #expect(skipped == .init(finished: 1))
    }

    @Test func aCheckOfAnOldRefundWaitsLongerThanANewRefund() async throws {
        let requests = (1...4).map { CancellationRefundRequest(facilityID: Self.booking(0), reservationID: Self.booking($0), requestID: Self.booking($0)) }
        let outcomes: [CancellationRefundCoordinator.Outcome?] = [.recorded(.succeeded), .awaitingEvidence, .recorded(.stopped), nil]
        let runner = CancellationRefundRunner(checks: { _, _ in requests }, check: { request in
            guard let index = requests.firstIndex(of: request), let outcome = outcomes[index] else { throw InventoryError.unavailable }
            return outcome
        })
        #expect(try await runner.processNext(after: nil) == .init(finished: 1, needsPerson: 2, failed: 1, waits: [
            Self.booking(2): .seconds(3600), Self.booking(3): .seconds(3600), Self.booking(4): .seconds(600),
        ]))
    }

    @Test func aShutdownStartsNoOtherRefundButKeepsTheReportOfTheCurrentOne() async throws {
        let requests = (1...2).map { CancellationRefundRequest(facilityID: Self.booking(0), reservationID: Self.booking($0), requestID: Self.booking($0)) }
        let started = Mutex(0)
        let runner = CancellationRefundRunner(pending: { _, _ in requests }, process: { _ in
            started.withLock { $0 += 1 }
            unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
            return .recorded(.stopped)
        })
        let batch = try await Task { try await runner.processNext(after: nil) }.value
        #expect(batch.needsPerson == 1 && batch.failed == 0)
        #expect(started.withLock { $0 } == 1)
    }

    @Test func refundPagesContinueAfterTheLastBooking() async throws {
        let all = (1...40).map { CancellationRefundRequest(facilityID: Self.booking(0), reservationID: Self.booking($0), requestID: Self.booking($0)) }
        let runner = CancellationRefundRunner(pending: { after, limit in
            Array(all.filter { request in after.map { request.reservationID.uuidString > $0.uuidString } ?? true }.prefix(limit))
        }, process: { _ in .recorded(.succeeded) })
        #expect(try await runner.processNext(after: nil) == .init(finished: 32, next: Self.booking(32)))
        #expect(try await runner.processNext(after: Self.booking(32)) == .init(finished: 8))
    }

    /// Runs the scheduler until it has slept `polls` times. Each sleep moves the clock by five seconds.
    private func run(polls: Int, logger: Logger = Logger(label: "Test") { _ in SwiftLogNoOpLogHandler() },
                     _ processNext: @escaping @Sendable (UUID?, Set<UUID>) async throws -> CancellationBatch) async throws {
        let start = ContinuousClock.now, sleeps = Mutex(0)
        let scheduler = CancellationScheduler(processNext: processNext, sleep: { duration in
            #expect(duration == .seconds(5))
            if sleeps.withLock({ $0 += 1; return $0 }) == polls {
                unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
                throw CancellationError()
            }
        }, now: { start.advanced(by: .seconds(5 * sleeps.withLock { $0 })) }, logger: logger)
        try await Task { try await scheduler.run() }.value
    }

    @Test func pollsKeepTheirPositionAndContinueAfterAnError() async throws {
        let positions = Mutex<[UUID?]>([])
        try await run(polls: 3) { after, _ in
            let call = positions.withLock { $0.append(after); return $0.count }
            // Eight pages in the first poll, an error in the second, the end of the list in the third.
            if call == 9 { throw InventoryError.unavailable }
            return .init(finished: 32, next: call < 9 ? Self.booking(call) : nil)
        }
        #expect(positions.withLock { $0 } == [nil] + (1...8).map { Self.booking($0) } + [Self.booking(8)])
    }

    @Test func aBookingWaitsForItsIntervalAndTheLogNamesNobody() async throws {
        let blocked = Self.booking(1), attempts = Mutex(0), lines = Mutex<[String]>([])
        let logger = Logger(label: "Test") { _ in RecordingHandler(lines: { line in lines.withLock { $0.append(line) } }) }
        // 121 polls cover exactly ten minutes after the first one.
        try await run(polls: 121, logger: logger) { _, skipping in
            guard !skipping.contains(blocked) else { return .init() }
            attempts.withLock { $0 += 1 }
            return .init(needsPerson: 1, failed: 1, waits: [blocked: .seconds(600)])
        }
        #expect(attempts.withLock { $0 } == 2)
        let written = lines.withLock { $0 }
        #expect(written.count == 2 && written.allSatisfy { $0.contains("needsPerson=1") && $0.contains("failed=1") })
        #expect(!written.contains { $0.contains(blocked.uuidString) || $0.contains(blocked.uuidString.lowercased()) })
    }
}

private struct RecordingHandler: LogHandler {
    let lines: @Sendable (String) -> Void
    var logLevel = Logger.Level.trace
    var metadata = Logger.Metadata()
    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        lines("\(event.message) " + (event.metadata ?? [:]).map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " "))
    }
}
