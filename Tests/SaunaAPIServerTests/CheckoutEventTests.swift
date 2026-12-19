import Crypto
import Foundation
@testable import SaunaAPIDatabase
import Testing

struct CheckoutEventFixture: Sendable {
    var eventID = "evt_" + UUID().uuidString
    var sessionID = "cs_test_fixture"
    var kind = "checkout.session.completed"
    var paid = true
    var paymentID: String? = "pi_fixture"
    var amount = "3200"
    var currency = "jpy"

    var json: String {
        let payment = paymentID.map { "\"\($0)\"" } ?? "null"
        let status = kind == "checkout.session.expired" ? "expired" : "complete"
        return """
        {"id":"\(eventID)","object":"event","type":"\(kind)","livemode":false,
         "api_version":"2026-12-16.endive","created":1700000000,"pending_webhooks":2,
         "data":{"object":{"id":"\(sessionID)","object":"checkout.session","livemode":false,
         "mode":"payment","status":"\(status)","payment_status":"\(paid ? "paid" : "unpaid")",
         "amount_total":\(amount),"currency":"\(currency)","payment_intent":\(payment),
         "metadata":{"amount_total":"unrelated"},"extra":1.25}}}
        """
    }

    // Public RFC 4231 case 1 test bytes, shared with the independent fixed-vector test.
    static let testKey = Data(repeating: 0x0b, count: 20)

    static func signature(for body: Data, at seconds: Int64) -> String {
        let digest = HMAC<SHA256>.authenticationCode(for: Data("\(seconds).".utf8) + body,
                                                     using: SymmetricKey(data: testKey))
        let signature = digest.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
        return "t=\(seconds),v1=\(signature)"
    }

    func signed(_ source: String? = nil, at seconds: Int64 = 1_700_000_100) throws -> SignedStripeDelivery {
        let body = Data((source ?? json).utf8)
        return try SignedStripeDelivery(body: body, signatureHeaders: [Self.signature(for: body, at: seconds)],
                                        endpointKey: SymmetricKey(data: Self.testKey), now: seconds)
    }
}

struct CheckoutEventTests {
    private func rejects(_ json: String) throws {
        let signed = try CheckoutEventFixture().signed(json)
        #expect(throws: SignedStripeDelivery.Failure.rejected) { try CheckoutEvent(signed) }
    }

    @Test func completedDoesNotImplyPaidAndAsyncEventsHaveDistinctEvidence() throws {
        for (kind, paid) in [("completed", true), ("completed", false), ("async_payment_succeeded", true),
                             ("async_payment_failed", false), ("expired", false)] {
            let fixture = CheckoutEventFixture(kind: "checkout.session." + kind, paid: paid,
                                               paymentID: paid ? "pi_fixture" : nil)
            let event = try CheckoutEvent(fixture.signed())
            let matches = event.eventID == fixture.eventID && event.sessionID == fixture.sessionID
                && event.eventType == fixture.kind && event.paymentID == fixture.paymentID
                && event.paid == paid && event.totalMinor == 3200 && event.currency == "JPY"
            #expect(matches)
            #expect(String(describing: event) == "CheckoutEvent(<redacted>)")
            #expect(String(reflecting: event) == "CheckoutEvent(<redacted>)")
        }
    }

    @Test func onlySingleAccountTestModePaymentSnapshotsAreAccepted() throws {
        let fixture = CheckoutEventFixture()
        let body = fixture.json
        for (from, to) in [
            (#""object":"event""#, #""object":"notification""#),
            (#""object":"checkout.session""#, #""object":"payment_intent""#),
            (#""mode":"payment""#, #""mode":"subscription""#),
            (#""status":"complete""#, #""status":"open""#),
            (#""payment_status":"paid""#, #""payment_status":"no_payment_required""#),
            (#""pending_webhooks":2"#, #""account":"acct_other""#),
            (#""pending_webhooks":2"#, #""context":"other""#),
            (#""type":"checkout.session.completed""#, #""type":"charge.succeeded""#),
            (#""type":"checkout.session.completed""#, #""type":"checkout.session.expired""#),
            (#""api_version":"2026-12-16.endive""#, #""api_version":"unknown""#),
            (#""object":"checkout.session","livemode":false"#, #""object":"checkout.session","livemode":true"#),
            (#""type":"checkout.session.completed","livemode":false"#, #""type":"checkout.session.completed","livemode":true"#),
            (#""livemode":false"#, #""livemode":0"#),
            (#""amount_total":3200"#, #""amount_total":3200,"amount_\u0074otal":1"#),
            (#""object":"event""#, #""object":"event","id":"evt_duplicate""#),
        ] {
            try rejects(body.replacingOccurrences(of: from, with: to))
        }
        try rejects(CheckoutEventFixture(kind: "checkout.session.async_payment_failed").json)
        try rejects(CheckoutEventFixture(kind: "checkout.session.async_payment_succeeded", paid: false).json)
        try rejects(CheckoutEventFixture(paymentID: nil).json)
        try rejects(body + "{}")
        try rejects(String(repeating: " ", count: 65_536) + body)
    }

    @Test func amountsCannotRoundOrCoerceToAStoredInteger() throws {
        for amount in ["0", "-1", "true", "null", #""3200""#, "3200.0", "32e2", "3200.0000000000000001",
                       "3199.999999999999999999999999", "9223372036854775808"] {
            try rejects(CheckoutEventFixture(amount: amount).json)
        }
        let large = try CheckoutEvent(CheckoutEventFixture(amount: "9007199254740993").signed())
        #expect(large.totalMinor == 9_007_199_254_740_993)
    }

    @Test func identifiersAndCurrenciesAreBoundedASCII() throws {
        for id in ["evt_", "evt_Café", "evt_\u{212A}", "evt_" + String(repeating: "a", count: 252)] {
            try rejects(CheckoutEventFixture(eventID: id).json)
        }
        for id in ["cs_test_", "cs_live_x", "cs_test_\u{212A}", "cs_test_" + String(repeating: "a", count: 248)] {
            try rejects(CheckoutEventFixture(sessionID: id).json)
        }
        for id in ["pi_", "pi_\u{212A}", "pi_a.b", "pi_" + String(repeating: "a", count: 253)] {
            try rejects(CheckoutEventFixture(paymentID: id).json)
        }
        for code in ["jPY", "JPY", "jpy ", "\u{212A}rw", "ısd", "jp", "123"] {
            try rejects(CheckoutEventFixture(currency: code).json)
        }
    }
}
