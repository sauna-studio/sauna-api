import Foundation
import HummingbirdTesting
import Logging
import PostgresNIO
import SaunaAPIDatabase
@testable import SaunaAPIIdentity
import Testing

private func rejects<Value>(_ expected: InventoryError, _ operation: () async throws -> Value) async {
    do { _ = try await operation(); Issue.record("Expected a rejected message operation") }
    catch { #expect(error as? InventoryError == expected) }
}

extension CartFixture {
    /// A second booking without another visit through the cart.
    func copyBooking(_ source: UUID, owner: UUID? = nil) async throws -> UUID {
        let id = UUID(), hold = UUID(), quote = UUID(), owner = owner ?? base.customer.session.subject.userID
        try await execute("""
            INSERT INTO public.cart_quotes(facility_id,id,user_id,currency,total_minor,issued_at,expires_at)
            SELECT facility_id,\(quote),\(owner),currency,total_minor,issued_at,expires_at
            FROM public.cart_quotes WHERE facility_id=\(facility) ORDER BY id LIMIT 1
            """)
        try await execute("""
            INSERT INTO public.inventory_holds(facility_id,id,user_id,request_id,quote_id,state,created_at,expires_at)
            SELECT h.facility_id,\(hold),\(owner),\(UUID()),\(quote)::uuid,'expired',h.created_at,h.expires_at
            FROM public.inventory_holds AS h JOIN public.reservation_holds AS r ON r.facility_id=h.facility_id AND r.hold_id=h.id
            WHERE r.facility_id=\(facility) AND r.reservation_id=\(source)
            """)
        try await execute("""
            INSERT INTO public.reservations(facility_id,id,user_id,status,currency,total_minor)
            SELECT facility_id,\(id),\(owner),'expired',currency,total_minor FROM public.reservations WHERE facility_id=\(facility) AND id=\(source)
            """)
        try await execute("""
            INSERT INTO public.reservation_items(facility_id,reservation_id,product_id,product_name_snapshot,quantity,unit_price_minor,starts_at,ends_at)
            SELECT facility_id,\(id),product_id,product_name_snapshot,quantity,unit_price_minor,starts_at,ends_at
            FROM public.reservation_items WHERE facility_id=\(facility) AND reservation_id=\(source)
            """)
        try await execute("""
            INSERT INTO public.reservation_holds(facility_id,reservation_id,user_id,hold_id,reservation_status)
            VALUES (\(facility),\(id),\(owner),\(hold),'expired')
            """)
        return id
    }
}

private extension CartFixture {
    func booking(_ client: any TestClientProtocol) async throws -> UUID {
        let hold = try await hold(client)
        return try await decodeReservation(reserve(client, hold.holdID)).reservationID
    }

    func messages(_ grant: SessionGrant, _ party: LocalPasskeyRelyingParty = .staff) -> BookingMessageService {
        .init(client: base.pool, token: grant.token, relyingParty: party)
    }

    func ask(_ text: String, _ booking: UUID, request: UUID = UUID(), as grant: SessionGrant? = nil, at place: UUID? = nil) async throws -> Int {
        let grant = grant ?? base.customer
        return try await messages(grant, .customer).send(.init(text), facilityID: place ?? facility, reservationID: booking, requestID: request,
                                                         csrfToken: grant.session.csrfToken)
    }

    func answer(_ text: String, _ booking: UUID, seen: Int, request: UUID = UUID(), as grant: SessionGrant? = nil) async throws -> Int {
        let grant = grant ?? base.staff
        return try await messages(grant).reply(.init(text), facilityID: facility, reservationID: booking, seen: seen, requestID: request,
                                               csrfToken: grant.session.csrfToken)
    }

    func dismiss(_ booking: UUID, seen: Int, as grant: SessionGrant? = nil) async throws -> StaffConversation {
        let grant = grant ?? base.staff
        return try await messages(grant).dismiss(facilityID: facility, reservationID: booking, seen: seen, csrfToken: grant.session.csrfToken)
    }

    func read(_ booking: UUID, _ range: BookingMessageRange = .latest, limit: Int = 50, as grant: SessionGrant? = nil) async throws
        -> (messages: [BookingMessage], hasMore: Bool) {
        try await messages(grant ?? base.customer, .customer).messages(facilityID: facility, reservationID: booking, range: range, limit: limit)
    }

    func staffRead(_ booking: UUID, _ range: BookingMessageRange = .latest, limit: Int = 50, as grant: SessionGrant? = nil) async throws
        -> (conversation: StaffConversation, messages: [StaffBookingMessage], hasMore: Bool) {
        try await messages(grant ?? base.staff).staffMessages(facilityID: facility, reservationID: booking, range: range, limit: limit)
    }

    func list(waiting: Bool = false, after: StaffConversationCursor? = nil, limit: Int = 50, as grant: SessionGrant? = nil) async throws
        -> (conversations: [StaffConversation], next: StaffConversationCursor?) {
        try await messages(grant ?? base.staff).conversations(facilityID: facility, onlyWaiting: waiting, after: after, limit: limit)
    }

    func total(_ query: PostgresQuery) async throws -> Int {
        var result = -1
        for try await count in try await base.pool.query(query).decode(Int.self) { result = count }
        return result
    }

    func stored() async throws -> Int { try await total("SELECT count(*) FROM public.booking_messages WHERE facility_id=\(facility)") }

    /// Runs `first` and `second` behind a transaction that holds the locked rows, then applies the change and lets them go.
    func behind(_ lock: PostgresQuery, change: PostgresQuery? = nil, _ operation: @escaping @Sendable () async throws -> Void) async throws -> (any Error)? {
        let logger = Logger(label: "BookingMessageTests") { _ in SwiftLogNoOpLogHandler() }
        return try await withThrowingTaskGroup(of: (any Error)?.self) { group in
            try await base.pool.withTransaction(logger: logger) { blocker in
                _ = try await blocker.query(lock, logger: logger).collect()
                var pid: Int32 = 0
                for try await value in try await blocker.query("SELECT pg_backend_pid()", logger: logger).decode(Int32.self) { pid = value }
                group.addTask {
                    do { try await operation(); return nil } catch { return error }
                }
                var waiting = false
                let deadline = ContinuousClock.now + .seconds(5)
                while !waiting && ContinuousClock.now < deadline {
                    for try await value in try await base.pool.query("SELECT EXISTS (SELECT FROM pg_stat_activity WHERE \(pid)=ANY(pg_blocking_pids(pid)))")
                        .decode(Bool.self) { waiting = value }
                    try await Task.sleep(for: .milliseconds(20))
                }
                try #require(waiting)
                if let change { _ = try await blocker.query(change, logger: logger).collect() }
            }
            return try await group.next() ?? nil
        }
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
struct BookingMessageTests {
    @Test func customersSeeTheFacilityWhileStaffSeeWhoAnswered() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.booking(client)
            let untouched = try await f.staffRead(id)
            #expect(untouched.conversation.lastNumber == 0 && !untouched.conversation.isWaiting && untouched.messages.isEmpty)
            let none = try await f.list()
            #expect(none.conversations.isEmpty)

            let asked = try await f.ask("タオルはありますか？", id)
            _ = try await InventoryService(client: f.base.pool, token: f.base.manager.token, relyingParty: .staff).setStaffName(facilityID: f.facility,
                personID: f.base.staff.session.subject.userID, to: StaffName("佐藤"), revision: 0, csrfToken: f.base.manager.session.csrfToken)
            let answered = try await f.answer("あります。", id, seen: 1)
            let second = try await f.answer("無料です。", id, seen: 2, as: f.base.manager)
            #expect(asked == 1 && answered == 2 && second == 3)

            let seen = try await f.read(id)
            #expect(seen.messages.map(\.number) == [3, 2, 1] && seen.messages.map(\.isFromCustomer) == [false, false, true] && !seen.hasMore)
            #expect(seen.messages.map(\.text) == ["無料です。", "あります。", "タオルはありますか？"])
            let managed = try await f.staffRead(id)
            #expect(managed.messages.map(\.message) == seen.messages)
            // Staff learn neither the customer's ID nor a name for the customer.
            #expect(managed.messages.map(\.senderID) == [f.base.managerID, f.base.staff.session.subject.userID, nil])
            #expect(managed.messages.map(\.senderName) == [nil, "佐藤", nil])
            let state = managed.conversation
            #expect(state.status == .pendingPayment && state.products == ["Synthetic overnight tent", "Synthetic shared sauna"])
            #expect(state.visit.startsAt == Date(timeIntervalSince1970: 4_102_466_400) && state.visit.endsAt == Date(timeIntervalSince1970: 4_102_621_200))
        }
    }

    @Test func onlyTheCustomerAndActiveMembersReachABooking() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.booking(client)
            _ = try await f.ask("最初", id)
            // Another customer, even one who works at the facility, and the staff of another facility learn nothing.
            let foreign = try await f.copyBooking(id, owner: f.base.owner.session.subject.userID)
            for booking in [foreign, UUID()] {
                await rejects(.notAvailable) { try await f.read(booking) }
                await rejects(.notAvailable) { try await f.ask("他人", booking) }
            }
            await rejects(.notAvailable) { try await f.ask("別施設", id, at: f.base.facilityB) }
            for grant in [f.base.owner] {
                await rejects(.notAvailable) { try await f.staffRead(id, as: grant) }
                await rejects(.notAvailable) { try await f.list(as: grant) }
                await rejects(.notAvailable) { try await f.answer("別施設", id, seen: 1, as: grant) }
                await rejects(.notAvailable) { try await f.dismiss(id, seen: 1, as: grant) }
            }
            // A session works only on its own side.
            await #expect(throws: AuthenticationError.self) { try await f.staffRead(id, as: f.base.customer) }
            await #expect(throws: AuthenticationError.self) { try await f.read(id, as: f.base.staff) }
            await #expect(throws: AuthenticationError.self) { try await f.messages(f.base.staff).messages(facilityID: f.facility, reservationID: id) }
            await #expect(throws: AuthenticationError.self) {
                try await f.messages(f.base.staff).reply(.init("a"), facilityID: f.facility, reservationID: id, seen: 1, requestID: UUID(),
                                                         csrfToken: f.base.manager.session.csrfToken)
            }
            // A draft without a hold has no conversation.
            let draft = UUID()
            try await f.execute("""
                INSERT INTO public.reservations(facility_id,id,user_id,currency,total_minor)
                VALUES (\(f.facility),\(draft),\(f.base.customer.session.subject.userID),'JPY',0)
                """)
            await rejects(.notAvailable) { try await f.ask("下書き", draft) }
            await rejects(.notAvailable) { try await f.staffRead(draft) }
            try await f.execute("UPDATE public.facility_memberships SET status='revoked' WHERE facility_id=\(f.facility) AND user_id=\(f.base.staff.session.subject.userID)")
            await rejects(.notAvailable) { try await f.staffRead(id) }
            await rejects(.notAvailable) { try await f.list() }
            let kept = try await f.stored()
            #expect(kept == 1)
        }
    }

    @Test func aRetryReturnsTheSavedMessageAndAChangedOneIsRefused() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.booking(client), request = UUID(), reply = UUID()
            let first = try await f.ask("か\u{3099}", id, request: request)
            let again = try await f.ask(" か\u{3099}\n", id, request: request)
            #expect(first == 1 && again == 1)
            await rejects(.conflict) { try await f.ask("別の内容", id, request: request) }
            // The same characters in another form are another text.
            await rejects(.conflict) { try await f.ask("が", id, request: request) }
            await rejects(.conflict) { try await f.answer("か\u{3099}", id, seen: 1, request: request) }

            let answered = try await f.answer("はい", id, seen: 1, request: reply)
            _ = try await f.ask("追加", id)
            // The retry carries what the screen shows now, but must not mark the new message as handled.
            let repeated = try await f.answer("はい", id, seen: 3, request: reply)
            #expect(answered == 2 && repeated == 2)
            await rejects(.conflict) { try await f.answer("はい", id, seen: 1, request: reply, as: f.base.manager) }
            let state = try await f.staffRead(id).conversation
            #expect(state.isWaiting && state.lastNumber == 3)
            let kept = try await f.stored()
            #expect(kept == 3)
        }
    }

    @Test func onlyMessagesThatStaffHadSeenStopWaiting() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.booking(client)
            _ = try await f.ask("一つ目", id)
            var state = try await f.staffRead(id).conversation
            #expect(state.isWaiting)
            _ = try await f.ask("二つ目", id)
            // Written while the second message arrived.
            _ = try await f.answer("返信", id, seen: 1)
            state = try await f.staffRead(id).conversation
            #expect(state.isWaiting && state.lastNumber == 3)
            for seen in [0, 4, -1, Int(Int32.max) + 1] { await rejects(.invalidInput) { try await f.dismiss(id, seen: seen) } }
            for seen in [4, -1] { await rejects(.invalidInput) { try await f.answer("先の番号", id, seen: seen) } }
            state = try await f.dismiss(id, seen: 1)
            #expect(state.isWaiting)
            state = try await f.dismiss(id, seen: 2)
            #expect(!state.isWaiting)
            // An older screen takes nothing back.
            state = try await f.dismiss(id, seen: 1)
            #expect(!state.isWaiting)
            let handled = try await f.total("SELECT handled_number FROM public.booking_conversations WHERE facility_id=\(f.facility)")
            #expect(handled == 2)
            _ = try await f.ask("三つ目", id)
            state = try await f.staffRead(id).conversation
            #expect(state.isWaiting && state.lastNumber == 4)
            let other = try await f.copyBooking(id)
            await rejects(.invalidInput) { try await f.dismiss(other, seen: 1) }
        }
    }

    @Test func pagesNeitherSkipNorRepeatMessages() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.booking(client)
            for number in 1...7 { _ = try await f.answer("\(number)", id, seen: 0) }
            let latest = try await f.read(id, limit: 3)
            #expect(latest.messages.map(\.number) == [7, 6, 5] && latest.hasMore)
            let older = try await f.read(id, .before(5), limit: 4)
            #expect(older.messages.map(\.number) == [4, 3, 2, 1] && !older.hasMore)
            let newer = try await f.read(id, .after(2), limit: 3)
            #expect(newer.messages.map(\.number) == [3, 4, 5] && newer.hasMore)
            let rest = try await f.staffRead(id, .after(5), limit: 3)
            #expect(rest.messages.map(\.message.number) == [6, 7] && !rest.hasMore)
            let nothing = try await f.read(id, .after(7))
            #expect(nothing.messages.isEmpty && !nothing.hasMore)
            for limit in [0, 51] { await rejects(.invalidInput) { try await f.read(id, limit: limit) } }
            for number in [-1, Int(Int32.max) + 1] {
                await rejects(.invalidInput) { try await f.read(id, .after(number)) }
                await rejects(.invalidInput) { try await f.staffRead(id, .before(number)) }
            }
        }
    }

    @Test func theListIsOrderedByTheLatestMessageDownToTheMicrosecond() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let first = try await f.booking(client)
            var ids = [first]
            for _ in 0..<3 { ids.append(try await f.copyBooking(first)) }
            for id in ids { _ = try await f.ask("質問", id) }
            _ = try await f.answer("回答", ids[1], seen: 1)
            // Two share one time, the others differ by one microsecond.
            for (index, offset) in [2, 1, 1, 0].enumerated() {
                try await f.execute("""
                    UPDATE public.booking_conversations SET last_message_at='2099-12-31 23:59:59.999990Z'::timestamptz+\(offset)*interval '1 microsecond'
                    WHERE facility_id=\(f.facility) AND reservation_id=\(ids[index])
                    """)
            }
            let tied = ids[1...2].sorted { $0.uuidString > $1.uuidString }
            var found: [UUID] = [], next: StaffConversationCursor?
            repeat {
                let page = try await f.list(after: next, limit: 1)
                #expect(page.conversations.count == 1)
                found += page.conversations.map(\.reservationID)
                next = page.next
            } while next != nil && found.count < 9
            #expect(found == [ids[0]] + tied + [ids[3]])
            let waiting = try await f.list(waiting: true)
            #expect(Set(waiting.conversations.map(\.reservationID)) == [ids[0], ids[2], ids[3]] && waiting.next == nil)
            #expect(waiting.conversations.map(\.status) == [.pendingPayment, .expired, .expired])
            try await f.execute("""
                UPDATE public.inventory_holds AS h SET created_at=statement_timestamp()-interval '5 minutes',expires_at=statement_timestamp()
                FROM public.reservation_holds AS r WHERE r.facility_id=h.facility_id AND r.hold_id=h.id AND r.reservation_id=\(first)
                """)
            let overdue = try await f.staffRead(first).conversation
            #expect(overdue.status == .expired)
            for status in [StaffConversation.Status.cancelled, .confirmed] {
                if status == .confirmed {
                    try await f.execute("UPDATE public.reservations SET status='pending_payment' WHERE facility_id=\(f.facility) AND id=\(ids[3])")
                    try await f.execute("UPDATE public.reservation_holds SET payment_status='paid' WHERE facility_id=\(f.facility) AND reservation_id=\(ids[3])")
                }
                try await f.execute("UPDATE public.reservations SET status=\(status.rawValue) WHERE facility_id=\(f.facility) AND id=\(ids[3])")
                let state = try await f.staffRead(ids[3]).conversation
                #expect(state.status == status)
            }
            // The other facility sees none of this.
            let away = try await f.messages(f.base.owner).conversations(facilityID: f.base.facilityB)
            #expect(away.conversations.isEmpty && away.next == nil)
            // Once a checkout began, the payment may have arrived in time.
            try await f.execute("""
                INSERT INTO public.checkout_attempts(facility_id,reservation_id,user_id,reservation_status,create_key,refund_key,
                    currency,total_minor,expires_at,created_at)
                SELECT facility_id,id,user_id,status,\(UUID()),\(UUID()),currency,total_minor,statement_timestamp(),
                       statement_timestamp()-interval '1 minute'
                FROM public.reservations WHERE facility_id=\(f.facility) AND id=\(first)
                """)
            let paying = try await f.staffRead(first).conversation
            #expect(paying.status == .pendingPayment)
        }
    }

    @Test func aCustomerIsLimitedPerFacilityWhileRetriesAndStaffAreNot() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.booking(client), other = try await f.copyBooking(id), request = UUID()
            _ = try await f.ask("最初", id, request: request)
            for number in 2...29 { _ = try await f.ask("\(number)", number.isMultiple(of: 2) ? id : other) }
            // Messages from more than an hour ago, from others and to another facility do not count.
            let foreign = try await f.copyBooking(id, owner: f.base.owner.session.subject.userID)
            try await f.execute("INSERT INTO public.booking_conversations(facility_id,reservation_id) VALUES (\(f.facility),\(foreign))")
            let customer = f.base.customer.session.subject.userID, colleague = f.base.owner.session.subject.userID, away = UUID()
            try await f.execute("INSERT INTO public.reservations(facility_id,id,user_id,currency,total_minor) VALUES (\(f.base.facilityB),\(away),\(customer),'JPY',0)")
            try await f.execute("INSERT INTO public.booking_conversations(facility_id,reservation_id) VALUES (\(f.base.facilityB),\(away))")
            for (place, booking, sender, age) in [(f.facility, foreign, colleague, 0), (f.base.facilityB, away, customer, 0), (f.facility, foreign, customer, 3601)] {
                try await f.execute("""
                    INSERT INTO public.booking_messages(facility_id,reservation_id,number,request_id,sender_id,from_customer,body,sent_at)
                    SELECT \(place),\(booking),n+\(age),gen_random_uuid(),\(sender),true,'synthetic',clock_timestamp()-\(age)*interval '1 second'
                    FROM generate_series(1,30) AS n
                    """)
            }
            // The messages of both bookings wait for the same lock, and only the first finds room.
            let turn: PostgresQuery = "SELECT pg_advisory_xact_lock(hashtextextended(\(f.facility)::uuid::text || ':' || \(customer)::uuid::text,610))"
            let logger = Logger(label: "BookingMessageTests") { _ in SwiftLogNoOpLogHandler() }
            let results = try await withThrowingTaskGroup(of: Bool.self) { group in
                try await f.base.pool.withTransaction(logger: logger) { blocker in
                    _ = try await blocker.query(turn, logger: logger).collect()
                    for booking in [id, other] {
                        group.addTask {
                            do { _ = try await f.ask("最後", booking); return true }
                            catch { #expect(error is BookingMessageLimitReached); return false }
                        }
                    }
                    var waiting = 0
                    let deadline = ContinuousClock.now + .seconds(5)
                    while waiting < 2 && ContinuousClock.now < deadline {
                        waiting = try await f.total("""
                            SELECT count(*) FROM pg_locks WHERE locktype='advisory' AND NOT granted
                              AND database=(SELECT oid FROM pg_database WHERE datname=current_database())
                            """)
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    try #require(waiting == 2)
                }
                return try await group.reduce(into: [Bool]()) { $0.append($1) }
            }
            #expect(results.filter { $0 }.count == 1)
            let stored = try await f.stored()
            #expect(stored == 30 + 60)
            let repeated = try await f.ask("最初", id, request: request)
            #expect(repeated == 1)
            _ = try await f.answer("返信", id, seen: 0)
            await #expect(throws: BookingMessageLimitReached.self) { try await f.ask("超過", id) }
            // A refused first message leaves no empty conversation.
            let quiet = try await f.copyBooking(id)
            await #expect(throws: BookingMessageLimitReached.self) { try await f.ask("超過", quiet) }
            let conversations = try await f.total("SELECT count(*) FROM public.booking_conversations WHERE facility_id=\(f.facility)")
            #expect(conversations == 3)
            try await f.execute("DELETE FROM public.booking_messages WHERE facility_id=\(f.base.facilityB)")
            try await f.execute("DELETE FROM public.booking_conversations WHERE facility_id=\(f.base.facilityB)")
            try await f.execute("DELETE FROM public.reservations WHERE facility_id=\(f.base.facilityB)")
        }
    }

    @Test func simultaneousMessagesGetConsecutiveNumbersAndOneConversation() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.booking(client), request = UUID()
            let numbers = try await withThrowingTaskGroup(of: Int.self) { group in
                for index in 0..<4 { group.addTask { try await f.ask("質問 \(index)", id) } }
                for index in 0..<4 { group.addTask { try await f.answer("案内 \(index)", id, seen: 0) } }
                return try await group.reduce(into: [Int]()) { $0.append($1) }
            }
            #expect(numbers.sorted() == Array(1...8))
            let repeated = try await withThrowingTaskGroup(of: Int.self) { group in
                for _ in 0..<4 { group.addTask { try await f.ask("一度だけ", id, request: request) } }
                return try await group.reduce(into: [Int]()) { $0.append($1) }
            }
            #expect(repeated == [9, 9, 9, 9])
            let read = try await f.read(id).messages
            #expect(read.map(\.number) == Array((1...9).reversed()))
            #expect(zip(read, read.dropFirst()).allSatisfy { $0.sentAt >= $1.sentAt })
        }
    }

    @Test func accessThatEndsDuringTheWaitLeavesNoMessage() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.booking(client)
            _ = try await f.ask("最初", id)
            let row: PostgresQuery = "SELECT FROM public.booking_conversations WHERE facility_id=\(f.facility) FOR UPDATE"
            let staff = f.base.staff.session.subject.userID, customer = f.base.customer.session.subject.userID
            for replies in [true, false] {
                let error = try await f.behind(row, change: "UPDATE public.facility_memberships SET status='revoked' WHERE facility_id=\(f.facility) AND user_id=\(staff)") {
                    if replies { _ = try await f.answer("遅い", id, seen: 1) } else { _ = try await f.dismiss(id, seen: 1) }
                }
                #expect(error as? InventoryError == .notAvailable)
                try await f.execute("UPDATE public.facility_memberships SET status='active' WHERE facility_id=\(f.facility) AND user_id=\(staff)")
            }
            let error = try await f.behind(row, change: "UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE user_id=\(customer)") {
                _ = try await f.ask("遅い", id)
            }
            #expect(error as? InventoryError == .notAvailable)
            let state = try await f.staffRead(id).conversation
            #expect(state.isWaiting && state.lastNumber == 1)
        }
    }

    @Test func onlyTheFirstMessageWaitsForTheBookingAndNoneForTheFacility() async throws {
        try await withCart(holdLifetime: 180) { f, client in
            let id = try await f.booking(client)
            let booking: PostgresQuery = "SELECT FROM public.reservations WHERE facility_id=\(f.facility) AND id=\(id) FOR UPDATE"
            let first = try await f.behind(booking) { _ = try await f.ask("待つ", id) }
            #expect(first == nil)
            let logger = Logger(label: "BookingMessageTests") { _ in SwiftLogNoOpLogHandler() }
            try await f.base.pool.withTransaction(logger: logger) { blocker in
                _ = try await blocker.query(booking, logger: logger).collect()
                _ = try await blocker.query("SELECT FROM public.facilities WHERE id=\(f.facility) FOR UPDATE", logger: logger).collect()
                let asked = try await f.ask("待たない", id)
                let answered = try await f.answer("待たない", id, seen: 2)
                #expect(asked == 2 && answered == 3)
            }
        }
    }
}
