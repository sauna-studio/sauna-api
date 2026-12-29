import Foundation
import HTTPTypes
import HummingbirdTesting
import NIOCore
import SaunaAPIDatabase
import SaunaAPIIdentity
@testable import SaunaAPIServer
import Testing

struct CancellationWireTests {
    @Test func preservesEveryMicrosecondOfTheOriginalAcceptance() throws {
        for (instant, expected): (Int64, String) in [
            (-62_135_596_800_000_000, "0001-01-01T00:00:00.000000Z"),
            (-12_219_379_200_000_000, "1582-10-14T00:00:00.000000Z"),
            (-12_219_292_800_000_000, "1582-10-15T00:00:00.000000Z"),
            (-1_000_001, "1969-12-31T23:59:58.999999Z"),
            (-1, "1969-12-31T23:59:59.999999Z"),
            (0, "1970-01-01T00:00:00.000000Z"),
            (1, "1970-01-01T00:00:00.000001Z"),
            (999_999, "1970-01-01T00:00:00.999999Z"),
            (253_402_300_799_999_999, "9999-12-31T23:59:59.999999Z")
        ] {
            #expect(try CancellationWire.acceptedAt(instant) == expected)
        }
        for value: Int64 in [.min, -62_135_596_800_000_001, 253_402_300_800_000_000, .max] {
            #expect(throws: InventoryError.unavailable) { try CancellationWire.acceptedAt(value) }
        }
    }

    @Test func preservesTheGregorianDayAndWholeMinuteOfFirstUse() throws {
        #expect(try CancellationWire.firstUseAt(-62_135_596_800_000_000) == "0001-01-01T00:00:00Z")
        #expect(try CancellationWire.firstUseAt(-60_000_000) == "1969-12-31T23:59:00Z")
        #expect(try CancellationWire.firstUseAt(253_402_300_740_000_000) == "9999-12-31T23:59:00Z")
        #expect(throws: InventoryError.unavailable) { try CancellationWire.firstUseAt(1_000_000) }
    }

    @Test func decimalAmountsAreExactAndCanonical() throws {
        for value: Int64 in [0, 1, 9_007_199_254_740_993, .max] {
            #expect(try CancellationWire.minor(String(value)) == value)
        }
        for outOfRange in ["", "0.0", "00", "01", "-0", "-1", "+1", " 1", "1 ", "１", "1e1", "1\n",
                           "9223372036854775808", "10000000000000000000"] {
            #expect(throws: InventoryError.invalidInput) { try CancellationWire.minor(outOfRange) }
        }
    }

    @Test func onlyApplicationIDsRequireVersionFourAndTheRFCVariant() throws {
        let key = "abcdef12-1234-4567-b123-123456789abc"
        #expect(try CancellationWire.identifier(key.uppercased(), application: true) == UUID(uuidString: key))
        for other in ["abcdef12-1234-1567-b123-123456789abc", "abcdef12-1234-4567-7123-123456789abc",
                      "abcdef12-1234-4567-c123-123456789abc", "00000000-0000-0000-0000-000000000000"] {
            #expect(try CancellationWire.identifier(other) == UUID(uuidString: other))
            #expect(throws: InventoryError.invalidInput) { try CancellationWire.identifier(other, application: true) }
        }
        for bad in ["", "{\(key)}", key + "\n", key + "\u{0}", key.replacingOccurrences(of: "-", with: "")] {
            #expect(throws: InventoryError.invalidInput) { try CancellationWire.identifier(bad) }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil,
                   "Requires isolated PostgreSQL fixture database"))
    func noCancellationConnectionStillRequiresTheSessionAndCSRF() async throws {
        try await withCart { fixture, client in
            let path = "/facilities/\(fixture.facility)/reservation-cancellations"
            let booking = UUID(), application = UUID()
            for (suffix, payload) in [
                ("/preview", #"{"reservationID":"\#(booking)"}"#),
                ("", #"{"reservationID":"\#(booking)","currency":"JPY","feeMinor":"0","refundMinor":"1"}"#),
                ("/receipt", #"{"reservationID":"\#(booking)","requestID":"\#(application)"}"#)
            ] {
                var headers = fixture.headers
                if suffix.isEmpty {
                    headers[HTTPField.Name("Idempotency-Key")!] = application.uuidString
                    let invalid = payload.replacingOccurrences(of: "JPY", with: "jpy")
                    try await fixture.reject(client, .badRequest, uri: path, headers: headers, body: invalid)
                }
                try await fixture.reject(client, .serviceUnavailable, uri: path + suffix, headers: headers, body: payload)
                var invalid = headers
                invalid[cartCSRF] = fixture.base.staff.session.csrfToken
                try await fixture.reject(client, .unauthorized, uri: path + suffix, headers: invalid, body: payload)
                invalid = headers
                invalid[.cookie] = nil
                try await fixture.reject(client, .unauthorized, uri: path + suffix, headers: invalid, body: payload)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil,
                   "Requires isolated PostgreSQL fixture database"))
    func noCancellationConnectionStillChecksTheStaffMember() async throws {
        try await withCart { fixture, client in
            let booking = UUID(), application = UUID(), base = fixture.base
            func post(_ suffix: String, _ headers: HTTPFields, _ payload: String, site: UUID) async throws -> Int {
                try await client.execute(uri: "/staff/facilities/\(site)/reservation-cancellations" + suffix, method: .post,
                                         headers: headers, body: ByteBuffer(string: payload)).status.code
            }
            for (suffix, payload, staff) in [
                ("/preview", #"{"reservationID":"\#(booking)"}"#, 503),
                ("", #"{"reservationID":"\#(booking)","reason":"flood","currency":"JPY","refundMinor":"1"}"#, 404),
                ("/receipt", #"{"reservationID":"\#(booking)","requestID":"\#(application)"}"#, 503)
            ] {
                func headers(_ grant: SessionGrant) -> HTTPFields {
                    var result = base.headers(grant)
                    if suffix.isEmpty { result[HTTPField.Name("Idempotency-Key")!] = application.uuidString }
                    return result
                }
                let manager = headers(base.manager), site = fixture.facility
                var withoutCSRF = manager, withoutSession = manager
                withoutCSRF[cartCSRF] = nil
                withoutSession[.cookie] = nil
                for (fields, place, expected) in [
                    (manager, site, 503), (headers(base.staff), site, staff), (manager, UUID(), 404),
                    (withoutCSRF, site, 401), (withoutSession, site, 401)
                ] {
                    let status = try await post(suffix, fields, payload, site: place)
                    #expect(status == expected)
                }
            }
        }
    }
}
