public import Foundation
import Logging
public import PostgresNIO
public import SaunaAPIIdentity

/// A message as its customer sees it. It never says who answered for the facility.
public struct BookingMessage: Sendable, Equatable {
    /// Counts from 1 within the booking. Order and pages follow it, not the time.
    public let number: Int
    public let isFromCustomer: Bool
    public let text: String
    public let sentAt: Date
}

/// The same message for the staff of the facility.
public struct StaffBookingMessage: Sendable, Equatable {
    public let message: BookingMessage
    /// The colleague who answered. Missing for the customer's own messages.
    public let senderID: UUID?
    public let senderName: String?
}

/// Which messages of a booking to read, at most 50 at a time.
public enum BookingMessageRange: Sendable, Equatable {
    /// Newest first.
    case latest
    /// Older messages, newest first.
    case before(Int)
    /// Newer messages, oldest first, so that none is skipped when more than one page arrived.
    case after(Int)
}

public struct StaffConversation: Sendable, Equatable {
    /// `confirmed` also covers a booking whose accepted cancellation is still being processed.
    /// `pendingPayment` stays after the deadline once a checkout began, because the payment may have arrived in time.
    public enum Status: String, Sendable {
        case pendingPayment = "pending_payment"
        case confirmed, cancelled, expired
    }
    public let reservationID: UUID
    public let status: Status
    /// From the first start to the last end of its items.
    public let visit: InventoryInterval
    public let products: [String]
    /// 0 before the first message.
    public let lastNumber: Int
    public let isWaiting: Bool
    /// Missing before the first message.
    public let lastMessage: StaffConversationCursor?
}

/// The position after a conversation, with the microseconds that a `Date` could lose.
public struct StaffConversationCursor: Sendable, Equatable {
    public let microseconds: Int64
    public let id: UUID

    public init(microseconds: Int64, id: UUID) throws {
        guard (1..<9_007_199_254_740_992).contains(microseconds) else { throw InventoryError.invalidInput }
        self.microseconds = microseconds
        self.id = id
    }
}

/// The customer sent too many messages to this facility within an hour.
public struct BookingMessageLimitReached: Error, Equatable {}

/// Messages between a customer and a facility about one booking. The relying party decides the side.
public struct BookingMessageService: Sendable {
    static let hourlyLimit = 30
    private let client: PostgresClient
    private let token: AuthSessionToken
    private let party: LocalPasskeyRelyingParty

    public init(client: PostgresClient, token: AuthSessionToken, relyingParty: LocalPasskeyRelyingParty) {
        self.client = client
        self.token = token
        party = relyingParty
    }

    public func messages(facilityID: UUID, reservationID: UUID, range: BookingMessageRange = .latest, limit: Int = 50) async throws
        -> (messages: [BookingMessage], hasMore: Bool) {
        try await withStore(as: .customer) { try await $0.customerMessages(.init(facilityID, reservationID), range: range, limit: limit) }
    }

    /// Keep `requestID` for retries. A repeated request returns the number of the saved message.
    public func send(_ text: BookingMessageText, facilityID: UUID, reservationID: UUID, requestID: UUID, csrfToken: String) async throws -> Int {
        try token.verifyCSRF(csrfToken)
        return try await withStore(as: .customer) {
            try await $0.send(text, to: .init(facilityID, reservationID), seen: 0, requestID: requestID, asCustomer: true)
        }
    }

    /// Latest first. A conversation moves to the top when a message arrives, so pages are not one snapshot.
    public func conversations(facilityID: UUID, onlyWaiting: Bool = false, after: StaffConversationCursor? = nil, limit: Int = 50) async throws
        -> (conversations: [StaffConversation], next: StaffConversationCursor?) {
        try await withStore(as: .staff) { try await $0.conversations(facilityID: facilityID, onlyWaiting: onlyWaiting, after: after, limit: limit) }
    }

    /// Also works before the first message, so that the facility can write first.
    public func staffMessages(facilityID: UUID, reservationID: UUID, range: BookingMessageRange = .latest, limit: Int = 50) async throws
        -> (conversation: StaffConversation, messages: [StaffBookingMessage], hasMore: Bool) {
        try await withStore(as: .staff) { try await $0.staffMessages(.init(facilityID, reservationID), range: range, limit: limit) }
    }

    /// `seen` is the last number on the screen. Messages that arrived later keep waiting for a reply.
    public func reply(_ text: BookingMessageText, facilityID: UUID, reservationID: UUID, seen: Int, requestID: UUID, csrfToken: String) async throws -> Int {
        try token.verifyCSRF(csrfToken)
        return try await withStore(as: .staff) {
            try await $0.send(text, to: .init(facilityID, reservationID), seen: seen, requestID: requestID, asCustomer: false)
        }
    }

    /// Marks the messages up to `seen` as needing no reply. Never takes back an earlier mark.
    public func dismiss(facilityID: UUID, reservationID: UUID, seen: Int, csrfToken: String) async throws -> StaffConversation {
        try token.verifyCSRF(csrfToken)
        return try await withStore(as: .staff) { try await $0.dismiss(.init(facilityID, reservationID), seen: seen) }
    }

