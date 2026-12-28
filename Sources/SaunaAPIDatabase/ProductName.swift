import Foundation

/// A product name that customers can read. It is copied into reservations and cannot be corrected there.
public struct ProductName: Sendable {
    public let text: String

    /// Trims and composes the text, then limits it to 200 Unicode scalars like the database does.
    public init(_ text: String) throws {
        guard text.unicodeScalars.count <= 200 else { throw InventoryError.invalidInput }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        let scalars = text.unicodeScalars
        guard scalars.count <= 200, scalars.contains(where: Self.isVisible), !scalars.contains(where: Self.isForbidden) else {
            throw InventoryError.invalidInput
        }
        self.text = text
    }

    private static func isForbidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        // Bidirectional controls reorder the text around the name.
        default: scalar.properties.isBidiControl
        }
    }

    /// Joiners and fillers take part in emoji and scripts, but show nothing on their own. The empty braille pattern is blank too.
    private static func isVisible(_ scalar: Unicode.Scalar) -> Bool {
        let properties = scalar.properties
        return !properties.isWhitespace && !properties.isDefaultIgnorableCodePoint && properties.generalCategory != .format && scalar != "\u{2800}"
    }
}
