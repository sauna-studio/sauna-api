import SaunaAPIDatabase
import Testing

struct ProductNameTests {
    @Test(arguments: [("  川辺のサウナ\n", "川辺のサウナ"), ("e\u{301}", "\u{e9}"), ("👨‍👩‍👧 サウナ", "👨‍👩‍👧 サウナ"),
                      (String(repeating: "サ", count: 200), String(repeating: "サ", count: 200)), ("'; DROP TABLE products; --", "'; DROP TABLE products; --")])
    func readableNamesAreTrimmedAndComposed(input: String, stored: String) throws {
        let text = try ProductName(input).text
        // String equality would not tell composed from decomposed text.
        #expect(Array(text.unicodeScalars) == Array(stored.unicodeScalars))
    }

    @Test(arguments: ["", " \t\n", "a\nb", "a\u{2028}b", "a\0b", "a\u{85}b", "\u{202E}abc", "abc\u{2066}", "abc\u{200F}", "\u{FEFF}", "\u{200B}\u{200D}", "\u{3164}", "\u{2800}",
                      "\u{3000}", String(repeating: "a", count: 201), String(repeating: "a", count: 200) + " "])
    func namesThatCustomersCannotReadAreRefused(input: String) {
        #expect(throws: InventoryError.invalidInput) { try ProductName(input) }
    }
}
