import PostgresNIO
import Foundation
import Testing
@testable import SaunaAPIDatabase

struct DatabaseTests {
    @Test func missingCredentialPathIsRejected() {
        #expect(throws: LocalDatabaseError.invalidConfiguration) { try LocalDatabaseConfiguration(environment: [:]) }
    }

    private func withFixture<Value>(_ body: ([String: String], URL) throws -> Value) throws -> Value {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("synthetic-fixture")
        try #require(FileManager.default.createFile(atPath: file.path, contents: Data("noncredential-test-fixture".utf8), attributes: [.posixPermissions: 0o600]))
        let env = ["PGPASSWORD_FILE": file.path]
        _ = try LocalDatabaseConfiguration(environment: env)
        return try body(env, file)
    }

    @Test(arguments: ["example.com", "0.0.0.0", "localhost", "127.0.0.1.example.com"])
    func remoteOrAmbiguousHostIsRejected(host: String) throws {
        try withFixture { env, _ in
            var invalid = env
            invalid["PGHOST"] = host
            #expect(throws: LocalDatabaseError.invalidConfiguration) { try LocalDatabaseConfiguration(environment: invalid) }
        }
    }

    @Test(arguments: ["postgres", "production", "sauna_atlas_dev", "sauna_local;DROP DATABASE other"])
    func unexpectedDatabaseIsRejected(database: String) throws {
        try withFixture { env, _ in
            var invalid = env
            invalid["PGDATABASE"] = database
            #expect(throws: LocalDatabaseError.invalidConfiguration) { try LocalDatabaseConfiguration(environment: invalid) }
        }
    }

    @Test func assertionRoleIsOptInAndRejectsSharedOrUnprotectedFilesBeforeConnecting() throws {
        try withFixture { env, appFile in
            let directory = appFile.deletingLastPathComponent()
            let path = directory.appendingPathComponent("assertion-password")
            let manager = FileManager.default
            let appValue = Data(repeating: 65, count: 48)
            let separate = Data(repeating: 66, count: 48)
            try appValue.write(to: appFile)
            let database = try LocalDatabaseConfiguration(environment: env)
            let client = database.makeClient()
            let missing = try database.makeAssertionClient(for: client, passwordFile: nil, runID: nil) == nil
            #expect(missing)
            func reject(_ file: String?, _ runID: String? = nil, environment: [String: String]? = nil) throws {
                let config = try environment.map { try LocalDatabaseConfiguration(environment: $0) } ?? database
                do {
                    _ = try config.makeAssertionClient(for: client, passwordFile: file, runID: runID)
                    Issue.record("Unsafe assertion configuration accepted")
                } catch LocalDatabaseError.invalidConfiguration {}
            }
            try reject(nil, UUID().uuidString.lowercased())
            try reject("")
            try reject("assertion-password")
            try reject(appFile.path)
            try reject(path.path)
            let target = directory.appendingPathComponent("separate-synthetic-fixture")
            try separate.write(to: target)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            try manager.createSymbolicLink(at: path, withDestinationURL: target)
            try reject(path.path)
            try manager.removeItem(at: path)
            try manager.linkItem(at: appFile, to: path)
            try reject(path.path)
            try manager.removeItem(at: path)
            for bytes in [appValue, Data(separate.dropLast()), separate + Data([10]), Data(repeating: 0, count: 48)] {
                try bytes.write(to: path)
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
                try reject(path.path)
            }
            try separate.write(to: path)
            try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path.path)
            try reject(path.path)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
            let linked = directory.appendingPathComponent("other-link")
            try manager.linkItem(at: path, to: linked)
            try reject(path.path)
            try manager.removeItem(at: linked)
            try manager.setAttributes([.posixPermissions: 0o750], ofItemAtPath: directory.path)
            try reject(path.path)
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try reject(directory.path + "/./assertion-password")
            try reject(directory.path + "/../" + directory.lastPathComponent + "/assertion-password")
            do {
                _ = try LocalDatabaseConfiguration(environment: ["PGPASSWORD_FILE": path.path])
                Issue.record("Accepted the verification file as an application password")
            } catch LocalDatabaseError.invalidConfiguration {}
            try reject(path.path, "not-a-run")
            let replay = directory.appendingPathComponent("sauna-integration-db-" + UUID().uuidString)
            try manager.createDirectory(at: replay, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let temporary = replay.appendingPathComponent("assertion-password")
            try separate.write(to: temporary)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            let runID = UUID().uuidString.lowercased()
            try reject(temporary.path)
            let reserved = directory.appendingPathComponent("SAUNA-INTEGRATION-DB-" + UUID().uuidString)
            try manager.createDirectory(at: reserved, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let reservedFile = reserved.appendingPathComponent("assertion-password")
            try separate.write(to: reservedFile)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: reservedFile.path)
            try reject(reservedFile.path)
            let upper = directory.appendingPathComponent("synthetic-upper")
            try manager.createDirectory(at: upper, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let upperFile = upper.appendingPathComponent("ASSERTION-PASSWORD")
            try separate.write(to: upperFile)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: upperFile.path)
            do {
                _ = try LocalDatabaseConfiguration(environment: ["PGPASSWORD_FILE": upperFile.path])
                Issue.record("Accepted the reserved verification file name in upper case")
            } catch LocalDatabaseError.invalidConfiguration {}
            var changed = env
            changed["PGDATABASE"] = "sauna_atlas_replay"
            changed["PGPORT"] = "55433"
            try reject(temporary.path, environment: changed)
            try reject(temporary.path, "not-a-run", environment: changed)
            try reject(temporary.path, runID.uppercased() + " ", environment: changed)
            try reject(nil, runID, environment: changed)
            try reject(path.path, runID, environment: changed)
            let fixture = try LocalDatabaseConfiguration(environment: changed)
            let configured = try fixture.makeAssertionClient(for: fixture.makeClient(),
                passwordFile: temporary.path, runID: runID) != nil
            #expect(configured)
            changed["PGDATABASE"] = "sauna_employment_worker_test"
            try reject(temporary.path, runID, environment: changed)
            var wrongPort = env
            wrongPort["PGPORT"] = "55433"
            try reject(path.path, environment: wrongPort)
            guard let assertions = try database.makeAssertionClient(for: client, passwordFile: path.path, runID: nil)
            else { throw LocalDatabaseError.invalidConfiguration }
            let redacted = String(describing: assertions) == "PasskeyAssertionClient(<redacted>)"
                && String(reflecting: assertions) == "PasskeyAssertionClient(<redacted>)"
            #expect(redacted)
        }
    }

