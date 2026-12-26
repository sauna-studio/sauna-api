import Foundation
import HTTPTypes
import HummingbirdTesting
import NIOCore
import PostgresNIO
import SaunaAPIDatabase
import SaunaAPIIdentity
import Testing

private let morning = Date(timeIntervalSince1970: 4_102_531_200) // 2100-01-02T00:00:00Z

private func hours(_ start: Double, _ end: Double) throws -> InventoryInterval {
    try .init(startsAt: morning.addingTimeInterval(start * 3600), endsAt: morning.addingTimeInterval(end * 3600))
}

private func rejects<Value>(_ expected: InventoryError, _ operation: () async throws -> Value) async {
    do { _ = try await operation(); Issue.record("Expected a rejected block operation") }
    catch { #expect(error as? InventoryError == expected) }
}

private extension CartFixture {
    func inventory(_ grant: SessionGrant) -> InventoryService {
        .init(client: base.pool, token: grant.token, relyingParty: .staff)
    }

    func register(as grant: SessionGrant? = nil, resource: UUID? = nil, _ interval: InventoryInterval,
                  _ reason: InventoryBlockReason = .flood, request: UUID = UUID()) async throws -> InventoryBlock {
        let grant = grant ?? base.manager
        return try await inventory(grant).registerBlock(facilityID: facility, resourceID: resource, interval: interval,
            reason: reason, requestID: request, csrfToken: grant.session.csrfToken)
    }

    func release(as grant: SessionGrant? = nil, _ id: UUID) async throws -> InventoryBlock {
        let grant = grant ?? base.manager
        return try await inventory(grant).releaseBlock(facilityID: facility, id: id, csrfToken: grant.session.csrfToken)
    }

    func bookings(_ block: InventoryBlock, after: UUID? = nil, limit: Int = 100) async throws -> BlockedBookingPage {
        try await inventory(base.staff).blockedBookings(facilityID: facility, blockID: block.id, after: after, limit: limit)
    }

    func resource(_ name: String) async throws -> UUID {
        let rows = try await base.pool.query("SELECT id FROM public.inventory_resources WHERE facility_id=\(facility) AND name=\(name)")
        var found: [UUID] = []
        for try await id in rows.decode(UUID.self) { found.append(id) }
        return try #require(found.first)
    }

    func total(_ query: PostgresQuery) async throws -> Int {
        var result = -1
        for try await count in try await base.pool.query(query).decode(Int.self) { result = count }
        return result
    }

    func records() async throws -> [Int] {
        [try await total("SELECT count(*) FROM public.inventory_blocks WHERE facility_id=\(facility)"),
         try await total("SELECT count(*) FROM public.inventory_block_registrations WHERE facility_id=\(facility)"),
         try await total("SELECT count(*) FROM public.inventory_block_releases WHERE facility_id=\(facility)")]
    }

    func requestHold(_ client: any TestClientProtocol, _ quote: QuoteResponse) async throws -> HTTPResponse.Status {
        var headers = headers
        headers[HTTPField.Name("Idempotency-Key")!] = UUID().uuidString
        return try await client.execute(uri: "/facilities/\(facility)/inventory-holds", method: .post, headers: headers,
                                        body: .init(string: #"{"quoteID":"\#(quote.quoteID)"}"#)).status
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
struct InventoryBlockTests {
    @Test func onlyManagersOfTheFacilityMayStopSalesAndStaffMayReadTheRecord() async throws {
        try await withCart(holdLifetime: 300) { f, client in
            let sauna = try await f.resource("Sauna")
            let manager = f.base.manager, staff = f.base.staff, foreign = f.base.owner
            let period = try hours(0, 2)
            let block = try await f.register(resource: sauna, period, .maintenance)
            #expect(block.resourceID == sauna && block.interval == period && block.release == nil)
            #expect(block.registration?.userID == f.base.managerID && block.registration?.reason == .maintenance)
            try await f.checkSeats(client, remaining: 0)

            let page = try await f.inventory(staff).blocks(facilityID: f.facility, overlapping: hours(1, 3))
            #expect(page.blocks == [block] && page.next == nil)
            let later = try await f.inventory(staff).blocks(facilityID: f.facility, overlapping: hours(2, 3))
            #expect(later.blocks.isEmpty)

            await rejects(.notAvailable) { try await f.register(as: staff, hours(0, 2)) }
            await rejects(.notAvailable) { try await f.release(as: staff, block.id) }
            await rejects(.notAvailable) { try await f.register(as: foreign, hours(0, 2)) }
            await rejects(.notAvailable) { try await f.release(as: foreign, block.id) }
            await rejects(.notAvailable) { try await f.inventory(foreign).blocks(facilityID: f.facility, overlapping: hours(0, 2)) }
            await rejects(.notAvailable) { try await f.inventory(foreign).blockedBookings(facilityID: f.facility, blockID: block.id) }
            await rejects(.notAvailable) {
                try await f.inventory(foreign).registerBlock(facilityID: f.base.facilityB, resourceID: sauna, interval: hours(0, 2),
                    reason: .other, requestID: UUID(), csrfToken: foreign.session.csrfToken)
            }
            let customer = InventoryService(client: f.base.pool, token: f.base.customer.token, relyingParty: .customer)
            await #expect(throws: AuthenticationError.rejected) {
                try await customer.blocks(facilityID: f.facility, overlapping: hours(0, 2))
            }
            await #expect(throws: AuthenticationError.rejected) {
                try await f.inventory(manager).releaseBlock(facilityID: f.facility, id: block.id, csrfToken: "invalid")
            }
            #expect(try await f.records() == [1, 1, 0])
        }
    }

    @Test func invalidPeriodsAreRejectedButAnEmergencyMayHaveStarted() async throws {
        try await withCart { f, _ in
            let now = (Date().timeIntervalSince1970 / 60).rounded(.down) * 60
            func around(_ start: Double, _ end: Double) throws -> InventoryInterval {
                try .init(startsAt: Date(timeIntervalSince1970: now + start), endsAt: Date(timeIntervalSince1970: now + end))
            }
            await rejects(.invalidInput) { try await f.register(around(-7200, -3600)) }
            await rejects(.invalidInput) { try await f.register(around(3600.5, 7200)) }
            await rejects(.invalidInput) { try await f.register(around(3600, 7230)) }
            await rejects(.invalidInput) { try await f.inventory(f.base.staff).blocks(facilityID: f.facility, overlapping: hours(0, 1), limit: 101) }
            #expect(try await f.records() == [0, 0, 0])
            let running = try await f.register(around(-3600, 3600))
            #expect(running.release == nil)
        }
    }

    @Test func retriesReturnTheOriginalAndNeverChangeIt() async throws {
        try await withCart { f, _ in
            let request = UUID(), sauna = try await f.resource("Sauna")
            let block = try await f.register(resource: sauna, hours(0, 2), request: request)
            #expect(try await f.register(resource: sauna, hours(0, 2), request: request) == block)
            await rejects(.conflict) { try await f.register(resource: sauna, hours(0, 3), request: request) }
            await rejects(.conflict) { try await f.register(hours(0, 2), request: request) }
            await rejects(.conflict) { try await f.register(resource: sauna, hours(0, 2), .weather, request: request) }
            try await f.execute("UPDATE public.facility_memberships SET role='manager' WHERE facility_id=\(f.facility) AND role='staff'")
            await rejects(.conflict) { try await f.register(as: f.base.staff, resource: sauna, hours(0, 2), request: request) }

            let released = try await f.release(block.id)
            #expect(released.release?.userID == f.base.managerID)
            let ended = try #require(released.release), recorded = try #require(ended.recordedAt)
            #expect(recorded >= ended.releasedAt && recorded.timeIntervalSince(ended.releasedAt) < 5)
            #expect(try await f.release(as: f.base.staff, block.id) == released)
            #expect(try await f.register(resource: sauna, hours(0, 2), request: request) == released)
            #expect(try await f.records() == [1, 1, 1])
            // The recorded release can be neither moved nor undone.
            for change: PostgresQuery in ["UPDATE public.inventory_blocks SET released_at=NULL WHERE facility_id=\(f.facility)",
                                          "UPDATE public.inventory_blocks SET released_at=clock_timestamp() WHERE facility_id=\(f.facility)"] {
                do { try await f.execute(change); Issue.record("A recorded release must not change") }
                catch { #expect((error as? PSQLError)?.serverInfo?[.constraintName] == "inventory_block_release_fk") }
            }
        }
    }

    @Test func retryAfterThePeriodEndedReturnsTheOriginal() async throws {
        try await withCart { f, _ in
            let request = UUID(), block = try await f.register(hours(0, 2), request: request)
            let minute = (Date().timeIntervalSince1970 / 60).rounded(.down) * 60
            let past = try InventoryInterval(startsAt: Date(timeIntervalSince1970: minute - 7200), endsAt: Date(timeIntervalSince1970: minute - 3600))
            try await f.execute("UPDATE public.inventory_blocks SET starts_at=\(past.startsAt),ends_at=\(past.endsAt) WHERE facility_id=\(f.facility)")
            let retried = try await f.register(past, request: request)
            #expect(retried.id == block.id && retried.registration == block.registration)
            #expect(try await f.records() == [1, 1, 0])
        }
    }

    @Test func overlappingBlocksEndIndependentlyAndListsContinueInOrder() async throws {
        try await withCart(holdLifetime: 300) { f, client in
            let whole = try await f.register(hours(0, 2)), sauna = try await f.register(resource: f.resource("Sauna"), hours(0, 1))
            let last = try await f.register(hours(1, 5), .weather)
            let expected = [whole, sauna].sorted { $0.id.uuidString < $1.id.uuidString } + [last]
            let reader = f.inventory(f.base.staff)
            var seen: [InventoryBlock] = [], after: UUID?
            repeat {
                let page = try await reader.blocks(facilityID: f.facility, overlapping: hours(0, 6), after: after, limit: 1)
                #expect(page.blocks.count == 1)
                seen += page.blocks
                after = page.next
            } while after != nil && seen.count < 5
            #expect(seen == expected)
            await rejects(.notAvailable) { try await reader.blocks(facilityID: f.facility, overlapping: hours(0, 6), after: UUID()) }

            _ = try await f.release(whole.id)
            _ = try await f.release(last.id)
            try await f.checkSeats(client, remaining: 0)
            _ = try await f.release(sauna.id)
            try await f.checkSeats(client, remaining: 4)
        }
    }

    @Test(arguments: 0..<3)
    func aHoldAndABlockNeverMissEachOther(round: Int) async throws {
        try await withCart(holdLifetime: 300) { f, client in
            let quote = try await f.create(client)
            let outcomes = try await f.raceBehindFacilityLock({ try await f.requestHold(client, quote) == .ok },
                                                              { try await f.register(hours(0, 2)).release == nil })
            #expect(outcomes.contains(true))
            let holds = try await f.total("SELECT count(*) FROM public.inventory_holds WHERE facility_id=\(f.facility)")
            let block = try #require(try await f.inventory(f.base.staff).blocks(facilityID: f.facility, overlapping: hours(0, 2)).blocks.first)
            // Either the hold came first and is listed, or the block prevented it.
            #expect(try await f.bookings(block).bookings.count == holds)
            #expect(outcomes.filter { $0 }.count == 1 + holds)
        }
    }

    @Test func aQuoteIssuedBeforeTheBlockCannotBecomeAHold() async throws {
        try await withCart(holdLifetime: 300) { f, client in
            let quote = try await f.create(client), block = try await f.register(resource: f.resource("Sauna"), hours(1, 2))
            #expect(try await f.requestHold(client, quote) != .ok)
            try await f.counts(holds: 0, claims: 0)
            _ = try await f.release(block.id)
            #expect(try await f.requestHold(client, quote) == .ok)
        }
    }

    @Test func affectedBookingsShowTheirAllocationsAndStateWithoutChangingThem() async throws {
        try await withCart(holdLifetime: 300) { f, client in
            let hold = try await f.hold(client)
            let whole = try await f.register(hours(0, 2)), sauna = try await f.register(resource: f.resource("Sauna"), hours(1, 2))
            let held = try #require(try await f.bookings(whole).bookings.first)
            #expect(held.id == hold.holdID && held.holdID == hold.holdID && held.holdState == "held" && !held.expired)
            #expect(held.reservationID == nil && held.expiresAt != nil)
            #expect(held.allocations.filter { $0.productKind == .sharedSauna }.map(\.count) == [3])
            #expect(held.allocations.filter { $0.productKind == .overnightTent }.map(\.count) == [1, 1])
            #expect(try await f.bookings(sauna).bookings.map { $0.allocations.map(\.productKind) } == [[.sharedSauna]])

            let reservation = try decodeReservation(try await f.reserve(client, hold.holdID))
            try await f.elapse(hold.holdID, pending: true)
            let pending = try #require(try await f.bookings(whole).bookings.first)
            #expect(pending.reservationID == reservation.reservationID && pending.reservationStatus == "pending_payment" && !pending.expired)

            // A staff allocation has no hold.
            let tent = try await f.register(resource: f.resource("First"), hours(200, 201))
            #expect(try await f.bookings(tent).bookings.isEmpty)
            _ = try await f.release(tent.id)
            let csrf = f.base.manager.session.csrfToken
            let claim = try await f.inventory(f.base.manager).allocate(facilityID: f.facility, resourceID: f.resource("First"),
                productID: f.stay, interval: hours(200, 201), seats: .wholeResource, csrfToken: csrf)
            let wide = try await f.register(hours(0, 300))
            let first = try await f.bookings(wide, limit: 1), rest = try await f.bookings(wide, after: first.next, limit: 1)
            #expect(first.next != nil && rest.next == nil)
            #expect(Set((first.bookings + rest.bookings).map(\.id)) == [hold.holdID, claim.id])
            #expect((first.bookings + rest.bookings).first { $0.id == claim.id }?.holdID == nil)
            #expect(try await f.total("SELECT count(*) FROM public.inventory_claims WHERE facility_id=\(f.facility) AND released_at IS NULL") == 6)
        }
    }

    @Test func anExpiredHoldIsMarkedUntilItsCleanup() async throws {
        try await withCart(holdLifetime: 300) { f, client in
            let hold = try await f.hold(client), block = try await f.register(hours(0, 2))
            try await f.elapse(hold.holdID)
            #expect(try await f.bookings(block).bookings.map(\.expired) == [true])
            try await f.execute("UPDATE public.inventory_claims SET released_at=clock_timestamp() WHERE facility_id=\(f.facility)")
            #expect(try await f.bookings(block).bookings.isEmpty)
        }
    }

    @Test func aConfirmedBookingHasNoDeadline() async throws {
        try await withCart(holdLifetime: 300) { f, client in
            let hold = try await f.hold(client), block = try await f.register(hours(0, 2))
            _ = try decodeReservation(try await f.reserve(client, hold.holdID))
            try await f.execute("UPDATE public.reservation_holds SET payment_status='paid' WHERE facility_id=\(f.facility)")
            try await f.execute("UPDATE public.reservations SET status='confirmed' WHERE facility_id=\(f.facility)")
            try await f.execute("UPDATE public.inventory_holds SET state='confirmed',created_at='2020-01-01Z',expires_at='2020-01-02Z' WHERE facility_id=\(f.facility)")
            let booking = try #require(try await f.bookings(block).bookings.first)
            #expect(booking.holdState == "confirmed" && booking.reservationStatus == "confirmed")
            #expect(booking.expiresAt == nil && !booking.expired)
        }
    }

    @Test func onlyUnfinishedUseInThePeriodOfTheSameFacilityIsAffected() async throws {
        try await withCart { f, _ in
            let sauna = try await f.resource("Sauna"), foreign = UUID()
            try await f.execute("INSERT INTO public.product_offerings SELECT \(f.base.facilityB),\(f.base.onlyB),'private_sauna',4,60,240,0,0")
            try await f.execute("INSERT INTO public.inventory_resources(facility_id,id,kind,name,capacity,enabled) VALUES (\(f.base.facilityB),\(foreign),'sauna','Foreign',4,true)")
            try await f.execute("INSERT INTO public.inventory_product_resources VALUES (\(f.base.facilityB),\(f.base.onlyB),'private_sauna',\(foreign),'sauna')")
            let now = (Date().timeIntervalSince1970 / 60).rounded(.down) * 60
            func claim(_ start: Double, _ end: Double, expires: Double? = nil) async throws -> UUID {
                let id = UUID(), from = Date(timeIntervalSince1970: now + start * 3600), to = Date(timeIntervalSince1970: now + end * 3600)
                try await f.execute("""
                    INSERT INTO public.inventory_claims(facility_id,id,product_id,product_kind,resource_id,resource_capacity,starts_at,ends_at,seat_slots)
                    VALUES (\(f.facility),\(id),\(f.shared),'shared_sauna',\(sauna),4,\(from),\(to),'[0,1)')
                    """)
                if let expires {
                    try await f.execute("INSERT INTO public.inventory_hold_expirations VALUES (\(f.facility),\(id),\(Date(timeIntervalSince1970: now + expires * 3600)))")
                }
                return id
            }
            // The closure runs from three hours ago until three hours from now.
            _ = try await claim(-5, -3)
            _ = try await claim(-2, -1)
            let current = try await claim(-1, 1), stale = try await claim(1, 2, expires: -1), waiting = try await claim(2, 3, expires: 1)
            _ = try await claim(3, 4)
            let period = try InventoryInterval(startsAt: Date(timeIntervalSince1970: now - 10800), endsAt: Date(timeIntervalSince1970: now + 10800))
            try await f.execute("""
                INSERT INTO public.inventory_claims(facility_id,product_id,product_kind,resource_id,resource_capacity,starts_at,ends_at,seat_slots)
                VALUES (\(f.base.facilityB),\(f.base.onlyB),'private_sauna',\(foreign),4,\(period.startsAt),\(period.endsAt),'(,)')
                """)
            let block = try await f.register(period)
            let found = try await f.bookings(block).bookings
            #expect(Set(found.map(\.id)) == [current, stale, waiting])
            #expect(found.filter(\.expired).map(\.id) == [stale])
            #expect(found.first { $0.id == current }?.expiresAt == nil)

            let owner = f.base.owner, inventory = f.inventory(owner)
            let other = try await inventory.registerBlock(facilityID: f.base.facilityB, resourceID: nil, interval: period, reason: .flood,
                                                          requestID: UUID(), csrfToken: owner.session.csrfToken)
            let affected = try await inventory.blockedBookings(facilityID: f.base.facilityB, blockID: other.id)
            #expect(affected.bookings.flatMap(\.allocations).map(\.resourceID) == [foreign])
            // The manager of A cannot reach it, even through their own facility.
            await rejects(.notAvailable) { try await f.bookings(other) }
        }
    }

    @Test func staffAllocationsRespectBlocks() async throws {
        try await withCart { f, _ in
            let first = try await f.resource("First"), second = try await f.resource("Second")
            let csrf = f.base.manager.session.csrfToken
            let allocate: @Sendable (UUID) async throws -> Bool = { resource in
                do {
                    _ = try await f.inventory(f.base.manager).allocate(facilityID: f.facility, resourceID: resource, productID: f.stay,
                        interval: hours(0, 2), seats: .wholeResource, csrfToken: csrf)
                    return true
                } catch InventoryError.notAvailable { return false }
            }
            let block = try await f.register(resource: first, hours(1, 3))
            #expect(try await !allocate(first))
            let outcomes = try await f.raceBehindFacilityLock({ try await allocate(second) },
                                                              { try await f.register(hours(0, 2)).release == nil })
            let whole = try #require(try await f.inventory(f.base.staff).blocks(facilityID: f.facility, overlapping: hours(0, 1)).blocks.first)
            #expect(try await f.bookings(whole).bookings.count == outcomes.filter { $0 }.count - 1)
            _ = try await f.release(whole.id)
            _ = try await f.release(block.id)
            #expect(try await allocate(first))
        }
    }

    @Test func blocksWithoutARecordStayVisibleAndCanBeReleased() async throws {
        try await withCart { f, _ in
            let period = try hours(0, 2)
            for released in [nil, morning] as [Date?] {
                try await f.execute("""
                    INSERT INTO public.inventory_blocks(facility_id,starts_at,ends_at,released_at)
                    VALUES (\(f.facility),\(period.startsAt),\(period.endsAt),\(released))
                    """)
            }
            let blocks = try await f.inventory(f.base.staff).blocks(facilityID: f.facility, overlapping: period).blocks
            #expect(blocks.count == 2 && blocks.allSatisfy { $0.registration == nil })
            #expect(blocks.compactMap(\.release).map(\.releasedAt) == [morning])
            #expect(blocks.allSatisfy { $0.release?.userID == nil })
            for block in blocks { #expect(try await f.release(block.id).release?.userID == (block.release == nil ? f.base.managerID : nil)) }
            #expect(try await f.records() == [2, 0, 1])
        }
    }

    @Test(arguments: ["session", "role"], [false, true])
    func accessLostWhileWaitingLeavesNoTrace(change: String, releasing: Bool) async throws {
        try await withCart { f, _ in
            let existing = releasing ? try await f.register(hours(0, 2)) : nil
            let before = try await f.records()
            let revoke: PostgresQuery = change == "session"
                ? "UPDATE public.auth_sessions SET revoked_at=clock_timestamp() WHERE user_id=\(f.base.managerID)"
                : "UPDATE public.facility_memberships SET role='staff' WHERE facility_id=\(f.facility) AND user_id=\(f.base.managerID)"
            let attempt: @Sendable () async throws -> Bool = {
                do {
                    if let existing { _ = try await f.release(existing.id) } else { _ = try await f.register(hours(0, 2)) }
                    return true
                } catch InventoryError.notAvailable { return false }
            }
            #expect(try await f.raceBehindFacilityLock(beforeUnlock: revoke, attempt, attempt) == [false, false])
            #expect(try await f.records() == before)
        }
    }

    @Test func concurrentReleasesAndRetriesAreRecordedOnce() async throws {
        try await withCart { f, _ in
            let request = UUID()
            let blocks = try await f.raceBehindFacilityLock({ try await f.register(hours(0, 2), request: request) },
                                                            { try await f.register(hours(0, 2), request: request) })
            #expect(blocks[0] == blocks[1])
            let released = try await f.raceBehindFacilityLock({ try await f.release(blocks[0].id) }, { try await f.release(blocks[0].id) })
            #expect(released[0] == released[1] && released[0].release != nil)
            #expect(try await f.records() == [1, 1, 1])
        }
    }
}
