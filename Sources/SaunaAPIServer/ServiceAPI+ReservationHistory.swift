import Foundation
import SaunaAPIDatabase
import SaunaAPIIdentity
import SaunaAPIContract

extension ServiceAPI {
    private func historyContext(_ facility: UUID) async throws -> (FacilityService, CustomerCancellationConnection) {
        let (customer, context) = try customerCartService()
        guard let connection = historyConnection, connection.serves(facility) else {
            // The ordinary connection cannot see payments or refunds. Answering
            // from it would present an incomplete list as the whole history.
            guard let authenticationClient else { throw AuthenticationError.unavailable }
            _ = try await SessionStore(client: authenticationClient, relyingParty: .customer).resolve(token: context.token())
            throw FacilityStoreError.unavailable
        }
        return (customer, connection)
    }

    func listReservationHistory(_ input: Operations.ListCustomerReservations.Input) async throws
        -> Operations.ListCustomerReservations.Output {
        let facility = try facilityID(input.path.facilityID)
        let before = try input.query.before.map(facilityID)
        let (customer, connection) = try await historyContext(facility)
        let page = try await connection.reservations(for: customer, facilityID: facility,
            before: before, limit: input.query.limit ?? 10)
        return .ok(.init(body: .json(.ReservationHistoryPage(.init(scope: .history,
            reservations: page.reservations.map { historyEntry($0, facility: facility) },
            nextBefore: page.nextBefore?.uuidString)))))
    }

    func getReservationHistory(_ input: Operations.GetCustomerReservation.Input) async throws
        -> Operations.GetCustomerReservation.Output {
        let facility = try facilityID(input.path.facilityID)
        let id = try facilityID(input.path.reservationID)
        let (customer, connection) = try await historyContext(facility)
        let detail = try await connection.reservation(for: customer, facilityID: facility, reservationID: id)
        return .ok(.init(body: .json(.ReservationHistoryDetail(.init(scope: .history,
            reservation: historyEntry(detail.reservation, facility: facility),
            items: detail.items.map(reservationLine))))))
    }

    func historyEntry(_ value: CustomerReservationRecord,
                              facility: UUID) -> Components.Schemas.ReservationHistoryEntry {
        let status: Components.Schemas.ReservationHistoryEntry.StatusPayload = switch value.status {
        case .pendingPayment: .pendingPayment
        case .processing: .processing
        case .awaitingConfirmation: .awaitingConfirmation
        case .confirmed: .confirmed
        case .expired: .expired
        case .cancelled: .cancelled
        case .underReview: .underReview
        }
        let payment: Components.Schemas.ReservationHistoryEntry.PaymentStatusPayload = switch value.payment {
        case .notStarted: .notStarted
        case .checkoutStarted: .checkoutStarted
        case .processing: .processing
        case .paid: .paid
        case .expired: .expired
        case .unknown: .unknown
        }
        let refund: Components.Schemas.ReservationHistoryEntry.RefundStatusPayload = switch value.refund {
        case .none: .none
        case .notRequired: .notRequired
        case .pending: .pending
        case .succeeded: .succeeded
        case .failed: .failed
        }
        let handling: Components.Schemas.ReservationHistoryEntry.RefundHandlingPayload? = switch value.handling {
        case .facilityRefund: .facilityRefund
        case .facilityChecked: .facilityChecked
        case nil: nil
        }
        let cancellation = cancellationConnection?.serves(facility) == true
        let actions = value.actions(checkout: checkoutGateway, holds: offersHoldCancellation,
                                    cancellation: cancellation).map {
            action -> Components.Schemas.ReservationHistoryEntry.ActionsPayloadPayload in
            switch action {
            case .startCheckout: .startCheckout
            case .resumeCheckout: .resumeCheckout
            case .cancelHold: .cancelHold
            case .previewCancellation: .previewCancellation
            }
        }
        let format = Date.ISO8601FormatStyle()
        return .init(reservationID: value.reservationID.uuidString, facilityID: facility.uuidString,
            holdID: value.holdID.uuidString, status: status, paymentStatus: payment, refundStatus: refund,
            needsReview: value.needsReview,
            cancelledBy: value.cancelledByFacility ? .facility : nil, refundHandling: handling, actions: actions, createdAt: format.format(value.createdAt),
            expiresAt: format.format(value.terms.expiresAt), currency: value.terms.currency,
            totalMinor: String(value.terms.totalMinor))
    }
}
