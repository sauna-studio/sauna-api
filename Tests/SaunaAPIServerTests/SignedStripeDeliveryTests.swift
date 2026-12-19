import Crypto
import Foundation
import Testing
@testable import SaunaAPIDatabase

struct SignedStripeDeliveryTests {
    private let timestamp: Int64 = 1_700_000_000
    private let body = Data("{\"id\":\"evt_fixture\", \"label\":\"川\"}\n".utf8)
    // Public RFC 4231 case 1 key bytes. The expected digest was independently
    // calculated with Python hmac over the timestamp, period and exact bytes.
    private let fixture = SymmetricKey(data: Data(repeating: 0x0b, count: 20))
    private let digest = "cc8f16fa22d679ac9a1a05af3e6398f26cda95bc38c2c24c9ad09c277a9afcec"
    private let other = String(repeating: "00", count: 32)
    private var header: String { "t=\(timestamp),v1=\(digest)" }

    private func rejects(_ fields: [String], data: Data? = nil, key: SymmetricKey? = nil, at now: Int64? = nil) {
        #expect(throws: SignedStripeDelivery.Failure.rejected) {
            try SignedStripeDelivery(body: data ?? body, signatureHeaders: fields,
                                     endpointKey: key ?? fixture, now: now ?? timestamp)
        }
    }

    @Test func theOriginalBytesAreReturnedOnlyAfterAuthentication() throws {
        let delivery = try SignedStripeDelivery(body: body, signatureHeaders: [header],
                                               endpointKey: fixture, now: timestamp)
        #expect(delivery.signedAt == timestamp)
        #expect(delivery.body == body)
        #expect(String(describing: delivery) == "SignedStripeDelivery(<redacted>)")
        #expect(String(reflecting: delivery) == "SignedStripeDelivery(<redacted>)")
        rejects([header], data: body.dropLast())
        rejects([header], data: Data("{\"id\":\"evt_fixture\",\"label\":\"川\"}\n".utf8))
        rejects([header], data: Data())
        rejects([header], key: SymmetricKey(data: Data(repeating: 0xaa, count: 20)))
        rejects([header], key: SymmetricKey(data: Data()))
        rejects(["t=\(timestamp + 1),v1=\(digest)"])
    }

    @Test func rotationAllowsAnyValidV1ButNoOtherSchemeOrDebugMetadata() throws {
        for value in [
            "v1=\(digest), v1=\(other), t=\(timestamp)",
            "t=\(timestamp), v0=\(other), v1=\(other), v1=\(digest)",
            "t=\(timestamp),v1=bad, v1=\(digest),payload=ignored=="
        ] {
            _ = try SignedStripeDelivery(body: body, signatureHeaders: [value], endpointKey: fixture, now: timestamp)
        }
        for field in ["v0", "v2", "V1", "payload", "secret", "destination"] {
            rejects(["t=\(timestamp),\(field)=\(digest),v1=\(other)"])
        }
    }

    @Test func rejectsAmbiguousAndMalformedFields() {
        rejects([])
        rejects([header, header])
        rejects(["v1=\(digest)"])
        rejects(["t=\(timestamp)"])
        for malformed in ["", "0", "+1700000000", "-1", "01700000000", "1700000000.0", "1700000000 ",
                          "１７００００００００", "9223372036854775808"] {
            rejects(["t=\(malformed),v1=\(digest)"])
        }
        for extra in ["t=\(timestamp)", "t=0", "t=", "t =1", "invalid", "x=1\r\n", ""] {
            rejects([header + "," + extra])
        }
        for invalid in ["", other, String(digest.dropLast()), digest + "00", "zz" + digest.dropFirst(2)] {
            rejects(["t=\(timestamp),v1=\(invalid)"])
        }
        rejects([header + ",aux=" + String(repeating: "a", count: 8192)])
    }

    @Test func timeToleranceIsSymmetricInclusiveAndCannotOverflow() throws {
        for delta: Int64 in [-300, 0, 300] {
            _ = try SignedStripeDelivery(body: body, signatureHeaders: [header],
                                         endpointKey: fixture, now: timestamp + delta)
        }
        for now: Int64 in [.min, 0, timestamp - 301, timestamp + 301, .max] {
            rejects([header], at: now)
        }
    }

    @Test func signedRetriesCanHaveDifferentTimestampsForTheSameDeliveryBody() throws {
        let retry = "t=1700000601,v1=cf7a92a1533e9908c98d0b218c1f3e6e5669c7ed82e96149217de08180ac0963"
        rejects([header], at: timestamp + 601)
        let delivery = try SignedStripeDelivery(body: body, signatureHeaders: [retry],
                                               endpointKey: fixture, now: timestamp + 601)
        #expect(delivery.signedAt == timestamp + 601)
        #expect(delivery.body == body)
    }
}
