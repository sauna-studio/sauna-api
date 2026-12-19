public import Foundation
public import PostgresNIO
import WebAuthn

public struct ManagedPasskey: Sendable, CustomStringConvertible {
  public let credentialID: String
  public let createdAt: Date
  public let lastUsedAt: Date?
  public let isCurrentSessionCredential: Bool
  public var description: String { "ManagedPasskey(<redacted>)" }
}

struct ManagementSession: Sendable {
  let userID: UUID
  let handle: Data
  let credentialID: Data
}

enum AccountLock {
  case application, verification

  func acquire(_ userID: UUID, on connection: PostgresConnection) async throws -> Data {
    let query = switch self {
    case .application: try AuthQueries.lockAuthenticationAccount(userID: userID)
    case .verification: try AuthQueries.lockVerificationAccount(userID: userID)
    }
    let rows = try await authQuery(query, on: connection)
    for try await row in rows { return try AuthQueries.LockAuthenticationAccountRow(row: row).userHandle }
    throw AuthenticationError.rejected
  }
}

func managementSession(token: AuthSessionToken, party: LocalPasskeyRelyingParty,
                       lock: AccountLock = .application, on connection: PostgresConnection) async throws -> ManagementSession {
  let identities = try await authQuery(AuthQueries.managementIdentity(tokenHash: token.digest, origin: party.origin), on: connection)
  var userID: UUID?
  for try await row in identities { userID = try AuthQueries.ManagementIdentityRow(row: row).userID }
  guard let userID else { throw AuthenticationError.rejected }
  let handle = try await lock.acquire(userID, on: connection)
  let rows = try await authQuery(AuthQueries.lockManagementSession(userID: userID, tokenHash: token.digest, origin: party.origin), on: connection)
  for try await row in rows {
    let id = try AuthQueries.LockManagementSessionRow(row: row).credentialID
    return .init(userID: userID, handle: handle, credentialID: id)
  }
  throw AuthenticationError.rejected
}

func lockAccountSessions(_ userID: UUID, on connection: PostgresConnection) async throws {
  let rows = try await authQuery(AuthQueries.lockAccountSessions(userID: userID), on: connection)
  for try await row in rows { _ = try AuthQueries.LockAccountSessionsRow(row: row) }
}

private enum ManagementAction: String, Sendable { case add, revoke }
private struct ManagementIntent: Sendable {
  let userID: UUID
  let challenge: Data
  let target: Data?
  let authorizer: Data?
}

/// A session alone cannot enroll or remove an authenticator: a separately spent,
/// action-bound UV assertion precedes every change, including new-key creation.
public struct PasskeyManagementService: Sendable {
  private let client: PostgresClient
  private let assertionClient: PasskeyAssertionClient?
  private let party: LocalPasskeyRelyingParty
  private let verifier: LivePasskeyVerifier
  public init(client: PostgresClient, relyingParty: LocalPasskeyRelyingParty, assertionClient: PasskeyAssertionClient? = nil) throws {
    self.client = client; self.party = relyingParty
    self.assertionClient = assertionClient
    self.verifier = .init(scope: relyingParty.scope)
  }

  public func list(token: AuthSessionToken) async throws -> [ManagedPasskey] {
    try await authenticationDeadline {
      do {
        return try await authenticationTransaction(client) { connection in
          let session = try await managementSession(token: token, party: party, on: connection)
          let rows = try await authQuery(AuthQueries.listManagedCredentials(userID: session.userID), on: connection)
          var result: [ManagedPasskey] = []
          for try await row in rows {
            let value = try AuthQueries.ListManagedCredentialsRow(row: row)
            guard result.count < 10 else { throw AuthenticationError.unavailable }
            result.append(.init(credentialID: authEncode(value.id), createdAt: value.createdAt, lastUsedAt: value.lastUsedAt, isCurrentSessionCredential: value.id == session.credentialID))
          }
          return result
        }
      } catch { throw authError(error) }
    }
  }

