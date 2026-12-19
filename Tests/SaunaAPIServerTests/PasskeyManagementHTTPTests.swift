import NIOCore
import CBOR
import Crypto
import Foundation
import HTTPTypes
import HummingbirdTesting
import PostgresNIO
import SaunaAPIDatabase
import SaunaAPITestSupport
import Testing
@testable import SaunaAPIIdentity
@testable import SaunaAPIServer

private struct HTTPVirtualPasskey: Sendable {
  private let key = P256.Signing.PrivateKey()
  let id = authRandomBytes()
  var cose: Data {
    let bytes = Array(key.publicKey.x963Representation)
    return Data(CBOR.map([.unsignedInt(1): .unsignedInt(2), .unsignedInt(3): .negativeInt(6), .negativeInt(0): .unsignedInt(1), .negativeInt(1): .byteString(Array(bytes[1..<33])), .negativeInt(2): .byteString(Array(bytes[33..<65]))]).encode())
  }
  private func client(_ nonce: Data, type: String) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["type": type, "challenge": authEncode(nonce), "origin": "http://localhost:5173", "crossOrigin": false])
  }
  func assertion(_ nonce: Data, handle: Data, returnHandle: Bool = true) throws -> Data {
    let client = try client(nonce, type: "webauthn.get")
    let auth = Data(SHA256.hash(data: Data("localhost".utf8))) + Data([0x05, 0, 0, 0, 0])
    let signature = try key.signature(for: auth + Data(SHA256.hash(data: client))).derRepresentation
    return try JSONSerialization.data(withJSONObject: ["id": authEncode(id), "rawId": authEncode(id), "type": "public-key", "clientExtensionResults": [:], "response": ["clientDataJSON": authEncode(client), "authenticatorData": authEncode(auth), "signature": authEncode(signature), "userHandle": returnHandle ? authEncode(handle) as Any : NSNull()]])
  }
  func registration(_ nonce: Data) throws -> Data {
    let client = try client(nonce, type: "webauthn.create")
    let auth = Data(SHA256.hash(data: Data("localhost".utf8))) + Data([0x45, 0, 0, 0, 0]) + Data(repeating: 0, count: 16) + Data([0, UInt8(id.count)]) + id + cose
    let attestation = Data(CBOR.map([.textString("fmt"): .textString("none"), .textString("authData"): .byteString(Array(auth)), .textString("attStmt"): .map([:])]).encode())
    return try JSONSerialization.data(withJSONObject: ["id": authEncode(id), "rawId": authEncode(id), "type": "public-key", "clientExtensionResults": [:], "response": ["clientDataJSON": authEncode(client), "attestationObject": authEncode(attestation)]])
  }
}
private struct HTTPManagementOptions: Decodable {
  struct Options: Decodable { let challenge: String }
  let challengeID: UUID
  let publicKey: Options
  var nonce: Data { get throws { try authDecode(publicKey.challenge) } }
  func finish(_ credential: Data) throws -> String {
    let bytes = try JSONSerialization.data(withJSONObject: ["challengeID": challengeID.uuidString, "credentialJSON": String(decoding: credential, as: UTF8.self)])
    return String(decoding: bytes, as: UTF8.self)
  }
}

private actor HTTPManagementRecords {
  private var values: [UUID] = []
  func add(_ id: UUID) { values.append(id) }
  var ids: [UUID] { values }
}

private struct ListedCredential: Decodable {
  let credentialID: String
  let createdAtUnixSeconds: Int64
  let lastUsedAtUnixSeconds: Int64
  let isCurrentSessionCredential: Bool
}

private func matchesCredentialList(_ data: Data, pool: PostgresClient, user: UUID, expected: [Data], current: Data) async throws -> Bool {
  let entries: [ListedCredential]
  do {
    try rejectDuplicateJSONProperties(data)
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      object.count == 1, let raw = object["credentials"] as? [[String: Any]], raw.count == expected.count,
      raw.allSatisfy({ Set($0.keys) == ["credentialID", "createdAtUnixSeconds", "lastUsedAtUnixSeconds", "isCurrentSessionCredential"] }),
      let decoded = try JSONDecoder().decode([String: [ListedCredential]].self, from: data)["credentials"]
    else { return false }
    entries = decoded
  } catch {
    // Do not pass a credential response or a decoding error to a test macro.
    return false
  }
  guard Set(entries.map(\.credentialID)) == Set(expected.map { authEncode($0) }),
    entries.filter(\.isCurrentSessionCredential).map(\.credentialID) == [authEncode(current)] else { return false }
  // Both test keys have already signed in when listed, so the optional
  // last-used timestamp is present and must match that key's stored time.
  let rows = try await pool.query("""
    SELECT id,created_at,last_used_at FROM public.passkey_credentials
    WHERE user_id=\(user) AND revoked_at IS NULL
    """)
  var count = 0
  for try await (id, created, used) in rows.decode((Data, Date, Date?).self) {
    guard let entry = entries.first(where: { $0.credentialID == authEncode(id) }), let used,
      entry.createdAtUnixSeconds == Int64(created.timeIntervalSince1970),
      entry.lastUsedAtUnixSeconds == Int64(used.timeIntervalSince1970) else { return false }
    count += 1
  }
  return count == expected.count
}

