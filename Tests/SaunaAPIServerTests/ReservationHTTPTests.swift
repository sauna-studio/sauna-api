import Foundation
import HTTPTypes
import HummingbirdTesting
import NIOCore
import PostgresNIO
import SaunaAPIDatabase
import SaunaAPIIdentity
import Testing

struct ReservationResponse: Decodable, Equatable {
    let reservationID, facilityID, holdID: UUID
    let status, paymentStatus, expiresAt, currency, totalMinor: String
}

func decodeReservation(_ response: TestResponse) throws -> ReservationResponse {
    let status = response.status.code
    try #require(status == HTTPResponse.Status.ok.code, "Reservation HTTP status \(status)")
    #expect(response.headers[.cacheControl] == "no-store")
    let noCookie = response.headers[.setCookie] == nil
    #expect(noCookie)
    let data = Data(response.body.readableBytesView)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(Set(object.keys) == ["reservationID", "facilityID", "holdID", "status",
                                 "paymentStatus", "expiresAt", "currency", "totalMinor"])
    return try JSONDecoder().decode(ReservationResponse.self, from: data)
}

private func checkCancellation(_ response: TestResponse) {
    #expect(response.status == .noContent)
    #expect(response.body.readableBytes == 0)
    #expect(response.headers[.cacheControl] == "no-store")
}

