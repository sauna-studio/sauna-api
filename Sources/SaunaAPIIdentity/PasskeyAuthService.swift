public import Foundation
public import PostgresNIO

public struct PasskeyOptions: Sendable {
  public let challengeID: UUID
  public let optionsJSON: Data
}

/// Anonymous registration creates a new account only; it cannot select an existing
/// user or issue a session. A signed, UV assertion is required for every login.
public struct PasskeyAuthService: Sendable {
  private let client: PostgresClient
  private let assertionClient: PasskeyAssertionClient?
  private let relyingParty: LocalPasskeyRelyingParty
  private let verifier: any PasskeyVerifying
  public init(client: PostgresClient, relyingParty: LocalPasskeyRelyingParty, assertionClient: PasskeyAssertionClient? = nil) throws {
    self.init(client: client, relyingParty: relyingParty, assertionClient: assertionClient,
              verifier: LivePasskeyVerifier(scope: relyingParty.scope))
  }
  // Tests may inject doubles; production HTTP cannot choose a verifier.
  init(
    client: PostgresClient, relyingParty: LocalPasskeyRelyingParty, assertionClient: PasskeyAssertionClient?,
    verifier: any PasskeyVerifying
  ) {
    self.client = client
    self.assertionClient = assertionClient
    self.relyingParty = relyingParty
    self.verifier = verifier
  }

  public func beginRegistration(binding: PasskeyFlowBinding) async throws -> PasskeyOptions {
    try await authenticationDeadline { try await beginRegistrationOperation(binding: binding) }
  }
  public func finishRegistration(
    challengeID: UUID, binding: PasskeyFlowBinding, credentialJSON: Data
  ) async throws {
    try await authenticationDeadline {
      try await finishRegistrationOperation(
        challengeID: challengeID, binding: binding, credentialJSON: credentialJSON)
    }
  }
  public func beginAuthentication(binding: PasskeyFlowBinding) async throws -> PasskeyOptions {
    try await authenticationDeadline { try await beginAuthenticationOperation(binding: binding) }
  }
  public func finishAuthentication(
    challengeID: UUID, binding: PasskeyFlowBinding, credentialJSON: Data,
    sessionTTLSeconds: Int = 28_800
  ) async throws -> SessionGrant {
    try await authenticationDeadline {
      try await finishAuthenticationOperation(
        challengeID: challengeID, binding: binding, credentialJSON: credentialJSON,
        sessionTTLSeconds: sessionTTLSeconds)
    }
  }

