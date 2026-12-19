import Foundation
import HTTPTypes
import HummingbirdTesting
import Logging
import NIOCore
import PostgresNIO
import SaunaAPIDatabase
@testable import SaunaAPIIdentity
@testable import SaunaAPIServer
import Testing

let isolatedPasskeyDatabase: Bool = {
    let env = ProcessInfo.processInfo.environment
    return env["PGDATABASE"] == "sauna_atlas_replay" && env["PGHOST"] == "127.0.0.1"
        && env["PGPORT"] == "55433" && env["PGUSER"] == "sauna_app" && env["PGPASSWORD_FILE"] != nil
}()

private let customer = LocalPasskeyRelyingParty.customer.origin
private let staff = LocalPasskeyRelyingParty.staff.origin
private let logger = Logger(label: "PasskeyLimitTests") { _ in SwiftLogNoOpLogHandler() }

private func withPasskeyServers(
    _ test: @escaping @Sendable (PostgresClient, any TestClientProtocol, any TestClientProtocol) async throws -> Void
) async throws {
    try #require(isolatedPasskeyDatabase)
    let configuration = try LocalDatabaseConfiguration(environment: ProcessInfo.processInfo.environment)
    try await LocalDatabase.withClient(configuration: configuration, timeout: .seconds(20)) { pool in
        let other = configuration.makeClient()
        let first = try makeApplication(configuration: .init(), api: .init(authenticationClient: pool))
        let second = try makeApplication(configuration: .init(), api: .init(authenticationClient: other), services: [other])
        try await first.test(.live) { a in
            try await second.test(.live) { b in
                try await setWindows(pool, customerAttempts: 0)
                do {
                    try await test(pool, a, b)
                } catch {
                    try await setWindows(pool, customerAttempts: 0)
                    throw error
                }
                try await setWindows(pool, customerAttempts: 0)
            }
        }
    }
}

private func setWindows(_ pool: PostgresClient, customerAttempts: Int) async throws {
    try await pool.withTransaction(logger: logger) { connection in
        try await PasskeyChallengeRetention.requireDisposableDatabase(connection)
        _ = try await connection.query("""
            INSERT INTO public.passkey_request_windows(profile) VALUES ('customer'), ('staff')
            ON CONFLICT (profile) DO NOTHING
            """, logger: logger).collect()
        _ = try await connection.query("""
            UPDATE public.passkey_request_windows SET started_at = clock_timestamp(),
              attempts = CASE WHEN profile='customer' THEN \(customerAttempts) ELSE 0 END
            """, logger: logger).collect()
    }
}

private func window(_ pool: PostgresClient, profile: String = "customer") async throws -> (Int, Date) {
    let rows = try await pool.query("""
        SELECT attempts, started_at FROM public.passkey_request_windows WHERE profile=\(profile)
        """).collect()
    return try #require(rows.first).decode((Int, Date).self)
}

private func attempt(_ client: any TestClientProtocol, _ operation: String = "authentication/finish",
                     origin: String = customer) async throws -> TestResponse {
    try await client.execute(uri: "/auth/passkeys/" + operation, method: .post,
        headers: [.origin: origin, .contentType: "application/json"], body: .init(string: "{"))
}

private func checkLimit(_ response: TestResponse, status: HTTPResponse.Status = .tooManyRequests) {
    checkFailure(response, status)
    let title = status == .tooManyRequests ? "Too Many Requests" : "Service Unavailable"
    let expected = #"{"type":"about:blank","title":"\#(title)","status":\#(status.code)}"#
    let fixed = response.body.readableBytesView.elementsEqual(expected.utf8)
    #expect(fixed)
}

extension AuthenticationHTTPTests {
    @Test(.enabled(if: isolatedPasskeyDatabase, "Requires the isolated PostgreSQL integration fixture"))
    func sharedLimitCountsFailedCeremoniesAcrossServersAndSeparatesProfiles() async throws {
        try await withPasskeyServers { pool, a, b in
            checkFailure(try await attempt(a, origin: customer + "/"), .forbidden)
            let rejected = try await window(pool)
            #expect(rejected.0 == 0)
            try await setWindows(pool, customerAttempts: 236)
            for op in ["registration/options", "registration/finish", "authentication/options", "authentication/finish"] {
                checkFailure(try await attempt(a, op), .badRequest)
            }
            let full = try await window(pool)
            #expect(full.0 == 240)
            checkLimit(try await attempt(b))
            checkLimit(try await b.execute(uri: "/auth/passkeys/registration/options", method: .post, headers: [.origin: customer]))
            checkFailure(try await attempt(b, origin: staff), .badRequest)
            let separate = try await window(pool, profile: "staff")
            #expect(separate.0 == 1)
            let session = try await b.execute(uri: "/auth/session", method: .get, headers: [.origin: customer])
            checkFailure(session, .unauthorized)
            let health = try await b.execute(uri: "/health", method: .get)
            #expect(health.status == .ok)
            let unchanged = try await window(pool)
            #expect(unchanged.0 == full.0)
            #expect(unchanged.1 == full.1)
        }
    }

