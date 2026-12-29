import HTTPTypes
import Foundation
import Hummingbird
import HummingbirdTesting
import PostgresNIO
import SaunaAPIDatabase
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Testing

private enum SmokeError: Error, Equatable {
    case missingExecutable
    case delayedProbeFailed(ProbeMetadata)
    case readinessTimedOut
    case childReadinessFailed(probe: ProbeMetadata, listener: Bool?, threadCount: Int?, expectedExecutable: Bool?)
    case childExitedBeforeReadiness(status: Int32)
    case shutdownTimedOut
}

private enum ProbeMetadata: Equatable {
    case notAttempted
    case httpStatus(Int)
    case cannotConnectToHost
    case timedOut
    case connectionLost
    case otherTransport
    case invalidResponse
}

private func safeProbeMetadata(_ error: any Error) -> ProbeMetadata {
    guard let error = error as? URLError else { return .otherTransport }
    switch error.code {
    case .cannotConnectToHost: return .cannotConnectToHost
    case .timedOut: return .timedOut
    case .networkConnectionLost: return .connectionLost
    default: return .otherTransport
    }
}

private func listenerMetadata(port: Int) -> Bool? {
    #if os(Linux)
    guard let table = try? String(contentsOfFile: "/proc/net/tcp", encoding: .utf8) else { return nil }
    let target = String(port, radix: 16).uppercased()
    return table.split(separator: "\n").dropFirst().contains { line in
        let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        return fields.count > 3 && String(fields[1].split(separator: ":").last ?? "") == target && fields[3] == "0A"
    }
    #else
    return nil
    #endif
}

private func threadMetadata(process: Process) -> Int? {
    #if os(Linux)
    guard let status = try? String(contentsOfFile: "/proc/\(process.processIdentifier)/status", encoding: .utf8),
          let line = status.split(separator: "\n").first(where: { $0.hasPrefix("Threads:") }),
          let value = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).last
    else { return nil }
    return Int(value)
    #else
    return nil
    #endif
}

private func executableMetadata(process: Process) -> Bool? {
    #if os(Linux)
    guard let actual = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(process.processIdentifier)/exe"),
          let expected = process.executableURL else { return nil }
    return URL(fileURLWithPath: actual).resolvingSymlinksInPath() == expected.resolvingSymlinksInPath()
    #else
    return nil
    #endif
}

func makeProbeSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    // Fractional request seconds truncate to an approximately 1ms timer in Swift 6.4.2 FoundationNetworking.
    configuration.timeoutIntervalForRequest = 1
    configuration.timeoutIntervalForResource = 1
    return URLSession(configuration: configuration)
}

enum SmokeChildState {
    case running
    case exited(status: Int32)
}

func waitForReadiness(
    timeout: Duration = .seconds(15),
    childState: () -> SmokeChildState,
    probe: () async throws -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    // Retry counts couple cold-start tolerance to probe speed instead of elapsed time.
    while true {
        try Task.checkCancellation()
        if case .exited(let status) = childState() {
            throw SmokeError.childExitedBeforeReadiness(status: status)
        }
        guard clock.now < deadline else { throw SmokeError.readinessTimedOut }
        let ready = try await probe()
        try Task.checkCancellation()
        guard clock.now < deadline else { throw SmokeError.readinessTimedOut }
        if ready { return }
        try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(30))))
    }
}

func executableURL() throws -> URL {
    // Swift Testing may run through a toolchain-hosted runner, so argv[0] need
    // not live in the package's build directory. The fixture bundle does,
    // including with --scratch-path and on Linux.
    var directory = Bundle.module.bundleURL
    for _ in 0..<5 {
        let candidate = directory.appendingPathComponent("SaunaAPI")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        directory.deleteLastPathComponent()
    }
    throw SmokeError.missingExecutable
}

func waitForExit(_ process: Process) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(5))
    while process.isRunning {
        guard clock.now < deadline else { throw SmokeError.shutdownTimedOut }
        try await Task.sleep(for: .milliseconds(20))
    }
}

