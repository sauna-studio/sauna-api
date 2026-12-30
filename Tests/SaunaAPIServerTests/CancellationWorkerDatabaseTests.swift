import Foundation
import Logging
import PostgresNIO
@testable import SaunaAPIDatabase
@testable import SaunaAPIIdentity
import Testing

@Suite(.enabled(if: ProcessInfo.processInfo.environment["SAUNA_CANCELLATION_TEST_RUN"] != nil,
                "Requires the disposable cancellation database"))
struct CancellationWorkerDatabaseTests {
    private func client(user: String, password: String) -> PostgresClient {
        var config = PostgresClient.Configuration(host: "127.0.0.1", port: 55433, username: user, password: password,
            database: "sauna_cancellation_worker_test", tls: .disable)
        config.options.connectTimeout = .seconds(2)
        config.options.maximumConnections = 1
        let logger = Logger(label: "CancellationFixture") { _ in SwiftLogNoOpLogHandler() }
        return PostgresClient(configuration: config, backgroundLogger: logger)
    }

    @Test func onlyTheCustomerMaySubmitAndRecoverAReceipt() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let customerPath = env["SAUNA_CANCELLATION_TEST_CUSTOMER_FILE"],
              let workerPath = env["SAUNA_CANCELLATION_TEST_WORKER_FILE"],
              let dispatchPath = env["SAUNA_CANCELLATION_TEST_DISPATCH_FILE"],
              let releasePath = env["SAUNA_CANCELLATION_TEST_RELEASE_FILE"],
              let deliveryPath = env["SAUNA_CANCELLATION_TEST_DELIVERY_FILE"],
              let sessionPath = env["SAUNA_CANCELLATION_TEST_SESSIONS_FILE"],
              env["PGPASSWORD_FILE"] == nil, env["SAUNA_CONFIRMATION_TEST_RUN"] == nil,
              URL(fileURLWithPath: customerPath).deletingLastPathComponent() ==
                URL(fileURLWithPath: workerPath).deletingLastPathComponent(),
              URL(fileURLWithPath: customerPath).deletingLastPathComponent() ==
                URL(fileURLWithPath: dispatchPath).deletingLastPathComponent(),
              URL(fileURLWithPath: customerPath).deletingLastPathComponent() ==
                URL(fileURLWithPath: releasePath).deletingLastPathComponent(),
              URL(fileURLWithPath: customerPath).deletingLastPathComponent() ==
                URL(fileURLWithPath: deliveryPath).deletingLastPathComponent(),
              URL(fileURLWithPath: customerPath).deletingLastPathComponent() ==
                URL(fileURLWithPath: sessionPath).deletingLastPathComponent(),
              let run = env["SAUNA_CANCELLATION_TEST_RUN"], UUID(uuidString: run)?.uuidString.lowercased() == run else {
            throw LocalDatabaseError.invalidConfiguration
        }
        do {
            let customer = try WorkerDatabaseFile.customer.password(customerPath)
            let worker = try WorkerDatabaseFile.cancellation.password(workerPath)
            let dispatcher = try WorkerDatabaseFile.dispatch.password(dispatchPath)
            let releaser = try WorkerDatabaseFile.release.password(releasePath)
            let delivery = try WorkerDatabaseFile.delivery.password(deliveryPath)
            let sessions = try WorkerDatabaseFile.customerSessions(sessionPath)
            guard Set([customer, worker, dispatcher, releaser, delivery]).count == 5 else {
                throw LocalDatabaseError.invalidConfiguration
            }
            let app = client(user: "sauna_app", password: customer)
            let writer = client(user: "sauna_cancel_east", password: worker)
            let peer = client(user: "sauna_cancel_east", password: worker)
            let sender = client(user: "sauna_dispatch_east", password: dispatcher)
            let observer = client(user: "sauna_dispatch_east", password: dispatcher)
            let release = client(user: "sauna_release_east", password: releaser)
            let concurrent = client(user: "sauna_release_east", password: releaser)
            let receiver = client(user: "sauna_delivery_test", password: delivery)
            try await withThrowingTaskGroup(of: Bool.self) { group in
                for client in [app, writer, peer, sender, observer, release, concurrent, receiver] {
                    group.addTask { await client.run(); return false }
                }
                group.addTask {
                    let scenarios = CancellationScenarios(app: app, writer: writer, peer: peer,
                        sender: sender, observer: observer, release: release, concurrent: concurrent,
                        receiver: receiver, run: run, sessions: Array(sessions.prefix(30)),
                        staffSessions: Array(sessions.dropFirst(30)))
                    try await scenarios.verifyHistoryExecutable(customerFile: customerPath, historyFile: workerPath)
                    try await scenarios.verifyCancellationExecutable(customerFile: customerPath, historyFile: workerPath)
                    try await scenarios.verify()
                    try await scenarios.verifyReleaseExecutable(customerFile: customerPath, historyFile: workerPath, releaseFile: releasePath)
                    return true
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(60))
                    throw LocalDatabaseError.unavailable
                }
                defer { group.cancelAll() }
                guard try await group.next() == true else { throw LocalDatabaseError.unavailable }
            }
            try Task.checkCancellation()
            try FileHandle.standardOutput.write(contentsOf: Data("cancellation-worker-verified \(run)\n".utf8))
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw LocalDatabaseError.unavailable
        }
    }
}

