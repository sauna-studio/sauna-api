import Foundation
import HTTPTypes
import HummingbirdTesting
import NIOCore
import OpenAPIRuntime
import PostgresNIO
@testable import SaunaAPIDatabase
@testable import SaunaAPIServer
import Testing

private let endpoint = "/webhooks/stripe/checkout"
private let signatureField = HTTPField.Name("Stripe-Signature")!
private let now: Int64 = 1_700_000_100

private extension CartFixture {
    func firstPaymentSecond(_ booking: ReservationResponse) async throws -> Date {
        let rows = try await base.pool.query("""
            SELECT date_trunc('second', created_at) FROM public.checkout_attempts
            WHERE facility_id=\(facility) AND reservation_id=\(booking.reservationID)
            """).collect()
        let row = try #require(rows.first)
        return try row.decode(Date.self)
    }
}

private func withWebhook(
    _ pool: PostgresClient, _ test: @escaping @Sendable (any TestClientProtocol) async throws -> Void
) async throws {
    let receiver = try StripeCheckoutWebhook(client: pool, endpointKey: CheckoutEventFixture.testKey, currentTime: { now })
    let redacted = String(describing: receiver) == "StripeCheckoutWebhook(<redacted>)"
        && String(reflecting: receiver) == "StripeCheckoutWebhook(<redacted>)"
    #expect(redacted)
    let app = try makeApplication(configuration: .init(), checkoutWebhook: receiver)
    try await app.test(.live, test)
}

private func deliver(
    _ client: any TestClientProtocol, _ bytes: Data, expecting status: HTTPResponse.Status,
    at timestamp: Int64 = now, path: String = endpoint, headers: HTTPFields? = nil
) async throws {
    let fields: HTTPFields = headers ?? [
        .contentType: "application/json", signatureField: CheckoutEventFixture.signature(for: bytes, at: timestamp),
    ]
    let response = try await client.execute(uri: path, method: .post, headers: fields, body: .init(bytes: bytes))
    #expect(response.status == status)
    #expect(response.headers[.cacheControl] == "no-store")
    let privateFieldsAbsent = response.headers[.setCookie] == nil && response.headers[signatureField] == nil
    #expect(privateFieldsAbsent)
    if status == .noContent {
        #expect(response.body.readableBytes == 0)
        return
    }
    let title: String
    switch status.code {
    case 400: title = "Bad Request"
    case 413: title = "Payload Too Large"
    case 503: title = "Service Unavailable"
    default: Issue.record("Unexpected test status"); return
    }
    let expected = #"{"type":"about:blank","title":"\#(title)","status":\#(status.code)}"#
    let fixed = response.headers[.contentType] == "application/problem+json"
        && response.body.readableBytesView.elementsEqual(expected.utf8)
    #expect(fixed)
}

struct StripeWebhookHTTPTests {
    @Test func normalApplicationCannotReceiveDeliveries() async throws {
        let app = try makeApplication(configuration: .init())
        try await app.test(.live) { client in
            try await deliver(client, Data(CheckoutEventFixture().json.utf8), expecting: .serviceUnavailable)
            try await deliver(client, Data(), expecting: .serviceUnavailable, headers: [:])
        }
    }

    @Test func limitIsAppliedAcrossChunksEvenWithoutContentLength() async throws {
        let chunks = AsyncStream<HTTPBody.ByteChunk> { stream in
            stream.yield(.init(repeating: 32, count: 65_535))
            stream.yield([32, 32])
            stream.finish()
        }
        do {
            _ = try await StripeWebhookMiddleware.collect(HTTPBody(chunks, length: .unknown))
            Issue.record("An oversized delivery was read")
        } catch let failure as AuthHTTPFailure {
            #expect(failure.status == .contentTooLarge)
        }
    }

    @Test func declaredOversizeDoesNotWaitForBytes() async throws {
        let chunks = AsyncThrowingStream<HTTPBody.ByteChunk, any Error> { stream in
            stream.finish(throwing: CancellationError())
        }
        do {
            _ = try await StripeWebhookMiddleware.collect(HTTPBody(chunks, length: .known(65_537)))
            Issue.record("An oversized delivery was accepted")
        } catch let failure as AuthHTTPFailure {
            #expect(failure.status == .contentTooLarge)
        }
    }
}

