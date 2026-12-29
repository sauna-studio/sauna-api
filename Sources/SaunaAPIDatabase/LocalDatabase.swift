import Foundation
import Logging
package import SaunaAPIIdentity
public import PostgresNIO
#if canImport(Darwin)
import Darwin
#else
// Some Linux builds attribute stat to CDispatch instead of CoreFoundation (Issue243).
import CDispatch
import CoreFoundation
import Glibc
#endif

public enum LocalDatabaseError: Error, Equatable, CustomStringConvertible {
    case invalidConfiguration
    case unavailable
    public var description: String {
        switch self {
        case .invalidConfiguration: "Local database configuration is invalid."
        case .unavailable: "Local database is unavailable."
        }
    }
}

/// A local-only configuration. Cloud/remote TLS and tenant authorization are separate work.
public struct LocalDatabaseConfiguration: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let host: String
    let port: Int
    let database: String
    private let password: String
    public var description: String { "LocalDatabaseConfiguration(<redacted>)" }
    public var debugDescription: String { description }

    public init(environment: [String: String]) throws {
        let host = environment["PGHOST"] ?? "127.0.0.1"
        let portValue = environment["PGPORT"] ?? "55432"
        let database = environment["PGDATABASE"] ?? "sauna_local"
        guard ["127.0.0.1", "::1"].contains(host),
              !portValue.isEmpty, portValue.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let port = Int(portValue), (1...65535).contains(port),
              (environment["PGUSER"] ?? "sauna_app") == "sauna_app",
              ["sauna_local", "sauna_atlas_replay", "sauna_employment_worker_test",
               CustomerHistoryClient.database].contains(database),
              let path = environment["PGPASSWORD_FILE"], path.hasPrefix("/"), !path.contains("\0"),
              !["assertion-password", CustomerHistoryClient.passwordFile, CancellationReleaseClient.passwordFile].contains(
                  URL(fileURLWithPath: path).lastPathComponent.lowercased()) else {
            throw LocalDatabaseError.invalidConfiguration
        }
        do {
            let url = URL(fileURLWithPath: path)
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            guard values.isSymbolicLink != true,
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
                throw LocalDatabaseError.invalidConfiguration
            }
            let value = try String(contentsOf: url, encoding: .utf8)
            let password = value.hasSuffix("\n") ? String(value.dropLast()) : value
            guard !password.isEmpty, !password.contains("\n"), !password.contains("\r"), !password.contains("\0") else {
                throw LocalDatabaseError.invalidConfiguration
            }
            self.host = host
            self.port = port
            self.database = database
            self.password = password
        } catch {
            throw LocalDatabaseError.invalidConfiguration
        }
    }

    public func makeClient() -> PostgresClient { client(timeout: .seconds(2)) }

    func client(timeout: Duration) -> PostgresClient {
        connection(username: "sauna_app", password: password, timeout: timeout)
    }

    package func makeAssertionClient(for application: PostgresClient, passwordFile: String?,
                                     runID: String?) throws -> PasskeyAssertionClient? {
        guard let path = passwordFile else {
            guard runID == nil else { throw LocalDatabaseError.invalidConfiguration }
            return nil
        }
        guard path.hasPrefix("/"), path.hasSuffix("/assertion-password"), !path.contains("\0"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw LocalDatabaseError.invalidConfiguration
        }
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        switch database {
        case "sauna_atlas_replay":
            guard host == "127.0.0.1", port == 55433,
                  directory.lastPathComponent.hasPrefix("sauna-integration-db-"),
                  let runID, UUID(uuidString: runID)?.uuidString.lowercased() == runID else {
                throw LocalDatabaseError.invalidConfiguration
            }
        case "sauna_local":
            guard port == 55432, runID == nil, !directory.lastPathComponent.lowercased().hasPrefix("sauna-integration-db-") else {
                throw LocalDatabaseError.invalidConfiguration
            }
        default: throw LocalDatabaseError.invalidConfiguration
        }
        do {
            let secret = try Self.dedicatedPassword("assertion-password", in: directory)
            guard secret != password else { throw LocalDatabaseError.invalidConfiguration }
            let pool = connection(username: "sauna_assertion", password: secret, timeout: .seconds(2))
            return PasskeyAssertionClient(application: application, pool: pool, database: database, runID: runID ?? "")
        } catch {
            throw LocalDatabaseError.invalidConfiguration
        }
    }

    /// Only the disposable database has the history functions. Installing them in
    /// a persistent database needs separate approval, so no other target is allowed.
    package func makeHistoryClient(for application: PostgresClient,
                                   environment: [String: String]) throws -> CustomerHistoryClient? {
        typealias Setting = CustomerHistoryClient.Setting
        guard CustomerHistoryClient.isRequested(environment) else { return nil }
        guard host == "127.0.0.1", port == 55433, database == CustomerHistoryClient.database,
              let path = environment[Setting.passwordFile.rawValue],
              let facility = environment[Setting.facilityID.rawValue], let runID = environment[Setting.runID.rawValue],
              path.hasPrefix("/"), path.hasSuffix("/" + CustomerHistoryClient.passwordFile), !path.contains("\0"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              let facilityID = UUID(uuidString: facility), facilityID.uuidString == facility.uppercased(),
              UUID(uuidString: runID)?.uuidString.lowercased() == runID else {
            throw LocalDatabaseError.invalidConfiguration
        }
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        guard directory.lastPathComponent.hasPrefix("sauna-integration-db-") else {
            throw LocalDatabaseError.invalidConfiguration
        }
        do {
            let secret = try Self.dedicatedPassword(CustomerHistoryClient.passwordFile, in: directory)
            guard secret != password else { throw LocalDatabaseError.invalidConfiguration }
            let pool = connection(username: CustomerHistoryClient.login, password: secret, timeout: .seconds(2))
            return CustomerHistoryClient(application: application, pool: pool, facilityID: facilityID, runID: runID)
        } catch {
            throw LocalDatabaseError.invalidConfiguration
        }
    }

    /// The release login lives next to the history login in the same disposable database.
    package func makeReleaseClient(environment: [String: String]) throws -> CancellationReleaseClient? {
        typealias History = CustomerHistoryClient.Setting
        guard let path = environment[CancellationReleaseClient.setting] else { return nil }
        guard host == "127.0.0.1", port == 55433, database == CustomerHistoryClient.database,
              let history = environment[History.passwordFile.rawValue],
              history.hasSuffix("/" + CustomerHistoryClient.passwordFile),
              path == history.dropLast(CustomerHistoryClient.passwordFile.count) + CancellationReleaseClient.passwordFile,
              let facility = environment[History.facilityID.rawValue], let facilityID = UUID(uuidString: facility),
              let runID = environment[History.runID.rawValue] else { throw LocalDatabaseError.invalidConfiguration }
        do {
            let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
            let secret = try Self.dedicatedPassword(CancellationReleaseClient.passwordFile, in: directory)
            guard secret != password, try secret != Self.dedicatedPassword(CustomerHistoryClient.passwordFile, in: directory) else {
                throw LocalDatabaseError.invalidConfiguration
            }
            let pool = connection(username: CancellationReleaseClient.login, password: secret, timeout: .seconds(2))
            return CancellationReleaseClient(pool: pool, facilityID: facilityID, runID: runID)
        } catch {
            throw LocalDatabaseError.invalidConfiguration
        }
    }

    private static func dedicatedPassword(_ name: String, in directory: URL) throws -> String {
        let parent = unsafe open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw LocalDatabaseError.invalidConfiguration }
        defer { _ = close(parent) }
        var info = stat()
        guard unsafe fstat(parent, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700 else {
            throw LocalDatabaseError.invalidConfiguration
        }
        let fd = unsafe openat(parent, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw LocalDatabaseError.invalidConfiguration }
        defer { _ = close(fd) }
        guard unsafe fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o7777 == 0o600, info.st_size == 48,
              let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 49),
              bytes.count == 48, bytes.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                  (48...57).contains($0) || $0 == 45 || $0 == 95 }) else {
            throw LocalDatabaseError.invalidConfiguration
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func connection(username: String, password: String, timeout: Duration) -> PostgresClient {
        var configuration = PostgresClient.Configuration(host: host, port: port, username: username, password: password, database: database, tls: .disable)
        configuration.options.connectTimeout = min(timeout, .seconds(2))
        configuration.options.maximumConnections = 4
        let logger = Logger(label: "SaunaDatabase") { _ in SwiftLogNoOpLogHandler() }
        return PostgresClient(configuration: configuration, backgroundLogger: logger)
    }
}

