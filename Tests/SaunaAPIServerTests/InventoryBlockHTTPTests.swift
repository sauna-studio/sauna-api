import Foundation
import HTTPTypes
import HummingbirdTesting
import NIOCore
import PostgresNIO
import SaunaAPIIdentity
import Testing

private let requestKey = HTTPField.Name("Idempotency-Key")!
private let csrfField = HTTPField.Name("X-Sauna-CSRF")!
private let period = "startsAt=2100-01-02T00:00:00Z&endsAt=2100-01-02T02:00:00Z"

private struct Block: Decodable, Equatable {
    struct Registration: Decodable, Equatable { let reason, recordedAt: String }
    struct Release: Decodable, Equatable { let releasedAt: String; let recordedAt: String? }
    let id, facilityID: UUID
    let scope: String
    let resourceID: UUID?
    let startsAt, endsAt: String
    let registration: Registration?
    let release: Release?
}
private struct BlockPage: Decodable { let blocks: [Block]; let next: UUID? }
private struct AffectedPage: Decodable {
    struct Booking: Decodable {
        struct Hold: Decodable { let id: UUID; let state: String }
        struct Reservation: Decodable { let id: UUID; let status: String }
        struct Allocation: Decodable { let productKind, startsAt, endsAt: String; let count: Int }
        let id: UUID
        let hold: Hold?
        let reservation: Reservation?
        let expiresAt: String?
        let expired: Bool
        let allocations: [Allocation]
    }
    let bookings: [Booking]
    let next: UUID?
}

