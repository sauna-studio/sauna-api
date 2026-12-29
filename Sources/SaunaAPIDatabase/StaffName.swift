import Foundation

/// What colleagues call a person at work. It need not be the legal name.
public struct StaffName: Sendable, Equatable {
    public let text: String

    /// Trims and composes the text, then limits it to 40 Unicode scalars like the database does.
    public init(_ text: String) throws {
        guard text.unicodeScalars.count <= 200 else { throw InventoryError.invalidInput }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard (1...40).contains(text.unicodeScalars.count) else { throw InventoryError.invalidInput }
        var previousIsVisible = false
        for scalar in text.unicodeScalars {
            let properties = scalar.properties
            // Variation selectors choose the form of a kanji, so names need them after a character.
            if properties.isVariationSelector {
                guard previousIsVisible else { throw InventoryError.invalidInput }
                previousIsVisible = false
                continue
            }
            // Anything else that shows nothing could make two names look the same.
            switch properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .unassigned: throw InventoryError.invalidInput
            default: guard !properties.isDefaultIgnorableCodePoint, scalar != "\u{2800}" else { throw InventoryError.invalidInput }
            }
            previousIsVisible = !properties.isWhitespace
        }
        self.text = text
    }
}
