import Foundation
import HTTPTypes
import HummingbirdTesting
import NIOCore
import PostgresNIO
import SaunaAPIDatabase
import Testing
@testable import SaunaAPIServer

private let morning = "startsAt=2100-01-01T00:00:00Z&endsAt=2100-01-01T02:00:00Z"
private let afternoon = "startsAt=2100-01-01T06:00:00Z&endsAt=2100-01-01T08:00:00Z"
private let overnight = "startsAt=2100-01-01T06:00:00Z&endsAt=2100-01-02T01:00:00Z"

private struct AvailabilityFixture: Sendable {
    let pool: PostgresClient
    let first = UUID(), second = UUID()
    let shared = UUID(), exclusive = UUID(), day = UUID(), stay = UUID()
    let sauna = UUID(), tent = UUID(), spare = UUID()

    func execute(_ query: PostgresQuery) async throws {
        _ = try await pool.query(query).collect()
    }

    func prepare() async throws {
        for facility in [first, second] {
            try await execute("""
                INSERT INTO public.products(facility_id,id,kind,name,published,currency,unit_price_minor)
                VALUES (\(facility),\(shared),'shared_sauna','Shared',true,'JPY',200),
                       (\(facility),\(exclusive),'private_sauna','Private',true,'JPY',300),
                       (\(facility),\(day),'day_tent','Day',true,'JPY',400),
                       (\(facility),\(stay),'overnight_tent','Stay',true,'JPY',500)
                """)
            try await execute("""
                INSERT INTO public.product_offerings(facility_id,product_id,kind,capacity,
                    minimum_duration_minutes,maximum_duration_minutes,minimum_nights,maximum_nights)
                SELECT facility_id,id,kind,3,30,4320,
                       CASE WHEN kind='overnight_tent' THEN 1 ELSE 0 END,
                       CASE WHEN kind='overnight_tent' THEN 3 ELSE 0 END
                FROM public.products WHERE facility_id=\(facility)
                """)
            try await execute("""
                INSERT INTO public.product_sales_rules(facility_id,product_id,kind,slot_minutes,check_in_minute,check_out_minute)
                VALUES (\(facility),\(shared),'shared_sauna',60,NULL,NULL),
                       (\(facility),\(exclusive),'private_sauna',60,NULL,NULL),
                       (\(facility),\(day),'day_tent',NULL,NULL,NULL),
                       (\(facility),\(stay),'overnight_tent',NULL,900,600)
                """)
            try await execute("""
                INSERT INTO public.product_openings(facility_id,product_id,opens_at,closes_at)
                SELECT facility_id,product_id,'2100-01-01 00:00Z'::timestamptz + n * interval '24 hours',
                       '2100-01-01 09:00Z'::timestamptz + n * interval '24 hours'
                FROM public.product_sales_rules CROSS JOIN generate_series(0,2) AS n WHERE facility_id=\(facility)
                """)
            try await execute("""
                INSERT INTO public.inventory_resources(facility_id,id,kind,name,capacity,enabled)
                VALUES (\(facility),\(sauna),'sauna','Sauna',4,true),
                       (\(facility),\(tent),'tent','Tent',6,true),
                       (\(facility),\(spare),'tent','Spare',6,true)
                """)
            try await execute("""
                INSERT INTO public.inventory_product_resources(facility_id,product_id,product_kind,resource_id,resource_kind)
                SELECT o.facility_id,o.product_id,o.kind,r.id,r.kind
                FROM public.product_offerings o JOIN public.inventory_resources r ON r.facility_id=o.facility_id
                WHERE o.facility_id=\(facility) AND
                    r.kind=CASE WHEN o.kind IN ('day_tent','overnight_tent') THEN 'tent' ELSE 'sauna' END
                """)
        }
    }