private struct InterceptPreview: CustomerCancellationPreviewing {
    let check: @Sendable (CustomerCancellationPreviewRequest) async throws -> CustomerCancellationPreview?

    func preview(_ request: CustomerCancellationPreviewRequest) async throws -> CustomerCancellationPreview? {
        try await check(request)
    }
}

private struct InterceptCancellation: CustomerCancellationProcessing {
    let dispatch: @Sendable (CustomerCancellationRequest) async throws -> CustomerCancellationReceipt?

    func process(_ request: CustomerCancellationRequest) async throws -> CustomerCancellationReceipt? {
        try await dispatch(request)
    }
}

struct CancellationScenarios: Sendable {
    let app, writer, peer, sender, observer: PostgresClient
    let release, concurrent: PostgresClient
    let receiver: PostgresClient
    let run: String
    let sessions, staffSessions: [AuthSessionToken]
    let east = UUID(uuidString: "02000000-0000-4000-8000-000000000001")!
    let west = UUID(uuidString: "02000000-0000-4000-8000-000000000002")!
    let full = CancellationSnapshot.Estimate.calculated(currency: "JPY", feeMinor: 0, refundMinor: 1000)
    private let kept = CancellationSnapshot.Estimate.calculated(currency: "JPY", feeMinor: 1000, refundMinor: 0)

    func id(_ kind: Int, _ index: Int) -> UUID {
        UUID(uuidString: "0200000\(kind)-0000-4000-8000-" + ("000000000000" + String(index)).suffix(12))!
    }

    func token(_ customer: Int) throws -> AuthSessionToken {
        guard (1...sessions.count).contains(customer) else { throw LocalDatabaseError.invalidConfiguration }
        return sessions[customer - 1]
    }

    func submit(_ number: Int, _ action: CustomerCancellationAction, customer: Int? = nil,
                        request: Int? = nil, site: UUID? = nil, using client: PostgresClient? = nil) async throws
        -> CustomerCancellationReceipt? {
        let session = try token(customer ?? number)
        let service = FacilityService(client: app, token: session, relyingParty: .customer)
        return try await service.customerCancellation(facilityID: site ?? east, reservationID: id(1, number),
            requestID: id(3, request ?? number), csrfToken: session.csrfToken, action: action,
            using: CustomerCancellationStore(client: client ?? writer, facilityID: east))
    }

