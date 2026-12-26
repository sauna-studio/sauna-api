import Foundation
import HTTPTypes
import HummingbirdTesting
import NIOCore
import PostgresNIO
@testable import SaunaAPIDatabase
import SaunaAPIIdentity
import Synchronization
import Testing

struct GatewayPause: Sendable {
    private let request = AsyncStream<Void>.makeStream()
    private let reply = AsyncStream<Void>.makeStream()

    func waitForCancellation() async {
        request.continuation.yield(())
        for await _ in reply.stream { break }
    }

    func cancelDuringRequest(_ operation: @escaping @Sendable () async throws -> Void) async {
        let task = Task {
            defer { request.continuation.finish() }
            try await operation()
        }
        let reached = await request.stream.first(where: { _ in true }) != nil
        #expect(reached)
        task.cancel()
        reply.continuation.finish()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

actor CheckoutStub: CheckoutGateway {
    enum Fault: Sendable { case lostResponse, wrongAmount, wrongCurrency, liveMode, foreignHost, otherSession }
    enum RefundFault: Sendable { case lostResponse, wrongAmount, wrongCurrency, wrongPaymentID, noIdentifier }
    enum Failure: Error { case unexpectedRequest, lostResponse }

    nonisolated let sessionID: String
    nonisolated let paymentID = "pi_K" + UUID().uuidString
    nonisolated var otherPaymentID: String { paymentID.replacingOccurrences(of: "K", with: "\u{212A}") }
    nonisolated let refundID = "re_" + UUID().uuidString
    nonisolated let chargeID = "ch_" + UUID().uuidString
    nonisolated var url: String { "https://checkout.stripe.com/c/pay/" + sessionID }
    private(set) var orders: [CheckoutOrder] = []
    private(set) var refundKeys: [UUID] = []
    private(set) var refundSearchKeys: [UUID] = []
    var createCount: Int { orders.count }
    var refundCount: Int { refundKeys.count }
    private var recoveryIDs: [UUID] = []
    var recoveries: Int { recoveryIDs.count }
    private(set) var retrievals = 0
    private(set) var expirations = 0
    private(set) var refundLookups = 0
    private let currency: String
    private let fault: Fault?
    private var refundFault: RefundFault?
    private var state: CheckoutSnapshot.State?
    private var afterExpire: CheckoutSnapshot.State = .expiredUnpaid
    private var expireThrows = false
    private var refundState: CheckoutRefund.State = .succeeded
    private var canRecover = false
    private var onCreate: (@Sendable () async throws -> Void)?
    private var onRecover: (@Sendable () async throws -> Void)?
    private var onRetrieve: (@Sendable () async throws -> Void)?
    private var onExpire: (@Sendable () async throws -> Void)?
    private var onSearchMiss: (@Sendable () async throws -> Void)?
    private var onRefund: (@Sendable () async throws -> Void)?
    private var onRefundLookup: (@Sendable () async throws -> Void)?

    init(_ fault: Fault? = nil, currency: String = "JPY", sessionID: String = "cs_test_" + UUID().uuidString) {
        self.fault = fault
        self.currency = currency
        self.sessionID = sessionID
    }

    func whenCreating(_ action: @escaping @Sendable () async throws -> Void) { onCreate = action }
    func whenRecovering(_ action: @escaping @Sendable () async throws -> Void) { onRecover = action }
    func recoveredInOrder(_ expected: [UUID]) -> Bool { recoveryIDs == expected }
    func whenRetrieving(_ action: @escaping @Sendable () async throws -> Void) { onRetrieve = action }
    func whenExpiring(_ action: @escaping @Sendable () async throws -> Void) { onExpire = action }
    func whenRefundNotFound(_ action: @escaping @Sendable () async throws -> Void) { onSearchMiss = action }
    func whenRefunding(_ action: @escaping @Sendable () async throws -> Void) { onRefund = action }
    func whenLookingUpRefund(_ action: @escaping @Sendable () async throws -> Void) { onRefundLookup = action }
    func allowRecovery() { canRecover = true }
    func setSession(_ value: CheckoutSnapshot.State) { state = value }
    func onExpiry(_ result: CheckoutSnapshot.State, thenThrow: Bool = false) {
        afterExpire = result
        expireThrows = thenThrow
    }
    func setRefund(_ value: CheckoutRefund.State, fault: RefundFault? = nil) {
        refundState = value
        refundFault = fault
    }

    nonisolated func canStart(_ terms: CheckoutTerms) -> Bool { true }

    func create(_ order: CheckoutOrder) async throws -> CheckoutSnapshot {
        orders.append(order)
        if let action = onCreate {
            onCreate = nil
            try await action()
        }
        if fault == .lostResponse { throw Failure.lostResponse }
        return try snapshot()
    }

    func recover(_ order: CheckoutOrder, createdAt: Date,
                 onCompletion: @Sendable () async throws -> Void) async throws -> CheckoutSnapshot? {
        recoveryIDs.append(order.reservationID)
        if let action = onRecover {
            onRecover = nil
            try await action()
        }
        guard canRecover, order == orders.first else { return nil }
        return try snapshot()
    }

    func retrieve(sessionID: String, for order: CheckoutOrder) async throws -> CheckoutSnapshot {
        retrievals += 1
        guard sessionID == self.sessionID else { throw Failure.unexpectedRequest }
        let result = try snapshot()
        if let action = onRetrieve {
            onRetrieve = nil
            try await action()
        }
        return result
    }

    func expire(sessionID: String, for order: CheckoutOrder) async throws -> CheckoutSnapshot {
        guard sessionID == self.sessionID else { throw Failure.unexpectedRequest }
        expirations += 1
        state = afterExpire
        if let action = onExpire {
            onExpire = nil
            try await action()
        }
        if expireThrows { throw Failure.lostResponse }
        return try snapshot()
    }

    private func snapshot() throws -> CheckoutSnapshot {
        guard var order = orders.first else { throw Failure.unexpectedRequest }
        if fault == .wrongAmount || fault == .wrongCurrency {
            order = .init(facilityID: order.facilityID, reservationID: order.reservationID,
                          currency: fault == .wrongCurrency ? "\u{212A}RW" : order.currency,
                          totalMinor: fault == .wrongAmount ? 1 : order.totalMinor,
                          expiresAt: order.expiresAt, createKey: order.createKey)
        }
        let link = switch fault {
        case .foreignHost: "https://checkout.stripe.com.example.invalid/c/pay/" + sessionID
        case .otherSession: "https://checkout.stripe.com/c/pay/cs_test_another"
        default: url
        }
        return .init(order: order, sessionID: sessionID, liveMode: fault == .liveMode, state: state ?? .open(url: link))
    }

    private func verify(_ target: CheckoutRefundTarget) throws {
        guard target.paymentID.utf8.elementsEqual(paymentID.utf8), target.sessionID == sessionID,
              target.order == orders.first,
              target.order.currency.utf8.elementsEqual(currency.utf8), target.order.totalMinor == 3200 else {
            throw Failure.unexpectedRequest
        }
    }

    private func refund(_ target: CheckoutRefundTarget) async throws -> CheckoutRefund {
        try verify(target)
        refundKeys.append(target.key)
        if refundFault == .lostResponse { throw Failure.lostResponse }
        let response = refundResult
        if let action = onRefund {
            onRefund = nil
            try await action()
        }
        return response
    }

    func findRefund(for target: CheckoutRefundTarget,
                    onRefund: @escaping @Sendable () async throws -> Void) async throws -> CheckoutRefundLookup {
        try verify(target)
        refundSearchKeys.append(target.key)
        if canRecover, refundKeys.contains(target.key) { return .found(refundResult) }
        if let action = onSearchMiss {
            onSearchMiss = nil
            try await action()
        }
        return .unrefunded(chargeID: chargeID) { try await self.refund(target) }
    }

    func retrieveRefund(refundID: String, for target: CheckoutRefundTarget) async throws -> CheckoutRefund {
        try verify(target)
        guard refundID == self.refundID else { throw Failure.unexpectedRequest }
        refundLookups += 1
        // Capture the earlier reply before a second reconciliation can finish.
        let response = refundResult
        if let action = onRefundLookup {
            onRefundLookup = nil
            try await action()
        }
        return response
    }

    private var refundResult: CheckoutRefund {
        .init(refundID: refundFault == .noIdentifier ? nil : refundID, chargeID: chargeID,
              paymentID: refundFault == .wrongPaymentID ? otherPaymentID : paymentID,
              currency: refundFault == .wrongCurrency ? "\u{212A}RW" : currency,
              amountMinor: refundFault == .wrongAmount ? 1 : 3200, liveMode: false, state: refundState)
    }
}

private extension ReservationResponse {
    var deadline: Date { get throws { try Date.ISO8601FormatStyle().parse(expiresAt) } }
    var request: String { #"{"reservationID":"\#(reservationID)"}"# }
}

extension CartFixture {
    var checkoutPath: String { "/facilities/\(facility)/checkout-sessions" }

    func checkReceipts(_ booking: ReservationResponse, count: Int64) async throws {
        let rows = try await base.pool.query("""
            SELECT count(*) FROM public.checkout_event_receipts
            WHERE facility_id=\(facility) AND reservation_id=\(booking.reservationID)
            """)
        var values = [Int64]()
        for try await value in rows.decode(Int64.self) { values.append(value) }
        #expect(values == [count])
    }

    func booking(_ client: any TestClientProtocol, currency: String = "JPY") async throws -> ReservationResponse {
        if currency != "JPY" {
            try await execute("UPDATE public.products SET currency=\(currency) WHERE facility_id=\(facility)")
        }
        let hold = try await self.hold(client)
        return try await decodeReservation(reserve(client, hold.holdID))
    }

    func checkout(_ client: any TestClientProtocol, _ booking: ReservationResponse) async throws -> TestResponse {
        try await client.execute(uri: checkoutPath, method: .post, headers: headers, body: .init(string: booking.request))
    }

    func installPendingRefund(_ id: String, for booking: ReservationResponse) async throws {
        try await execute("""
            WITH bound AS (
                INSERT INTO public.refund_bindings
                    (refund_id,facility_id,reservation_id,payment_id,paid_at,expires_at,late_refund_id)
                SELECT \(id),facility_id,reservation_id,payment_id,paid_at,expires_at,\(id)
                FROM public.checkout_attempts
                WHERE facility_id=\(facility) AND reservation_id=\(booking.reservationID) AND state='refunding'
            )
            UPDATE public.checkout_attempts SET state='refund_pending',refund_id=\(id)
            WHERE facility_id=\(facility) AND reservation_id=\(booking.reservationID) AND state='refunding'
            """)
        let recorded = try await base.pool.query("""
            SELECT 1 FROM public.checkout_attempts WHERE facility_id=\(facility)
              AND reservation_id=\(booking.reservationID) AND state='refund_pending' AND refund_id=\(id)
            """).collect()
        #expect(recorded.count == 1)
    }

    func checkCheckout(_ booking: ReservationResponse, state: String?, released: Bool = false) async throws {
        let rows = try await base.pool.query("""
            SELECT state FROM public.checkout_attempts
            WHERE facility_id=\(facility) AND reservation_id=\(booking.reservationID)
            """)
        var values = [String]()
        for try await value in rows.decode(String.self) { values.append(value) }
        #expect(values == (state.map { [$0] } ?? []))
        let status = released ? "expired" : "pending_payment"
        try await checkAggregate(booking.holdID, hold: status, reservation: status, payment: "not_started")
        try await counts(holds: 1, claims: released ? 0 : 5, released: released ? 5 : 0)
    }

    func checkProtected(_ client: any TestClientProtocol, _ booking: ReservationResponse) async throws {
        checkFailure(try await cancel(client, booking.holdID), .conflict)
        checkFailure(try await reserve(client, booking.holdID), .conflict)
        let expiry = try InventoryExpiryStore(client: base.pool, facilityID: facility, asOf: booking.deadline)
        #expect(try await expiry.expireNext() == false)
        try await checkSeats(client, remaining: 1)
    }

    func checkKeys(_ booking: ReservationResponse, gateway: CheckoutStub) async throws {
        let rows = try await base.pool.query("""
            SELECT create_key, refund_key FROM public.checkout_attempts
            WHERE facility_id=\(facility) AND reservation_id=\(booking.reservationID)
              AND user_id=\(base.customer.session.subject.userID) AND currency=\(booking.currency) AND total_minor=3200
            """)
        let orders = await gateway.orders
        let refunds = await gateway.refundKeys
        let searches = await gateway.refundSearchKeys
        var matched = false
        for try await (createKey, refundKey) in rows.decode((UUID, UUID).self) {
            let expected = try CheckoutOrder(facilityID: facility, reservationID: booking.reservationID,
                currency: booking.currency, totalMinor: 3200, expiresAt: booking.deadline, createKey: createKey)
            matched = createKey != refundKey && !orders.isEmpty && orders.allSatisfy { $0 == expected }
                && refunds.allSatisfy { $0 == refundKey } && searches.allSatisfy { $0 == refundKey }
        }
        #expect(matched)
    }
}

private func checkLink(_ response: TestResponse, _ booking: ReservationResponse, _ gateway: CheckoutStub) throws {
    let status = response.status.code
    try #require(status == HTTPResponse.Status.ok.code, "Checkout HTTP status \(status)")
    #expect(response.headers[.cacheControl] == "no-store")
    let noCookie = response.headers[.setCookie] == nil
    #expect(noCookie)
    let data = Data(response.body.readableBytesView)
    let body = try JSONSerialization.jsonObject(with: data) as? [String: String]
    let matches = body == ["reservationID": booking.reservationID.uuidString,
                           "checkoutURL": gateway.url, "expiresAt": booking.expiresAt]
    #expect(matches)
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PGDATABASE"] == "sauna_atlas_replay"
                             && ProcessInfo.processInfo.environment["PGPORT"] == "55433"
                             && ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil,
                             "Requires the isolated PostgreSQL integration fixture"))
struct CheckoutHTTPTests {
    @Test func absentGatewayLeavesTheBookingEligibleForCancellation() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let booking = try await f.booking(client)
            checkFailure(try await f.checkout(client, booking), .serviceUnavailable)
            try await f.checkCheckout(booking, state: nil)
            let cancelled = try await f.cancel(client, booking.holdID)
            #expect(cancelled.status == .noContent)
        }
    }

