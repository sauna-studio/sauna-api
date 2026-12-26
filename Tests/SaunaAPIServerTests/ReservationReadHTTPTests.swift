import Foundation
import HTTPTypes
import HummingbirdTesting
import NIOCore
import PostgresNIO
import SaunaAPIDatabase
import SaunaAPIIdentity
import SaunaAPIServer
import Testing

private struct Summary: Decodable, Equatable {
    let reservationID, facilityID, holdID: UUID
    let status, paymentStatus, createdAt, expiresAt, currency, totalMinor: String

    static let fields: Set<String> = ["reservationID", "facilityID", "holdID", "status", "paymentStatus",
                                     "createdAt", "expiresAt", "currency", "totalMinor"]
}

private struct Page: Decodable {
    let reservations: [Summary]
    let nextBefore: UUID?
}

private struct Detail: Decodable {
    struct Line: Decodable, Equatable {
        let productID: UUID
        let productName, startsAt, endsAt: String
        let quantity: Int
        let unitPriceMinor, totalMinor: String
    }
    let reservation: Summary
    let items: [Line]
}

private func readBody(_ response: TestResponse) throws -> (Data, [String: Any]) {
    try #require(response.status == .ok)
    #expect(response.headers[.cacheControl] == "no-store")
    let noCookie = response.headers[.setCookie] == nil
    #expect(noCookie)
    let data = Data(response.body.readableBytesView)
    return (data, try #require(JSONSerialization.jsonObject(with: data) as? [String: Any]))
}

private extension CartFixture {
    var reservationsPath: String { "/facilities/\(facility)/reservations" }
    var listPath: String { reservationsPath + "?scope=before_checkout" }
    func detailPath(_ id: UUID) -> String { reservationsPath + "/\(id)?scope=before_checkout" }

    var readHeaders: HTTPFields {
        var result = headers
        result[cartCSRF] = nil
        return result
    }

    func createBooking(_ client: any TestClientProtocol) async throws -> ReservationResponse {
        let hold = try await self.hold(client)
        return try await decodeReservation(reserve(client, hold.holdID))
    }

    func page(_ client: any TestClientProtocol, query: String = "", as alternate: HTTPFields? = nil) async throws -> Page {
        let response = try await client.execute(uri: listPath + query, method: .get, headers: alternate ?? readHeaders)
        let (data, object) = try readBody(response)
        let result = try JSONDecoder().decode(Page.self, from: data)
        let fields: Set<String> = result.nextBefore == nil ? ["reservations"] : ["reservations", "nextBefore"]
        #expect(Set(object.keys) == fields)
        for summary in try #require(object["reservations"] as? [[String: Any]]) {
            #expect(Set(summary.keys) == Summary.fields)
        }
        return result
    }

    func detail(_ client: any TestClientProtocol, _ id: UUID) async throws -> Detail {
        let response = try await client.execute(uri: detailPath(id), method: .get, headers: readHeaders)
        let (data, object) = try readBody(response)
        #expect(Set(object.keys) == ["reservation", "items"])
        let summary = try #require(object["reservation"] as? [String: Any])
        #expect(Set(summary.keys) == Summary.fields)
        for item in try #require(object["items"] as? [[String: Any]]) {
            #expect(Set(item.keys) == ["productID", "productName", "startsAt", "endsAt",
                                       "quantity", "unitPriceMinor", "totalMinor"])
        }
        return try JSONDecoder().decode(Detail.self, from: data)
    }
}

extension CartFixture {
    func checkHiddenBooking(_ client: any TestClientProtocol, _ id: UUID) async throws {
        let result = try await page(client)
        #expect(result.reservations.isEmpty)
        #expect(result.nextBefore == nil)
        try await reject(client, .notFound, uri: detailPath(id))
        try await reject(client, .notFound, uri: listPath + "&before=\(id)")
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil,
                             "Requires isolated PostgreSQL fixture database"))
