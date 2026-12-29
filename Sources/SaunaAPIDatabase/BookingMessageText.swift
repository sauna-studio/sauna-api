import Foundation

/// Plain text of one message. Show it as text, never as markup or links.
public struct BookingMessageText: Sendable, Equatable {
    public let text: String

    /// Trims the text, uses line feeds for line breaks and limits it to 1000 Unicode scalars like the database does.
    public init(_ text: String) throws {
        guard text.unicodeScalars.count <= 4000 else { throw InventoryError.invalidInput }
        let text = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.unicodeScalars.count <= 1000 else { throw InventoryError.invalidInput }
        var isVisible = false
        for scalar in text.unicodeScalars where scalar != "\n" {
            let properties = scalar.properties
            switch properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator, .surrogate: throw InventoryError.invalidInput
            // Joiners inside emoji are fine, but the direction of the text must not change.
            case .format: guard !properties.isBidiControl else { throw InventoryError.invalidInput }
            case .spaceSeparator: break
            default: if !properties.isDefaultIgnorableCodePoint, scalar != "\u{2800}" { isVisible = true }
            }
        }
        guard isVisible else { throw InventoryError.invalidInput }
        self.text = text
    }
}
