import Foundation
import HTTPTypes
import SaunaAPIDatabase
import SaunaAPIIdentity
public import SaunaAPIContract

enum CancellationWire {
    static func identifier(_ value: String, application: Bool = false) throws -> UUID {
        guard value.utf8.count == 36, let id = UUID(uuidString: value),
              id.uuidString.utf8.elementsEqual(value.uppercased().utf8),
              !application || (id.uuid.6 >> 4 == 4 && id.uuid.8 & 0xc0 == 0x80) else {
            throw InventoryError.invalidInput
        }
        return id
    }

    static func minor(_ value: String) throws -> Int64 {
        guard (1...19).contains(value.utf8.count), let amount = Int64(value), amount >= 0,
              String(amount).utf8.elementsEqual(value.utf8) else { throw InventoryError.invalidInput }
        return amount
    }

    static func acceptedAt(_ microseconds: Int64) throws -> String {
        try timestamp(microseconds, includeFraction: true)
    }

    /// Reads back exactly what `acceptedAt` wrote, without passing the fraction through floating point.
    static func microseconds(_ value: String) throws -> Int64 {
        guard value.utf8.count == 27, let fraction = Int64(value.dropFirst(20).prefix(6)), fraction >= 0,
              let date = try? Date.ISO8601FormatStyle().parse(value.prefix(19) + "Z") else { throw InventoryError.invalidInput }
        let result = Int64(date.timeIntervalSince1970) * 1_000_000 + fraction
        guard (try? acceptedAt(result)) == value else { throw InventoryError.invalidInput }
        return result
    }

    static func firstUseAt(_ microseconds: Int64) throws -> String {
        guard microseconds.isMultiple(of: 60_000_000) else { throw InventoryError.unavailable }
        return try timestamp(microseconds, includeFraction: false)
    }

    private static func timestamp(_ microseconds: Int64, includeFraction: Bool) throws -> String {
        guard (-62_135_596_800_000_000..<253_402_300_800_000_000).contains(microseconds) else {
            throw InventoryError.unavailable
        }
        // Foundation's calendar cutover changes early dates. Keep PostgreSQL's
        // proleptic Gregorian dates and avoid rounding through floating point.
        var (seconds, fraction) = microseconds.quotientAndRemainder(dividingBy: 1_000_000)
        if fraction < 0 {
            seconds -= 1
            fraction += 1_000_000
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        formatter.gregorianStartDate = Date(timeIntervalSince1970: -62_135_596_801)
        let date = formatter.string(from: Date(timeIntervalSince1970: Double(seconds)))
        guard date.utf8.count == 19 else { throw InventoryError.unavailable }
        guard includeFraction else { return date + "Z" }
        let digits = String(fraction)
        return date + "." + String(repeating: "0", count: 6 - digits.count) + digits + "Z"
    }
}

extension ServiceAPI {
    private func cancellationContext(_ facility: UUID) async throws
        -> (FacilityService, CustomerCancellationConnection, String) {
        let (customer, context) = try customerCartService()
        guard let csrf = context.csrfToken else { throw AuthenticationError.rejected }
        guard let connection = cancellationConnection, connection.serves(facility) else {
            // Even when disabled, reject invalid sessions without looking up a reservation.
            guard let authenticationClient else { throw AuthenticationError.unavailable }
            let token = try context.token()
            try token.verifyCSRF(csrf)
            _ = try await SessionStore(client: authenticationClient, relyingParty: .customer).resolve(token: token)
            throw cancellationConnection == nil ? InventoryError.unavailable : InventoryError.notAvailable
        }
        return (customer, connection, csrf)
    }

    public func previewReservationCancellation(_ input: Operations.PreviewReservationCancellation.Input) async throws
        -> Operations.PreviewReservationCancellation.Output {
        do {
            let body: Components.Schemas.CancellationPreviewRequest
            switch input.body { case .json(let value): body = value }
            let facility = try CancellationWire.identifier(input.path.facilityID)
            let reservation = try CancellationWire.identifier(body.reservationID)
            let (customer, connection, csrf) = try await cancellationContext(facility)
            let offer = try await connection.preview(for: customer, facilityID: facility,
                reservationID: reservation, csrf: csrf)
            let rule: Components.Schemas.CancellationPreview.CustomerRulePayload = switch offer.rule {
            case .beforeStart: .beforeStart
            case .atLeast24HoursBefore: .atLeast24HoursBefore
            }
            let first = try CancellationWire.firstUseAt(offer.firstUseMicroseconds)
            return .ok(.init(headers: .init(cacheControl: "no-store"), body: .json(.init(
                currency: offer.amount.currency, feeMinor: String(offer.amount.feeMinor),
                refundMinor: String(offer.amount.refundMinor), customerRule: rule,
                firstUseAt: first
            ))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func requestReservationCancellation(_ input: Operations.RequestReservationCancellation.Input) async throws
        -> Operations.RequestReservationCancellation.Output {
        do {
            let body: Components.Schemas.CancellationRequest
            switch input.body { case .json(let value): body = value }
            let facility = try CancellationWire.identifier(input.path.facilityID)
            let reservation = try CancellationWire.identifier(body.reservationID)
            let key = try CancellationWire.identifier(input.headers.idempotencyKey, application: true)
            let confirmed = try CustomerCancellationConnection.Amount(currency: body.currency,
                feeMinor: CancellationWire.minor(body.feeMinor), refundMinor: CancellationWire.minor(body.refundMinor))
            let (customer, connection, csrf) = try await cancellationContext(facility)
            let result = try await connection.request(for: customer, facilityID: facility, reservationID: reservation,
                requestID: key, csrf: csrf, confirmed: confirmed)
            return try .ok(.init(headers: .init(cacheControl: "no-store"), body: .json(cancellationReceipt(result))))
        } catch { throw inventoryHTTPError(error) }
    }

    public func getReservationCancellationReceipt(_ input: Operations.GetReservationCancellationReceipt.Input) async throws
        -> Operations.GetReservationCancellationReceipt.Output {
        do {
            let body: Components.Schemas.CancellationReceiptRequest
            switch input.body { case .json(let value): body = value }
            let facility = try CancellationWire.identifier(input.path.facilityID)
            let reservation = try CancellationWire.identifier(body.reservationID)
            let key = try CancellationWire.identifier(body.requestID, application: true)
            let (customer, connection, csrf) = try await cancellationContext(facility)
            let result = try await connection.receipt(for: customer, facilityID: facility, reservationID: reservation,
                requestID: key, csrf: csrf)
            return try .ok(.init(headers: .init(cacheControl: "no-store"), body: .json(cancellationReceipt(result))))
        } catch { throw inventoryHTTPError(error) }
    }

    private func cancellationReceipt(_ result: CustomerCancellationConnection.Receipt) throws
        -> Components.Schemas.CancellationReceipt {
        try .init(currency: result.amount.currency, feeMinor: String(result.amount.feeMinor),
                  refundMinor: String(result.amount.refundMinor),
                  acceptedAt: CancellationWire.acceptedAt(result.acceptedMicroseconds))
    }
}