    @Test func aLostCheckoutResponseHidesTheReservationEvenWhileTheLinkSaysNotStarted() async throws {
        let gateway = CheckoutStub(.lostResponse)
        try await withCart(holdLifetime: 180, checkoutGateway: gateway) { f, client in
            let booking = try await f.booking(client)
            checkFailure(try await f.checkout(client, booking), .serviceUnavailable)
            try await f.checkCheckout(booking, state: "creating")
            try await f.checkHiddenBooking(client, booking.reservationID)
            #expect(await gateway.createCount == 1)
        }
    }

    @Test func onlyTheCurrentOwnerCanRequestTheServerComputedTotal() async throws {
        let gateway = CheckoutStub()
        try await withCart(holdLifetime: 180, checkoutGateway: gateway) { f, client in
            let booking = try await f.booking(client)
            let id = booking.reservationID
            let path = f.checkoutPath
            let other = try await f.customer(for: f.base.managerID)
            for body in [
                #"{"reservationID":"\#(id)","totalMinor":"1"}"#,
                #"{"reservationID":"\#(id)","currency":"USD"}"#,
                #"{"reservationID":"\#(id)","reservation\u0049D":"\#(id)"}"#,
                #"{"reservationID":"bad"}"#
            ] {
                try await f.reject(client, .badRequest, uri: path, body: body)
            }
            try await f.reject(client, .badRequest, uri: path + "?totalMinor=1", body: booking.request)
            let wrong = "/facilities/\(f.base.facilityB)/checkout-sessions"
            try await f.reject(client, .notFound, uri: wrong, body: booking.request)
            try await f.reject(client, .notFound, uri: path, headers: customerHeaders(other), body: booking.request)
            try await f.reject(client, .forbidden, uri: path, headers: f.base.headers(f.base.staff), body: booking.request)
            for field in [HTTPField.Name.cookie, cartCSRF] {
                var headers = f.headers
                headers[field] = nil
                try await f.reject(client, .unauthorized, uri: path, headers: headers, body: booking.request)
            }
            var invalid = f.headers
            invalid[cartCSRF] = other.session.csrfToken
            try await f.reject(client, .unauthorized, uri: path, headers: invalid, body: booking.request)
            try await f.execute("UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE user_id=\(f.base.customer.session.subject.userID)")
            checkFailure(try await f.checkout(client, booking), .unauthorized)
            #expect(await gateway.createCount == 0)
            try await f.checkCheckout(booking, state: nil)
        }
    }

