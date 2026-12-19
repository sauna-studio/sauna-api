import Foundation
@testable import SaunaAPIDatabase
import Testing

struct StripeRecoveryTests {
    private let creation = Date(timeIntervalSince1970: 2_000_000_000.9)
    private let path = StripeSessionFixture.sessions
    private let query = StripeSessionFixture.sessions + "?created%5Bgte%5D=2000000000&limit=10"

    private func recover(_ transport: StripeSessionFixture) async throws -> CheckoutSnapshot? {
        try await transport.gateway().recover(fixtureOrder(), createdAt: creation) {}
    }

    @Test func allPagesAreCheckedBeforeReadingTheOnlyMatch() async throws {
        let transport = StripeSessionFixture([
            .list([.other("cs_test_later", created: 2_000_000_901)], more: true),
            .list([.candidate(.open), .other("cs_test_cursor")], more: true),
            .list([.other("cs_test_tail")], padding: 262_144), .session(.paid),
        ])
        let match = try #require(try await recover(transport))
        guard case .paid(let payment, nil) = match.state else { Issue.record("Expected payment"); return }
        let correct = match.sessionID == transport.id && payment == transport.paymentID && match.order == fixtureOrder()
        #expect(correct)
        let requests = await transport.requests
        let exact = requests.map(\.path) == [query, query + "&starting_after=cs_test_later",
            query + "&starting_after=cs_test_cursor", path + "/" + transport.id]
        #expect(exact)
        let readOnly = requests.allSatisfy {
            $0.method == .get && $0.body.isEmpty && $0.headers == ["Stripe-Version": "2026-12-16.endive"]
        }
        #expect(readOnly)
    }

    @Test func noMatchRequiresACompleteSearchAndCannotCreateAnything() async throws {
        let transport = StripeSessionFixture([
            .list([.other("cs_test_abc")], more: true),
            .list([.candidate(.open)], replacing: StripeSessionFixture.knownReference, with: "another"),
            .list([]),
        ])
        for _ in 0..<2 {
            let missing = try await recover(transport) == nil
            #expect(missing)
        }
        let requests = await transport.requests
        #expect(requests.count == 3)
        let exact = requests.map(\.path) == [query, query + "&starting_after=cs_test_abc", query]
            && requests.allSatisfy { $0.method == .get }
        #expect(exact)
    }

    @Test func incompleteAmbiguousOrMalformedPagesNeverReachASingleSession() async throws {
        typealias Reply = StripeSessionFixture.Reply
        let first = Reply.list([.candidate(.open)], more: true)
        let oversized = (0...10).map { StripeSessionFixture.Listing.other("cs_test_\($0)") }
        let overBudget = [first] + (1...7).map { Reply.list([.other("cs_test_\($0)")], more: true) }
        let cases: [[Reply]] = [
            [first, .list([.candidate(.paid, id: "cs_test_second")], replacing: "3200", with: "3199")],
            [first, .list([.candidate(.open)])], [first, .error(429)], [first, .disconnected],
            [first, .list([])], [first, .list([], more: true)], [first, .list(oversized)],
            [.list([], padding: 262_145)],
            [first, .list([.other("cs_test_newer", created: 2_000_000_001)])],
            [first, .list([.other("cs_test_earlier", created: 1_999_999_999)])],
            [first, .list([.other("cs_test_abc&limit=100")], more: true)],
            [first, .list([.other("cs_live_abc")])], overBudget,
        ]
        for replies in cases {
            let transport = StripeSessionFixture(replies)
            await expectUnavailable { _ = try await recover(transport) }
            let requests = await transport.requests
            #expect(requests.count == replies.count)
            let listOnly = requests.allSatisfy { $0.method == .get && $0.path.hasPrefix(query) }
            #expect(listOnly)
        }
    }

    @Test func pageAndArrayFieldsMustBeUnambiguous() async throws {
        for (key, value) in [
            ("\"list\"", "\"other\""), ("\"/v1/checkout/sessions\"", "\"https://another.test/\""),
            ("\"has_more\":false", "\"has_more\":false,\"has_\\u006dore\":true"),
            ("\"has_more\":false", "\"has_more\":0"), ("\"livemode\":false", "\"livemode\":true"),
            ("\"checkout.session\"", "\"customer\""), ("\"open\"", "null"),
            ("\"unpaid\"", "\"unknown\""), ("\"client_reference_id\":", "\"ignored\":"),
            ("2000000000", "2e9"), ("2000000000", "2000000000.0"),
            ("2000000000", "2000000000.00000001"), ("2000000000", "2000000000,\"cr\\u0065ated\":2000000000"),
        ] {
            let transport = StripeSessionFixture([.list([.candidate(.open)], replacing: key, with: value)])
            await expectUnavailable { _ = try await recover(transport) }
            #expect(await transport.requests.count == 1)
        }
    }

