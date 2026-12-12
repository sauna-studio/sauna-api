import Foundation
import PostgresNIO
import Testing
@testable import SaunaAPIDatabase

@Suite(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
struct BookingPriceStoreTests {
    @Test func quotesUseCurrentPublishedTermsAndDatabaseTimeWithinOneFacility() async throws {
        let config = try LocalDatabaseConfiguration(environment: ProcessInfo.processInfo.environment)
        try await LocalDatabase.withClient(configuration: config, timeout: .seconds(30)) { pool in
            let first = UUID(), second = UUID(), product = UUID()
            let service = ProductCatalogService(client: pool)
            let opening = Date(timeIntervalSince1970: 4_102_444_800)
            let interval = try InventoryInterval(startsAt: opening, endsAt: opening.addingTimeInterval(7200))
            let request = BookingRequest(interval: interval, people: 2, tents: 0)
            func schedule(_ facility: UUID) throws -> BookingSchedule {
                try BookingSchedule(facilityID: facility, productID: product, rule: .sharedSauna(slotMinutes: 60),
                                    hours: [interval], quoteLifetimeSeconds: 600)
            }
            func databaseTime() async throws -> Date {
                let rows = try await pool.query("SELECT clock_timestamp()")
                for try await time in rows.decode(Date.self) { return time }
                throw LocalDatabaseError.unavailable
            }
            func expectUnavailable(_ schedule: BookingSchedule) async {
                do {
                    _ = try await service.quote(schedule: schedule, request: request)
                    Issue.record("A missing or ineligible offering must not receive a quote")
                } catch { #expect(error as? FacilityStoreError == .notAvailable) }
            }
            func cleanup() async throws {
                _ = try await pool.query("DELETE FROM public.product_offerings WHERE facility_id IN (\(first),\(second)) AND product_id=\(product)").collect()
                _ = try await pool.query("DELETE FROM public.products WHERE facility_id IN (\(first),\(second)) AND id=\(product)").collect()
                _ = try await pool.query("DELETE FROM public.facilities WHERE id IN (\(first),\(second))").collect()
            }

            let primary = try schedule(first), other = try schedule(second)
            let wrongKind = try BookingSchedule(facilityID: first, productID: product, rule: .privateSauna(slotMinutes: 60),
                                                hours: [interval], quoteLifetimeSeconds: 600)
            _ = try await pool.query("""
                INSERT INTO public.facilities(id,name,time_zone)
                VALUES (\(first),'Synthetic A','Asia/Tokyo'),(\(second),'Synthetic B','Asia/Tokyo')
                """).collect()
            do {
                _ = try await pool.query("""
                    INSERT INTO public.products(facility_id,id,kind,name,published,currency,unit_price_minor)
                    VALUES (\(first),\(product),'shared_sauna','Synthetic A',true,'JPY',9007199254740993),
                           (\(second),\(product),'shared_sauna','Synthetic B',true,'USD',125)
                    """).collect()
                _ = try await pool.query("""
                    INSERT INTO public.product_offerings(facility_id,product_id,kind,capacity,
                        minimum_duration_minutes,maximum_duration_minutes,minimum_nights,maximum_nights)
                    VALUES (\(first),\(product),'shared_sauna',2,60,120,0,0),
                           (\(second),\(product),'shared_sauna',2,60,120,0,0)
                    """).collect()

                let before = try await databaseTime()
                let quote = try await service.quote(schedule: primary, request: request)
                let after = try await databaseTime()
                #expect(quote.facilityID == first && quote.productID == product)
                #expect(quote.issuedAt >= before && quote.issuedAt <= after)
                #expect(quote.expiresAt == quote.issuedAt.addingTimeInterval(600))
                #expect(quote.currency == "JPY")
                #expect(quote.units == 4)
                #expect(quote.unitPriceMinor == 9_007_199_254_740_993)
                #expect(quote.totalMinor == 36_028_797_018_963_972)
                let alternate = try await service.quote(schedule: other, request: request)
                #expect(alternate.facilityID == second && alternate.productID == product)
                #expect(alternate.currency == "USD" && alternate.totalMinor == 500)
                await expectUnavailable(wrongKind)

                _ = try await pool.query("UPDATE public.products SET unit_price_minor=300 WHERE facility_id=\(first) AND id=\(product)").collect()
                let updated = try await service.quote(schedule: primary, request: request)
                #expect(updated.totalMinor == 1200)
                _ = try await pool.query("UPDATE public.product_offerings SET capacity=1 WHERE facility_id=\(first) AND product_id=\(product)").collect()
                await #expect(throws: FacilityStoreError.invalidInput) {
                    try await service.quote(schedule: primary, request: request)
                }
                _ = try await pool.query("UPDATE public.products SET published=false WHERE facility_id=\(first) AND id=\(product)").collect()
                await expectUnavailable(primary)
                _ = try await pool.query("UPDATE public.products SET published=true WHERE facility_id=\(first) AND id=\(product)").collect()
                _ = try await pool.query("UPDATE public.facilities SET time_zone='UTC' WHERE id=\(first)").collect()
                await expectUnavailable(primary)
                _ = try await pool.query("UPDATE public.facilities SET time_zone='Asia/Tokyo' WHERE id=\(first)").collect()
                _ = try await pool.query("DELETE FROM public.product_offerings WHERE facility_id=\(first) AND product_id=\(product)").collect()
                await expectUnavailable(primary)
                let remaining = try await service.quote(schedule: other, request: request)
                #expect(remaining.currency == "USD")
                #expect(remaining.totalMinor == 500)
            } catch {
                try await cleanup()
                throw error
            }
            try await cleanup()
        }
    }
}