    private func withStore<Value: Sendable>(as expected: LocalPasskeyRelyingParty,
        operation: @escaping @concurrent @Sendable (BookingMessageStore) async throws -> Value) async throws -> Value {
        guard party == expected else { throw AuthenticationError.rejected }
        do {
            return try await SessionStore(client: client, relyingParty: party).withSessionTransaction(token: token) { connection, session in
                try await operation(.init(connection: connection, subjectID: session.subject.userID, sessionHash: token.digest, origin: party.origin))
            }
        } catch let error as BookingMessageLimitReached {
            throw error
        } catch { throw inventoryError(error) }
    }
}

struct BookingMessageStore: Sendable {
    struct Booking: Sendable {
        let facilityID, reservationID: UUID
        init(_ facilityID: UUID, _ reservationID: UUID) { (self.facilityID, self.reservationID) = (facilityID, reservationID) }
    }
    let connection: PostgresConnection
    let subjectID: UUID
    let sessionHash: Data
    let origin: String

    func customerMessages(_ booking: Booking, range: BookingMessageRange, limit: Int) async throws -> (messages: [BookingMessage], hasMore: Bool) {
        let (before, after) = try bounds(range, limit: limit)
        let rows = try await query(FacilityQueries.customerBookingMessages(facilityID: booking.facilityID, reservationID: booking.reservationID,
            subjectID: subjectID, before: before, after: after, sessionHash: sessionHash, origin: origin, limit: limit + 1))
        // No rows could also mean that this is not the customer's booking.
        try await requireAccess(booking, asCustomer: true)
        let found = try rows.map { source in
            let row = try FacilityQueries.CustomerBookingMessagesRow(row: source)
            return BookingMessage(number: row.number, isFromCustomer: row.fromCustomer, text: row.body, sentAt: row.sentAt)
        }
        return (Array(found.prefix(limit)), found.count > limit)
    }

    func staffMessages(_ booking: Booking, range: BookingMessageRange, limit: Int) async throws
        -> (conversation: StaffConversation, messages: [StaffBookingMessage], hasMore: Bool) {
        let (before, after) = try bounds(range, limit: limit)
        // Read the state first. A message that arrives in between is then still beyond its last number.
        let conversation = try await conversation(booking)
        let rows = try await query(FacilityQueries.staffBookingMessages(facilityID: booking.facilityID, reservationID: booking.reservationID,
            before: before, after: after, subjectID: subjectID, sessionHash: sessionHash, origin: origin, limit: limit + 1))
        try await requireAccess(booking, asCustomer: false)
        let found = try rows.map { source in
            let row = try FacilityQueries.StaffBookingMessagesRow(row: source)
            return StaffBookingMessage(message: .init(number: row.number, isFromCustomer: row.fromCustomer, text: row.body, sentAt: row.sentAt),
                                       senderID: row.senderID, senderName: row.senderName)
        }
        return (conversation, Array(found.prefix(limit)), found.count > limit)
    }

    func conversations(facilityID: UUID, onlyWaiting: Bool, after: StaffConversationCursor?, limit: Int) async throws
        -> (conversations: [StaffConversation], next: StaffConversationCursor?) {
        guard (1...50).contains(limit) else { throw InventoryError.invalidInput }
        let found = try await readConversations(facilityID: facilityID, onlyWaiting: onlyWaiting, after: after, limit: limit + 1)
        // An empty page could also mean that access ended.
        guard try await !query(InventoryQueries.readableFacility(facilityID: facilityID, subjectID: subjectID, sessionHash: sessionHash,
                                                                 origin: origin)).isEmpty else { throw InventoryError.notAvailable }
        let listed = Array(found.prefix(limit))
        return (listed, found.count > limit ? listed.last?.lastMessage : nil)
    }

    func send(_ text: BookingMessageText, to booking: Booking, seen: Int, requestID: UUID, asCustomer: Bool) async throws -> Int {
        guard (0...Int(Int32.max)).contains(seen) else { throw InventoryError.invalidInput }
        try await requireAccess(booking, asCustomer: asCustomer)
        if asCustomer { _ = try await query(FacilityQueries.lockBookingSender(facilityID: booking.facilityID, subjectID: subjectID)) }
        _ = try await query(FacilityQueries.openConversation(facilityID: booking.facilityID, reservationID: booking.reservationID,
            asCustomer: asCustomer, subjectID: subjectID, sessionHash: sessionHash, origin: origin))
        guard let current = try await lock(booking, asCustomer: asCustomer) else { throw InventoryError.notAvailable }

        // A retry may arrive after the limit was reached, so look for it first.
        if let source = try await query(FacilityQueries.bookingMessageRequest(facilityID: booking.facilityID, reservationID: booking.reservationID,
            requestID: requestID, asCustomer: asCustomer, subjectID: subjectID, sessionHash: sessionHash, origin: origin)).first {
            let prior = try FacilityQueries.BookingMessageRequestRow(row: source)
            // Compare the exact scalars. Swift strings also match when only their composition differs.
            guard prior.senderID == subjectID, prior.fromCustomer == asCustomer,
                  prior.body.unicodeScalars.elementsEqual(text.text.unicodeScalars) else { throw InventoryError.conflict }
            return prior.number
        }
        guard seen <= current.lastNumber else { throw InventoryError.invalidInput }
        if asCustomer {
            guard let source = try await query(FacilityQueries.recentCustomerMessages(facilityID: booking.facilityID, subjectID: subjectID,
                sessionHash: sessionHash, origin: origin)).first else { throw InventoryError.unavailable }
            guard try FacilityQueries.RecentCustomerMessagesRow(row: source).total < Int64(BookingMessageService.hourlyLimit) else {
                throw BookingMessageLimitReached()
            }
        }
        let added = try await query(FacilityQueries.addBookingMessage(requestID: requestID, subjectID: subjectID, asCustomer: asCustomer,
            body: text.text, seenNumber: seen, facilityID: booking.facilityID, reservationID: booking.reservationID,
            sessionHash: sessionHash, origin: origin))
        try await requireAccess(booking, asCustomer: asCustomer)
        guard let source = added.first else { throw InventoryError.notAvailable }
        return try FacilityQueries.AddBookingMessageRow(row: source).number
    }

