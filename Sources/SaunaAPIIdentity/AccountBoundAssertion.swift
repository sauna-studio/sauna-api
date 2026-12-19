import Foundation
import PostgresNIO
import WebAuthn

func activeCredentialIDs(_ userID: UUID, on connection: PostgresConnection) async throws -> [Data] {
  let rows = try await authQuery(AuthQueries.activeCredentials(userID: userID), on: connection)
  var ids: [Data] = []
  for try await row in rows { ids.append(try AuthQueries.ActiveCredentialsRow(row: row).id) }
  return ids
}

extension LivePasskeyVerifier {
  func requestOptions(nonce: Data, ids: [Data]) throws -> Data {
    var options = try authenticationOptions(challenge: nonce)
    options.allowCredentials = ids.map { .init(id: Array($0)) }
    return try JSONEncoder().encode(options)
  }
}

struct AccountBoundAssertion: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  private struct Reference: Decodable { let id: String }

  private let data: Data
  let credentialID: Data

  var description: String { "AccountBoundAssertion(<redacted>)" }
  var debugDescription: String { description }

  init(_ data: Data) throws {
    guard data.count <= 65_536 else { throw AuthenticationError.invalidInput }
    self.data = data
    do { credentialID = try authDecode(JSONDecoder().decode(Reference.self, from: data).id) }
    catch { throw AuthenticationError.invalidInput }
  }

  func verify(
    with verifier: LivePasskeyVerifier, userID: UUID, challenge: Data, on connection: PostgresConnection
  ) async throws -> VerifiedPasskeyAssertion {
    let rows = try await authQuery(
      AuthQueries.assertionCredential(userID: userID, id: credentialID), on: connection
    ).collect()
    guard rows.count == 1 else { throw AuthenticationError.rejected }
    let value = try AuthQueries.AssertionCredentialRow(row: rows[0])
    guard let counter = UInt32(exactly: value.signCount) else { throw AuthenticationError.rejected }
    let proof = try verifier.verifyAccountBoundAssertion(
      credentialJSON: data, challenge: challenge,
      storedCredential: .init(
        credentialID: credentialID, userHandle: value.userHandle, publicKeyCOSE: value.publicKeyCOSE,
        signCount: counter, backupEligible: value.backupEligible))
    _ = try await authQuery(
      AuthQueries.updateAssertionCredential(
        newSignCount: Int64(proof.newSignCount), isBackedUp: proof.isBackedUp, id: credentialID,
        userID: userID), on: connection
    ).collect()
    return proof
  }
}
