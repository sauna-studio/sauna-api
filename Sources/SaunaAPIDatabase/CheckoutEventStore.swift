import PostgresNIO
import SaunaAPIIdentity

struct CheckoutEventStore: Sendable {
    enum Receipt: Sendable { case recorded, duplicate }

    let client: PostgresClient

    func record(_ delivery: SignedStripeDelivery) async throws -> Receipt {
        let event = try CheckoutEvent(delivery)
        do {
            return try await authenticationDeadline {
                try await authenticationTransaction(client) { connection in
                    _ = try await CheckoutTransaction.query(InventoryQueries.boundExpiryLockWait(), on: connection)
                    let lookup = try InventoryQueries.checkoutEventTarget(sessionID: event.sessionID)
                    guard let row = try await CheckoutTransaction.query(lookup, on: connection).first else {
                        // The provider can notify us before the create response is stored.
                        throw InventoryError.notAvailable
                    }
                    let target = try InventoryQueries.CheckoutEventTargetRow(row: row)
                    let store = CheckoutTransaction(connection: connection, facilityID: target.facilityID,
                                                     reservationID: target.reservationID)
                    return try await store.recordReceipt(event)
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as InventoryError {
            throw error
        } catch {
            // A commit error may be ambiguous. Only a later, authenticated
            // delivery may retry, and it must check the persisted event ID.
            throw InventoryError.unavailable
        }
    }
}

private extension CheckoutTransaction {
    func recordReceipt(_ event: CheckoutEvent) async throws -> CheckoutEventStore.Receipt {
        let attempt = try await receiptTarget(reportedPaymentID: event.paymentID)
        guard attempt.row.sessionID == event.sessionID,
              attempt.order.totalMinor == event.totalMinor,
              attempt.order.currency.utf8.elementsEqual(event.currency.utf8) else { throw InventoryError.conflict }

        let inserted = try await query(InventoryQueries.insertCheckoutReceipt(
            eventID: event.eventID, facilityID: facilityID, reservationID: reservationID,
            sessionID: event.sessionID, eventType: event.eventType, paid: event.paid, paymentID: event.paymentID))
        if inserted.isEmpty {
            let match = try InventoryQueries.matchCheckoutReceipt(
                eventID: event.eventID, facilityID: facilityID, reservationID: reservationID,
                sessionID: event.sessionID, eventType: event.eventType, paid: event.paid, paymentID: event.paymentID)
            guard try await !query(match).isEmpty else { throw InventoryError.conflict }
            return .duplicate
        }
        if let known = attempt.row.paymentID, let reported = event.paymentID,
           !known.utf8.elementsEqual(reported.utf8) { throw InventoryError.conflict }

        // Unpaid snapshots may predate a success. Only a fresh provider read
        // can establish payment time, release a hold or begin a refund.
        if event.paid, let paymentID = event.paymentID {
            guard attempt.row.state != "expired" else { throw InventoryError.conflict }
            if attempt.row.state == "open" ||
                (attempt.row.state == "payment_unresolved" && attempt.row.paymentID == nil) {
                try await preservePayment(paymentID, sessionID: event.sessionID, attempt: attempt)
            }
        }
        return .recorded
    }
}
