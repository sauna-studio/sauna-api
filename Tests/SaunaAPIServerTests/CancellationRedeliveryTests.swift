import Foundation
import HTTPTypes
import HummingbirdTesting
import PostgresNIO
@testable import SaunaAPIDatabase
@testable import SaunaAPIIdentity

private struct Settlement: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let acceptance: CustomerCancellationReceipt
    let key: UUID?
    let refundID: String?
    let resolved: Int64?
    let stopped: Bool
    let release: CancellationReleaseReceipt?
    var description: String { "Settlement(<redacted>)" }
    var debugDescription: String { description }
}

extension CancellationScenarios {
    private func verifyDeliveryAccess() async throws {
        try await receiver.withConnection { connection in
            _ = try await backend(connection, user: "sauna_delivery_test")
            try await denied("SET ROLE sauna_app", on: connection)
            try await denied("SET ROLE sauna_cancel_east", on: connection)
            try await denied("SET ROLE sauna_dispatch_east", on: connection)
            try await denied("SET ROLE sauna_release_east", on: connection)
            try await denied("SELECT token_hash FROM public.auth_sessions LIMIT 1", on: connection)
            try await denied("SELECT refund_id FROM public.cancellation_refund_results LIMIT 1", on: connection)
            try await denied("UPDATE public.checkout_event_receipts SET recovered=true WHERE false", on: connection)
            try await denied("UPDATE public.checkout_attempts SET state='expired' WHERE false", on: connection)
            try await denied("UPDATE public.inventory_claims SET released_at=clock_timestamp() WHERE false", on: connection)
            try await denied(InventoryQueries.prepareCancellationRefund(facilityID: east,
                reservationID: id(1, 17), requestID: id(3, 17)), on: connection)
            try await denied(InventoryQueries.completeAfterRefund(facilityID: east,
                reservationID: id(1, 17), requestID: id(3, 17)), on: connection)
        }
    }

    private func checkReceipts(_ number: Int, failedReceived: Bool, corrected: Bool = false) async throws {
        let site = number == 18 ? west : east
        let accepted = "evt_accepted_\(number)"
        let failed = "evt_stale_\(number)"
        let additional = "evt_amount_\(number)"
        let session = "cs_test_accepted_\(number)"
        let payment = "pi_accepted_\(number)"
        try await receiver.withConnection { connection in
            let rows = try await CheckoutTransaction.query("""
                SELECT count(*),count(*) FILTER (
                    WHERE event_id=\(accepted) AND event_type='checkout.session.completed' AND paid
                      AND payment_id=\(payment) AND session_id=\(session) AND NOT recovered),
                    count(*) FILTER (
                    WHERE event_id=\(failed) AND event_type='checkout.session.async_payment_failed' AND NOT paid
                      AND payment_id IS NULL AND session_id=\(session) AND NOT recovered),
                    count(*) FILTER (
                    WHERE event_id=\(additional) AND event_type='checkout.session.completed' AND paid
                      AND payment_id=\(payment) AND session_id=\(session) AND NOT recovered)
                FROM public.checkout_event_receipts
                WHERE facility_id=\(site) AND reservation_id=\(id(1, number))
                """, on: connection)
            guard rows.count == 1 else { throw LocalDatabaseError.unavailable }
            let result = try rows[0].decode((Int64, Int64, Int64, Int64).self)
            let failures: Int64 = failedReceived ? 1 : 0
            let extra: Int64 = corrected ? 1 : 0
            guard result == (1 + failures + extra, 1, failures, extra) else { throw LocalDatabaseError.unavailable }
        }
    }

    private func deliverAgain(_ number: Int, using http: any TestClientProtocol) async throws {
        let sessionID = "cs_test_accepted_\(number)"
        let paymentID = "pi_accepted_\(number)"
        let initial = CheckoutEventFixture(eventID: "evt_accepted_\(number)", sessionID: sessionID,
                                           paymentID: paymentID, amount: "1000")
        let original = Data(initial.json.utf8)
        let failure = CheckoutEventFixture(eventID: "evt_stale_\(number)", sessionID: sessionID,
            kind: "checkout.session.async_payment_failed", paid: false, paymentID: nil, amount: "1000")
        let older = Data(failure.json.utf8)
        try await checkReceipts(number, failedReceived: false)
        try await deliver(http, original, expecting: .noContent)
        try await deliver(http, older, expecting: .badRequest, at: 1_700_000_100 - 301)
        try await checkReceipts(number, failedReceived: false)
        try await deliver(http, older, expecting: .noContent)
        try await checkReceipts(number, failedReceived: true)
        try await deliver(http, older, expecting: .noContent, at: 1_700_000_101)
        try await deliver(http, original, expecting: .noContent, at: 1_700_000_102)
        try await checkReceipts(number, failedReceived: true)
        for changed in [
            CheckoutEventFixture(eventID: "evt_amount_\(number)", sessionID: sessionID,
                                 paymentID: paymentID, amount: "1001"),
            CheckoutEventFixture(eventID: "evt_payment_\(number)", sessionID: sessionID,
                                 paymentID: "pi_other", amount: "1000"),
            CheckoutEventFixture(eventID: "evt_accepted_18", sessionID: sessionID, paymentID: paymentID, amount: "1000"),
        ] {
            try await deliver(http, Data(changed.json.utf8), expecting: .serviceUnavailable)
        }
        try await checkReceipts(number, failedReceived: true)
        try await checkReceipts(18, failedReceived: false)
        let corrected = CheckoutEventFixture(eventID: "evt_amount_\(number)", sessionID: sessionID,
                                             paymentID: paymentID, amount: "1000")
        try await deliver(http, Data(corrected.json.utf8), expecting: .noContent)
        try await checkReceipts(number, failedReceived: true, corrected: true)
    }
}

