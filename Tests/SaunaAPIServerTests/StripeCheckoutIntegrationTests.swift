import Foundation
import HTTPTypes
import HummingbirdTesting
import PostgresNIO
@testable import SaunaAPIDatabase
import Synchronization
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

    // Four tent-nights and six sauna-hours add up to 100,000,000,000,000,
    // one more than the largest amount that the Stripe gateway sends.
    private func excessiveBooking(_ fixture: CartFixture,
                                  _ client: any TestClientProtocol) async throws -> ReservationResponse {
        try await fixture.execute("""
            UPDATE public.products SET unit_price_minor=CASE WHEN id=\(fixture.stay) THEN 24999999999997 ELSE 2 END
            WHERE facility_id=\(fixture.facility) AND id IN (\(fixture.stay),\(fixture.shared))
            """)
        let booking = try await fixture.booking(client)
        try #require(booking.totalMinor == "100000000000000")
        return booking
    }

    @Test func anAmountStripeCannotAcceptLeavesTheBookingCancellable() async throws {
        let stripe = StripeSessionFixture([])
        try await withCart(holdLifetime: 180, checkoutGateway: stripe.gateway()) { f, client in
            let booking = try await excessiveBooking(f, client)
            for _ in 0..<2 {
                checkFailure(try await f.checkout(client, booking), .conflict)
                try await f.checkCheckout(booking, state: nil)
            }
            let cancelled = try await f.cancel(client, booking.holdID)
            #expect(cancelled.status == .noContent)
            try await f.counts(holds: 1, claims: 0, released: 5)
            try await f.checkSeats(client, remaining: 4)
            #expect(await stripe.requests.isEmpty)
        }
    }

    @Test func anAmountStripeCannotAcceptStillExpiresWithTheHold() async throws {
        let stripe = StripeSessionFixture([])
        try await withCart(holdLifetime: 180, checkoutGateway: stripe.gateway()) { f, client in
            let booking = try await excessiveBooking(f, client)
            checkFailure(try await f.checkout(client, booking), .conflict)
            let deadline = try Date.ISO8601FormatStyle().parse(booking.expiresAt)
            let expiry = InventoryExpiryStore(client: f.base.pool, facilityID: f.facility, asOf: deadline)
            #expect(try await expiry.expireNext())
            try await f.checkCheckout(booking, state: nil, released: true)
            #expect(await stripe.requests.isEmpty)
        }
    }

    @Test func aGatewayClockPastTheDeadlineDoesNotSaveAnUnsendableAttempt() async throws {
        let stripe = StripeSessionFixture([])
        try await withCart(holdLifetime: 180, checkoutGateway: stripe.gateway(now: { .distantFuture })) { f, client in
            let booking = try await f.booking(client)
            checkFailure(try await f.checkout(client, booking), .conflict)
            try await f.checkCheckout(booking, state: nil)
            let cancelled = try await f.cancel(client, booking.holdID)
            #expect(cancelled.status == .noContent)
            #expect(await stripe.requests.isEmpty)
        }
    }

    @Test func anotherGatewayIsNotBoundByTheStripeAmountLimit() async throws {
        let gateway = CheckoutStub()
        try await withCart(holdLifetime: 180, checkoutGateway: gateway) { f, client in
            let booking = try await excessiveBooking(f, client)
            let link = try await f.checkout(client, booking)
            #expect(link.status == .ok)
            try await f.checkCheckout(booking, state: "open")
            #expect(await gateway.createCount == 1)
        }
    }

    @Test func aSentAttemptStaysProtectedWhenTheGatewayWouldNoLongerStartIt() async throws {
        let stripe = StripeSessionFixture([.disconnected])
        let late = Mutex(false)
        let gateway = try stripe.gateway(now: { late.withLock { $0 } ? .distantFuture : Date() })
        try await withCart(holdLifetime: 180, checkoutGateway: gateway) { f, client in
            let booking = try await f.booking(client)
            checkFailure(try await f.checkout(client, booking), .serviceUnavailable)
            late.withLock { $0 = true }
            checkFailure(try await f.checkout(client, booking), .serviceUnavailable)
            try await f.checkCheckout(booking, state: "creating")
            try await f.checkProtected(client, booking)
            #expect(await stripe.requests.count == 1)
        }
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

    @Test func lostCreationReplyIsRecoveredFromALaterPageWithoutASecondCreate() async throws {
        let stripe = StripeSessionFixture([
            .disconnected, .list([.other("cs_test_cursor")], more: true), .list([.candidate(.open)]),
            .session(.open), .session(.expired), .session(.expired),
        ])
        try await withCart(holdLifetime: 180, checkoutGateway: stripe.gateway()) { f, client in
            let booking = try await f.booking(client)
            checkFailure(try await f.checkout(client, booking), .serviceUnavailable)
            try await f.checkCheckout(booking, state: "creating")
            try await reconcile(f, booking, stripe)
            try await f.checkCheckout(booking, state: "expired", released: true)
            let rows = try await f.base.pool.query("""
                SELECT floor(extract(epoch FROM created_at))::bigint FROM public.checkout_attempts
                WHERE facility_id = \(f.facility) AND reservation_id = \(booking.reservationID)
                  AND session_id = \(stripe.id)
                """)
            var seconds = [Int64]()
            for try await value in rows.decode(Int64.self) { seconds.append(value) }
            let start = try #require(seconds.first)
            let list = StripeSessionFixture.sessions + "?created%5Bgte%5D=\(start)&limit=10"
            let session = StripeSessionFixture.sessions + "/" + stripe.id
            let requests = await stripe.requests
            let paths = requests.map(\.path) == [StripeSessionFixture.sessions, list,
                list + "&starting_after=cs_test_cursor", session, session + "/expire", session]
            #expect(paths)
            #expect(requests.map { $0.method.rawValue } == ["POST", "GET", "GET", "GET", "POST", "GET"])
        }
    }

    @Test func incompleteOrAmbiguousLookupKeepsAllClaimsUntilThePaymentIsFound() async throws {
        let stripe = StripeSessionFixture([
            .disconnected, .list([]),
            .list([.candidate(.open)], more: true), .error(429),
            .list([.candidate(.open)], more: true), .list([.candidate(.paid)]),
            .list([.candidate(.open)]), .disconnected,
            .list([.candidate(.open)]), .session(.paid),
        ])
        try await withCart(holdLifetime: 180, checkoutGateway: stripe.gateway()) { f, client in
            let booking = try await f.booking(client)
            checkFailure(try await f.checkout(client, booking), .serviceUnavailable)
            try await reconcile(f, booking, stripe)
            try await f.checkCheckout(booking, state: "creating")
            for step in 0..<3 {
                await #expect(throws: InventoryError.unavailable) { try await reconcile(f, booking, stripe) }
                try await f.checkCheckout(booking, state: "creating")
                if step >= 1 { checkFailure(try await f.checkout(client, booking), .conflict) }
            }
            try await f.checkProtected(client, booking)
            try await reconcile(f, booking, stripe)
            try await checkPendingPayment(f, booking, stripe)
            let requests = await stripe.requests
            #expect(requests.count == 10)
            #expect(requests.dropFirst().allSatisfy { $0.method == .get })
        }
    }

    @Test(arguments: [StripeSessionFixture.Status.open, .expired])
    func paymentSeenOnTheListSurvivesAFailedReadAndTwoStaleResponses(_ stale: StripeSessionFixture.Status) async throws {
        let stripe = StripeSessionFixture([
            .disconnected, .list([.candidate(.paid)]), .disconnected,
            .list([.candidate(.open)]), .session(stale), .session(.paid),
        ])
        try await withCart(holdLifetime: 180, checkoutGateway: stripe.gateway()) { f, client in
            let booking = try await f.booking(client)
            checkFailure(try await f.checkout(client, booking), .serviceUnavailable)
            await #expect(throws: InventoryError.unavailable) { try await reconcile(f, booking, stripe) }
            let rows = try await f.base.pool.query("""
                SELECT 1 FROM public.checkout_attempts JOIN public.checkout_completion_observations
                  USING (facility_id,reservation_id)
                WHERE facility_id = \(f.facility) AND reservation_id = \(booking.reservationID) AND state = 'creating'
                  AND session_id IS NULL AND payment_id IS NULL AND paid_at IS NULL
                """).collect()
            #expect(rows.count == 1)
            checkFailure(try await f.checkout(client, booking), .conflict)
            try await f.checkProtected(client, booking)
            try await reconcile(f, booking, stripe)
            try await f.checkCheckout(booking, state: "payment_unresolved")
            try await reconcile(f, booking, stripe)
            try await checkPendingPayment(f, booking, stripe)
            try await f.checkProtected(client, booking)
            let methods = await stripe.requests.map { $0.method.rawValue }
            #expect(methods == ["POST", "GET", "GET", "GET", "GET", "GET"])
        }
    }

    @Test func aRepeatedCompletionSurvivesPaginationFailureAndAmbiguityWithoutBindingIDs() async throws {
        let stripe = StripeSessionFixture([
            .disconnected, .list([.candidate(.processing)], more: true), .error(500),
            .list([.candidate(.open)], more: true), .list([.candidate(.paid, id: "cs_test_other")]),
            .list([.candidate(.paid)], replacing: "\"complete\"", with: "null"),
            .list([.candidate(.paid)]), .session(.paid),
        ])
        try await withCart(holdLifetime: 180, checkoutGateway: stripe.gateway()) { f, client in
            let booking = try await f.booking(client)
            checkFailure(try await f.checkout(client, booking), .serviceUnavailable)
            for _ in 0..<3 {
                await #expect(throws: InventoryError.unavailable) { try await reconcile(f, booking, stripe) }
                let rows = try await f.base.pool.query("""
                    SELECT 1 FROM public.checkout_attempts JOIN public.checkout_completion_observations
                      USING (facility_id,reservation_id)
                    WHERE facility_id = \(f.facility) AND reservation_id = \(booking.reservationID)
                      AND session_id IS NULL AND payment_id IS NULL AND paid_at IS NULL
                    """).collect()
                #expect(rows.count == 1)
                checkFailure(try await f.checkout(client, booking), .conflict)
                try await f.checkCheckout(booking, state: "creating")
            }
            try await reconcile(f, booking, stripe)
            try await checkPendingPayment(f, booking, stripe)
            #expect(await stripe.requests.count == 8)
        }
    }

    @Test func anOpenSessionSavedDuringPaginationIsProtectedEvenWhenTheNextReadFails() async throws {
        let stripe = StripeSessionFixture([
            .disconnected, .list([.candidate(.paid)]), .session(.open), .disconnected, .session(.expired),
        ])
        try await withCart(holdLifetime: 180, checkoutGateway: stripe.gateway()) { f, client in
            let booking = try await f.booking(client)
            checkFailure(try await f.checkout(client, booking), .serviceUnavailable)
            await stripe.whenListing {
                let link = try await f.checkout(client, booking)
                try #require(link.status == .ok)
                try await f.checkCheckout(booking, state: "open")
            }
            await #expect(throws: InventoryError.unavailable) { try await reconcile(f, booking, stripe) }
            try await f.checkCheckout(booking, state: "payment_unresolved")
            try await reconcile(f, booking, stripe)
            try await f.checkCheckout(booking, state: "payment_unresolved")
            try await f.checkProtected(client, booking)
            let methods = await stripe.requests.map { $0.method.rawValue }
            #expect(methods == ["POST", "GET", "POST", "GET", "GET"])
        }
    }

    @Test func listedCompletionBlocksStaleExpiryUntilSignedRedeliveryCanIdentifyPayment() async throws {
        let stripe = StripeSessionFixture([
            .disconnected, .list([.candidate(.paid)]), .session(.open), .session(.expired), .session(.expired),
        ])
        try await withCart(holdLifetime: 180, checkoutGateway: stripe.gateway()) { f, client in
            let booking = try await f.booking(client)
            checkFailure(try await f.checkout(client, booking), .serviceUnavailable)
            let inbox = CheckoutEventStore(client: f.base.pool)
            let event = CheckoutEventFixture(sessionID: stripe.id, paymentID: stripe.paymentID)
            await #expect(throws: InventoryError.notAvailable) { try await inbox.record(event.signed()) }
            for _ in 0..<2 {
                try await reconcile(f, booking, stripe)
                try await f.checkCheckout(booking, state: "payment_unresolved")
            }
            let rows = try await f.base.pool.query("""
                SELECT 1 FROM public.checkout_attempts
                WHERE facility_id = \(f.facility) AND reservation_id = \(booking.reservationID)
                  AND session_id = \(stripe.id) AND payment_id IS NULL AND paid_at IS NULL
                """).collect()
            #expect(rows.count == 1)
            #expect(try await inbox.record(event.signed(at: 1_700_001_000)) == .recorded)
            #expect(try await inbox.record(event.signed(at: 1_700_002_000)) == .duplicate)
            try await f.checkReceipts(booking, count: 1)
            try await reconcile(f, booking, stripe)
            try await checkPendingPayment(f, booking, stripe)
            try await f.checkProtected(client, booking)
            let methods = await stripe.requests.map { $0.method.rawValue }
            #expect(methods == ["POST", "GET", "GET", "GET", "GET"])
        }
    }

    @Test func aCustomerRetryDuringLookupCannotExpireADifferentSessionOrAPaidBooking() async throws {
        for same in [false, true] {
            let id = "cs_test_" + UUID().uuidString
            let retryID = same ? id : "cs_test_" + UUID().uuidString
            let stripe = StripeSessionFixture([
                .disconnected, .list([.candidate(.open)]), .session(.open),
                .session(.open, replacing: id, with: retryID),
            ], id: id)
            try await withCart(holdLifetime: 180, checkoutGateway: stripe.gateway()) { f, client in
                let booking = try await f.booking(client)
                checkFailure(try await f.checkout(client, booking), .serviceUnavailable)
                await stripe.whenReading {
                    let link = try await f.checkout(client, booking)
                    try #require(link.status == .ok)
                    if same {
                        let inbox = CheckoutEventStore(client: f.base.pool)
                        let event = CheckoutEventFixture(sessionID: id, paymentID: stripe.paymentID)
                        #expect(try await inbox.record(event.signed()) == .recorded)
                    }
                }
                if same {
                    try await reconcile(f, booking, stripe)
                    try await checkPendingPayment(f, booking, stripe)
                } else {
                    await #expect(throws: InventoryError.unavailable) { try await reconcile(f, booking, stripe) }
                    try await f.checkCheckout(booking, state: "open")
                }
                let rows = try await f.base.pool.query("""
                    SELECT 1 FROM public.checkout_attempts WHERE facility_id = \(f.facility)
                      AND reservation_id = \(booking.reservationID) AND session_id = \(retryID)
                    """).collect()
                #expect(rows.count == 1)
                try await f.checkProtected(client, booking)
                let requests = await stripe.requests
                try #require(requests.count == 4)
                let expected = requests.map(\.method) == [.post, .get, .get, .post]
                    && requests[0].path == requests[3].path && requests[0].headers == requests[3].headers
                    && requests[0].body == requests[3].body
                #expect(expected)
            }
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
