import Foundation
import HTTPTypes
import HummingbirdTesting
import NIOCore
import PostgresNIO
@testable import SaunaAPIDatabase
@testable import SaunaAPIIdentity
@testable import SaunaAPIServer

private struct InterceptHistory: CustomerReservationHistoryReading {
    let next: @Sendable (CustomerReservationHistoryRequest) async throws
        -> [InventoryQueries.CustomerReservationHistoryRow]

    func read(_ request: CustomerReservationHistoryRequest) async throws
        -> [InventoryQueries.CustomerReservationHistoryRow] { try await next(request) }
}

private struct HistoryHTTP {
    struct Entry: Decodable, Equatable {
        let reservationID, facilityID, holdID: UUID
        let status, paymentStatus, refundStatus: String
        let cancelledBy: String?
        let needsReview: Bool
        let actions: [String]
        let createdAt, expiresAt, currency, totalMinor: String

        var state: [String] {
            [status, paymentStatus, refundStatus, needsReview ? "review" : "clear"] + actions
                + (cancelledBy.map { ["by \($0)"] } ?? [])
        }
    }
    struct Page: Decodable {
        let scope: String
        let reservations: [Entry]
        let nextBefore: UUID?
    }
    struct Detail: Decodable {
        struct Line: Decodable, Equatable {
            let productID: UUID
            let productName, startsAt, endsAt: String
            let quantity: Int
            let unitPriceMinor, totalMinor: String
        }
        let scope: String
        let reservation: Entry
        let items: [Line]
    }

    static let fields: Set<String> = ["reservationID", "facilityID", "holdID", "status", "paymentStatus", "refundStatus",
                                     "needsReview", "actions", "createdAt", "expiresAt", "currency", "totalMinor"]

    /// The extra field appears only for a decision by the facility, never as null.
    private static func complete(_ entry: [String: Any]) -> Bool {
        let keys = Set(entry.keys)
        return keys == fields || (keys == fields.union(["cancelledBy"]) && entry["cancelledBy"] as? String == "facility")
    }
    let fixture: CancellationScenarios
    let client: any TestClientProtocol
    let check: DisclosureCheck

    func headers(_ customer: Int) throws -> HTTPFields {
        [.origin: "http://localhost:5173",
         .cookie: "__Host-sauna-customer-session=" + (try fixture.token(customer)).encoded]
    }

    func path(_ booking: UUID? = nil, site: UUID? = nil) -> String {
        "/facilities/\(site ?? fixture.east)/reservations" + (booking.map { "/\($0)" } ?? "") + "?scope=history"
    }

    private func send(_ uri: String, _ fields: HTTPFields) async throws -> TestResponse {
        let count = check.requests
        let result = try await client.execute(uri: uri, method: .get, headers: fields)
        guard check.requests > count, !check.detected, check.safeHeaders(result.headers) else {
            throw LocalDatabaseError.unavailable
        }
        return result
    }

    func reject(_ uri: String, _ fields: HTTPFields, _ expected: HTTPResponse.Status) async throws {
        let result = try await send(uri, fields)
        guard result.status == expected, result.headers[.contentType] == "application/problem+json",
              result.body.readableBytes < 100 else { throw LocalDatabaseError.unavailable }
    }

    private func object(_ uri: String, _ customer: Int) async throws -> (Data, [String: Any]) {
        let result = try await send(uri, headers(customer))
        let data = Data(result.body.readableBytesView)
        guard result.status == .ok, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              !["pi_", "cs_test", "re_", "evt_"].contains(where: String(decoding: data, as: UTF8.self).contains) else {
            throw LocalDatabaseError.unavailable
        }
        return (data, object)
    }

    func page(_ customer: Int, _ query: String = "") async throws -> Page {
        let (data, object) = try await object(path() + query, customer)
        let page = try JSONDecoder().decode(Page.self, from: data)
        let keys: Set<String> = page.nextBefore == nil ? ["scope", "reservations"] : ["scope", "reservations", "nextBefore"]
        guard page.scope == "history", Set(object.keys) == keys,
              let entries = object["reservations"] as? [[String: Any]],
              entries.allSatisfy(Self.complete) else { throw LocalDatabaseError.unavailable }
        return page
    }