struct PasskeyManagementHTTPTests {
  @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires local PostgreSQL password file"))
  func realHTTPManagementRequiresSessionAndCSRFAndClearsCookieAfterChanges() async throws {
    try await FixtureDatabase.withAuthentication { pool, assertions in
      let userID = UUID(), handle = authRandomBytes(), first = HTTPVirtualPasskey(), second = HTTPVirtualPasskey()
      let otherUser = UUID()
      let records = HTTPManagementRecords()
      func cleanup() async throws {
        _ = try await pool.query("DELETE FROM public.passkey_management_intents WHERE user_id=\(userID)").collect()
        _ = try await pool.query("DELETE FROM public.auth_sessions WHERE user_id=\(userID)").collect()
        _ = try await pool.query("DELETE FROM public.passkey_credentials WHERE user_id IN (\(userID),\(otherUser))").collect()
        _ = try await pool.query("DELETE FROM public.passkey_accounts WHERE user_id IN (\(userID),\(otherUser))").collect()
        _ = try await pool.query("DELETE FROM public.users WHERE id IN (\(userID),\(otherUser))").collect()
        for id in await records.ids { _ = try await pool.query("DELETE FROM public.webauthn_challenges WHERE id=\(id)").collect() }
      }
      do {
        for (user, accountHandle, key) in [(userID, handle, first), (otherUser, authRandomBytes(), HTTPVirtualPasskey())] {
          _ = try await pool.query("INSERT INTO public.users(id) VALUES (\(user))").collect()
          _ = try await pool.query("INSERT INTO public.passkey_accounts(user_id,user_handle) VALUES (\(user),\(accountHandle))").collect()
          _ = try await pool.query("""
            INSERT INTO public.passkey_credentials(id,user_id,user_handle,public_key_cose,sign_count,backup_eligible,is_backed_up)
            VALUES (\(key.id),\(user),\(accountHandle),\(key.cose),0,false,false)
            """).collect()
        }
        let login = try PasskeyAuthService(client: pool, relyingParty: .customer, assertionClient: assertions)
        @Sendable func signedLogin(_ key: HTTPVirtualPasskey) async throws -> SessionGrant {
          let binding = PasskeyFlowBinding.generate()
          let options = try await login.beginAuthentication(binding: binding)
          await records.add(options.challengeID)
          let payload = try JSONDecoder().decode(HTTPManagementOptions.Options.self, from: options.optionsJSON)
          return try await login.finishAuthentication(challengeID: options.challengeID, binding: binding, credentialJSON: key.assertion(authDecode(payload.challenge), handle: handle))
        }
        let grant = try await signedLogin(first)
        let app = try makeApplication(configuration: .init(), api: .init(authenticationClient: pool, assertionClient: assertions))
        try await app.test(.live) { client in
          let sessionCookie = "__Host-sauna-customer-session=" + grant.token.encoded
          let headers: HTTPFields = [.origin: "http://localhost:5173", .cookie: sessionCookie, HTTPField.Name("X-Sauna-CSRF")!: grant.session.csrfToken, .contentType: "application/json"]
          try await client.execute(uri: "/auth/passkeys", method: .get, headers: [.origin: "http://localhost:5173"]) { response in
            #expect(response.status == .unauthorized)
            #expect(response.headers[.cacheControl] == "no-store")
          }
          try await client.execute(uri: "/auth/passkeys", method: .get, headers: headers) { response in
            #expect(response.status == .ok)
            let exact = try await matchesCredentialList(Data(response.body.readableBytesView), pool: pool,
              user: userID, expected: [first.id], current: first.id)
            #expect(exact)
          }
          let paths = ["/auth/passkeys/addition/authorization/options", "/auth/passkeys/addition/authorization/finish", "/auth/passkeys/addition/finish", "/auth/passkeys/revocation/options", "/auth/passkeys/revocation/finish"]
          for path in paths {
            let value: [String: Any]
            if path.hasSuffix("/finish") { value = ["challengeID": UUID().uuidString, "credentialJSON": "{}"] }
            else if path.contains("revocation") { value = ["credentialID": authEncode(first.id)] }
            else { value = [:] }
            let validBody = String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
            try await client.execute(uri: path, method: .post, headers: [.origin: "http://localhost:5173", .cookie: sessionCookie, .contentType: "application/json"], body: .init(string: validBody)) { response in
              #expect(response.status == .badRequest)
              #expect(response.headers[.cacheControl] == "no-store")
            }
          }
          var badCSRF = headers
          badCSRF[HTTPField.Name("X-Sauna-CSRF")!] = "synthetic-private-marker"
          try await client.execute(uri: paths[0], method: .post, headers: badCSRF) { response in
            #expect(response.status == .unauthorized)
            let hidden = !String(decoding: response.body.readableBytesView, as: UTF8.self).contains("synthetic-private-marker")
            #expect(hidden)
          }
          var wrongOrigin = headers; wrongOrigin[.origin] = "http://attacker.invalid"
          try await client.execute(uri: paths[0], method: .post, headers: wrongOrigin) { response in #expect(response.status == .forbidden) }
          let stepUp = try await client.execute(uri: paths[0], method: .post, headers: headers) { response in
            #expect(response.status == .ok)
            return try JSONDecoder().decode(HTTPManagementOptions.self, from: Data(response.body.readableBytesView))
          }
          let creation = try await client.execute(uri: paths[1], method: .post, headers: headers,
            body: .init(string: stepUp.finish(first.assertion(stepUp.nonce, handle: handle, returnHandle: false)))) { response in
            #expect(response.status == .ok)
            return try JSONDecoder().decode(HTTPManagementOptions.self, from: Data(response.body.readableBytesView))
          }
          try await client.execute(uri: paths[2], method: .post, headers: headers,
            body: .init(string: creation.finish(second.registration(creation.nonce)))) { response in
            #expect(response.status == .noContent)
            let cleared = response.headers[.setCookie]?.contains("Max-Age=0") == true
            #expect(cleared)
          }
          try await client.execute(uri: "/auth/passkeys", method: .get, headers: headers) { response in #expect(response.status == .unauthorized) }
          let secondGrant = try await signedLogin(second)
          let fresh: HTTPFields = [.origin: "http://localhost:5173", .cookie: "__Host-sauna-customer-session=" + secondGrant.token.encoded, HTTPField.Name("X-Sauna-CSRF")!: secondGrant.session.csrfToken, .contentType: "application/json"]
          try await client.execute(uri: "/auth/passkeys", method: .get, headers: fresh) { response in
            #expect(response.status == .ok)
            let exact = try await matchesCredentialList(Data(response.body.readableBytesView), pool: pool,
              user: userID, expected: [first.id, second.id], current: second.id)
            #expect(exact)
          }
          let target = String(decoding: try JSONSerialization.data(withJSONObject: ["credentialID": authEncode(first.id)]), as: UTF8.self)
          let removal = try await client.execute(uri: paths[3], method: .post, headers: fresh, body: .init(string: target)) { response in
            #expect(response.status == .ok)
            return try JSONDecoder().decode(HTTPManagementOptions.self, from: Data(response.body.readableBytesView))
          }
          try await client.execute(uri: paths[4], method: .post, headers: fresh,
            body: .init(string: removal.finish(second.assertion(removal.nonce, handle: handle, returnHandle: false)))) { response in
            #expect(response.status == .noContent)
            let cleared = response.headers[.setCookie]?.contains("Max-Age=0") == true
            #expect(cleared)
          }
        }
        try await cleanup()
      } catch { try await cleanup(); throw error }
    }
  }
}

private struct HTTPSignedSession: Decodable, Equatable {
  let userID: UUID
  let csrfToken: String
  let expiresAtUnixSeconds: Int64
}

extension AuthenticationHTTPTests {
  @Test(.enabled(if: FixtureDatabase.isTarget(ProcessInfo.processInfo.environment),
                 "Requires the isolated PostgreSQL integration fixture"))
  func signedLoginRequiresVerificationAndIssuesOneUsableSession() async throws {
    try await FixtureDatabase.withAuthentication { pool, assertions in
      let user = UUID(), handle = authRandomBytes(), key = HTTPVirtualPasskey()
      let auth = try PasskeyAuthService(client: pool, relyingParty: .customer)
      let binding = PasskeyFlowBinding.generate()
      let request = try await auth.beginAuthentication(binding: binding)
      func cleanup() async throws {
        _ = try await pool.query("DELETE FROM public.auth_sessions WHERE user_id=\(user)").collect()
        _ = try await pool.query("DELETE FROM public.passkey_credentials WHERE user_id=\(user)").collect()
        _ = try await pool.query("DELETE FROM public.passkey_accounts WHERE user_id=\(user)").collect()
        _ = try await pool.query("DELETE FROM public.users WHERE id=\(user)").collect()
        _ = try await pool.query("DELETE FROM public.webauthn_challenges WHERE id=\(request.challengeID)").collect()
      }
      do {
        _ = try await pool.query("INSERT INTO public.users(id) VALUES (\(user))").collect()
        _ = try await pool.query("INSERT INTO public.passkey_accounts(user_id,user_handle) VALUES (\(user),\(handle))").collect()
        _ = try await pool.query("""
          INSERT INTO public.passkey_credentials(id,user_id,user_handle,public_key_cose,sign_count,backup_eligible,is_backed_up)
          VALUES (\(key.id),\(user),\(handle),\(key.cose),0,false,false)
          """).collect()
        let options = HTTPManagementOptions(challengeID: request.challengeID,
          publicKey: try JSONDecoder().decode(HTTPManagementOptions.Options.self, from: request.optionsJSON))
        let body = try options.finish(key.assertion(options.nonce, handle: handle))
        let path = "/auth/passkeys/authentication/finish"
        let headers: HTTPFields = [.origin: "http://localhost:5173", .contentType: "application/json",
                                   .cookie: "__Host-sauna-customer-flow=" + binding.encoded]
        let missing = try makeApplication(configuration: .init(), api: .init(authenticationClient: pool))
        try await missing.test(.live) { client in
          try await client.execute(uri: path, method: .post, headers: headers, body: .init(string: body)) { response in
            #expect(response.status == .serviceUnavailable)
            let safe = response.headers[.setCookie] == nil && response.headers[.cacheControl] == "no-store"
              && String(decoding: response.body.readableBytesView, as: UTF8.self)
                 == #"{"type":"about:blank","title":"Service Unavailable","status":503}"#
            #expect(safe)
          }
        }
        let ready = try makeApplication(configuration: .init(), api: .init(authenticationClient: pool, assertionClient: assertions))
        try await ready.test(.live) { client in
          let (session, cookie) = try await client.execute(uri: path, method: .post, headers: headers,
            body: .init(string: body)) { response -> (HTTPSignedSession, String) in
            #expect(response.status == .ok)
            let raw = response.headers[.setCookie] ?? ""
            let protected = raw.hasPrefix("__Host-sauna-customer-session=") && raw.contains("; Path=/;")
              && raw.contains("; Secure; HttpOnly; SameSite=Strict") && !raw.contains("Domain=")
              && response.headers[.cacheControl] == "no-store"
            #expect(protected)
            let session = try JSONDecoder().decode(HTTPSignedSession.self, from: Data(response.body.readableBytesView))
            let correct = session.userID == user && !session.csrfToken.isEmpty
            #expect(correct)
            return (session, String(raw.prefix(while: { $0 != ";" })))
          }
          try await client.execute(uri: path, method: .post, headers: headers, body: .init(string: body)) { response in
            #expect(response.status == .unauthorized)
            let rejected = response.headers[.setCookie] == nil && response.headers[.cacheControl] == "no-store"
            #expect(rejected)
          }
          try await client.execute(uri: "/auth/session", method: .get,
            headers: [.origin: "http://localhost:5173", .cookie: cookie]) { response in
            #expect(response.status == .ok)
            let current = try JSONDecoder().decode(HTTPSignedSession.self, from: Data(response.body.readableBytesView))
            let unchanged = current == session
            #expect(unchanged)
          }
        }
        let sessions = try await pool.query("SELECT 1 FROM public.auth_sessions WHERE user_id=\(user)").collect()
        #expect(sessions.count == 1)
      } catch {
        try await cleanup()
        throw error
      }
      try await cleanup()
    }
  }
}