    func cleanup() async throws {
        for id in [first, second] {
            try await execute("DELETE FROM public.inventory_blocks WHERE facility_id=\(id)")
            try await execute("DELETE FROM public.inventory_hold_expirations WHERE facility_id=\(id)")
            try await execute("DELETE FROM public.inventory_claims WHERE facility_id=\(id)")
            try await execute("DELETE FROM public.inventory_product_resources WHERE facility_id=\(id)")
            try await execute("DELETE FROM public.inventory_resources WHERE facility_id=\(id)")
            try await execute("DELETE FROM public.product_openings WHERE facility_id=\(id)")
            try await execute("DELETE FROM public.product_sales_rules WHERE facility_id=\(id)")
            try await execute("DELETE FROM public.product_offerings WHERE facility_id=\(id)")
            try await execute("DELETE FROM public.products WHERE facility_id=\(id)")
            try await execute("DELETE FROM public.facilities WHERE id=\(id)")
        }
    }

    func path(_ product: UUID, at facility: UUID? = nil) -> String {
        "/facilities/\(facility ?? first)/products/\(product)/availability"
    }

    func check(_ client: any TestClientProtocol, _ product: UUID, _ remaining: Int,
               _ status: String = "available", query: String = morning, at facility: UUID? = nil) async throws {
        let response = try await client.execute(uri: path(product, at: facility) + "?" + query, method: .get)
        try #require(response.status == .ok)
        #expect(response.headers[.cacheControl] == "no-store")
        #expect(response.headers[.setCookie] == nil)
        let data = Data(response.body.readableBytesView)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["remaining", "unit", "guaranteed", "status"])
        #expect(object["remaining"] as? Int == remaining)
        #expect(object["unit"] as? String == (product == shared ? "seats" : "resources"))
        #expect(object["guaranteed"] as? Bool == false)
        #expect(object["status"] as? String == status)
    }
}

private func withAvailability(_ body: @escaping @Sendable (AvailabilityFixture, any TestClientProtocol) async throws -> Void) async throws {
    let config = try LocalDatabaseConfiguration(environment: ProcessInfo.processInfo.environment)
    try await LocalDatabase.withClient(configuration: config, timeout: .seconds(30)) { pool in
        let fixture = AvailabilityFixture(pool: pool)
        try await fixture.execute("""
            INSERT INTO public.facilities(id,name,time_zone)
            VALUES (\(fixture.first),'Synthetic A','Asia/Tokyo'),(\(fixture.second),'Synthetic B','Asia/Tokyo')
            """)
        do {
            try await fixture.prepare()
            let app = try makeApplication(configuration: .init(), api: .init(authenticationClient: pool))
            try await app.test(.live) { client in try await body(fixture, client) }
        } catch {
            try await fixture.cleanup()
            throw error
        }
        try await fixture.cleanup()
    }
}