private func body(_ scope: String = "facility", resource: UUID? = nil, start: String = "2100-01-02T00:00:00Z", end: String = "2100-01-02T02:00:00Z",
                  reason: String = "flood", extra: String = "") -> String {
    let resource = resource.map { #""resourceID":"\#($0)","# } ?? ""
    return #"{"scope":"\#(scope)",\#(resource)"startsAt":"\#(start)","endsAt":"\#(end)","reason":"\#(reason)"\#(extra)}"#
}

private extension CartFixture {
    var blocks: String { "/staff/facilities/\(facility)/inventory-blocks" }

    func staffHeaders(_ grant: SessionGrant? = nil, key: String? = nil) -> HTTPFields {
        var result = base.headers(grant ?? base.manager)
        if let key { result[requestKey] = key }
        return result
    }

    func post(_ client: any TestClientProtocol, _ path: String = "", _ payload: String? = nil,
              headers: HTTPFields) async throws -> TestResponse {
        try await client.execute(uri: blocks + path, method: .post, headers: headers, body: payload.map { ByteBuffer(string: $0) })
    }

    func get(_ client: any TestClientProtocol, _ path: String, as grant: SessionGrant? = nil) async throws -> TestResponse {
        try await client.execute(uri: blocks + path, method: .get, headers: staffHeaders(grant ?? base.staff))
    }

    func decode<Value: Decodable>(_ response: TestResponse, as type: Value.Type = Value.self) throws -> Value {
        let status = response.status.code
        try #require(status == 200, "Inventory block HTTP status \(status)")
        #expect(response.headers[.cacheControl] == "no-store")
        let text = String(buffer: response.body)
        // Staff can read each other's stops but not who made them.
        #expect(!text.uppercased().contains(base.managerID.uuidString))
        return try JSONDecoder().decode(type, from: Data(text.utf8))
    }

    func blockCount() async throws -> Int {
        var result = -1
        for try await count in try await base.pool.query("SELECT count(*) FROM public.inventory_blocks WHERE facility_id=\(facility)").decode(Int.self) { result = count }
        return result
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
struct InventoryBlockHTTPTests {
    @Test func aStopIsRegisteredOnceListedAndReleased() async throws {
        try await withCart(holdLifetime: 300) { f, client in
            let key = UUID().uuidString.lowercased(), headers = f.staffHeaders(key: key)
            let block: Block = try f.decode(await f.post(client, "", body(), headers: headers))
            #expect(block.scope == "facility" && block.resourceID == nil && block.release == nil)
            #expect(block.startsAt == "2100-01-02T00:00:00.000000Z" && block.endsAt == "2100-01-02T02:00:00.000000Z")
            #expect(block.registration?.reason == "flood" && block.registration?.recordedAt.utf8.count == 27)
            let search = try await client.execute(uri: "/facilities/\(f.facility)/products/\(f.shared)/availability?" + period, method: .get)
            #expect(String(buffer: search.body).contains(#""closed""#))

            #expect(try f.decode(await f.post(client, "", body(), headers: headers)) == block)
            checkFailure(try await f.post(client, "", body(reason: "weather"), headers: headers), .conflict)
            #expect(try await f.blockCount() == 1)

            let listed: BlockPage = try f.decode(await f.get(client, "?" + period))
            #expect(listed.blocks == [block] && listed.next == nil)
            let released: Block = try f.decode(await f.post(client, "/\(block.id)/release", headers: f.staffHeaders()))
            #expect(released.release?.recordedAt != nil && released.registration == block.registration)
            #expect(try f.decode(await f.post(client, "/\(block.id)/release", headers: f.staffHeaders())) == released)
            try await f.checkSeats(client, remaining: 4)
        }
    }

    @Test func aResourceStopKeepsItsKeyAfterTheReleaseAndForOtherManagers() async throws {
        try await withCart(holdLifetime: 300) { f, client in
            var sauna: UUID?
            for try await id in try await f.base.pool.query("SELECT id FROM public.inventory_resources WHERE facility_id=\(f.facility) AND kind='sauna'").decode(UUID.self) { sauna = id }
            let key = UUID().uuidString, payload = body("resource", resource: sauna, start: "2000-01-01T00:00:00Z", end: "9999-12-31T23:59:00Z", reason: "maintenance")
            let block: Block = try f.decode(await f.post(client, "", payload, headers: f.staffHeaders(key: key)))
            #expect(block.scope == "resource" && block.resourceID == sauna && block.registration?.reason == "maintenance")
            #expect(block.startsAt == "2000-01-01T00:00:00.000000Z" && block.endsAt == "9999-12-31T23:59:00.000000Z")
            let released: Block = try f.decode(await f.post(client, "/\(block.id)/release", headers: f.staffHeaders()))
            #expect(try f.decode(await f.post(client, "", payload, headers: f.staffHeaders(key: key))) == released)
            try await f.execute("UPDATE public.facility_memberships SET role='manager' WHERE facility_id=\(f.facility) AND role='staff'")
            checkFailure(try await f.post(client, "", payload, headers: f.staffHeaders(f.base.staff, key: key)), .conflict)
            #expect(try await f.blockCount() == 1)
        }
    }

    @Test func unrecordedAndExtremeRowsStayVisible() async throws {
        try await withCart(holdLifetime: 300) { f, client in
            try await f.execute("""
                INSERT INTO public.inventory_blocks(facility_id,starts_at,ends_at,released_at) VALUES
                    (\(f.facility),'0044-03-15 BC','20000-01-01',NULL),
                    (\(f.facility),'2100-01-02 00:00:00.000001Z','2100-01-02 01:00:00Z','2099-01-01Z')
                """)
            let page: BlockPage = try f.decode(await f.get(client, "?" + period))
            #expect(page.blocks.map(\.startsAt) == ["0001-01-01T00:00:00.000000Z", "2100-01-02T00:00:00.000001Z"])
            #expect(page.blocks.map(\.endsAt) == ["9999-12-31T23:59:59.000000Z", "2100-01-02T01:00:00.000000Z"])
            #expect(page.blocks.allSatisfy { $0.registration == nil })
            #expect(page.blocks[1].release == .init(releasedAt: "2099-01-01T00:00:00.000000Z", recordedAt: nil))
            let released: Block = try f.decode(await f.post(client, "/\(page.blocks[0].id)/release", headers: f.staffHeaders()))
            #expect(released.release?.recordedAt != nil)
        }
    }

    @Test func listsContinueFromTheLastItem() async throws {
        try await withCart(holdLifetime: 300) { f, client in
            for _ in 0..<2 { _ = try f.decode(await f.post(client, "", body(), headers: f.staffHeaders(key: UUID().uuidString)), as: Block.self) }
            let first: BlockPage = try f.decode(await f.get(client, "?\(period)&limit=1"))
            let next = try #require(first.next)
            let last: BlockPage = try f.decode(await f.get(client, "?\(period)&limit=1&after=\(next)"))
            #expect(last.next == nil && Set((first.blocks + last.blocks).map(\.id)).count == 2)
        }
    }

    @Test func affectedBookingsAreReportedWithoutPersonalData() async throws {
        try await withCart(holdLifetime: 300) { f, client in
            let hold = try await f.hold(client), reservation = try decodeReservation(await f.reserve(client, hold.holdID))
            let block: Block = try f.decode(await f.post(client, "", body(), headers: f.staffHeaders(key: UUID().uuidString)))
            let response = try await f.get(client, "/\(block.id)/affected-bookings?limit=1")
            let page: AffectedPage = try f.decode(response)
            let booking = try #require(page.bookings.first)
            #expect(page.bookings.count == 1 && page.next == nil)
            #expect(booking.id == hold.holdID && booking.hold?.id == hold.holdID && booking.hold?.state == "pending_payment")
            #expect(booking.reservation?.id == reservation.reservationID && booking.reservation?.status == "pending_payment")
            #expect(booking.expiresAt != nil && !booking.expired)
            #expect(booking.allocations.filter { $0.productKind == "shared_sauna" }.map(\.count) == [3])
            #expect(booking.allocations.first { $0.productKind == "shared_sauna" }?.startsAt == "2100-01-02T00:00:00.000000Z")
            for try await user in try await f.base.pool.query("SELECT user_id FROM public.inventory_holds WHERE facility_id=\(f.facility)").decode(UUID.self) {
                #expect(!String(buffer: response.body).uppercased().contains(user.uuidString))
            }
        }
    }

    @Test func otherRolesFacilitiesAndOriginsAreRefusedAlike() async throws {
        try await withCart(holdLifetime: 300) { f, client in
            let block: Block = try f.decode(await f.post(client, "", body(), headers: f.staffHeaders(key: UUID().uuidString)))
            let release = "/\(block.id)/release", affected = "/\(block.id)/affected-bookings"
            for grant in [f.base.staff, f.base.owner] {
                checkFailure(try await f.post(client, "", body(), headers: f.staffHeaders(grant, key: UUID().uuidString)), .notFound)
                checkFailure(try await f.post(client, release, headers: f.staffHeaders(grant)), .notFound)
            }
            for path in ["?" + period, affected] { checkFailure(try await f.get(client, path, as: f.base.owner), .notFound) }
            for path in ["/\(UUID())/affected-bookings", "?\(period)&after=\(UUID())"] { checkFailure(try await f.get(client, path), .notFound) }
            checkFailure(try await f.post(client, "/\(UUID())/release", headers: f.staffHeaders()), .notFound)
            checkFailure(try await f.post(client, "", body("resource", resource: UUID()), headers: f.staffHeaders(key: UUID().uuidString)), .notFound)

            // Real identifiers of the other facility look the same as unknown ones.
            let elsewhere = UUID()
            try await f.execute("INSERT INTO public.inventory_resources(facility_id,id,kind,name,capacity,enabled) VALUES (\(f.base.facilityB),\(elsewhere),'sauna','Foreign',4,true)")
            let foreign: Block = try f.decode(await client.execute(uri: "/staff/facilities/\(f.base.facilityB)/inventory-blocks", method: .post,
                headers: f.staffHeaders(f.base.owner, key: UUID().uuidString), body: .init(string: body("resource", resource: elsewhere))))
            checkFailure(try await f.post(client, "", body("resource", resource: elsewhere), headers: f.staffHeaders(key: UUID().uuidString)), .notFound)
            checkFailure(try await f.post(client, "/\(foreign.id)/release", headers: f.staffHeaders()), .notFound)
            for path in ["/\(foreign.id)/affected-bookings", "?\(period)&after=\(foreign.id)"] { checkFailure(try await f.get(client, path), .notFound) }

            var customer = f.headers
            customer[requestKey] = UUID().uuidString
            checkFailure(try await f.post(client, "", body(), headers: customer), .forbidden)
            for path in ["?" + period, affected] {
                checkFailure(try await client.execute(uri: f.blocks + path, method: .get, headers: f.headers), .forbidden)
            }
            var missing = f.staffHeaders(key: UUID().uuidString)
            missing[csrfField] = nil
            checkFailure(try await f.post(client, "", body(), headers: missing), .unauthorized)
            missing[requestKey] = nil
            checkFailure(try await f.post(client, release, headers: missing), .unauthorized)
            var wrong = f.staffHeaders()
            wrong[csrfField] = String(repeating: "A", count: 43)
            checkFailure(try await f.post(client, release, headers: wrong), .unauthorized)
            var foreignSite = f.staffHeaders()
            foreignSite[HTTPField.Name("Sec-Fetch-Site")!] = "cross-site"
            checkFailure(try await f.post(client, release, headers: foreignSite), .forbidden)
            let listed: BlockPage = try f.decode(await f.get(client, "?" + period))
            #expect(listed.blocks == [block])
        }
    }

    @Test func ambiguousOrMalformedRequestsChangeNothing() async throws {
        try await withCart(holdLifetime: 300) { f, client in
            let sauna = UUID()
            for payload in [body("resource"), body("facility", resource: sauna), body("everything"), body(reason: "party"),
                            body(end: "2100-01-02T02:00:30Z"), body(end: "2100-01-02T00:00:00Z"), body(end: "2100-02-30T02:00:00Z"),
                            body(start: "0000-01-01T00:00:00Z"), body(start: "0001-01-01T00:00:00Z"), body(start: "1999-12-31T23:59:00Z"),
                            body(start: "2020-01-01T00:00:00Z", end: "2020-01-02T00:00:00Z"), body(extra: #","resourceID":null"#),
                            body(extra: #","note":"text""#), body(extra: #","scope":"facility""#),
                            body(extra: #","sc\u006fpe":"facility""#), "{}", "[]", ""] {
                checkFailure(try await f.post(client, "", payload, headers: f.staffHeaders(key: UUID().uuidString)), .badRequest)
            }
            for key in [nil, "", "not-a-key", UUID().uuidString + "0"] {
                checkFailure(try await f.post(client, "", body(), headers: f.staffHeaders(key: key)), .badRequest)
            }
            checkFailure(try await f.post(client, "?scope=facility", body(), headers: f.staffHeaders(key: UUID().uuidString)), .badRequest)
            #expect(try await f.blockCount() == 0)

            let block: Block = try f.decode(await f.post(client, "", body(), headers: f.staffHeaders(key: UUID().uuidString)))
            for (path, payload, key) in [("/release", "{}", nil), ("/release?force=true", nil, nil),
                                         ("/release", nil, UUID().uuidString)] as [(String, String?, String?)] {
                checkFailure(try await f.post(client, "/\(block.id)" + path, payload, headers: f.staffHeaders(key: key)), .badRequest)
            }
            for path in ["?" + period, "/\(block.id)/affected-bookings"] {
                let withBody = try await client.execute(uri: f.blocks + path, method: .get, headers: f.staffHeaders(), body: .init(string: "{}"))
                checkFailure(withBody, .badRequest)
                checkFailure(try await client.execute(uri: f.blocks + path, method: .get, headers: f.staffHeaders(key: UUID().uuidString)), .badRequest)
            }
            var text = f.staffHeaders(key: UUID().uuidString)
            text[.contentType] = "text/plain"
            checkFailure(try await f.post(client, "", body(), headers: text), .badRequest)
            for query in ["", "?startsAt=2100-01-02T00:00:00Z", "?\(period)&limit=0", "?\(period)&limit=101", "?\(period)&after=x",
                          "?\(period)&limit=1&limit=2", "?\(period)&released=true",
                          "?startsAt=2100-01-02T02:00:00Z&endsAt=2100-01-02T00:00:00Z"] {
                checkFailure(try await f.get(client, query), .badRequest)
            }
            for query in ["?limit=0", "?limit=101", "?after=x", "?\(period)"] {
                checkFailure(try await f.get(client, "/\(block.id)/affected-bookings" + query), .badRequest)
            }
            let listed: BlockPage = try f.decode(await f.get(client, "?" + period))
            #expect(listed.blocks == [block])
        }
    }
}
