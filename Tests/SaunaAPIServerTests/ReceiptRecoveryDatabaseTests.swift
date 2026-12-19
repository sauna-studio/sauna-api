import Foundation
import PostgresNIO
@testable import SaunaAPIDatabase
import Testing

struct ReceiptRecoveryDatabaseTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGDATABASE"] == "sauna_employment_worker_test",
                   "Requires the restricted disposable PostgreSQL database"))
    func missingReferencesDoNotBlockRecoveryOnTheNextPage() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PGHOST"] == "127.0.0.1", env["PGPORT"] == "55433", env["PGUSER"] == "sauna_app" else {
            throw LocalDatabaseError.invalidConfiguration
        }
        let config = try LocalDatabaseConfiguration(environment: env)
        try await LocalDatabase.withClient(configuration: config, timeout: .seconds(30)) { client in
            let facility = UUID()
            let rows = try await client.query("""
                INSERT INTO public.facilities(id,name,time_zone)
                SELECT \(facility)::uuid,'Synthetic recovery','Asia/Tokyo'
                WHERE current_database()='sauna_employment_worker_test'
                    AND current_user='sauna_app' AND session_user=current_user
                    AND current_setting('sauna.disposable_integration',true)='on'
                    AND NOT has_table_privilege('public.checkout_event_receipts','DELETE')
                    AND NOT has_any_column_privilege('public.checkout_refund_history','SELECT')
                    AND NOT has_any_column_privilege('public.checkout_confirmation_history','SELECT')
                    AND NOT has_any_column_privilege('public.cart_quotes','UPDATE')
                    AND NOT has_any_column_privilege('public.reservation_holds','UPDATE')
                RETURNING id
                """).collect()
            guard rows.count == 1 else { throw LocalDatabaseError.invalidConfiguration }
            let target = try await Self.seed(client, facility: facility)
            let fixture = StripeRefundFixture([.body(.event("evt_missing", "checkout.session.completed"))],
                                              target: target)
            let locate: CheckoutReceiptRecovery.Locate = { reference in
                guard reference.reservationID == target.order.reservationID else { return [] }
                return [.init(target: reference, eventID: "evt_missing")]
            }
            let page = URL(string: StripeSessionFixture.page)!
            let worker = try CheckoutReceiptRecovery(client: client, facilityID: facility, transport: fixture,
                                                      reservationPage: page, locate: locate)
            let first = try await worker.reconcile()
            let cursor = try #require(first.next)
            #expect(first.attempted == 32 && first.missingReference == 32 && first.failed == 0)
            #expect(await fixture.requests.isEmpty)
            let other = try CheckoutReceiptRecovery(client: client, facilityID: UUID(), transport: fixture,
                                                     reservationPage: page, locate: locate)
            await #expect(throws: InventoryError.invalidInput) { try await other.reconcile(after: cursor) }
            #expect(try await other.reconcile().attempted == 0)
            let second = try await worker.reconcile(after: cursor)
            #expect(second.next == nil && second.attempted == 1 && second.recovered == 1 && second.failed == 0)
            let again = try await worker.reconcile()
            #expect(again.attempted == 32 && again.missingReference == 32 && again.next == nil)
            let requests = await fixture.requests
            let valid = requests.count == 1 && requests.first?.method == .get && requests.first?.path == "/v1/events/evt_missing"
            #expect(valid)
            let receipts = try await client.query("""
                SELECT 1 FROM public.checkout_event_receipts WHERE facility_id=\(facility)
                    AND reservation_id=\(target.order.reservationID) AND event_id='evt_missing' AND recovered
                """).collect()
            #expect(receipts.count == 1)
        }
    }

    // No fixture-only grants or cleanup statements. The VM is discarded.
    private static func seed(_ client: PostgresClient, facility: UUID) async throws -> CheckoutRefundTarget {
        let rows = try await client.query("""
            WITH users AS (
                INSERT INTO public.users(id) SELECT gen_random_uuid() FROM generate_series(1,33)
                RETURNING id
            ), quotes AS (
                INSERT INTO public.cart_quotes
                SELECT \(facility)::uuid,gen_random_uuid(),id,'JPY',3200,'2019-12-31 23:59Z','2020-01-01 00:02Z' FROM users
                RETURNING facility_id,id,user_id
            ), holds AS (
                INSERT INTO public.inventory_holds(facility_id,id,user_id,quote_id,request_id,created_at,expires_at,state)
                SELECT facility_id,gen_random_uuid(),user_id,id,gen_random_uuid(),
                    '2020-01-01 00:00Z','2020-01-01 00:15Z','pending_payment' FROM quotes
                RETURNING facility_id,id,user_id
            ), bookings AS (
                INSERT INTO public.reservations(facility_id,id,user_id,status,currency,total_minor,created_at)
                SELECT facility_id,gen_random_uuid(),user_id,'pending_payment','JPY',3200,'2020-01-01 00:00Z' FROM holds
                RETURNING facility_id,id,user_id
            ), links AS (
                INSERT INTO public.reservation_holds(facility_id,reservation_id,user_id,hold_id,reservation_status)
                SELECT b.facility_id,b.id,b.user_id,h.id,'pending_payment' FROM bookings b JOIN holds h USING (facility_id,user_id)
                RETURNING facility_id,reservation_id,user_id
            )
            INSERT INTO public.checkout_attempts(facility_id,reservation_id,user_id,reservation_status,create_key,refund_key,
                                                currency,total_minor,created_at,expires_at)
            SELECT facility_id,reservation_id,user_id,'pending_payment',gen_random_uuid(),gen_random_uuid(),
                   'JPY',3200,'2020-01-01 00:00:00.123456Z','2020-01-01 00:15Z' FROM links
            RETURNING reservation_id
            """).collect()
        guard rows.count == 33 else { throw LocalDatabaseError.unavailable }
        let targets = try await client.query("""
            WITH paid AS (
                UPDATE public.checkout_attempts SET state='paid_on_time', session_id='cs_test_'||reservation_id,
                    payment_id='pi_'||reservation_id, paid_at='2020-01-01 00:00:00.000001Z'
                WHERE facility_id=\(facility)
                RETURNING reservation_id,create_key,session_id,payment_id,expires_at
            )
            SELECT * FROM paid ORDER BY reservation_id DESC LIMIT 1
            """).collect()
        guard let last = targets.first else { throw LocalDatabaseError.unavailable }
        let (id, key, session, payment, deadline) = try last.decode((UUID, UUID, String, String, Date).self)
        let order = CheckoutOrder(facilityID: facility, reservationID: id, currency: "JPY",
                                  totalMinor: 3200, expiresAt: deadline, createKey: key)
        return .init(order: order, sessionID: session, paymentID: payment, key: UUID())
    }
}