    func backend(_ connection: PostgresConnection, user: String = "sauna_cancel_east") async throws -> Int32 {
        let rows = try await CheckoutTransaction.query("""
            SELECT pg_backend_pid() WHERE current_database()='sauna_cancellation_worker_test'
              AND current_user=session_user AND current_user::text=\(user)
              AND current_setting('sauna.disposable_cancellation',true)='on'
              AND current_setting('sauna.cancellation_run',true)=\(run)
              AND current_setting('server_version_num')::integer/10000=18
              AND current_setting('transaction_isolation')='read committed'
              AND inet_client_addr() IS NOT NULL AND inet_server_port()=5432
              AND has_schema_privilege('customer_cancellation','USAGE')=(current_user='sauna_cancel_east')
              AND has_schema_privilege('cancellation_refund','USAGE')=(current_user='sauna_dispatch_east')
              AND has_schema_privilege('cancellation_release','USAGE')=(current_user='sauna_release_east')
              AND NOT has_schema_privilege('checkout_confirmation','USAGE')
              AND NOT EXISTS (SELECT FROM pg_class WHERE relnamespace='public'::regnamespace
                  AND relkind IN ('r','p','v','m','f') AND (
                    has_table_privilege(oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
                    OR (has_any_column_privilege(oid,'SELECT,INSERT,UPDATE,REFERENCES') AND NOT (
                        (current_user='sauna_app' AND relname IN ('reservations','auth_sessions','passkey_credentials',
                            'facilities','facility_memberships'))
                        OR (current_user='sauna_delivery_test' AND relname IN ('facilities','reservation_holds',
                            'inventory_holds','cart_quotes','reservations','checkout_attempts','checkout_event_receipts',
                            'checkout_completion_observations','checkout_refund_evidence'))))))
            """, on: connection)
        guard rows.count == 1 else { throw LocalDatabaseError.invalidConfiguration }
        return try rows[0].decode(Int32.self)
    }

    func denied(_ sql: PostgresQuery, on connection: PostgresConnection) async throws {
        do {
            _ = try await CheckoutTransaction.query(sql, on: connection)
        } catch let error as PSQLError where error.serverInfo?[.sqlState] == "42501" {
            return
        }
        throw LocalDatabaseError.unavailable
    }

    private func verifyAccess() async throws {
        try await app.withConnection { connection in
            _ = try await backend(connection, user: "sauna_app")
            try await denied("SET ROLE sauna_cancel_east", on: connection)
            try await denied("SELECT request_id FROM public.reservation_cancellations", on: connection)
            try await denied(InventoryQueries.previewCancellation(facilityID: east, reservationID: id(1, 1),
                userID: id(2, 1), tokenHash: Data()), on: connection)
            try await denied(InventoryQueries.cancellationOutcome(facilityID: east, reservationID: id(1, 1),
                requestID: id(3, 1), userID: id(2, 1), tokenHash: Data()), on: connection)
        }
        for client in [writer, peer] {
            try await client.withConnection { connection in
                _ = try await backend(connection)
                try await denied("SET ROLE sauna_app", on: connection)
                try await denied("SET ROLE sauna_cancellation_owner", on: connection)
                try await denied("SELECT token_hash FROM public.auth_sessions LIMIT 1", on: connection)
                try await denied("SELECT * FROM customer_cancellation.offer(NULL,NULL,NULL,NULL)", on: connection)
                try await denied(InventoryQueries.previewCancellation(facilityID: west, reservationID: id(1, 18),
                    userID: id(2, 18), tokenHash: token(18).digest), on: connection)
                try await denied(InventoryQueries.acceptCancellation(facilityID: west, reservationID: id(1, 18),
                    requestID: id(3, 18), userID: id(2, 18), tokenHash: token(18).digest,
                    currency: "JPY", feeMinor: 0, refundMinor: 1000), on: connection)
            }
        }
    }

