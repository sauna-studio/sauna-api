import Foundation
@testable import SaunaAPIDatabase
@testable import SaunaAPIIdentity
#if canImport(Darwin)
import Darwin
#else
import CDispatch
import CoreFoundation
import Glibc
#endif

enum WorkerDatabaseFile: String {
    case confirmation = "worker-password"
    case customer = "customer-password"
    case cancellation = "cancellation-password"
    case dispatch = "dispatch-password"
    case release = "release-password"
    case delivery = "delivery-password"
    case sessions = "customer-sessions"

    private func read(_ path: String, length: Int) throws -> Data {
        let file = URL(fileURLWithPath: path)
        let directory = file.deletingLastPathComponent()
        guard path.hasPrefix("/"), file.lastPathComponent == rawValue,
              directory.lastPathComponent.hasPrefix("sauna-integration-db-") else {
            throw LocalDatabaseError.invalidConfiguration
        }
        let parent = unsafe open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw LocalDatabaseError.invalidConfiguration }
        defer { _ = close(parent) }
        var info = stat()
        guard unsafe fstat(parent, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700 else {
            throw LocalDatabaseError.invalidConfiguration
        }
        let fd = unsafe openat(parent, rawValue, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw LocalDatabaseError.invalidConfiguration }
        defer { _ = close(fd) }
        guard unsafe fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o7777 == 0o600, info.st_size == length,
              let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: length + 1),
              bytes.count == length else { throw LocalDatabaseError.invalidConfiguration }
        return bytes
    }

    func password(_ path: String) throws -> String {
        guard self != .sessions else { throw LocalDatabaseError.invalidConfiguration }
        let bytes = try read(path, length: 48)
        guard bytes.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                   (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { throw LocalDatabaseError.invalidConfiguration }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The customer sessions, followed by the staff sessions of the same people.
    static func customerSessions(_ path: String) throws -> [AuthSessionToken] {
        let bytes = try Self.sessions.read(path, length: 2 * 30 * 32)
        return try stride(from: 0, to: bytes.count, by: 32).map { start in
            try AuthSessionToken(encoded: authEncode(bytes.subdata(in: start..<(start + 32))))
        }
    }
}
