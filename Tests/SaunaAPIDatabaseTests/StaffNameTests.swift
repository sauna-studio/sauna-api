import Foundation
import SaunaAPIDatabase
import Testing

struct StaffNameTests {
    @Test func acceptsWorkNamesAndTheChosenFormOfAKanji() throws {
        for (raw, expected) in [(" 佐藤 ", "佐藤"), ("鈴木（受付）", "鈴木（受付）"), ("O'Brien", "O'Brien"), ("か\u{3099}", "が"),
                                ("辻\u{E0100}", "辻\u{E0100}"), ("\u{3000}山田\u{3000}花子\n", "山田\u{3000}花子"),
                                (String(repeating: "川", count: 40), String(repeating: "川", count: 40))] {
            #expect(try StaffName(raw).text == expected)
        }
    }

    @Test func rejectsTextThatIsEmptyTooLongOrNotVisible() {
        for raw in ["", "  ", "\u{3000}", String(repeating: "川", count: 41), "佐\n藤", "佐\u{0}藤", "佐\u{200B}藤", "佐\u{200D}藤",
                    "\u{202E}佐藤", "佐\u{2066}藤", "\u{E0100}", "佐藤\u{3164}", "\u{2800}", "佐\u{FE0F}\u{FE0F}藤", "佐\u{2028}藤"] {
            #expect(throws: InventoryError.invalidInput) { try StaffName(raw) }
        }
    }

    @Test func aPositionOutsideTheStoredDatesIsRefusedBeforeItReachesTheDatabase() throws {
        for seconds in [946_684_800, 4_102_444_800, 253_402_300_740.0] {
            #expect(try StaffShiftCursor(startsAt: Date(timeIntervalSince1970: seconds), id: UUID()).startsAt.timeIntervalSince1970 == seconds)
        }
        for seconds in [1e20, -1e20, .infinity, -.infinity, .nan, 946_684_740, 253_402_300_800, 4_102_444_801] {
            #expect(throws: InventoryError.invalidInput) { try StaffShiftCursor(startsAt: Date(timeIntervalSince1970: seconds), id: UUID()) }
        }
    }

    @Test func limitsTheLengthOfWorkAndLeaveInWholeMinutes() throws {
        let start = Date(timeIntervalSince1970: 4_102_444_800)
        func plan(_ minutes: Double, _ category: StaffLeaveCategory? = nil, offset: Double = 0) throws -> StaffShiftPlan {
            try .init(interval: .init(startsAt: start + offset, endsAt: start + offset + minutes * 60), leaveCategory: category)
        }
        for (minutes, category) in [(1.0, nil), (1440, nil), (93 * 1440, .paid)] as [(Double, StaffLeaveCategory?)] {
            #expect(try plan(minutes, category).leaveCategory == category)
        }
        for (minutes, category, offset) in [(1441.0, nil, 0.0), (93 * 1440 + 1, .paid, 0), (1.5, nil, 0), (60, nil, 1),
                                            (60, nil, -4_000_000_000)] as [(Double, StaffLeaveCategory?, Double)] {
            #expect(throws: InventoryError.invalidInput) { try plan(minutes, category, offset: offset) }
        }
    }
}
