public import Foundation
public import PostgresNIO
public import SaunaAPIIdentity

/// Local fixture membership checks do not verify Workspace employment.
public struct FacilityService: Sendable {
    private let client: PostgresClient
    private let token: AuthSessionToken
    private let relyingParty: LocalPasskeyRelyingParty

    public init(client: PostgresClient, token: AuthSessionToken, relyingParty: LocalPasskeyRelyingParty) {
        self.client = client
        self.token = token
        self.relyingParty = relyingParty
    }

    public func listProducts(facilityID: UUID, limit: Int = 100) async throws -> [FacilityProduct] {
        try await withStore(facilityID: facilityID) { try await $0.listProducts(limit: limit) }
    }
    public func product(facilityID: UUID, id: UUID) async throws -> FacilityProduct {
        try await withStore(facilityID: facilityID) { try await $0.product(id: id) }
    }
    public func renameProduct(facilityID: UUID, id: UUID, name: String, csrfToken: String) async throws -> FacilityProduct {
        try token.verifyCSRF(csrfToken)
        return try await withStore(facilityID: facilityID) { try await $0.renameProduct(id: id, name: name) }
    }
    public func listOfferings(facilityID: UUID, kind: ProductKind? = nil, published: Bool? = nil, limit: Int = 100) async throws -> [CatalogProduct] {
        try await withCatalog { try await $0.staffProducts(facilityID: facilityID, kind: kind, published: published, limit: limit) }
    }
    public func offering(facilityID: UUID, id: UUID) async throws -> CatalogProduct {
        try await withCatalog { try await $0.staffProduct(facilityID: facilityID, id: id) }
    }
    public func setOffering(facilityID: UUID, id: UUID, conditions: ProductConditions, published: Bool, csrfToken: String) async throws -> CatalogProduct {
        try token.verifyCSRF(csrfToken)
        return try await withCatalog { try await $0.setOffering(facilityID: facilityID, id: id, conditions: conditions, published: published) }
    }
    private func withCatalog<Value: Sendable>(operation: @escaping @concurrent @Sendable (ProductCatalogStore) async throws -> Value) async throws -> Value {
        guard relyingParty == .staff else { throw AuthenticationError.rejected }
        do {
            return try await SessionStore(client: client, relyingParty: relyingParty).withSessionTransaction(token: token) { connection, session in
                try await operation(.init(connection: connection, subject: session.subject, token: token, party: relyingParty))
            }
        } catch { throw catalogError(error) }
    }
    private func withStore<Value: Sendable>(facilityID: UUID,
        operation: @escaping @concurrent @Sendable (FacilityStore) async throws -> Value) async throws -> Value {
        guard relyingParty == .staff else { throw AuthenticationError.rejected }
        do {
            return try await SessionStore(client: client, relyingParty: relyingParty).withSessionTransaction(token: token) { connection, session in
                try await operation(.init(connection: connection, subject: session.subject, facilityID: facilityID,
                                          sessionToken: token, relyingParty: relyingParty))
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            if let error = error as? AuthenticationError { throw error }
            if let error = error as? FacilityStoreError { throw error }
            throw FacilityStoreError.unavailable
        }
    }
}

extension FacilityService {
    package func createCartQuote(facilityID: UUID, people: Int, items: [CartItemRequest],
                                 lifetimeSeconds: Int, csrfToken: String) async throws -> CartQuote {
        try token.verifyCSRF(csrfToken)
        return try await withCustomerCart(facilityID: facilityID) {
            try await $0.create(people: people, items: items, lifetimeSeconds: lifetimeSeconds)
        }
    }

    package func cartQuote(facilityID: UUID, quoteID: UUID) async throws -> CartQuote {
        try await withCustomerCart(facilityID: facilityID) { try await $0.revalidate(quoteID: quoteID) }
    }