    func detail(_ customer: Int, _ booking: UUID) async throws -> Detail {
        let (data, object) = try await object(path(booking), customer)
        let detail = try JSONDecoder().decode(Detail.self, from: data)
        guard detail.scope == "history", Set(object.keys) == ["scope", "reservation", "items"],
              let entry = object["reservation"] as? [String: Any], Self.complete(entry),
              detail.reservation.reservationID == booking, detail.reservation.facilityID == fixture.east else {
            throw LocalDatabaseError.unavailable
        }
        return detail
    }

    /// The list and the detail must describe one booking in the same way.
    func expect(_ customer: Int, _ state: [String]) async throws {
        let entry = try await detail(customer, fixture.id(1, customer)).reservation
        guard entry.state == state, try await page(customer, "&limit=20").reservations.contains(entry) else {
            throw LocalDatabaseError.unavailable
        }
    }
}

extension CancellationScenarios {
    private func historyBooking(_ number: Int) -> UUID {
        UUID(uuidString: "03000001-0000-4000-8000-" + ("000000000000" + String(number)).suffix(12))!
    }

    private func withHistory(gateway: (any CheckoutGateway)? = nil,
                             _ body: @escaping @Sendable (HistoryHTTP) async throws -> Void) async throws {
        let api = ServiceAPI(authenticationClient: app, checkoutGateway: gateway,
                             cancellationConnection: .init(client: writer, facilityID: east))
        let check = DisclosureCheck(sessions.flatMap { [$0.encoded, $0.csrfToken] } +
            ["pi_accepted_", "cs_test_accepted_", "re_accepted_", "evt_accepted_"])
        let application = try makeApplication(configuration: .init(), api: api, traceHTTP: true)
        try await InspectedApplication(app: application, logger: check.logger).test(.live) { client in
            try await body(HistoryHTTP(fixture: self, client: client, check: check))
        }
        guard !check.detected, check.requests > 0 else { throw LocalDatabaseError.unavailable }
    }

    private func verifyHistoryAccess() async throws {
        let digest = try token(3).digest
        for (client, site) in [(app, east), (sender, east), (release, east), (receiver, east), (writer, west)] {
            try await client.withConnection { connection in
                try await denied(InventoryQueries.customerReservationHistory(facilityID: site, userID: id(2, 3),
                    tokenHash: digest, reservationID: nil, anchorID: nil, pageSize: 20), on: connection)
            }
        }
    }

    private func verifyHistoryPages(_ http: HistoryHTTP) async throws {
        let first = try await http.page(3, "&limit=20")
        guard first.reservations.count == 20, first.nextBefore == historyBooking(4),
              first.reservations.prefix(4).map(\.reservationID) == [1, 3, 2, 20].map(historyBooking),
              first.reservations.allSatisfy({ $0.facilityID == east && $0.currency == "JPY" && $0.totalMinor == "1500" })
        else { throw LocalDatabaseError.unavailable }
        let last = try await http.page(3, "&limit=20&before=\(historyBooking(4))")
        guard last.reservations.map(\.reservationID) == [id(1, 3)], last.nextBefore == nil,
              last.reservations[0].state == ["confirmed", "paid", "none", "clear"] else {
            throw LocalDatabaseError.unavailable
        }
        // Tied creation times must neither repeat nor skip a booking.
        var seen = [UUID](), next: UUID?
        repeat {
            let page = try await http.page(3, "&limit=6" + (next.map { "&before=\($0)" } ?? ""))
            seen += page.reservations.map(\.reservationID)
            next = page.nextBefore
        } while next != nil && seen.count < 30
        guard seen == (first.reservations + last.reservations).map(\.reservationID),
              try await http.page(3, "&before=\(id(1, 3))").reservations.isEmpty,
              try await http.page(3).reservations.count == 10,
              // This customer only has a booking in the other facility.
              try await http.page(20).reservations.isEmpty else { throw LocalDatabaseError.unavailable }
        let detail = try await http.detail(3, historyBooking(1))
        guard detail.reservation == first.reservations[0], detail.items.count == 2,
              detail.items.map(\.productName) == ["East", "East"], detail.items.map(\.quantity) == [1, 1],
              detail.items.map(\.unitPriceMinor) == ["1500", "0"], detail.items.map(\.totalMinor) == ["1500", "0"],
              detail.items[0].startsAt == detail.items[1].endsAt else { throw LocalDatabaseError.unavailable }
    }

