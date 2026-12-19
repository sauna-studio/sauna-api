package import PostgresNIO

/// Only the database configuration can supply the pair used for login or account reauthentication.
public struct PasskeyAssertionClient: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  private let application: PostgresClient
  package let pool: PostgresClient
  private let database: String
  private let runID: String

  public var description: String { "PasskeyAssertionClient(<redacted>)" }
  public var debugDescription: String { description }

  package init(application: PostgresClient, pool: PostgresClient, database: String, runID: String) {
    self.application = application
    self.pool = pool
    self.database = database
    self.runID = runID
  }

  func matches(_ client: PostgresClient) -> Bool {
    application === client && pool !== client
  }

  func checkApplication(on connection: PostgresConnection) async throws {
    try await check("sauna_app", on: connection)
  }

  package func verifyConnections() async throws {
    try await authenticationDeadline {
      try await authenticationConnection(application) { connection in try await checkApplication(on: connection) }
      try await authenticationConnection(pool) { connection in try await check("sauna_assertion", on: connection) }
    }
    try Task.checkCancellation()
  }

  private func check(_ login: String, on connection: PostgresConnection) async throws {
    let rows = try await authQuery(
      AuthQueries.checkPasskeyConnection(login: login, databaseName: database, runID: runID),
      on: connection
    ).collect()
    guard rows.count == 1 else { throw AuthenticationError.unavailable }
  }

  func transaction<Value: Sendable>(
    _ operation: @escaping @concurrent @Sendable (PostgresConnection) async throws -> Value
  ) async throws -> Value {
    try await authenticationTransaction(pool) { connection in
      try await check("sauna_assertion", on: connection)
      return try await operation(connection)
    }
  }
}