  public func beginAddition(token: AuthSessionToken, csrfToken: String) async throws -> PasskeyOptions {
    try await begin(action: .add, target: nil, token: token, csrfToken: csrfToken)
  }
  public func beginRevocation(credentialID: String, token: AuthSessionToken, csrfToken: String) async throws -> PasskeyOptions {
    let target = try authDecode(credentialID)
    return try await begin(action: .revoke, target: target, token: token, csrfToken: csrfToken)
  }

  private func begin(action: ManagementAction, target: Data?, token: AuthSessionToken, csrfToken: String) async throws -> PasskeyOptions {
    try token.verifyCSRF(csrfToken)
    return try await authenticationDeadline {
      do {
        return try await authenticationTransaction(client) { connection in
          let session = try await managementSession(token: token, party: party, on: connection)
          let ids = try await activeIDs(session.userID, on: connection)
          if action == .add { guard ids.count < 10 else { throw AuthenticationError.rejected } }
          else { guard let target, ids.count > 1, ids.contains(target) else { throw AuthenticationError.rejected } }
          let id = UUID(), nonce = authRandomBytes()
          _ = try await authQuery(AuthQueries.createManagementIntent(id: id, userID: session.userID, tokenHash: token.digest, rpID: party.id, origin: party.origin, action: action.rawValue, target: target, nonce: nonce), on: connection).collect()
          let allowed = ids.filter { $0 != target }
          return .init(challengeID: id, optionsJSON: try requestOptions(nonce: nonce, ids: allowed))
        }
      } catch { throw authError(error) }
    }
  }

  public func authorizeAddition(challengeID: UUID, credentialJSON: Data, token: AuthSessionToken, csrfToken: String) async throws -> PasskeyOptions {
    try token.verifyCSRF(csrfToken)
    return try await authenticationDeadline {
      do {
        guard let assertionClient, assertionClient.matches(client) else { throw AuthenticationError.unavailable }
        let intent = try await spend(id: challengeID, action: .add, registration: false, token: token)
        return try await assertionClient.transaction { connection in
          let session = try await managementSession(token: token, party: party, lock: .verification, on: connection)
          guard session.userID == intent.userID else { throw AuthenticationError.rejected }
          let proof = try await assertion(credentialJSON, intent: intent, on: connection)
          try await validateSpentIntent(challengeID, token: token, on: connection)
          _ = try await managementSession(token: token, party: party, lock: .verification, on: connection)
          let nonce = authRandomBytes()
          let rows = try await authQuery(AuthQueries.authorizeAddition(credentialID: proof.credentialID, nonce: nonce, challengeID: challengeID, userID: session.userID, tokenHash: token.digest), on: connection)
          var updated = false
          for try await row in rows { _ = try AuthQueries.AuthorizeAdditionRow(row: row); updated = true }
          guard updated else { throw AuthenticationError.rejected }
          let ids = try await activeIDs(session.userID, on: connection)
          guard ids.count < 10 else { throw AuthenticationError.rejected }
          return .init(challengeID: challengeID, optionsJSON: try creationOptions(nonce: nonce, handle: session.handle, ids: ids))
        }
      } catch { throw authError(error) }
    }
  }

