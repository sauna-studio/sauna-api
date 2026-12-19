import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import NIOCore
@testable import SaunaAPIDatabase
import SaunaAPIIdentity
@testable import SaunaAPIServer
import Synchronization
import Testing

// Apply a private sink to this real responder only. A global logging
// bootstrap would also affect unrelated requests and parallel suites.
private struct InspectedApplication<App: ApplicationProtocol>: ApplicationProtocol {
    let app: App
    let logger: Logger
    var responder: App.Responder { get async throws { try await app.responder } }
    var configuration: ApplicationConfiguration { app.configuration }
}

private final class DisclosureCheck: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private let markers: [String]
    private let result = Mutex((requests: 0, found: false))
    var description: String { "DisclosureCheck(<redacted>)" }
    var debugDescription: String { description }

    init(_ markers: [String]) { self.markers = markers.map { $0.lowercased() } }

    var detected: Bool { result.withLock { $0.found } }
    var requests: Int { result.withLock { $0.requests } }
    var logger: Logger { Logger(label: "CheckoutInspection") { _ in Handler(check: self) } }

    func containsPrivateValue(_ value: String) -> Bool {
        // Creation and refund UUIDs can be logged before a mock transport
        // first sees them. Detect the shape from the very first request.
        let text = value.lowercased()
        return markers.contains(where: { !$0.isEmpty && text.contains($0) })
            || text.range(of: #"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}"#, options: .regularExpression) != nil
    }

    func safeHeaders(_ fields: HTTPFields) -> Bool {
        fields[.cacheControl] == "no-store" && fields[.setCookie] == nil && fields[.location] == nil &&
            fields.allSatisfy { !containsPrivateValue($0.name.rawName) && !containsPrivateValue($0.value) }
    }

    private struct Handler: LogHandler {
        let check: DisclosureCheck
        var logLevel = Logger.Level.trace
        var metadataProvider: Logger.MetadataProvider?
        var metadata: Logger.Metadata = [:] {
            didSet {
                if oldValue["hb.request.id"] == nil && metadata["hb.request.id"] != nil {
                    check.result.withLock { $0.requests += 1 }
                }
            }
        }
        subscript(metadataKey key: String) -> Logger.Metadata.Value? {
            get { metadata[key] }
            set { metadata[key] = newValue }
        }

        func log(event: LogEvent) {
            // Never buffer messages, headers or error descriptions for
            // diagnostics. A test failure must only report a boolean.
            let fields = [event.message.description, event.source, event.file, event.function,
                          String(describing: metadata), String(describing: metadataProvider?.get()),
                          String(describing: event.metadata), event.error.map { String(describing: $0) } ?? "",
                          event.error.map { String(reflecting: $0) } ?? ""]
            if fields.contains(where: check.containsPrivateValue) {
                check.result.withLock { $0.found = true }
            }
        }
    }
}

struct CheckoutDiagnosticTests {
    private enum Failure: Error { case invalidResult }

    @Test func theSinkDetectsEachSourceIndependently() {
        struct Diagnostic: Error, CustomStringConvertible { let description: String }
        let marker = "synthetic-diagnostic-marker"
        let paths: [(inout Logger) -> Void] = [
            { $0.trace("\(marker)") },
            { $0[metadataKey: "context"] = .string(marker); $0.warning("failure") },
            { $0.error("failure", metadata: ["payload": .dictionary(["value": .string(marker)])]) },
            { $0.error("failure", error: Diagnostic(description: marker)) },
            { $0.info("\(UUID().uuidString.lowercased())") },
        ]
        for emit in paths {
            let check = DisclosureCheck([marker])
            var logger = check.logger
            logger.info("safe")
            let clean = !check.detected
            #expect(clean)
            emit(&logger)
            let detected = check.detected
            #expect(detected)
        }
        var headers: HTTPFields = [.cacheControl: "no-store"]
        let name = HTTPField.Name("X-Checkout-Test")!
        headers.append(HTTPField(name: name, value: "safe"))
        headers.append(HTTPField(name: name, value: marker))
        let detected = !DisclosureCheck([marker]).safeHeaders(headers)
        #expect(detected)
    }