    private func verifyHistoryDisclosure(_ http: HistoryHTTP) async throws {
        let owned = try http.headers(3)
        for uri in [http.path(), http.path(historyBooking(1))] {
            var fields = owned
            fields[.cookie] = nil
            try await http.reject(uri, fields, .unauthorized)
            for customer in [9, 10] { try await http.reject(uri, http.headers(customer), .unauthorized) }
            fields = owned
            fields[.origin] = "http://localhost:5174"
            try await http.reject(uri, fields, .forbidden)
            let other = uri.replacing(east.uuidString, with: west.uuidString)
            try await http.reject(other, owned, .serviceUnavailable)
        }
        // Another customer, another facility, a draft and an unknown ID look alike.
        for hidden in [id(1, 4), historyBooking(21), historyBooking(99), historyBooking(98)] {
            try await http.reject(http.path(hidden), owned, .notFound)
            try await http.reject(http.path() + "&before=\(hidden)", owned, .notFound)
        }
        for query in ["&limit=0", "&limit=21", "&limit=x", "&before=bad", "&before="] {
            try await http.reject(http.path() + query, owned, .badRequest)
        }
        try await http.reject(http.path(historyBooking(1)) + "&limit=1", owned, .badRequest)
        // A saved visit outside the supported dates invalidates the whole answer.
        for uri in [http.path(), http.path(id(1, 27))] {
            try await http.reject(uri, http.headers(27), .serviceUnavailable)
        }
    }

    private func verifyHistoryLockLimit() async throws {
        let session = try token(1)
        let service = FacilityService(client: app, token: session, relyingParty: .customer)
        let store = CustomerCancellationStore(client: writer, facilityID: east)
        let blocked = InterceptHistory { request in
            try await app.withConnection { connection in
                _ = try await CheckoutTransaction.query("BEGIN", on: connection)
                do {
                    let locked = try await CheckoutTransaction.query("""
                        UPDATE public.auth_sessions SET revoked_at=NULL WHERE token_hash=\(session.digest) RETURNING 1
                        """, on: connection)
                    guard locked.count == 1 else { throw LocalDatabaseError.unavailable }
                    let start = ContinuousClock.now
                    do {
                        _ = try await store.read(request)
                        throw LocalDatabaseError.unavailable
                    } catch FacilityStoreError.unavailable {}
                    // The database gives up well before the ten-second client deadline.
                    guard start.duration(to: .now) < .seconds(5) else { throw LocalDatabaseError.unavailable }
                    _ = try await CheckoutTransaction.query("ROLLBACK", on: connection)
                    return []
                } catch {
                    _ = try? await connection.close()
                    throw error
                }
            }
        }
        _ = try await service.customerReservationHistory(facilityID: east, selection: .detail(id(1, 1)), using: blocked)
        guard try await service.customerReservationHistory(facilityID: east, selection: .detail(id(1, 1)),
                                                           using: store).count == 2 else {
            throw LocalDatabaseError.unavailable
        }
    }

