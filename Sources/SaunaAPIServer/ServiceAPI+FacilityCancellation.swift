import Foundation
import SaunaAPIDatabase
import SaunaAPIIdentity
public import SaunaAPIContract

extension ServiceAPI {
    private func staffCancellation() throws -> (InventoryService, String) {
        let (service, context) = try staffInventory()
        guard let csrf = context.csrfToken else { throw AuthenticationError.rejected }
        return (service, csrf)
    }

    public func staffPreviewCancellation(_ input: Operations.StaffPreviewCancellation.Input) async throws
        -> Operations.StaffPreviewCancellation.Output {
        do {
            let body: Components.Schemas.CancellationPreviewRequest
            switch input.body { case .json(let value): body = value }
            let (service, csrf) = try staffCancellation()
            let preview = try await service.cancellationPreview(facilityID: CancellationWire.identifier(input.path.facilityID),
                reservationID: CancellationWire.identifier(body.reservationID), csrfToken: csrf, using: cancellationConnection)
            return .ok(.init(body: .json(try facilityPreview(preview))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffCancelBooking(_ input: Operations.StaffCancelBooking.Input) async throws
        -> Operations.StaffCancelBooking.Output {
        do {
            let body: Components.Schemas.FacilityCancellationRequest
            switch input.body { case .json(let value): body = value }
            guard let reason = InventoryBlockReason(rawValue: body.reason.rawValue) else { throw InventoryError.invalidInput }
            let (service, csrf) = try staffCancellation()
            let receipt = try await service.cancelBooking(facilityID: CancellationWire.identifier(input.path.facilityID),
                reservationID: CancellationWire.identifier(body.reservationID),
                requestID: CancellationWire.identifier(input.headers.idempotencyKey, application: true), reason: reason,
                currency: body.currency, refundMinor: CancellationWire.minor(body.refundMinor), csrfToken: csrf,
                using: cancellationConnection)
            return .ok(.init(body: .json(try facilityReceipt(receipt))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func staffGetCancellationReceipt(_ input: Operations.StaffGetCancellationReceipt.Input) async throws
        -> Operations.StaffGetCancellationReceipt.Output {
        do {
            let body: Components.Schemas.CancellationReceiptRequest
            switch input.body { case .json(let value): body = value }
            let (service, csrf) = try staffCancellation()
            let receipt = try await service.cancellationReceipt(facilityID: CancellationWire.identifier(input.path.facilityID),
                reservationID: CancellationWire.identifier(body.reservationID),
                requestID: CancellationWire.identifier(body.requestID, application: true), csrfToken: csrf,
                using: cancellationConnection)
            return .ok(.init(body: .json(try facilityReceipt(receipt))))
        } catch { throw inventoryHTTPError(error) }
    }

    private func facilityPreview(_ preview: FacilityCancellationPreview) throws -> Components.Schemas.FacilityCancellationPreview {
        var result = Components.Schemas.FacilityCancellationPreview(state: .needsReview, currency: preview.currency,
            totalMinor: String(preview.totalMinor), firstUseAt: try preview.firstUse.map(recordedInstant))
        switch preview.state {
        case let .available(uncovered):
            result.state = .available
            result.refundMinor = String(preview.totalMinor)
            result.uncoveredAllocations = uncovered
        case let .accepted(refund, accepted, byFacility):
            result.state = .accepted
            result.refundMinor = String(refund)
            result.acceptedAt = try CancellationWire.acceptedAt(accepted)
            result.acceptedBy = byFacility ? .facility : .customer
        case .unpaid: result.state = .unpaid
        case .inactive: result.state = .inactive
        case .started: result.state = .started
        case .ownBooking: result.state = .ownBooking
        case .needsReview: break
        }
        return result
    }

    private func facilityReceipt(_ receipt: FacilityCancellationReceipt) throws -> Components.Schemas.FacilityCancellationReceipt {
        guard let reason = Components.Schemas.InventoryBlockReason(rawValue: receipt.reason.rawValue) else {
            throw InventoryError.unavailable
        }
        return .init(currency: receipt.currency, refundMinor: String(receipt.refundMinor), reason: reason,
                     acceptedAt: try CancellationWire.acceptedAt(receipt.acceptedMicroseconds))
    }
}
