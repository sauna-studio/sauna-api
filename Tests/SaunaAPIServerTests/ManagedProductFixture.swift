import Foundation
import HTTPTypes
import HummingbirdTesting
import Logging
import PostgresNIO
import SaunaAPIIdentity
import Testing

/// A change waits for the product before it writes, and for the others in the middle of its writes.
enum LockedRow { case product, salesRule, conditions }

/// Shared by the tests of staff operations.
extension CartFixture {
    func decode<Value: Decodable>(_ response: TestResponse, as type: Value.Type = Value.self) throws -> Value {
        let status = response.status.code
        try #require(status == 200, "Staff product HTTP status \(status)")
        #expect(response.headers[.cacheControl] == "no-store")
        let text = String(buffer: response.body)
        // Staff can read each other's changes but not who made them.
        #expect(!text.uppercased().contains(base.managerID.uuidString))
        return try JSONDecoder().decode(type, from: Data(text.utf8))
    }
    func numbers(_ query: PostgresQuery) async throws -> [Int64] {
        var found: [Int64] = []
        for try await value in try await base.pool.query(query).decode(Int64.self) { found.append(value) }
        return found
    }
    /// Starts each request only after the preceding one waits, so that they run in this order.
    /// Locks the product, because a price change does not lock the facility.
    func queueBehindProduct(_ requests: [@Sendable () async throws -> HTTPResponse.Status], row: LockedRow = .product,
                            beforeUnlock: @escaping @Sendable () async throws -> Void = {}) async throws -> [HTTPResponse.Status] {
        let logger = Logger(label: "ManagedProduct") { _ in SwiftLogNoOpLogHandler() }
        return try await withThrowingTaskGroup(of: (Int, HTTPResponse.Status).self) { group in
            try await base.pool.withTransaction(logger: logger) { blocker in
                var pid: Int32 = 0
                let statement: PostgresQuery = switch row {
                case .product: "SELECT pg_backend_pid() FROM public.products WHERE facility_id=\(facility) AND id=\(shared) FOR UPDATE"
                case .salesRule: "SELECT pg_backend_pid() FROM public.product_sales_rules WHERE facility_id=\(facility) AND product_id=\(shared) FOR UPDATE"
                case .conditions: "SELECT pg_backend_pid() FROM public.product_offerings WHERE facility_id=\(facility) AND product_id=\(shared) FOR UPDATE"
                }
                let locked = try await blocker.query(statement, logger: logger)
                for try await value in locked.decode(Int32.self) { pid = value }
                for (index, request) in requests.enumerated() {
                    group.addTask { (index, try await request()) }
                    var waiting: Int64 = 0
                    let deadline = ContinuousClock.now + .seconds(5)
                    repeat {
                        waiting = try await numbers("""
                            WITH RECURSIVE blocked(pid) AS (SELECT \(pid)::integer UNION
                                SELECT a.pid FROM pg_stat_activity a JOIN blocked b ON b.pid=ANY(pg_blocking_pids(a.pid)) WHERE a.wait_event_type='Lock')
                            SELECT count(*)-1 FROM blocked
                            """).first ?? 0
                        try await Task.sleep(for: .milliseconds(20))
                    } while waiting < index + 1 && ContinuousClock.now < deadline
                    try #require(waiting == index + 1)
                }
                try await beforeUnlock()
            }
            var results = [HTTPResponse.Status?](repeating: nil, count: requests.count)
            for try await (index, status) in group { results[index] = status }
            return results.compactMap { $0 }
        }
    }
    func hold(_ client: any TestClientProtocol, quote: QuoteResponse) async throws -> HTTPResponse.Status {
        var headers = headers
        headers[HTTPField.Name("Idempotency-Key")!] = UUID().uuidString
        return try await client.execute(uri: "/facilities/\(facility)/inventory-holds", method: .post, headers: headers,
                                        body: .init(string: #"{"quoteID":"\#(quote.quoteID)"}"#)).status
    }
}