    @Test func concurrentStartsAndReloadReuseTheSamePersistedOrderAndDeadline() async throws {
        let gateway = CheckoutStub()
        try await withCart(holdLifetime: 180, setup: .ahc(), checkoutGateway: gateway) { f, client in
            let booking = try await f.booking(client)
            try await f.execute("UPDATE public.products SET unit_price_minor=1 WHERE facility_id=\(f.facility)")
            let responses = try await f.raceBehindFacilityLock(
                { try await f.checkout(client, booking) }, { try await f.checkout(client, booking) })
            #expect(responses.count == 2)
            for response in responses { try checkLink(response, booking, gateway) }
            try await checkLink(f.checkout(client, booking), booking, gateway)
            try await f.checkKeys(booking, gateway: gateway)
            try await f.checkProtected(client, booking)
            try await f.checkCheckout(booking, state: "open")
        }
    }

    @Test func invalidProviderDataCannotExposeALinkOrReleaseInventory() async throws {
        for fault in [CheckoutStub.Fault.wrongAmount, .wrongCurrency, .liveMode, .foreignHost, .otherSession] {
            let currency = fault == .wrongCurrency ? "KRW" : "JPY"
            let gateway = CheckoutStub(fault, currency: currency)
            try await withCart(holdLifetime: 180, checkoutGateway: gateway) { f, client in
                let booking = try await f.booking(client, currency: currency)
                #expect(booking.currency == currency)
                let response = try await f.checkout(client, booking)
                checkFailure(response, .serviceUnavailable)
                let sanitized = String(decoding: response.body.readableBytesView, as: UTF8.self)
                    == #"{"type":"about:blank","title":"Service Unavailable","status":503}"#
                #expect(sanitized)
                if fault == .wrongCurrency {
                    try await f.checkCheckout(booking, state: "creating")
                }
                try await f.checkProtected(client, booking)
            }
        }
    }

    @Test func revocationDuringGatewayDispatchPreventsServingTheCheckoutLink() async throws {
        let gateway = CheckoutStub()
        try await withCart(holdLifetime: 180, checkoutGateway: gateway) { f, client in
            let booking = try await f.booking(client)
            await gateway.whenCreating {
                try await f.execute("""
                    UPDATE public.auth_sessions SET revoked_at=clock_timestamp()
                    WHERE user_id=\(f.base.customer.session.subject.userID)
                    """)
            }
            checkFailure(try await f.checkout(client, booking), .unauthorized)
            try await f.checkCheckout(booking, state: "open")
            let worker = CheckoutCoordinator(client: f.base.pool, gateway: gateway)
            let deadline = try booking.deadline
            try await worker.reconcile(facilityID: f.facility, reservationID: booking.reservationID, clock: { deadline })
            #expect(await gateway.recoveries == 0)
            #expect(await gateway.expirations == 1)
            try await f.checkCheckout(booking, state: "expired", released: true)
        }
    }

    @Test func elapsedHoldNeverReachesTheGateway() async throws {
        let gateway = CheckoutStub()
        try await withCart(holdLifetime: 180, checkoutGateway: gateway) { f, client in
            let booking = try await f.booking(client)
            try await f.elapse(booking.holdID, pending: true)
            checkFailure(try await f.checkout(client, booking), .conflict)
            #expect(await gateway.createCount == 0)
            try await f.checkCheckout(booking, state: nil)
        }
    }

    @Test func creationIsCommittedBeforeDispatchAndLostResponseCannotReopenTheHold() async throws {
        let gateway = CheckoutStub(.lostResponse)
        try await withCart(holdLifetime: 180, setup: .ahc(), checkoutGateway: gateway) { f, client in
            let booking = try await f.booking(client)
            await gateway.whenCreating {
                try await f.checkCheckout(booking, state: "creating")
                try await f.checkProtected(client, booking)
            }
            checkFailure(try await f.checkout(client, booking), .serviceUnavailable)
            try await f.checkProtected(client, booking)
            try await f.checkKeys(booking, gateway: gateway)
            let worker = CheckoutCoordinator(client: f.base.pool, gateway: gateway)
            let deadline = try booking.deadline
            try await worker.reconcile(facilityID: f.facility, reservationID: booking.reservationID, clock: { deadline })
            try await f.checkCheckout(booking, state: "creating")
            await gateway.allowRecovery()
            try await worker.reconcile(facilityID: f.facility, reservationID: booking.reservationID, clock: { deadline })
            try await f.checkCheckout(booking, state: "expired", released: true)
            #expect(await gateway.createCount == 1)
        }
    }

