import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import SaunaAPIDatabase
@testable import SaunaAPIIdentity

extension CancellationScenarios {
    private func environment(port: Int, customerFile: String, historyFile: String,
                             changes: [String: String] = [:]) -> [String: String] {
        ["SAUNA_LOCAL_AUTH": "1", "BIND_HOST": "127.0.0.1", "PORT": String(port),
         "PGHOST": "127.0.0.1", "PGPORT": "55433", "PGUSER": "sauna_app",
         "PGDATABASE": "sauna_cancellation_worker_test", "PGPASSWORD_FILE": customerFile,
         "SAUNA_HISTORY_PASSWORD_FILE": historyFile, "SAUNA_HISTORY_FACILITY_ID": east.uuidString.lowercased(),
         "SAUNA_HISTORY_RUN_ID": run].merging(changes) { $1 }
    }

    private func start(_ environment: [String: String], output: Pipe? = nil) throws -> Process {
        let process = Process()
        process.executableURL = try executableURL()
        process.environment = environment
        process.standardOutput = output ?? FileHandle.nullDevice
        process.standardError = output ?? FileHandle.nullDevice
        try process.run()
        return process
    }

    private func stop(_ process: Process) {
        guard process.isRunning else { return }
        _ = kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
    }

    private func send(_ path: String, customer: Int, port: Int, body: String? = nil, key: UUID? = nil, asStaff: Bool = false,
                      using session: URLSession) async throws -> (status: Int, body: [String: Any]) {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { throw LocalDatabaseError.unavailable }
        let auth = try asStaff ? staffToken(customer) : token(customer)
        var request = URLRequest(url: url)
        request.setValue(asStaff ? "http://localhost:5174" : "http://localhost:5173", forHTTPHeaderField: "Origin")
        request.setValue("__Host-sauna-\(asStaff ? "staff" : "customer")-session=" + auth.encoded, forHTTPHeaderField: "Cookie")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = Data(body.utf8)
            request.setValue(auth.csrfToken, forHTTPHeaderField: "X-Sauna-CSRF")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let key { request.setValue(key.uuidString, forHTTPHeaderField: "Idempotency-Key") }
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.value(forHTTPHeaderField: "Cache-Control") == "no-store",
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalDatabaseError.unavailable
        }
        return (http.statusCode, object)
    }

    private func verifyRunning(customerFile: String, historyFile: String) async throws {
        let port = Int.random(in: 49152...65535)
        let process = try start(environment(port: port, customerFile: customerFile, historyFile: historyFile))
        defer { stop(process) }
        let session = makeProbeSession()
        defer { session.invalidateAndCancel() }
        guard let health = URL(string: "http://127.0.0.1:\(port)/health") else { throw LocalDatabaseError.unavailable }
        try await waitForReadiness(
            childState: { process.isRunning ? .running : .exited(status: process.terminationStatus) },
            probe: { (try? await session.data(from: health)).map { ($0.1 as? HTTPURLResponse)?.statusCode == 200 } ?? false }
        )
        let list = "/facilities/\(east)/reservations"
        let page = try await send(list + "?scope=history&limit=20", customer: 3, port: port, using: session)
        guard page.status == 200, page.body["scope"] as? String == "history",
              let entries = page.body["reservations"] as? [[String: Any]], entries.count == 20,
              entries[0]["status"] as? String == "pending_payment",
              // This process can neither start a payment nor release the hold.
              entries[0]["actions"] as? [String] == [] else { throw LocalDatabaseError.unavailable }
        let detail = try await send(list + "/\(id(1, 1))?scope=history", customer: 1, port: port, using: session)
        guard detail.status == 200, let booking = detail.body["reservation"] as? [String: Any],
              booking["status"] as? String == "confirmed", booking["paymentStatus"] as? String == "paid",
              // This process cannot accept a cancellation, so it must not offer one.
              booking["actions"] as? [String] == [], (detail.body["items"] as? [Any])?.count == 2 else {
            throw LocalDatabaseError.unavailable
        }
        let refused = [
            try await send(list + "/\(id(1, 1))?scope=history", customer: 2, port: port, using: session).status,
            try await send(list + "?scope=history", customer: 9, port: port, using: session).status,
            try await send("/facilities/\(west)/reservations?scope=history", customer: 18, port: port, using: session).status,
        ]
        guard refused == [404, 401, 503] else { throw LocalDatabaseError.unavailable }
        let cancellations = "/facilities/\(east)/reservation-cancellations"
        let booking1 = id(1, 1), key = id(3, 1)
        for (path, body) in [
            ("/preview", #"{"reservationID":"\#(booking1)"}"#),
            ("", #"{"reservationID":"\#(booking1)","currency":"JPY","feeMinor":"0","refundMinor":"1000"}"#),
            ("/receipt", #"{"reservationID":"\#(booking1)","requestID":"\#(key)"}"#),
        ] {
            let result = try await send(cancellations + path, customer: 1, port: port, body: body,
                                        key: path.isEmpty ? key : nil, using: session)
            guard result.status == 503 else { throw LocalDatabaseError.unavailable }
        }
        // The dedicated login could run these functions. Confirm that nothing was recorded.
        guard try await submit(1, .outcome) == nil else { throw LocalDatabaseError.unavailable }
        process.terminate()
        try await waitForExit(process)
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw LocalDatabaseError.unavailable
        }
    }

    /// The refund scenarios continue with the first booking. No other scenario cancels the second one.
    func verifyCancellationExecutable(customerFile: String, historyFile: String) async throws {
        let accepting = ["SAUNA_LOCAL_CANCELLATION": "1"]
        let port = Int.random(in: 49152...65535)
        let process = try start(environment(port: port, customerFile: customerFile, historyFile: historyFile, changes: accepting))
        defer { stop(process) }
        let session = makeProbeSession()
        defer { session.invalidateAndCancel() }
        guard let health = URL(string: "http://127.0.0.1:\(port)/health") else { throw LocalDatabaseError.unavailable }
        try await waitForReadiness(
            childState: { process.isRunning ? .running : .exited(status: process.terminationStatus) },
            probe: { (try? await session.data(from: health)).map { ($0.1 as? HTTPURLResponse)?.statusCode == 200 } ?? false }
        )
        func post(_ path: String, _ person: Int, _ body: String, key: UUID? = nil, asStaff: Bool = false,
                  site: UUID? = nil) async throws -> (status: Int, body: [String: Any]) {
            try await send((asStaff ? "/staff" : "") + "/facilities/\(site ?? east)/reservation-cancellations" + path,
                           customer: person, port: port, body: body, key: key, asStaff: asStaff, using: session)
        }
        let own = Self.acceptedByExecutable, decided = 10, manager = 21, western = 18
        let detail = try await send("/facilities/\(east)/reservations/\(id(1, own))?scope=history", customer: own, port: port, using: session)
        guard (detail.body["reservation"] as? [String: Any])?["actions"] as? [String] == ["preview_cancellation"] else {
            throw LocalDatabaseError.unavailable
        }

        let application = #"{"reservationID":"\#(id(1, own))","currency":"JPY","feeMinor":"0","refundMinor":"1000"}"#
        let previewed = try await post("/preview", own, #"{"reservationID":"\#(id(1, own))"}"#)
        let accepted = try await post("", own, application, key: id(3, own))
        let repeated = try await post("", own, application, key: id(3, own))
        guard previewed.status == 200, previewed.body["refundMinor"] as? String == "1000", accepted.status == 200, repeated.status == 200,
              let time = accepted.body["acceptedAt"] as? String, repeated.body["acceptedAt"] as? String == time else {
            throw LocalDatabaseError.unavailable
        }

        let question = #"{"reservationID":"\#(id(1, decided))"}"#
        let decision = #"{"reservationID":"\#(id(1, decided))","reason":"flood","currency":"JPY","refundMinor":"1000"}"#
        // A manager elsewhere, then their own facility, which this process does not serve, as staff and as a customer.
        let refused = [
            try await post("", western, decision, key: id(3, decided), asStaff: true).status,
            try await post("/preview", western, #"{"reservationID":"\#(id(1, western))"}"#, asStaff: true, site: west).status,
            try await post("/preview", western, #"{"reservationID":"\#(id(1, western))"}"#, site: west).status,
        ]
        let open = try await post("/preview", manager, question, asStaff: true)
        let closed = try await post("", manager, decision, key: id(3, decided), asStaff: true)
        let after = try await post("/preview", manager, question, asStaff: true)
        guard refused == [404, 503, 404], open.body["state"] as? String == "available", closed.status == 200,
              after.body["state"] as? String == "accepted", after.body["acceptedBy"] as? String == "facility",
              try await submit(own, .outcome) != nil else { throw LocalDatabaseError.unavailable }
        process.terminate()
        try await waitForExit(process)
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw LocalDatabaseError.unavailable }

        for value in ["0", "", "true"] {
            try await verifyRefusedStart(["SAUNA_LOCAL_CANCELLATION": value], customerFile: customerFile, historyFile: historyFile)
        }
    }

    /// Runs last. The customer won the race for booking 29, which returns nothing within a day of the visit.
    /// The facility decided on the others, and nobody sent their refunds.
    func verifyReleaseExecutable(customerFile: String, historyFile: String, releaseFile: String) async throws {
        let store = CancellationReleaseStore(client: release, facilityID: east)
        func request(_ number: Int, _ path: CancellationReleaseRequest.Path) -> CancellationReleaseRequest {
            .init(facilityID: east, reservationID: id(1, number), requestID: id(3, number), path: path)
        }
        let listed = try await store.pending(after: nil, limit: 100)
        guard let ready = listed.first(where: { $0.reservationID == id(1, 29) }), ready.path == .withoutRefund,
              ![10, 13, 30, 19].contains(where: { number in listed.contains { $0.reservationID == id(1, number) } }),
              try await store.outcome(for: ready) == nil else { throw LocalDatabaseError.unavailable }

        let settings = ["SAUNA_LOCAL_CANCELLATION": "1", "SAUNA_RELEASE_PASSWORD_FILE": releaseFile]
        let output = Pipe()
        let process = try start(environment(port: Int.random(in: 49152...65535), customerFile: customerFile,
                                            historyFile: historyFile, changes: settings), output: output)
        defer { stop(process) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        var receipt: CancellationReleaseReceipt?
        while receipt == nil {
            guard process.isRunning, ContinuousClock.now < deadline else { throw LocalDatabaseError.unavailable }
            try await Task.sleep(for: .milliseconds(50))
            receipt = try await store.outcome(for: ready)
        }
        for number in [10, 13, 30, 19] {
            guard try await store.outcome(for: request(number, .afterRefund)) == nil else { throw LocalDatabaseError.unavailable }
        }
        process.terminate()
        try await waitForExit(process)
        let printed = String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self).lowercased()
        // Every synthetic facility, booking, person and application starts like this.
        guard process.terminationReason == .exit, process.terminationStatus == 0, !printed.contains("0200000"),
              try await store.pending(after: nil, limit: 100).contains(where: { $0.reservationID == id(1, 29) }) == false else {
            throw LocalDatabaseError.unavailable
        }

        let missing = releaseFile.replacingOccurrences(of: "/release-password", with: "/dispatch-password")
        for changes in [["SAUNA_RELEASE_PASSWORD_FILE": releaseFile],
                        settings.merging(["SAUNA_RELEASE_PASSWORD_FILE": missing]) { $1 },
                        settings.merging(["SAUNA_RELEASE_PASSWORD_FILE": "release-password"]) { $1 }] {
            try await verifyRefusedStart(changes, customerFile: customerFile, historyFile: historyFile)
        }
    }

    // The unchanged settings start in verifyRunning, so only the change can stop this process.
    private func verifyRefusedStart(_ changes: [String: String], customerFile: String, historyFile: String) async throws {
        let port = Int.random(in: 49152...65535)
        let output = Pipe()
        let process = try start(environment(port: port, customerFile: customerFile, historyFile: historyFile,
                                            changes: changes), output: output)
        defer { stop(process) }
        let session = makeProbeSession()
        defer { session.invalidateAndCancel() }
        guard let health = URL(string: "http://127.0.0.1:\(port)/health") else { throw LocalDatabaseError.unavailable }
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while process.isRunning {
            // HTTP must not start before the dedicated connection is verified.
            guard ContinuousClock.now < deadline, (try? await session.data(from: health)) == nil else {
                throw LocalDatabaseError.unavailable
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        // The fixed message also proves that no setting or driver error was printed.
        let printed = try output.fileHandleForReading.readToEnd() ?? Data()
        guard process.terminationReason == .exit, process.terminationStatus != 0,
              printed == Data("Sauna API failed to start or stopped unexpectedly.\n".utf8) else {
            throw LocalDatabaseError.unavailable
        }
    }

    func verifyHistoryExecutable(customerFile: String, historyFile: String) async throws {
        try await verifyRunning(customerFile: customerFile, historyFile: historyFile)
        for changes in [["SAUNA_HISTORY_RUN_ID": UUID().uuidString.lowercased()],
                        ["SAUNA_HISTORY_FACILITY_ID": west.uuidString],
                        ["SAUNA_LOCAL_EXPIRY_FACILITY_ID": east.uuidString],
                        ["SAUNA_HISTORY_FACILITY_ID": UUID().uuidString]] {
            try await verifyRefusedStart(changes, customerFile: customerFile, historyFile: historyFile)
        }
        let manager = FileManager.default
        let directory = manager.temporaryDirectory
            .appendingPathComponent("sauna-integration-db-" + UUID().uuidString.lowercased())
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let wrong = directory.appendingPathComponent("cancellation-password")
        try Data(repeating: 66, count: 48).write(to: wrong)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: wrong.path)
        try await verifyRefusedStart([:], customerFile: customerFile, historyFile: wrong.path)
    }
}