  public func finishAddition(challengeID: UUID, credentialJSON: Data, token: AuthSessionToken, csrfToken: String) async throws {
    try token.verifyCSRF(csrfToken)
    try await authenticationDeadline {
      do {
        let intent = try await spend(id: challengeID, action: .add, registration: true, token: token)
        let proof = try await verifier.verifyRegistration(credentialJSON: credentialJSON, challenge: intent.challenge) { id in
          try await authenticationConnection(client) { connection in
            let rows = try await authQuery(AuthQueries.credentialAvailability(id: id), on: connection)
            for try await row in rows {
              return try AuthQueries.CredentialAvailabilityRow(row: row).credentialCount == 0
            }
            return false
          }
        }
        try await authenticationTransaction(client) { connection in
          let session = try await managementSession(token: token, party: party, on: connection)
          let ids = try await activeIDs(session.userID, on: connection)
          guard session.userID == intent.userID, let authorizer = intent.authorizer, ids.contains(authorizer), ids.count < 10 else { throw AuthenticationError.rejected }
          try await validateSpentIntent(challengeID, token: token, on: connection)
          _ = try await managementSession(token: token, party: party, on: connection)
          _ = try await authQuery(AuthQueries.registerAdditionalCredential(credentialID: proof.credentialID, userID: session.userID, handle: session.handle, publicKeyCOSE: proof.publicKeyCOSE, signCount: Int64(proof.signCount), backupEligible: proof.backupEligible, isBackedUp: proof.isBackedUp), on: connection).collect()
          try await lockAccountSessions(session.userID, on: connection)
          try await validateSpentIntent(challengeID, token: token, on: connection)
          _ = try await managementSession(token: token, party: party, on: connection)
          _ = try await authQuery(AuthQueries.revokeAllSessions(userID: session.userID), on: connection).collect()
        }
      } catch { throw authError(error) }
    }
  }

  public func finishRevocation(challengeID: UUID, credentialJSON: Data, token: AuthSessionToken, csrfToken: String) async throws {
    try token.verifyCSRF(csrfToken)
    try await authenticationDeadline {
      do {
        guard let assertionClient, assertionClient.matches(client) else { throw AuthenticationError.unavailable }
        let intent = try await spend(id: challengeID, action: .revoke, registration: false, token: token)
        try await assertionClient.transaction { connection in
          let session = try await managementSession(token: token, party: party, lock: .verification, on: connection)
          let ids = try await activeIDs(session.userID, on: connection)
          guard session.userID == intent.userID, let target = intent.target, ids.count > 1, ids.contains(target) else { throw AuthenticationError.rejected }
          let targets = try await authQuery(AuthQueries.lockRevocationTarget(userID: session.userID, target: target), on: connection)
          var targetActive = false
          for try await row in targets { _ = try AuthQueries.LockRevocationTargetRow(row: row); targetActive = true }
          guard targetActive else { throw AuthenticationError.rejected }
          let proof = try await assertion(credentialJSON, intent: intent, on: connection)
          guard proof.credentialID != target, try await activeIDs(session.userID, on: connection).count > 1 else { throw AuthenticationError.rejected }
          try await lockAccountSessions(session.userID, on: connection)
          try await validateSpentIntent(challengeID, token: token, on: connection)
          _ = try await managementSession(token: token, party: party, lock: .verification, on: connection)
          _ = try await authQuery(AuthQueries.revokeCredential(userID: session.userID, target: target), on: connection).collect()
          _ = try await authQuery(AuthQueries.recordRevocationAuthorizer(credentialID: proof.credentialID, challengeID: challengeID), on: connection).collect()
          _ = try await authQuery(AuthQueries.revokeAllSessions(userID: session.userID), on: connection).collect()
        }
      } catch { throw authError(error) }
    }
  }

  // Commit the spend in its own transaction before crypto; later rollback must not
  // turn a signed or rejected management ceremony into a reusable grant.
  private func spend(id: UUID, action: ManagementAction, registration: Bool, token: AuthSessionToken) async throws -> ManagementIntent {
    try await authenticationTransaction(client) { connection in
      if !registration {
        guard let assertionClient else { throw AuthenticationError.unavailable }
        try await assertionClient.checkApplication(on: connection)
      }
      let session = try await managementSession(token: token, party: party, on: connection)
      let rows: PostgresRowSequence
      if registration {
        rows = try await authQuery(AuthQueries.spendRegistrationIntent(id: id, userID: session.userID, tokenHash: token.digest, action: action.rawValue, rpID: party.id, origin: party.origin), on: connection)
      } else {
        rows = try await authQuery(AuthQueries.spendAssertionIntent(id: id, userID: session.userID, tokenHash: token.digest, action: action.rawValue, rpID: party.id, origin: party.origin), on: connection)
      }
      for try await row in rows {
        if registration {
          let value = try AuthQueries.SpendRegistrationIntentRow(row: row)
          guard let nonce = value.registrationChallenge else { throw AuthenticationError.rejected }
          return .init(userID: value.userID, challenge: nonce, target: value.targetCredentialID, authorizer: value.authorizationCredentialID)
        }
        let value = try AuthQueries.SpendAssertionIntentRow(row: row)
        return .init(userID: value.userID, challenge: value.challenge, target: value.targetCredentialID, authorizer: value.authorizationCredentialID)
      }
      throw AuthenticationError.rejected
    }
  }