struct AvailabilityHTTPTests {
    @Test func malformedQueriesAndBodiesFailBeforeUnavailableDatabase() async throws {
        let path = "/facilities/\(UUID())/products/\(UUID())/availability?"
        let app = try makeApplication(configuration: .init())
        try await app.test(.live) { client in
            for query in [
                "", "startsAt=2100-01-01T00:00:00Z", "endsAt=2100-01-01T02:00:00Z",
                morning + "&startsAt=2100-01-01T00:00:00Z", morning + "&%65ndsAt=2100-01-01T02:00:00Z",
                morning + "&publication=draft", morning + "&people=1&people=2", morning + "&people=0",
                morning + "&people=-1", morning + "&people=2147483648", morning + "&people=1.5", morning + "&people=",
                "startsAt=2100-02-29T00:00:00Z&endsAt=2100-03-01T00:00:00Z",
                "startsAt=2100-01-01T00:00:00Z&endsAt=2101-01-02T00:01:00Z",
                "startsAt=2100-01-01T00:00:00Z&endsAt=2100-01-01T00:00:00Z",
                "startsAt=2100-01-01T00:00:00Z&endsAt=2099-12-31T23:59:00Z",
                morning.replacing("02:00:00Z", with: "02:00:01Z"),
                morning.replacing("00:00:00Z", with: "00:00:00.1Z"),
                morning.replacing("00:00:00Z", with: "09:00:00%2B09:00")
            ] {
                let response = try await client.execute(uri: path + query, method: .get)
                #expect(response.status == .badRequest, "Unexpected status for \(query)")
                #expect(response.headers[.cacheControl] == "no-store")
                #expect(response.headers[.setCookie] == nil)
            }
            let invalid = try await client.execute(uri: path + morning, method: .get, body: .init(string: "body"))
            #expect(invalid.status == .badRequest)
            let valid = try await client.execute(uri: path + morning, method: .get)
            #expect(valid.status == .serviceUnavailable)
            #expect(valid.headers[.cacheControl] == "no-store")
            #expect(valid.headers[.setCookie] == nil)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func seatsMustBeFreeThroughoutTheIntervalAcrossProductsAndActiveHolds() async throws {
        try await withAvailability { f, client in
            try await f.check(client, f.shared, 4)
            try await f.check(client, f.shared, 4, "party_too_large", query: morning + "&people=4")
            try await f.check(client, f.exclusive, 1, query: morning + "&people=3")
            let active = UUID(), expired = UUID()
            try await f.execute("""
                INSERT INTO public.inventory_claims(facility_id,id,product_id,product_kind,resource_id,resource_capacity,starts_at,ends_at,seat_slots)
                VALUES (\(f.first),gen_random_uuid(),\(f.shared),'shared_sauna',\(f.sauna),4,'2100-01-01 00:00Z','2100-01-01 01:00Z','[0,1)'),
                       (\(f.first),gen_random_uuid(),\(f.shared),'shared_sauna',\(f.sauna),4,'2100-01-01 01:00Z','2100-01-01 02:00Z','[0,1)'),
                       (\(f.first),gen_random_uuid(),\(f.shared),'shared_sauna',\(f.sauna),4,'2100-01-01 01:00Z','2100-01-01 02:00Z','[1,2)'),
                       (\(f.first),\(active),\(f.shared),'shared_sauna',\(f.sauna),4,'2100-01-01 00:00Z','2100-01-01 02:00Z','[2,3)'),
                       (\(f.first),\(expired),\(f.shared),'shared_sauna',\(f.sauna),4,'2100-01-01 00:00Z','2100-01-01 02:00Z','[3,4)'),
                       (\(f.first),gen_random_uuid(),\(f.exclusive),'private_sauna',\(f.sauna),4,'2100-01-01 02:00Z','2100-01-01 03:00Z','(,)')
                """)
            try await f.execute("""
                INSERT INTO public.inventory_hold_expirations(facility_id,claim_id,expires_at)
                VALUES (\(f.first),\(active),clock_timestamp() + interval '1 hour'),(\(f.first),\(expired),clock_timestamp())
                """)
            try await f.check(client, f.shared, 1)
            try await f.execute("""
                INSERT INTO public.inventory_claims(facility_id,id,product_id,product_kind,resource_id,resource_capacity,starts_at,ends_at,seat_slots)
                VALUES (\(f.second),\(expired),\(f.shared),'shared_sauna',\(f.sauna),4,'2100-01-01 00:00Z','2100-01-01 02:00Z','[3,4)')
                """)
            try await f.execute("""
                INSERT INTO public.inventory_hold_expirations(facility_id,claim_id,expires_at)
                VALUES (\(f.second),\(expired),clock_timestamp() + interval '1 hour')
                """)
            try await f.check(client, f.shared, 3, at: f.second)
            try await f.check(client, f.shared, 1)
            try await f.check(client, f.shared, 1, "sold_out", query: morning + "&people=2")
            try await f.check(client, f.shared, 2, query: "startsAt=2100-01-01T00:00:00Z&endsAt=2100-01-01T01:00:00Z")
            try await f.check(client, f.shared, 0, "sold_out", query: "startsAt=2100-01-01T02:00:00Z&endsAt=2100-01-01T03:00:00Z")
            try await f.check(client, f.exclusive, 0, "sold_out")
            try await f.check(client, f.shared, 3, at: f.second)
            try await f.execute("UPDATE public.inventory_claims SET released_at=clock_timestamp() WHERE facility_id=\(f.first) AND id<>\(expired)")
            try await f.check(client, f.shared, 4)
            try await f.check(client, f.exclusive, 1)
            let rows = try await f.pool.query("SELECT count(*) FROM public.inventory_claims WHERE facility_id=\(f.first) AND id=\(expired) AND released_at IS NULL")
            var counts: [Int] = []
            for try await count in rows.decode(Int.self) { counts.append(count) }
            #expect(counts == [1])
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func tentStaysRespectDayUseMaintenanceClosuresAndDisabledResources() async throws {
        try await withAvailability { f, client in
            try await f.check(client, f.day, 2, query: afternoon)
            try await f.check(client, f.stay, 2, query: overnight)
            try await f.execute("""
                INSERT INTO public.inventory_claims(facility_id,product_id,product_kind,resource_id,resource_capacity,starts_at,ends_at,seat_slots)
                VALUES (\(f.first),\(f.day),'day_tent',\(f.tent),6,'2100-01-01 06:00Z','2100-01-01 08:00Z','(,)')
                """)
            try await f.check(client, f.stay, 1, query: overnight)
            try await f.execute("""
                INSERT INTO public.inventory_blocks(facility_id,resource_id,starts_at,ends_at)
                VALUES (\(f.first),\(f.spare),'2100-01-01 08:00Z','2100-01-01 09:00Z')
                """)
            try await f.check(client, f.day, 1, query: afternoon)
            try await f.check(client, f.stay, 0, "sold_out", query: overnight)
            try await f.execute("UPDATE public.inventory_blocks SET released_at=clock_timestamp() WHERE facility_id=\(f.first)")
            try await f.check(client, f.stay, 1, query: overnight)
            try await f.execute("UPDATE public.inventory_resources SET enabled=false WHERE facility_id=\(f.first) AND id=\(f.spare)")
            try await f.check(client, f.stay, 0, "sold_out", query: overnight)
            try await f.execute("""
                INSERT INTO public.inventory_blocks(facility_id,starts_at,ends_at)
                VALUES (\(f.first),'2100-01-01 00:30Z','2100-01-01 01:00Z')
                """)
            try await f.check(client, f.shared, 0, "closed", query: morning + "&people=4")
            try await f.check(client, f.day, 0, "closed")
            try await f.check(client, f.shared, 4, at: f.second)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
    func unpublishedTermsAndMissingOrIncompatibleSchedulesDoNotSell() async throws {
        try await withAvailability { f, client in
            try await f.check(client, f.shared, 0, "closed", query: morning.replacing("00:00:00Z", with: "00:30:00Z"))
            try await f.check(client, f.stay, 0, "closed", query: overnight.replacing("01:00:00Z", with: "01:01:00Z"))
            try await f.execute("DELETE FROM public.product_openings WHERE facility_id=\(f.first) AND opens_at='2100-01-02 00:00Z'")
            try await f.check(client, f.stay, 0, "closed", query: overnight.replacing("01-02", with: "01-03"))
            try await f.execute("DELETE FROM public.product_openings WHERE facility_id=\(f.first) AND product_id=\(f.shared)")
            try await f.check(client, f.shared, 0, "closed")
            try await f.execute("DELETE FROM public.product_sales_rules WHERE facility_id=\(f.first) AND product_id=\(f.shared)")
            try await f.check(client, f.shared, 0, "closed")
            try await f.check(client, f.shared, 4, at: f.second)
            let noTerms = UUID()
            try await f.execute("INSERT INTO public.products(facility_id,id,kind,name,published,currency,unit_price_minor) VALUES (\(f.first),\(noTerms),'day_tent','Synthetic',true,'JPY',0)")
            try await f.execute("UPDATE public.products SET published=false WHERE facility_id=\(f.first) AND id=\(f.day)")
            try await f.execute("UPDATE public.facilities SET time_zone='UTC' WHERE id=\(f.second)")
            for path in [f.path(f.day), f.path(noTerms), f.path(UUID()), f.path(f.stay, at: f.second)] {
                let response = try await client.execute(uri: path + "?" + morning, method: .get)
                #expect(response.status == .notFound)
                #expect(response.headers[.cacheControl] == "no-store")
                #expect(response.headers[.setCookie] == nil)
                #expect(String(decoding: response.body.readableBytesView, as: UTF8.self) == #"{"type":"about:blank","title":"Not Found","status":404}"#)
            }
        }
    }
}