    func withOpenCheckout(
        currency: String = "JPY",
        _ test: @escaping @Sendable (CartFixture, ReservationResponse, CheckoutStub, Date,
                                    @escaping @Sendable (Date) async throws -> Void) async throws -> Void
    ) async throws {
        let gateway = CheckoutStub(currency: currency)
        try await withCart(holdLifetime: 180, checkoutGateway: gateway) { f, client in
            let booking = try await f.booking(client, currency: currency)
            #expect(booking.currency == currency)
            try await checkLink(f.checkout(client, booking), booking, gateway)
            let worker = CheckoutCoordinator(client: f.base.pool, gateway: gateway)
            try await test(f, booking, gateway, booking.deadline) { date in
                try await worker.reconcile(facilityID: f.facility, reservationID: booking.reservationID, clock: { date })
            }
            try await f.checkKeys(booking, gateway: gateway)
        }
    }

    @Test func expiryRequiresRetrievingTheFinalUnpaidStateEvenWhenExpireTimesOut() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            try await reconcile(deadline.addingTimeInterval(-0.001))
            #expect(await gateway.expirations == 0)
            try await f.checkCheckout(booking, state: "open")
            await gateway.onExpiry(.unknown, thenThrow: true)
            try await reconcile(deadline)
            #expect(await gateway.expirations == 1)
            try await f.checkCheckout(booking, state: "open")
            await gateway.setSession(.expiredUnpaid)
            try await reconcile(deadline)
            try await reconcile(deadline.addingTimeInterval(60))
            try await f.checkCheckout(booking, state: "expired", released: true)
            #expect(await gateway.expirations == 1)
        }
    }

    @Test func recoveredCheckoutIsSavedBeforeExpirationEvenIfTheFinalReadFails() async throws {
        let gateway = CheckoutStub(.lostResponse)
        try await withCart(holdLifetime: 180, checkoutGateway: gateway) { f, client in
            let booking = try await f.booking(client)
            checkFailure(try await f.checkout(client, booking), .serviceUnavailable)
            let worker = CheckoutCoordinator(client: f.base.pool, gateway: gateway)
            let deadline = try booking.deadline
            await gateway.allowRecovery()
            await gateway.whenRetrieving { throw CheckoutStub.Failure.lostResponse }
            await #expect(throws: CheckoutStub.Failure.lostResponse) {
                try await worker.reconcile(facilityID: f.facility, reservationID: booking.reservationID,
                                           clock: { deadline })
            }
            try await f.checkCheckout(booking, state: "open")
            try await worker.reconcile(facilityID: f.facility, reservationID: booking.reservationID,
                                       clock: { deadline })
            #expect(await gateway.recoveries == 1)
            #expect(await gateway.expirations == 1)
            #expect(await gateway.retrievals == 2)
            try await f.checkCheckout(booking, state: "expired", released: true)
        }
    }

    @Test(arguments: [false, true])
    func latePaymentRecoveredAfterCreationUsesThePersistedSessionState(observed: Bool) async throws {
        let gateway = CheckoutStub(.lostResponse)
        try await withCart(holdLifetime: 180, checkoutGateway: gateway) { f, client in
            let booking = try await f.booking(client)
            checkFailure(try await f.checkout(client, booking), .serviceUnavailable)
            try await f.checkCheckout(booking, state: "creating")
            let deadline = try booking.deadline
            if observed {
                try await f.execute("""
                    INSERT INTO public.checkout_completion_observations(facility_id,reservation_id)
                    VALUES (\(f.facility),\(booking.reservationID))
                    """)
            }
            await gateway.allowRecovery()
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            let store = CheckoutReconciliationStore(client: f.base.pool, facilityID: f.facility,
                                                    gateway: gateway, clock: { deadline })
            let batch = try await store.reconcile()
            #expect(batch.failed == 0)
            #expect(await gateway.recoveries == 1)
            #expect(await gateway.refundCount == 1)
            let previous = observed ? "payment_unresolved" : "open"
            try await f.checkRefundHistory(booking, [previous + " -> refunding", "refunding -> refunded"])
            try await f.checkCheckout(booking, state: "refunded", released: true)
            try await f.checkKeys(booking, gateway: gateway)
        }
    }

    @Test func recoveredSessionFromAnotherFacilityCannotBeExpired() async throws {
        try await withOpenCheckout { f, booking, original, _, _ in
            let gateway = CheckoutStub(.lostResponse, sessionID: original.sessionID)
            try await withCart(holdLifetime: 180, checkoutGateway: gateway) { other, client in
                let second = try await other.booking(client)
                checkFailure(try await other.checkout(client, second), .serviceUnavailable)
                await gateway.allowRecovery()
                let worker = CheckoutCoordinator(client: other.base.pool, gateway: gateway)
                let deadline = try second.deadline
                await #expect(throws: InventoryError.unavailable) {
                    try await worker.reconcile(facilityID: other.facility, reservationID: second.reservationID,
                                               clock: { deadline })
                }
                #expect(await gateway.recoveries == 1)
                #expect(await gateway.expirations == 0)
                #expect(await gateway.retrievals == 0)
                try await other.checkCheckout(second, state: "creating")
                try await f.checkCheckout(booking, state: "open")
            }
        }
    }

    @Test func staleOpenSessionCannotExpireAfterPaymentEvidenceWasRecorded() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            let inbox = CheckoutEventStore(client: f.base.pool)
            let event = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID)
            await gateway.whenRetrieving {
                #expect(try await inbox.record(event.signed()) == .recorded)
                try await f.checkCheckout(booking, state: "payment_unresolved")
            }
            try await reconcile(deadline)
            #expect(await gateway.expirations == 0)
            #expect(await gateway.retrievals == 1)
            try await f.checkCheckout(booking, state: "payment_unresolved")
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline.addingTimeInterval(-1)))
            try await reconcile(deadline.addingTimeInterval(10))
            try await f.checkCheckout(booking, state: "paid_on_time")
            #expect(await gateway.refundCount == 0)
        }
    }

    @Test func aVerifiedPaymentDuringExpiryCanFillAnEarlierUnresolvedSession() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.whenExpiring {
                await gateway.setSession(.paymentUnresolved)
                try await reconcile(deadline)
                try await f.checkCheckout(booking, state: "payment_unresolved")
                await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: nil))
                await gateway.whenRetrieving { throw InventoryError.unavailable }
            }
            await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
            let rows = try await f.base.pool.query("""
                SELECT 1 FROM public.checkout_attempts WHERE facility_id=\(f.facility)
                  AND reservation_id=\(booking.reservationID) AND session_id=\(gateway.sessionID)
                  AND payment_id=\(gateway.paymentID) AND paid_at IS NULL
                """).collect()
            #expect(rows.count == 1)
            #expect(await gateway.retrievals == 3)
            #expect(await gateway.expirations == 1)
            try await f.checkCheckout(booking, state: "payment_unresolved")
        }
    }

    @Test func expiryCannotReplaceADifferentPaymentRecordedWhileWaiting() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            let first = "pi_" + UUID().uuidString
            await gateway.whenExpiring {
                await gateway.setSession(.paid(paymentID: first, paidAt: nil))
                try await reconcile(deadline)
                await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: nil))
            }
            await #expect(throws: InventoryError.conflict) { try await reconcile(deadline) }
            let rows = try await f.base.pool.query("""
                SELECT 1 FROM public.checkout_attempts WHERE facility_id=\(f.facility)
                  AND reservation_id=\(booking.reservationID) AND session_id=\(gateway.sessionID)
                  AND payment_id=\(first) AND paid_at IS NULL AND refund_started_at IS NULL
                """).collect()
            #expect(rows.count == 1)
            #expect(await gateway.retrievals == 2)
            #expect(await gateway.expirations == 1)
            try await f.checkCheckout(booking, state: "payment_unresolved")
        }
    }

    @Test func cancellationDuringCheckoutReadOrExpiryStopsFurtherRequests() async throws {
        for cancelDuringExpiry in [false, true] {
            try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
                let pause = GatewayPause()
                if cancelDuringExpiry {
                    await gateway.whenExpiring { await pause.waitForCancellation() }
                } else {
                    await gateway.whenRetrieving { await pause.waitForCancellation() }
                }
                await pause.cancelDuringRequest { try await reconcile(deadline) }
                #expect(await gateway.retrievals == 1)
                let expected = cancelDuringExpiry ? 1 : 0
                #expect(await gateway.expirations == expected)
                try await f.checkCheckout(booking, state: "open")
                try await reconcile(deadline.addingTimeInterval(1))
                #expect(await gateway.expirations == 1)
                try await f.checkCheckout(booking, state: "expired", released: true)
            }
        }
    }

    @Test func gatewayCancellationDuringExpiryDefersTheNextRead() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.whenExpiring { throw CancellationError() }
            await #expect(throws: CancellationError.self) { try await reconcile(deadline) }
            #expect(!Task.isCancelled)
            #expect(await gateway.retrievals == 1)
            #expect(await gateway.expirations == 1)
            try await f.checkCheckout(booking, state: "open")
            try await reconcile(deadline)
            #expect(await gateway.retrievals == 2)
            #expect(await gateway.expirations == 1)
            try await f.checkCheckout(booking, state: "expired", released: true)
        }
    }

    @Test func invalidStoredSessionPreventsAProviderLookup() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            try await f.execute("""
                UPDATE public.checkout_attempts SET session_id='invalid'
                WHERE facility_id=\(f.facility) AND reservation_id=\(booking.reservationID)
                """)
            await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
            #expect(await gateway.retrievals == 0)
            #expect(await gateway.expirations == 0)
            try await f.checkCheckout(booking, state: "open")
        }
    }

    @Test func checkoutClockMustStillBePastExpiryAfterTheProviderRead() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            let worker = CheckoutCoordinator(client: f.base.pool, gateway: gateway)
            for state in [CheckoutSnapshot.State.open(url: gateway.url), .expiredUnpaid] {
                await gateway.setSession(state)
                let now = Mutex(deadline)
                await gateway.whenRetrieving { now.withLock { $0 = deadline.addingTimeInterval(-1) } }
                try await worker.reconcile(facilityID: f.facility, reservationID: booking.reservationID,
                                           clock: { now.withLock { $0 } })
                #expect(await gateway.expirations == 0)
                try await f.checkCheckout(booking, state: "open")
            }
            try await reconcile(deadline)
            try await f.checkCheckout(booking, state: "expired", released: true)
        }
    }

    @Test func clockMovingBackDuringExpiryLeavesInventoryForTheNextRead() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            let now = Mutex(deadline)
            await gateway.whenExpiring { now.withLock { $0 = deadline.addingTimeInterval(-1) } }
            let worker = CheckoutCoordinator(client: f.base.pool, gateway: gateway)
            try await worker.reconcile(facilityID: f.facility, reservationID: booking.reservationID,
                                       clock: { now.withLock { $0 } })
            #expect(await gateway.expirations == 1)
            #expect(await gateway.retrievals == 2)
            try await f.checkCheckout(booking, state: "open")
            try await reconcile(deadline)
            #expect(await gateway.expirations == 1)
            try await f.checkCheckout(booking, state: "expired", released: true)
        }
    }

    @Test func signedEventBeforeSessionPersistenceCanBeRetriedAfterCreation() async throws {
        let gateway = CheckoutStub()
        try await withCart(holdLifetime: 180, checkoutGateway: gateway) { f, client in
            let booking = try await f.booking(client)
            let inbox = CheckoutEventStore(client: f.base.pool)
            let event = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID)
            await gateway.whenCreating {
                await #expect(throws: InventoryError.notAvailable) { try await inbox.record(event.signed()) }
                try await f.checkReceipts(booking, count: 0)
            }
            try await checkLink(f.checkout(client, booking), booking, gateway)
            #expect(try await inbox.record(event.signed(at: 1_700_001_000)) == .recorded)
            try await f.checkReceipts(booking, count: 1)
            try await f.checkCheckout(booking, state: "payment_unresolved")
            try await f.checkProtected(client, booking)
        }
    }

    @Test func concurrentSignedRetriesAndSeparateSuccessEventsRefundOnePaymentOnce() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            let inbox = CheckoutEventStore(client: f.base.pool)
            let event = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID)
            let repeats = try await withThrowingTaskGroup(of: CheckoutEventStore.Receipt.self) { group in
                for offset in 0..<8 {
                    group.addTask { try await inbox.record(event.signed(at: 1_700_000_100 + Int64(offset))) }
                }
                var recorded = 0
                for try await result in group where result == .recorded { recorded += 1 }
                return recorded
            }
            #expect(repeats == 1)
            let updatedDelivery = event.json.replacingOccurrences(of: #""pending_webhooks":2"#, with: #""pending_webhooks":1"#)
            #expect(try await inbox.record(event.signed(updatedDelivery, at: 1_700_099_999)) == .duplicate)
            try await f.checkReceipts(booking, count: 1)
            let success = CheckoutEventFixture(sessionID: gateway.sessionID,
                kind: "checkout.session.async_payment_succeeded", paymentID: gateway.paymentID)
            #expect(try await inbox.record(success.signed()) == .recorded)
            try await f.checkCheckout(booking, state: "payment_unresolved")
            #expect(await gateway.refundCount == 0)
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            try await reconcile(deadline)
            try await f.checkCheckout(booking, state: "refunded", released: true)
            #expect(try await inbox.record(event.signed()) == .duplicate)
            #expect(try await inbox.record(success.signed()) == .duplicate)
            let late = CheckoutEventFixture(sessionID: gateway.sessionID,
                kind: "checkout.session.async_payment_failed", paid: false, paymentID: nil)
            #expect(try await inbox.record(late.signed()) == .recorded)
            try await reconcile(deadline.addingTimeInterval(60))
            #expect(await gateway.refundCount == 1)
            try await f.checkReceipts(booking, count: 3)
            try await f.checkCheckout(booking, state: "refunded", released: true)
            try await f.checkRefundHistory(booking, ["payment_unresolved -> refunding", "refunding -> refunded"])
        }
    }

    @Test func unpaidCompletionRetriedAfterAsyncSuccessCannotUndoPaymentEvidence() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            let inbox = CheckoutEventStore(client: f.base.pool)
            let pending = CheckoutEventFixture(sessionID: gateway.sessionID, paid: false, paymentID: gateway.paymentID)
            let success = CheckoutEventFixture(sessionID: gateway.sessionID,
                kind: "checkout.session.async_payment_succeeded", paymentID: gateway.paymentID)
            #expect(try await inbox.record(pending.signed()) == .recorded)
            try await f.checkCheckout(booking, state: "open")
            #expect(try await inbox.record(success.signed()) == .recorded)
            #expect(try await inbox.record(pending.signed(at: 1_700_004_000)) == .duplicate)
            await gateway.setSession(.expiredUnpaid)
            try await reconcile(deadline)
            try await f.checkCheckout(booking, state: "payment_unresolved")
            try await f.checkReceipts(booking, count: 2)
            #expect(await gateway.refundCount == 0)
        }
    }

    @Test func paidEvidenceWinsOverAnInFlightUnpaidReadAndLateFailure() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            let inbox = CheckoutEventStore(client: f.base.pool)
            let event = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID)
            await gateway.setSession(.expiredUnpaid)
            await gateway.whenRetrieving {
                let receipt = try await inbox.record(event.signed())
                #expect(receipt == .recorded)
            }
            try await reconcile(deadline)
            let failed = CheckoutEventFixture(sessionID: gateway.sessionID,
                kind: "checkout.session.async_payment_failed", paid: false, paymentID: gateway.paymentID)
            #expect(try await inbox.record(failed.signed()) == .recorded)
            try await reconcile(deadline)
            try await f.checkCheckout(booking, state: "payment_unresolved")
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline.addingTimeInterval(-1)))
            try await reconcile(deadline.addingTimeInterval(120))
            let expired = CheckoutEventFixture(sessionID: gateway.sessionID,
                kind: "checkout.session.expired", paid: false, paymentID: nil)
            #expect(try await inbox.record(expired.signed()) == .recorded)
            #expect(try await inbox.record(expired.signed()) == .duplicate)
            try await f.checkCheckout(booking, state: "paid_on_time")
            try await f.checkReceipts(booking, count: 3)
            #expect(await gateway.refundCount == 0)
        }
    }

    @Test func onlyFreshUnpaidExpiryCanReleaseAnOpenCheckout() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            let inbox = CheckoutEventStore(client: f.base.pool)
            let expired = CheckoutEventFixture(sessionID: gateway.sessionID, kind: "checkout.session.expired",
                                                paid: false, paymentID: nil)
            #expect(try await inbox.record(expired.signed()) == .recorded)
            try await f.checkCheckout(booking, state: "open")
            await gateway.setSession(.expiredUnpaid)
            try await reconcile(deadline)
            #expect(try await inbox.record(expired.signed()) == .duplicate)
            let unexpected = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID)
            await #expect(throws: InventoryError.conflict) { try await inbox.record(unexpected.signed()) }
            try await f.checkReceipts(booking, count: 1)
            try await f.checkCheckout(booking, state: "expired", released: true)
        }
    }

    @Test func eventIDDoesNotOverrideAmountCurrencyOrPaymentIdentity() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            let inbox = CheckoutEventStore(client: f.base.pool)
            let event = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID)
            var wrongAmount = event
            wrongAmount.amount = "3199"
            var wrongCurrency = event
            wrongCurrency.currency = "usd"
            for invalid in [wrongAmount, wrongCurrency] {
                await #expect(throws: InventoryError.conflict) { try await inbox.record(invalid.signed()) }
            }
            try await f.checkReceipts(booking, count: 0)
            try await f.checkCheckout(booking, state: "open")
            await gateway.setSession(.paid(paymentID: "invalid", paidAt: nil))
            try await reconcile(deadline)
            #expect(try await inbox.record(event.signed()) == .recorded)
            var otherKind = event
            otherKind.kind = "checkout.session.async_payment_succeeded"
            var otherPayment = event
            let differentID = "pi_" + UUID().uuidString
            otherPayment.paymentID = differentID
            var otherStatus = event
            otherStatus.paid = false
            for invalid in [wrongAmount, wrongCurrency, otherKind, otherPayment, otherStatus] {
                await #expect(throws: InventoryError.conflict) { try await inbox.record(invalid.signed()) }
            }
            let unrelated = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: otherPayment.paymentID)
            await #expect(throws: InventoryError.conflict) { try await inbox.record(unrelated.signed()) }
            await gateway.setSession(.paid(paymentID: differentID, paidAt: deadline))
            await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
            try await f.checkReceipts(booking, count: 1)
            try await f.checkCheckout(booking, state: "payment_unresolved")
            #expect(await gateway.refundCount == 0)
        }
    }

    @Test func aPaymentUniqueViolationRollsBackTheReceiptAndAllowsRedelivery() async throws {
        try await withOpenCheckout { f, booking, gateway, _, _ in
            let inbox = CheckoutEventStore(client: f.base.pool)
            let event = CheckoutEventFixture(sessionID: gateway.sessionID, paymentID: gateway.paymentID)
            let other = CheckoutStub()
            try await withCart(holdLifetime: 180, checkoutGateway: other) { second, client in
                let reservation = try await second.booking(client)
                try await checkLink(second.checkout(client, reservation), reservation, other)
                let conflicting = CheckoutEventFixture(sessionID: other.sessionID, paymentID: gateway.paymentID)
                #expect(try await inbox.record(conflicting.signed()) == .recorded)
                let swapped = CheckoutEventFixture(eventID: conflicting.eventID, sessionID: gateway.sessionID,
                                                    paymentID: gateway.paymentID)
                await #expect(throws: InventoryError.conflict) { try await inbox.record(swapped.signed()) }
                await #expect(throws: InventoryError.unavailable) { try await inbox.record(event.signed()) }
                try await second.checkReceipts(reservation, count: 1)
                try await second.checkCheckout(reservation, state: "payment_unresolved")
                try await f.checkReceipts(booking, count: 0)
                try await f.checkCheckout(booking, state: "open")
            }
            #expect(try await inbox.record(event.signed(at: 1_700_002_000)) == .recorded)
            #expect(try await inbox.record(event.signed()) == .duplicate)
            try await f.checkReceipts(booking, count: 1)
            try await f.checkCheckout(booking, state: "payment_unresolved")
        }
    }

    @Test func paymentRacingExpirationKeepsTheReservationUntilVerifiedConfirmation() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            let paid = CheckoutSnapshot.State.paid(paymentID: gateway.paymentID, paidAt: deadline.addingTimeInterval(-1))
            await gateway.onExpiry(paid, thenThrow: true)
            try await reconcile(deadline)
            try await reconcile(deadline.addingTimeInterval(60))
            #expect(await gateway.expirations == 1)
            #expect(await gateway.refundCount == 0)
            try await f.checkCheckout(booking, state: "paid_on_time")
        }
    }

    @Test func missingPaymentTimeKeepsInventoryUntilTheSamePaymentCanBeDated() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: nil))
            try await reconcile(deadline)
            try await f.checkCheckout(booking, state: "payment_unresolved")
            try await f.checkRefundHistory(booking, [])
            await gateway.setSession(.expiredUnpaid)
            try await reconcile(deadline)
            try await f.checkCheckout(booking, state: "payment_unresolved")
            let paidAt = deadline.addingTimeInterval(-1)
            for other in ["pi_" + UUID().uuidString, gateway.otherPaymentID] {
                await gateway.setSession(.paid(paymentID: other, paidAt: paidAt))
                await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
                try await f.checkCheckout(booking, state: "payment_unresolved")
            }
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: paidAt))
            try await reconcile(deadline)
            try await f.checkCheckout(booking, state: "paid_on_time")
            #expect(await gateway.refundCount == 0)
        }
    }

    @Test func paymentAtTheExactDeadlineIsRefundedInFullOnce() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            try await reconcile(deadline)
            try await reconcile(deadline.addingTimeInterval(60))
            #expect(await gateway.refundCount == 1)
            try await f.checkCheckout(booking, state: "refunded", released: true)
        }
    }

    @Test func lostRefundResponseIsRecoveredByKeyWithoutSendingAnotherRefund() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            await gateway.setRefund(.succeeded, fault: .lostResponse)
            await #expect(throws: (any Error).self) { try await reconcile(deadline) }
            try await f.checkCheckout(booking, state: "refunding")
            try await reconcile(deadline.addingTimeInterval(90_000))
            #expect(await gateway.refundCount == 1)
            try await f.checkCheckout(booking, state: "refunding")
            await gateway.allowRecovery()
            try await reconcile(deadline.addingTimeInterval(90_001))
            #expect(await gateway.refundCount == 1)
            try await f.checkCheckout(booking, state: "refunded", released: true)
        }
    }

    @Test func refundRetryStopsAtExactlyTwentyThreeHoursButKeySearchContinues() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            let started = deadline.addingTimeInterval(60)
            let cutoff = started.addingTimeInterval(23 * 3600)
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            await gateway.setRefund(.succeeded, fault: .lostResponse)
            await #expect(throws: CheckoutStub.Failure.lostResponse) { try await reconcile(started) }
            #expect(await gateway.refundCount == 1)
            await #expect(throws: CheckoutStub.Failure.lostResponse) {
                try await reconcile(cutoff.addingTimeInterval(-1))
            }
            #expect(await gateway.refundCount == 2)
            #expect(await gateway.refundSearchKeys.count == 2)
            for second in 0...1 {
                try await reconcile(cutoff.addingTimeInterval(TimeInterval(second)))
                #expect(await gateway.refundSearchKeys.count == 3 + second)
                #expect(await gateway.refundCount == 2)
                try await f.checkCheckout(booking, state: "refunding")
            }
            await gateway.allowRecovery()
            try await reconcile(cutoff.addingTimeInterval(2))
            try await f.checkCheckout(booking, state: "refunded", released: true)
            try await reconcile(cutoff.addingTimeInterval(3))
            #expect(await gateway.refundSearchKeys.count == 5)
            #expect(await gateway.refundCount == 2)
            try await f.checkCheckout(booking, state: "refunded", released: true)
        }
    }

    @Test func refundRequiresByteExactCurrencyAndPaymentIDBeforeReleasingInventory() async throws {
        for fault in [CheckoutStub.RefundFault.wrongCurrency, .wrongPaymentID] {
            try await withOpenCheckout(currency: "KRW") { f, booking, gateway, deadline, reconcile in
                await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
                await gateway.setRefund(.succeeded, fault: fault)
                await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
                try await f.checkCheckout(booking, state: "refunding")
                #expect(await gateway.refundCount == 1)
                await gateway.allowRecovery()
                await gateway.setRefund(.succeeded)
                try await reconcile(deadline.addingTimeInterval(60))
                try await reconcile(deadline.addingTimeInterval(120))
                try await f.checkCheckout(booking, state: "refunded", released: true)
                #expect(await gateway.refundCount == 1)
            }
        }
    }

    @Test func partialRefundCannotReleaseTheEntireReservation() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            await gateway.setRefund(.succeeded, fault: .wrongAmount)
            await #expect(throws: (any Error).self) { try await reconcile(deadline) }
            try await f.checkCheckout(booking, state: "refunding")
        }
    }

    @Test func concurrentReconciliationUsesTheSamePersistentRefundKey() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            async let first: Void = reconcile(deadline)
            async let second: Void = reconcile(deadline)
            _ = try await (first, second)
            let keys = await gateway.refundKeys
            let sameKey = Set(keys).count == 1
            #expect(sameKey)
            try await f.checkCheckout(booking, state: "refunded", released: true)
            try await f.checkRefundHistory(booking, ["open -> refunding", "refunding -> refunded"])
        }
    }

    @Test func overlappingDispatchesUseTheSameKeyAndReleaseOnce() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            await gateway.whenRefunding {
                try await f.checkCheckout(booking, state: "refunding")
                try await f.checkRefundHistory(booking, ["open -> refunding"])
                try await reconcile(deadline.addingTimeInterval(1))
                try await f.checkCheckout(booking, state: "refunded", released: true)
            }
            try await reconcile(deadline)
            let keys = await gateway.refundKeys
            #expect(keys.count == 2)
            let sameKey = Set(keys).count == 1
            #expect(sameKey)
            try await f.checkCheckout(booking, state: "refunded", released: true)
            try await f.checkRefundHistory(booking, ["open -> refunding", "refunding -> refunded"])
        }
    }

    @Test func pendingRefundIsPolledWithoutCreatingAnotherRefund() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            let paidAt = deadline.addingTimeInterval(1)
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: paidAt))
            await gateway.setRefund(.pending)
            try await reconcile(paidAt)
            try await f.checkCheckout(booking, state: "refund_pending")
            try await reconcile(paidAt.addingTimeInterval(30))
            try await f.checkRefundHistory(booking, ["open -> refunding", "refunding -> refund_pending"])
            await gateway.setRefund(.succeeded)
            try await reconcile(paidAt.addingTimeInterval(60))
            #expect(await gateway.refundCount == 1)
            #expect(await gateway.refundLookups == 2)
            try await f.checkCheckout(booking, state: "refunded", released: true)
            try await f.checkRefundHistory(booking, ["open -> refunding", "refunding -> refund_pending",
                                                     "refund_pending -> refunded"])
        }
    }

    @Test func refundSearchMustStartAndFinishInsideTheRetryWindowToAllowDispatch() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            await gateway.setRefund(.succeeded, fault: .lostResponse)
            await #expect(throws: CheckoutStub.Failure.lostResponse) { try await reconcile(deadline) }
            let worker = CheckoutCoordinator(client: f.base.pool, gateway: gateway)
            let cutoff = deadline.addingTimeInterval(23 * 3600)
            let before = cutoff.addingTimeInterval(-1)
            let earlier = deadline.addingTimeInterval(-1)
            await gateway.setRefund(.succeeded)
            for (start, end) in [(before, cutoff), (before, cutoff.addingTimeInterval(1)),
                                 (before, earlier), (cutoff, before), (earlier, before)] {
                let now = Mutex(start)
                await gateway.whenRefundNotFound { now.withLock { $0 = end } }
                try await worker.reconcile(facilityID: f.facility, reservationID: booking.reservationID,
                                           clock: { now.withLock { $0 } })
                let requests = await gateway.refundCount
                #expect(requests == 1)
                try await f.checkCheckout(booking, state: "refunding")
            }
            #expect(await gateway.refundSearchKeys.count == 6)
            await gateway.allowRecovery()
            try await reconcile(cutoff.addingTimeInterval(3600))
            #expect(await gateway.refundCount == 1)
            try await f.checkCheckout(booking, state: "refunded", released: true)
        }
    }

    @Test func changedRefundTargetInvalidatesTheSearchAndTheDispatchResponse() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            await gateway.setRefund(.succeeded, fault: .lostResponse)
            await #expect(throws: CheckoutStub.Failure.lostResponse) { try await reconcile(deadline) }
            await gateway.setRefund(.succeeded)
            let retryAt = deadline.addingTimeInterval(60)
            await gateway.whenRefundNotFound {
                try await f.execute("""
                    UPDATE public.checkout_attempts SET refund_started_at=refund_started_at + interval '1 second'
                    WHERE facility_id=\(f.facility) AND reservation_id=\(booking.reservationID)
                    """)
            }
            await #expect(throws: InventoryError.unavailable) { try await reconcile(retryAt) }
            #expect(await gateway.refundCount == 1)
            try await f.checkCheckout(booking, state: "refunding")
            await gateway.whenRefunding {
                try await f.execute("""
                    UPDATE public.checkout_attempts SET session_id=\("cs_test_" + UUID().uuidString)
                    WHERE facility_id=\(f.facility) AND reservation_id=\(booking.reservationID)
                    """)
            }
            await #expect(throws: InventoryError.unavailable) { try await reconcile(retryAt) }
            #expect(await gateway.refundCount == 2)
            try await f.checkCheckout(booking, state: "refunding")
        }
    }

    @Test func invalidStoredIdentifiersStopRefundsBeforeGatewayAccess() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            await gateway.setRefund(.succeeded, fault: .lostResponse)
            await #expect(throws: CheckoutStub.Failure.lostResponse) { try await reconcile(deadline) }
            await gateway.setRefund(.succeeded)
            for (session, payment) in [("cs_live_example", gateway.paymentID), (gateway.sessionID, "invalid")] {
                try await f.execute("""
                    UPDATE public.checkout_attempts SET session_id=\(session), payment_id=\(payment)
                    WHERE facility_id=\(f.facility) AND reservation_id=\(booking.reservationID)
                    """)
                await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
                try await f.checkCheckout(booking, state: "refunding")
            }
            try await f.execute("""
                UPDATE public.checkout_attempts SET payment_id=\(gateway.paymentID)
                WHERE facility_id=\(f.facility) AND reservation_id=\(booking.reservationID)
                """)
            try await f.installPendingRefund("invalid", for: booking)
            await #expect(throws: InventoryError.unavailable) { try await reconcile(deadline) }
            #expect(await gateway.refundLookups == 0)
            #expect(await gateway.refundSearchKeys.count == 1)
            #expect(await gateway.refundCount == 1)
            try await f.checkCheckout(booking, state: "refund_pending")
        }
    }

    @Test func failedOrCancelledRefundSearchNeverAuthorizesDispatch() async throws {
        try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
            await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
            await gateway.whenRefundNotFound { throw CheckoutStub.Failure.lostResponse }
            await #expect(throws: CheckoutStub.Failure.lostResponse) { try await reconcile(deadline) }
            let pause = GatewayPause()
            await gateway.whenRefundNotFound { await pause.waitForCancellation() }
            await pause.cancelDuringRequest { try await reconcile(deadline) }
            #expect(await gateway.refundSearchKeys.count == 2)
            #expect(await gateway.refundCount == 0)
            try await f.checkCheckout(booking, state: "refunding")
            try await reconcile(deadline)
            #expect(await gateway.refundCount == 1)
            try await f.checkCheckout(booking, state: "refunded", released: true)
        }
    }

    @Test func staleMissingRefundCannotSendAgainAfterAnotherWorkerRecordedTheResult() async throws {
        let cases: [(CheckoutRefund.State, CheckoutStub.RefundFault?)] = [
            (.pending, nil), (.failed, nil), (.failed, .noIdentifier), (.succeeded, nil),
        ]
        for (result, fault) in cases {
            try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
                await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
                await gateway.setRefund(result, fault: fault)
                let state = switch result {
                case .pending: "refund_pending"
                case .failed: "refund_failed"
                case .succeeded: "refunded"
                }
                await gateway.whenRefundNotFound {
                    try await reconcile(deadline.addingTimeInterval(1))
                    #expect(await gateway.refundCount == 1)
                    try await f.checkCheckout(booking, state: state, released: result == .succeeded)
                }
                try await reconcile(deadline)
                #expect(await gateway.refundSearchKeys.count == 2)
                let requests = await gateway.refundCount
                #expect(requests == 1)
                try await f.checkCheckout(booking, state: state, released: result == .succeeded)
                if result == .pending {
                    await gateway.setRefund(.succeeded)
                    try await reconcile(deadline.addingTimeInterval(2))
                    #expect(await gateway.refundLookups == 1)
                    try await f.checkCheckout(booking, state: "refunded", released: true)
                }
            }
        }
    }

    @Test func latePendingReplyCannotOverwriteACompletedRefundLookup() async throws {
        for result in [CheckoutRefund.State.succeeded, .failed] {
            try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
                await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
                await gateway.setRefund(.pending)
                try await reconcile(deadline)
                try await f.checkCheckout(booking, state: "refund_pending")
                let released = result == .succeeded
                let state = released ? "refunded" : "refund_failed"
                await gateway.whenLookingUpRefund {
                    await gateway.setRefund(result)
                    try await reconcile(deadline.addingTimeInterval(2))
                    try await f.checkCheckout(booking, state: state, released: released)
                }
                try await reconcile(deadline.addingTimeInterval(1))
                try await f.checkCheckout(booking, state: state, released: released)
                try await reconcile(deadline.addingTimeInterval(3))
                #expect(await gateway.refundLookups == 2)
                #expect(await gateway.refundCount == 1)
                try await f.checkCheckout(booking, state: state, released: released)
                try await f.checkRefundHistory(booking, ["open -> refunding", "refunding -> refund_pending",
                                                         "refund_pending -> \(state)"])
            }
        }
    }

    @Test func failedRefundRequiresInterventionAndCannotResellTheSeats() async throws {
        for fault: CheckoutStub.RefundFault? in [nil, .noIdentifier] {
            try await withOpenCheckout { f, booking, gateway, deadline, reconcile in
                await gateway.setSession(.paid(paymentID: gateway.paymentID, paidAt: deadline))
                await gateway.setRefund(.failed, fault: fault)
                try await reconcile(deadline)
                try await reconcile(deadline.addingTimeInterval(60))
                #expect(await gateway.refundCount == 1)
                try await f.checkCheckout(booking, state: "refund_failed")
                try await f.checkRefundHistory(booking, ["open -> refunding", "refunding -> refund_failed"])
                let rows = try await f.base.pool.query("""
                    SELECT refund_id IS NULL FROM public.checkout_attempts
                    WHERE facility_id=\(f.facility) AND reservation_id=\(booking.reservationID)
                    """)
                var missing = [Bool]()
                for try await value in rows.decode(Bool.self) { missing.append(value) }
                #expect(missing == [fault == .noIdentifier])
            }
        }
    }
}
