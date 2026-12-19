import Foundation
import Logging
import PostgresNIO
import SaunaAPIDatabase
import SaunaAPITestSupport
import Testing

struct FixtureDatabaseTests {
    @Test func fixtureRequiresAnExplicitTargetBeforeReadingThePasswordFile() {
        let synthetic = [
            "PGHOST": "127.0.0.1", "PGPORT": "55433", "PGDATABASE": "sauna_atlas_replay",
            "PGUSER": "sauna_app", "PGPASSWORD_FILE": "/synthetic/not-read",
        ]
        #expect(FixtureDatabase.isTarget(synthetic))
        for key in synthetic.keys {
            var incomplete = synthetic
            incomplete[key] = nil
            #expect(!FixtureDatabase.isTarget(incomplete))
        }
        let wrong: [String: [String]] = [
            "PGHOST": ["localhost", "::1", "0.0.0.0"],
            "PGPORT": ["55432", "5432", "055433", "55433 "],
            "PGDATABASE": ["sauna_local", "sauna_employment_worker_test", "sauna_confirmation_worker_test"],
            "PGUSER": ["postgres", "sauna_admin", "sauna_checkout_east"],
            "PGPASSWORD_FILE": ["", "relative"],
        ]
        for (key, values) in wrong {
            for value in values {
                var changed = synthetic
                changed[key] = value
                #expect(!FixtureDatabase.isTarget(changed))
            }
        }
    }

    @Test(.enabled(if: FixtureDatabase.isTarget(ProcessInfo.processInfo.environment),
                   "Requires the isolated PostgreSQL integration fixture"))
    func theSameLeaseRejectsADisabledMarkerAndAcceptsItAgainAfterTheTransaction() async throws {
        let logger = Logger(label: "FixtureDatabaseTests") { _ in SwiftLogNoOpLogHandler() }
        try await FixtureDatabase.withClient { client in
            try await client.withConnection { connection in
                try await FixtureDatabase.requireFixture(connection)
                try await connection.withTransaction(logger: logger) { lease in
                    _ = try await lease.query("SET LOCAL sauna.disposable_integration = 'off'", logger: logger).collect()
                    do {
                        try await FixtureDatabase.requireFixture(lease)
                        Issue.record("A database without the integration marker must be rejected")
                    } catch LocalDatabaseError.invalidConfiguration {
                        // The query must succeed and reject this database specifically.
                    }
                }
                try await FixtureDatabase.requireFixture(connection)
            }
        }
    }
}