    private func verifyDispatchAccess() async throws {
        for client in [app, writer, peer] {
            try await client.withConnection { connection in
                try await denied("SET ROLE sauna_dispatch_east", on: connection)
                try await denied(InventoryQueries.prepareCancellationRefund(facilityID: east,
                    reservationID: id(1, 1), requestID: id(3, 1)), on: connection)
                try await denied(InventoryQueries.pendingRefunds(facilityID: east, afterReservation: nil, pageSize: 1), on: connection)
                try await denied(InventoryQueries.dueRefundChecks(facilityID: east, afterReservation: nil, pageSize: 1), on: connection)
            }
        }
        for client in [sender, observer] {
            try await client.withConnection { connection in
                _ = try await backend(connection, user: "sauna_dispatch_east")
                try await denied("SET ROLE sauna_dispatch_owner", on: connection)
                try await denied("SET ROLE sauna_cancel_east", on: connection)
                try await denied("SET ROLE sauna_release_owner", on: connection)
                try await denied("SELECT token_hash FROM public.auth_sessions LIMIT 1", on: connection)
                try await denied("SELECT session_id FROM public.cancellation_refund_targets LIMIT 1", on: connection)
                try await denied("UPDATE public.inventory_claims SET released_at=clock_timestamp() WHERE false", on: connection)
                try await denied("SELECT cancellation_refund.require_facility(\(east))", on: connection)
                try await denied(InventoryQueries.prepareCancellationRefund(facilityID: west,
                    reservationID: id(1, 18), requestID: id(3, 18)), on: connection)
                try await denied(InventoryQueries.pendingRefunds(facilityID: west, afterReservation: nil, pageSize: 1), on: connection)
                try await denied(InventoryQueries.dueRefundChecks(facilityID: west, afterReservation: nil, pageSize: 1), on: connection)
            }
        }
    }

    private func preview(_ number: Int, customer: Int? = nil, site: UUID? = nil,
                         csrf: String? = nil, party: LocalPasskeyRelyingParty = .customer,
                         via authority: (any CustomerCancellationPreviewing)? = nil) async throws
        -> CustomerCancellationPreview? {
        let session = try token(customer ?? number)
        return try await FacilityService(client: app, token: session, relyingParty: party)
            .customerCancellationPreview(facilityID: site ?? east, reservationID: id(1, number),
                csrfToken: csrf ?? session.csrfToken,
                using: authority ?? CustomerCancellationStore(client: writer, facilityID: east))
    }

    private func verifyPreviews() async throws {
        let unexpected = InterceptPreview { _ in throw LocalDatabaseError.unavailable }
        for number in [9, 10] {
            do {
                _ = try await preview(number, via: unexpected)
                throw LocalDatabaseError.unavailable
            } catch AuthenticationError.rejected {}
        }
        do {
            _ = try await preview(1, csrf: token(2).csrfToken, via: unexpected)
            throw LocalDatabaseError.unavailable
        } catch AuthenticationError.rejected {}
        do {
            _ = try await preview(1, party: .staff, via: unexpected)
            throw LocalDatabaseError.unavailable
        } catch AuthenticationError.rejected {}
        do {
            _ = try await preview(1, customer: 2, via: unexpected)
            throw LocalDatabaseError.unavailable
        } catch InventoryError.notAvailable {}
        do {
            _ = try await preview(1, site: west, via: unexpected)
            throw LocalDatabaseError.unavailable
        } catch InventoryError.notAvailable {}
        do {
            _ = try await preview(18, site: west)
            throw LocalDatabaseError.unavailable
        } catch InventoryError.invalidInput {}
        let intercept = InterceptPreview { request in
            guard String(describing: request) == "CustomerCancellationPreviewRequest(<redacted>)",
                  String(reflecting: request) == "CustomerCancellationPreviewRequest(<redacted>)" else {
                throw LocalDatabaseError.unavailable
            }
            // The only application connection must be free before the protected read.
            return try await app.withConnection { connection in
                _ = try await backend(connection, user: "sauna_app")
                return try await CustomerCancellationStore(client: peer, facilityID: east).preview(request)
            }
        }
        guard let offer = try await preview(1, via: intercept), offer.amount == full,
              offer.rule == .atLeast24HoursBefore, offer.firstUseMicroseconds > 0,
              try await preview(1)?.firstUseMicroseconds == offer.firstUseMicroseconds,
              try await submit(1, .outcome) == nil,
              let old = try await preview(5), old.amount == full, old.rule == .beforeStart,
              let late = try await preview(6), late.amount == kept, late.rule == .atLeast24HoursBefore,
              old.firstUseMicroseconds == late.firstUseMicroseconds else { throw LocalDatabaseError.unavailable }
        for number in [3, 4, 7, 8, 25, 27] {
            guard try await preview(number) == nil else { throw LocalDatabaseError.unavailable }
        }
    }