private enum DatabaseOutcome<Value: Sendable>: Sendable {
    case stopped
    case value(Value)
}

public enum LocalDatabase {
    /// A bounded operation with structured lifetime/cancellation of the actual PostgresNIO pool.
    public static func withClient<Result: Sendable>(
        configuration: LocalDatabaseConfiguration,
        timeout: Duration = .seconds(5),
        operation: @escaping @Sendable (PostgresClient) async throws -> Result
    ) async throws -> Result {
        guard timeout >= .milliseconds(1), timeout <= .seconds(30) else { throw LocalDatabaseError.invalidConfiguration }
        let client = configuration.client(timeout: timeout)
        do {
            return try await withThrowingTaskGroup(of: DatabaseOutcome<Result>.self) { tasks in
                tasks.addTask {
                    await client.run()
                    return .stopped
                }
                tasks.addTask { .value(try await operation(client)) }
                tasks.addTask {
                    try await Task.sleep(for: timeout)
                    throw LocalDatabaseError.unavailable
                }
                defer { tasks.cancelAll() }
                guard let outcome = try await tasks.next() else { throw LocalDatabaseError.unavailable }
                try Task.checkCancellation()
                switch outcome {
                case .value(let result): return result
                case .stopped: throw LocalDatabaseError.unavailable
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            // Preserve only our closed, fixed-message domain errors. Do not
            // generalize this to arbitrary caller/driver errors or descriptions.
            if let error = error as? AuthenticationError { throw error }
            if let error = error as? PasskeyVerificationError { throw error }
            if let error = error as? FacilityStoreError { throw error }
            if let error = error as? InventoryError { throw error }
            if let error = error as? PasskeyChallengeError { throw error }
            // Never stringify credentials, raw driver errors, queries, or parameter bindings.
            throw LocalDatabaseError.unavailable
        }
    }

    public static func verify(configuration: LocalDatabaseConfiguration) async throws {
        try await withClient(configuration: configuration) { client in
            // sqlc1.31.1 has no pg_roles catalog; model the real server, not a fake schema (Issue102).
            let rows = try await client.query("SELECT current_setting('server_version_num')::int, rolsuper, rolcreatedb, rolcreaterole, rolreplication, rolbypassrls, rolcanlogin FROM pg_roles WHERE rolname=current_user")
            var count = 0
            for try await (version, superuser, createDB, createRole, replication, bypassRLS, canLogin) in rows.decode((Int, Bool, Bool, Bool, Bool, Bool, Bool).self) {
                guard version >= 180000, version < 190000, !superuser, !createDB, !createRole, !replication, !bypassRLS, canLogin else { throw LocalDatabaseError.unavailable }
                count += 1
            }
            guard count == 1 else { throw LocalDatabaseError.unavailable }
        }
    }
}