extension WorkspaceEmploymentSchedulerTests {
    @Test(arguments: [
        ["SAUNA_LOCAL_EMPLOYMENT_RECHECK": "synthetic-ineligible", "PGDATABASE": "sauna_employment_worker_test"],
        ["SAUNA_LOCAL_EMPLOYMENT_RECHECK": "synthetic-ineligible", "SAUNA_LOCAL_AUTH": "1", "PGDATABASE": "sauna_local"],
        ["SAUNA_LOCAL_EMPLOYMENT_RECHECK": "synthetic-ineligible", "SAUNA_LOCAL_AUTH": "1", "PGDATABASE": "sauna_atlas_replay"],
        ["SAUNA_LOCAL_EMPLOYMENT_RECHECK": "synthetic-ineligible", "SAUNA_LOCAL_AUTH": "1", "PGDATABASE": "sauna_employment_worker_test", "BIND_HOST": "0.0.0.0"],
        ["SAUNA_LOCAL_EMPLOYMENT_RECHECK": "synthetic-ineligible", "SAUNA_LOCAL_AUTH": "1", "PGDATABASE": "sauna_employment_worker_test", "PGHOST": "192.0.2.1"],
        ["SAUNA_LOCAL_EMPLOYMENT_RECHECK": "unknown-mode", "SAUNA_LOCAL_AUTH": "1", "PGDATABASE": "sauna_employment_worker_test"],
        ["SAUNA_HISTORY_FACILITY_ID": "02000000-0000-4000-8000-000000000001"],
        ["SAUNA_HISTORY_FACILITY_ID": "02000000-0000-4000-8000-000000000001", "SAUNA_LOCAL_AUTH": "1",
         "PGDATABASE": "sauna_cancellation_worker_test", "PGPORT": "55433"],
        ["SAUNA_HISTORY_FACILITY_ID": "02000000-0000-4000-8000-000000000001", "SAUNA_LOCAL_AUTH": "1",
         "SAUNA_LOCAL_EXPIRY_FACILITY_ID": "02000000-0000-4000-8000-000000000001",
         "PGDATABASE": "sauna_cancellation_worker_test", "PGPORT": "55433"],
        // Accepting cancellations needs the complete history connection.
        ["SAUNA_LOCAL_CANCELLATION": "1"],
        ["SAUNA_LOCAL_CANCELLATION": "1", "SAUNA_LOCAL_AUTH": "1", "PGDATABASE": "sauna_atlas_replay", "PGPORT": "55433"],
    ])
    func unsafeLocalWorkerOrHistoryConfigurationExits(environment: [String: String]) async throws {
        let process = Process()
        process.executableURL = try executableURL()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let passwordFile = directory.appendingPathComponent("synthetic")
        try Data("not-a-real-database-password".utf8).write(to: passwordFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: passwordFile.path)
        var childEnvironment = environment
        // A valid local file ensures an earlier failure cannot be mistaken for
        // rejection of a nonisolated database or unsupported worker mode.
        childEnvironment["PGPASSWORD_FILE"] = passwordFile.path
        childEnvironment["PORT"] = String(Int.random(in: 49152...65535))
        process.environment = childEnvironment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }
        try await waitForExit(process)
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus != 0)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGDATABASE"] == "sauna_employment_worker_test", "Requires isolated PostgreSQL fixture database"))
    func executableStartsSyntheticEmploymentWorkerAndExitsWithSIGTERM() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PGHOST"] == "127.0.0.1", env["PGPORT"] == "55433", env["PGUSER"] == "sauna_app" else {
            throw LocalDatabaseError.invalidConfiguration
        }
        let configuration = try LocalDatabaseConfiguration(environment: env)
        try await LocalDatabase.withClient(configuration: configuration, timeout: .seconds(30)) { pool in
            // The worker needs memberships only. The restricted role cannot
            // clean up Passkeys or audit rows. The owned VM is discarded.
            let facilities = [UUID(), UUID()]
            let user = UUID()
            let enrolled = try await pool.query("""
                WITH member AS (
                    INSERT INTO public.users(id)
                    SELECT \(user)::uuid
                    WHERE current_database()='sauna_employment_worker_test'
                      AND current_user='sauna_app' AND session_user='sauna_app'
                      AND current_setting('sauna.disposable_integration',true)='on'
                      AND NOT has_table_privilege('public.passkey_credentials','DELETE')
                      AND NOT has_table_privilege('public.webauthn_challenges','DELETE')
                      AND NOT has_any_column_privilege('public.workspace_employment_revocation_audit','SELECT')
                      AND NOT has_table_privilege('public.workspace_employment_revocation_audit','DELETE')
                    RETURNING id
                ), sites AS (
                    INSERT INTO public.facilities(id,name,time_zone)
                    SELECT unnest(\(facilities)::uuid[]),'Synthetic worker fixture','Asia/Tokyo' FROM member
                    RETURNING id
                )
                INSERT INTO public.facility_memberships(facility_id,user_id,role)
                SELECT sites.id,member.id,'manager' FROM sites CROSS JOIN member
                RETURNING 1
                """).collect()
            try #require(enrolled.count == 2)
            _ = try await pool.query("""
                INSERT INTO public.workspace_employment_rechecks
                    (facility_id, user_id, directory_user_id, customer_id, group_id, next_check_at)
                VALUES
                    (\(facilities[0]), \(user), 'fixture-sauna-employment-user', 'fixture-sauna-employment-tenant', 'fixture-sauna-employment-group', now()),
                    (\(facilities[1]), \(user), 'ordinary-directory-id', 'ordinary-tenant-id', 'ordinary-group-id', now() - interval '1 hour')
                """).collect()

            let process = Process()
            process.executableURL = try executableURL()
            let port = Int.random(in: 49152...65535)
            var environment = env.filter { ["PGPASSWORD_FILE", "PGHOST", "PGPORT", "PGUSER"].contains($0.key) }
            environment["PORT"] = String(port)
            environment["BIND_HOST"] = "127.0.0.1"
            environment["PGDATABASE"] = "sauna_employment_worker_test"
            environment["SAUNA_LOCAL_AUTH"] = "1"
            environment["SAUNA_LOCAL_EMPLOYMENT_RECHECK"] = "synthetic-ineligible"
            process.environment = environment
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            defer {
                if process.isRunning {
                    _ = kill(process.processIdentifier, SIGKILL)
                    process.waitUntilExit()
                }
            }

            let session = makeProbeSession()
            defer { session.invalidateAndCancel() }
            let health = try #require(URL(string: "http://127.0.0.1:\(port)/health"))
            try await waitForReadiness(
                childState: {
                    if process.isRunning { return .running }
                    return .exited(status: process.terminationStatus)
                },
                probe: {
                    let rows = try await pool.query("""
                        SELECT status FROM public.facility_memberships
                        WHERE facility_id=\(facilities[0]) AND user_id=\(user)
                        """)
                    var revoked = false
                    for try await status in rows.decode(String.self) { revoked = status == "revoked" }
                    guard revoked else { return false }
                    guard let (_, response) = try? await session.data(from: health) else { return false }
                    return (response as? HTTPURLResponse)?.statusCode == 200
                }
            )
            let ordinary = try await pool.query("""
                SELECT m.status, e.claim_token IS NULL FROM public.facility_memberships m
                JOIN public.workspace_employment_rechecks e USING (facility_id, user_id)
                WHERE m.facility_id=\(facilities[1]) AND m.user_id=\(user)
                """)
            var observedOrdinary = false
            for try await (status, unclaimed) in ordinary.decode((String, Bool).self) {
                observedOrdinary = true
                #expect(status == "active")
                #expect(unclaimed)
            }
            #expect(observedOrdinary)
            process.terminate()
            try await waitForExit(process)
            #expect(process.terminationReason == .exit)
            #expect(process.terminationStatus == 0)
        }
    }
}