extension CancellationScenarios {
    private func redeliveryRequest(_ number: Int) -> CancellationRefundRequest {
        .init(facilityID: east, reservationID: id(1, number), requestID: id(3, number))
    }

    private func releaseRequest(_ number: Int) -> CancellationReleaseRequest {
        .init(facilityID: east, reservationID: id(1, number), requestID: id(3, number),
              path: number == 6 ? .withoutRefund : .afterRefund)
    }

    private func history(_ number: Int) async throws -> Settlement {
        guard let receipt = try await submit(number, .outcome) else { throw LocalDatabaseError.unavailable }
        let releases = CancellationReleaseStore(client: concurrent, facilityID: east)
        let released = try await releases.outcome(for: releaseRequest(number))
        let refunds = CancellationRefundStore(client: observer, facilityID: east)
        let preparation = try await refunds.prepare(redeliveryRequest(number))
        if number == 6 {
            guard preparation == nil, released != nil else { throw LocalDatabaseError.unavailable }
            return Settlement(acceptance: receipt, key: nil, refundID: nil, resolved: nil, stopped: false, release: released)
        }
        guard let preparation, preparation.chargeDigest != nil else { throw LocalDatabaseError.unavailable }
        let result = try await refunds.receipt(for: preparation.plan)
        guard result.refundID == "re_accepted_\(number)", result.stopped == (number != 17),
              (result.resolvedMicroseconds == nil) == (number == 23),
              (released != nil) == (number == 17 || number == 28),
              released == nil || released?.resolvedMicroseconds == result.resolvedMicroseconds else {
            throw LocalDatabaseError.unavailable
        }
        return Settlement(acceptance: receipt, key: result.key, refundID: result.refundID,
                          resolved: result.resolvedMicroseconds, stopped: result.stopped, release: released)
    }

    private func verifyAnotherAttempt(_ number: Int, after history: Settlement) async throws {
        let transport = StripeRefundFixture([])
        guard let url = URL(string: StripeSessionFixture.page) else { throw LocalDatabaseError.invalidConfiguration }
        let worker = try CancellationRefundCoordinator(store: CancellationRefundStore(client: sender, facilityID: east),
            transport: transport, reservationPage: url, microseconds: { history.acceptance.acceptedMicroseconds + 60_000_000 })
        let expected: CancellationRefundCoordinator.Outcome = switch number {
        case 6: .noTarget
        case 17: .recorded(.succeeded)
        default: .recorded(.stopped)
        }
        let releases = CancellationReleaseStore(client: release, facilityID: east)
        guard try await worker.process(redeliveryRequest(number)) == expected,
              await transport.requests.isEmpty, try await releases.complete(releaseRequest(number)) == history.release
        else { throw LocalDatabaseError.unavailable }
    }

    private func changeCounts() async throws -> (Int64, Int64, Int64) {
        try await receiver.withConnection { connection in
            _ = try await CheckoutTransaction.query("SELECT pg_stat_force_next_flush()", on: connection)
        }
        let dispatch = try await dispatchCounts()
        return (dispatch.permits, dispatch.records, try await releaseCounts().updates)
    }

    func verifyRedelivery() async throws {
        try await verifyDeliveryAccess()
        try await withWebhook(receiver) { http in
            for number in [6, 17, 16, 23, 28] {
                let first = try await history(number)
                let before = try await changeCounts()
                guard before.0 > 0, before.1 > 0, before.2 > 0 else { throw LocalDatabaseError.unavailable }
                try await deliverAgain(number, using: http)
                guard try await history(number) == first,
                      try await changeCounts() == before else { throw LocalDatabaseError.unavailable }
                try await verifyAnotherAttempt(number, after: first)
                try await checkReceipts(number, failedReceived: true, corrected: true)
                try await checkReceipts(18, failedReceived: false)
                guard try await history(number) == first,
                      try await changeCounts() == before else { throw LocalDatabaseError.unavailable }
            }
        }
    }
}