    private func verifyHistoryRevocation() async throws {
        for (customer, credential) in [(20, false), (22, true)] {
            let session = try token(customer)
            let service = FacilityService(client: app, token: session, relyingParty: .customer)
            let store = CustomerCancellationStore(client: writer, facilityID: east)
            guard try await service.customerReservationHistory(facilityID: east,
                selection: .page(before: nil, limit: 20), using: store).isEmpty else { throw LocalDatabaseError.unavailable }
            let intercept = InterceptHistory { request in
                guard String(describing: request) == "CustomerReservationHistoryRequest(<redacted>)",
                      String(reflecting: request) == "CustomerReservationHistoryRequest(<redacted>)" else {
                    throw LocalDatabaseError.unavailable
                }
                // The only application connection is free before the protected read.
                let changed = try await app.withConnection { connection in
                    let change: PostgresQuery = credential
                        ? "UPDATE public.passkey_credentials SET revoked_at=clock_timestamp() WHERE user_id=\(id(2, customer)) RETURNING 1"
                        : try "UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE token_hash=\(session.digest) RETURNING 1"
                    return try await CheckoutTransaction.query(change, on: connection).count
                }
                guard changed == 1 else { throw LocalDatabaseError.unavailable }
                return try await store.read(request)
            }
            do {
                _ = try await service.customerReservationHistory(facilityID: east,
                    selection: .page(before: nil, limit: 20), using: intercept)
                throw LocalDatabaseError.unavailable
            } catch AuthenticationError.rejected {}
        }
        do {
            _ = try await FacilityService(client: app, token: token(1), relyingParty: .staff)
                .customerReservationHistory(facilityID: east, selection: .detail(id(1, 1)),
                    using: InterceptHistory { _ in throw LocalDatabaseError.unavailable })
            throw LocalDatabaseError.unavailable
        } catch AuthenticationError.rejected {}
    }

    func verifyReservationHistory() async throws {
        try await verifyHistoryAccess()
        let pending = ["pending_payment", "not_started", "none", "clear"]
        try await withHistory { http in
            try await verifyHistoryPages(http)
            try await verifyHistoryDisclosure(http)
            try await http.expect(1, ["confirmed", "paid", "none", "clear", "preview_cancellation"])
            try await http.expect(8, ["under_review", "unknown", "none", "review"])
            guard try await http.detail(3, historyBooking(1)).reservation.state == pending + ["cancel_hold"],
                  try await http.detail(3, historyBooking(2)).reservation.state ==
                    ["expired", "not_started", "none", "clear"] else { throw LocalDatabaseError.unavailable }
        }
        let stub = CheckoutStub()
        // Reading twice must keep offering a first start: no attempt was made.
        try await withHistory(gateway: stub) { http in
            for _ in 0..<2 {
                guard try await http.detail(3, historyBooking(1)).reservation.state ==
                        pending + ["start_checkout", "cancel_hold"] else { throw LocalDatabaseError.unavailable }
            }
        }
        guard await stub.createCount == 0, await stub.retrievals == 0, await stub.recoveries == 0 else {
            throw LocalDatabaseError.unavailable
        }
        let stripe = StripeSessionFixture([])
        try await withHistory(gateway: stripe.gateway(now: { .distantFuture })) { http in
            guard try await http.detail(3, historyBooking(1)).reservation.state == pending + ["cancel_hold"] else {
                throw LocalDatabaseError.unavailable
            }
        }
        guard await stripe.requests.isEmpty else { throw LocalDatabaseError.unavailable }
        try await verifyHistoryLockLimit()
        try await verifyHistoryRevocation()
    }

    private func cancelByFacility(_ number: Int) async throws {
        let accepted = try await writer.withConnection { connection in
            // The manager's own synthetic staff session. The staff HTTP does not exist yet.
            try await CheckoutTransaction.query("""
                SELECT 1 FROM customer_cancellation.facility_accept(\(east),\(id(1, number)),\(id(3, number)),
                    \(id(2, 21)),sha256(convert_to('staff-21','UTF8')),'flood','JPY',1000)
                """, on: connection).count
        }
        guard accepted == 1 else { throw LocalDatabaseError.unavailable }
    }

    func verifyCancelledReservationHistory() async throws {
        // This customer's own request was lost before it reached the database.
        try await cancelByFacility(13)
        try await withHistory { http in
            try await http.expect(26, ["cancelled", "paid", "pending", "clear"])
            try await http.expect(6, ["cancelled", "paid", "not_required", "clear"])
            try await http.expect(17, ["cancelled", "paid", "succeeded", "clear"])
            try await http.expect(13, ["cancelled", "paid", "pending", "clear", "by facility"])
        }
    }
}
