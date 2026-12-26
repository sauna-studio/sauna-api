import Foundation
import HTTPTypes
import HummingbirdTesting
import NIOCore
import PostgresNIO
@testable import SaunaAPIDatabase
@testable import SaunaAPIIdentity
import Testing
@testable import SaunaAPIServer

private struct Facilities: Decodable {
    struct Item: Decodable, Equatable { let id: UUID; let name, role: String }
    let facilities: [Item]
    let next: UUID?
}
private struct Resources: Decodable {
    struct Item: Decodable, Equatable { let id: UUID; let kind, name: String; let capacity: Int; let enabled: Bool }
    let resources: [Item]
    let next: UUID?
}

private func decode<Value: Decodable>(_ response: TestResponse) throws -> Value {
    let status = response.status.code
    try #require(status == 200, "Staff directory HTTP status \(status)")
    #expect(response.headers[.cacheControl] == "no-store")
    return try JSONDecoder().decode(Value.self, from: Data(response.body.readableBytesView))
}

private func withDirectory(_ body: @escaping @Sendable (FacilityHTTPFixture, any TestClientProtocol) async throws -> Void) async throws {
    try await withFacilityHTTPFixture { fixture in
        func cleanup() async throws {
            for facility in [fixture.facilityA, fixture.facilityB] {
                _ = try await fixture.pool.query("DELETE FROM public.inventory_resources WHERE facility_id=\(facility)").collect()
            }
        }
        do {
            for (facility, kind, name, enabled) in [(fixture.facilityA, "sauna", "Hut", true), (fixture.facilityA, "tent", "Pitch", false),
                                                    (fixture.facilityB, "sauna", "Foreign", true)] {
                _ = try await fixture.pool.query("INSERT INTO public.inventory_resources(facility_id,kind,name,capacity,enabled) VALUES (\(facility),\(kind),\(name),4,\(enabled))").collect()
            }
            _ = try await fixture.pool.query("UPDATE public.facilities SET name='Riverside' WHERE id=\(fixture.facilityA)").collect()
            let app = try makeApplication(configuration: .init(), api: .init(authenticationClient: fixture.pool))
            try await app.test(.live) { try await body(fixture, $0) }
        } catch { try await cleanup(); throw error }
        try await cleanup()
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
struct StaffDirectoryHTTPTests {
    private let root = "/staff/facilities"

    @Test func aPersonSeesOnlyTheirCurrentMemberships() async throws {
        try await withDirectory { f, client in
            func mine(_ grant: SessionGrant, _ query: String = "") async throws -> Facilities {
                try decode(await client.execute(uri: root + query, method: .get, headers: f.headers(grant)))
            }
            let all = try await mine(f.manager)
            #expect(Set(all.facilities.map(\.id)) == [f.facilityA, f.emptyFacility] && all.next == nil)
            #expect(all.facilities.allSatisfy { $0.role == "manager" })
            #expect(all.facilities.filter { $0.name == "Riverside" }.map(\.id) == [f.facilityA])
            #expect(try await mine(f.staff).facilities.map(\.role) == ["staff"])
            #expect(try await mine(f.owner).facilities.map(\.id) == [f.facilityB])

            let first = try await mine(f.manager, "?limit=1"), next = try #require(first.next)
            let rest = try await mine(f.manager, "?limit=1&after=\(next)")
            #expect(first.facilities + rest.facilities == all.facilities && rest.next == nil)

            _ = try await f.pool.query("UPDATE public.facility_memberships SET role='staff' WHERE facility_id=\(f.facilityA) AND user_id=\(f.managerID)").collect()
            #expect(try await mine(f.manager).facilities.first { $0.id == f.facilityA }?.role == "staff")
            _ = try await f.pool.query("UPDATE public.facility_memberships SET status='revoked' WHERE user_id=\(f.managerID)").collect()
            let none = try await mine(f.manager)
            #expect(none.facilities.isEmpty && none.next == nil)
            _ = try await f.pool.query("UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE user_id=\(f.managerID)").collect()
            checkFailure(try await client.execute(uri: root, method: .get, headers: f.headers(f.manager)), .unauthorized)
        }
    }

    @Test func equipmentIsListedForMembersOfItsFacility() async throws {
        try await withDirectory { f, client in
            let path = "\(root)/\(f.facilityA)/inventory-resources"
            func equipment(_ grant: SessionGrant, _ query: String = "") async throws -> Resources {
                try decode(await client.execute(uri: path + query, method: .get, headers: f.headers(grant)))
            }
            let all = try await equipment(f.staff)
            #expect(Set(all.resources.map(\.name)) == ["Hut", "Pitch"] && all.next == nil)
            let tent = try #require(all.resources.first { $0.name == "Pitch" })
            #expect(tent.kind == "tent" && tent.capacity == 4 && !tent.enabled)
            let first = try await equipment(f.manager, "?limit=1"), next = try #require(first.next)
            let rest = try await equipment(f.manager, "?limit=1&after=\(next)")
            #expect(first.resources + rest.resources == all.resources && rest.next == nil)
            let empty: Resources = try decode(await client.execute(uri: "\(root)/\(f.emptyFacility)/inventory-resources", method: .get, headers: f.headers(f.manager)))
            #expect(empty.resources.isEmpty)

            let foreign: Resources = try decode(await client.execute(uri: "\(root)/\(f.facilityB)/inventory-resources", method: .get, headers: f.headers(f.owner)))
            #expect(foreign.resources.map(\.name) == ["Foreign"])
            checkFailure(try await client.execute(uri: path, method: .get, headers: f.headers(f.owner)), .notFound)
            checkFailure(try await client.execute(uri: "\(root)/\(UUID())/inventory-resources", method: .get, headers: f.headers(f.manager)), .notFound)
            _ = try await f.pool.query("UPDATE public.facility_memberships SET status='revoked' WHERE user_id=\(f.managerID)").collect()
            checkFailure(try await client.execute(uri: path, method: .get, headers: f.headers(f.manager)), .notFound)
        }
    }

    @Test func otherRequestsAreRefused() async throws {
        try await withDirectory { f, client in
            for path in [root, "\(root)/\(f.facilityA)/inventory-resources"] {
                for query in ["?limit=0", "?limit=101", "?limit=1&limit=2", "?after=x", "?role=owner"] {
                    checkFailure(try await client.execute(uri: path + query, method: .get, headers: f.headers(f.staff)), .badRequest)
                }
                checkFailure(try await client.execute(uri: path, method: .get, headers: f.headers(f.staff), body: .init(string: "{}")), .badRequest)
                var keyed = f.headers(f.staff)
                keyed[HTTPField.Name("Idempotency-Key")!] = UUID().uuidString
                checkFailure(try await client.execute(uri: path, method: .get, headers: keyed), .badRequest)
                checkFailure(try await client.execute(uri: path, method: .get, headers: f.headers(f.customer)), .unauthorized)
                checkFailure(try await client.execute(uri: path, method: .get, headers: customerHeaders(f.customer)), .forbidden)
                checkFailure(try await client.execute(uri: path, method: .get, headers: [.origin: "http://localhost:5174"]), .unauthorized)
            }
        }
    }

    @Test(arguments: ["session", "expiry", "credential"])
    func eachReadChecksTheSessionAgain(change: String) async throws {
        try await withDirectory { f, _ in
            try await SessionStore(client: f.pool, relyingParty: .staff).withSessionTransaction(token: f.manager.token) { connection, session in
                let store = InventoryStore(connection: connection, subject: session.subject, token: f.manager.token, party: .staff)
                #expect(try await store.facilities(after: nil, limit: 1).facilities.count == 1)
                #expect(try await store.resources(facilityID: f.facilityA, after: nil, limit: 1).resources.count == 1)
                let end: PostgresQuery = switch change {
                case "session": "UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE user_id=\(f.managerID)"
                case "expiry": "UPDATE public.auth_sessions SET created_at=clock_timestamp()-interval '2 hours',expires_at=clock_timestamp()-interval '1 hour' WHERE user_id=\(f.managerID)"
                default: "UPDATE public.passkey_credentials SET revoked_at=clock_timestamp() WHERE user_id=\(f.managerID)"
                }
                _ = try await f.pool.query(end).collect()
                await #expect(throws: AuthenticationError.rejected) { _ = try await store.facilities(after: nil, limit: 1) }
                await #expect(throws: InventoryError.notAvailable) { _ = try await store.resources(facilityID: f.facilityA, after: nil, limit: 1) }
            }
        }
    }
}
