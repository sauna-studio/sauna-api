package import Foundation
package import PostgresNIO

package struct CustomerCancellationConnection: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    package var description: String { "CustomerCancellationConnection(<redacted>)" }
    package var debugDescription: String { description }

    package struct Amount: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        package let currency: String
        package let feeMinor, refundMinor: Int64

        package var description: String { "CancellationAmount(<redacted>)" }
        package var debugDescription: String { description }

        package init(currency: String, feeMinor: Int64, refundMinor: Int64) throws {
            let amount = CancellationSnapshot.Estimate.calculated(currency: currency, feeMinor: feeMinor,
                                                                   refundMinor: refundMinor)
            guard amount.isCustomerCancellationAmount else { throw InventoryError.invalidInput }
            try self.init(amount)
        }

        fileprivate init(_ amount: CancellationSnapshot.Estimate) throws {
            guard case let .calculated(currency, fee, refund) = amount else { throw InventoryError.unavailable }
            self.currency = currency
            feeMinor = fee
            refundMinor = refund
        }
    }

    package struct Preview: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        package enum Rule: Sendable { case beforeStart, atLeast24HoursBefore }
        package let amount: Amount
        package let rule: Rule
        package let firstUseMicroseconds: Int64

        package var description: String { "CancellationPreview(<redacted>)" }
        package var debugDescription: String { description }
    }

    package struct Receipt: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        package let amount: Amount
        package let acceptedMicroseconds: Int64

        package var description: String { "CancellationReceipt(<redacted>)" }
        package var debugDescription: String { description }

        fileprivate init(_ receipt: CustomerCancellationReceipt) throws {
            amount = try Amount(receipt.amount)
            acceptedMicroseconds = receipt.acceptedMicroseconds
        }
    }

    private let store: CustomerCancellationStore

    package init(client: PostgresClient, facilityID: UUID) {
        store = CustomerCancellationStore(client: client, facilityID: facilityID)
    }

    package func serves(_ facilityID: UUID) -> Bool {
        facilityID == store.facilityID
    }

    package func preview(for customer: FacilityService, facilityID: UUID, reservationID: UUID,
                         csrf: String) async throws -> Preview {
        guard let result = try await customer.customerCancellationPreview(facilityID: facilityID,
            reservationID: reservationID, csrfToken: csrf, using: store) else { throw InventoryError.conflict }
        let rule: Preview.Rule = switch result.rule {
        case .beforeStart: .beforeStart
        case .atLeast24HoursBefore: .atLeast24HoursBefore
        }
        return try Preview(amount: Amount(result.amount), rule: rule, firstUseMicroseconds: result.firstUseMicroseconds)
    }

    package func request(for customer: FacilityService, facilityID: UUID, reservationID: UUID, requestID: UUID,
                         csrf: String, confirmed: Amount) async throws -> Receipt {
        let amount = CancellationSnapshot.Estimate.calculated(currency: confirmed.currency,
            feeMinor: confirmed.feeMinor, refundMinor: confirmed.refundMinor)
        guard let result = try await customer.customerCancellation(facilityID: facilityID, reservationID: reservationID,
            requestID: requestID, csrfToken: csrf, action: .accept(amount), using: store) else {
            throw InventoryError.conflict
        }
        return try Receipt(result)
    }

    package func receipt(for customer: FacilityService, facilityID: UUID, reservationID: UUID,
                         requestID: UUID, csrf: String) async throws -> Receipt {
        guard let result = try await customer.customerCancellation(facilityID: facilityID, reservationID: reservationID,
            requestID: requestID, csrfToken: csrf, action: .outcome, using: store) else {
            throw InventoryError.notAvailable
        }
        return try Receipt(result)
    }
}
