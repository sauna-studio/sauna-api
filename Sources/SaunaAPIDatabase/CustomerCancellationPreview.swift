import PostgresNIO
import SaunaAPIIdentity

struct CustomerCancellationPreview: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let amount: CancellationSnapshot.Estimate
    let rule: CancellationPolicy.Customer
    let firstUseMicroseconds: Int64

    var description: String { "CustomerCancellationPreview(<redacted>)" }
    var debugDescription: String { description }

    init(currency: String, feeMinor: Int64, refundMinor: Int64, customerRule: String,
         firstUseMicroseconds: Int64) throws {
        amount = .calculated(currency: currency, feeMinor: feeMinor, refundMinor: refundMinor)
        guard amount.isCustomerCancellationAmount,
              (-62_135_596_800_000_000..<253_402_300_800_000_000).contains(firstUseMicroseconds),
              firstUseMicroseconds.isMultiple(of: 60_000_000) else { throw InventoryError.unavailable }
        switch customerRule {
        case "before_start" where feeMinor == 0: rule = .beforeStart
        case "at_least_24_hours_before": rule = .atLeast24HoursBefore
        default: throw InventoryError.unavailable
        }
        self.firstUseMicroseconds = firstUseMicroseconds
    }
}

protocol CustomerCancellationPreviewing: Sendable {
    func preview(_ request: CustomerCancellationPreviewRequest) async throws -> CustomerCancellationPreview?
}

extension CustomerCancellationStore: CustomerCancellationPreviewing {
    func preview(_ request: CustomerCancellationPreviewRequest) async throws -> CustomerCancellationPreview? {
        guard request.facilityID == facilityID else { throw InventoryError.invalidInput }
        do {
            return try await authenticationDeadline {
                try await authenticationConnection(client) { connection in
                    let rows = try await CheckoutTransaction.query(request.query(), on: connection)
                    guard let row = rows.first else { return nil }
                    guard rows.count == 1 else { throw InventoryError.unavailable }
                    let offer = try InventoryQueries.PreviewCancellationRow(row: row)
                    return try CustomerCancellationPreview(currency: offer.currency, feeMinor: offer.feeMinor,
                        refundMinor: offer.refundMinor, customerRule: offer.customerRule,
                        firstUseMicroseconds: offer.firstUseMicroseconds)
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw InventoryError.unavailable
        }
    }
}
