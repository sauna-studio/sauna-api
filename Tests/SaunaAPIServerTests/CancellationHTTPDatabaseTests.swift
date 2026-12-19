import Foundation
import HTTPTypes
import HummingbirdTesting
import NIOCore
import PostgresNIO
@testable import SaunaAPIDatabase
@testable import SaunaAPIIdentity
@testable import SaunaAPIServer

private let applicationKey = HTTPField.Name("Idempotency-Key")!

private struct CancellationHTTP {
    let fixture: CancellationScenarios
    let client: any TestClientProtocol
    let check: DisclosureCheck

    private func path(_ facility: UUID) -> String { "/facilities/\(facility)/reservation-cancellations" }

    private func headers(_ number: Int, key: UUID? = nil) throws -> HTTPFields {
        let auth = try fixture.token(number)
        var fields: HTTPFields = [
            .origin: "http://localhost:5173", .cookie: "__Host-sauna-customer-session=" + auth.encoded,
            cartCSRF: auth.csrfToken, .contentType: "application/json; charset=utf-8",
        ]
        if let key { fields[applicationKey] = key.uuidString }
        return fields
    }

    private func preview(_ reservation: UUID) -> String {
        #"{"reservationID":"\#(reservation)"}"#
    }

    private func request(_ reservation: UUID, currency: String = "JPY", fee: String = "0",
                         refund: String = "1000") -> String {
        #"{"reservationID":"\#(reservation)","currency":"\#(currency)","feeMinor":"\#(fee)","refundMinor":"\#(refund)"}"#
    }

    private func lookup(_ reservation: UUID, _ key: UUID) -> String {
        #"{"reservationID":"\#(reservation)","requestID":"\#(key)"}"#
    }

    @discardableResult
    private func send(_ suffix: String, _ fields: HTTPFields, _ payload: String, _ expected: HTTPResponse.Status,
                      site: UUID? = nil) async throws -> [String: String] {
        let count = check.requests
        let result = try await client.execute(uri: path(site ?? fixture.east) + suffix, method: .post,
            headers: fields, body: ByteBuffer(string: payload))
        guard check.requests > count, !check.detected, check.safeHeaders(result.headers), result.status == expected
        else { throw LocalDatabaseError.unavailable }
        if expected != .ok {
            let title: String = switch expected {
            case .badRequest: "Bad Request"
            case .unauthorized: "Unauthorized"
            case .forbidden: "Forbidden"
            case .notFound: "Not Found"
            case .conflict: "Conflict"
            case .contentTooLarge: "Payload Too Large"
            default: throw LocalDatabaseError.unavailable
            }
            let fixed = #"{"type":"about:blank","title":"\#(title)","status":\#(expected.code)}"#
            guard result.headers[.contentType] == "application/problem+json",
                  result.body.readableBytesView.elementsEqual(fixed.utf8) else { throw LocalDatabaseError.unavailable }
            return [:]
        }
        let bytes = Data(result.body.readableBytesView)
        try rejectDuplicateJSONProperties(bytes, maximumBytes: 1024)
        guard result.headers[.contentType]?.split(separator: ";").first == "application/json",
              let values = try JSONSerialization.jsonObject(with: bytes) as? [String: String] else {
            throw LocalDatabaseError.unavailable
        }
        return values
    }

