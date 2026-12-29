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

    public func staffListCancellations(_ input: Operations.StaffListCancellations.Input) async throws
        -> Operations.StaffListCancellations.Output {
        do {
            var after: FacilityRefundCursor?
            if let id = input.query.after, let time = input.query.afterAcceptedAt {
                after = try .init(microseconds: CancellationWire.microseconds(time), reservationID: CancellationWire.identifier(id))
            }
            let page = try await staffInventory().0.refunds(facilityID: CancellationWire.identifier(input.path.facilityID),
                onlyAttention: input.query.attention ?? false, after: after, limit: input.query.limit ?? 50, using: cancellationConnection)
            let next = try page.next.map {
                Components.Schemas.StaffCancellationPosition(after: $0.reservationID.uuidString,
                                                             afterAcceptedAt: try CancellationWire.acceptedAt($0.microseconds))
            }
            return .ok(.init(body: .json(.init(cancellations: try page.refunds.map(facilityRefund), next: next))))
        } catch { throw inventoryHTTPError(error) }
    }

    private func facilityRefund(_ refund: FacilityRefund) throws -> Components.Schemas.StaffCancellation {
        let attention = try refund.attention.map {
            guard let reason = Components.Schemas.StaffCancellation.AttentionPayload(rawValue: $0.rawValue) else { throw InventoryError.unavailable }
            return reason
        }
        var result = Components.Schemas.StaffCancellation(reservationID: refund.position.reservationID.uuidString,
            acceptedAt: try CancellationWire.acceptedAt(refund.position.microseconds), acceptedBy: refund.byFacility ? .facility : .customer,
            firstUseAt: try recordedInstant(refund.firstUse), paidAt: try recordedInstant(refund.paidAt), currency: refund.currency, totalMinor: String(refund.totalMinor),
            refundMinor: String(refund.refundMinor), refundStatus: .pending, attention: attention)
        switch refund.state {
        case .notRequired: result.refundStatus = .notRequired
        case .pending: break
        case .failed: result.refundStatus = .failed
        case .succeeded(let resolved):
            result.refundStatus = .succeeded
            result.refundedAt = try CancellationWire.acceptedAt(resolved)
        }
        return result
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
