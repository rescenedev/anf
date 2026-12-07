import Foundation

/// Result of one non-blocking write attempt on the pty master, decoupled from
/// errno so the queueing logic below is testable without a real pty.
enum PTYWriteOutcome: Equatable {
    case wrote(Int)
    /// EAGAIN — the kernel's tty input buffer is full (the child isn't reading).
    case wouldBlock
    /// EINTR — nothing was written; retry immediately.
    case interrupted
    /// Anything else (EIO once the child side is gone, EBADF…): give up.
    case failed
}

/// Keyboard/paste bytes waiting for the pty master to accept them, in order.
///
/// The master is non-blocking, so a child that isn't reading (`sleep 60`, a
/// stalled ssh) accepts only a kernel buffer's worth (~1 KB on macOS) and the
/// rest has to wait here instead of parking the main thread inside write(2).
struct PTYWriteBuffer {
    enum DrainResult: Equatable {
        /// Everything queued was written.
        case drained
        /// The fd is full; call `drain` again when it becomes writable.
        case blocked
        /// The fd is dead; the queue was discarded.
        case failed
    }

    /// Hard cap on queued-but-unwritten input. A child that never reads would
    /// otherwise let repeated pastes grow this forever. Past the cap a chunk is
    /// REFUSED WHOLE rather than truncated: half a paste (or half a UTF-8 /
    /// bracketed-paste sequence) arriving later is worse than none of it, and
    /// the caller can tell the user. 8 MiB is far beyond any deliberate paste.
    static let defaultCapacity = 8 * 1024 * 1024
    /// Bytes offered to one write(2). The tty takes far less per call; this only
    /// bounds how much of a huge chunk is pinned per attempt.
    static let maxWriteSize = 64 * 1024

    let capacity: Int
    private var chunks: [Data] = []
    /// Bytes of `chunks[0]` already written (partial write bookkeeping).
    private var headOffset = 0
    private(set) var pendingBytes = 0

    init(capacity: Int = PTYWriteBuffer.defaultCapacity) {
        self.capacity = capacity
    }

    var isEmpty: Bool { pendingBytes == 0 }

    /// Queue `data` behind what is already pending. Returns false (and queues
    /// nothing) when it would push the queue past `capacity`.
    mutating func enqueue(_ data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        guard pendingBytes + data.count <= capacity else { return false }
        chunks.append(data)
        pendingBytes += data.count
        return true
    }

    /// Write as much as `write` accepts, preserving byte order across partial
    /// writes. `write` gets a non-empty buffer and reports what happened.
    mutating func drain(_ write: (UnsafeRawBufferPointer) -> PTYWriteOutcome) -> DrainResult {
        while let head = chunks.first {
            let remaining = head.count - headOffset
            let size = min(remaining, Self.maxWriteSize)
            let offset = headOffset
            let outcome = head.withUnsafeBytes { raw in
                write(UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + size)]))
            }
            switch outcome {
            case .wrote(let n):
                // A zero-byte "success" would spin this loop forever; treat it
                // like a full buffer and wait for the next writable event.
                guard n > 0 else { return .blocked }
                consume(min(n, size))
            case .interrupted:
                continue
            case .wouldBlock:
                return .blocked
            case .failed:
                removeAll()
                return .failed
            }
        }
        return .drained
    }

    mutating func removeAll() {
        chunks = []
        headOffset = 0
        pendingBytes = 0
    }

    private mutating func consume(_ n: Int) {
        pendingBytes -= n
        headOffset += n
        if headOffset >= chunks[0].count {
            chunks.removeFirst()
            headOffset = 0
        }
    }
}

/// Coalescing + backpressure bookkeeping for pty → terminal-view output.
///
/// At most ONE chunk is in flight to the consumer at a time. Bytes read while
/// it is in flight pile up here and go out as a single chunk on the ack, so a
/// flood (`yes`, `cat bigfile`) costs the main thread one hop per consumed
/// chunk instead of one per 4 KB read — and an idle terminal still delivers the
/// first byte of a keystroke echo immediately, with no timer in the path.
struct PTYOutputFlow {
    /// Once this much is waiting behind the in-flight chunk the reader must stop
    /// reading the pty. The kernel's tty buffer then fills and the child blocks
    /// in write(2) — real backpressure, so memory stays bounded and Ctrl-C is
    /// never queued behind megabytes of stale output.
    static let defaultHighWater = 256 * 1024

    let highWater: Int
    private(set) var pending = Data()
    private(set) var awaitingAck = false

    init(highWater: Int = PTYOutputFlow.defaultHighWater) {
        self.highWater = highWater
    }

    var shouldPauseReading: Bool { pending.count >= highWater }

    /// Bytes arrived from the pty. Returns the chunk to deliver now, or nil when
    /// one is already in flight (the bytes wait for its ack).
    mutating func received(_ data: Data) -> Data? {
        pending.append(data)
        return takeIfIdle()
    }

    /// The consumer finished the in-flight chunk. Returns the next chunk, if any.
    mutating func acknowledged() -> Data? {
        awaitingAck = false
        return takeIfIdle()
    }

    private mutating func takeIfIdle() -> Data? {
        guard !awaitingAck, !pending.isEmpty else { return nil }
        awaitingAck = true
        let chunk = pending
        pending = Data()
        return chunk
    }
}
