import class Foundation.Thread
import NIOCore
@testable import PostgresNIO
import Synchronization

// Only installed after authentication and the disposable DB checks. Keeping
// the fault in the test client's inbound pipeline avoids a proxy, credential
// forwarding or a second listener. Production still uses its real pool.
final class ConfirmationReplyLoss: Sendable {
    enum Point { case apply, commit }

    private let point: Point
    private let dropped = Mutex(false)
    private let inactive = Mutex(false)

    init(_ point: Point) { self.point = point }

    func arm(on connection: PostgresConnection) async throws {
        let channel = connection.channel
        try await channel.eventLoop.submit {
            try channel.pipeline.syncOperations.addHandler(
                ByteToMessageHandler(Frames(fault: self)), position: .first)
        }.get()
    }

    var didDrop: Bool { dropped.withLock { $0 } }
    var delayedAfterDisconnect: Bool { inactive.withLock { $0 } }

    private struct Frames: ByteToMessageDecoder {
        typealias InboundOut = ByteBuffer
        let fault: ConfirmationReplyLoss
        var sawBegin = false
        var sawApply = false

        mutating func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
            if fault.didDrop {
                buffer.clear()
                return .needMoreData
            }
            // PostgreSQL frames may be split or coalesced. Only look at
            // CommandComplete, never the row values or the outbound traffic.
            guard let length = buffer.getInteger(at: buffer.readerIndex + 1, as: Int32.self) else {
                return .needMoreData
            }
            guard (4...1_048_576).contains(length) else {
                context.close(promise: nil)
                return .needMoreData
            }
            guard let frame = buffer.readSlice(length: Int(length) + 1) else { return .needMoreData }
            if frame.getInteger(at: frame.readerIndex, as: UInt8.self) == UInt8(ascii: "C") {
                let tag = frame.getString(at: frame.readerIndex + 5, length: Int(length) - 4)
                if tag == "BEGIN\0" { sawBegin = true }
                if sawBegin && tag == "SELECT 1\0" { sawApply = true }
                if sawApply && tag == (fault.point == .commit ? "COMMIT\0" : "SELECT 1\0") {
                    fault.dropped.withLock { $0 = true }
                    buffer.clear()
                    context.close(promise: nil)
                    // Model a busy event loop after channelInactive, before
                    // the pool sees closeFuture. Delaying the caller instead
                    // would hide a lease returned during this interval.
                    if fault.point == .commit && !context.channel.isActive {
                        fault.inactive.withLock { $0 = true }
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                    return .needMoreData
                }
            }
            context.fireChannelRead(wrapInboundOut(frame))
            return .continue
        }
    }
}