    func rejectUnauthorizedRequests() async throws {
        let id = fixture.id(1, 26), key = fixture.id(3, 26)
        for (suffix, body) in [("/preview", preview(id)), ("", request(id)), ("/receipt", lookup(id, key))] {
            let useKey = suffix.isEmpty ? key : nil
            let valid = try headers(26, key: useKey)
            for field in [HTTPField.Name.cookie, cartCSRF] {
                var missing = valid
                missing[field] = nil
                try await send(suffix, missing, body, .unauthorized)
            }
            var invalid = valid
            invalid[cartCSRF] = try fixture.token(1).csrfToken
            try await send(suffix, invalid, body, .unauthorized)
            invalid = valid
            invalid[.origin] = "http://localhost:5174"
            try await send(suffix, invalid, body, .forbidden)
            for field in [HTTPField.Name.origin, cartCSRF, .cookie] {
                invalid = valid
                invalid.append(HTTPField(name: field, value: valid[field]!))
                try await send(suffix, invalid, body, field == .origin ? .forbidden : .badRequest)
            }
            for expired in [9, 10] {
                try await send(suffix, headers(expired, key: useKey), body, .unauthorized)
            }
            try await send(suffix, headers(2, key: useKey), body, .notFound)
            try await send(suffix, valid, body.replacingOccurrences(of: id.uuidString, with: UUID().uuidString), .notFound)
            try await send(suffix, valid, body, .notFound, site: fixture.west)
            try await send(suffix + "?extra=1", valid, body, .badRequest)
            try await send(suffix, valid, "", .badRequest)
            try await send(suffix, valid, "{}", .badRequest)
            try await send(suffix, valid, String(body.dropLast()) + #","reason":"private-test-marker"}"#, .badRequest)
            try await send(suffix, valid, String(body.dropLast()) + #","reservation\u0049D":"\#(id)"}"#, .badRequest)
            invalid = valid
            invalid[.contentEncoding] = "gzip"
            try await send(suffix, invalid, body, .badRequest)
            invalid = valid
            invalid[.contentType] = "application/json; charset=iso-8859-1"
            try await send(suffix, invalid, body, .badRequest)
            if !suffix.isEmpty {
                try await send(suffix, headers(26, key: key), body, .badRequest)
            }
        }
        try await send("/preview", headers(18), preview(fixture.id(1, 18)), .notFound, site: fixture.west)
        try await send("/preview", headers(26), String(repeating: " ", count: 131_073), .contentTooLarge)
    }

    func rejectInvalidTermsAndKeys() async throws {
        let id = fixture.id(1, 26), key = fixture.id(3, 26)
        let valid = try headers(26, key: key)
        try await send("", headers(26), request(id), .badRequest)
        for other in [key.uuidString, UUID().uuidString] {
            var duplicate = valid
            duplicate.append(HTTPField(name: applicationKey, value: other))
            try await send("", duplicate, request(id), .badRequest)
        }
        for value in [key.uuidString + "," + key.uuidString, "00000000-0000-0000-0000-000000000000",
                      "02000003-0000-1000-8000-000000000026", "02000003-0000-4000-7000-000000000026"] {
            var invalid = valid
            invalid[applicationKey] = value
            try await send("", invalid, request(id), .badRequest)
            let bad = lookup(id, key).replacingOccurrences(of: key.uuidString, with: value)
            try await send("/receipt", headers(26), bad, .badRequest)
        }
        let duplicate = String(request(id).dropLast()) + #","requestID":"\#(key)"}"#
        try await send("", valid, duplicate, .badRequest)
        for raw in ["00", "01", "+1", "-1", "1e3", "１０００", "1000\\n", "9223372036854775808"] {
            try await send("", valid, request(id, refund: raw), .badRequest)
        }
        for raw in ["null", "1000", "false"] {
            let bad = request(id).replacingOccurrences(of: #""1000""#, with: raw)
            try await send("", valid, bad, .badRequest)
        }
        try await send("", valid, request(id, currency: "jpy"), .badRequest)
        try await send("", valid, request(id, refund: "0"), .badRequest)
        try await send("", valid, request(id, fee: "1", refund: "999"), .badRequest)
        try await send("", valid, request(id, currency: "USD"), .conflict)
        try await send("", valid, request(id, refund: String(Int64.max)), .conflict)
        try await send("", valid, request(id, fee: "1000", refund: "0"), .conflict)
        try await send("/receipt", headers(26), lookup(id, key), .notFound)
        guard try await fixture.submit(26, .outcome) == nil else { throw LocalDatabaseError.unavailable }
    }

    private func acceptedAt(_ number: Int) async throws -> String {
        let session = try fixture.token(number)
        return try await fixture.peer.withConnection { connection in
            let rows = try await CheckoutTransaction.query("""
                SELECT to_char(accepted_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
                FROM customer_cancellation.outcome(\(fixture.east),\(fixture.id(1, number)),\(fixture.id(3, number)),
                    \(fixture.id(2, number)),\(session.digest))
                """, on: connection)
            guard rows.count == 1 else { throw LocalDatabaseError.unavailable }
            return try rows[0].decode(String.self)
        }
    }

    func confirmAndReadBack() async throws {
        let id = fixture.id(1, 26), key = fixture.id(3, 26)
        let offer = try await send("/preview", headers(26), preview(id), .ok)
        let firstUse: String = try await fixture.peer.withConnection { connection in
            let rows = try await CheckoutTransaction.query("""
                SELECT to_char(first_use AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS"Z"')
                FROM customer_cancellation.preview(\(fixture.east),\(id),\(fixture.id(2, 26)),\(fixture.token(26).digest))
                """, on: connection)
            guard rows.count == 1 else { throw LocalDatabaseError.unavailable }
            return try rows[0].decode(String.self)
        }
        guard offer == ["currency": "JPY", "feeMinor": "0", "refundMinor": "1000",
                        "firstUseAt": firstUse, "customerRule": "at_least_24_hours_before"] else {
            throw LocalDatabaseError.unavailable
        }
        let first = try await send("", headers(26, key: key), request(id), .ok)
        guard first["acceptedAt"] != nil else { throw LocalDatabaseError.unavailable }
        for number in [26, 6, 17] {
            let booking = fixture.id(1, number), application = fixture.id(3, number)
            let read = try headers(number), write = try headers(number, key: application)
            let fee = number == 6 ? "1000" : "0", refund = number == 6 ? "0" : "1000"
            let expected = ["currency": "JPY", "feeMinor": fee, "refundMinor": refund,
                            "acceptedAt": try await acceptedAt(number)]
            if number == 26, first != expected { throw LocalDatabaseError.unavailable }
            try await send("/preview", read, preview(booking), .conflict)
            try await send("", write, request(booking, fee: refund, refund: fee), .conflict)
            try await send("", headers(number, key: UUID()), request(booking, fee: fee, refund: refund), .conflict)
            try await send("/receipt", read, lookup(booking, fixture.id(3, 1)), .notFound)
            try await send("/receipt", headers(2), lookup(booking, application), .notFound)
            try await send("", headers(2, key: application), request(booking, fee: fee, refund: refund), .notFound)
            let receipt = try await send("/receipt", read, lookup(booking, application), .ok)
            let replay = try await send("", write, request(booking, fee: fee, refund: refund), .ok)
            guard receipt == expected, replay == expected else { throw LocalDatabaseError.unavailable }
        }
    }
}

extension CancellationScenarios {
    func verifyCancellationHTTP() async throws {
        let connection = CustomerCancellationConnection(client: writer, facilityID: east)
        guard String(describing: connection) == "CustomerCancellationConnection(<redacted>)",
              String(reflecting: connection) == "CustomerCancellationConnection(<redacted>)" else {
            throw LocalDatabaseError.unavailable
        }
        let api = ServiceAPI(authenticationClient: app, checkoutGateway: nil, cancellationConnection: connection)
        let application = try makeApplication(configuration: .init(), api: api, traceHTTP: true)
        let check = DisclosureCheck(sessions.flatMap { [$0.encoded, $0.csrfToken] } +
            ["private-test-marker", "pi_accepted_", "cs_test_accepted_", "re_accepted_", "evt_accepted_",
             "feeMinor", "refundMinor", String(Int64.max), "9223372036854775808"])
        try await InspectedApplication(app: application, logger: check.logger).test(.live) { client in
            let http = CancellationHTTP(fixture: self, client: client, check: check)
            try await http.rejectUnauthorizedRequests()
            try await http.rejectInvalidTermsAndKeys()
            try await http.confirmAndReadBack()
        }
        guard !check.detected, check.requests > 0 else { throw LocalDatabaseError.unavailable }
    }
}
