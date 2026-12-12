package import PostgresNIO

package struct PasskeyChallengeRetention: Sendable {
  private let client: PostgresClient
  private let afterIntentDeletion: @Sendable () async throws -> Void

  package init(client: PostgresClient) {
    self.client = client
    self.afterIntentDeletion = {}
  }

  init(client: PostgresClient, afterIntentDeletion: @escaping @Sendable () async throws -> Void) {
    self.client = client
    self.afterIntentDeletion = afterIntentDeletion
  }

  // Until a deployment policy exists, checking the leased connection here
  // also covers a pool reconnect after the initial fixture check (API #10).
  static func requireDisposableDatabase(_ connection: PostgresConnection) async throws {
    let marker = try await authQuery(AuthQueries.checkChallengeCleanupDatabase(), on: connection).collect()
    guard marker.count == 1 else { throw AuthenticationError.unavailable }
  }

  // Rows locked by a registration or another cleanup are skipped. An empty
  // batch does not mean that every expired challenge has been removed.
  package func removeBatch() async throws -> Int {
    do {
      return try await authenticationDeadline {
        try await authenticationTransaction(client) { connection in
          try await Self.requireDisposableDatabase(connection)
          _ = try await authQuery(AuthQueries.boundChallengeCleanupLockWait(), on: connection).collect()
          let rows = try await authQuery(AuthQueries.lockRetiredChallenges(), on: connection).collect()
          for row in rows {
            let id = try AuthQueries.LockRetiredChallengesRow(row: row).id
            _ = try await authQuery(AuthQueries.deleteRegistrationIntent(challengeID: id), on: connection).collect()
            try await afterIntentDeletion()
            let removed = try await authQuery(
              AuthQueries.deleteRetiredChallenge(challengeID: id), on: connection
            ).collect()
            // If the DB clock moved back, rolling back also restores the intent.
            guard removed.count == 1 else { throw AuthenticationError.unavailable }
          }
          return rows.count
        }
      }
    } catch { throw authError(error) }
  }
}
