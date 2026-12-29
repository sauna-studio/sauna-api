import Foundation
import HTTPTypes
import HummingbirdTesting
import NIOCore
import PostgresNIO
import SaunaAPIDatabase
import SaunaAPIIdentity
@testable import SaunaAPIServer
import Testing

private let requestKey = HTTPField.Name("Idempotency-Key")!
private let csrfField = HTTPField.Name("X-Sauna-CSRF")!

private struct Message: Decodable, Equatable {
    let number: Int
    let from, text, sentAt: String
    let senderID: UUID?
    let senderName: String?
}
private struct Conversation: Decodable, Equatable {
    let reservationID: UUID
    let status, startsAt, endsAt: String
    let products: [String]
    let lastNumber: Int
    let lastMessageAt: String?
    let waiting: Bool
}
private struct MessagePage: Decodable {
    let conversation: Conversation?
    let messages: [Message]
    let more: Bool
}
private struct ConversationPage: Decodable {
    struct Position: Decodable { let after: UUID; let afterMessageAt: String }
    let conversations: [Conversation]
    let next: Position?
}
private struct Receipt: Decodable { let number: Int }

private func text(_ value: String) -> String { #"{"text":"\#(value)"}"# }
private func reply(_ value: String, seen: String) -> String { #"{"seenNumber":\#(seen),"text":"\#(value)"}"# }

private struct ChatHTTP: Sendable {
    let cart: CartFixture
    let client: any TestClientProtocol
    let booking: UUID
    var base: FacilityHTTPFixture { cart.base }
    var customerPath: String { "/facilities/\(cart.facility)/reservations/\(booking)/messages" }
    var staffPath: String { "/staff" + customerPath }
    var listPath: String { "/staff/facilities/\(cart.facility)/conversations" }

    func send(_ method: HTTPRequest.Method, _ uri: String, _ body: String? = nil, headers: HTTPFields, key: String? = nil,
              csrf: Bool = true) async throws -> TestResponse {
        var fields = headers
        if let key { fields[requestKey] = key }
        if method == .get || !csrf { fields[csrfField] = nil }
        return try await client.execute(uri: uri, method: method, headers: fields, body: body.map { ByteBuffer(string: $0) })
    }

    func ask(_ value: String, key: String = UUID().uuidString) async throws -> TestResponse {
        try await send(.post, customerPath, text(value), headers: cart.headers, key: key)
    }

    func answer(_ value: String, seen: Int, key: String = UUID().uuidString, as grant: SessionGrant? = nil) async throws -> TestResponse {
        try await send(.post, staffPath, reply(value, seen: "\(seen)"), headers: base.headers(grant ?? base.staff), key: key)
    }

    func object(_ response: TestResponse) throws -> [String: Any] {
        let status = response.status.code
        try #require(status == 200, "Message HTTP status \(status)")
        #expect(response.headers[.cacheControl] == "no-store")
        return try #require(JSONSerialization.jsonObject(with: Data(response.body.readableBytesView)) as? [String: Any])
    }

    func decode<Value: Decodable>(_ response: TestResponse, as type: Value.Type = Value.self) throws -> Value {
        _ = try object(response)
        return try JSONDecoder().decode(type, from: Data(response.body.readableBytesView))
    }

    func stored() async throws -> Int {
        var result = -1
        for try await value in try await base.pool.query("SELECT count(*) FROM public.booking_messages WHERE facility_id=\(cart.facility)").decode(Int.self) { result = value }
        return result
    }
}

private func withChat(_ body: @escaping @Sendable (ChatHTTP) async throws -> Void) async throws {
    try await withCart(holdLifetime: 180) { cart, client in
        let hold = try await cart.hold(client)
        let booking = try await decodeReservation(cart.reserve(client, hold.holdID)).reservationID
        try await body(.init(cart: cart, client: client, booking: booking))
    }
}

struct MessageInstantTests {
    @Test func aPositionReadsBackToTheSameMicrosecondAndNothingElse() throws {
        for value: Int64 in [1, 999_999, 1_798_534_676_039_999, 4_102_444_799_999_990, 9_007_199_254_740_991] {
            #expect(try CancellationWire.microseconds(CancellationWire.acceptedAt(value)) == value)
        }
        for value in ["", "2100-01-01T00:00:00Z", "2100-01-01T00:00:00.12345Z", "2100-02-30T00:00:00.123456Z", "2100-01-01T00:00:00.-12345Z",
                      "2100-01-01T00:00:00.+12345Z", "2100-01-01 00:00:00.123456Z", "2100-01-01T00:00:00,123456Z", "2100-01-01T00:00:00.123456z",
                      "0000-01-01T00:00:00.000000Z", "0000-12-31T23:59:59.999999Z"] {
            #expect(throws: InventoryError.invalidInput) { try CancellationWire.microseconds(value) }
        }
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
struct BookingMessageHTTPTests {
    @Test func bothSidesWriteAndOnlyStaffSeeWhoAnswered() async throws {
        try await withChat { f in
            let empty: MessagePage = try f.decode(await f.send(.get, f.staffPath, headers: f.base.headers(f.base.staff)))
            #expect(empty.messages.isEmpty && !empty.more && empty.conversation?.lastNumber == 0 && empty.conversation?.lastMessageAt == nil)
            let key = UUID().uuidString
            let asked: Receipt = try f.decode(await f.ask(#"  一行目\r\n二行目 "#, key: key))
            let again: Receipt = try f.decode(await f.ask(#"一行目\n二行目"#, key: key))
            #expect(asked.number == 1 && again.number == 1)
            checkFailure(try await f.ask("別", key: key), .conflict)
            let answered: Receipt = try f.decode(await f.answer("はい", seen: 1))
            #expect(answered.number == 2)

            // The exact keys matter more than the decoded values here.
            let customer = try f.object(await f.send(.get, f.customerPath, headers: f.cart.headers))
            #expect(Set(customer.keys) == ["messages", "more"])
            let messages = try #require(customer["messages"] as? [[String: Any]])
            #expect(messages.map { Set($0.keys) } == [["number", "from", "text", "sentAt"], ["number", "from", "text", "sentAt"]])
            #expect(messages.map { $0["from"] as? String } == ["facility", "customer"])
            #expect(messages.map { $0["text"] as? String } == ["はい", "一行目\n二行目"])

            let response = try await f.send(.get, f.staffPath, headers: f.base.headers(f.base.manager))
            let staff: MessagePage = try f.decode(response)
            #expect(staff.messages.map(\.senderID) == [f.base.staff.session.subject.userID, nil])
            let raw = String(decoding: response.body.readableBytesView, as: UTF8.self).lowercased()
            let hidden = !raw.contains(f.base.customer.session.subject.userID.uuidString.lowercased())
            #expect(hidden)
            let conversation = try #require(staff.conversation)
            #expect(conversation.reservationID == f.booking && conversation.status == "pending_payment" && !conversation.waiting)
            #expect(conversation.products == ["Synthetic overnight tent", "Synthetic shared sauna"] && conversation.lastNumber == 2)
            #expect(conversation.startsAt == "2100-01-01T06:00:00.000000Z" && conversation.endsAt == "2100-01-03T01:00:00.000000Z")
            #expect(conversation.lastMessageAt == staff.messages[0].sentAt && conversation.lastMessageAt?.utf8.count == 27)

            _ = try f.object(await f.ask("追加"))
            let newer: MessagePage = try f.decode(await f.send(.get, f.customerPath + "?after=1&limit=1", headers: f.cart.headers))
            #expect(newer.messages.map(\.number) == [2] && newer.more)
            let older: MessagePage = try f.decode(await f.send(.get, f.staffPath + "?before=3&limit=5", headers: f.base.headers(f.base.staff)))
            #expect(older.messages.map(\.number) == [2, 1] && !older.more)
        }
    }

    @Test func theListContinuesFromItsPositionAndDismissalEndsTheWait() async throws {
        try await withChat { f in
            let staff = f.base.headers(f.base.staff)
            _ = try f.object(await f.ask("質問"))
            let page: ConversationPage = try f.decode(await f.send(.get, f.listPath + "?waiting=true&limit=1", headers: staff))
            #expect(page.conversations.map(\.reservationID) == [f.booking] && page.conversations[0].waiting && page.next == nil)
            let last = try #require(page.conversations[0].lastMessageAt)
            let position = "?after=\(f.booking)&afterMessageAt=\(last)"
            let after: ConversationPage = try f.decode(await f.send(.get, f.listPath + position, headers: staff))
            #expect(after.conversations.isEmpty)
            // One microsecond later than the conversation, it is still to come.
            let later = try CancellationWire.acceptedAt(CancellationWire.microseconds(last) + 1)
            let before: ConversationPage = try f.decode(await f.send(.get, f.listPath + "?after=\(f.booking)&afterMessageAt=\(later)", headers: staff))
            #expect(before.conversations.count == 1)

            // A second conversation, one page each. The returned position leads to the older one exactly once.
            let quiet = try await f.cart.copyBooking(f.booking)
            let quietPath = "/staff/facilities/\(f.cart.facility)/reservations/\(quiet)/messages"
            checkFailure(try await f.send(.post, quietPath + "/dismiss", #"{"seenNumber":1}"#, headers: staff), .badRequest)
            _ = try f.object(await f.send(.post, quietPath, reply("ご案内", seen: "0"), headers: staff, key: UUID().uuidString))
            let first: ConversationPage = try f.decode(await f.send(.get, f.listPath + "?limit=1", headers: staff))
            let next = try #require(first.next)
            #expect(first.conversations.map(\.reservationID) == [quiet] && next.after == quiet && next.afterMessageAt == first.conversations[0].lastMessageAt)
            let second: ConversationPage = try f.decode(await f.send(.get, f.listPath + "?limit=1&after=\(next.after)&afterMessageAt=\(next.afterMessageAt)", headers: staff))
            #expect(second.conversations.map(\.reservationID) == [f.booking] && second.next == nil)

            let path = f.staffPath + "/dismiss"
            checkFailure(try await f.send(.post, path, #"{"seenNumber":2}"#, headers: staff), .badRequest)
            let dismissed: Conversation = try f.decode(await f.send(.post, path, #"{"seenNumber":1}"#, headers: staff))
            #expect(!dismissed.waiting && dismissed.lastNumber == 1)
            let waiting: ConversationPage = try f.decode(await f.send(.get, f.listPath + "?waiting=true", headers: staff))
            #expect(waiting.conversations.isEmpty)
            let all: ConversationPage = try f.decode(await f.send(.get, f.listPath, headers: staff))
            #expect(all.conversations.map(\.reservationID) == [quiet, f.booking] && all.conversations[1] == dismissed)
        }
    }

    @Test func accessAndTransportRulesHoldOnBothSides() async throws {
        try await withChat { f in
            let staff = f.base.headers(f.base.staff), other = f.base.headers(f.base.owner), customer = f.cart.headers
            _ = try f.object(await f.ask("最初"))
            for path in [f.listPath, f.staffPath] { checkFailure(try await f.send(.get, path, headers: other), .notFound) }
            checkFailure(try await f.answer("別施設", seen: 1, as: f.base.owner), .notFound)
            checkFailure(try await f.send(.post, f.staffPath + "/dismiss", #"{"seenNumber":1}"#, headers: other), .notFound)
            let unknown = "/facilities/\(f.cart.facility)/reservations/\(UUID())/messages"
            checkFailure(try await f.send(.get, unknown, headers: customer), .notFound)
            checkFailure(try await f.send(.post, unknown, text("a"), headers: customer, key: UUID().uuidString), .notFound)
            // Each side only with its own origin and session.
            checkFailure(try await f.send(.get, f.customerPath, headers: staff), .forbidden)
            for path in [f.listPath, f.staffPath] { checkFailure(try await f.send(.get, path, headers: customer), .forbidden) }
            var signedOut = customer
            signedOut[.cookie] = nil
            checkFailure(try await f.send(.get, f.customerPath, headers: signedOut), .unauthorized)

            let key = UUID().uuidString
            for (path, body, headers) in [(f.customerPath, text("a"), customer), (f.staffPath, reply("a", seen: "1"), staff)] {
                checkFailure(try await f.send(.post, path, body, headers: headers, key: key, csrf: false), .unauthorized)
                checkFailure(try await f.send(.post, path, body, headers: headers), .badRequest)
                checkFailure(try await f.send(.post, path, body, headers: headers, key: "1"), .badRequest)
                checkFailure(try await f.send(.post, path + "?draft=1", body, headers: headers, key: key), .badRequest)
                checkFailure(try await f.send(.post, path, nil, headers: headers, key: key), .badRequest)
                checkFailure(try await f.send(.get, path, headers: headers, key: key), .badRequest)
                for query in ["limit=0", "limit=51", "before=-1", "after=x", "before=3&after=1", "after=1&after=2", "from=customer"] {
                    checkFailure(try await f.send(.get, path + "?" + query, headers: headers), .badRequest)
                }
            }
            for body in [#"{"text":" \n "}"#, #"{"text":"a\tb"}"#, #"{"text":"\u202Ea"}"#, #"{"text":"\u0000"}"#, #"{"text":null}"#, #"{"text":1}"#, "{}",
                         #"{"text":"a","text":"b"}"#, #"{"text":"a","seenNumber":1}"#, #"{"text":"a","html":"b"}"#, text(String(repeating: "a", count: 1001))] {
                checkFailure(try await f.send(.post, f.customerPath, body, headers: customer, key: key), .badRequest)
            }
            for body in [text("a"), reply("a", seen: "1.0"), reply("a", seen: "-1"), reply("a", seen: "2"), reply("a", seen: "null"), reply("a", seen: "2147483648"),
                         #"{"seenNumber":1,"seenNumber":1,"text":"a"}"#, #"{"seenNumber":1,"text":"a","senderID":"\#(UUID())"}"#] {
                checkFailure(try await f.send(.post, f.staffPath, body, headers: staff, key: key), .badRequest)
            }
            let dismissal = f.staffPath + "/dismiss"
            checkFailure(try await f.send(.post, dismissal, #"{"seenNumber":1}"#, headers: staff, csrf: false), .unauthorized)
            checkFailure(try await f.send(.post, dismissal, #"{"seenNumber":1}"#, headers: staff, key: key), .badRequest)
            for body in [#"{"seenNumber":0}"#, "{}", #"{"seenNumber":1.0}"#, #"{"seenNumber":1,"text":"a"}"#] {
                checkFailure(try await f.send(.post, dismissal, body, headers: staff), .badRequest)
            }
            let time = "2100-01-01T00:00:00.000000Z"
            for query in ["waiting=yes", "limit=51", "after=\(f.booking)", "afterMessageAt=\(time)", "after=x&afterMessageAt=\(time)",
                          "after=\(f.booking)&afterMessageAt=2100-01-01T00:00:00Z", "after=\(f.booking)&afterMessageAt=9999-01-01T00:00:00.000000Z", "person=x"] {
                checkFailure(try await f.send(.get, f.listPath + "?" + query, headers: staff), .badRequest)
            }
            let stored = try await f.stored()
            #expect(stored == 1)
        }
    }

    @Test func tooManyMessagesAnswerWith429WhileARetryStillWorks() async throws {
        try await withChat { f in
            let key = UUID().uuidString
            _ = try f.object(await f.ask("最初", key: key))
            for number in 2...30 { _ = try f.object(await f.ask("\(number)")) }
            checkFailure(try await f.ask("超過"), .tooManyRequests)
            let again: Receipt = try f.decode(await f.ask("最初", key: key))
            #expect(again.number == 1)
            _ = try f.object(await f.answer("返信", seen: 30))
        }
    }
}