    private func verifyReceipts() async throws {
        let changed = CancellationSnapshot.Estimate.calculated(currency: "USD", feeMinor: 0, refundMinor: 1000)
        guard try await submit(1, .outcome) == nil, try await submit(1, .accept(kept)) == nil,
              try await submit(1, .accept(changed)) == nil, try await submit(1, .outcome) == nil,
              let first = try await submit(1, .accept(full)), first.amount == full,
              try await preview(1) == nil,
              first.acceptedMicroseconds > 0, try await submit(1, .outcome, using: peer) == first,
              try await submit(1, .accept(full)) == first, try await submit(1, .accept(kept)) == nil,
              try await submit(1, .accept(changed)) == nil, try await submit(1, .outcome, request: 101) == nil,
              try await submit(1, .accept(full), request: 101) == nil,
              try await submit(1, .outcome) == first else { throw LocalDatabaseError.unavailable }
        do {
            _ = try await submit(1, .outcome, customer: 2)
            throw LocalDatabaseError.unavailable
        } catch InventoryError.notAvailable {}
        do {
            _ = try await submit(18, .accept(full), site: west)
            throw LocalDatabaseError.unavailable
        } catch InventoryError.invalidInput {}
        for number in [3, 4, 7, 8] {
            guard try await submit(number, .accept(full)) == nil, try await submit(number, .accept(kept)) == nil,
                  try await submit(number, .outcome) == nil else { throw LocalDatabaseError.unavailable }
        }
        guard try await submit(5, .accept(full))?.amount == full,
              try await submit(6, .accept(full)) == nil,
              let receipt = try await submit(6, .accept(kept)), receipt.amount == kept,
              try await preview(6) == nil,
              try await submit(6, .outcome) == receipt else { throw LocalDatabaseError.unavailable }
        for number in [9, 10] {
            for action in [CustomerCancellationAction.accept(full), .outcome] {
                do {
                    _ = try await submit(number, action)
                    throw LocalDatabaseError.unavailable
                } catch AuthenticationError.rejected {}
            }
        }
        async let left = submit(11, .accept(full))
        async let right = submit(11, .accept(full), using: peer)
        let (a, b) = try await (left, right)
        guard a != nil, a == b, try await submit(11, .outcome) == a else { throw LocalDatabaseError.unavailable }
    }

    private func counts() async throws -> (writes: Int64, reads: Int64) {
        for client in [writer, peer] {
            try await client.withConnection { connection in
                _ = try await CheckoutTransaction.query("SELECT pg_stat_force_next_flush()", on: connection)
            }
        }
        return try await peer.withConnection { connection in
            let rows = try await CheckoutTransaction.query("""
                SELECT coalesce(sum(calls) FILTER (WHERE funcname='accept'),0)::bigint,
                       coalesce(sum(calls) FILTER (WHERE funcname='outcome'),0)::bigint
                FROM pg_stat_user_functions WHERE schemaname='customer_cancellation'
                """, on: connection)
            guard rows.count == 1 else { throw LocalDatabaseError.unavailable }
            return try rows[0].decode((Int64, Int64).self)
        }
    }

