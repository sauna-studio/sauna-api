import Foundation
import Logging
import PostgresNIO
@testable import SaunaAPIDatabase
import Testing
#if canImport(Darwin)
import Darwin
#else
import CoreFoundation
import Glibc
#endif

@Suite(.enabled(if: ProcessInfo.processInfo.environment["SAUNA_CONFIRMATION_TEST_RUN"] != nil,
                "Requires the disposable confirmation database"))
struct ConfirmationWorkerDatabaseTests {
    private static let east = UUID(uuidString: "aaaaaaaa-0000-4000-8000-000000000001")!
    private static let west = UUID(uuidString: "bbbbbbbb-0000-4000-8000-000000000001")!

    private static func password(_ path: String) throws -> String {
        let file = URL(fileURLWithPath: path)
        let directory = file.deletingLastPathComponent()
        guard path.hasPrefix("/"), file.lastPathComponent == "worker-password",
              directory.lastPathComponent.hasPrefix("sauna-integration-db-") else {
            throw LocalDatabaseError.invalidConfiguration
        }
        let parent = unsafe open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw LocalDatabaseError.invalidConfiguration }
        defer { _ = close(parent) }
        var info = stat()
        guard unsafe fstat(parent, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700 else {
            throw LocalDatabaseError.invalidConfiguration
        }
        let fd = unsafe openat(parent, "worker-password", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw LocalDatabaseError.invalidConfiguration }
        defer { _ = close(fd) }
        guard unsafe fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o7777 == 0o600, info.st_size == 48,
              let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 49),
              bytes.count == 48, bytes.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                   (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { throw LocalDatabaseError.invalidConfiguration }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func client(path: String) throws -> PostgresClient {
        var config = PostgresClient.Configuration(
            host: "127.0.0.1", port: 55433, username: "sauna_checkout_east",
            password: try password(path), database: "sauna_confirmation_worker_test", tls: .disable)
        config.options.connectTimeout = .seconds(2)
        config.options.maximumConnections = 1
        let logger = Logger(label: "ConfirmationFixture") { _ in SwiftLogNoOpLogHandler() }
        return PostgresClient(configuration: config, backgroundLogger: logger)
    }

    private static func denied(_ query: PostgresQuery, on connection: PostgresConnection,
                               state: String = "42501") async throws {
        do {
            _ = try await CheckoutTransaction.query(query, on: connection)
        } catch let error as PSQLError where error.serverInfo?[.sqlState] == state {
            return
        }
        throw LocalDatabaseError.unavailable
    }

    private static func verifyAccess(_ connection: PostgresConnection, run: String) async throws {
        let rows = try await CheckoutTransaction.query("""
            SELECT 1 WHERE current_database()='sauna_confirmation_worker_test'
                AND current_user='sauna_checkout_east' AND session_user=current_user
                AND current_setting('sauna.disposable_confirmation',true)='on'
                AND current_setting('sauna.confirmation_run',true)=\(run)
                AND current_setting('server_version_num')::integer / 10000=18
                AND current_setting('transaction_isolation')='read committed'
                AND inet_client_addr() IS NOT NULL AND inet_server_port()=5432
                AND NOT EXISTS (SELECT FROM pg_class WHERE relnamespace='public'::regnamespace
                     AND relkind IN ('r','v','m','p','f') AND
                     (has_table_privilege(oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
                      OR has_any_column_privilege(oid,'SELECT,INSERT,UPDATE,REFERENCES')))
            """, on: connection)
        guard rows.count == 1 else { throw LocalDatabaseError.invalidConfiguration }
        try await denied("SELECT reservation_id FROM public.checkout_attempts LIMIT 1", on: connection)
        try await denied("UPDATE public.reservations SET status='confirmed' WHERE false", on: connection)
        try await denied("SET ROLE sauna_confirmation_owner", on: connection)
        try await denied("SET ROLE sauna_app", on: connection)
        try await denied(InventoryQueries.confirmationCandidates(
            facilityID: west, afterReservation: nil, afterEvent: nil, pageSize: 1), on: connection)
        try await denied(InventoryQueries.confirmationCandidates(
            facilityID: east, afterReservation: nil, afterEvent: "evt_a1", pageSize: 1), on: connection, state: "22023")
        try await denied(InventoryQueries.confirmationCandidates(
            facilityID: east, afterReservation: nil, afterEvent: nil, pageSize: 51), on: connection, state: "22023")
        let page = try await CheckoutTransaction.query(InventoryQueries.confirmationCandidates(
            facilityID: east, afterReservation: nil, afterEvent: nil, pageSize: 1), on: connection)
        guard page.count == 1 else { throw LocalDatabaseError.unavailable }
    }

    private static func verifyPages(_ client: PostgresClient) async throws {
        let store = CheckoutConfirmationStore(client: client, facilityID: east)
        let first = try await store.candidates()
        guard first.count == 50, let start = first.first, let last = first.last,
              start.eventID == "evt_a1", last.eventID == "evt_a1_a47",
              Set(first.map(\.eventID)).count == 50,
              first.allSatisfy({ $0.facilityID == east && $0.reservationID == start.reservationID &&
                  $0.sessionID == "cs_test_a1" && $0.paymentID == "pi_a1" && $0.currency == "JPY" &&
                  $0.totalMinor == 100 && $0.createdMicroseconds - $0.paidMicroseconds == 500_000 }) else {
            throw LocalDatabaseError.unavailable
        }
        let cursor = CheckoutConfirmationStore.Cursor(last)
        let westStore = CheckoutConfirmationStore(client: client, facilityID: west)
        do {
            _ = try await westStore.candidates(after: cursor)
            throw LocalDatabaseError.unavailable
        } catch InventoryError.invalidInput {}
        do {
            _ = try await westStore.candidates()
            throw LocalDatabaseError.invalidConfiguration
        } catch InventoryError.unavailable {}
        let second = try await store.candidates(after: cursor)
        guard second.count == 50, second[0].eventID == "evt_a1_a49", second[1].eventID == "evt_a2",
              second[0].reservationID == last.reservationID, let next = second.last else {
            throw LocalDatabaseError.unavailable
        }
        let third = try await store.candidates(after: .init(next))
        guard let end = third.last, try await store.candidates(after: .init(end)).isEmpty else {
            throw LocalDatabaseError.unavailable
        }
        // A future payment fixture can age into the result during a cold build.
        // Only the fixed 2020 bookings have a time-independent count.
        let bookings = (second + third).filter { $0.reservationID.uuidString.hasPrefix("20000000-") }
        guard bookings.count == 66 else { throw LocalDatabaseError.unavailable }
        for n in 1...33 {
            let suffix = "-0000-4000-8000-" + ("000000000000" + String(n)).suffix(12)
            for offset in 0...1 {
                let candidate = bookings[2 * (n - 1) + offset]
                guard candidate.facilityID == east, candidate.reservationID.uuidString == "20000000" + suffix,
                      candidate.holdID.uuidString == "30000000" + suffix, candidate.quoteID.uuidString == "40000000" + suffix,
                      candidate.createKey.uuidString == "50000000" + suffix, candidate.currency == "JPY", candidate.totalMinor == 1000,
                      candidate.sessionID == "cs_test_effect_\(n)", candidate.paymentID == "pi_effect_\(n)",
                      candidate.eventID == (offset == 0 ? "evt_again_\(n)" : "evt_effect_\(n)"),
                      candidate.eventType == (offset == 0 ? "checkout.session.async_payment_succeeded" : "checkout.session.completed"),
                      candidate.createdMicroseconds == 1_577_836_800_123_456, candidate.expiresMicroseconds == 1_577_837_700_000_000,
                      candidate.paidMicroseconds == 1_577_836_800_000_000 + (n == 2 ? 1 : 0) else {
                    throw LocalDatabaseError.unavailable
                }
            }
        }
    }

    @Test func dedicatedLoginChecksCandidatesAndAppliesVerifiedPayments() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["SAUNA_CONFIRMATION_TEST_PASSWORD_FILE"], env["PGPASSWORD_FILE"] == nil,
              let run = env["SAUNA_CONFIRMATION_TEST_RUN"], UUID(uuidString: run)?.uuidString.lowercased() == run else {
            throw LocalDatabaseError.invalidConfiguration
        }
        do {
            let client = try Self.client(path: path)
            let peer = try Self.client(path: path)
            try await withThrowingTaskGroup(of: Bool.self) { tasks in
                tasks.addTask { await client.run(); return false }
                tasks.addTask { await peer.run(); return false }
                tasks.addTask {
                    try await client.withConnection { connection in try await Self.verifyAccess(connection, run: run) }
                    try await peer.withConnection { connection in try await Self.verifyAccess(connection, run: run) }
                    try await Self.verifyPages(client)
                    try await ConfirmationScenarios(client: client, peer: peer, east: Self.east, west: Self.west, run: run).verify()
                    return true
                }
                tasks.addTask {
                    try await Task.sleep(for: .seconds(30))
                    throw LocalDatabaseError.unavailable
                }
                defer { tasks.cancelAll() }
                guard try await tasks.next() == true else { throw LocalDatabaseError.unavailable }
            }
            try Task.checkCancellation()
            try FileHandle.standardOutput.write(contentsOf: Data("confirmation-worker-verified \(run)\n".utf8))
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw LocalDatabaseError.unavailable
        }
    }
}
