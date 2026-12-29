import Foundation
import HTTPTypes
import HummingbirdTesting
import NIOCore
import PostgresNIO
import SaunaAPIIdentity
@testable import SaunaAPIServer
import Testing

private let requestKey = HTTPField.Name("Idempotency-Key")!
private let csrfField = HTTPField.Name("X-Sauna-CSRF")!
private let period = "startsAt=2100-01-01T00:00:00Z&endsAt=2100-01-10T00:00:00Z"

private struct Shift: Decodable, Equatable {
    let id, personID: UUID
    let name: String?
    let currentMember, cancelled: Bool
    let kind: String
    let leaveCategory: String?
    let startsAt, endsAt: String
    let revision: Int?
}
private struct ShiftPage: Decodable {
    struct Position: Decodable { let after: UUID; let afterStartsAt: String }
    let shifts: [Shift]
    let next: Position?
}
private struct ChangePage: Decodable {
    struct Change: Decodable {
        let revision: Int
        let changedBy: UUID
        let changedByName, leaveCategory: String?
        let startsAt, endsAt, recordedAt: String
        let cancelled: Bool
    }
    let changes: [Change]
    let next: Int?
}
private struct Member: Decodable, Equatable {
    let personID: UUID
    let role: String
    let name: String?
    let nameRevision: Int
}
private struct MemberPage: Decodable { let members: [Member]; let next: UUID? }

