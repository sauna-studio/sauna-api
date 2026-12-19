import Crypto
import Foundation

/// Verifies the delivery only. A retry can have a new signature and timestamp
/// for the same event, and neither identifies the time a payment succeeded.
struct SignedStripeDelivery: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Failure: Error, Equatable { case rejected }

    let body: Data
    let signedAt: Int64

    var description: String { "SignedStripeDelivery(<redacted>)" }
    var debugDescription: String { description }

    init(body: Data, signatureHeaders: [String], endpointKey: SymmetricKey, now: Int64) throws {
        guard !body.isEmpty, endpointKey.bitCount > 0, now > 0,
              signatureHeaders.count == 1, let field = signatureHeaders.first,
              field.utf8.prefix(8193).count <= 8192,
              field.utf8.allSatisfy({ (32...126).contains($0) || $0 == 9 }) else {
            throw Failure.rejected
        }

        var timestamp: Substring?
        var signatures: [Data] = []
        for element in field.split(separator: ",", omittingEmptySubsequences: false) {
            let pair = element.drop(while: { $0 == " " || $0 == "\t" })
                .split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, !pair[0].isEmpty,
                  !pair[0].contains(where: { $0.isWhitespace }) else { throw Failure.rejected }
            switch pair[0] {
            case "t":
                guard timestamp == nil else { throw Failure.rejected }
                timestamp = pair[1]
            case "v1":
                if let signature = Self.decodeSignature(pair[1]) { signatures.append(signature) }
            default:
                continue
            }
        }
        guard let timestamp, timestamp.first != "0", timestamp.utf8.allSatisfy({ (48...57).contains($0) }),
              let seconds = Int64(timestamp), seconds > 0, !signatures.isEmpty else { throw Failure.rejected }

        // Decoding and re-encoding JSON can change whitespace, escapes or Unicode.
        var mac = HMAC<SHA256>(key: endpointKey)
        mac.update(data: Data(timestamp.utf8))
        mac.update(data: Data([0x2E]))
        mac.update(data: body)
        let expected = mac.finalize()
        var matched = false
        for signature in signatures {
            // Swift Crypto's MAC comparison is constant time for equal sizes.
            // Keep checking every v1 during rotation, even after a match.
            if expected == signature { matched = true }
        }
        guard matched, (-300...300).contains(now - seconds) else { throw Failure.rejected }
        self.body = body
        self.signedAt = seconds
    }

    private static func decodeSignature(_ value: Substring) -> Data? {
        guard value.utf8.count == 64 else { return nil }
        var bytes = Data(capacity: 32)
        var digits = value.utf8.makeIterator()
        while let high = digits.next() {
            guard let low = digits.next(), let upper = nibble(high), let lower = nibble(low) else { return nil }
            bytes.append(upper << 4 | lower)
        }
        return bytes
    }

    private static func nibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }
}
