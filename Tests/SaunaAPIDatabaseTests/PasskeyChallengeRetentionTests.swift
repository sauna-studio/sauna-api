import Foundation
import Logging
import PostgresNIO
import Testing
@testable import SaunaAPIDatabase
@testable import SaunaAPIIdentity

private let retentionLogger = Logger(label: "SaunaRetentionTests") { _ in SwiftLogNoOpLogHandler() }

private func disposableDatabase(_ env: [String: String]) -> Bool {
  env["PGHOST"] == "127.0.0.1" && env["PGPORT"] == "55433" && env["PGUSER"] == "sauna_app"
    && env["PGDATABASE"] == "sauna_atlas_replay" && env["PGPASSWORD_FILE"] != nil
}

private func withFixtureTransaction(
  _ client: PostgresClient, _ body: @escaping @Sendable (PostgresConnection) async throws -> Void
) async throws {
  try await authenticationTransaction(client) { connection in
    try await PasskeyChallengeRetention.requireDisposableDatabase(connection)
    try await body(connection)
  }
}

private func withRetentionFixture(
  count: Int,
  _ body: @escaping @Sendable (PostgresClient, [UUID]) async throws -> Void
) async throws {
  let env = ProcessInfo.processInfo.environment
  guard disposableDatabase(env) else { throw LocalDatabaseError.invalidConfiguration }
  try await LocalDatabase.withClient(configuration: LocalDatabaseConfiguration(environment: env), timeout: .seconds(20)) { client in
    let ids = (0..<count).map { _ in UUID() }
    @Sendable func clean() async throws {
      try await withFixtureTransaction(client) { connection in
        _ = try await connection.query(
          "DELETE FROM public.passkey_registration_intents WHERE challenge_id = ANY(\(ids)::uuid[])", logger: retentionLogger
        ).collect()
        _ = try await connection.query(
          "DELETE FROM public.webauthn_challenges WHERE id = ANY(\(ids)::uuid[])", logger: retentionLogger
        ).collect()
      }
    }
    do { try await body(client, ids) } catch {
      try await clean()
      throw error
    }
    try await clean()
  }
}

private func seedChallenge(
  _ connection: PostgresConnection, _ id: UUID, offsetSeconds: Int = -60,
  registration: Bool = false, consumed: Bool = false, intent: Bool = false
) async throws {
  let purpose = registration ? "registration" : "authentication"
  _ = try await connection.query("""
    WITH t AS (
      SELECT transaction_timestamp() - interval '24 hours' + \(offsetSeconds)::integer * interval '1 second' AS expiry
    )
    INSERT INTO public.webauthn_challenges
      (id, challenge, binding_hash, rp_id, origin, purpose, created_at, expires_at)
    SELECT \(id), sha256(uuid_send(gen_random_uuid())), sha256(uuid_send(gen_random_uuid())),
      'localhost', 'http://localhost:5173', \(purpose), expiry - interval '5 minutes', expiry FROM t
    """, logger: retentionLogger).collect()
  if consumed {
    let rows = try await connection.query("""
      UPDATE public.webauthn_challenges SET consumed_at=expires_at - interval '1 minute'
      WHERE id=\(id) AND consumed_at IS NULL RETURNING 1
      """, logger: retentionLogger).collect()
    try #require(rows.count == 1)
  }
  if intent {
    _ = try await connection.query("""
      INSERT INTO public.passkey_registration_intents (challenge_id, user_id, user_handle)
      VALUES (\(id), gen_random_uuid(), sha256(uuid_send(gen_random_uuid())))
      """, logger: retentionLogger).collect()
  }
}

private func expectRow(_ client: PostgresClient, _ id: UUID, challenge: Bool, intent: Bool) async throws {
  let rows = try await client.query("""
    SELECT EXISTS (SELECT 1 FROM public.webauthn_challenges WHERE id = \(id)),
           EXISTS (SELECT 1 FROM public.passkey_registration_intents WHERE challenge_id = \(id))
    """).collect()
  let (foundChallenge, foundIntent) = try #require(rows.first).decode((Bool, Bool).self)
  #expect(foundChallenge == challenge)
  #expect(foundIntent == intent)
}