  private func beginRegistrationOperation(binding: PasskeyFlowBinding) async throws
    -> PasskeyOptions
  {
    do {
      return try await authenticationTransaction(client) { connection in
        let challenge = try await PasskeyChallengeStore(
          connection: connection, relyingParty: relyingParty
        ).issue(purpose: .registration, binding: binding)
        let userID = UUID()
        let handle = authRandomBytes()
        _ = try await authQuery(
          AuthQueries.createRegistrationIntent(id: challenge.id, userID: userID, handle: handle),
          on: connection
        ).collect()
        let options = try verifier.registrationOptions(
          challenge: challenge.challenge, userHandle: handle)
        return .init(challengeID: challenge.id, optionsJSON: try JSONEncoder().encode(options))
      }
    } catch { throw authError(error) }
  }
  private func finishRegistrationOperation(
    challengeID: UUID, binding: PasskeyFlowBinding, credentialJSON: Data
  ) async throws {
    do {
      // Autocommit this spend BEFORE verification/persistence: any later
      // failure must not roll it back into an unspent challenge.
      let challenge = try await PasskeyChallengeStore(client: client, relyingParty: relyingParty)
        .consume(id: challengeID, purpose: .registration, binding: binding)
      let proof = try await verifier.verifyRegistration(
        credentialJSON: credentialJSON, challenge: challenge.challenge
      ) { id in
        try await authenticationConnection(client) { connection in
          let rows = try await authQuery(
            AuthQueries.credentialAvailability(id: id), on: connection)
          for try await row in rows {
            return try AuthQueries.CredentialAvailabilityRow(row: row).credentialCount == 0
          }
          return false
        }
      }
      try await authenticationTransaction(client) { connection in
        let intents = try await authQuery(
          AuthQueries.lockRegistrationIntent(challengeID: challengeID),
          on: connection)
        var intent: AuthQueries.LockRegistrationIntentRow?
        for try await row in intents { intent = try .init(row: row) }
        guard let intent else { throw AuthenticationError.rejected }
        let userID = intent.userID, handle = intent.userHandle
        _ = try await authQuery(AuthQueries.createUser(userID: userID), on: connection)
          .collect()
        _ = try await authQuery(
          AuthQueries.createPasskeyAccount(userID: userID, handle: handle),
          on: connection
        ).collect()
        _ = try await authQuery(
          AuthQueries.registerCredential(credentialID: proof.credentialID, userID: userID, handle: handle, publicKeyCOSE: proof.publicKeyCOSE, signCount: Int64(proof.signCount), backupEligible: proof.backupEligible, isBackedUp: proof.isBackedUp), on: connection
        ).collect()
        _ = try await authQuery(
          AuthQueries.deleteRegistrationIntent(challengeID: challengeID),
          on: connection
        ).collect()
      }
    } catch { throw authError(error) }
  }
  private func beginAuthenticationOperation(binding: PasskeyFlowBinding) async throws
    -> PasskeyOptions
  {
    do {
      let challenge = try await PasskeyChallengeStore(client: client, relyingParty: relyingParty)
        .issue(purpose: .authentication, binding: binding)
      return .init(
        challengeID: challenge.id,
        optionsJSON: try JSONEncoder().encode(
          verifier.authenticationOptions(challenge: challenge.challenge)))
    } catch { throw authError(error) }
  }
  private func finishAuthenticationOperation(
    challengeID: UUID, binding: PasskeyFlowBinding, credentialJSON: Data,
    sessionTTLSeconds: Int = 28_800
  ) async throws -> SessionGrant {
    do {
      guard (1...86_400).contains(sessionTTLSeconds), credentialJSON.count <= 65_536 else {
        throw AuthenticationError.invalidInput
      }
      guard let assertionClient, assertionClient.matches(client) else { throw AuthenticationError.unavailable }
      let challenge = try await authenticationTransaction(client) { connection in
        try await assertionClient.checkApplication(on: connection)
        return try await PasskeyChallengeStore(connection: connection, relyingParty: relyingParty)
          .consume(id: challengeID, purpose: .authentication, binding: binding)
      }
      // This reference only locates server-stored material. The verifier
      // rechecks canonical id/rawId/userHandle against that stored record.
      let reference: CredentialReference
      do {
        reference = try JSONDecoder().decode(CredentialReference.self, from: credentialJSON)
      } catch { throw AuthenticationError.invalidInput }
      let credentialID = try authDecode(reference.id)
      return try await assertionClient.transaction { connection in
        let owners = try await authQuery(AuthQueries.credentialOwner(credentialID: credentialID), on: connection)
        var lockedUserID: UUID?
        for try await row in owners { lockedUserID = try AuthQueries.CredentialOwnerRow(row: row).userID }
        guard let lockedUserID else { throw AuthenticationError.rejected }
        // Credential management and session issuance share one account lock;
        // otherwise a concurrent login could escape a management revoke-all.
        _ = try await AccountLock.verification.acquire(lockedUserID, on: connection)
        let rows = try await authQuery(
          AuthQueries.credentialForAuthentication(userID: lockedUserID, id: credentialID), on: connection)
        var record: AuthQueries.CredentialForAuthenticationRow?
        for try await row in rows { record = try .init(row: row) }
        guard let record,
          record.userID == lockedUserID, let oldCounter = UInt32(exactly: record.signCount)
        else { throw AuthenticationError.rejected }
        let proof = try verifier.verifyAssertion(
          credentialJSON: credentialJSON, challenge: challenge.challenge,
          storedCredential: .init(
            credentialID: credentialID, userHandle: record.userHandle, publicKeyCOSE: record.publicKeyCOSE,
            signCount: oldCounter, backupEligible: record.backupEligible))
        guard proof.credentialID == credentialID, proof.backupEligible == record.backupEligible else {
          throw AuthenticationError.rejected
        }
        _ = try await authQuery(
          AuthQueries.updateLoginCredential(newSignCount: Int64(proof.newSignCount), isBackedUp: proof.isBackedUp, credentialID: credentialID),
          on: connection
        ).collect()
        return try await SessionStore.issue(
          on: connection, userID: record.userID, credentialID: credentialID, relyingParty: relyingParty,
          ttlSeconds: sessionTTLSeconds)
      }
    } catch { throw authError(error) }
  }
}
private struct CredentialReference: Decodable { let id: String }