    private func requireError(_ response: TestResponse, _ expected: HTTPResponse.Status,
                              check: DisclosureCheck) throws {
        let title: String
        switch expected.code {
        case 400: title = "Bad Request"
        case 409: title = "Conflict"
        case 503: title = "Service Unavailable"
        default: throw Failure.invalidResult
        }
        let fixed = #"{"type":"about:blank","title":"\#(title)","status":\#(expected.code)}"#
        guard response.status == expected, response.headers[.contentType] == "application/problem+json",
              check.safeHeaders(response.headers), response.body.readableBytesView.elementsEqual(fixed.utf8) else {
            throw Failure.invalidResult
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGDATABASE"] == "sauna_atlas_replay" &&
                   ProcessInfo.processInfo.environment["PGPORT"] == "55433" &&
                   ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil,
                   "Requires the isolated PostgreSQL integration fixture"))
    func errorsDoNotExposeCheckoutOrAuthenticationData() async throws {
        do {
            for expired in [false, true] {
                try await withCart(holdLifetime: 180) { fixture, client in
                    let booking = try await fixture.booking(client)
                    if expired { try await fixture.elapse(booking.holdID, pending: true) }
                    try await inspect(fixture, booking, expired: expired)
                }
            }
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw Failure.invalidResult
        }
    }

    private func inspect(_ fixture: CartFixture, _ booking: ReservationResponse, expired: Bool) async throws {
        let sessionID = "cs_test_monitorSession"
        let paymentID = "pi_monitorPayment"
        let session = StripeSessionFixture([.error(503), .session(.open)], id: sessionID, paymentID: paymentID)
        let event = CheckoutEventFixture(eventID: "evt_monitorEvent", sessionID: sessionID, paymentID: paymentID)
        let bytes = Data(event.json.utf8)
        let now: Int64 = 1_700_000_100
        let signature = CheckoutEventFixture.signature(for: bytes, at: now)
        let check = DisclosureCheck([
            "synthetic-payment-error", "synthetic-fragment", "checkout.stripe.com", sessionID,
            paymentID, event.eventID, String(signature.suffix(64)),
            fixture.base.customer.token.encoded, fixture.base.customer.session.csrfToken,
        ])
        let api = ServiceAPI(authenticationClient: fixture.base.pool, inventoryHoldLifetimeSeconds: 180,
                             checkoutGateway: try session.gateway())
        let webhook = try StripeCheckoutWebhook(client: fixture.base.pool,
            endpointKey: CheckoutEventFixture.testKey, currentTime: { now })
        let app = try makeApplication(configuration: .init(), api: api, checkoutWebhook: webhook)
        try await InspectedApplication(app: app, logger: check.logger).test(.live) { client in
            func requireRequest(_ previous: Int) throws {
                guard check.requests > previous, !check.detected else { throw Failure.invalidResult }
            }
            var previous = check.requests
            let tampered = #"{"reservationID":"\#(booking.reservationID)","totalMinor":1}"#
            let invalid = try await client.execute(uri: fixture.checkoutPath, method: .post, headers: fixture.headers,
                                                   body: .init(string: tampered))
            try requireError(invalid, .badRequest, check: check)
            try requireRequest(previous)
            guard await session.requests.isEmpty else { throw Failure.invalidResult }

            previous = check.requests
            let field = HTTPField.Name("Stripe-Signature")!
            let rejected = try await client.execute(uri: "/webhooks/stripe/checkout", method: .post,
                headers: [.contentType: "application/json", field: signature], body: .init(bytes: bytes + [0x20]))
            try requireError(rejected, .badRequest, check: check)
            try requireRequest(previous)
            try await fixture.checkReceipts(booking, count: 0)

            previous = check.requests
            let failed = try await fixture.checkout(client, booking)
            try requireError(failed, expired ? .conflict : .serviceUnavailable, check: check)
            try requireRequest(previous)
            if expired {
                guard await session.requests.isEmpty else { throw Failure.invalidResult }
                try await fixture.checkCheckout(booking, state: nil)
                return
            }
            guard await session.requests.count == 1 else { throw Failure.invalidResult }
            previous = check.requests
            let success = try await fixture.checkout(client, booking)
            try requireRequest(previous)
            let data = Data(success.body.readableBytesView)
            try rejectDuplicateJSONProperties(data)
            let body = try JSONSerialization.jsonObject(with: data) as? [String: String]
            let requests = await session.requests
            guard success.status == .ok, check.safeHeaders(success.headers),
                  body == ["reservationID": booking.reservationID.uuidString,
                           "checkoutURL": session.url, "expiresAt": booking.expiresAt],
                  requests.count == 2, requests.allSatisfy({ $0.method == .post }),
                  let key = requests[0].headers["Idempotency-Key"], UUID(uuidString: key) != nil,
                  requests[1].headers["Idempotency-Key"] == key else { throw Failure.invalidResult }
        }
        let privateValueLogged = check.detected
        #expect(!privateValueLogged)
    }
}
