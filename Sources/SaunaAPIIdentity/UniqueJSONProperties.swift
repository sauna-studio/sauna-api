package import Foundation

/// Foundation validates JSON syntax; this bounded companion rejects duplicate
/// object properties after decoding their escaped names with the same decoder.
/// It does not interpret authentication fields or replace JSONDecoder.
package func rejectDuplicateJSONProperties(
    _ data: Data, maximumBytes: Int = 65_536, unsignedIntegersAt paths: [[String]] = []
) throws {
    guard !data.isEmpty, data.count <= maximumBytes else { throw PasskeyVerificationError.invalidInput }
    _ = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    var scanner = UniqueJSONProperties(bytes: Array(data))
    try scanner.value(depth: 0, unsignedIntegersAt: paths.map { $0[...] })
    scanner.whitespace()
    guard scanner.position == scanner.bytes.count else { throw PasskeyVerificationError.rejected }
}

private struct UniqueJSONProperties {
    let bytes: [UInt8]
    var position = 0
    mutating func whitespace() {
        while position < bytes.count, [UInt8(0x20), 0x09, 0x0a, 0x0d].contains(bytes[position]) { position += 1 }
    }
    mutating func consume(_ byte: UInt8) throws {
        whitespace()
        guard position < bytes.count, bytes[position] == byte else { throw PasskeyVerificationError.rejected }
        position += 1
    }
    mutating func string() throws -> String {
        whitespace()
        let start = position
        try consume(0x22)
        var escaped = false
        while position < bytes.count {
            let byte = bytes[position]
            position += 1
            if escaped { escaped = false; continue }
            if byte == 0x5c { escaped = true; continue }
            if byte == 0x22 {
                return try JSONDecoder().decode(String.self, from: Data(bytes[start..<position]))
            }
        }
        throw PasskeyVerificationError.rejected
    }
    mutating func value(depth: Int, unsignedIntegersAt paths: [ArraySlice<String>] = []) throws {
        guard depth <= 16 else { throw PasskeyVerificationError.rejected }
        whitespace()
        guard position < bytes.count else { throw PasskeyVerificationError.rejected }
        // JSONDecoder may round a fractional literal through Double when decoding
        // an integer. Its enclosing object still checks the delimiter and type.
        if paths.contains(where: { $0.isEmpty }) {
            let start = position
            while position < bytes.count, (48...57).contains(bytes[position]) { position += 1 }
            guard position > start else { throw PasskeyVerificationError.rejected }
            return
        }
        switch bytes[position] {
        case 0x7b:
            try consume(0x7b)
            whitespace()
            if position < bytes.count, bytes[position] == 0x7d { position += 1; return }
            var keys = Set<String>()
            while true {
                let key = try string()
                guard keys.insert(key).inserted else { throw PasskeyVerificationError.rejected }
                try consume(0x3a)
                let nested = paths.compactMap { $0.first == key ? $0.dropFirst() : nil }
                try value(depth: depth + 1, unsignedIntegersAt: nested)
                whitespace()
                guard position < bytes.count else { throw PasskeyVerificationError.rejected }
                if bytes[position] == 0x7d { position += 1; return }
                try consume(0x2c)
            }
        case 0x5b:
            try consume(0x5b)
            whitespace()
            if position < bytes.count, bytes[position] == 0x5d { position += 1; return }
            while true {
                try value(depth: depth + 1, unsignedIntegersAt: paths)
                whitespace()
                guard position < bytes.count else { throw PasskeyVerificationError.rejected }
                if bytes[position] == 0x5d { position += 1; return }
                try consume(0x2c)
            }
        case 0x22:
            _ = try string()
        default:
            let start = position
            while position < bytes.count, ![UInt8(0x20), 0x09, 0x0a, 0x0d, 0x2c, 0x7d, 0x5d].contains(bytes[position]) { position += 1 }
            guard position > start else { throw PasskeyVerificationError.rejected }
        }
    }
}

package enum AuthenticationTransportBody {
    case empty, finish, revocationOptions, cartQuote, inventoryHold, reservation, checkout
    case cancellationPreview, cancellationRequest, cancellationReceipt, facilityCancellation, inventoryBlock, productPrice, productSchedule, productSettings
    case shiftRegistration, shiftChange, shiftCancellation, memberName
    case bookingMessage, bookingReply, bookingDismissal
    case refundResolution, seatRelease
}

private let conditionFields = ["capacity", "minimumDurationMinutes", "maximumDurationMinutes", "minimumNights", "maximumNights"]

