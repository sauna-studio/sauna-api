import Foundation
import HTTPTypes
import PostgresNIO
@testable import SaunaAPIDatabase
import Testing

private typealias Recovery = CheckoutReceiptRecovery

private struct DuringLookup: StripeTransport {
    let fixture: StripeRefundFixture
    let beforeReply: @Sendable () async throws -> Void

    func send(_ request: StripeRequest) async throws -> StripeResponse {
        try await beforeReply()
        return try await fixture.send(request)
    }
}

private struct RecoveryFixture: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "RecoveryFixture(<redacted>)" }
    var debugDescription: String { description }

    let cart: CartFixture
    let booking: ReservationResponse
    let checkout: CheckoutStub
    let target: CheckoutRefundTarget
    let event: CheckoutEventFixture

    func transport(_ id: String? = nil, replacing: String = "", with change: String = "") -> StripeRefundFixture {
        .init([.body(.event(id ?? event.eventID, event.kind), replacing: replacing, with: change)], target: target)
    }

    func worker(_ transport: any StripeTransport, eventID: String? = nil) throws -> Recovery {
        let id = eventID ?? event.eventID
        return try Recovery(client: cart.base.pool, facilityID: cart.facility, transport: transport,
                            reservationPage: URL(string: StripeSessionFixture.page)!) {
            [.init(target: $0, eventID: id)]
        }
    }

    func signed(_ delivery: CheckoutEventFixture) async throws {
        try await withWebhook(cart.base.pool) { client in
            try await deliver(client, Data(delivery.json.utf8), expecting: .noContent)
        }
    }

    func received(_ expected: Bool) async throws -> Date {
        let rows = try await cart.base.pool.query("""
            SELECT received_at FROM public.checkout_event_receipts
            WHERE facility_id=\(cart.facility) AND reservation_id=\(booking.reservationID)
              AND event_id=\(event.eventID) AND paid AND recovered=\(expected)
            """).collect()
        guard rows.count == 1 else { throw LocalDatabaseError.unavailable }
        return try rows[0].decode(Date.self)
    }
}

