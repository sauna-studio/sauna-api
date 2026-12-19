import Foundation
import PostgresNIO
import SaunaAPIDatabase
import SaunaAPITestSupport
import Testing
@testable import SaunaAPIIdentity

private let staff = LocalPasskeyRelyingParty.staff

private struct LinkFixture: Sendable {
  let client: PostgresClient
  let assertions: PasskeyAssertionClient
  let records: AuthFixtureRecords
  let account: RegisteredFixture
  let service: WorkspaceLinkService
  let token: AuthSessionToken

  init(_ client: PostgresClient, _ assertions: PasskeyAssertionClient) async throws {
    self.client = client
    self.assertions = assertions
    records = AuthFixtureRecords(assertions: assertions)
    account = try await registration(client: client, records: records).0
    service = try WorkspaceLinkService(client: client, relyingParty: staff, assertionClient: assertions)
    token = try await Self.login(account, client, records, staff)
  }

  static func login(
    _ account: RegisteredFixture, _ client: PostgresClient, _ records: AuthFixtureRecords,
    _ party: LocalPasskeyRelyingParty
  ) async throws -> AuthSessionToken {
    let auth = try PasskeyAuthService(
      client: client, relyingParty: party, assertionClient: records.assertions)
    let (options, binding, challenge) = try await loginOptions(auth, records: records)
    let data = try account.key.assertion(
      challenge: challenge, origin: party.origin, handle: account.handle)
    return try await auth.finishAuthentication(
      challengeID: options.challengeID, binding: binding, credentialJSON: data
    ).token
  }

  func anotherKey() async throws -> VirtualPasskey {
    let key = VirtualPasskey()
    try await client.withConnection { try await insertFixtureKey(key, fixture: account, on: $0) }
    return key
  }

  func begin() async throws -> PasskeyOptions {
    try await service.begin(token: token, csrfToken: token.csrfToken)
  }

  func authorize(_ id: UUID, _ data: Data) async throws {
    try await service.authorize(
      challengeID: id, credentialJSON: data, token: token, csrfToken: token.csrfToken)
  }

  func handoff(_ id: UUID) async throws -> WorkspaceLinkHandoff {
    try await service.handoff(challengeID: id, token: token, csrfToken: token.csrfToken)
  }

  enum Stage { case issued, spent, authorized, delivered }

  func check(_ id: UUID, _ stage: Stage) async throws {
    let rows = try await client.query("""
      SELECT
        EXISTS(SELECT 1 FROM public.workspace_link_intents
          WHERE intent_id=\(id) AND user_id=\(account.user) AND session_hash=\(token.digest)
            AND rp_id=\(staff.id) AND origin=\(staff.origin))
        AND EXISTS(SELECT 1 FROM public.workspace_link_consumptions WHERE intent_id=\(id))=\(stage != .issued)
        AND EXISTS(SELECT 1 FROM public.workspace_link_authorizations WHERE intent_id=\(id))=\(stage == .authorized || stage == .delivered)
        AND EXISTS(SELECT 1 FROM public.workspace_link_handoffs WHERE intent_id=\(id))=\(stage == .delivered)
      """)
    var matches = [Bool]()
    for try await value in rows.decode(Bool.self) { matches.append(value) }
    #expect(matches == [true])
  }

  func checkCounter(_ key: VirtualPasskey, _ expected: Int) async throws {
    let rows = try await client.query("""
      SELECT sign_count FROM public.passkey_credentials WHERE user_id=\(account.user) AND id=\(key.id)
      """)
    var counts = [Int]()
    for try await value in rows.decode(Int.self) { counts.append(value) }
    #expect(counts == [expected])
  }
}

private func withLink(_ body: @escaping @Sendable (LinkFixture) async throws -> Void) async throws {
  // The disposable VM owns the append-only history. A fixture account cannot delete it.
  try await FixtureDatabase.withAuthentication { client, assertions in
    try await body(LinkFixture(client, assertions))
  }
}

private extension LinkFixture {
  func shortIntent() async throws -> (UUID, Data) {
    let id = UUID()
    let challenge = authRandomBytes()
    _ = try await client.query("""
      WITH t AS MATERIALIZED (SELECT clock_timestamp() AS now)
      INSERT INTO public.workspace_link_intents
        (intent_id,user_id,session_hash,rp_id,origin,challenge,created_at,expires_at)
      SELECT \(id), \(account.user), \(token.digest), \(staff.id), \(staff.origin), \(challenge),
        t.now, t.now+interval '3 seconds' FROM t
      """).collect()
    return (id, challenge)
  }

