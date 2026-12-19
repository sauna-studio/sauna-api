import Foundation
import HummingbirdTesting
import PostgresNIO
import SaunaAPITestSupport
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Testing

@Suite(.serialized)
struct InventoryExpiryProcessTests {
    private func configuration() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment.filter {
            ["PGPASSWORD_FILE", "PGHOST", "PGPORT", "PGUSER", "PGDATABASE",
             "SAUNA_ASSERTION_PASSWORD_FILE", "SAUNA_ASSERTION_RUN_ID"].contains($0.key)
        }
        environment["BIND_HOST"] = "127.0.0.1"
        environment["SAUNA_LOCAL_AUTH"] = "1"
        return environment
    }

    @Test(.enabled(if: FixtureDatabase.isTarget(ProcessInfo.processInfo.environment),
                   "Requires the isolated PostgreSQL integration fixture"))
    func staleVerificationRunCannotStartTheScheduler() async throws {
        try await withCart(holdLifetime: 180) { fixture, client in
            let hold = try await fixture.hold(client)
            try await fixture.elapse(hold.holdID)
            let process = Process()
            process.executableURL = try executableURL()
            var environment = configuration()
            environment["PORT"] = String(Int.random(in: 49152...65535))
            environment["SAUNA_ASSERTION_RUN_ID"] = UUID().uuidString.lowercased()
            environment["SAUNA_LOCAL_EXPIRY_FACILITY_ID"] = fixture.facility.uuidString
            process.environment = environment
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            defer {
                if process.isRunning {
                    _ = kill(process.processIdentifier, SIGKILL)
                    process.waitUntilExit()
                }
            }
            try await waitForExit(process)
            #expect(process.terminationReason == .exit)
            #expect(process.terminationStatus != 0)
            try await fixture.counts(holds: 1, claims: 5)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PGDATABASE"] == "sauna_atlas_replay"
                   && ProcessInfo.processInfo.environment["PGPORT"] == "55433"
                   && ProcessInfo.processInfo.environment["PGPASSWORD_FILE"] != nil,
                   "Requires the isolated PostgreSQL integration fixture"), arguments: [false, true])
    func executableExpiresAnUnpaidHoldAndExitsWithSIGTERM(verification: Bool) async throws {
        try await withCart(holdLifetime: 180) { fixture, client in
            let hold = try await fixture.hold(client)
            try await fixture.elapse(hold.holdID)
            try await fixture.counts(holds: 1, claims: 5)

            let process = Process()
            process.executableURL = try executableURL()
            let port = Int.random(in: 49152...65535)
            var environment = configuration()
            if !verification {
                environment["SAUNA_ASSERTION_PASSWORD_FILE"] = nil
                environment["SAUNA_ASSERTION_RUN_ID"] = nil
            }
            environment["PORT"] = String(port)
            environment["SAUNA_LOCAL_EXPIRY_FACILITY_ID"] = fixture.facility.uuidString
            process.environment = environment
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            defer {
                if process.isRunning {
                    _ = kill(process.processIdentifier, SIGKILL)
                    process.waitUntilExit()
                }
            }

            let session = makeProbeSession()
            defer { session.invalidateAndCancel() }
            let health = try #require(URL(string: "http://127.0.0.1:\(port)/health"))
            try await waitForReadiness(
                childState: {
                    if process.isRunning { return .running }
                    return .exited(status: process.terminationStatus)
                },
                probe: {
                    let expired = try await fixture.base.pool.query("""
                        SELECT id FROM public.inventory_holds
                        WHERE facility_id=\(fixture.facility) AND id=\(hold.holdID) AND state='expired'
                        """).collect()
                    guard expired.count == 1, let (_, response) = try? await session.data(from: health) else {
                        return false
                    }
                    return (response as? HTTPURLResponse)?.statusCode == 200
                }
            )
            try await fixture.counts(holds: 1, claims: 0, released: 5)
            process.terminate()
            try await waitForExit(process)
            #expect(process.terminationReason == .exit)
            #expect(process.terminationStatus == 0)
        }
    }
}