    func awaitDisconnect(_ pid: Int32) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < end {
            let closed = try await peer.withConnection { connection in
                try await CheckoutTransaction.query("""
                    SELECT 1 WHERE NOT EXISTS (SELECT FROM pg_stat_activity WHERE pid=\(pid))
                    """, on: connection).count == 1
            }
            if closed { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw LocalDatabaseError.unavailable
    }

    private func verifyLoss(_ number: Int, at point: ConfirmationReplyLoss.Point) async throws {
        let before = try await counts()
        let loss = ConfirmationReplyLoss(point)
        let (original, closed) = try await writer.withConnection { connection in
            let pid = try await backend(connection)
            try await loss.arm(on: connection)
            return (pid, connection.closeFuture)
        }
        let receipt: CustomerCancellationReceipt?
        switch point {
        case .apply:
            do {
                _ = try await submit(number, .accept(full))
                throw LocalDatabaseError.unavailable
            } catch InventoryError.unavailable {
                receipt = nil
            }
        case .commit:
            receipt = try await submit(number, .accept(full))
            guard receipt?.amount == full else { throw LocalDatabaseError.unavailable }
        }
        guard loss.didDrop, point != .commit || loss.delayedAfterDisconnect else {
            throw LocalDatabaseError.unavailable
        }
        try await closed.get()
        try await awaitDisconnect(original)
        // Check the function counters before our own reads. Neither the
        // final row nor the unique key would detect an automatic second write.
        let after = try await counts()
        let current = try await writer.withConnection { try await backend($0) }
        guard current != original, after.writes - before.writes == 1,
              after.reads - before.reads == (point == .commit ? 1 : 0),
              try await submit(number, .outcome, using: peer) == receipt,
              try await submit(number, .outcome) == receipt else { throw LocalDatabaseError.unavailable }
    }

    private func revokeDuringAuthorization(_ number: Int, credential: Bool) async throws {
        if credential {
            guard try await submit(number, .accept(full))?.amount == full else { throw LocalDatabaseError.unavailable }
        }
        let session = try token(number)
        let service = FacilityService(client: app, token: session, relyingParty: .customer)
        let intercept = InterceptCancellation { request in
            let blocked = try await writer.withConnection { try await backend($0) }
            let store = CustomerCancellationStore(client: writer, facilityID: east)
            // The service has released the only application connection.
            // Keep the revocation uncommitted until the authority waits for it.
            return try await app.withConnection { connection in
                _ = try await CheckoutTransaction.query("BEGIN", on: connection)
                do {
                    let change: PostgresQuery = credential
                        ? "UPDATE public.passkey_credentials SET revoked_at=clock_timestamp() WHERE user_id=\(id(2, number)) RETURNING 1"
                        : try "UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE token_hash=\(session.digest) RETURNING 1"
                    guard try await CheckoutTransaction.query(change, on: connection).count == 1 else {
                        throw LocalDatabaseError.unavailable
                    }
                    async let result = store.process(request)
                    let end = ContinuousClock.now.advanced(by: .seconds(3))
                    while try await CheckoutTransaction.query("""
                        SELECT 1 WHERE pg_backend_pid()=ANY(pg_blocking_pids(\(blocked)))
                        """, on: connection).isEmpty {
                        guard ContinuousClock.now < end else { throw LocalDatabaseError.unavailable }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    _ = try await CheckoutTransaction.query("COMMIT", on: connection)
                    return try await result
                } catch {
                    _ = try? await connection.close()
                    throw error
                }
            }
        }
        let receipt = try await service.customerCancellation(facilityID: east, reservationID: id(1, number),
            requestID: id(3, number), csrfToken: session.csrfToken, action: credential ? .outcome : .accept(full),
            using: intercept)
        guard receipt == nil else { throw LocalDatabaseError.unavailable }
        do {
            _ = try await submit(number, .outcome)
            throw LocalDatabaseError.unavailable
        } catch AuthenticationError.rejected {}
    }

    func verify() async throws {
        try await verifyAccess()
        try await verifyDispatchAccess()
        try await verifyReleaseAccess()
        try await verifyPreviews()
        try await verifyReservationHistory()
        try await verifyReceipts()
        try await verifyLoss(12, at: .commit)
        try await verifyLoss(13, at: .apply)
        try await revokeDuringAuthorization(14, credential: false)
        try await revokeDuringAuthorization(15, credential: true)
        try await verifyDispatch()
        try await verifyReleases()
        try await verifyRedelivery()
        try await verifyCancellationHTTP()
        try await verifyFacilityCancellationHTTP()
        try await verifyCancelledReservationHistory()
    }
}
