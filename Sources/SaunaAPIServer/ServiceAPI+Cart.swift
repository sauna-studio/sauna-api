import Foundation
import HTTPTypes
import SaunaAPIDatabase
import SaunaAPIIdentity
public import SaunaAPIContract

extension ServiceAPI {
    func customerCartService() throws -> (FacilityService, AuthRequestContext) {
        guard let context = AuthRequestContext.current, context.relyingParty == .customer else {
            throw AuthHTTPFailure(status: .forbidden)
        }
        guard let client = authenticationClient else { throw AuthenticationError.unavailable }
        return (.init(client: client, token: try context.token(), relyingParty: context.relyingParty), context)
    }

    public func createCartQuote(_ input: Operations.CreateCartQuote.Input) async throws -> Operations.CreateCartQuote.Output {
        do {
            let (service, context) = try customerCartService()
            guard let csrf = context.csrfToken else { throw AuthenticationError.rejected }
            let body: Components.Schemas.CartQuoteRequest
            switch input.body { case .json(let value): body = value }
            guard (1...Int(Int32.max)).contains(body.people), (1...16).contains(body.items.count) else {
                throw FacilityStoreError.invalidInput
            }
            let items = try body.items.map { item in
                let start = try availabilityMinute(item.startsAt)
                let end = try availabilityMinute(item.endsAt)
                guard (0...Int(Int32.max)).contains(item.tents), start < end,
                      end.timeIntervalSince(start) <= 366 * 86_400 else { throw FacilityStoreError.invalidInput }
                return try CartItemRequest(productID: facilityID(item.productID),
                                           interval: InventoryInterval(startsAt: start, endsAt: end), tents: item.tents)
            }
            guard let lifetime = cartQuoteLifetimeSeconds, (1...86_400).contains(lifetime) else {
                throw FacilityStoreError.unavailable
            }
            let quote = try await service.createCartQuote(facilityID: facilityID(input.path.facilityID),
                people: body.people, items: items, lifetimeSeconds: lifetime, csrfToken: csrf)
            return .ok(.init(body: .json(try cartQuoteResponse(quote))))
        } catch { throw facilityHTTPError(error) }
    }

    public func getCartQuote(_ input: Operations.GetCartQuote.Input) async throws -> Operations.GetCartQuote.Output {
        do {
            let (service, _) = try customerCartService()
            let quote = try await service.cartQuote(facilityID: facilityID(input.path.facilityID),
                                                    quoteID: facilityID(input.path.quoteID))
            return .ok(.init(body: .json(try cartQuoteResponse(quote))))
        } catch { throw facilityHTTPError(error) }
    }