    @Test func historyConnectionIsOptInAndAcceptsOnlyTheDisposableDatabaseWithItsOwnFile() throws {
        try withFixture { env, appFile in
            let manager = FileManager.default
            try Data(repeating: 65, count: 48).write(to: appFile)
            let run = UUID().uuidString.lowercased(), facility = UUID().uuidString
            let directory = appFile.deletingLastPathComponent().appendingPathComponent("sauna-integration-db-" + run)
            try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
            let file = directory.appendingPathComponent("cancellation-password")
            func write(_ byte: UInt8, mode: Int = 0o600) throws {
                try Data(repeating: byte, count: 48).write(to: file)
                try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
            }
            try write(66)
            var base = env
            base["PGDATABASE"] = "sauna_cancellation_worker_test"
            base["PGPORT"] = "55433"
            let valid = base.merging(["SAUNA_HISTORY_PASSWORD_FILE": file.path, "SAUNA_HISTORY_FACILITY_ID": facility,
                                      "SAUNA_HISTORY_RUN_ID": run]) { $1 }
            func make(_ values: [String: String]) throws -> CustomerHistoryClient? {
                let config = try LocalDatabaseConfiguration(environment: values)
                return try config.makeHistoryClient(for: config.makeClient(), environment: values)
            }
            let absent = try make(base) == nil
            #expect(absent)
            #expect(!CustomerHistoryClient.isRequested(base))
            let client = try #require(try make(valid))
            let redacted = [String(describing: client), String(reflecting: client)]
                .allSatisfy { $0 == "CustomerHistoryClient(<redacted>)" }
            #expect(redacted)
            #expect(client.connection.serves(UUID(uuidString: facility)!))
            func reject(_ changes: [String: String?]) throws {
                var values = valid
                for (key, value) in changes { values[key] = value }
                #expect(CustomerHistoryClient.isRequested(values))
                #expect(throws: LocalDatabaseError.invalidConfiguration) { _ = try make(values) }
            }
            for key in ["SAUNA_HISTORY_PASSWORD_FILE", "SAUNA_HISTORY_FACILITY_ID", "SAUNA_HISTORY_RUN_ID"] {
                try reject([key: nil])
                try reject([key: ""])
            }
            // Persistent and unrelated disposable databases have no history functions.
            for (database, port) in [("sauna_local", "55432"), ("sauna_local", "55433"), ("sauna_atlas_replay", "55433"),
                                     ("sauna_employment_worker_test", "55433"), ("sauna_cancellation_worker_test", "55432")] {
                try reject(["PGDATABASE": database, "PGPORT": port])
            }
            try reject(["PGHOST": "::1"])
            try reject(["SAUNA_HISTORY_FACILITY_ID": "not-a-facility"])
            for invalid in [run.uppercased(), run + " ", "not-a-run"] { try reject(["SAUNA_HISTORY_RUN_ID": invalid]) }
            try reject(["SAUNA_HISTORY_PASSWORD_FILE": "cancellation-password"])
            try reject(["SAUNA_HISTORY_PASSWORD_FILE": appFile.path])
            try reject(["SAUNA_HISTORY_PASSWORD_FILE": directory.path + "/./cancellation-password"])
            // The dedicated file cannot double as the ordinary login's file.
            try reject(["PGPASSWORD_FILE": file.path])
            try write(66, mode: 0o644)
            try reject([:])
            try write(65)
            try reject([:])
        }
    }

