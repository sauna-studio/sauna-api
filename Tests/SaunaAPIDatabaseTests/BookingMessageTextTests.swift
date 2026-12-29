import Foundation
import SaunaAPIDatabase
import Testing

struct BookingMessageTextTests {
    @Test func keepsOrdinaryTextAndLineBreaks() throws {
        let long = String(repeating: "川", count: 1000)
        for (raw, expected) in [("  タオルはありますか？\n", "タオルはありますか？"), ("一行目\r\n\r\n二行目", "一行目\n\n二行目"), (long, long),
                                ("👨‍👩‍👧 です", "👨‍👩‍👧 です"), ("か\u{3099}", "か\u{3099}"), ("https://example.invalid/<b>", "https://example.invalid/<b>")] {
            let text = try BookingMessageText(raw).text
            #expect(text.unicodeScalars.elementsEqual(expected.unicodeScalars))
        }
    }

    @Test func rejectsTextThatShowsNothingOrMisleads() {
        for raw in ["", " \n ", "\u{3000}", "\u{200B}\u{200D}", "\u{2800}", "\u{3164}", String(repeating: "川", count: 1001),
                    String(repeating: " ", count: 4000) + "川", "a\tb", "a\rb", "a\u{0}b", "a\u{85}b", "a\u{2028}b", "a\u{202E}b", "a\u{2066}b", "a\u{200F}b"] {
            #expect(throws: InventoryError.invalidInput) { try BookingMessageText(raw) }
        }
    }

    @Test func positionsStayWithinWhatTheDatabaseCompares() {
        for value in [Int64.min, -1, 0, 9_007_199_254_740_992, .max] {
            #expect(throws: InventoryError.invalidInput) { try StaffConversationCursor(microseconds: value, id: UUID()) }
        }
        #expect(throws: Never.self) { try StaffConversationCursor(microseconds: 9_007_199_254_740_991, id: UUID()) }
    }
}