    public func createInventoryHold(_ input: Operations.CreateInventoryHold.Input) async throws -> Operations.CreateInventoryHold.Output {
        do {
            let (service, context) = try customerCartService()
            guard let csrf = context.csrfToken else { throw AuthenticationError.rejected }
            let body: Components.Schemas.InventoryHoldRequest
            switch input.body { case .json(let value): body = value }
            guard let facility = UUID(uuidString: input.path.facilityID),
                  let quote = UUID(uuidString: body.quoteID),
                  let request = UUID(uuidString: input.headers.idempotencyKey) else {
                throw FacilityStoreError.invalidInput
            }
            guard let lifetime = inventoryHoldLifetimeSeconds, (1...86_400).contains(lifetime) else {
                throw FacilityStoreError.unavailable
            }
            let hold = try await service.createInventoryHold(facilityID: facility, quoteID: quote,
                requestID: request, lifetimeSeconds: lifetime, csrfToken: csrf)
            let format = Date.ISO8601FormatStyle()
            return .ok(.init(body: .json(.init(facilityID: hold.facilityID.uuidString,
                quoteID: hold.quoteID.uuidString, holdID: hold.holdID.uuidString,
                createdAt: format.format(hold.createdAt), expiresAt: format.format(hold.expiresAt)))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func createReservation(_ input: Operations.CreateReservation.Input) async throws -> Operations.CreateReservation.Output {
        do {
            let (service, context) = try customerCartService()
            guard let csrf = context.csrfToken else { throw AuthenticationError.rejected }
            let body: Components.Schemas.ReservationRequest
            switch input.body { case .json(let value): body = value }
            let reservation = try await service.createReservation(facilityID: facilityID(input.path.facilityID),
                holdID: facilityID(body.holdID), csrfToken: csrf)
            return .ok(.init(body: .json(.init(
                reservationID: reservation.reservationID.uuidString, facilityID: reservation.facilityID.uuidString,
                holdID: reservation.holdID.uuidString, status: .pendingPayment, paymentStatus: .notStarted,
                expiresAt: Date.ISO8601FormatStyle().format(reservation.expiresAt),
                currency: reservation.currency, totalMinor: String(reservation.totalMinor)
            ))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func createCheckoutSession(_ input: Operations.CreateCheckoutSession.Input) async throws -> Operations.CreateCheckoutSession.Output {
        do {
            let (service, context) = try customerCartService()
            guard let csrf = context.csrfToken else { throw AuthenticationError.rejected }
            let body: Components.Schemas.CheckoutSessionRequest
            switch input.body { case .json(let value): body = value }
            let facility = try facilityID(input.path.facilityID)
            let reservation = try facilityID(body.reservationID)
            guard let checkoutGateway else {
                // Reject invalid sessions even when checkout is disabled, without starting an attempt.
                guard let authenticationClient else { throw AuthenticationError.unavailable }
                let token = try context.token()
                try token.verifyCSRF(csrf)
                let sessions = SessionStore(client: authenticationClient, relyingParty: context.relyingParty)
                _ = try await sessions.resolve(token: token)
                throw InventoryError.unavailable
            }
            let link = try await service.createCheckout(facilityID: facility, reservationID: reservation,
                csrfToken: csrf, gateway: checkoutGateway)
            return .ok(.init(headers: .init(cacheControl: "no-store"), body: .json(.init(
                reservationID: reservation.uuidString, checkoutURL: link.checkoutURL,
                expiresAt: Date.ISO8601FormatStyle().format(link.expiresAt)
            ))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func cancelInventoryHold(_ input: Operations.CancelInventoryHold.Input) async throws -> Operations.CancelInventoryHold.Output {
        do {
            let (service, context) = try customerCartService()
            guard let csrf = context.csrfToken else { throw AuthenticationError.rejected }
            try await service.cancelInventoryHold(facilityID: facilityID(input.path.facilityID),
                holdID: facilityID(input.path.holdID), csrfToken: csrf)
            return .noContent(.init())
        } catch { throw inventoryHTTPError(error) }
    }

    func inventoryHTTPError(_ error: any Error) -> any Error {
        guard let error = error as? InventoryError else { return facilityHTTPError(error) }
        if Task.isCancelled { return CancellationError() }
        switch error {
        case .invalidInput: return AuthHTTPFailure(status: .badRequest)
        case .notAvailable: return AuthHTTPFailure(status: .notFound)
        case .conflict: return AuthHTTPFailure(status: .conflict)
        case .unavailable: return AuthHTTPFailure(status: .serviceUnavailable)
        }
    }

    private func cartQuoteResponse(_ quote: CartQuote) throws -> Components.Schemas.CartQuoteResponse {
        let format = Date.ISO8601FormatStyle()
        let items = try quote.items.map { line -> Components.Schemas.CartQuoteItem in
            guard let kind = Components.Schemas.ProductKind(rawValue: line.kind.rawValue) else {
                throw FacilityStoreError.unavailable
            }
            return .init(productID: line.productID.uuidString, kind: kind,
                         startsAt: format.format(line.request.interval.startsAt),
                         endsAt: format.format(line.request.interval.endsAt), tents: line.request.tents,
                         unitPriceMinor: String(line.unitPriceMinor), units: String(line.units),
                         totalMinor: String(line.totalMinor))
        }
        return .init(facilityID: quote.facilityID.uuidString, quoteID: quote.quoteID.uuidString, people: quote.people,
                     issuedAt: format.format(quote.issuedAt), expiresAt: format.format(quote.expiresAt),
                     currency: quote.currency, totalMinor: String(quote.totalMinor), guaranteed: false, items: items)
    }
}

extension ServiceAPI {
    public func listCustomerReservations(_ input: Operations.ListCustomerReservations.Input) async throws
        -> Operations.ListCustomerReservations.Output {
        do {
            if input.query.scope == .history { return try await listReservationHistory(input) }
            let (service, _) = try customerCartService()
            let page = try await service.customerReservations(facilityID: facilityID(input.path.facilityID),
                before: input.query.before.map(facilityID), limit: input.query.limit ?? 10)
            return .ok(.init(body: .json(.ReservationPage(.init(
                reservations: try page.reservations.map(reservationSummary), nextBefore: page.nextBefore?.uuidString)))))
        } catch { throw facilityHTTPError(error) }
    }

    public func getCustomerReservation(_ input: Operations.GetCustomerReservation.Input) async throws
        -> Operations.GetCustomerReservation.Output {
        do {
            if input.query.scope == .history { return try await getReservationHistory(input) }
            let (service, _) = try customerCartService()
            let detail = try await service.customerReservation(facilityID: facilityID(input.path.facilityID),
                reservationID: facilityID(input.path.reservationID))
            return .ok(.init(body: .json(.ReservationDetail(.init(
                reservation: try reservationSummary(detail.reservation), items: detail.items.map(reservationLine))))))
        } catch { throw facilityHTTPError(error) }
    }

    func reservationLine(_ line: CustomerReservationLine) -> Components.Schemas.ReservationLine {
        let format = Date.ISO8601FormatStyle()
        return .init(productID: line.productID.uuidString, productName: line.productName,
            startsAt: format.format(line.startsAt), endsAt: format.format(line.endsAt), quantity: line.quantity,
            unitPriceMinor: String(line.unitPriceMinor), totalMinor: String(line.totalMinor))
    }

    private func reservationSummary(_ value: CustomerReservation) throws -> Components.Schemas.ReservationSummary {
        guard let status = Components.Schemas.ReservationSummary.StatusPayload(rawValue: value.status) else {
            throw FacilityStoreError.unavailable
        }
        let format = Date.ISO8601FormatStyle()
        return .init(reservationID: value.reservationID.uuidString, facilityID: value.facilityID.uuidString,
            holdID: value.holdID.uuidString, status: status, paymentStatus: .notStarted,
            createdAt: format.format(value.createdAt), expiresAt: format.format(value.expiresAt),
            currency: value.currency, totalMinor: String(value.totalMinor))
    }
}
