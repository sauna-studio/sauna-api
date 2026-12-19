import Foundation
import PostgresNIO
import Testing
import WebAuthn
@testable import SaunaAPIIdentity

private let rpID = "sauna.test"
private let customer = "https://book.sauna.test"
private let staff = "https://staff.sauna.test"

struct PasskeyRelyingPartyTests {
  @Test func onlyDistinctCanonicalHTTPSOriginsInsideTheCandidateRP() throws {
    let pair = try PasskeyRelyingParty.httpsCandidates(id: rpID, customer: "https://sauna.test", staff: staff)
    #expect(pair.customer.id == rpID)
    #expect(pair.customer.origin == "https://sauna.test")
    #expect(pair.staff.id == rpID)
    #expect(pair.staff.origin == staff)
    for invalid in [
      "", "http://book.sauna.test", "https://localhost", "https://notsauna.test",
      "https://sauna.test.other.test", "https://*.sauna.test", "https://user@book.sauna.test",
      "https://\u{0301}book.sauna.test", "https://B.sauna.test", "https://本.sauna.test",
      "https://xn--8pv.sauna.test", "https://.sauna.test", "https://-a.sauna.test",
      "https://a-.sauna.test", "https://" + String(repeating: "a", count: 64) + ".sauna.test",
      customer + ".", customer + ":443", customer + ":8443", customer + "/", customer + "?",
      customer + "#fragment", customer + "\n", customer + "\0", customer + "%00",
    ] {
      #expect(throws: PasskeyVerificationError.invalidInput) {
        try PasskeyRelyingParty.httpsCandidates(id: rpID, customer: invalid, staff: staff)
      }
      #expect(throws: PasskeyVerificationError.invalidInput) {
        try PasskeyRelyingParty.httpsCandidates(id: rpID, customer: customer, staff: invalid)
      }
    }
    #expect(throws: PasskeyVerificationError.invalidInput) {
      try PasskeyRelyingParty.httpsCandidates(id: rpID, customer: staff, staff: staff)
    }
    for id in ["test", "localhost", "book.localhost", "127.0.0.1", "0x7f.0x01", "Sauna.test", "sauna..test"] {
      #expect(throws: PasskeyVerificationError.invalidInput) {
        try PasskeyRelyingParty.httpsCandidates(id: id, customer: "https://\(id)", staff: "https://s.\(id)")
      }
    }
    for origin in [customer, staff] {
      #expect(throws: PasskeyVerificationError.invalidInput) { try LivePasskeyVerifier(origin: origin) }
    }
  }

  @Test func optionsAndVerificationUseTheSelectedRPAndExactOrigin() async throws {
    let pair = try PasskeyRelyingParty.httpsCandidates(id: rpID, customer: customer, staff: staff)
    let key = VirtualPasskey()
    let nonce = authRandomBytes()
    for (scope, other) in [(pair.customer, staff), (pair.staff, customer)] {
      let verifier = LivePasskeyVerifier(scope: scope)
      let create = try verifier.registrationOptions(challenge: nonce, userHandle: key.stored().userHandle)
      let get = try verifier.authenticationOptions(challenge: nonce)
      #expect(create.relyingParty.id == rpID)
      #expect(get.relyingPartyID == rpID)
      #expect(create.authenticatorSelection?.userVerification == .required)
      #expect(get.userVerification == .required)
      let retained = Data(create.challenge) == nonce && Data(get.challenge) == nonce
      #expect(retained)
      let registration = try await verifier.verifyRegistration(
        credentialJSON: key.registration(challenge: nonce, origin: scope.origin, rp: rpID),
        challenge: nonce, isCredentialAvailable: { _ in true })
      let assertion = try verifier.verifyAssertion(
        credentialJSON: key.assertion(challenge: nonce, origin: scope.origin, rp: rpID),
        challenge: nonce, storedCredential: key.stored())
      let sameKey = registration.credentialID == assertion.credentialID && assertion.credentialID == key.id
      #expect(sameKey)
      for (id, origin) in [
        ("other.test", scope.origin), (rpID, other), (rpID, "https://other.sauna.test"),
        (rpID, scope.origin + ":443"), (rpID, scope.origin + "/"),
      ] {
        let enrollment = try key.registration(challenge: nonce, origin: origin, rp: id)
        let signed = try key.assertion(challenge: nonce, origin: origin, rp: id)
        await expectRejection {
          _ = try await verifier.verifyRegistration(credentialJSON: enrollment, challenge: nonce, isCredentialAvailable: { _ in true })
        }
        await expectRejection {
          _ = try verifier.verifyAssertion(credentialJSON: signed, challenge: nonce, storedCredential: key.stored())
        }
      }
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires local PostgreSQL password file"))
  func issuedOptionsRegisterAndVerifyWithSeparateChallengesForEachOrigin() async throws {
    let pair = try PasskeyRelyingParty.httpsCandidates(id: rpID, customer: customer, staff: staff)
    try await withAuthDatabase { client, records in
      for scope in [pair.customer, pair.staff] {
        let key = VirtualPasskey()
        let store = PasskeyChallengeStore(client: client, scope: scope)
        let verifier = LivePasskeyVerifier(scope: scope)
        let registering = PasskeyFlowBinding.generate()
        let first = try await store.issue(purpose: .registration, binding: registering)
        await records.challenge(first.id)
        let create = try verifier.registrationOptions(challenge: first.challenge, userHandle: key.stored().userHandle)
        let enrollment = try key.registration(
          challenge: Data(create.challenge), origin: scope.origin, rp: create.relyingParty.id)
        let registered = try await store.consume(id: first.id, purpose: .registration, binding: registering)
        let verified = try await verifier.verifyRegistration(
          credentialJSON: enrollment, challenge: registered.challenge, isCredentialAvailable: { _ in true })
        let credential = StoredPasskeyCredential(
          credentialID: verified.credentialID, userHandle: Data(create.user.id),
          publicKeyCOSE: verified.publicKeyCOSE, signCount: verified.signCount, backupEligible: verified.backupEligible)

        let loggingIn = PasskeyFlowBinding.generate()
        let second = try await store.issue(purpose: .authentication, binding: loggingIn)
        await records.challenge(second.id)
        let get = try verifier.authenticationOptions(challenge: second.challenge)
        let signed = try key.assertion(challenge: Data(get.challenge), origin: scope.origin, rp: get.relyingPartyID)
        let login = try await store.consume(id: second.id, purpose: .authentication, binding: loggingIn)
        let assertion = try verifier.verifyAssertion(
          credentialJSON: signed, challenge: login.challenge, storedCredential: credential)
        let sameKey = assertion.credentialID == key.id
        #expect(sameKey)
      }
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires local PostgreSQL password file"))
  func challengeChecksRPAndOriginBeforeSpendingAndStaysSpentAfterRejection() async throws {
    let pair = try PasskeyRelyingParty.httpsCandidates(id: rpID, customer: customer, staff: staff)
    try await withAuthDatabase { client, records in
      let key = VirtualPasskey()
      for (scope, other, childID) in [(pair.customer, pair.staff, "book.sauna.test"), (pair.staff, pair.customer, "staff.sauna.test")] {
        let sameHost = try PasskeyRelyingParty.httpsCandidates(
          id: childID, customer: scope.origin, staff: "https://other." + childID).customer
        let store = PasskeyChallengeStore(client: client, scope: scope)
        let binding = PasskeyFlowBinding.generate()
        for purpose in [PasskeyPurpose.registration, .authentication] {
          let issued = try await store.issue(purpose: purpose, binding: binding)
          await records.challenge(issued.id)
          let rows = try await client.query("""
            SELECT 1 FROM public.webauthn_challenges
            WHERE id = \(issued.id) AND rp_id = \(rpID) AND origin = \(scope.origin)
              AND purpose = \(purpose.rawValue) AND consumed_at IS NULL
            """).collect()
          #expect(rows.count == 1)
          for wrong in [other, sameHost, LocalPasskeyRelyingParty.customer.scope] {
            let mismatch = PasskeyChallengeStore(client: client, scope: wrong)
            await expectUnavailable {
              _ = try await mismatch.consume(id: issued.id, purpose: purpose, binding: binding)
            }
          }
          let spent = try await store.consume(id: issued.id, purpose: purpose, binding: binding)
          let retained = spent.challenge == issued.challenge
          #expect(retained)
          let verifier = LivePasskeyVerifier(scope: scope)
          switch purpose {
          case .registration:
            let invalid = try key.registration(challenge: spent.challenge, origin: scope.origin, rp: childID)
            await expectRejection {
              _ = try await verifier.verifyRegistration(credentialJSON: invalid, challenge: spent.challenge, isCredentialAvailable: { _ in true })
            }
          case .authentication:
            let signed = try key.assertion(challenge: spent.challenge, origin: other.origin, rp: rpID)
            await expectRejection {
              _ = try verifier.verifyAssertion(credentialJSON: signed, challenge: spent.challenge, storedCredential: key.stored())
            }
          }
          await expectUnavailable {
            _ = try await store.consume(id: issued.id, purpose: purpose, binding: binding)
          }
        }
      }
    }
  }
}

private func expectRejection(_ operation: () async throws -> Void) async {
  do { try await operation(); Issue.record("Expected verification rejection") }
  catch { #expect(error as? PasskeyVerificationError == .rejected) }
}

private func expectUnavailable(_ operation: () async throws -> Void) async {
  do { try await operation(); Issue.record("Expected challenge rejection") }
  catch { #expect(error as? PasskeyChallengeError == .notAvailable) }
}
