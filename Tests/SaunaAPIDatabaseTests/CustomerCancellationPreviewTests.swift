import Testing
@testable import SaunaAPIDatabase

struct CustomerCancellationPreviewTests {
    private func preview(_ rule: String, fee: Int64 = 0, refund: Int64 = 1000, currency: String = "JPY",
                         start: Int64 = 4_102_444_800_000_000) throws -> CustomerCancellationPreview {
        try CustomerCancellationPreview(currency: currency, feeMinor: fee, refundMinor: refund,
                                        customerRule: rule, firstUseMicroseconds: start)
    }

    @Test func retainsTheExactAmountAndStartForEachAutomaticPolicy() throws {
        let old = try preview("before_start", refund: .max)
        #expect(old.rule == .beforeStart)
        #expect(old.amount == .calculated(currency: "JPY", feeMinor: 0, refundMinor: .max))
        let full = try preview("at_least_24_hours_before", start: -62_135_596_800_000_000)
        #expect(full.rule == .atLeast24HoursBefore)
        #expect(full.firstUseMicroseconds == -62_135_596_800_000_000)
        let kept = try preview("at_least_24_hours_before", fee: .max, refund: 0, start: 253_402_300_740_000_000)
        #expect(kept.amount == .calculated(currency: "JPY", feeMinor: .max, refundMinor: 0))
        #expect(kept.firstUseMicroseconds == 253_402_300_740_000_000)
        let redacted = String(describing: kept) == "CustomerCancellationPreview(<redacted>)"
            && String(reflecting: kept) == "CustomerCancellationPreview(<redacted>)"
        #expect(redacted)
    }

    @Test func rejectsAmountsThatCannotBeOfferedBeforeUse() {
        let automatic = "at_least_24_hours_before"
        for rule in ["manual_review", "before_start ", "unknown"] {
            #expect(throws: InventoryError.unavailable) { try preview(rule) }
        }
        #expect(throws: InventoryError.unavailable) { try preview("before_start", fee: 1000, refund: 0) }
        for (fee, refund) in [(Int64(0), Int64(0)), (1, 999), (0, -1), (-1, 0), (Int64.max, Int64.max)] {
            #expect(throws: InventoryError.unavailable) { try preview(automatic, fee: fee, refund: refund) }
        }
        for currency in ["jpy", "ＪＰＹ", "JPY "] {
            #expect(throws: InventoryError.unavailable) { try preview(automatic, currency: currency) }
        }
        for start: Int64 in [.min, -62_135_596_860_000_000, 1, 253_402_300_800_000_000, .max] {
            #expect(throws: InventoryError.unavailable) { try preview(automatic, start: start) }
        }
    }
}