private func registration(_ person: UUID, _ kind: String = "work", _ category: String? = nil, day: Int = 2, from: String = "00:00",
                          to: String = "08:00", extra: String = "") -> String {
    let category = category.map { #""leaveCategory":"\#($0)","# } ?? ""
    return #"{"personID":"\#(person)","kind":"\#(kind)",\#(category)"startsAt":"2100-01-0\#(day)T\#(from):00Z","endsAt":"2100-01-0\#(day)T\#(to):00Z"\#(extra)}"#
}
private func change(_ revision: String, from: String = "01:00", to: String = "08:00", extra: String = "") -> String {
    #"{"expectedRevision":\#(revision),"startsAt":"2100-01-02T\#(from):00Z","endsAt":"2100-01-02T\#(to):00Z"\#(extra)}"#
}

private struct ShiftHTTP: Sendable {
    let base: FacilityHTTPFixture
    let client: any TestClientProtocol
    var staffID: UUID { base.staff.session.subject.userID }
    var path: String { "/staff/facilities/\(base.facilityA)" }

    func send(_ method: HTTPRequest.Method, _ suffix: String, _ body: String? = nil, as grant: SessionGrant? = nil, key: String? = nil,
              headers: HTTPFields? = nil) async throws -> TestResponse {
        var fields = headers ?? base.headers(grant ?? base.manager)
        if let key { fields[requestKey] = key }
        return try await client.execute(uri: path + suffix, method: method, headers: fields, body: body.map { ByteBuffer(string: $0) })
    }

    func register(_ body: String, key: String = UUID().uuidString, as grant: SessionGrant? = nil) async throws -> TestResponse {
        try await send(.post, "/shifts", body, as: grant, key: key)
    }

    func decode<Value: Decodable>(_ response: TestResponse, as type: Value.Type = Value.self) throws -> Value {
        let status = response.status.code
        try #require(status == 200, "Staff shift HTTP status \(status)")
        #expect(response.headers[.cacheControl] == "no-store")
        return try JSONDecoder().decode(type, from: Data(response.body.readableBytesView))
    }

    func list(as grant: SessionGrant, _ more: String = "") async throws -> ShiftPage {
        try decode(await send(.get, "/shifts?" + period + more, as: grant))
    }

    func stored() async throws -> Int {
        var result = -1
        for try await value in try await base.pool.query("SELECT count(*) FROM public.staff_shift_changes WHERE facility_id=\(base.facilityA)").decode(Int.self) { result = value }
        return result
    }
}

private func withShifts(_ body: @escaping @Sendable (ShiftHTTP) async throws -> Void) async throws {
    try await withFacilityHTTPFixture { fixture in
        let app = try makeApplication(configuration: .init(), api: .init(authenticationClient: fixture.pool))
        try await app.test(.live) { try await body(.init(base: fixture, client: $0)) }
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil, "Requires isolated PostgreSQL fixture database"))
struct StaffShiftHTTPTests {
    @Test func anEntryIsRegisteredOnceChangedCancelledAndExplained() async throws {
        try await withShifts { f in
            let key = UUID().uuidString, body = registration(f.staffID)
            let first: Shift = try f.decode(await f.register(body, key: key))
            #expect(first.kind == "work" && first.revision == 1 && first.currentMember && !first.cancelled && first.name == nil)
            #expect(first.startsAt == "2100-01-02T00:00:00Z" && first.endsAt == "2100-01-02T08:00:00Z" && first.personID == f.staffID)
            let changed: Shift = try f.decode(await f.send(.put, "/shifts/\(first.id)", change("1")))
            #expect(changed.startsAt == "2100-01-02T01:00:00Z" && changed.revision == 2)
            let retried: Shift = try f.decode(await f.register(body, key: key))
            #expect(retried == changed)
            checkFailure(try await f.register(registration(f.staffID, to: "07:00"), key: key), .conflict)
            checkFailure(try await f.register(registration(f.staffID, from: "07:00", to: "09:00")), .conflict)
            checkFailure(try await f.send(.put, "/shifts/\(first.id)", change("1", from: "02:00")), .conflict)
            checkFailure(try await f.send(.post, "/shifts/\(first.id)/cancel", #"{"expectedRevision":1}"#), .conflict)
            let cancelled: Shift = try f.decode(await f.send(.post, "/shifts/\(first.id)/cancel", #"{"expectedRevision":2}"#))
            #expect(cancelled.cancelled && cancelled.revision == 3)
            checkFailure(try await f.send(.post, "/shifts/\(first.id)/cancel", #"{"expectedRevision":3}"#), .conflict)
            let listed = try await f.list(as: f.base.manager)
            #expect(listed.shifts.isEmpty && listed.next == nil)

            let named: Member = try f.decode(await f.send(.put, "/members/\(f.base.managerID)/name", #"{"expectedRevision":0,"name":" 田中 "}"#))
            #expect(named == Member(personID: f.base.managerID, role: "manager", name: "田中", nameRevision: 1))
            checkFailure(try await f.send(.put, "/members/\(f.base.managerID)/name", #"{"expectedRevision":0,"name":"鈴木"}"#), .conflict)
            let history: ChangePage = try f.decode(await f.send(.get, "/shifts/\(first.id)/changes?limit=2"))
            #expect(history.changes.map(\.revision) == [3, 2] && history.next == 2 && history.changes.map(\.cancelled) == [true, false])
            #expect(history.changes.allSatisfy { $0.changedBy == f.base.managerID && $0.changedByName == "田中" && $0.recordedAt.utf8.count == 27 })
            let rest: ChangePage = try f.decode(await f.send(.get, "/shifts/\(first.id)/changes?limit=2&before=2"))
            #expect(rest.changes.map(\.startsAt) == ["2100-01-02T00:00:00Z"] && rest.next == nil)

            let leave: Shift = try f.decode(await f.register(registration(f.staffID, "leave", "paid")))
            checkFailure(try await f.send(.put, "/shifts/\(leave.id)", change("1", from: "00:00")), .badRequest)
            let other: Shift = try f.decode(await f.send(.put, "/shifts/\(leave.id)", change("1", from: "00:00", extra: #","leaveCategory":"other""#)))
            #expect(other.leaveCategory == "other" && other.revision == 2 && other.startsAt == leave.startsAt)
            checkFailure(try await f.send(.put, "/shifts/\(leave.id)",
                #"{"expectedRevision":2,"startsAt":"2020-01-01T00:00:00Z","endsAt":"2020-01-01T08:00:00Z","leaveCategory":"other"}"#), .badRequest)
            let reasons: ChangePage = try f.decode(await f.send(.get, "/shifts/\(leave.id)/changes"))
            #expect(reasons.changes.map(\.leaveCategory) == ["other", "paid"])
        }
    }

    @Test func anEntryIsReachedOnlyThroughItsOwnFacilityAndLeavesTheListWithItsPerson() async throws {
        try await withShifts { f in
            // The manager also manages the third facility, so only the path decides here.
            let shift: Shift = try f.decode(await f.register(registration(f.staffID)))
            let elsewhere = "/staff/facilities/\(f.base.emptyFacility)/shifts/\(shift.id)"
            for (method, path, body) in [(HTTPRequest.Method.put, elsewhere, change("1")), (.post, elsewhere + "/cancel", #"{"expectedRevision":1}"#)] {
                checkFailure(try await f.client.execute(uri: path, method: method, headers: f.base.headers(f.base.manager), body: .init(string: body)), .notFound)
            }
            checkFailure(try await f.client.execute(uri: elsewhere + "/changes", method: .get, headers: f.base.headers(f.base.manager)), .notFound)

            let own: Shift = try f.decode(await f.register(registration(f.base.managerID)))
            for status in ["revoked", "active"] {
                // The manager leaves, and the staff member reads once as staff and once as the new owner.
                _ = try await f.base.pool.query("UPDATE public.facility_memberships SET status=\(status) WHERE facility_id=\(f.base.facilityA) AND user_id=\(f.base.managerID)").collect()
                guard status == "revoked" else { continue }
                let seen = try await f.list(as: f.base.staff)
                #expect(seen.shifts.map(\.id) == [shift.id])
                _ = try await f.base.pool.query("UPDATE public.facility_memberships SET role='owner' WHERE facility_id=\(f.base.facilityA) AND user_id=\(f.staffID)").collect()
                let managed = try await f.list(as: f.base.staff)
                #expect(managed.shifts.first { $0.id == own.id }?.currentMember == false && managed.shifts.count == 2)
            }
            let widest = try await f.send(.get, "/shifts?startsAt=2100-01-01T00:00:00Z&endsAt=2100-03-04T00:00:00Z")
            #expect(widest.status == .ok)
        }
    }

    @Test func staffReadEntriesWithoutCategoriesOrRevisionsOfOthers() async throws {
        try await withShifts { f in
            _ = try f.decode(await f.register(registration(f.base.managerID, "leave", "special", day: 1)), as: Shift.self)
            _ = try f.decode(await f.register(registration(f.staffID, "leave", "paid", day: 3)), as: Shift.self)
            _ = try f.decode(await f.register(registration(f.staffID, day: 2)), as: Shift.self)
            let managed = try await f.list(as: f.base.manager), seen = try await f.list(as: f.base.staff)
            #expect(managed.shifts.map(\.leaveCategory) == ["special", nil, "paid"] && managed.shifts.map(\.revision) == [1, 1, 1])
            #expect(seen.shifts.map(\.kind) == ["leave", "work", "leave"] && seen.shifts.map(\.leaveCategory) == [nil, nil, "paid"])
            #expect(seen.shifts.map(\.revision) == [nil, nil, nil] && seen.shifts.map(\.id) == managed.shifts.map(\.id))
            // The raw reply must not carry the category in another form either.
            let raw = String(buffer: try await f.send(.get, "/shifts?" + period, as: f.base.staff).body)
            #expect(!raw.contains("special"))

            var ids: [UUID] = [], more = ""
            repeat {
                let page = try await f.list(as: f.base.staff, "&limit=1" + more)
                ids += page.shifts.map(\.id)
                more = page.next.map { "&after=\($0.after)&afterStartsAt=\($0.afterStartsAt)" } ?? ""
            } while !more.isEmpty && ids.count < 9
            #expect(ids == managed.shifts.map(\.id))
            let members: MemberPage = try f.decode(await f.send(.get, "/members?limit=1"))
            let others: MemberPage = try f.decode(await f.send(.get, "/members?after=\(try #require(members.next))"))
            #expect(Set((members.members + others.members).map(\.role)) == ["manager", "staff"] && others.next == nil)
        }
    }

    @Test func otherRolesFacilitiesAndOriginsAreRefusedAlike() async throws {
        try await withShifts { f in
            let shift: Shift = try f.decode(await f.register(registration(f.staffID)))
            let writes: [(HTTPRequest.Method, String, String, Bool)] = [
                (.post, "/shifts", registration(f.staffID, day: 4), true), (.put, "/shifts/\(shift.id)", change("1"), false),
                (.post, "/shifts/\(shift.id)/cancel", #"{"expectedRevision":1}"#, false),
                (.put, "/members/\(f.staffID)/name", #"{"expectedRevision":0,"name":"佐藤"}"#, false)
            ]
            for (method, path, body, keyed) in writes {
                let key = keyed ? UUID().uuidString : nil
                for grant in [f.base.staff, f.base.owner] { checkFailure(try await f.send(method, path, body, as: grant, key: key), .notFound) }
                checkFailure(try await f.send(method, path, body, as: f.base.customer, key: key), .unauthorized)
                var fields = f.base.headers(f.base.manager)
                fields[.origin] = "http://localhost:5173"
                checkFailure(try await f.send(method, path, body, key: key, headers: fields), .forbidden)
                fields = f.base.headers(f.base.manager)
                fields[csrfField] = nil
                checkFailure(try await f.send(method, path, body, key: key, headers: fields), .unauthorized)
                fields[csrfField] = f.base.staff.session.csrfToken
                checkFailure(try await f.send(method, path, body, key: key, headers: fields), .unauthorized)
                // A key where none belongs, or none where one is needed.
                checkFailure(try await f.send(method, path, body, key: keyed ? nil : UUID().uuidString), .badRequest)
                checkFailure(try await f.send(method, path + "?force=true", body, key: key), .badRequest)
            }
            let managerOnly = ["/members", "/shifts/\(shift.id)/changes"]
            for path in managerOnly { checkFailure(try await f.send(.get, path, as: f.base.staff), .notFound) }
            for path in managerOnly + ["/shifts?" + period] {
                checkFailure(try await f.send(.get, path, as: f.base.owner), .notFound)
                checkFailure(try await f.send(.get, path, as: f.base.customer), .unauthorized)
                checkFailure(try await f.send(.get, path, key: UUID().uuidString), .badRequest)
            }
            checkFailure(try await f.send(.get, "/shifts/\(UUID())/changes"), .notFound)
            checkFailure(try await f.send(.put, "/shifts/\(UUID())", change("1")), .notFound)
            checkFailure(try await f.register(registration(f.base.owner.session.subject.userID)), .notFound)
            let stored = try await f.stored()
            #expect(stored == 1)
        }
    }

    @Test func ambiguousOrMalformedRequestsChangeNothing() async throws {
        try await withShifts { f in
            for body in [registration(f.staffID, "leave"), registration(f.staffID, "work", "paid"), registration(f.staffID, "break"),
                         registration(f.staffID, "leave", "illness"), registration(f.staffID, extra: #","leaveCategory":null"#),
                         registration(f.staffID, extra: #","note":"text""#), registration(f.staffID, extra: #","kind":"work""#),
                         registration(f.staffID, extra: #","k\u0069nd":"work""#), registration(f.staffID, from: "08:00", to: "08:00"),
                         registration(f.staffID).replacing("08:00:00Z", with: "08:00:30Z"), registration(f.staffID).replacing("2100-01-02T08", with: "2100-01-03T01"),
                         registration(f.staffID).replacing("2100", with: "2020"), "{}", "[]", ""] {
                checkFailure(try await f.register(body), .badRequest)
            }
            for key in ["", "x", UUID().uuidString + "0"] { checkFailure(try await f.register(registration(f.staffID), key: key), .badRequest) }
            let shift: Shift = try f.decode(await f.register(registration(f.staffID)))
            for body in [change("0"), change("\"1\""), change("1.0"), change("null"), change("1", extra: #","leaveCategory":"paid""#),
                         change("1", extra: #","leaveCategory":null"#), change("1", extra: #","kind":"leave""#),
                         change("1", extra: #","personID":"\#(f.staffID)""#), change("1", from: "09:00"), "{}", ""] {
                checkFailure(try await f.send(.put, "/shifts/\(shift.id)", body), .badRequest)
            }
            for body in [#"{"expectedRevision":true}"#, #"{"expectedRevision":1,"expectedRevision":1}"#, #"{"expectedRevision":1,"reason":"x"}"#, "{}", ""] {
                checkFailure(try await f.send(.post, "/shifts/\(shift.id)/cancel", body), .badRequest)
            }
            for name in ["", "  ", "佐\\n藤", "佐\\u200b藤", String(repeating: "川", count: 41)] {
                checkFailure(try await f.send(.put, "/members/\(f.staffID)/name", #"{"expectedRevision":0,"name":"\#(name)"}"#), .badRequest)
            }
            for query in ["", "?startsAt=2100-01-01T00:00:00Z", "?\(period)&limit=0", "?\(period)&limit=101", "?\(period)&after=\(shift.id)",
                          "?\(period)&afterStartsAt=2100-01-01T00:00:00Z", "?\(period)&after=x&afterStartsAt=2100-01-01T00:00:00Z",
                          "?\(period)&after=\(shift.id)&afterStartsAt=0001-01-01T00:00:00Z", "?\(period)&limit=1&limit=2", "?\(period)&person=x",
                          "?startsAt=2100-01-01T00:00:00Z&endsAt=2100-03-04T00:01:00Z"] {
                checkFailure(try await f.send(.get, "/shifts" + query), .badRequest)
            }
            for path in ["/shifts/\(shift.id)/changes?before=0", "/shifts/\(shift.id)/changes?after=1", "/members?before=1", "/members?after=x",
                         "/shifts/x/changes"] {
                checkFailure(try await f.send(.get, path), .badRequest)
            }
            checkFailure(try await f.send(.get, "/members", "{}"), .badRequest)
            let stored = try await f.stored()
            #expect(stored == 1)
        }
    }
}
