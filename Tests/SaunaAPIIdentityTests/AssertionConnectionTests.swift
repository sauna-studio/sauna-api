import Foundation
import PostgresNIO
import SaunaAPIDatabase
import SaunaAPITestSupport
import Testing
@testable import SaunaAPIIdentity

private func requireUnavailable(_ operation: () async throws -> Void) async throws {
    do {
        try await operation()
        Issue.record("Expected the verification service to be unavailable")
    } catch AuthenticationError.unavailable {}
}

@Suite(.serialized, .enabled(if: FixtureDatabase.isTarget(ProcessInfo.processInfo.environment),
                             "Requires the isolated PostgreSQL fixture"))
struct AssertionConnectionTests {
    @Test func verificationRequiresWritableReadCommittedConnections() async throws {
        guard let runID = ProcessInfo.processInfo.environment["SAUNA_ASSERTION_RUN_ID"]
        else { throw LocalDatabaseError.invalidConfiguration }
        try await FixtureDatabase.withAuthentication { client, assertions in
            for (pool, login) in [(client, "sauna_app"), (assertions.pool, "sauna_assertion")] {
                try await authenticationConnection(pool) { connection in
                    func ready() async throws -> Bool {
                        try await authQuery(AuthQueries.checkPasskeyConnection(login: login,
                            databaseName: "sauna_atlas_replay", runID: runID), on: connection).collect().count == 1
                    }
                    for begin: PostgresQuery in ["BEGIN READ ONLY", "BEGIN ISOLATION LEVEL REPEATABLE READ"] {
                        _ = try await authQuery(begin, on: connection).collect()
                        let rejected = try await !ready()
                        _ = try await authQuery("ROLLBACK", on: connection).collect()
                        let restored = try await ready()
                        #expect(rejected)
                        #expect(restored)
                    }
                }
            }
        }
    }

    @Test func staleFixtureIdentityCannotStartWriting() async throws {
        try await FixtureDatabase.withAuthentication { _, _ in }
        var env = ProcessInfo.processInfo.environment
        env["SAUNA_ASSERTION_RUN_ID"] = UUID().uuidString.lowercased()
        try await requireUnavailable {
            try await FixtureDatabase.withAuthentication(environment: env) { _, _ in
                Issue.record("Fixture setup ran with a different execution ID")
            }
        }
    }

    @Test func missingOrUnpairedVerificationDoesNotSpendLogin() async throws {
        try await withAuthDatabase { client, records in
            let (fixture, _, _) = try await registration(client: client, records: records)
            let login = try PasskeyAuthService(client: client, relyingParty: .customer, assertionClient: records.assertions)
            let (options, binding, nonce) = try await loginOptions(login, records: records)
            let signed = try fixture.key.assertion(challenge: nonce, handle: fixture.handle)
            let env = ProcessInfo.processInfo.environment
            guard let runID = env["SAUNA_ASSERTION_RUN_ID"] else { throw LocalDatabaseError.invalidConfiguration }
            let other = try LocalDatabaseConfiguration(environment: env).makeClient()
            let alternatives: [PasskeyAssertionClient?] = [
                nil,
                .init(application: other, pool: records.assertions.pool, database: "sauna_atlas_replay", runID: runID),
                .init(application: client, pool: client, database: "sauna_atlas_replay", runID: runID),
            ]
            for wrong in alternatives {
                let unavailable = try PasskeyAuthService(client: client, relyingParty: .customer, assertionClient: wrong)
                try await requireUnavailable {
                    _ = try await unavailable.finishAuthentication(
                        challengeID: options.challengeID, binding: binding, credentialJSON: signed)
                }
            }
            let result = try await login.finishAuthentication(
                challengeID: options.challengeID, binding: binding, credentialJSON: signed)
            let belongsToOwner = result.session.subject.userID == fixture.user
            #expect(belongsToOwner)
        }
    }