  func awaitExpiry(_ id: UUID) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(6))
    while ContinuousClock.now < deadline {
      let rows = try await client.query("""
        SELECT 1 FROM public.workspace_link_intents
        WHERE intent_id=\(id) AND expires_at<=clock_timestamp()
        """).collect()
      if rows.count == 1 { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    throw AuthenticationError.unavailable
  }
}

@Suite(.serialized, .enabled(if: FixtureDatabase.isTarget(ProcessInfo.processInfo.environment),
                            "Requires isolated PostgreSQL"))
struct WorkspaceLinkTests {
  @Test func onlyTheOriginalStaffSessionCanAuthorizeAndReceiveTheHandoff() async throws {
    try await withLink { f in
      let other = try await LinkFixture.login(f.account, f.client, f.records, staff)
      let customer = try await LinkFixture.login(f.account, f.client, f.records, .customer)
      let stranger = try await registration(client: f.client, records: f.records).0
      let foreign = try await LinkFixture.login(stranger, f.client, f.records, staff)
      await rejected { _ = try await f.service.begin(token: customer, csrfToken: customer.csrfToken) }
      await rejected { _ = try await f.service.begin(token: f.token, csrfToken: other.csrfToken) }
      let options = try await f.begin()
      let id = options.challengeID
      let data = try f.account.key.assertion(
        challenge: nonce(options), origin: staff.origin, counter: 1, handle: f.account.handle)
      let object = try JSONSerialization.jsonObject(with: options.optionsJSON) as? [String: Any]
      let allowed = object?["allowCredentials"] as? [[String: Any]]
      let requiresUser = object?["userVerification"] as? String == "required"
        && object?["rpId"] as? String == staff.id && allowed?.count == 1
        && allowed?.first?["id"] as? String == authEncode(f.account.key.id)
      #expect(requiresUser)
      await rejected { _ = try await f.handoff(id) }
      for token in [other, customer, foreign] {
        await rejected {
          try await f.service.authorize(
            challengeID: id, credentialJSON: data, token: token, csrfToken: token.csrfToken)
        }
      }
      await rejected {
        try await f.service.authorize(
          challengeID: id, credentialJSON: data, token: f.token, csrfToken: other.csrfToken)
      }
      try await f.check(id, .issued)
      try await f.authorize(id, data)
      try await f.check(id, .authorized)
      try await f.checkCounter(f.account.key, 1)
      for token in [other, customer, foreign] {
        await rejected {
          _ = try await f.service.handoff(challengeID: id, token: token, csrfToken: token.csrfToken)
        }
      }
      await rejected {
        _ = try await f.service.handoff(challengeID: id, token: f.token, csrfToken: other.csrfToken)
      }
      let result = try await f.handoff(id)
      let correct = result.intentID == id && result.userID == f.account.user
      #expect(correct)
      await rejected { _ = try await f.handoff(id) }
      try await f.check(id, .delivered)
      let rows = try await f.client.query("""
        SELECT (SELECT count(*) FROM public.auth_sessions WHERE user_id=\(f.account.user))=3
          AND NOT EXISTS (SELECT 1 FROM public.auth_sessions WHERE user_id=\(f.account.user) AND revoked_at IS NOT NULL)
          AND NOT EXISTS (SELECT 1 FROM public.facility_memberships WHERE user_id=\(f.account.user))
          AND NOT EXISTS (SELECT 1 FROM public.workspace_employment_rechecks WHERE user_id=\(f.account.user))
        """)
      var unchanged = [Bool]()
      for try await value in rows.decode(Bool.self) { unchanged.append(value) }
      #expect(unchanged == [true])
    }
  }

