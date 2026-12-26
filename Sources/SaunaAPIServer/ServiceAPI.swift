public import SaunaAPIContract
package import SaunaAPIDatabase
public import SaunaAPIIdentity
public import PostgresNIO

public struct ServiceAPI: APIProtocol {
    // Public release identifiers only. Never derive these from environment or git metadata.
    public static let apiVersion = "1.0.0"
    public static let applicationVersion = "0.1.0"

    private let isAvailable: Bool
    let authenticationClient: PostgresClient?
    let assertionClient: PasskeyAssertionClient?
    let cartQuoteLifetimeSeconds: Int?
    let inventoryHoldLifetimeSeconds: Int?
    let checkoutGateway: (any CheckoutGateway)?
    let cancellationConnection: CustomerCancellationConnection?
    let historyConnection: CustomerCancellationConnection?
    let offersHoldCancellation: Bool

    /// The availability override is dependency injection for tests, not a public route or environment switch.
    public init(isAvailable: Bool = true, authenticationClient: PostgresClient? = nil,
                assertionClient: PasskeyAssertionClient? = nil,
                cartQuoteLifetimeSeconds: Int? = nil, inventoryHoldLifetimeSeconds: Int? = nil) {
        self.init(isAvailable: isAvailable, authenticationClient: authenticationClient,
                  assertionClient: assertionClient,
                  cartQuoteLifetimeSeconds: cartQuoteLifetimeSeconds,
                  inventoryHoldLifetimeSeconds: inventoryHoldLifetimeSeconds, checkoutGateway: nil)
    }

    // #24 keeps checkout unavailable in the executable until a real payment gateway is verified.
    package init(isAvailable: Bool = true, authenticationClient: PostgresClient? = nil,
                 assertionClient: PasskeyAssertionClient? = nil,
                 cartQuoteLifetimeSeconds: Int? = nil, inventoryHoldLifetimeSeconds: Int? = nil,
                 checkoutGateway: (any CheckoutGateway)?,
                 cancellationConnection: CustomerCancellationConnection? = nil,
                 reservationHistory: CustomerCancellationConnection? = nil,
                 offersHoldCancellation: Bool = true) {
        self.isAvailable = isAvailable
        self.authenticationClient = authenticationClient
        self.assertionClient = assertionClient
        self.cartQuoteLifetimeSeconds = cartQuoteLifetimeSeconds
        self.inventoryHoldLifetimeSeconds = inventoryHoldLifetimeSeconds
        self.checkoutGateway = checkoutGateway
        self.cancellationConnection = cancellationConnection
        // Reading the history alone must not enable cancellation requests.
        historyConnection = reservationHistory ?? cancellationConnection
        self.offersHoldCancellation = offersHoldCancellation
    }

    public func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        guard isAvailable else { return .serviceUnavailable(unavailable) }
        return .ok(.init(body: .json(.init(status: .ok))))
    }

    public func getVersion(_ input: Operations.GetVersion.Input) async throws -> Operations.GetVersion.Output {
        guard isAvailable else { return .serviceUnavailable(unavailable) }
        return .ok(.init(body: .json(.init(apiVersion: Self.apiVersion, version: Self.applicationVersion))))
    }

    private var unavailable: Components.Responses.ServiceUnavailable {
        .init(body: .applicationProblemJson(.init(_type: .about_colon_blank, title: .serviceUnavailable, status: ._503)))
    }
}
