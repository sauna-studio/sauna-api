import Crypto
public import Foundation
import Logging
public import PostgresNIO

public enum PasskeyChallengeError: Error, Equatable, CustomStringConvertible {
  case invalidInput
  case notAvailable
  case unavailable
  public var description: String {
    switch self {
    case .invalidInput: "The passkey request is invalid."
    case .notAvailable: "The passkey request is not available."
    case .unavailable: "The passkey service is unavailable."
    }
  }
}

/// Local origins are explicit. Production RP/origin configuration is separate work.
public enum LocalPasskeyRelyingParty: Sendable {
  case customer, staff
  public var id: String { "localhost" }
  public var origin: String {
    switch self {
    case .customer: "http://localhost:5173"
    case .staff: "http://localhost:5174"
    }
  }
}

public enum PasskeyPurpose: String, Sendable {
  case registration, authentication
}

/// An independent browser-flow secret, not an authenticated session token.
/// Only its digest is persisted. A future HTTP adapter must use a private cookie.
public struct PasskeyFlowBinding: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  fileprivate let bytes: Data
  public static func generate() -> Self { Self(bytes: secureRandomBytes()) }
  private init(bytes: Data) { self.bytes = bytes }
  public init(encoded: String) throws {
    guard encoded.utf8.count == 43,
      encoded.utf8.allSatisfy({
        (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
          || $0 == 95
      }),
      let bytes = Data(
        base64Encoded: encoded.replacing("-", with: "+").replacing("_", with: "/") + "="),
      bytes.count == 32
    else { throw PasskeyChallengeError.invalidInput }
    self.bytes = bytes
    guard self.encoded == encoded else { throw PasskeyChallengeError.invalidInput }
  }
  public var encoded: String {
    bytes.base64EncodedString().replacing("+", with: "-").replacing(
      "/", with: "_"
    ).replacing("=", with: "")
  }
  fileprivate var digest: Data { Data(SHA256.hash(data: bytes)) }
  public var description: String { "PasskeyFlowBinding(<redacted>)" }
  public var debugDescription: String { description }
}

private func secureRandomBytes() -> Data {
  var generator = SystemRandomNumberGenerator()
  return Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
}

/// A nonce for later WebAuthn verification. Consuming it does not authenticate anyone.
public struct StoredPasskeyChallenge: Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  public let id: UUID
  public let challenge: Data
  public let expiresAt: Date
  public var description: String { "StoredPasskeyChallenge(<redacted>)" }
  public var debugDescription: String { description }
}

public struct PasskeyChallengeStore: Sendable {
  private enum Executor: Sendable {
    case client(PostgresClient)
    case connection(PostgresConnection)
  }
  private let executor: Executor
  private let relyingParty: LocalPasskeyRelyingParty
  public init(client: PostgresClient, relyingParty: LocalPasskeyRelyingParty) {
    self.executor = .client(client)
    self.relyingParty = relyingParty
  }
  // Transaction-pinned integration tests only; no escaped borrowed connection API.
  init(connection: PostgresConnection, relyingParty: LocalPasskeyRelyingParty) {
    self.executor = .connection(connection)
    self.relyingParty = relyingParty
  }

  public func issue(
    purpose: PasskeyPurpose, binding: PasskeyFlowBinding, ttlMilliseconds: Int = 300_000
  ) async throws -> StoredPasskeyChallenge {
    guard (1...300_000).contains(ttlMilliseconds) else { throw PasskeyChallengeError.invalidInput }
    let id = UUID()
    let nonce = secureRandomBytes()
    do {
      return try await execute { connection in
        let rows = try await connection.query(
          AuthQueries.issueChallenge(id: id, nonce: nonce, bindingHash: binding.digest, rpID: relyingParty.id, origin: relyingParty.origin, purpose: purpose.rawValue, ttlMilliseconds: Double(ttlMilliseconds)), logger: authLogger)
        for try await row in rows {
          let value = try AuthQueries.IssueChallengeRow(row: row)
          return .init(id: value.id, challenge: value.challenge, expiresAt: value.expiresAt)
        }
        throw PasskeyChallengeError.unavailable
      }
    } catch { throw mapped(error) }
  }

  /// Single-statement compare-and-consume. Call before cryptographic verification;
  /// a failed verification must not restore a spent challenge.
  public func consume(id: UUID, purpose: PasskeyPurpose, binding: PasskeyFlowBinding) async throws
    -> StoredPasskeyChallenge
  {
    do {
      return try await execute { connection in
        let rows = try await connection.query(
          AuthQueries.consumeChallenge(bindingHash: binding.digest, rpID: relyingParty.id, origin: relyingParty.origin, purpose: purpose.rawValue, id: id), logger: authLogger)
        for try await row in rows {
          let value = try AuthQueries.ConsumeChallengeRow(row: row)
          return .init(id: value.id, challenge: value.challenge, expiresAt: value.expiresAt)
        }
        throw PasskeyChallengeError.notAvailable
      }
    } catch { throw mapped(error) }
  }

  private func execute<Value: Sendable>(
    _ operation: @escaping @concurrent @Sendable (PostgresConnection) async throws -> Value
  ) async throws -> Value {
    switch executor {
    case .client(let client): try await authenticationConnection(client, operation: operation)
    case .connection(let connection): try await operation(connection)
    }
  }
  private func mapped(_ error: any Error) -> any Error {
    if error is CancellationError || Task.isCancelled { return CancellationError() }
    if let error = error as? PasskeyChallengeError { return error }
    return PasskeyChallengeError.unavailable
  }
}