extension CartFixture {
    func reserve(_ client: any TestClientProtocol, _ id: UUID) async throws -> TestResponse {
        try await client.execute(uri: "/facilities/\(facility)/reservations", method: .post,
                                 headers: headers, body: .init(string: #"{"holdID":"\#(id)"}"#))
    }

    func cancel(_ client: any TestClientProtocol, _ id: UUID) async throws -> TestResponse {
        try await client.execute(uri: "/facilities/\(facility)/inventory-holds/\(id)/cancel",
                                 method: .post, headers: headers)
    }

    func checkAggregate(_ holdID: UUID, hold: String, reservation: String? = nil,
                        payment: String? = nil, expectedPositions: Int = 2, expectedTerms: Int = 1) async throws {
        let rows = try await base.pool.query("""
            SELECT h.state, r.status, b.payment_status,
                   (SELECT count(*) FROM public.reservations WHERE facility_id=h.facility_id),
                   (SELECT count(*) FROM public.reservation_items WHERE facility_id=h.facility_id),
                   (SELECT count(*) FROM public.reservation_item_positions WHERE facility_id=h.facility_id),
                   (SELECT count(*) FROM public.reservation_cancellation_terms WHERE facility_id=h.facility_id)
            FROM public.inventory_holds h
            LEFT JOIN public.reservation_holds b ON b.facility_id=h.facility_id AND b.hold_id=h.id AND b.user_id=h.user_id
            LEFT JOIN public.reservations r ON r.facility_id=b.facility_id AND r.id=b.reservation_id AND r.user_id=b.user_id
            WHERE h.facility_id=\(facility) AND h.id=\(holdID) AND h.user_id=\(base.customer.session.subject.userID)
            """)
        var actual = [[Int]]()
        for try await (state, status, paymentState, records, items, positions, terms) in
            rows.decode((String, String?, String?, Int, Int, Int, Int).self) {
            #expect(state == hold)
            #expect(status == reservation)
            #expect(paymentState == payment)
            actual.append([records, items, positions, terms])
        }
        let expected = reservation == nil ? [0, 0, 0, 0] : [1, 2, expectedPositions, expectedTerms]
        #expect(actual == [expected])
    }

    fileprivate func checkSnapshots(_ result: ReservationResponse) async throws {
        let rows = try await base.pool.query("""
            SELECT count(*) FROM public.reservations r
            JOIN public.reservation_holds b ON b.facility_id=r.facility_id AND b.reservation_id=r.id
            JOIN public.inventory_holds h ON h.facility_id=b.facility_id AND h.id=b.hold_id
            JOIN public.reservation_item_positions p ON p.facility_id=r.facility_id AND p.reservation_id=r.id
            JOIN public.reservation_items i ON i.facility_id=r.facility_id AND i.reservation_id=r.id AND i.id=p.item_id
            JOIN public.cart_quote_items q ON q.facility_id=h.facility_id AND q.quote_id=h.quote_id AND q.position=p.position
            WHERE r.facility_id=\(facility) AND r.id=\(result.reservationID) AND h.id=\(result.holdID)
              AND r.currency='JPY' AND r.total_minor=3200
              AND i.product_id=q.product_id AND i.starts_at=q.starts_at AND i.ends_at=q.ends_at
              AND i.quantity=q.units AND i.unit_price_minor=q.unit_price_minor
              AND ((p.position=0 AND i.product_name_snapshot='Synthetic overnight tent' AND i.quantity=4 AND i.unit_price_minor=500)
                OR (p.position=1 AND i.product_name_snapshot='Synthetic shared sauna' AND i.quantity=6 AND i.unit_price_minor=200))
            """)
        var matches = [Int]()
        for try await count in rows.decode(Int.self) { matches.append(count) }
        #expect(matches == [2])
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
struct ReservationHTTPTests {
    @Test func concurrentRetriesKeepBothPricesAndTheOriginalDeadlineAfterQuoteExpiry() async throws {
        try await withCart(holdLifetime: 180, setup: .ahc()) { f, client in
            let hold = try await f.hold(client)
            try await f.execute("""
                UPDATE public.cart_quotes SET issued_at=statement_timestamp()-interval '5 minutes',expires_at=statement_timestamp()
                WHERE facility_id=\(f.facility) AND id=\(hold.quoteID)
                """)
            try await f.execute("UPDATE public.products SET unit_price_minor=900 WHERE facility_id=\(f.facility)")
            let responses = try await f.raceBehindFacilityLock(
                { try await f.reserve(client, hold.holdID) }, { try await f.reserve(client, hold.holdID) })
            let bookings = try responses.map(decodeReservation)
            try #require(bookings.count == 2)
            let booking = bookings[0]
            #expect(bookings[1] == booking)
            #expect(booking.facilityID == f.facility)
            #expect(booking.holdID == hold.holdID)
            #expect(booking.expiresAt == hold.expiresAt)
            #expect(booking.currency == "JPY")
            #expect(booking.totalMinor == "3200")
            #expect(booking.status == "pending_payment")
            #expect(booking.paymentStatus == "not_started")
            try await f.execute("UPDATE public.products SET name='Changed later' WHERE facility_id=\(f.facility) AND id=\(f.shared)")
            let retry = try await decodeReservation(f.reserve(client, hold.holdID))
            #expect(retry == booking)
            try await f.checkSnapshots(booking)
            try await f.checkAggregate(hold.holdID, hold: "pending_payment", reservation: "pending_payment", payment: "not_started")
            try await f.counts(holds: 1, claims: 5)
            try await f.checkSeats(client, remaining: 1)
        }
    }

    @Test func onlyTheCurrentOwnerCanCreateOrCancelWithinTheCorrectFacility() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.hold(client).holdID
            let other = try await f.customer(for: f.base.managerID)
            let create = "/facilities/\(f.facility)/reservations"
            let cancel = "/facilities/\(f.facility)/inventory-holds/\(id)/cancel"
            let body = #"{"holdID":"\#(id)"}"#
            for (path, payload) in [(create, Optional(body)), (cancel, nil)] {
                let data = payload.map { ByteBuffer(string: $0) }
                let wrongFacility = path.replacing(f.facility.uuidString, with: f.base.facilityB.uuidString)
                checkFailure(try await client.execute(uri: wrongFacility, method: .post, headers: f.headers, body: data), .notFound)
                checkFailure(try await client.execute(uri: path, method: .post, headers: customerHeaders(other), body: data), .notFound)
                checkFailure(try await client.execute(uri: path, method: .post, headers: f.base.headers(f.base.staff), body: data), .forbidden)
                checkFailure(try await client.execute(uri: path + "?confirm=1", method: .post, headers: f.headers, body: data), .badRequest)
                for name in [HTTPField.Name.cookie, cartCSRF] {
                    var missing = f.headers
                    missing[name] = nil
                    checkFailure(try await client.execute(uri: path, method: .post, headers: missing, body: data), .unauthorized)
                }
                var wrong = f.headers
                wrong[cartCSRF] = other.session.csrfToken
                checkFailure(try await client.execute(uri: path, method: .post, headers: wrong, body: data), .unauthorized)
            }
            for payload in [
                #"{"holdID":"bad"}"#,
                #"{"holdID":"\#(id)","status":"confirmed"}"#,
                #"{"holdID":"\#(id)","totalMinor":"1"}"#,
                #"{"holdID":"\#(id)","hold\u0049D":"\#(id)"}"#
            ] {
                try await f.reject(client, .badRequest, uri: create, body: payload)
            }
            try await f.reject(client, .badRequest, uri: cancel, body: "{}")
            try await f.checkAggregate(id, hold: "held")
            _ = try await decodeReservation(f.reserve(client, id))
            checkFailure(try await client.execute(uri: cancel, method: .post, headers: customerHeaders(other)), .notFound)
            try await f.execute("UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE user_id=\(f.base.customer.session.subject.userID)")
            checkFailure(try await f.reserve(client, id), .unauthorized)
            checkFailure(try await f.cancel(client, id), .unauthorized)
            try await f.checkAggregate(id, hold: "pending_payment", reservation: "pending_payment", payment: "not_started")
            try await f.counts(holds: 1, claims: 5)
        }
    }

    @Test func oneMissingSeatPreventsEvenTheIntactTentFromBeingBooked() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.hold(client).holdID
            try await f.execute("""
                UPDATE public.inventory_claims SET released_at=clock_timestamp()
                WHERE facility_id=\(f.facility) AND id=(
                    SELECT claim_id FROM public.inventory_hold_claims
                    WHERE facility_id=\(f.facility) AND hold_id=\(id) AND position=1 LIMIT 1)
                """)
            checkFailure(try await f.reserve(client, id), .conflict)
            try await f.checkAggregate(id, hold: "held")
            try await f.counts(holds: 1, claims: 4, released: 1)
        }
    }

