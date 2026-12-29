import Foundation
import Hummingbird
import PostgresNIO
import SaunaAPIServer
import SaunaAPIDatabase
import SaunaAPIIdentity
import ServiceLifecycle
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@main
struct SaunaAPICommand {
    static func main() async {
        do {
            let environment = ProcessInfo.processInfo.environment
            let configuration = try ServerConfiguration(port: environment["PORT"], bindHost: environment["BIND_HOST"])
            let tracing = try bootstrapLocalHTTPTracing(collectorHost: environment["SAUNA_LOCAL_OTLP_HOST"])
            let services = tracing.map { [$0] } ?? []
            let enabled = environment["SAUNA_LOCAL_AUTH"]
            guard enabled == nil || enabled == "1" else { throw AuthenticationError.invalidInput }
            let expiryFacilityID = try InventoryExpiryScheduler.localFacilityID(
                environment["SAUNA_LOCAL_EXPIRY_FACILITY_ID"], localAuth: enabled == "1"
            )
            let employmentMode = environment["SAUNA_LOCAL_EMPLOYMENT_RECHECK"]
            if let employmentMode {
                guard employmentMode == "synthetic-ineligible", enabled == "1",
                      environment["PGDATABASE"] == "sauna_employment_worker_test"
                else { throw AuthenticationError.invalidInput }
            }
            // The disposable history database grants no inventory writes to the scheduler.
            guard !CustomerHistoryClient.isRequested(environment) || (enabled == "1" && expiryFacilityID == nil) else {
                throw AuthenticationError.invalidInput
            }
            // The history login could always accept cancellations. Reading alone must not turn that on.
            let cancellation = environment["SAUNA_LOCAL_CANCELLATION"]
            guard cancellation == nil || (cancellation == "1" && CustomerHistoryClient.isRequested(environment)) else {
                throw AuthenticationError.invalidInput
            }
            guard environment[CancellationReleaseClient.setting] == nil || cancellation == "1" else {
                throw AuthenticationError.invalidInput
            }
            if enabled == "1" {
                guard configuration.bindHost == "127.0.0.1" || configuration.bindHost == "::1" else { throw AuthenticationError.invalidInput }
                let database = try LocalDatabaseConfiguration(environment: environment)
                let client = database.makeClient()
                let assertions = try database.makeAssertionClient(
                    for: client, passwordFile: environment["SAUNA_ASSERTION_PASSWORD_FILE"],
                    runID: environment["SAUNA_ASSERTION_RUN_ID"]
                )
                let history = try database.makeHistoryClient(for: client, environment: environment)
                let release = try database.makeReleaseClient(environment: environment)
                let dedicated = assertions != nil || history != nil
                var localServices: [any Service] = []
                if !dedicated { localServices.append(client) }
                if let expiryFacilityID {
                    localServices.append(InventoryExpiryScheduler(
                        store: InventoryExpiryStore(client: client, facilityID: expiryFacilityID)
                    ))
                }
                if let release { localServices.append(CancellationReleaseScheduler(runner: release.runner)) }
                if employmentMode != nil {
                    // Limit synthetic outcomes before leasing; choosing an outcome
                    // after a global claim could delay checks for other enrollments.
                    localServices.append(WorkspaceEmploymentScheduler(
                        store: WorkspaceEmploymentStore(client: client),
                        scope: .synthetic,
                        verify: { _ in .ineligible }
                    ))
                }
                let lifetime = ServerConfiguration.parseCartQuoteLifetime(environment["SAUNA_CART_QUOTE_LIFETIME_SECONDS"])
                let holdLifetime = ServerConfiguration.parseInventoryHoldLifetime(environment["SAUNA_INVENTORY_HOLD_LIFETIME_SECONDS"])
                let app = try makeApplication(
                    configuration: configuration,
                    api: .init(authenticationClient: client, assertionClient: assertions, cartQuoteLifetimeSeconds: lifetime,
                               inventoryHoldLifetimeSeconds: holdLifetime, checkoutGateway: nil,
                               cancellationConnection: cancellation == nil ? nil : history?.connection,
                               reservationHistory: history?.connection,
                               // The disposable history database lets the ordinary login change no holds.
                               offersHoldCancellation: history == nil),
                    services: services + localServices, traceHTTP: tracing != nil
                )
                if dedicated {
                    // A server-start callback would race schedulers that also use the database.
                    try await withThrowingDiscardingTaskGroup { group in
                        group.addTask { await client.run() }
                        if let assertions { group.addTask { await assertions.pool.run() } }
                        if let history { group.addTask { await history.pool.run() } }
                        if let release { group.addTask { await release.pool.run() } }
                        defer { group.cancelAll() }
                        try await assertions?.verifyConnections()
                        try await history?.verifyConnections(acceptingCancellations: cancellation != nil)
                        try await release?.verifyConnection()
                        try await app.runService()
                    }
                } else {
                    try await app.runService()
                }
            } else {
                let app = try makeApplication(configuration: configuration, services: services, traceHTTP: tracing != nil)
                try await app.runService()
            }
        } catch let error as ServerConfiguration.ConfigurationError {
            FileHandle.standardError.write(Data((error.description + "\n").utf8))
            exit(EXIT_FAILURE)
        } catch {
            // Do not stringify arbitrary framework errors or dump environment values.
            FileHandle.standardError.write(Data("Sauna API failed to start or stopped unexpectedly.\n".utf8))
            exit(EXIT_FAILURE)
        }
    }
}