    private func withCustomerCart(facilityID: UUID,
        operation: @escaping @concurrent @Sendable (CartQuoteStore) async throws -> CartQuote) async throws -> CartQuote {
        guard relyingParty == .customer else { throw AuthenticationError.rejected }
        do {
            return try await SessionStore(client: client, relyingParty: relyingParty)
                .withSessionTransaction(token: token, consistentSnapshot: true) { connection, session in
                    let store = CartQuoteStore(connection: connection, facilityID: facilityID,
                                               subject: session.subject, token: token)
                    let quote = try await operation(store)
                    try await store.requireLiveOwner(quoteID: quote.quoteID)
                    return quote
                }
        } catch { throw catalogError(error) }
    }
}

extension FacilityService {
    package func createInventoryHold(facilityID: UUID, quoteID: UUID, requestID: UUID,
                                     lifetimeSeconds: Int, csrfToken: String) async throws -> InventoryHold {
        try await withCustomerInventory(facilityID: facilityID, csrfToken: csrfToken) { cart in
            try await InventoryHoldStore(cart: cart).create(
                quoteID: quoteID, requestID: requestID, lifetimeSeconds: lifetimeSeconds)
        }
    }

    package func createReservation(facilityID: UUID, holdID: UUID, csrfToken: String) async throws -> PendingReservation {
        try await withCustomerInventory(facilityID: facilityID, csrfToken: csrfToken) { cart in
            try await ReservationStore(cart: cart, holdID: holdID).create()
        }
    }

    package func cancelInventoryHold(facilityID: UUID, holdID: UUID, csrfToken: String) async throws {
        try await withCustomerInventory(facilityID: facilityID, csrfToken: csrfToken) { cart in
            try await ReservationStore(cart: cart, holdID: holdID).cancel()
        }
    }

    package func createCheckout(facilityID: UUID, reservationID: UUID, csrfToken: String,
                                gateway: any CheckoutGateway) async throws -> CheckoutLink {
        let attempt = try await withCustomerInventory(facilityID: facilityID, csrfToken: csrfToken) { cart in
            let store = CheckoutTransaction(connection: cart.connection, facilityID: facilityID, reservationID: reservationID)
            return try await store.prepare(cart: cart, gateway: gateway)
        }
        // Never call a payment provider while holding a database lease. A lost
        // response must leave the same durable key and protected allocation.
        let remote: CheckoutSnapshot
        do {
            if let sessionID = attempt.row.sessionID {
                remote = try await gateway.retrieve(sessionID: sessionID, for: attempt.order)
            } else {
                remote = try await gateway.create(attempt.order)
            }
        } catch {
            try Task.checkCancellation()
            throw InventoryError.unavailable
        }
        try attempt.verify(remote)
        // Losing the user session must prevent disclosure but must not lose
        // the provider ID needed to expire a still-payable checkout.
        try await CheckoutCoordinator(client: client, gateway: gateway).remember(remote, for: attempt)
        guard case .open(let url) = remote.state else { throw InventoryError.conflict }
        guard let url, url.utf8.count <= 4096, url.hasPrefix("https://checkout.stripe.com/"),
              !url.contains(where: { $0.isWhitespace || $0.isNewline }),
              let parsed = URLComponents(string: url), parsed.scheme == "https",
              parsed.host == "checkout.stripe.com", parsed.user == nil, parsed.password == nil,
              parsed.port == nil, parsed.percentEncodedPath == "/c/pay/" + remote.sessionID else { throw InventoryError.unavailable }
        return try await withCustomerInventory(facilityID: facilityID, csrfToken: csrfToken) { cart in
            let store = CheckoutTransaction(connection: cart.connection, facilityID: facilityID, reservationID: reservationID)
            _ = try await store.prepare(cart: cart, gateway: gateway, response: remote)
            return CheckoutLink(checkoutURL: url, expiresAt: attempt.order.expiresAt)
        }
    }