    @Test func theLastAllowedPageCanCompleteTheSearch() async throws {
        let replies = (1...7).map { StripeSessionFixture.Reply.list([.other("cs_test_\($0)")], more: true) }
        let transport = StripeSessionFixture(replies + [.list([.candidate(.open)]), .session(.expired)])
        let match = try #require(try await recover(transport))
        guard case .expiredUnpaid = match.state else { Issue.record("Expected verified expiry"); return }
        #expect(await transport.requests.count == 9)
    }

    @Test func protectACompletionBeforeRejectingReorderingOrARepeatedID() async throws {
        let first = StripeSessionFixture.Reply.list([.candidate(.open)], more: true)
        let cases: [[StripeSessionFixture.Reply]] = [
            [first, .list([.candidate(.paid)])],
            [first, .list([.candidate(.paid, id: "cs_test_second")])],
            [.list([.other("cs_test_a"), .other("cs_test_a"), .candidate(.paid)])],
            [.list([.other("cs_test_a"), .candidate(.paid)], replacing: "\"created\":2000000000,\"expires_at\"",
                   with: "\"created\":2000000001,\"expires_at\"")],
            [.list([.candidate(.paid)], replacing: "\"complete\"", with: "null")],
            [.list([.candidate(.processing)], more: true), .list([.candidate(.paid)])],
        ]
        for replies in cases {
            let transport = StripeSessionFixture(replies)
            await #expect(throws: InventoryError.conflict) {
                _ = try await transport.gateway().recover(fixtureOrder(), createdAt: creation) {
                    throw InventoryError.conflict
                }
            }
        }
    }

    @Test func unrelatedLiveAndEarlierPaymentsCannotBlockThisOrder() async throws {
        let transport = StripeSessionFixture([
            .list([.candidate(.paid)], replacing: StripeSessionFixture.knownReference, with: "another"),
            .list([.candidate(.paid)], replacing: "\"livemode\":false", with: "\"livemode\":true"),
            .list([.candidate(.paid)], replacing: "2000000000", with: "1999999999"),
            .list([.candidate(.paid, id: "cs_live_other")]),
        ])
        let gateway = try transport.gateway()
        let other = try await gateway.recover(fixtureOrder(), createdAt: creation) { throw InventoryError.conflict }
        let missing = other == nil
        #expect(missing)
        for _ in 0..<3 {
            await expectUnavailable {
                _ = try await gateway.recover(fixtureOrder(), createdAt: creation) { throw InventoryError.conflict }
            }
        }
        #expect(await transport.requests.count == 4)
    }

    @Test func failureToProtectStopsBeforePaginationOrRevalidation() async throws {
        for more in [false, true] {
            let transport = StripeSessionFixture([.list([.candidate(.paid)], more: more)])
            let gateway = try transport.gateway()
            await #expect(throws: InventoryError.conflict) {
                _ = try await gateway.recover(fixtureOrder(), createdAt: creation) { throw InventoryError.conflict }
            }
            #expect(await transport.requests.count == 1)
        }
    }

    @Test func candidateMustPassAFreshReadWithSameIDOrderAndCreationSecond() async throws {
        let first = StripeSessionFixture.Reply.list([.candidate(.open, id: "cs_test_different")])
        let mismatch = StripeSessionFixture([first, .session(.expired)])
        await expectUnavailable { _ = try await recover(mismatch) }
        for response in [StripeSessionFixture.Reply.disconnected, .error(404),
            .session(.expired, replacing: "2000000000", with: "2000000001"),
            .session(.expired, replacing: "3200", with: "3199"),
            .session(.expired, replacing: "jpy", with: "usd"),
            .session(.expired, replacing: StripeSessionFixture.knownReference, with: "another")] {
            let transport = StripeSessionFixture([.list([.candidate(.open)]), response])
            await expectUnavailable { _ = try await recover(transport) }
            #expect(await transport.requests.count == 2)
        }
    }

    @Test func completedCheckoutNeverRegressesToAnUnpaidOpenOrExpiredSession() async throws {
        for observed in [StripeSessionFixture.Status.paid, .processing] {
            for stale in [StripeSessionFixture.Status.open, .expired] {
                let transport = StripeSessionFixture([.list([.candidate(observed)]), .session(stale)])
                let match = try #require(try await recover(transport))
                guard case .paymentUnresolved = match.state else { Issue.record("Lost completion signal"); return }
            }
        }
    }

    @Test func invalidClockAbortsBeforeDispatchAndCancellationStopsPagination() async throws {
        let transport = StripeSessionFixture([.list([.candidate(.open)], more: true), .cancelled])
        let gateway = try transport.gateway()
        for seconds in [Double.infinity, -.infinity, .nan, -1, 0, 2_000_000_900, 1e30] {
            await expectUnavailable {
                _ = try await gateway.recover(fixtureOrder(), createdAt: Date(timeIntervalSince1970: seconds)) {}
            }
        }
        #expect(await transport.requests.isEmpty)
        await #expect(throws: CancellationError.self) { _ = try await recover(transport) }
        #expect(await transport.requests.count == 2)
    }
}
