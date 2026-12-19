import Foundation
import PostgresNIO
import Testing
@testable import SaunaAPIIdentity

struct AuthQueriesTests {
    @Test func credentialLookupUsesTypedProjectionBoundIDAndRowLock() throws {
        let id = Data(repeating: 0x11, count: 32) // public synthetic test vector
        let user = UUID()
        let query = try AuthQueries.credentialForAuthentication(userID: user, id: id)
        let management = try AuthQueries.assertionCredential(userID: user, id: id)
        var expected = PostgresBindings()
        expected.append(user)
        try expected.append(id)
        for lookup in [query, management] {
            #expect(lookup.sql.contains("passkey_assertion.lock_credential($1::uuid, $2::bytea)"))
            #expect(lookup.binds.count == 2)
            let correctBinding = lookup.binds == expected
            #expect(correctBinding)
        }
        let count = try AuthQueries.credentialAvailability(id: id)
        #expect(count.sql.lowercased().contains("count("))
        #expect(count.binds.count == 1)
    }

    @Test func sessionSecurityPredicatesStayInOneQueryAndInputsNeverBecomeSQLText() throws {
        let tokenHash = Data(repeating: 0x22, count: 32)
        let hostileOrigin = "synthetic' OR TRUE --"
        let query = try AuthQueries.sessionLookup(tokenHash: tokenHash, origin: hostileOrigin)
        #expect(query.sql.contains("EXISTS"))
        #expect(query.sql.contains("c.revoked_at IS NULL"))
        #expect(query.sql.contains("clock_timestamp()"))
        #expect(query.sql.contains("expires_at"))
        #expect(!query.sql.contains(hostileOrigin))
        #expect(query.binds.count == 2)
        var expected = PostgresBindings()
        try expected.append(tokenHash)
        expected.append(hostileOrigin)
        let correctBindingOrder = query.binds == expected
        #expect(correctBindingOrder)
    }

    @Test func revocationUsesDatabaseClockAndTypedUUIDOrHashBindings() throws {
        let hash = Data(repeating: 0x33, count: 32)
        let origin = "http://localhost:5173"
        let single = try AuthQueries.revokeSession(tokenHash: hash, origin: origin)
        #expect(single.sql.hasPrefix("UPDATE"))
        #expect(single.sql.contains("clock_timestamp()"))
        #expect(single.sql.contains("IS NULL"))
        #expect(single.binds.count == 2)
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let all = try AuthQueries.revokeAllSessions(userID: id)
        #expect(all.binds.count == 1)
        var expected = PostgresBindings()
        expected.append(id)
        let UUIDStayedTyped = all.binds == expected
        #expect(UUIDStayedTyped)
    }
}

struct GeneratedAuthRowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires local PostgreSQL password file"))
    func generatedRowsDecodeExactPostgreSQLTypesAndRejectWrongShapeOrNull() async throws {
        try await withAuthDatabase { client, _ in
            try await authenticationConnection(client) { connection in
                let userID = UUID()
                let handle = Data(repeating: 0x11, count: 32)
                let key = Data(repeating: 0x22, count: 65)
                let rows = try await authQuery(
                    "SELECT \(userID)::uuid, \(handle)::bytea, \(key)::bytea, 4294967295::bigint, true::boolean",
                    on: connection)
                var sawRow = false
                for try await row in rows {
                    let value = try AuthQueries.CredentialForAuthenticationRow(row: row)
                    let matches = value.userID == userID && value.userHandle == handle
                        && value.publicKeyCOSE == key && value.signCount == 4294967295 && value.backupEligible
                    #expect(matches)
                    #expect(String(describing: value) == "CredentialForAuthenticationRow(<redacted>)")
                    #expect(String(reflecting: value) == "CredentialForAuthenticationRow(<redacted>)")
                    sawRow = true
                }
                #expect(sawRow)
                let wrongShape = try await authQuery("SELECT 1::bigint, 2::bigint", on: connection)
                for try await row in wrongShape {
                    #expect(throws: AuthenticationError.unavailable) {
                        _ = try AuthQueries.CredentialAvailabilityRow(row: row)
                    }
                }
                let unexpectedNull = try await authQuery("SELECT NULL::bigint", on: connection)
                for try await row in unexpectedNull {
                    var rejected = false
                    do { _ = try AuthQueries.CredentialAvailabilityRow(row: row) }
                    catch { rejected = true }
                    #expect(rejected)
                }
            }
        }
    }
}