    func customerCancellationEstimate(facilityID: UUID, reservationID: UUID, csrfToken: String,
        confirmation: any CheckoutConfirmationReading) async throws -> CancellationSnapshot.Estimate {
        let initial = try await withCustomerInventory(facilityID: facilityID, csrfToken: csrfToken) { cart in
            try await ReservationReader(cart: cart).cancellationBasis(id: reservationID).basis
        }
        // Never hold a customer lease or session lock while querying the
        // separately authorized confirmation history. This result is advisory.
        try Task.checkCancellation()
        let outcome = try await confirmation.outcome(for: initial.candidate)
        try Task.checkCancellation()
        return try await withCustomerInventory(facilityID: facilityID, csrfToken: csrfToken) { cart in
            let current = try await ReservationReader(cart: cart).cancellationBasis(id: reservationID)
            guard outcome.status == .confirmed, !outcome.needsReview,
                  current.basis.matches(initial) else { return .needsReview }
            return try current.basis.estimate(at: current.now)
        }
    }

    func customerCancellationPreview(facilityID: UUID, reservationID: UUID, csrfToken: String,
        using authority: any CustomerCancellationPreviewing
    ) async throws -> CustomerCancellationPreview? {
        let request = try await withCustomerInventory(facilityID: facilityID, csrfToken: csrfToken) { cart in
            try await CustomerCancellationPreviewRequest.authorize(cart: cart, reservationID: reservationID)
        }
        try Task.checkCancellation()
        let preview = try await authority.preview(request)
        try Task.checkCancellation()
        return preview
    }

    func customerCancellation(facilityID: UUID, reservationID: UUID, requestID: UUID, csrfToken: String,
        action: CustomerCancellationAction, using authority: any CustomerCancellationProcessing
    ) async throws -> CustomerCancellationReceipt? {
        let request = try await withCustomerInventory(facilityID: facilityID, csrfToken: csrfToken) { cart in
            try await CustomerCancellationRequest.authorize(cart: cart, reservationID: reservationID,
                requestID: requestID, action: action)
        }
        // Waiting on the authority with an open session transaction would
        // also hold up logout and could exhaust a one-connection pool.
        try Task.checkCancellation()
        let receipt = try await authority.process(request)
        try Task.checkCancellation()
        return receipt
    }

    private func withCustomerInventory<Value: Sendable>(
        facilityID: UUID, csrfToken: String,
        operation: @escaping @concurrent @Sendable (CartQuoteStore) async throws -> Value
    ) async throws -> Value {
        guard relyingParty == .customer else { throw AuthenticationError.rejected }
        try token.verifyCSRF(csrfToken)
        do {
            // After waiting for the facility, the next statement must see any hold committed ahead of us.
            return try await SessionStore(client: client, relyingParty: relyingParty)
                .withSessionTransaction(token: token) { connection, session in
                    try await operation(CartQuoteStore(connection: connection, facilityID: facilityID,
                                                       subject: session.subject, token: token))
                }
        } catch let error as FacilityStoreError {
            throw error
        } catch { throw inventoryError(error) }
    }
}

extension FacilityService {
    package func customerReservations(facilityID: UUID, before: UUID?, limit: Int) async throws
        -> (reservations: [CustomerReservation], nextBefore: UUID?) {
        try await withReservationReader(facilityID: facilityID) { try await $0.page(before: before, limit: limit) }
    }

    package func customerReservation(facilityID: UUID, reservationID: UUID) async throws
        -> (reservation: CustomerReservation, items: [CustomerReservationLine]) {
        try await withReservationReader(facilityID: facilityID) { try await $0.detail(id: reservationID) }
    }

    private func withReservationReader<Value: Sendable>(facilityID: UUID,
        operation: @escaping @concurrent @Sendable (ReservationReader) async throws -> Value
    ) async throws -> Value {
        guard relyingParty == .customer else { throw AuthenticationError.rejected }
        do {
            return try await SessionStore(client: client, relyingParty: relyingParty)
                .withSessionTransaction(token: token) { connection, session in
                    try await operation(ReservationReader(cart: CartQuoteStore(connection: connection,
                        facilityID: facilityID, subject: session.subject, token: token)))
                }
        } catch { throw catalogError(error) }
    }
}

extension FacilityService {
    func customerReservationHistory(facilityID: UUID, selection: CustomerReservationHistoryRequest.Selection,
        using authority: any CustomerReservationHistoryReading
    ) async throws -> [InventoryQueries.CustomerReservationHistoryRow] {
        guard relyingParty == .customer else { throw AuthenticationError.rejected }
        let session = try await SessionStore(client: client, relyingParty: relyingParty).resolve(token: token)
        // The ordinary lease has ended. The authority checks the same session
        // and key again, so a revocation in between cannot disclose a booking.
        try Task.checkCancellation()
        let rows = try await authority.read(.init(facilityID: facilityID, selection: selection,
                                                  subject: session.subject, proof: token.digest))
        try Task.checkCancellation()
        return rows
    }
}

struct CustomerReservationHistoryRequest: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Selection: Sendable {
        case page(before: UUID?, limit: Int)
        case detail(UUID)
    }
    let facilityID: UUID
    private let selection: Selection
    private let subject: VerifiedSubject
    private let proof: Data