extension CheckoutHTTPTests {
    private func withMissingReceipt(_ test: @escaping @Sendable (RecoveryFixture) async throws -> Void) async throws {
        try await withOpenCheckout { cart, booking, gateway, deadline, reconcile in
            let paidAt = try await cart.firstPaymentSecond(booking)
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: paidAt))
            try await reconcile(deadline.addingTimeInterval(90))
            try await cart.checkCheckout(booking, state: "paid_on_time")
            try await cart.checkReceipts(booking, count: 0)
            guard let order = await gateway.orders.first else { throw LocalDatabaseError.unavailable }
            let target = CheckoutRefundTarget(order: order, sessionID: gateway.sessionID, paymentID: gateway.paymentID, key: UUID())
            let event = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID)
            try await test(RecoveryFixture(cart: cart, booking: booking, checkout: gateway, target: target, event: event))
            try await cart.checkCheckout(booking, state: "paid_on_time")
            #expect(await gateway.refundCount == 0)
        }
    }

    @Test func recoveredPaymentRetainsItsOriginAcrossSignedRedelivery() async throws {
        try await withMissingReceipt { f in
            let earlier = CheckoutEventFixture(sessionID: f.checkout.sessionID, paid: false, paymentID: nil)
            try await f.signed(earlier)
            let fixture = f.transport()
            let pool = f.cart.base.pool
            let worker = try f.worker(DuringLookup(fixture: fixture) {
                let rows = try await pool.query("""
                    SELECT 1 FROM public.facilities WHERE id=\(f.cart.facility) FOR UPDATE NOWAIT
                    """).collect()
                guard rows.count == 1 else { throw LocalDatabaseError.unavailable }
            })
            // The mock needs the only remaining lease while the GET is in flight.
            let batch = try await pool.withConnection { _ in
                try await pool.withConnection { _ in
                    try await pool.withConnection { _ in try await worker.reconcile() }
                }
            }
            #expect(batch.recovered == 1 && batch.failed == 0)
            let original = try await f.received(true)
            try await f.signed(f.event)
            try await f.signed(earlier)
            #expect(try await f.received(true) == original)
            try await f.cart.checkReceipts(f.booking, count: 2)
            try await f.signed(CheckoutEventFixture(sessionID: f.checkout.sessionID,
                kind: "checkout.session.async_payment_succeeded", paymentID: f.checkout.paymentID))
            try await f.cart.checkReceipts(f.booking, count: 3)
            #expect(try await worker.reconcile().attempted == 0)
            #expect(await fixture.requests.count == 1)
        }
    }

    @Test func signedSuccessDuringLookupWinsWithoutRewritingItsOrigin() async throws {
        try await withMissingReceipt { f in
            let recovery = try f.worker(DuringLookup(fixture: f.transport()) { try await f.signed(f.event) })
            let batch = try await recovery.reconcile()
            #expect(batch.alreadyReceived == 1 && batch.recovered == 0 && batch.failed == 0)
            let original = try await f.received(false)
            try await f.signed(f.event)
            #expect(try await f.received(false) == original)
            try await f.cart.checkReceipts(f.booking, count: 1)
        }
    }

    @Test func incompatibleMappingOrSnapshotDoesNotWriteAReceipt() async throws {
        try await withMissingReceipt { f in
            let fixture = f.transport()
            let id = f.event.eventID
            for mode in 0..<4 {
                let worker = try Recovery(client: f.cart.base.pool, facilityID: f.cart.facility, transport: fixture,
                                          reservationPage: URL(string: StripeSessionFixture.page)!) { target in
                    let wrongFacility = Recovery.Target(facilityID: UUID(), reservationID: target.reservationID,
                        sessionID: target.sessionID, paymentID: target.paymentID)
                    let wrongPayment = Recovery.Target(facilityID: target.facilityID, reservationID: target.reservationID,
                        sessionID: target.sessionID, paymentID: f.checkout.otherPaymentID)
                    switch mode {
                    case 0: return [.init(target: wrongFacility, eventID: id)]
                    case 1: return [.init(target: wrongPayment, eventID: id)]
                    case 2: return [.init(target: target, eventID: id), .init(target: target, eventID: "evt_other")]
                    default: return [.init(target: target, eventID: "evt_bad/path")]
                    }
                }
                #expect(try await worker.reconcile().failed == 1)
            }
            #expect(await fixture.requests.isEmpty)
            for response in [
                f.transport("evt_other"), f.transport(replacing: f.checkout.sessionID, with: "cs_test_wrong"),
                f.transport(replacing: f.checkout.paymentID, with: "pi_wrong"),
                f.transport(replacing: #""amount_total":3200"#, with: #""amount_total":1"#),
                f.transport(replacing: #""currency":"jpy""#, with: #""currency":"usd""#),
                f.transport(replacing: "client_reference_id", with: "unknown"),
                f.transport(replacing: "2026-12-16.endive", with: "unsupported"),
                f.transport(replacing: #""payment_status":"paid""#, with: #""payment_status":"unpaid""#),
                StripeRefundFixture([.lost], target: f.target),
            ] {
                let batch = try await f.worker(response).reconcile()
                #expect(batch.failed == 1 && batch.recovered == 0)
                #expect(await response.requests.count == 1)
            }
            try await f.cart.checkReceipts(f.booking, count: 0)
            #expect(try await f.worker(fixture).reconcile().recovered == 1)
        }
    }

    @Test func microsecondChangeDuringLookupInvalidatesItsResult() async throws {
        try await withMissingReceipt { f in
            let worker = try f.worker(DuringLookup(fixture: f.transport()) {
                try await f.cart.execute("""
                    UPDATE public.checkout_attempts SET paid_at=paid_at+interval '1 microsecond'
                    WHERE facility_id=\(f.cart.facility) AND reservation_id=\(f.booking.reservationID)
                    """)
            })
            #expect(try await worker.reconcile().failed == 1)
            try await f.cart.checkReceipts(f.booking, count: 0)
            #expect(try await f.worker(f.transport()).reconcile().recovered == 1)
        }
    }

    @Test func receiptRecoveryRechecksPaymentEvenAfterAConcurrentSignedDelivery() async throws {
        try await withMissingReceipt { f in
            let worker = try f.worker(DuringLookup(fixture: f.transport()) {
                try await f.signed(f.event)
                try await f.cart.execute("""
                    UPDATE public.checkout_attempts SET paid_at=paid_at+interval '1 microsecond'
                    WHERE facility_id=\(f.cart.facility) AND reservation_id=\(f.booking.reservationID)
                    """)
            })
            let batch = try await worker.reconcile()
            #expect(batch.failed == 1 && batch.recovered == 0 && batch.alreadyReceived == 0)
            try await f.cart.checkReceipts(f.booking, count: 1)
            _ = try await f.received(false)
        }
    }

    @Test(arguments: [false, true])
    func receiptRecoveryIgnoresHoldsOutsideTheQuoteWindow(beforeIssue: Bool) async throws {
        try await withMissingReceipt { f in
            try await f.cart.execute("""
                UPDATE public.cart_quotes AS q
                SET issued_at=h.created_at+CASE WHEN \(beforeIssue) THEN interval '1 second' ELSE interval '-1 minute' END,
                    expires_at=h.created_at+CASE WHEN \(beforeIssue) THEN interval '2 minutes' ELSE interval '0' END
                FROM public.inventory_holds AS h
                WHERE q.facility_id=h.facility_id AND q.id=h.quote_id AND h.facility_id=\(f.cart.facility)
                  AND h.id=\(f.booking.holdID)
                """)
            let transport = f.transport()
            #expect(try await f.worker(transport).reconcile().attempted == 0)
            #expect(await transport.requests.isEmpty)
            try await f.cart.checkReceipts(f.booking, count: 0)
        }
    }

    @Test func recoveryCannotReuseAnUnpaidEventIDOrOverwriteAnotherPayment() async throws {
        try await withMissingReceipt { f in
            let unpaid = CheckoutEventFixture(eventID: f.event.eventID, sessionID: f.checkout.sessionID,
                                               paid: false, paymentID: nil)
            try await f.signed(unpaid)
            #expect(try await f.worker(f.transport()).reconcile().failed == 1)
            try await f.cart.checkReceipts(f.booking, count: 1)
            try await f.cart.execute("""
                INSERT INTO public.checkout_event_receipts(event_id,facility_id,reservation_id,session_id,event_type,paid,payment_id)
                VALUES (\("evt_" + UUID().uuidString),\(f.cart.facility),\(f.booking.reservationID),\(f.checkout.sessionID),
                        'checkout.session.completed',true,'pi_other')
                """)
            let fixture = f.transport()
            #expect(try await f.worker(fixture).reconcile().attempted == 0)
            #expect(await fixture.requests.isEmpty)
            try await f.cart.checkReceipts(f.booking, count: 2)
        }
    }

    @Test func differentRecoveryEventsCannotBothWinTheSameBooking() async throws {
        actor Gate {
            let pair = AsyncStream<Void>.makeStream()
            var arrivals = 0
            func meet() async throws {
                arrivals += 1
                if arrivals == 2 { pair.continuation.finish() }
                for await _ in pair.stream {}
                try Task.checkCancellation()
            }
        }
        try await withMissingReceipt { f in
            let gate = Gate()
            let first = try f.worker(DuringLookup(fixture: f.transport()) { try await gate.meet() })
            let otherID = "evt_" + UUID().uuidString
            let second = try f.worker(DuringLookup(fixture: f.transport(otherID)) { try await gate.meet() }, eventID: otherID)
            async let left = first.reconcile()
            async let right = second.reconcile()
            let batches = try await [left, right]
            #expect(await gate.arrivals == 2)
            #expect(batches.reduce(0) { $0 + $1.recovered } == 1)
            #expect(batches.reduce(0) { $0 + $1.failed } == 1)
            #expect(batches.reduce(0) { $0 + $1.alreadyReceived } == 0)
            try await f.cart.checkReceipts(f.booking, count: 1)
            #expect(try await first.reconcile().attempted == 0)
        }
    }
}