  @Test func missingOrMismatchedVerificationPoolAndCustomerOriginCannotStart() async throws {
    try await withLink { f in
      let options = try await f.begin()
      for assertions in [nil, PasskeyAssertionClient(
        application: f.assertions.pool, pool: f.client, database: "sauna_atlas_replay", runID: "")] {
        do {
          _ = try WorkspaceLinkService(client: f.client, relyingParty: staff, assertionClient: assertions)
          Issue.record("Expected rejection of a missing or mismatched pool")
        } catch { #expect(error as? AuthenticationError == .unavailable) }
      }
      await rejected {
        _ = try WorkspaceLinkService(
          client: f.client, relyingParty: .customer, assertionClient: f.assertions)
      }
      try await f.check(options.challengeID, .issued)
      let data = try f.account.key.assertion(challenge: nonce(options), origin: staff.origin, handle: nil)
      try await f.authorize(options.challengeID, data)
      try await f.check(options.challengeID, .authorized)
    }
  }

  @Test func wrongDatabaseRoleAfterConsumptionNeverRestoresTheChallenge() async throws {
    try await withLink { f in
      let options = try await f.begin()
      let data = try f.account.key.assertion(
        challenge: nonce(options), origin: staff.origin, counter: 1, handle: nil)
      let env = ProcessInfo.processInfo.environment
      guard let runID = env["SAUNA_ASSERTION_RUN_ID"] else {
        throw LocalDatabaseError.invalidConfiguration
      }
      try await LocalDatabase.withClient(configuration: LocalDatabaseConfiguration(environment: env)) { other in
        let wrong = PasskeyAssertionClient(
          application: f.client, pool: other, database: "sauna_atlas_replay", runID: runID)
        let misconfigured = try WorkspaceLinkService(
          client: f.client, relyingParty: staff, assertionClient: wrong)
        do {
          try await misconfigured.authorize(
            challengeID: options.challengeID, credentialJSON: data,
            token: f.token, csrfToken: f.token.csrfToken)
          Issue.record("An application login cannot verify signatures")
        } catch { #expect(error as? AuthenticationError == .unavailable) }
      }
      try await f.check(options.challengeID, .spent)
      await rejected { try await f.authorize(options.challengeID, data) }
      try await f.checkCounter(f.account.key, 0)
      try await f.check(options.challengeID, .spent)
    }
  }

  @Test func loginAndManagementAreSeparatePurposes() async throws {
    try await withLink { f in
      let manager = try PasskeyManagementService(
        client: f.client, relyingParty: staff, assertionClient: f.assertions)
      let addition = try await manager.beginAddition(token: f.token, csrfToken: f.token.csrfToken)
      let signIn = try PasskeyAuthService(
        client: f.client, relyingParty: staff, assertionClient: f.assertions)
      let (login, _, _) = try await loginOptions(signIn, records: f.records)
      for other in [addition, login] {
        let data = try f.account.key.assertion(
          challenge: nonce(other), origin: staff.origin, handle: f.account.handle)
        await rejected { try await f.authorize(other.challengeID, data) }
        let link = try await f.begin()
        await rejected { try await f.authorize(link.challengeID, data) }
        try await f.check(link.challengeID, .spent)
      }
      let link = try await f.begin()
      let data = try f.account.key.assertion(challenge: nonce(link), origin: staff.origin, handle: nil)
      await rejected {
        _ = try await manager.authorizeAddition(
          challengeID: link.challengeID, credentialJSON: data, token: f.token, csrfToken: f.token.csrfToken)
      }
      try await f.authorize(link.challengeID, data)
      _ = try await manager.authorizeAddition(
        challengeID: addition.challengeID,
        credentialJSON: f.account.key.assertion(
          challenge: nonce(addition), origin: staff.origin, handle: nil),
        token: f.token, csrfToken: f.token.csrfToken)
      try await f.check(link.challengeID, .authorized)
    }
  }

  @Test func rejectedAssertionsStaySpentWithoutUpdatingTheKey() async throws {
    try await withLink { f in
      let other = try await registration(client: f.client, records: f.records).0
      let key = f.account.key
      let first = try await f.begin()
      try await f.authorize(first.challengeID, key.assertion(
        challenge: nonce(first), origin: staff.origin, counter: 4, handle: nil))
      let invalid: [(Data) throws -> Data] = [
        { try key.assertion(challenge: $0, origin: staff.origin, counter: 5, handle: nil, tamperSignature: true) },
        { try key.assertion(challenge: $0, origin: staff.origin, flags: 0x01, counter: 5, handle: nil) },
        { try key.assertion(challenge: $0, origin: staff.origin, rp: "invalid.example", counter: 5, handle: nil) },
        { try key.assertion(challenge: $0, origin: LocalPasskeyRelyingParty.customer.origin, counter: 5, handle: nil) },
        { try key.assertion(challenge: $0, origin: staff.origin, counter: 5, handle: other.handle) },
        { try other.key.assertion(challenge: $0, origin: staff.origin, counter: 5, handle: nil) },
        { try key.assertion(challenge: $0, origin: staff.origin, counter: 3, handle: nil) },
      ]
      for makeInvalid in invalid {
        let options = try await f.begin()
        let data = try makeInvalid(nonce(options))
        await rejected { try await f.authorize(options.challengeID, data) }
        let valid = try key.assertion(
          challenge: nonce(options), origin: staff.origin, counter: 6, handle: nil)
        await rejected { try await f.authorize(options.challengeID, valid) }
        await rejected { _ = try await f.handoff(options.challengeID) }
        try await f.check(options.challengeID, .spent)
      }
      for invalid in [Data("{}".utf8), Data(repeating: 0, count: 65_537)] {
        let options = try await f.begin()
        do {
          try await f.authorize(options.challengeID, invalid)
          Issue.record("Expected malformed input to be rejected")
        } catch { #expect(error as? AuthenticationError == .invalidInput) }
        try await f.check(options.challengeID, .spent)
      }
      try await f.checkCounter(key, 4)
      let fresh = try await f.begin()
      try await f.authorize(fresh.challengeID, key.assertion(
        challenge: nonce(fresh), origin: staff.origin, counter: 5, handle: nil))
      try await f.checkCounter(key, 5)
    }
  }

  @Test func onlyOneOfTwoConcurrentSubmissionsSucceedsEvenWithAZeroCounter() async throws {
    try await withLink { f in
      let signer = try await f.anotherKey()
      let options = try await f.begin()
      let id = options.challengeID
      let data = try signer.assertion(challenge: nonce(options), origin: staff.origin, handle: nil)
      for handingOff in [false, true] {
        let operation: @Sendable () async throws -> Bool = {
          do {
            if handingOff { _ = try await f.handoff(id) }
            else { try await f.authorize(id, data) }
            return true
          } catch AuthenticationError.rejected { return false }
        }
        try await f.client.withConnection { blocker in
          let pid = try await backendPID(blocker)
          _ = try await authQuery("BEGIN", on: blocker).collect()
          try await withThrowingTaskGroup(of: Bool.self) { group in
            do {
              _ = try await authQuery("""
                SELECT id FROM public.passkey_credentials WHERE id=\(signer.id) FOR UPDATE
                """, on: blocker).collect()
              group.addTask { try await operation() }
              let first = try await waitForLock(
                handingOff ? f.client : f.assertions.pool, blockedBy: pid,
                queryPrefix: "SELECT c.id FROM public.passkey_credentials AS c")
              try await f.check(id, handingOff ? .authorized : .spent)
              group.addTask { try await operation() }
              try await waitForLock(
                f.client, blockedBy: first, queryPrefix: "SELECT user_handle FROM public.passkey_accounts")
            } catch {
              group.cancelAll()
              _ = try await authQuery("ROLLBACK", on: blocker).collect()
              throw error
            }
            _ = try await authQuery("ROLLBACK", on: blocker).collect()
            var answers: [Bool] = []
            for try await answer in group { answers.append(answer) }
            #expect(answers.count == 2)
            #expect(answers.filter { $0 }.count == 1)
          }
        }
        try await f.check(id, handingOff ? .delivered : .authorized)
      }
      let fresh = try await f.begin()
      try await f.authorize(
        fresh.challengeID, signer.assertion(challenge: nonce(fresh), origin: staff.origin, handle: nil))
      try await f.check(fresh.challengeID, .authorized)
    }
  }

  @Test func aSigningKeyRevokedDuringVerificationLeavesOnlyTheSpend() async throws {
    try await withLink { f in
      let signer = try await f.anotherKey()
      let options = try await f.begin()
      let data = try signer.assertion(
        challenge: nonce(options), origin: staff.origin, counter: 3, handle: nil)
      try await f.client.withConnection { blocker in
        let pid = try await backendPID(blocker)
        _ = try await authQuery("BEGIN", on: blocker).collect()
        _ = try await authQuery("""
          UPDATE public.passkey_credentials SET revoked_at=clock_timestamp() WHERE id=\(signer.id)
          """, on: blocker).collect()
        async let attempt: Void = f.authorize(options.challengeID, data)
        do {
          try await waitForLock(
            f.assertions.pool, blockedBy: pid, queryPrefix: "SELECT c.id FROM public.passkey_credentials AS c")
          try await f.check(options.challengeID, .spent)
          _ = try await authQuery("COMMIT", on: blocker).collect()
        } catch {
          _ = try await authQuery("ROLLBACK", on: blocker).collect()
          throw error
        }
        do {
          try await attempt
          Issue.record("A key revoked while waiting cannot authorize a link")
        } catch { #expect(error as? AuthenticationError == .rejected) }
      }
      try await f.check(options.challengeID, .spent)
      try await f.checkCounter(signer, 0)
      let retry = try f.account.key.assertion(
        challenge: nonce(options), origin: staff.origin, counter: 1, handle: nil)
      await rejected { try await f.authorize(options.challengeID, retry) }
    }
  }

  @Test func waitingHandoffRechecksTheSessionAndBothKeys() async throws {
    enum Revoke { case session, loginKey, signer }
    for revoke in [Revoke.session, .loginKey, .signer] {
      try await withLink { f in
        let signer = try await f.anotherKey()
        let options = try await f.begin()
        let data = try signer.assertion(
          challenge: nonce(options), origin: staff.origin, counter: 1, handle: nil)
        try await f.authorize(options.challengeID, data)
        try await f.checkCounter(signer, 1)
        try await f.checkCounter(f.account.key, 0)
        let recorded = try await f.client.query("""
          SELECT 1 FROM public.workspace_link_authorizations
          WHERE intent_id=\(options.challengeID) AND credential_id=\(signer.id)
          """).collect()
        #expect(recorded.count == 1)
        try await f.client.withConnection { blocker in
          let pid = try await backendPID(blocker)
          _ = try await authQuery("BEGIN", on: blocker).collect()
          let prefix: String
          switch revoke {
          case .session:
            _ = try await authQuery("""
              UPDATE public.auth_sessions SET revoked_at=clock_timestamp()
              WHERE token_hash=\(f.token.digest)
              """, on: blocker).collect()
            prefix = "WITH locked AS MATERIALIZED (%FROM public.auth_sessions"
          case .loginKey, .signer:
            let key = revoke == .loginKey ? f.account.key.id : signer.id
            _ = try await authQuery("""
              UPDATE public.passkey_credentials SET revoked_at=clock_timestamp() WHERE id=\(key)
              """, on: blocker).collect()
            prefix = "SELECT c.id FROM public.passkey_credentials AS c"
          }
          async let attempt = f.handoff(options.challengeID)
          do {
            try await waitForLock(f.client, blockedBy: pid, queryPrefix: prefix)
            _ = try await authQuery("COMMIT", on: blocker).collect()
          } catch {
            _ = try await authQuery("ROLLBACK", on: blocker).collect()
            throw error
          }
          do {
            _ = try await attempt
            Issue.record("Revocation must prevent handoff")
          } catch { #expect(error as? AuthenticationError == .rejected) }
        }
        try await f.check(options.challengeID, .authorized)
      }
    }
  }

  @Test func expiryDuringAuthorizationInsertRollsBackTheCounterAndKeepsTheSpend() async throws {
    try await withLink { f in
      let signer = try await f.anotherKey()
      let competing = try await f.anotherKey()
      let (id, challenge) = try await f.shortIntent()
      let data = try signer.assertion(
        challenge: challenge, origin: staff.origin, counter: 4, handle: nil)
      try await f.client.withConnection { blocker in
        let pid = try await backendPID(blocker)
        _ = try await authQuery("BEGIN", on: blocker).collect()
        _ = try await authQuery("""
          SELECT id FROM public.passkey_credentials WHERE id=\(signer.id) FOR UPDATE
          """, on: blocker).collect()
        async let attempt: Void = f.authorize(id, data)
        do {
          let verifier = try await waitForLock(
            f.assertions.pool, blockedBy: pid, queryPrefix: "SELECT c.id FROM public.passkey_credentials AS c")
          try await f.check(id, .spent)
          try await f.assertions.pool.withConnection { writer in
            let writerPID = try await backendPID(writer)
            _ = try await authQuery("BEGIN", on: writer).collect()
            do {
              let held = try await authQuery("""
                INSERT INTO public.workspace_link_authorizations
                  (intent_id,user_id,consumed_at,expires_at,credential_id,authorized_at)
                SELECT intent_id,user_id,consumed_at,expires_at,\(competing.id),clock_timestamp()
                FROM public.workspace_link_consumptions WHERE intent_id=\(id)
                RETURNING intent_id
                """, on: writer).collect()
              #expect(held.count == 1)
              _ = try await authQuery("ROLLBACK", on: blocker).collect()
              let waiting = try await waitForLock(
                f.assertions.pool, blockedBy: writerPID,
                queryPrefix: "WITH instant AS MATERIALIZED%INSERT INTO public.workspace_link_authorizations")
              #expect(verifier == waiting)
              try await f.awaitExpiry(id)
            } catch {
              _ = try await authQuery("ROLLBACK", on: writer).collect()
              throw error
            }
            _ = try await authQuery("ROLLBACK", on: writer).collect()
          }
        } catch {
          _ = try await authQuery("ROLLBACK", on: blocker).collect()
          throw error
        }
        do {
          try await attempt
          Issue.record("An authorization must not survive expiry during the unique-key wait")
        } catch { #expect(error as? AuthenticationError == .rejected) }
      }
      try await f.check(id, .spent)
      try await f.checkCounter(signer, 0)
      let unused = try await f.client.query("""
        SELECT 1 FROM public.passkey_credentials
        WHERE id=\(signer.id) AND last_used_at IS NULL
        """).collect()
      #expect(unused.count == 1)
    }
  }

  @Test func expiryDuringHandoffInsertDoesNotReleaseAnApproval() async throws {
    try await withLink { f in
      let (id, challenge) = try await f.shortIntent()
      try await f.authorize(id, f.account.key.assertion(
        challenge: challenge, origin: staff.origin, counter: 1, handle: nil))
      try await f.client.withConnection { writer in
        let pid = try await backendPID(writer)
        _ = try await authQuery("BEGIN", on: writer).collect()
        let held = try await authQuery("""
          INSERT INTO public.workspace_link_handoffs
            (intent_id,user_id,authorized_at,expires_at,handed_off_at)
          SELECT intent_id,user_id,authorized_at,expires_at,clock_timestamp()
          FROM public.workspace_link_authorizations WHERE intent_id=\(id)
          RETURNING intent_id
          """, on: writer).collect()
        #expect(held.count == 1)
        async let attempt = f.handoff(id)
        do {
          try await waitForLock(
            f.client, blockedBy: pid,
            queryPrefix: "WITH instant AS MATERIALIZED%INSERT INTO public.workspace_link_handoffs")
          try await f.awaitExpiry(id)
        } catch {
          _ = try await authQuery("ROLLBACK", on: writer).collect()
          throw error
        }
        _ = try await authQuery("ROLLBACK", on: writer).collect()
        do {
          _ = try await attempt
          Issue.record("An expired handoff must not be returned")
        } catch { #expect(error as? AuthenticationError == .rejected) }
      }
      await rejected { _ = try await f.handoff(id) }
      try await f.check(id, .authorized)
    }
  }

  @Test func postInsertCheckRejectsAnOtherwiseValidIntentIfTheClockMovedBack() async throws {
    try await withLink { f in
      let options = try await f.begin()
      try await f.client.withConnection { connection in
        let rows = try await authQuery("""
          SELECT (EXTRACT(EPOCH FROM clock_timestamp()) * 1000000)::bigint
          """, on: connection)
        var instants: [Int64] = []
        for try await value in rows.decode(Int64.self) { instants.append(value) }
        guard let now = instants.first else { throw AuthenticationError.unavailable }
        for written in [now, now + 60_000_000] {
          let validated = try await authQuery(
            AuthQueries.validateWorkspaceLink(
              signingKey: f.account.key.id, intentID: options.challengeID, userID: f.account.user,
              tokenHash: f.token.digest, origin: staff.origin, rpID: staff.id,
              sessionKey: f.account.key.id, writtenUs: written),
            on: connection
          ).collect()
          #expect(validated.count == (written == now ? 1 : 0))
        }
      }
    }
  }
}