extension CheckoutHTTPTests {
    @Test func webhookCancellationTerminatesAtTheTransportBoundary() async throws {
        try await withOpenCheckout { f, booking, gateway, _, _ in
            let receiver = try StripeCheckoutWebhook(client: f.base.pool, endpointKey: CheckoutEventFixture.testKey,
                                                     currentTime: { now })
            let bytes = Data(CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID).json.utf8)
            let request = HTTPRequest(method: .post, scheme: nil, authority: nil, path: endpoint, headerFields: [
                .contentType: "application/json", signatureField: CheckoutEventFixture.signature(for: bytes, at: now),
            ])
            let chunks = AsyncThrowingStream<HTTPBody.ByteChunk, any Error> { stream in
                stream.yield(ArraySlice(bytes))
                stream.finish(throwing: CancellationError())
            }
            let (response, body) = try await StripeWebhookMiddleware(receiver: receiver).intercept(
                request, body: HTTPBody(chunks, length: .unknown), metadata: .init(), operationID: "receiveStripeCheckoutEvent"
            ) { _, _, _ in
                Issue.record("A cancelled delivery reached a typed handler")
                return (.init(status: .ok), nil)
            }
            #expect(response.status == .serviceUnavailable)
            #expect(response.headerFields[.cacheControl] == "no-store")
            let privateFieldsAbsent = response.headerFields[signatureField] == nil && response.headerFields[.setCookie] == nil
            #expect(privateFieldsAbsent)
            let fixed = try await String(collecting: body ?? HTTPBody(), upTo: 200)
                == #"{"type":"about:blank","title":"Service Unavailable","status":503}"#
            #expect(fixed)
            try await f.checkReceipts(booking, count: 0)
            try await f.checkCheckout(booking, state: "open")
        }
    }

    @Test func webhookRequiresExactSignedBytesAndIsIndependentOfCustomerSessions() async throws {
        try await withOpenCheckout { f, booking, gateway, _, _ in
            let fixture = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID)
            let bytes = Data(fixture.json.utf8)
            let signature = CheckoutEventFixture.signature(for: bytes, at: now)
            let signed: HTTPFields = [.contentType: "application/json", signatureField: signature]
            #expect(throws: StripeCheckoutWebhook.Failure.unavailable) {
                try StripeCheckoutWebhook(client: f.base.pool, endpointKey: Data())
            }
            try await withWebhook(f.base.pool) { client in
                try await deliver(client, bytes, expecting: .badRequest, headers: f.headers)
                try await deliver(client, bytes, expecting: .badRequest, path: endpoint + "?query=1")
                try await deliver(client, bytes + Data([32]), expecting: .badRequest, headers: signed)
                try await deliver(client, bytes, expecting: .badRequest, at: now - 301)
                try await deliver(client, bytes, expecting: .badRequest, at: now + 301)
                try await deliver(client, bytes, expecting: .badRequest, headers: [signatureField: signature])
                for type in ["text/plain", "application/json; charset=utf-16", "application/json;foo=1"] {
                    try await deliver(client, bytes, expecting: .badRequest,
                                      headers: [signatureField: signature, .contentType: type])
                }
                for extra in [HTTPField(name: signatureField, value: "v1=" + String(repeating: "a", count: 64)),
                              .init(name: .contentType, value: "application/json"),
                              .init(name: .contentEncoding, value: "gzip")] {
                    var fields = signed
                    fields.append(extra)
                    try await deliver(client, bytes, expecting: .badRequest, headers: fields)
                }
                for invalid in [Data(), Data([255]), Data(fixture.json.utf8.flatMap { [$0, 0] }),
                                Data(fixture.json.replacingOccurrences(of: "false", with: "true").utf8),
                                Data(fixture.json.replacingOccurrences(of: #""created":"#, with: #""id":"evt_other","created":"#).utf8)] {
                    try await deliver(client, invalid, expecting: .badRequest)
                }
                let full = bytes + Data(repeating: 32, count: 65_536 - bytes.count)
                try await deliver(client, full + Data([32]), expecting: .contentTooLarge)
                try await f.checkReceipts(booking, count: 0)
                try await f.checkCheckout(booking, state: "open")
                let other = try await client.execute(uri: f.checkoutPath, method: .post, headers: signed, body: .init(bytes: bytes))
                checkFailure(other, .forbidden)
                try await deliver(client, full, expecting: .noContent, at: now - 300)
                let rotated = CheckoutEventFixture.signature(for: bytes, at: now + 300) + ",v1=" + String(repeating: "b", count: 64)
                try await deliver(client, bytes, expecting: .noContent, headers: [
                    .contentType: "Application/JSON; charset=UTF-8", signatureField: rotated, .cookie: "ignored",
                ])
                try await f.checkReceipts(booking, count: 1)
                try await f.checkCheckout(booking, state: "payment_unresolved")
            }
        }
    }

    @Test func webhookAcknowledgesConcurrentRetriesWithoutReleasingOnOlderFailure() async throws {
        try await withOpenCheckout { f, booking, gateway, _, _ in
            let event = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID)
            let bytes = Data(event.json.utf8)
            try await withThrowingTaskGroup(of: Void.self) { group in
                for offset in 0..<4 {
                    group.addTask {
                        try await withWebhook(f.base.pool) { client in
                            try await deliver(client, bytes, expecting: .noContent, at: now + Int64(offset))
                        }
                    }
                }
                try await group.waitForAll()
            }
            try await f.checkReceipts(booking, count: 1)
            try await withWebhook(f.base.pool) { client in
                let conflict = CheckoutEventFixture(eventID: event.eventID, sessionID: gateway.sessionID,
                                                    paid: false, paymentID: nil)
                try await deliver(client, Data(conflict.json.utf8), expecting: .serviceUnavailable)
                let mismatch = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID, amount: "1")
                try await deliver(client, Data(mismatch.json.utf8), expecting: .serviceUnavailable)
                try await f.checkReceipts(booking, count: 1)
                let late = CheckoutEventFixture(sessionID: gateway.sessionID,
                    kind: "checkout.session.async_payment_failed", paid: false, paymentID: nil)
                try await deliver(client, Data(late.json.utf8), expecting: .noContent)
                try await f.checkReceipts(booking, count: 2)
                try await f.checkCheckout(booking, state: "payment_unresolved")
                #expect(await gateway.refundCount == 0)
            }
        }
    }

    @Test func confirmedCheckoutAcknowledgesRetriesAndOlderNotificationsWithoutChangingTheOrder() async throws {
        let gateway = CheckoutStub()
        try await withCart(holdLifetime: 180, checkoutGateway: gateway) { f, customer in
            let booking = try await f.booking(customer)
            let deadline = try Date.ISO8601FormatStyle().parse(booking.expiresAt)
            let status = try await f.checkout(customer, booking).status.code
            try #require(status == HTTPResponse.Status.ok.code)
            let paidAt = try await f.firstPaymentSecond(booking)
            let completed = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID)
            let bytes = Data(completed.json.utf8)
            let worker = CheckoutCoordinator(client: f.base.pool, gateway: gateway)
            try await withWebhook(f.base.pool) { client in
                try await deliver(client, bytes, expecting: .noContent)
                await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: paidAt))
                try await worker.reconcile(facilityID: f.facility, reservationID: booking.reservationID, clock: { deadline })
                try await f.confirmFixture(booking)
                try await deliver(client, bytes, expecting: .noContent, at: now + 1)
                try await deliver(client, bytes, expecting: .badRequest, at: now - 301)
                try await f.checkReceipts(booking, count: 1)

                let failed = CheckoutEventFixture(sessionID: gateway.sessionID,
                    kind: "checkout.session.async_payment_failed", paid: false, paymentID: nil)
                let success = CheckoutEventFixture(sessionID: gateway.sessionID,
                    kind: "checkout.session.async_payment_succeeded", paymentID: gateway.paymentID)
                for event in [failed, success, failed, success] {
                    try await deliver(client, Data(event.json.utf8), expecting: .noContent)
                }
                for conflict in [
                    CheckoutEventFixture(eventID: completed.eventID, sessionID: gateway.sessionID,
                                         paid: false, paymentID: gateway.paymentID),
                    CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: "pi_other"),
                    CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID, amount: "3199"),
                    CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID, currency: "usd"),
                ] {
                    try await deliver(client, Data(conflict.json.utf8), expecting: .serviceUnavailable)
                }
                try await f.checkReceipts(booking, count: 3)
            }
            checkFailure(try await f.checkout(customer, booking), .conflict)
            try await f.checkProtected(customer, booking)
            try await f.checkHiddenBooking(customer, booking.reservationID)
            try await worker.reconcile(facilityID: f.facility, reservationID: booking.reservationID, clock: { deadline })
            let preserved = try await f.base.pool.query("""
                SELECT 1 FROM public.checkout_attempts
                WHERE facility_id=\(f.facility) AND reservation_id=\(booking.reservationID)
                  AND state='paid_on_time' AND payment_id=\(gateway.paymentID)
                  AND paid_at=\(paidAt) AND reservation_status='confirmed'
                """).collect()
            #expect(preserved.count == 1)
            try await f.checkAggregate(booking.holdID, hold: "confirmed", reservation: "confirmed", payment: "paid")
            try await f.counts(holds: 1, claims: 5, released: 0)
            try await f.checkRefundHistory(booking, [])
            #expect(await gateway.createCount == 1)
            #expect(await gateway.retrievals == 1)
            #expect(await gateway.recoveries == 0)
            #expect(await gateway.expirations == 0)
            #expect(await gateway.refundSearchKeys.isEmpty)
            #expect(await gateway.refundLookups == 0)
            #expect(await gateway.refundCount == 0)
        }
    }

    @Test func confirmedCheckoutRejectsAnEarlierReceiptForAnotherPaymentAndInconsistentHolds() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            let earlier = CheckoutEventFixture(sessionID: gateway.sessionID,
                kind: "checkout.session.async_payment_failed", paid: false, paymentID: "pi_different")
            let completed = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID)
            try await withWebhook(f.base.pool) { client in
                try await deliver(client, Data(earlier.json.utf8), expecting: .noContent)
                await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: try await f.firstPaymentSecond(booking)))
                try await reconcile(deadline)
                try await f.confirmFixture(booking)
                try await deliver(client, Data(earlier.json.utf8), expecting: .serviceUnavailable)
                try await deliver(client, Data(completed.json.utf8), expecting: .noContent)
                try await f.execute("""
                    UPDATE public.inventory_holds SET state='pending_payment'
                    WHERE facility_id=\(f.facility) AND id=\(booking.holdID)
                    """)
                try await deliver(client, Data(completed.json.utf8), expecting: .serviceUnavailable)
                try await f.checkReceipts(booking, count: 2)
                try await f.counts(holds: 1, claims: 5, released: 0)
            }
        }
    }

    @Test func confirmedCheckoutRejectsCorruptPaymentFactsBeforeAcknowledgingAnOlderUnpaidReceipt() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            let paidAt = try await f.firstPaymentSecond(booking)
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: paidAt))
            try await reconcile(deadline)
            try await f.confirmFixture(booking)
            let failed = CheckoutEventFixture(sessionID: gateway.sessionID,
                kind: "checkout.session.async_payment_failed", paid: false, paymentID: nil)
            let bytes = Data(failed.json.utf8)
            try await withWebhook(f.base.pool) { client in
                try await deliver(client, bytes, expecting: .noContent)
                for (id, time) in [
                    ("invalid", paidAt),
                    (gateway.paymentID, paidAt.addingTimeInterval(-1)),
                    (gateway.paymentID, deadline.addingTimeInterval(-1)),
                ] {
                    try await f.execute("""
                        UPDATE public.checkout_attempts SET payment_id=\(id), paid_at=\(time)
                        WHERE facility_id=\(f.facility) AND reservation_id=\(booking.reservationID)
                        """)
                    try await deliver(client, bytes, expecting: .serviceUnavailable)
                }
                try await f.checkReceipts(booking, count: 1)
                try await f.checkAggregate(booking.holdID, hold: "confirmed", reservation: "confirmed", payment: "paid")
                try await f.counts(holds: 1, claims: 5)
                #expect(await gateway.refundCount == 0)
            }
        }
    }

    @Test func webhookDeliveryBeforeSessionPersistenceNeedsRedelivery() async throws {
        let gateway = CheckoutStub()
        try await withCart(holdLifetime: 180, checkoutGateway: gateway) { f, customer in
            let booking = try await f.booking(customer)
            let event = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID)
            let bytes = Data(event.json.utf8)
            try await withWebhook(f.base.pool) { client in
                await gateway.whenCreating {
                    try await deliver(client, bytes, expecting: .serviceUnavailable)
                    try await f.checkReceipts(booking, count: 0)
                }
                let response = try await f.checkout(customer, booking)
                #expect(response.status == .ok)
                try await deliver(client, bytes, expecting: .noContent, at: now + 1)
                try await f.checkReceipts(booking, count: 1)
                try await f.checkCheckout(booking, state: "payment_unresolved")
                try await f.checkProtected(customer, booking)
            }
        }
    }

    @Test func webhookCannotAcknowledgeAReceiptRolledBackByPaymentUniqueness() async throws {
        try await withOpenCheckout { f, booking, gateway, _, _ in
            let event = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID)
            let bytes = Data(event.json.utf8)
            try await withWebhook(f.base.pool) { client in
                try await withOpenCheckout { other, reserved, second, _, _ in
                    let collision = CheckoutEventFixture(sessionID: second.sessionID, paymentID: gateway.paymentID)
                    try await deliver(client, Data(collision.json.utf8), expecting: .noContent)
                    try await deliver(client, bytes, expecting: .serviceUnavailable)
                    try await other.checkReceipts(reserved, count: 1)
                    try await f.checkReceipts(booking, count: 0)
                    try await f.checkCheckout(booking, state: "open")
                }
                try await deliver(client, bytes, expecting: .noContent, at: now + 1)
                try await f.checkReceipts(booking, count: 1)
                try await f.checkCheckout(booking, state: "payment_unresolved")
            }
        }
    }
}
