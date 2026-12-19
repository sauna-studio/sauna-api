import Foundation
import HTTPTypes
import HummingbirdTesting
import PostgresNIO
@testable import SaunaAPIDatabase
import Testing

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PGDATABASE"] == "sauna_atlas_replay"
    && ProcessInfo.processInfo.environment["PGPORT"] == "55433"
    && ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil,
    "Requires the isolated PostgreSQL integration fixture"))
struct StripeCheckoutIntegrationTests {
    private func reconcile(_ fixture: CartFixture, _ booking: ReservationResponse,
                           _ stripe: StripeSessionFixture) async throws {
        let deadline = try Date.ISO8601FormatStyle().parse(booking.expiresAt)
        let worker = try CheckoutCoordinator(client: fixture.base.pool, gateway: stripe.gateway())
        try await worker.reconcile(facilityID: fixture.facility, reservationID: booking.reservationID, clock: { deadline })
    }

    private func checkPendingPayment(_ fixture: CartFixture, _ booking: ReservationResponse,
                                     _ stripe: StripeSessionFixture) async throws {
        try await fixture.checkCheckout(booking, state: "payment_unresolved")
        let rows = try await fixture.base.pool.query("""
            SELECT 1 FROM public.checkout_attempts
            WHERE facility_id = \(fixture.facility) AND reservation_id = \(booking.reservationID)
              AND session_id = \(stripe.id) AND payment_id = \(stripe.paymentID)
              AND paid_at IS NULL AND refund_started_at IS NULL
            """).collect()
        #expect(rows.count == 1)
    }

    @Test func lostResponseUsesThePersistedKeyAndReleaseRequiresAnotherRead() async throws {
        let stripe = StripeSessionFixture([
            .disconnected, .session(.open), .session(.open),
            .session(.expired, replacing: "2000086400", with: "2000000180"), .disconnected,
            .session(.expired, replacing: "2000086400", with: "2000000180"),
        ])
        try await withCart(holdLifetime: 180, checkoutGateway: stripe.gateway()) { f, client in
            let booking = try await f.booking(client)
            checkFailure(try await f.checkout(client, booking), .serviceUnavailable)
            try await f.checkCheckout(booking, state: "creating")
            let link = try await f.checkout(client, booking)
            try #require(link.status == .ok)
            let body = try JSONSerialization.jsonObject(with: Data(link.body.readableBytesView)) as? [String: String]
            let expected = body == ["reservationID": booking.reservationID.uuidString,
                                    "checkoutURL": stripe.url, "expiresAt": booking.expiresAt]
            #expect(expected)
            let attempts = await stripe.requests
            try #require(attempts.count == 2)
            let rows = try await f.base.pool.query("""
                SELECT create_key, refund_key FROM public.checkout_attempts
                WHERE facility_id = \(f.facility) AND reservation_id = \(booking.reservationID)
                  AND session_id = \(stripe.id) AND currency = 'JPY' AND total_minor = 3200
                """)
            var correct = false
            for try await (createKey, refundKey) in rows.decode((UUID, UUID).self) {
                let form = String(decoding: attempts[0].body, as: UTF8.self)
                correct = attempts.allSatisfy { $0.headers["Idempotency-Key"] == createKey.uuidString }
                    && attempts[0].body == attempts[1].body && createKey != refundKey
                    && form.contains("unit_amount%5D=3200") && form.contains("currency%5D=jpy")
                    && !form.contains("expires_at") && !form.contains(booking.reservationID.uuidString)
                    && !form.contains(f.facility.uuidString) && !form.contains(createKey.uuidString)
                    && !form.contains(refundKey.uuidString)
            }
            #expect(correct)
            await #expect(throws: InventoryError.unavailable) { try await reconcile(f, booking, stripe) }
            try await f.checkCheckout(booking, state: "open")
            try await reconcile(f, booking, stripe)
            try await reconcile(f, booking, stripe)
            try await f.checkCheckout(booking, state: "expired", released: true)
            let methods = await stripe.requests.map { $0.method.rawValue }
            #expect(methods == ["POST", "POST", "GET", "POST", "GET", "GET"])
        }
    }

    @Test func paymentWinningTheExpiryRacePreservesItsIDThroughUnknownAndStaleReplies() async throws {
        for expiry in [StripeSessionFixture.Reply.error(400), .session(.expired), .disconnected] {
            let stripe = StripeSessionFixture([.session(.open), .session(.open), expiry, .session(.paid),
                                               .session(.processing), .session(.expired)])
            try await withCart(holdLifetime: 180, checkoutGateway: stripe.gateway()) { f, client in
                let booking = try await f.booking(client)
                let response = try await f.checkout(client, booking)
                try #require(response.status == .ok)
                for _ in 0..<3 {
                    try await reconcile(f, booking, stripe)
                    try await checkPendingPayment(f, booking, stripe)
                }
                try await f.checkProtected(client, booking)
                let methods = await stripe.requests.map { $0.method.rawValue }
                #expect(methods == ["POST", "GET", "POST", "GET", "GET", "GET"])
            }
        }
    }

    @Test func mismatchedAmountCannotBindButMissingURLKeepsTheSessionForExpiry() async throws {
        let stripe = StripeSessionFixture([
            .session(.open, replacing: "3200", with: "3201"),
            .session(.open, replacing: "\"url\":", with: "\"url\":null,\"ignored\":"),
            .session(.open), .session(.expired), .session(.expired),
        ])
        try await withCart(holdLifetime: 180, checkoutGateway: stripe.gateway()) { f, client in
            let booking = try await f.booking(client)
            checkFailure(try await f.checkout(client, booking), .serviceUnavailable)
            try await f.checkCheckout(booking, state: "creating")
            checkFailure(try await f.checkout(client, booking), .serviceUnavailable)
            try await f.checkCheckout(booking, state: "open")
            try await reconcile(f, booking, stripe)
            try await f.checkCheckout(booking, state: "expired", released: true)
        }
    }

    @Test func paymentSeenDuringExpireSurvivesFailedReadAndStaleExpiry() async throws {
        let stripe = StripeSessionFixture([.session(.open), .session(.open), .session(.paid),
                                           .disconnected, .session(.expired)])
        try await withCart(holdLifetime: 180, checkoutGateway: stripe.gateway()) { f, client in
            let booking = try await f.booking(client)
            let link = try await f.checkout(client, booking)
            try #require(link.status == .ok)
            await #expect(throws: InventoryError.unavailable) { try await reconcile(f, booking, stripe) }
            try await checkPendingPayment(f, booking, stripe)
            try await reconcile(f, booking, stripe)
            try await checkPendingPayment(f, booking, stripe)
            let methods = await stripe.requests.map { $0.method.rawValue }
            #expect(methods == ["POST", "GET", "POST", "GET", "GET"])
        }
    }

    @Test func completionWithoutPaymentIdentityBlocksAStaleUnpaidRelease() async throws {
        let stripe = StripeSessionFixture([
            .session(.paid, replacing: "\"payment_intent\":", with: "\"payment_intent\":null,\"ignored\":"),
            .session(.expired),
        ])
        try await withCart(holdLifetime: 180, checkoutGateway: stripe.gateway()) { f, client in
            let booking = try await f.booking(client)
            checkFailure(try await f.checkout(client, booking), .conflict)
            try await f.checkCheckout(booking, state: "payment_unresolved")
            try await reconcile(f, booking, stripe)
            try await f.checkCheckout(booking, state: "payment_unresolved")
            try await f.checkProtected(client, booking)
        }
    }
}