    @Test(.enabled(if: isolatedPasskeyDatabase, "Requires the isolated PostgreSQL integration fixture"))
    func onlyOneServerCanClaimTheLastPasskeyAttempt() async throws {
        try await withPasskeyServers { pool, a, b in
            try await setWindows(pool, customerAttempts: 239)
            async let first = attempt(a, "registration/finish")
            async let second = attempt(b, "authentication/finish")
            let responses = try await [first, second]
            let statuses = responses.map { $0.status.code }.sorted()
            #expect(statuses == [400, 429])
            let charged = try await window(pool)
            #expect(charged.0 == 240)
        }
    }

    @Test(.enabled(if: isolatedPasskeyDatabase, "Requires the isolated PostgreSQL integration fixture"))
    func theSharedWindowRestartsUsingTimeAfterTheRowLock() async throws {
        try await withPasskeyServers { pool, a, b in
            try await setWindows(pool, customerAttempts: 240)
            let before = try await window(pool)
            checkLimit(try await attempt(a))
            try await withThrowingTaskGroup(of: TestResponse.self) { group in
                try await pool.withTransaction(logger: logger) { blocker in
                    try await PasskeyChallengeRetention.requireDisposableDatabase(blocker)
                    let rows = try await blocker.query("""
                        SELECT pg_backend_pid() FROM public.passkey_request_windows WHERE profile='customer' FOR UPDATE
                        """, logger: logger).collect()
                    let pid = try #require(rows.first).decode(Int32.self)
                    group.addTask { try await attempt(b) }
                    var waiting = false
                    let deadline = ContinuousClock.now + .milliseconds(850)
                    while ContinuousClock.now < deadline {
                        let blocked = try await pool.query("""
                            SELECT pid FROM pg_stat_activity WHERE datname=current_database() AND usename=current_user
                             AND wait_event_type='Lock' AND \(pid)=ANY(pg_blocking_pids(pid))
                            """).collect()
                        if !blocked.isEmpty { waiting = true; break }
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    try #require(waiting)
                    _ = try await blocker.query("""
                        UPDATE public.passkey_request_windows SET started_at=clock_timestamp()-interval '60 seconds'
                        WHERE profile='customer'
                        """, logger: logger).collect()
                }
                let response = try await group.next()
                checkFailure(try #require(response), .badRequest)
            }
            let restarted = try await window(pool)
            #expect(restarted.0 == 1)
            #expect(restarted.1 > before.1)
            checkFailure(try await attempt(a), .badRequest)
            let next = try await window(pool)
            #expect(next.0 == 2)
            #expect(next.1 == restarted.1)
        }
    }

    @Test(.enabled(if: isolatedPasskeyDatabase, "Requires the isolated PostgreSQL integration fixture"))
    func aSharedCheckTimeoutFailsClosedAndAllowsTheNextAttempt() async throws {
        try await withPasskeyServers { pool, a, _ in
            try await pool.withTransaction(logger: logger) { blocker in
                _ = try await blocker.query("""
                    SELECT profile FROM public.passkey_request_windows WHERE profile='customer' FOR UPDATE
                    """, logger: logger).collect()
                checkLimit(try await attempt(a), status: .serviceUnavailable)
            }
            let blocked = try await window(pool)
            #expect(blocked.0 == 0)
            checkFailure(try await attempt(a), .badRequest)
            let recovered = try await window(pool)
            #expect(recovered.0 == 1)
        }
    }

    @Test(.enabled(if: isolatedPasskeyDatabase, "Requires the isolated PostgreSQL integration fixture"))
    func aBackwardsClockDoesNotReopenAFullWindow() async throws {
        try await withPasskeyServers { pool, _, b in
            try await setWindows(pool, customerAttempts: 240)
            try await pool.withTransaction(logger: logger) { connection in
                try await PasskeyChallengeRetention.requireDisposableDatabase(connection)
                _ = try await connection.query("""
                    UPDATE public.passkey_request_windows SET started_at=clock_timestamp()+interval '1 minute'
                    WHERE profile='customer'
                    """, logger: logger).collect()
            }
            let before = try await window(pool)
            checkLimit(try await attempt(b))
            let after = try await window(pool)
            #expect(after.0 == 240)
            #expect(after.1 == before.1)
        }
    }
}