@Suite(.serialized)
struct ProcessSmokeTests {
    @Test func executableServesHTTPAndExitsCleanlyOnSIGTERM() async throws {
        let process = Process()
        process.executableURL = try executableURL()
        let port = Int.random(in: 49152...65535)
        process.environment = ["PORT": String(port)]  // Exercise the executable's loopback default.
        // Unread pipes can block the child; raw startup output is not safe diagnostic metadata.
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning {
                // Failure cleanup affects only this test's owned child process.
                _ = kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }

        let session = makeProbeSession()
        defer { session.invalidateAndCancel() }
        let base = "http://127.0.0.1:\(port)"
        var lastProbe = ProbeMetadata.notAttempted
        do {
            try await waitForReadiness(
                childState: {
                    if process.isRunning { return .running }
                    return .exited(status: process.terminationStatus)
                },
                probe: {
                    guard let url = URL(string: base + "/health") else { return false }
                    do {
                        let (_, response) = try await session.data(from: url)
                        guard let status = (response as? HTTPURLResponse)?.statusCode, (100...599).contains(status) else {
                            lastProbe = .invalidResponse
                            return false
                        }
                        lastProbe = .httpStatus(status)
                        return status == 200
                    } catch {
                        try Task.checkCancellation()
                        lastProbe = safeProbeMetadata(error)
                        return false
                    }
                }
            )
        } catch SmokeError.readinessTimedOut {
            // Framework error descriptions and child output can contain request/environment values.
            throw SmokeError.childReadinessFailed(
                probe: lastProbe, listener: listenerMetadata(port: port), threadCount: threadMetadata(process: process),
                expectedExecutable: executableMetadata(process: process)
            )
        }
        let url = try #require(URL(string: base + "/version"))
        let (body, response) = try await session.data(from: url)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let version = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
        let fixture = try #require(Bundle.module.url(forResource: "version", withExtension: "json", subdirectory: "Fixtures"))
        let expected = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? [String: String])
        #expect(version == expected)