package func validateAuthenticationTransportJSON(_ data: Data, shape: AuthenticationTransportBody) throws {
    let integers: [[String]] = switch shape {
    case .productPrice, .shiftChange, .shiftCancellation, .memberName, .refundResolution, .seatRelease: [["expectedRevision"]]
    case .bookingReply, .bookingDismissal: [["seenNumber"]]
    case .productSchedule: [["expectedRevision"], ["rule", "slotMinutes"], ["rule", "checkInMinute"], ["rule", "checkOutMinute"],
                            ["days", "opensMinute"], ["days", "closesMinute"]]
    case .productSettings: [["expectedRevision"], ["expectedSale", "priceRevision"], ["expectedSale", "scheduleRevision"]]
        + conditionFields.map { ["conditions", $0] }
    default: []
    }
    try rejectDuplicateJSONProperties(data, maximumBytes: 131_072, unsignedIntegersAt: integers)
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw PasskeyVerificationError.invalidInput
    }
    let allowed: Set<String>
    switch shape {
    case .cancellationPreview: allowed = ["reservationID"]
    case .cancellationRequest: allowed = ["reservationID", "currency", "feeMinor", "refundMinor"]
    case .cancellationReceipt: allowed = ["reservationID", "requestID"]
    case .facilityCancellation: allowed = ["reservationID", "reason", "currency", "refundMinor"]
    case .productPrice: allowed = ["unitPriceMinor", "expectedUnitPriceMinor", "expectedRevision"]
    case .productSchedule:
        // Codable would read null as omitted, and ignore hours that contradict a closed day.
        let rule: Set<String> = ["slotMinutes", "checkInMinute", "checkOutMinute"]
        if let value = object["rule"] {
            guard let value = value as? [String: Any], Set(value.keys).isSubset(of: rule) else { throw PasskeyVerificationError.invalidInput }
        }
        if let value = object["days"] {
            guard let days = value as? [[String: Any]], (1...366).contains(days.count), days.allSatisfy({
                Set($0.keys) == ($0["status"] as? String == "closed" ? ["day", "status"] : ["day", "status", "opensMinute", "closesMinute"])
            }) else { throw PasskeyVerificationError.invalidInput }
        }
        allowed = ["expectedRevision", "rule", "days"]
    case .productSettings:
        // Codable would read null as omitted.
        guard !object.values.contains(where: { $0 is NSNull }) else { throw PasskeyVerificationError.invalidInput }
        for (name, fields) in [("conditions", Set(conditionFields)), ("expectedSale", ["unitPriceMinor", "priceRevision", "scheduleRevision"])] {
            guard let value = object[name] else { continue }
            guard let value = value as? [String: Any], Set(value.keys) == fields else { throw PasskeyVerificationError.invalidInput }
        }
        allowed = ["expectedRevision", "name", "conditions", "published", "expectedSale"]
    case .inventoryBlock: allowed = ["scope", "resourceID", "startsAt", "endsAt", "reason"]
    case .shiftRegistration: allowed = ["personID", "kind", "leaveCategory", "startsAt", "endsAt"]
    case .shiftChange: allowed = ["expectedRevision", "leaveCategory", "startsAt", "endsAt"]
    case .shiftCancellation: allowed = ["expectedRevision"]
    case .memberName: allowed = ["expectedRevision", "name"]
    case .bookingMessage: allowed = ["text"]
    case .bookingReply: allowed = ["seenNumber", "text"]
    case .bookingDismissal: allowed = ["seenNumber"]
    case .seatRelease: allowed = ["reservationID", "expectedRevision"]
    case .refundResolution: allowed = ["reservationID", "expectedRevision", "problems", "outcome"]
    case .checkout: allowed = ["reservationID"]
    case .reservation: allowed = ["holdID"]
    case .inventoryHold: allowed = ["quoteID"]
    case .cartQuote:
        // Codable ignores extra keys. Reject client-supplied pricing even inside an individual line.
        let fields: Set<String> = ["productID", "startsAt", "endsAt", "tents"]
        guard let items = object["items"] as? [[String: Any]], (1...16).contains(items.count),
              items.allSatisfy({ Set($0.keys) == fields }) else { throw PasskeyVerificationError.invalidInput }
        allowed = ["people", "items"]
    case .empty: allowed = []
    case .finish: allowed = ["challengeID", "credentialJSON"]
    case .revocationOptions: allowed = ["credentialID"]
    }
    switch shape {
    case .cancellationPreview, .cancellationRequest, .cancellationReceipt, .facilityCancellation:
        guard Set(object.keys) == allowed, object.values.allSatisfy({ $0 is String }) else {
            throw PasskeyVerificationError.invalidInput
        }
    case .shiftChange:
        // Codable would read a null leaveCategory as an omitted one, which means work.
        guard Set(object.keys).isSubset(of: allowed), !object.values.contains(where: { $0 is NSNull }) else {
            throw PasskeyVerificationError.invalidInput
        }
    case .inventoryBlock, .shiftRegistration:
        // Codable would read a null resourceID or leaveCategory as an omitted one.
        guard Set(object.keys).isSubset(of: allowed), object.values.allSatisfy({ $0 is String }) else {
            throw PasskeyVerificationError.invalidInput
        }
    default:
        guard Set(object.keys).isSubset(of: allowed) else { throw PasskeyVerificationError.invalidInput }
    }
}