    @Test func expiryDuringFinalSessionLockRollsBackTheEntireReservation() async throws {
        try await withCart(holdLifetime: 3) { f, client in
            let id = try await f.hold(client).holdID
            let response = try await f.waitForExpiryBehindSessionLock(watch: { blockerPID in
                """
                SELECT clock_timestamp() >= expires_at,
                       EXISTS (SELECT 1 FROM pg_stat_activity
                               WHERE datname=current_database() AND usename=current_user
                                 AND wait_event_type='Lock' AND \(blockerPID)=ANY(pg_blocking_pids(pid))
                                 AND query LIKE '%public.auth_sessions%FOR SHARE%')
                FROM public.inventory_holds WHERE facility_id=\(f.facility) AND id=\(id)
                """
            }) { try await f.reserve(client, id) }
            checkFailure(response, .conflict)
            checkFailure(try await f.reserve(client, id), .conflict)
            try await f.checkAggregate(id, hold: "held")
            try await f.counts(holds: 1, claims: 5)
            try await f.checkSeats(client, remaining: 4)
        }
    }

    @Test func cancellationRacingCreationLeavesNoPartialOrActiveReservation() async throws {
        try await withCart(holdLifetime: 180, setup: .ahc()) { f, client in
            let id = try await f.hold(client).holdID
            let responses = try await f.raceBehindFacilityLock(
                { try await f.reserve(client, id) }, { try await f.cancel(client, id) })
            let statuses = responses.map { $0.status.code }.sorted()
            try #require(statuses == [200, 204] || statuses == [204, 409])
            checkCancellation(try #require(responses.first { $0.status == .noContent }))
            let created = statuses.contains(200)
            try await f.checkAggregate(id, hold: "cancelled", reservation: created ? "cancelled" : nil,
                                       payment: created ? "not_started" : nil)
            try await f.counts(holds: 1, claims: 0, released: 5)
            try await f.checkSeats(client, remaining: 4)
            checkFailure(try await f.reserve(client, id), .conflict)
            let next = try await f.hold(client)
            checkCancellation(try await f.cancel(client, id))
            _ = try await decodeReservation(f.reserve(client, next.holdID))
            try await f.counts(holds: 2, claims: 5, released: 5)
        }
    }

    @Test func cancellationBeforeCreationCannotResurrectTheHold() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.hold(client).holdID
            checkCancellation(try await f.cancel(client, id))
            checkFailure(try await f.reserve(client, id), .conflict)
            try await f.checkAggregate(id, hold: "cancelled")
            try await f.counts(holds: 1, claims: 0, released: 5)
        }
    }

    @Test func concurrentCancellationsReleaseAllItemsOfTheUnpaidReservationOnce() async throws {
        try await withCart(holdLifetime: 180, setup: .ahc()) { f, client in
            let id = try await f.hold(client).holdID
            _ = try await decodeReservation(f.reserve(client, id))
            let responses = try await f.raceBehindFacilityLock(
                { try await f.cancel(client, id) }, { try await f.cancel(client, id) })
            #expect(responses.count == 2)
            for response in responses { checkCancellation(response) }
            checkFailure(try await f.reserve(client, id), .conflict)
            try await f.checkAggregate(id, hold: "cancelled", reservation: "cancelled", payment: "not_started")
            try await f.counts(holds: 1, claims: 0, released: 5)
            try await f.checkSeats(client, remaining: 4)
        }
    }

    @Test func startingPaymentOrConfirmingTheBookingProtectsAllAllocations() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.hold(client).holdID
            let booking = try await decodeReservation(f.reserve(client, id))
            try await f.execute("""
                UPDATE public.reservation_holds SET payment_status='initiated'
                WHERE facility_id=\(f.facility) AND hold_id=\(id)
                """)
            checkFailure(try await f.cancel(client, id), .conflict)
            checkFailure(try await f.reserve(client, id), .conflict)
            try await f.checkAggregate(id, hold: "pending_payment", reservation: "pending_payment", payment: "initiated")
            try await f.execute("UPDATE public.reservation_holds SET payment_status='paid' WHERE facility_id=\(f.facility) AND hold_id=\(id)")
            try await f.execute("UPDATE public.reservations SET status='confirmed' WHERE facility_id=\(f.facility) AND id=\(booking.reservationID)")
            try await f.execute("UPDATE public.inventory_holds SET state='confirmed' WHERE facility_id=\(f.facility) AND id=\(id)")
            checkFailure(try await f.cancel(client, id), .conflict)
            checkFailure(try await f.reserve(client, id), .conflict)
            try await f.checkAggregate(id, hold: "confirmed", reservation: "confirmed", payment: "paid")
            try await f.counts(holds: 1, claims: 5)
            try await f.checkSeats(client, remaining: 1)
        }
    }
}