        process.terminate()  // SIGTERM, handled by Hummingbird's ServiceLifecycle.
        try await waitForExit(process)
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 0)
    }

    @Test func invalidEnvironmentExitsWithoutEchoingItsValue() async throws {
        let process = Process()
        process.executableURL = try executableURL()
        let marker = "synthetic-private-port-marker"
        process.environment = ["PORT": marker]
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        try process.run()
        defer {
            if process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }
        try await waitForExit(process)
        #expect(process.terminationStatus != 0)
        let message = output.fileHandleForReading.readDataToEndOfFile() + error.fileHandleForReading.readDataToEndOfFile()
        #expect(!String(decoding: message, as: UTF8.self).contains(marker))
    }

    @Test func probeRetrievesAResponseAfterServerProcessingDelay() async throws {
        let router = Router()
        router.get("/delayed-probe") { _, _ -> String in
            try await Task.sleep(for: .milliseconds(50))
            return "ready"
        }
        let application = Application(router: router)
        try await application.test(.live) { client in
            let port = try #require(client.port)
            let session = makeProbeSession()
            defer { session.invalidateAndCancel() }
            let url = try #require(URL(string: "http://localhost:\(port)/delayed-probe"))
            do {
                let (body, response) = try await session.data(from: url)
                #expect((response as? HTTPURLResponse)?.statusCode == 200)
                #expect(body == Data("ready".utf8))
            } catch {
                try Task.checkCancellation()
                throw SmokeError.delayedProbeFailed(safeProbeMetadata(error))
            }
        }
    }

    @Test func readinessDiagnosticsDiscardUntrustedErrorDetails() {
        let marker = "synthetic-private-transport-marker"
        let cases: [(URLError.Code, ProbeMetadata)] = [
            (.cannotConnectToHost, .cannotConnectToHost), (.timedOut, .timedOut),
            (.networkConnectionLost, .connectionLost), (.badURL, .otherTransport),
        ]
        for (code, expected) in cases {
            let error = URLError(code, userInfo: [NSLocalizedDescriptionKey: marker, NSURLErrorFailingURLErrorKey: URL(string: "https://example.invalid/synthetic-private-transport-marker")!])
            let safe = safeProbeMetadata(error)
            #expect(safe == expected)
            #expect(!String(describing: safe).contains(marker))
        }
        #expect(safeProbeMetadata(NSError(domain: marker, code: 123, userInfo: [NSLocalizedDescriptionKey: marker])) == .otherTransport)
    }

    @Test func readinessCanArriveAfterColdStartupDelay() async throws {
        let clock = ContinuousClock()
        let readyAt = clock.now.advanced(by: .milliseconds(3300))
        try await waitForReadiness(childState: { .running }, probe: { clock.now >= readyAt })
        #expect(clock.now >= readyAt)
    }

    @Test func unavailableChildReachesBoundedReadinessFailure() async throws {
        let clock = ContinuousClock()
        let startedAt = clock.now
        await #expect(throws: SmokeError.readinessTimedOut) {
            try await waitForReadiness(timeout: .milliseconds(100), childState: { .running }, probe: { false })
        }
        #expect(startedAt.duration(to: clock.now) < .seconds(2))
    }

    @Test func earlyExitPreservesOnlyExitStatusMetadata() async throws {
        await #expect(throws: SmokeError.childExitedBeforeReadiness(status: 23)) {
            try await waitForReadiness(childState: { .exited(status: 23) }, probe: { false })
        }
    }

    @Test func cancelledReadinessIsNotReportedAsStartupFailure() async throws {
        await #expect(throws: CancellationError.self) {
            try await waitForReadiness(childState: { .running }, probe: { throw CancellationError() })
        }
    }

}