@Suite(.serialized, .enabled(if: disposableDatabase(ProcessInfo.processInfo.environment), "Requires disposable PostgreSQL VM"))
struct PasskeyChallengeRetentionTests {
  @Test func cleanupRefusesAConnectionWithoutTheDisposableMarker() async throws {
    try await withRetentionFixture(count: 1) { client, _ in
      try await withFixtureTransaction(client) { connection in
        _ = try await connection.query("SET LOCAL sauna.disposable_integration = 'off'", logger: retentionLogger).collect()
        await #expect(throws: AuthenticationError.unavailable) {
          try await PasskeyChallengeRetention.requireDisposableDatabase(connection)
        }
      }
    }
  }

  @Test func eligibilityStartsExactlyTwentyFourHoursAfterExpiry() async throws {
    try await withRetentionFixture(count: 3) { client, ids in
      try await withFixtureTransaction(client) { connection in
        for (index, id) in ids.enumerated() {
          try await seedChallenge(connection, id, offsetSeconds: (index - 1) * 60)
        }
        let rows = try await authQuery(AuthQueries.lockRetiredChallenges(), on: connection).collect()
        let selected = try rows.map { try AuthQueries.LockRetiredChallengesRow(row: $0).id }
        let matches = Set(selected) == Set(ids.prefix(2))
        #expect(matches)
        let tooRecent = try await authQuery(
          AuthQueries.deleteRetiredChallenge(challengeID: ids[2]), on: connection
        ).collect()
        let preserved = tooRecent.isEmpty
        #expect(preserved)
      }
    }
  }

  @Test func onlyDueChallengesAndTheirAbandonedRegistrationsAreRemoved() async throws {
    try await withRetentionFixture(count: 6) { client, ids in
      try await withFixtureTransaction(client) { connection in
        try await seedChallenge(connection, ids[0], registration: true, intent: true)
        try await seedChallenge(connection, ids[1], registration: true, consumed: true, intent: true)
        try await seedChallenge(connection, ids[2], registration: true, consumed: true)
        try await seedChallenge(connection, ids[3], consumed: true)
        try await seedChallenge(connection, ids[4], offsetSeconds: 3600, registration: true, consumed: true, intent: true)
        try await seedChallenge(connection, ids[5], offsetSeconds: 86520)
      }
      let store = PasskeyChallengeRetention(client: client)
      #expect(try await store.removeBatch() == 4)
      for id in ids.prefix(4) { try await expectRow(client, id, challenge: false, intent: false) }
      try await expectRow(client, ids[4], challenge: true, intent: true)
      try await expectRow(client, ids[5], challenge: true, intent: false)
      #expect(try await store.removeBatch() == 0)
    }
  }

  @Test func lockedChallengeAndLockedRegistrationAreDeferredIndependently() async throws {
    try await withRetentionFixture(count: 3) { client, ids in
      try await withFixtureTransaction(client) { connection in
        for id in ids { try await seedChallenge(connection, id, registration: true, intent: true) }
      }
      let store = PasskeyChallengeRetention(client: client)
      try await withFixtureTransaction(client) { blocker in
        _ = try await blocker.query("SELECT 1 FROM public.webauthn_challenges WHERE id = \(ids[0]) FOR UPDATE", logger: retentionLogger).collect()
        _ = try await blocker.query("SELECT 1 FROM public.passkey_registration_intents WHERE challenge_id = \(ids[1]) FOR UPDATE", logger: retentionLogger).collect()
        #expect(try await store.removeBatch() == 1)
        for id in ids.prefix(2) { try await expectRow(client, id, challenge: true, intent: true) }
        try await expectRow(client, ids[2], challenge: false, intent: false)
      }
      #expect(try await store.removeBatch() == 2)
    }
  }

  @Test func interruptionAfterIntentDeletionRollsBackThePair() async throws {
    try await withRetentionFixture(count: 1) { client, ids in
      try await withFixtureTransaction(client) { connection in
        try await seedChallenge(connection, ids[0], registration: true, consumed: true, intent: true)
      }
      let failing = PasskeyChallengeRetention(client: client) { throw AuthenticationError.invalidInput }
      await #expect(throws: AuthenticationError.invalidInput) { try await failing.removeBatch() }
      try await expectRow(client, ids[0], challenge: true, intent: true)
      #expect(try await PasskeyChallengeRetention(client: client).removeBatch() == 1)
    }
  }

  @Test func boundedBatchesCanRunConcurrentlyWithoutDoubleCounting() async throws {
    try await withRetentionFixture(count: 65) { client, ids in
      try await withFixtureTransaction(client) { connection in
        for id in ids { try await seedChallenge(connection, id) }
      }
      let store = PasskeyChallengeRetention(client: client)
      @Sendable func remaining() async throws -> Int {
        try await client.query("SELECT 1 FROM public.webauthn_challenges WHERE id = ANY(\(ids)::uuid[])").collect().count
      }
      #expect(try await store.removeBatch() == 32)
      #expect(try await remaining() == 33)
      async let first = store.removeBatch()
      async let second = store.removeBatch()
      let counts = try await [first, second]
      #expect(counts.allSatisfy { (1...32).contains($0) })
      #expect(counts.reduce(0, +) == 33)
      #expect(try await remaining() == 0)
      #expect(try await store.removeBatch() == 0)
    }
  }
}