    @Test func adminRoleIsRejected() throws {
        try withFixture { env, _ in
            var invalid = env
            invalid["PGUSER"] = "sauna_admin"
            #expect(throws: LocalDatabaseError.invalidConfiguration) { try LocalDatabaseConfiguration(environment: invalid) }
        }
    }

    @Test(arguments: ["0", "65536", "-1", "+1", " 5432", "１２３", "5432\n"])
    func invalidPortIsRejected(port: String) throws {
        try withFixture { env, _ in
            var invalid = env
            invalid["PGPORT"] = port
            #expect(throws: LocalDatabaseError.invalidConfiguration) { try LocalDatabaseConfiguration(environment: invalid) }
        }
    }

    @Test func publicAndSymlinkedFileAreRejected() throws {
        try withFixture { env, file in
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            #expect(throws: LocalDatabaseError.invalidConfiguration) { try LocalDatabaseConfiguration(environment: env) }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let link = file.deletingLastPathComponent().appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            #expect(throws: LocalDatabaseError.invalidConfiguration) { try LocalDatabaseConfiguration(environment: ["PGPASSWORD_FILE": link.path]) }
        }
    }

    @Test func invalidTimeoutIsRejectedBeforeConnecting() async throws {
        let config = try withFixture { env, _ in try LocalDatabaseConfiguration(environment: env) }
        for timeout: Duration in [.zero, .seconds(-1), .seconds(31)] {
            do {
                let _: Int = try await LocalDatabase.withClient(configuration: config, timeout: timeout) { _ in 1 }
                Issue.record("Expected invalid timeout rejection")
            } catch {
                #expect(error as? LocalDatabaseError == .invalidConfiguration)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires explicitly configured local PostgreSQL password file"))
    func actualLocalPostgres18PoolAndCancellation() async throws {
        let config = try LocalDatabaseConfiguration(environment: ProcessInfo.processInfo.environment)
        #expect(String(describing: config) == "LocalDatabaseConfiguration(<redacted>)")
        #expect(String(reflecting: config) == "LocalDatabaseConfiguration(<redacted>)")
        try await LocalDatabase.verify(configuration: config)
        let started = ContinuousClock.now
        do {
            let _: Int = try await LocalDatabase.withClient(configuration: config, timeout: .milliseconds(100)) { client in
                let rows = try await client.query("SELECT pg_sleep(2)")
                for try await _ in rows { }
                return 1
            }
            Issue.record("Expected bounded query timeout")
        } catch {
            #expect(error as? LocalDatabaseError == .unavailable)
        }
        #expect(started.duration(to: .now) < .seconds(1))
        // A subsequent fresh pool must still connect after the previous cancelled pool.
        try await LocalDatabase.verify(configuration: config)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires explicitly configured local PostgreSQL password file"))
    func disconnectedOwnBackendIsRedactedAndFreshPoolRecovers() async throws {
        let config = try LocalDatabaseConfiguration(environment: ProcessInfo.processInfo.environment)
        do {
            let _: Int = try await LocalDatabase.withClient(configuration: config) { client in
                // Only this test's own backend; never select or terminate another session.
                let rows = try await client.query("SELECT pg_terminate_backend(pg_backend_pid())")
                for try await _ in rows { }
                return 1
            }
            Issue.record("Expected own backend disconnect")
        } catch {
            #expect(error as? LocalDatabaseError == .unavailable)
        }
        try await LocalDatabase.verify(configuration: config)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires explicitly configured local credential file"))
    func parentCancellationStaysCancellationAndPoolCloses() async throws {
        let config = try LocalDatabaseConfiguration(environment: ProcessInfo.processInfo.environment)
        let task = Task {
            try await LocalDatabase.withClient(configuration: config) { client in
                let rows = try await client.query("SELECT pg_sleep(2)")
                for try await _ in rows { }
                return 1
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        let cancelled = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected parent cancellation")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(cancelled.duration(to: .now) < .seconds(1))
        try await LocalDatabase.verify(configuration: config)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires explicitly configured local credential file"))
    func refusedConnectionIsBoundedAndRedacted() async throws {
        var env = ProcessInfo.processInfo.environment
        env["PGPORT"] = "1"
        let config = try LocalDatabaseConfiguration(environment: env)
        let started = ContinuousClock.now
        do {
            let _: Int = try await LocalDatabase.withClient(configuration: config, timeout: .milliseconds(200)) { client in
                let rows = try await client.query("SELECT 1")
                for try await value in rows.decode(Int.self) { return value }
                return 0
            }
            Issue.record("Expected connection failure")
        } catch {
            #expect(error as? LocalDatabaseError == .unavailable)
            #expect(String(describing: error) == "Local database is unavailable.")
        }
        #expect(started.duration(to: .now) < .seconds(1))
    }
}