  private func assertion(_ data: Data, intent: ManagementIntent, on connection: PostgresConnection) async throws -> VerifiedPasskeyAssertion {
    guard data.count <= 65_536 else { throw AuthenticationError.invalidInput }
    let id: Data
    do { id = try authDecode(JSONDecoder().decode(ManagementCredentialReference.self, from: data).id) }
    catch { throw AuthenticationError.invalidInput }
    let rows = try await authQuery(AuthQueries.assertionCredential(userID: intent.userID, id: id), on: connection)
    for try await row in rows {
      let value = try AuthQueries.AssertionCredentialRow(row: row)
      guard let counter = UInt32(exactly: value.signCount) else { throw AuthenticationError.rejected }
      let proof = try verifier.verifyAccountBoundAssertion(credentialJSON: data, challenge: intent.challenge, storedCredential: .init(credentialID: id, userHandle: value.userHandle, publicKeyCOSE: value.publicKeyCOSE, signCount: counter, backupEligible: value.backupEligible))
      _ = try await authQuery(AuthQueries.updateAssertionCredential(newSignCount: Int64(proof.newSignCount), isBackedUp: proof.isBackedUp, id: id, userID: intent.userID), on: connection).collect()
      return proof
    }
    throw AuthenticationError.rejected
  }
  private func activeIDs(_ userID: UUID, on connection: PostgresConnection) async throws -> [Data] {
    let rows = try await authQuery(AuthQueries.activeCredentials(userID: userID), on: connection)
    var ids: [Data] = []
    for try await row in rows { ids.append(try AuthQueries.ActiveCredentialsRow(row: row).id) }
    return ids
  }
  private func validateSpentIntent(_ id: UUID, token: AuthSessionToken, on connection: PostgresConnection) async throws {
    let rows = try await authQuery(AuthQueries.validateSpentIntent(id: id, tokenHash: token.digest, rpID: party.id, origin: party.origin), on: connection)
    for try await row in rows { _ = try AuthQueries.ValidateSpentIntentRow(row: row); return }
    throw AuthenticationError.rejected
  }
  private func requestOptions(nonce: Data, ids: [Data]) throws -> Data {
    var options = try verifier.authenticationOptions(challenge: nonce)
    options.allowCredentials = ids.map { .init(id: Array($0)) }
    return try JSONEncoder().encode(options)
  }
  private func creationOptions(nonce: Data, handle: Data, ids: [Data]) throws -> Data {
    // The pinned upstream model omits excludeCredentials. Keep the library's
    // encoding intact until its typed model supports this field (Issue #49).
    try JSONEncoder().encode(CreationOptionsWithExclusions(
      base: verifier.registrationOptions(challenge: nonce, userHandle: handle),
      excludeCredentials: ids.map { .init(id: Array($0)) }))
  }
}
private struct ManagementCredentialReference: Decodable { let id: String }

private struct CreationOptionsWithExclusions: Encodable {
  let base: PublicKeyCredentialCreationOptions
  let excludeCredentials: [PublicKeyCredentialDescriptor]
  enum CodingKeys: String, CodingKey { case excludeCredentials }
  func encode(to encoder: any Encoder) throws {
    try base.encode(to: encoder)
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(excludeCredentials, forKey: .excludeCredentials)
  }
}