struct ReservationReadHTTPTests {
    @Test func savedLinesKeepTheirOriginalPricesNamesPeriodsAndOrderAfterCatalogChanges() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            try await f.execute("""
                UPDATE public.products SET unit_price_minor=9007199254740993
                WHERE facility_id=\(f.facility) AND id=\(f.shared)
                """)
            let booking = try await f.createBooking(client)
            try await f.execute("""
                UPDATE public.products SET name='New catalog name', published=false, unit_price_minor=900
                WHERE facility_id=\(f.facility)
                """)
            let page = try await f.page(client)
            let detail = try await f.detail(client, booking.reservationID)
            let summary = detail.reservation
            #expect(page.reservations == [summary])
            #expect(page.nextBefore == nil)
            #expect(summary.reservationID == booking.reservationID)
            #expect(summary.facilityID == f.facility)
            #expect(summary.holdID == booking.holdID)
            #expect(summary.status == "pending_payment")
            #expect(summary.paymentStatus == "not_started")
            #expect(summary.expiresAt == booking.expiresAt)
            let format = Date.ISO8601FormatStyle()
            let created = try format.parse(summary.createdAt)
            let deadline = try format.parse(summary.expiresAt)
            #expect(created < deadline)
            #expect(summary.currency == "JPY")
            #expect(summary.totalMinor == "54043195528447958")
            #expect(detail.items == [
                .init(productID: f.stay, productName: "Synthetic overnight tent", startsAt: "2100-01-01T06:00:00Z",
                      endsAt: "2100-01-03T01:00:00Z", quantity: 4, unitPriceMinor: "500", totalMinor: "2000"),
                .init(productID: f.shared, productName: "Synthetic shared sauna", startsAt: "2100-01-02T00:00:00Z",
                      endsAt: "2100-01-02T02:00:00Z", quantity: 6,
                      unitPriceMinor: "9007199254740993", totalMinor: "54043195528445958")
            ])
            try await f.counts(holds: 1, claims: 5)
        }
    }

    @Test func invalidSavedNamesAndInconsistentAmountsNeverProducePartialDetails() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.createBooking(client).reservationID
            let path = f.detailPath(id)
            let invalidName = String(repeating: "a", count: 200) + " "
            try await f.execute("""
                UPDATE public.reservation_items SET product_name_snapshot=\(invalidName)
                WHERE facility_id=\(f.facility) AND reservation_id=\(id) AND product_id=\(f.stay)
                """)
            let response = try await client.execute(uri: path, method: .get, headers: f.readHeaders)
            checkFailure(response, .serviceUnavailable)
            let redacted = !String(decoding: response.body.readableBytesView, as: UTF8.self).contains(invalidName)
            #expect(redacted)
            for price in [499, Int64.max] {
                try await f.execute("""
                    UPDATE public.reservation_items SET product_name_snapshot='Synthetic overnight tent',
                        unit_price_minor=\(price)
                    WHERE facility_id=\(f.facility) AND reservation_id=\(id) AND product_id=\(f.stay)
                    """)
                try await f.reject(client, .serviceUnavailable, uri: path)
            }
            try await f.counts(holds: 1, claims: 5)
        }
    }

    @Test func aMissingLastPositionCannotHideEvenAFreeLine() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            try await f.execute("""
                UPDATE public.products SET unit_price_minor=0
                WHERE facility_id=\(f.facility) AND id=\(f.shared)
                """)
            let id = try await f.createBooking(client).reservationID
            let detail = try await f.detail(client, id)
            try #require(detail.items.count == 2)
            #expect(detail.items[1].totalMinor == "0")
            try await f.execute("""
                DELETE FROM public.reservation_item_positions
                WHERE facility_id=\(f.facility) AND reservation_id=\(id) AND position=1
                """)
            try await f.reject(client, .serviceUnavailable, uri: f.detailPath(id))
        }
    }

    @Test func pagesKeepCancelledRowsAndBreakTiesByDescendingID() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            var tied = [UUID]()
            for _ in 0..<2 {
                let booking = try await f.createBooking(client)
                let cancelled = try await f.cancel(client, booking.holdID)
                try #require(cancelled.status == .noContent)
                tied.append(booking.reservationID)
            }
            // Model two legacy reservations without terms. New reservations bind
            // creation time to the policy snapshot and cannot be retimed.
            try await f.execute("DELETE FROM public.reservation_cancellation_terms WHERE facility_id=\(f.facility)")
            try await f.execute("""
                UPDATE public.reservations SET created_at=statement_timestamp()-interval '1 minute'
                WHERE facility_id=\(f.facility)
                """)
            let latest = try await f.createBooking(client)
            let expected = [latest.reservationID] + tied.sorted { $0.uuidString > $1.uuidString }
            var actual = [UUID]()
            var query = "&limit=1"
            for (index, expectedID) in expected.enumerated() {
                let page = try await f.page(client, query: query)
                try #require(page.reservations.count == 1)
                let summary = page.reservations[0]
                actual.append(summary.reservationID)
                #expect(summary.status == (index == 0 ? "pending_payment" : "cancelled"))
                let detail = try await f.detail(client, expectedID)
                #expect(detail.reservation == summary)
                #expect(page.nextBefore == (index < expected.count - 1 ? expectedID : nil))
                query = "&limit=1&before=\(expectedID)"
            }
            #expect(actual == expected)
            let end = try await f.page(client, query: query)
            #expect(end.reservations.isEmpty)
            #expect(end.nextBefore == nil)
        }
    }

    @Test func readingPastTheDeadlineDoesNotReleaseThePendingReservation() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let booking = try await f.createBooking(client)
            try await f.elapse(booking.holdID, pending: true)
            let detail = try await f.detail(client, booking.reservationID)
            #expect(detail.reservation.status == "expired")
            let before = try await f.page(client)
            #expect(before.reservations == [detail.reservation])
            try await f.checkAggregate(booking.holdID, hold: "pending_payment", reservation: "pending_payment",
                                       payment: "not_started")
            try await f.counts(holds: 1, claims: 5)
            let worker = InventoryExpiryStore(client: f.base.pool, facilityID: f.facility)
            #expect(try await worker.expireNext())
            let after = try await f.page(client)
            #expect(after.reservations == before.reservations)
            let expired = try await f.detail(client, booking.reservationID)
            #expect(expired.reservation == detail.reservation)
            try await f.counts(holds: 1, claims: 0, released: 5)
        }
    }

    @Test func onlyAnActiveCustomerCanUseTheirOwnFacilityReservationAndCursor() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let booking = try await f.createBooking(client)
            let id = booking.reservationID
            let other = try await f.customer(for: f.base.managerID)
            let hidden = try await f.page(client, as: customerHeaders(other))
            #expect(hidden.reservations.isEmpty)
            #expect(hidden.nextBefore == nil)
            let otherList = f.listPath.replacing(f.facility.uuidString, with: f.base.facilityB.uuidString)
            let response = try await client.execute(uri: otherList, method: .get, headers: f.readHeaders)
            let (data, _) = try readBody(response)
            let empty = try JSONDecoder().decode(Page.self, from: data)
            #expect(empty.reservations.isEmpty)
            #expect(empty.nextBefore == nil)
            for path in [f.detailPath(id), f.listPath + "&before=\(id)"] {
                let otherFacility = path.replacing(f.facility.uuidString, with: f.base.facilityB.uuidString)
                try await f.reject(client, .notFound, uri: otherFacility)
                try await f.reject(client, .notFound, uri: path, headers: customerHeaders(other))
                try await f.reject(client, .notFound, uri: path.replacing(id.uuidString, with: UUID().uuidString))
            }
            var anonymous = f.readHeaders
            anonymous[.cookie] = nil
            for path in [f.listPath, f.detailPath(id)] {
                try await f.reject(client, .unauthorized, uri: path, headers: anonymous)
                try await f.reject(client, .forbidden, uri: path, headers: f.base.headers(f.base.staff))
                try await f.reject(client, .unauthorized, uri: path, headers: customerHeaders(f.base.manager))
            }
            try await f.execute("""
                UPDATE public.passkey_credentials SET revoked_at=clock_timestamp()
                WHERE user_id=\(f.base.customer.session.subject.userID)
                """)
            for path in [f.listPath, f.detailPath(id)] {
                try await f.reject(client, .unauthorized, uri: path)
            }
        }
    }

    @Test func getRequiresAnExplicitScopeAndDisallowsBodiesAndAmbiguousParameters() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.createBooking(client).reservationID
            for path in [f.reservationsPath, f.reservationsPath + "/\(id)"] {
                for query in ["", "?scope=all", "?scope=before_checkout&scope=before_checkout",
                              "?scope=before_checkout&userID=\(UUID())",
                              "?scope=history&scope=before_checkout", "?scope=history&userID=\(UUID())"] {
                    try await f.reject(client, .badRequest, uri: path + query)
                }
                let response = try await client.execute(uri: path + "?scope=before_checkout", method: .get,
                                                        headers: f.headers, body: .init(string: "{}"))
                checkFailure(response, .badRequest)
            }
            for query in ["limit=0", "limit=21", "limit=x", "limit=1&limit=2", "before=", "before=bad",
                          "before=\(id)&before=\(id)"] {
                try await f.reject(client, .badRequest, uri: f.listPath + "&" + query)
            }
            try await f.reject(client, .badRequest, uri: f.detailPath(id) + "&limit=1")
            try await f.reject(client, .badRequest, uri: f.reservationsPath + "/bad?scope=before_checkout")
        }
    }

    @Test func historyWithoutItsDedicatedConnectionNeverFallsBackToTheEarlierScope() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.createBooking(client).reservationID
            let paths = [f.reservationsPath + "?scope=history", f.reservationsPath + "/\(id)?scope=history"]
            @Sendable func check(_ client: any TestClientProtocol) async throws {
                var anonymous = f.readHeaders
                anonymous[.cookie] = nil
                for path in paths {
                    try await f.reject(client, .serviceUnavailable, uri: path)
                    try await f.reject(client, .unauthorized, uri: path, headers: anonymous)
                    try await f.reject(client, .unauthorized, uri: path, headers: customerHeaders(f.base.manager))
                    try await f.reject(client, .forbidden, uri: path, headers: f.base.headers(f.base.staff))
                }
            }
            try await check(client)
            // This database has no history functions, and a connection for
            // another facility cannot answer for this one.
            for facility in [f.facility, f.base.facilityB] {
                let api = ServiceAPI(authenticationClient: f.base.pool, checkoutGateway: nil,
                    cancellationConnection: .init(client: f.base.pool, facilityID: facility))
                try await makeApplication(configuration: .init(), api: api).test(.live) { other in
                    try await check(other)
                }
            }
            let page = try await f.page(client)
            #expect(page.reservations.map(\.reservationID) == [id])
        }
    }

    @Test func sessionExpiringBehindTheReaderLockCannotReadSavedItems() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.createBooking(client).reservationID
            let owner = f.base.customer.session.subject.userID
            try await f.execute("""
                UPDATE public.auth_sessions SET expires_at=statement_timestamp()+interval '3 seconds'
                WHERE user_id=\(owner)
                """)
            let response = try await f.waitForExpiryBehindSessionLock(watch: { blockerPID in
                """
                SELECT clock_timestamp() >= expires_at,
                       EXISTS (SELECT 1 FROM pg_stat_activity
                               WHERE datname=current_database() AND usename=current_user
                                 AND wait_event_type='Lock' AND \(blockerPID)=ANY(pg_blocking_pids(pid)))
                FROM public.auth_sessions WHERE user_id=\(owner)
                """
            }) {
                try await client.execute(uri: f.detailPath(id), method: .get, headers: f.readHeaders)
            }
            checkFailure(response, .unauthorized)
        }
    }

    @Test func paymentStartedOnTheReservationLinkIsNotPreCheckout() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let booking = try await f.createBooking(client)
            try await f.execute("""
                UPDATE public.reservation_holds SET payment_status='initiated'
                WHERE facility_id=\(f.facility) AND reservation_id=\(booking.reservationID)
                """)
            try await f.checkHiddenBooking(client, booking.reservationID)
        }
    }
}