    var description: String { "CustomerReservationHistoryRequest(<redacted>)" }
    var debugDescription: String { description }

    fileprivate init(facilityID: UUID, selection: Selection, subject: VerifiedSubject, proof: Data) {
        self.facilityID = facilityID
        self.selection = selection
        self.subject = subject
        self.proof = proof
    }

    func query() throws -> PostgresQuery {
        let (booking, anchor, size): (UUID?, UUID?, Int) = switch selection {
        case .page(let before, let limit): (nil, before, limit)
        case .detail(let id): (id, nil, 1)
        }
        return try InventoryQueries.customerReservationHistory(facilityID: facilityID, userID: subject.userID,
            tokenHash: proof, reservationID: booking, anchorID: anchor, pageSize: size)
    }
}

private struct CancellationOwner: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let facilityID, reservationID: UUID
    let subject: VerifiedSubject
    let proof: Data

    var description: String { "CancellationOwner(<redacted>)" }
    var debugDescription: String { description }

    init(cart: CartQuoteStore, reservationID: UUID) async throws {
        try await ReservationReader(cart: cart).requireCancellationOwner(id: reservationID)
        facilityID = cart.facilityID
        self.reservationID = reservationID
        subject = cart.subject
        proof = cart.token.digest
    }
}

struct CustomerCancellationPreviewRequest: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private let owner: CancellationOwner
    var facilityID: UUID { owner.facilityID }

    var description: String { "CustomerCancellationPreviewRequest(<redacted>)" }
    var debugDescription: String { description }

    fileprivate static func authorize(cart: CartQuoteStore, reservationID: UUID) async throws -> Self {
        try await Self(owner: CancellationOwner(cart: cart, reservationID: reservationID))
    }

    func query() throws -> PostgresQuery {
        try InventoryQueries.previewCancellation(facilityID: facilityID, reservationID: owner.reservationID,
            userID: owner.subject.userID, tokenHash: owner.proof)
    }
}

struct CustomerCancellationRequest: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private let owner: CancellationOwner
    private let requestID: UUID
    var facilityID: UUID { owner.facilityID }
    let action: CustomerCancellationAction

    var description: String { "CustomerCancellationRequest(<redacted>)" }
    var debugDescription: String { description }

    fileprivate static func authorize(cart: CartQuoteStore, reservationID: UUID, requestID: UUID,
                          action: CustomerCancellationAction) async throws -> Self {
        if case let .accept(amount) = action, !amount.isCustomerCancellationAmount {
            throw InventoryError.invalidInput
        }
        let owner = try await CancellationOwner(cart: cart, reservationID: reservationID)
        return Self(owner: owner, requestID: requestID, action: action)
    }

    func acceptQuery() throws -> PostgresQuery {
        guard case let .accept(.calculated(currency, fee, refund)) = action else { throw InventoryError.invalidInput }
        return try InventoryQueries.acceptCancellation(facilityID: facilityID, reservationID: owner.reservationID,
            requestID: requestID, userID: owner.subject.userID, tokenHash: owner.proof, currency: currency,
            feeMinor: fee, refundMinor: refund)
    }

    func outcomeQuery() throws -> PostgresQuery {
        try InventoryQueries.cancellationOutcome(facilityID: facilityID, reservationID: owner.reservationID,
            requestID: requestID, userID: owner.subject.userID, tokenHash: owner.proof)
    }
}
