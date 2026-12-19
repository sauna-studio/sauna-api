package import PostgresNIO

package struct PasskeyRequestLimiter: Sendable {
  private let client: PostgresClient

  package init(client: PostgresClient) {
    self.client = client
  }

  // The count must survive a later failure of the ceremony, including a rejected signature.
  package func admit(_ party: LocalPasskeyRelyingParty) async throws -> Bool {
    let profile = switch party {
    case .customer: "customer"
    case .staff: "staff"
    }
    do {
      return try await authenticationDeadline {
        try await authenticationTransaction(client) { connection in
          _ = try await authQuery(AuthQueries.boundPasskeyWindowLockWait(), on: connection).collect()
          _ = try await authQuery(AuthQueries.ensurePasskeyWindow(profile: profile), on: connection).collect()
          let locked = try await authQuery(AuthQueries.lockPasskeyWindow(profile: profile), on: connection).collect()
          guard locked.count == 1 else { throw AuthenticationError.unavailable }
          // An insert or a row lock can wait past the end of a window. Sample the clock afterwards.
          let rows = try await authQuery(AuthQueries.countPasskeyRequest(profile: profile), on: connection).collect()
          guard rows.count <= 1 else { throw AuthenticationError.unavailable }
          return !rows.isEmpty
        }
      }
    } catch { throw authError(error) }
  }
}