    @Test func wrongLoginOnSecondPoolFailsAfterConsumptionForKnownAndUnknownCredentials() async throws {
        try await withAuthDatabase { client, records in
            let (fixture, _, _) = try await registration(client: client, records: records)
            let login = try PasskeyAuthService(client: client, relyingParty: .customer, assertionClient: records.assertions)
            let env = ProcessInfo.processInfo.environment
            guard let runID = env["SAUNA_ASSERTION_RUN_ID"] else { throw LocalDatabaseError.invalidConfiguration }
            try await LocalDatabase.withClient(configuration: LocalDatabaseConfiguration(environment: env)) { other in
                let wrong = PasskeyAssertionClient(application: client, pool: other, database: "sauna_atlas_replay", runID: runID)
                let misconfigured = try PasskeyAuthService(client: client, relyingParty: .customer, assertionClient: wrong)
                for key in [fixture.key, VirtualPasskey()] {
                    let (options, binding, nonce) = try await loginOptions(login, records: records)
                    try await requireUnavailable {
                        _ = try await misconfigured.finishAuthentication(challengeID: options.challengeID, binding: binding,
                            credentialJSON: key.assertion(challenge: nonce, handle: fixture.handle))
                    }
                    await rejected {
                        _ = try await login.finishAuthentication(challengeID: options.challengeID, binding: binding,
                            credentialJSON: fixture.key.assertion(challenge: nonce, handle: fixture.handle))
                    }
                }
            }
            let rows = try await client.query("SELECT 1 FROM public.auth_sessions WHERE user_id=\(fixture.user)").collect()
            let none = rows.isEmpty
            #expect(none)
            _ = try await signedLogin(fixture, service: login, records: records, counter: 0)
        }
    }

    @Test func managementSpendWaitsForAConfiguredVerifier() async throws {
        try await withAuthDatabase { client, records in
            let (fixture, _, _) = try await registration(client: client, records: records)
            let login = try PasskeyAuthService(client: client, relyingParty: .customer, assertionClient: records.assertions)
            let app = try PasskeyManagementService(client: client, relyingParty: .customer)
            let ready = try PasskeyManagementService(client: client, relyingParty: .customer, assertionClient: records.assertions)
            let first = try await signedLogin(fixture, service: login, records: records, counter: 0)
            let request = try await app.beginAddition(token: first.token, csrfToken: first.session.csrfToken)
            func nonce(_ options: PasskeyOptions) throws -> Data {
                try authDecode(JSONDecoder().decode(TestOptions.self, from: options.optionsJSON).challenge)
            }
            let proof = try fixture.key.assertion(challenge: nonce(request), handle: nil)
            try await requireUnavailable {
                _ = try await app.authorizeAddition(challengeID: request.challengeID, credentialJSON: proof,
                    token: first.token, csrfToken: first.session.csrfToken)
            }
            let creation = try await ready.authorizeAddition(challengeID: request.challengeID, credentialJSON: proof,
                token: first.token, csrfToken: first.session.csrfToken)
            let extra = VirtualPasskey()
            try await app.finishAddition(challengeID: creation.challengeID,
                credentialJSON: extra.registration(challenge: nonce(creation)), token: first.token, csrfToken: first.session.csrfToken)
            let next = try await signedLogin(fixture, service: login, records: records, counter: 0)
            let target = try await app.beginRevocation(credentialID: authEncode(extra.id),
                token: next.token, csrfToken: next.session.csrfToken)
            let removal = try fixture.key.assertion(challenge: nonce(target), handle: nil)
            try await requireUnavailable {
                try await app.finishRevocation(challengeID: target.challengeID, credentialJSON: removal,
                    token: next.token, csrfToken: next.session.csrfToken)
            }
            try await ready.finishRevocation(challengeID: target.challengeID, credentialJSON: removal,
                token: next.token, csrfToken: next.session.csrfToken)
            let final = try await signedLogin(fixture, service: login, records: records, counter: 0)
            let active = try await app.list(token: final.token)
            let onlyOriginal = active.map(\.credentialID) == [authEncode(fixture.key.id)]
            #expect(onlyOriginal)
        }
    }
}