    func dismiss(_ booking: Booking, seen: Int) async throws -> StaffConversation {
        guard (1...Int(Int32.max)).contains(seen) else { throw InventoryError.invalidInput }
        try await requireAccess(booking, asCustomer: false)
        // Without a message there is no number to mark.
        guard let current = try await lock(booking, asCustomer: false), seen <= current.lastNumber else { throw InventoryError.invalidInput }
        if seen > current.handledNumber {
            let marked = try await query(FacilityQueries.dismissBookingMessages(seenNumber: seen, subjectID: subjectID,
                facilityID: booking.facilityID, reservationID: booking.reservationID, sessionHash: sessionHash, origin: origin))
            try await requireAccess(booking, asCustomer: false)
            guard marked.count == 1 else { throw InventoryError.notAvailable }
        }
        return try await conversation(booking)
    }

    /// Access may end during the wait, so check it again with the row held.
    private func lock(_ booking: Booking, asCustomer: Bool) async throws -> FacilityQueries.LockConversationRow? {
        let locked = try await query(FacilityQueries.lockConversation(facilityID: booking.facilityID, reservationID: booking.reservationID,
            asCustomer: asCustomer, subjectID: subjectID, sessionHash: sessionHash, origin: origin))
        try await requireAccess(booking, asCustomer: asCustomer)
        return try locked.first.map { try .init(row: $0) }
    }

    private func requireAccess(_ booking: Booking, asCustomer: Bool) async throws {
        guard try await !query(FacilityQueries.bookingAccess(facilityID: booking.facilityID, reservationID: booking.reservationID,
            asCustomer: asCustomer, subjectID: subjectID, sessionHash: sessionHash, origin: origin)).isEmpty else {
            throw InventoryError.notAvailable
        }
    }

    private func bounds(_ range: BookingMessageRange, limit: Int) throws -> (before: Int?, after: Int?) {
        let numbers = 0...Int(Int32.max)
        guard (1...50).contains(limit) else { throw InventoryError.invalidInput }
        switch range {
        case .latest: return (nil, nil)
        case .before(let number) where numbers.contains(number): return (number, nil)
        case .after(let number) where numbers.contains(number): return (nil, number)
        default: throw InventoryError.invalidInput
        }
    }

    private func conversation(_ booking: Booking) async throws -> StaffConversation {
        guard let found = try await readConversations(facilityID: booking.facilityID, reservationID: booking.reservationID, limit: 1).first else {
            throw InventoryError.notAvailable
        }
        return found
    }

    private func readConversations(facilityID: UUID, reservationID: UUID? = nil, onlyWaiting: Bool = false, after: StaffConversationCursor? = nil,
                                   limit: Int) async throws -> [StaffConversation] {
        try await query(FacilityQueries.staffConversations(subjectID: subjectID, sessionHash: sessionHash, origin: origin,
            reservationID: reservationID, facilityID: facilityID, onlyWaiting: onlyWaiting, afterID: after?.id,
            afterMicroseconds: after?.microseconds, limit: limit)).map { source in
            let row = try FacilityQueries.StaffConversationsRow(row: source)
            guard let status = StaffConversation.Status(rawValue: row.status) else { throw InventoryError.unavailable }
            let products = try JSONDecoder().decode([String].self, from: Data(row.products.utf8))
            return .init(reservationID: row.reservationID, status: status, visit: try .init(startsAt: row.startsAt, endsAt: row.endsAt),
                          products: products, lastNumber: row.lastNumber, isWaiting: row.waiting,
                         lastMessage: row.lastNumber > 0 ? try .init(microseconds: row.lastMessageMicroseconds, id: row.reservationID) : nil)
        }
    }

    private func query(_ statement: PostgresQuery) async throws -> [PostgresRow] {
        try Task.checkCancellation()
        return try await connection.query(statement, logger: Logger(label: "BookingMessageStore") { _ in SwiftLogNoOpLogHandler() }).collect()
    }
}
