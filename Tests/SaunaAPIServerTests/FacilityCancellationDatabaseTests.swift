import Foundation
import HTTPTypes
import HummingbirdTesting
import NIOCore
import PostgresNIO
@testable import SaunaAPIDatabase
@testable import SaunaAPIIdentity
@testable import SaunaAPIServer

private let applicationKey = HTTPField.Name("Idempotency-Key")!

private struct FacilityCancellationHTTP {
    // Synthetic people. The booking of each one has the same number.
    static let staff = 5, owner = 13, manager = 21, western = 18
    let fixture: CancellationScenarios
    let client: any TestClientProtocol
    let check: DisclosureCheck

    private func headers(_ person: Int, key: UUID? = nil) throws -> HTTPFields {
        let session = try fixture.staffToken(person)
        var fields: HTTPFields = [
            .origin: "http://localhost:5174", .cookie: "__Host-sauna-staff-session=" + session.encoded,
            cartCSRF: session.csrfToken, .contentType: "application/json",
        ]
        if let key { fields[applicationKey] = key.uuidString }
        return fields
    }

    private func preview(_ booking: Int) -> String { #"{"reservationID":"\#(fixture.id(1, booking))"}"# }

    private func request(_ booking: Int, reason: String = "flood", currency: String = "JPY", refund: String = "1000") -> String {
        #"{"reservationID":"\#(fixture.id(1, booking))","reason":"\#(reason)","currency":"\#(currency)","refundMinor":"\#(refund)"}"#
    }

    private func lookup(_ booking: Int) -> String {
        #"{"reservationID":"\#(fixture.id(1, booking))","requestID":"\#(fixture.id(3, booking))"}"#
    }

    @discardableResult
    private func send(_ suffix: String, _ fields: HTTPFields, _ payload: String, _ expected: HTTPResponse.Status = .ok,
                      site: UUID? = nil) async throws -> [String: String] {
        let count = check.requests
        let result = try await client.execute(uri: "/staff/facilities/\(site ?? fixture.east)/reservation-cancellations" + suffix,
            method: .post, headers: fields, body: ByteBuffer(string: payload))
        guard check.requests > count, !check.detected, check.safeHeaders(result.headers), result.status == expected else {
            throw LocalDatabaseError.unavailable
        }
        let bytes = Data(result.body.readableBytesView)
        guard let values = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { throw LocalDatabaseError.unavailable }
        guard expected == .ok else {
            guard result.headers[.contentType] == "application/problem+json", Set(values.keys) == ["type", "title", "status"] else {
                throw LocalDatabaseError.unavailable
            }
            return [:]
        }
        return values.mapValues { "\($0)" }
    }

    func rejectOthers() async throws {
        let booking = Self.owner, key = fixture.id(3, booking)
        for (suffix, body) in [("/preview", preview(booking)), ("", request(booking)), ("/receipt", lookup(booking))] {
            let useKey = suffix.isEmpty ? key : nil
            let valid = try headers(Self.manager, key: useKey)
            for field in [HTTPField.Name.cookie, cartCSRF] {
                var missing = valid
                missing[field] = nil
                try await send(suffix, missing, body, .unauthorized)
            }
            var invalid = valid
            invalid[cartCSRF] = try fixture.staffToken(Self.owner).csrfToken
            try await send(suffix, invalid, body, .unauthorized)
            invalid = valid
            invalid[.origin] = "http://localhost:5173"
            try await send(suffix, invalid, body, .forbidden)
            // The same person's customer session, and a person whose passkey was revoked.
            let customer = try fixture.token(Self.manager)
            invalid = valid
            invalid[.cookie] = "__Host-sauna-staff-session=" + customer.encoded
            invalid[cartCSRF] = customer.csrfToken
            try await send(suffix, invalid, body, .unauthorized)
            try await send(suffix, headers(10, key: useKey), body, .unauthorized)
            // No membership, a manager elsewhere, and a facility where the manager does not work.
            for outsider in [2, Self.western] { try await send(suffix, headers(outsider, key: useKey), body, .notFound) }
            try await send(suffix, valid, body, .notFound, site: fixture.west)
            // The member is known, but no protected connection serves that facility.
            try await send(suffix, headers(Self.western, key: useKey), body, .serviceUnavailable, site: fixture.west)
            try await send(suffix + "?extra=1", valid, body, .badRequest)
            try await send(suffix, valid, "{}", .badRequest)
            try await send(suffix, valid, String(body.dropLast()) + #","note":"private-test-marker"}"#, .badRequest)
            try await send(suffix, valid, String(body.dropLast()) + #","reservation\u0049D":"\#(fixture.id(1, 1))"}"#, .badRequest)
            if !suffix.isEmpty { try await send(suffix, headers(Self.manager, key: key), body, .badRequest) }
        }
        for suffix in ["/preview", "/receipt"] {
            let unknown = lookup(booking).replacing(fixture.id(1, booking).uuidString, with: UUID().uuidString)
            let body = suffix == "/preview" ? #"{"reservationID":"\#(UUID())"}"# : unknown
            try await send(suffix, headers(Self.manager), body, .notFound)
        }
        try await send("", headers(Self.manager, key: key), request(booking).replacing(fixture.id(1, booking).uuidString,
                                                                                    with: UUID().uuidString), .conflict)
        // A booking of the other facility.
        try await send("/preview", headers(Self.manager), preview(Self.western), .notFound)
        try await send("", headers(Self.manager, key: fixture.id(3, Self.western)), request(Self.western), .conflict)
        // Staff may look, but only an owner or manager decides.
        try await send("", headers(Self.staff, key: key), request(booking), .notFound)
        try await send("", headers(Self.manager), request(booking), .badRequest)
        for (reason, currency, refund) in [("storm", "JPY", "1000"), ("flood", "jpy", "1000"), ("flood", "JPY", "0"),
                                           ("flood", "JPY", "-1"), ("flood", "JPY", "01"), ("flood", "JPY", "9223372036854775808")] {
            try await send("", headers(Self.manager, key: key), request(booking, reason: reason, currency: currency, refund: refund), .badRequest)
        }
        for (currency, refund) in [("USD", "1000"), ("JPY", "999"), ("JPY", String(Int64.max))] {
            try await send("", headers(Self.manager, key: key), request(booking, currency: currency, refund: refund), .conflict)
        }
        var badKey = try headers(Self.manager, key: key)
        badKey[applicationKey] = "02000003-0000-1000-8000-000000000013"
        try await send("", badKey, request(booking), .badRequest)
        try await send("/receipt", headers(Self.manager), lookup(booking), .notFound)
    }

    /// Asks as the customer of the booking, whose terms return nothing within a day of the visit.
    private func customer(_ number: Int, _ suffix: String, _ payload: String) async throws -> (status: HTTPResponse.Status, body: [String: String]) {
        let session = try fixture.token(number), count = check.requests
        var fields: HTTPFields = [
            .origin: "http://localhost:5173", .cookie: "__Host-sauna-customer-session=" + session.encoded,
            cartCSRF: session.csrfToken, .contentType: "application/json",
        ]
        if suffix.isEmpty { fields[applicationKey] = UUID().uuidString }
        let result = try await client.execute(uri: "/facilities/\(fixture.east)/reservation-cancellations" + suffix,
                                              method: .post, headers: fields, body: ByteBuffer(string: payload))
        guard check.requests > count, !check.detected else { throw LocalDatabaseError.unavailable }
        let values = try JSONSerialization.jsonObject(with: Data(result.body.readableBytesView)) as? [String: Any] ?? [:]
        return (result.status, values.mapValues { "\($0)" })
    }

    /// Both amounts are right for the side that asks, so only the other acceptance can refuse one.
    func cancel(_ booking: Int, byFacility: Bool) async throws -> HTTPResponse.Status {
        guard byFacility else {
            let terms = #"{"reservationID":"\#(fixture.id(1, booking))","currency":"JPY","feeMinor":"1000","refundMinor":"0"}"#
            return try await customer(booking, "", terms).status
        }
        return try await client.execute(uri: "/staff/facilities/\(fixture.east)/reservation-cancellations", method: .post,
            headers: headers(Self.manager, key: fixture.id(3, booking)), body: ByteBuffer(string: request(booking))).status
    }

    func expectOpen(_ booking: Int) async throws {
        let offered = try await customer(booking, "/preview", preview(booking))
        let found = try await send("/preview", headers(Self.manager), preview(booking))
        guard offered.status == .ok, offered.body["refundMinor"] == "0", offered.body["feeMinor"] == "1000",
              found["state"] == "available", found["refundMinor"] == "1000" else { throw LocalDatabaseError.unavailable }
    }

    func expectAccepted(_ booking: Int, byFacility: Bool) async throws {
        let found = try await send("/preview", headers(Self.manager), preview(booking))
        guard found["state"] == "accepted", found["acceptedBy"] == (byFacility ? "facility" : "customer"),
              found["refundMinor"] == (byFacility ? "1000" : "0"),
              // The customer's lookup never returns a decision by the facility.
              try await customer(booking, "/receipt", lookup(booking)).status == .notFound else { throw LocalDatabaseError.unavailable }
    }

    func cancelAndReadBack() async throws {
        let booking = Self.owner, key = fixture.id(3, booking)
        for person in [Self.staff, Self.manager] {
            let found = try await send("/preview", headers(person), preview(booking))
            guard Set(found.keys) == ["state", "currency", "totalMinor", "refundMinor", "firstUseAt", "uncoveredAllocations"],
                  found["state"] == "available", found["currency"] == "JPY", found["totalMinor"] == "1000",
                  found["refundMinor"] == "1000", found["uncoveredAllocations"] == "2",
                  found["firstUseAt"]?.hasSuffix(":00.000000Z") == true else { throw LocalDatabaseError.unavailable }
        }
        let own = try await send("/preview", headers(Self.owner), preview(booking))
        guard own["state"] == "own_booking", own["refundMinor"] == nil, own["uncoveredAllocations"] == nil else {
            throw LocalDatabaseError.unavailable
        }
        try await send("", headers(Self.owner, key: key), request(booking), .conflict)

        let first = try await send("", headers(Self.manager, key: key), request(booking))
        guard Set(first.keys) == ["currency", "refundMinor", "reason", "acceptedAt"], first["currency"] == "JPY",
              first["refundMinor"] == "1000", first["reason"] == "flood" else { throw LocalDatabaseError.unavailable }
        guard try await send("", headers(Self.manager, key: key), request(booking)) == first else { throw LocalDatabaseError.unavailable }
        for person in [Self.staff, Self.owner, Self.manager] {
            guard try await send("/receipt", headers(person), lookup(booking)) == first else { throw LocalDatabaseError.unavailable }
        }
        // Now a record exists that these people must not see.
        for outsider in [2, Self.western] {
            try await send("/receipt", headers(outsider), lookup(booking), .notFound)
            try await send("/preview", headers(outsider), preview(booking), .notFound)
            try await send("", headers(outsider, key: key), request(booking), .notFound)
        }
        try await send("/receipt", headers(Self.manager), lookup(booking), .notFound, site: fixture.west)
        try await send("", headers(Self.staff, key: key), request(booking), .notFound)
        try await send("", headers(Self.owner, key: key), request(booking), .conflict)
        try await send("", headers(Self.manager, key: key), request(booking, reason: "weather"), .conflict)
        try await send("", headers(Self.manager, key: UUID()), request(booking), .conflict)
        let after = try await send("/preview", headers(Self.staff), preview(booking))
        guard after["state"] == "accepted", after["acceptedBy"] == "facility", after["acceptedAt"] == first["acceptedAt"],
              after["refundMinor"] == "1000", after["uncoveredAllocations"] == nil else { throw LocalDatabaseError.unavailable }

        // The customer had already cancelled these two, one of them without a refund.
        for (number, refund) in [(26, "1000"), (6, "0")] {
            let seen = try await send("/preview", headers(Self.manager), preview(number))
            guard seen["state"] == "accepted", seen["acceptedBy"] == "customer", seen["refundMinor"] == refund else {
                throw LocalDatabaseError.unavailable
            }
            try await send("/receipt", headers(Self.manager), lookup(number), .notFound)
            try await send("", headers(Self.manager, key: fixture.id(3, number)), request(number), .conflict)
        }
        // Never paid, expired without a payment, and a draft without items or an amount.
        for (number, state, total) in [("01", "unpaid", "1500"), ("02", "inactive", "1500"), ("99", "needs_review", "0")] {
            let seen = try await send("/preview", headers(Self.staff),
                                      #"{"reservationID":"03000001-0000-4000-8000-0000000000\#(number)"}"#)
            guard seen["state"] == state, seen["totalMinor"] == total, seen["refundMinor"] == nil,
                  (seen["firstUseAt"] == nil) == (number == "99") else { throw LocalDatabaseError.unavailable }
        }
        for (number, state) in [(7, "started"), (3, "needs_review"), (8, "needs_review")] {
            let seen = try await send("/preview", headers(Self.manager), preview(number))
            guard seen["state"] == state, seen["refundMinor"] == nil, seen["acceptedBy"] == nil else { throw LocalDatabaseError.unavailable }
            try await send("", headers(Self.manager, key: fixture.id(3, number)), request(number), .conflict)
        }
    }
}

extension CancellationScenarios {
    func staffToken(_ person: Int) throws -> AuthSessionToken {
        guard staffSessions.indices.contains(person - 1) else { throw LocalDatabaseError.invalidConfiguration }
        return staffSessions[person - 1]
    }

    private func facilityCounts() async throws -> (writes: Int64, reads: Int64) {
        for client in [writer, peer] {
            try await client.withConnection { connection in
                _ = try await CheckoutTransaction.query("SELECT pg_stat_force_next_flush()", on: connection)
            }
        }
        return try await peer.withConnection { connection in
            let rows = try await CheckoutTransaction.query("""
                SELECT coalesce(sum(calls) FILTER (WHERE funcname='facility_accept'),0)::bigint,
                       coalesce(sum(calls) FILTER (WHERE funcname='facility_outcome'),0)::bigint
                FROM pg_stat_user_functions WHERE schemaname='customer_cancellation'
                """, on: connection)
            guard rows.count == 1 else { throw LocalDatabaseError.unavailable }
            return try rows[0].decode((Int64, Int64).self)
        }
    }

    /// A lost reply must neither repeat the decision nor report a guess.
    private func verifyFacilityLoss(_ number: Int, at point: ConfirmationReplyLoss.Point) async throws {
        let session = try staffToken(21)
        let service = InventoryService(client: app, token: session, relyingParty: .staff)
        let before = try await facilityCounts()
        let loss = ConfirmationReplyLoss(point)
        let (original, closed) = try await writer.withConnection { connection in
            let pid = try await backend(connection)
            try await loss.arm(on: connection)
            return (pid, connection.closeFuture)
        }
        var receipt: FacilityCancellationReceipt?
        do {
            receipt = try await service.cancelBooking(facilityID: east, reservationID: id(1, number), requestID: id(3, number),
                reason: .weather, currency: "JPY", refundMinor: 1000, csrfToken: session.csrfToken,
                using: .init(client: writer, facilityID: east))
        } catch InventoryError.unavailable where point == .apply {}
        guard loss.didDrop, (receipt != nil) == (point == .commit) else { throw LocalDatabaseError.unavailable }
        try await closed.get()
        try await awaitDisconnect(original)
        let after = try await facilityCounts()
        guard after.writes - before.writes == 1, after.reads - before.reads == (point == .commit ? 1 : 0) else {
            throw LocalDatabaseError.unavailable
        }
        var saved: FacilityCancellationReceipt?
        do {
            saved = try await service.cancellationReceipt(facilityID: east, reservationID: id(1, number), requestID: id(3, number),
                csrfToken: session.csrfToken, using: .init(client: peer, facilityID: east))
        } catch InventoryError.notAvailable {}
        guard saved == receipt else { throw LocalDatabaseError.unavailable }
    }

    /// The protected functions must not rely on the check that the ordinary connection made earlier.
    private func verifyFacilityRevocation(_ number: Int) async throws {
        let session = try staffToken(21)
        let request = try await InventoryService(client: app, token: session, relyingParty: .staff)
            .cancellationRequest(facilityID: east, reservationID: id(1, number), deciding: true, csrfToken: session.csrfToken)
        guard String(describing: request) == "FacilityCancellationRequest(<redacted>)",
              String(reflecting: request) == "FacilityCancellationRequest(<redacted>)" else { throw LocalDatabaseError.unavailable }
        let store = CustomerCancellationStore(client: writer, facilityID: east)
        let decision = FacilityCancellationRequest.Decision(reason: .flood, currency: "JPY", refundMinor: 1000)
        guard try await store.preview(request) != nil else { throw LocalDatabaseError.unavailable }
        for revoked in [true, false] {
            let changed = try await app.withConnection { connection in
                try await CheckoutTransaction.query("UPDATE public.auth_sessions SET revoked_at=CASE WHEN \(revoked) THEN clock_timestamp() END WHERE token_hash=\(session.digest) RETURNING 1",
                                                    on: connection).count
            }
            guard changed == 1 else { throw LocalDatabaseError.unavailable }
            guard revoked else { return }
            guard try await store.preview(request) == nil, try await store.accept(request, id: id(3, number), decision) == nil,
                  try await store.outcome(request, id: id(3, number)) == nil else { throw LocalDatabaseError.unavailable }
        }
    }

    private func facilityHTTP(_ client: PostgresClient,
                              _ body: @escaping @Sendable (FacilityCancellationHTTP) async throws -> Void) async throws {
        let api = ServiceAPI(authenticationClient: app, checkoutGateway: nil,
                             cancellationConnection: .init(client: client, facilityID: east))
        let application = try makeApplication(configuration: .init(), api: api, traceHTTP: true)
        let check = DisclosureCheck((sessions + staffSessions).flatMap { [$0.encoded, $0.csrfToken] } +
            ["private-test-marker", "pi_accepted_", "cs_test_accepted_", "re_accepted_", "evt_accepted_", "refundMinor"])
        try await InspectedApplication(app: application, logger: check.logger).test(.live) { http in
            try await body(FacilityCancellationHTTP(fixture: self, client: http, check: check))
        }
        guard !check.detected, check.requests > 0 else { throw LocalDatabaseError.unavailable }
    }

    /// Two servers with their own database connections. Both requests wait for the same booking
    /// before either can continue, so the one that came first must win.
    private func verifyFacilityRace(_ number: Int, facilityFirst: Bool) async throws {
        let earlier = try await writer.withConnection { try await backend($0) }
        let later = try await peer.withConnection { try await backend($0) }
        try await facilityHTTP(writer) { first in
            try await facilityHTTP(peer) { second in
                try await first.expectOpen(number)
                let statuses = try await receiver.withConnection { connection in
                    _ = try await CheckoutTransaction.query("BEGIN", on: connection)
                    do {
                        let held = try await CheckoutTransaction.query("""
                            SELECT 1 FROM public.reservations WHERE facility_id=\(east) AND id=\(id(1, number)) FOR UPDATE
                            """, on: connection)
                        guard held.count == 1 else { throw LocalDatabaseError.unavailable }
                        func waiting(_ pid: Int32, for blockers: [Int32]) async throws {
                            let end = ContinuousClock.now.advanced(by: .seconds(4))
                            while try await CheckoutTransaction.query("SELECT 1 WHERE pg_blocking_pids(\(pid)) && \(blockers)",
                                                                      on: connection).isEmpty {
                                guard ContinuousClock.now < end else { throw LocalDatabaseError.unavailable }
                                try await Task.sleep(for: .milliseconds(20))
                            }
                        }
                        let own = try await CheckoutTransaction.query("SELECT pg_backend_pid()", on: connection)[0].decode(Int32.self)
                        async let winner = first.cancel(number, byFacility: facilityFirst)
                        try await waiting(earlier, for: [own])
                        async let loser = second.cancel(number, byFacility: !facilityFirst)
                        try await waiting(later, for: [own, earlier])
                        _ = try await CheckoutTransaction.query("COMMIT", on: connection)
                        return try await [winner, loser]
                    } catch {
                        _ = try? await connection.close()
                        throw error
                    }
                }
                guard statuses == [.ok, .conflict] else { throw LocalDatabaseError.unavailable }
                try await second.expectAccepted(number, byFacility: facilityFirst)
            }
        }
    }

    func verifyFacilityCancellationHTTP() async throws {
        try await verifyFacilityRevocation(9)
        try await facilityHTTP(writer) { http in
            try await http.rejectOthers()
            try await http.cancelAndReadBack()
        }
        try await verifyFacilityRace(29, facilityFirst: false)
        try await verifyFacilityRace(30, facilityFirst: true)
        try await verifyFacilityLoss(9, at: .apply)
        try await verifyFacilityLoss(9, at: .commit)
    }
}
