package import Foundation
package import PostgresNIO

package struct WorkspaceLinkHandoff: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  package let intentID: UUID
  package let userID: UUID

  fileprivate init(intentID: UUID, userID: UUID) {
    self.intentID = intentID
    self.userID = userID
  }

  package var description: String { "WorkspaceLinkHandoff(<redacted>)" }
  package var debugDescription: String { description }
}

package struct WorkspaceLinkService: Sendable {
  private let client: PostgresClient
  private let assertions: PasskeyAssertionClient
  private let party: LocalPasskeyRelyingParty
  private let verifier: LivePasskeyVerifier

  package init(
    client: PostgresClient, relyingParty: LocalPasskeyRelyingParty,
    assertionClient: PasskeyAssertionClient?
  ) throws {
    guard relyingParty == .staff else { throw AuthenticationError.rejected }
    guard let assertionClient, assertionClient.matches(client) else {
      throw AuthenticationError.unavailable
    }
    self.client = client
    self.assertions = assertionClient
    self.party = relyingParty
    self.verifier = .init(scope: relyingParty.scope)
  }

  package func begin(token: AuthSessionToken, csrfToken: String) async throws -> PasskeyOptions {
    try token.verifyCSRF(csrfToken)
    return try await authenticationDeadline {
      do {
        return try await authenticationTransaction(client) { connection in
          try await assertions.checkApplication(on: connection)
          let link = try await Link(id: UUID(), token: token, party: party, lock: .application, on: connection)
          try await link.lockCredentials(signingKey: link.sessionKey, on: connection)
          let ids = try await activeCredentialIDs(link.userID, on: connection)
          guard (1...10).contains(ids.count), ids.contains(link.sessionKey) else {
            throw AuthenticationError.rejected
          }
          let nonce = authRandomBytes()
          let options = try verifier.requestOptions(nonce: nonce, ids: ids)
          try await link.append(
            AuthQueries.createWorkspaceLink(
              intentID: link.id, rpID: party.id, nonce: nonce, userID: link.userID,
              tokenHash: link.sessionHash, origin: party.origin),
            signingKey: link.sessionKey, on: connection)
          return .init(challengeID: link.id, optionsJSON: options)
        }
      } catch { throw authError(error) }
    }
  }

  package func authorize(
    challengeID: UUID, credentialJSON: Data, token: AuthSessionToken, csrfToken: String
  ) async throws {
    try token.verifyCSRF(csrfToken)
    try await authenticationDeadline {
      do {
        // A rejected or malformed assertion must not leave a reusable challenge.
        let owner = try await authenticationTransaction(client) { connection in
          try await assertions.checkApplication(on: connection)
          let link = try await Link(
            id: challengeID, token: token, party: party, lock: .application, on: connection)
          try await link.lockCredentials(signingKey: link.sessionKey, on: connection)
          try await link.append(
            AuthQueries.spendWorkspaceLink(
              intentID: link.id, userID: link.userID, tokenHash: link.sessionHash,
              origin: party.origin, rpID: party.id),
            signingKey: link.sessionKey, on: connection)
          return link.userID
        }
        let assertion = try AccountBoundAssertion(credentialJSON)
        try await assertions.transaction { connection in
          let link = try await Link(
            id: challengeID, token: token, party: party, lock: .verification, on: connection)
          guard link.userID == owner else { throw AuthenticationError.rejected }
          try await link.lockCredentials(signingKey: assertion.credentialID, on: connection)
          let challenge = try await link.spentChallenge(on: connection)
          let proof = try await assertion.verify(
            with: verifier, userID: owner, challenge: challenge, on: connection)
          try await link.append(
            AuthQueries.authorizeWorkspaceLink(
              signingKey: proof.credentialID, intentID: link.id, userID: owner,
              tokenHash: link.sessionHash, origin: party.origin, rpID: party.id),
            signingKey: proof.credentialID, on: connection)
        }
      } catch { throw authError(error) }
    }
  }

  package func handoff(
    challengeID: UUID, token: AuthSessionToken, csrfToken: String
  ) async throws -> WorkspaceLinkHandoff {
    try token.verifyCSRF(csrfToken)
    return try await authenticationDeadline {
      do {
        return try await authenticationTransaction(client) { connection in
          try await assertions.checkApplication(on: connection)
          let link = try await Link(
            id: challengeID, token: token, party: party, lock: .application, on: connection)
          let signingKey = try await link.signer(on: connection)
          try await link.lockCredentials(signingKey: signingKey, on: connection)
          try await link.append(
            AuthQueries.handOffWorkspaceLink(
              intentID: link.id, userID: link.userID, tokenHash: link.sessionHash,
              origin: party.origin, rpID: party.id, signingKey: signingKey),
            signingKey: signingKey, on: connection)
          return WorkspaceLinkHandoff(intentID: link.id, userID: link.userID)
        }
      } catch { throw authError(error) }
    }
  }

  private struct Link {
    let id: UUID
    let userID: UUID
    let sessionKey: Data
    let sessionHash: Data
    let party: LocalPasskeyRelyingParty

    init(
      id: UUID, token: AuthSessionToken, party: LocalPasskeyRelyingParty, lock: AccountLock,
      on connection: PostgresConnection
    ) async throws {
      let session = try await managementSession(token: token, party: party, lock: lock, on: connection)
      self.id = id
      self.userID = session.userID
      self.sessionKey = session.credentialID
      self.sessionHash = token.digest
      self.party = party
    }

    func lockCredentials(signingKey: Data, on connection: PostgresConnection) async throws {
      let rows = try await authQuery(
        AuthQueries.lockWorkspaceLinkCredentials(
          userID: userID, sessionKey: sessionKey, signingKey: signingKey), on: connection
      ).collect()
      let locked = try rows.map { try AuthQueries.LockWorkspaceLinkCredentialsRow(row: $0).id }
      guard Set(locked) == Set([sessionKey, signingKey]) else { throw AuthenticationError.rejected }
    }

    func signer(on connection: PostgresConnection) async throws -> Data {
      let rows = try await authQuery(
        AuthQueries.workspaceLinkSigner(
          intentID: id, userID: userID, tokenHash: sessionHash, origin: party.origin, rpID: party.id),
        on: connection
      ).collect()
      guard rows.count == 1 else { throw AuthenticationError.rejected }
      return try AuthQueries.WorkspaceLinkSignerRow(row: rows[0]).credentialID
    }

    func spentChallenge(on connection: PostgresConnection) async throws -> Data {
      let rows = try await authQuery(
        AuthQueries.spentWorkspaceChallenge(
          intentID: id, userID: userID, tokenHash: sessionHash, origin: party.origin, rpID: party.id),
        on: connection
      ).collect()
      guard rows.count == 1 else { throw AuthenticationError.rejected }
      return try AuthQueries.SpentWorkspaceChallengeRow(row: rows[0]).challenge
    }

    func append(_ insert: PostgresQuery, signingKey: Data, on connection: PostgresConnection) async throws {
      let inserted = try await authQuery(insert, on: connection).collect()
      guard inserted.count == 1 else { throw AuthenticationError.rejected }
      // A unique-key wait can outlive the intent. Keep the DB sample as exact
      // microseconds so the next statement can also reject a clock reversal.
      let written = try AuthQueries.CreateWorkspaceLinkRow(row: inserted[0]).writtenUs
      let rows = try await authQuery(
        AuthQueries.validateWorkspaceLink(
          signingKey: signingKey, intentID: id, userID: userID, tokenHash: sessionHash,
          origin: party.origin, rpID: party.id, sessionKey: sessionKey, writtenUs: written),
        on: connection
      ).collect()
      guard rows.count == 1 else { throw AuthenticationError.rejected }
    }
  }
}
