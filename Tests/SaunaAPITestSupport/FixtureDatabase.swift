import Foundation
import Logging
package import PostgresNIO
import SaunaAPIDatabase
package import SaunaAPIIdentity

package enum FixtureDatabase {
    package static func isTarget(_ env: [String: String]) -> Bool {
        env["PGHOST"] == "127.0.0.1" && env["PGPORT"] == "55433"
            && env["PGDATABASE"] == "sauna_atlas_replay" && env["PGUSER"] == "sauna_app"
            && env["PGPASSWORD_FILE"]?.hasPrefix("/") == true
    }

    package static func withClient<Result: Sendable>(
        timeout: Duration = .seconds(5),
        _ body: @escaping @Sendable (PostgresClient) async throws -> Result
    ) async throws -> Result {
        let env = ProcessInfo.processInfo.environment
        guard isTarget(env) else { throw LocalDatabaseError.invalidConfiguration }
        let config = try LocalDatabaseConfiguration(environment: env)
        return try await LocalDatabase.withClient(configuration: config, timeout: timeout) { client in
            try await client.withConnection { connection in
                try await requireFixture(connection)
            }
            return try await body(client)
        }
    }

    package static func withAuthentication(
        environment env: [String: String] = ProcessInfo.processInfo.environment,
        _ body: @escaping @Sendable (PostgresClient, PasskeyAssertionClient) async throws -> Void
    ) async throws {
        guard isTarget(env) else { throw LocalDatabaseError.invalidConfiguration }
        let config = try LocalDatabaseConfiguration(environment: env)
        try await LocalDatabase.withClient(configuration: config, timeout: .seconds(25)) { client in
            guard let assertions = try config.makeAssertionClient(
                for: client, passwordFile: env["SAUNA_ASSERTION_PASSWORD_FILE"], runID: env["SAUNA_ASSERTION_RUN_ID"]
            ) else { throw LocalDatabaseError.invalidConfiguration }
            try await client.withConnection { connection in try await requireFixture(connection) }
            try await withThrowingDiscardingTaskGroup { group in
                group.addTask { await assertions.pool.run() }
                defer { group.cancelAll() }
                try await assertions.verifyConnections()
                try await body(client, assertions)
            }
        }
    }

    package static func requireFixture(_ connection: PostgresConnection) async throws {
        // The restricted worker database shares the server marker. Check the
        // actual role and fixture-only privileges before running setup or cleanup.
        let logger = Logger(label: "FixtureDatabase") { _ in SwiftLogNoOpLogHandler() }
        guard let runID = ProcessInfo.processInfo.environment["SAUNA_ASSERTION_RUN_ID"],
              UUID(uuidString: runID)?.uuidString.lowercased() == runID else {
            throw LocalDatabaseError.invalidConfiguration
        }
        let rows = try await connection.query("""
            SELECT 1 FROM pg_catalog.pg_roles AS app
            WHERE current_setting('sauna.disposable_integration', true)='on'
              AND current_setting('sauna.integration_run', true)=\(runID)
              AND current_setting('server_version_num')::integer BETWEEN 180000 AND 189999
              AND current_database()='sauna_atlas_replay' AND current_user='sauna_app' AND session_user=current_user
              AND app.rolname=current_user AND app.rolcanlogin
              AND NOT (app.rolsuper OR app.rolcreatedb OR app.rolcreaterole OR app.rolreplication OR app.rolbypassrls)
              AND NOT EXISTS (SELECT FROM pg_catalog.pg_auth_members WHERE member=app.oid)
              AND NOT has_database_privilege(current_database(),'CREATE')
              AND NOT has_schema_privilege('public','CREATE')
              AND NOT has_table_privilege('public.inventory_holds','TRUNCATE')
              AND NOT has_column_privilege('public.passkey_credentials','public_key_cose','SELECT')
              AND NOT has_schema_privilege('passkey_assertion','USAGE')
              AND has_table_privilege('public.webauthn_challenges','DELETE')
              AND has_table_privilege('public.passkey_credentials','DELETE')
              AND has_table_privilege('public.inventory_holds','DELETE')
            """, logger: logger).collect()
        guard rows.count == 1 else { throw LocalDatabaseError.invalidConfiguration }
    }
}
