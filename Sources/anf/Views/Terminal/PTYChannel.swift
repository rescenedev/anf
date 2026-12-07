import Foundation

/// Sole owner of a pty master fd.
///
/// EVERYTHING that touches the fd — read, write, resize ioctl, close — runs on
/// this object's private serial queue; callers only ever enqueue. That is the
/// whole ownership story: no other thread reads the fd number, so nothing can
/// write to a descriptor that was closed (and possibly reused by the OS for an
/// unrelated file) a moment earlier.
///
/// The fd is non-blocking (set by `pty_spawn`), so the queue itself never parks
/// in a syscall and close/resize are never stuck behind a stalled child.
///
/// It is a separate object from PTYProcess on purpose: queued work captures the
/// channel strongly, so `close()` still runs after the PTYProcess that owned it
/// has been deallocated.
final class PTYChannel: @unchecked Sendable {
    /// Called on the main queue with one coalesced chunk. `ack` MUST be called
    /// (any thread, once) when the consumer is ready for more — until then no
    /// further chunk is delivered and, past the high-water mark, the pty is not
    /// read. See `PTYOutputFlow`.
    typealias Delivery = (_ data: Data, _ ack: @escaping () -> Void) -> Void

    private static let readChunkSize = 64 * 1024

    private let queue = DispatchQueue(label: "com.anf.pty.io")

    // All state below is confined to `queue`.
    private var fd: Int32
    /// The fd while it waits for its dispatch sources to finish cancelling.
    private var closingFD: Int32 = -1
    private var liveSources = 0
    private var readSource: DispatchSourceRead?
    private var readSuspended = false
    private var writeSource: DispatchSourceWrite?
    /// Whether the write source is resumed (watching for writability).
    private var writeArmed = false
    private var writes: PTYWriteBuffer
    private var flow: PTYOutputFlow
    private var deliver: Delivery?
    private var onInputRefused: (() -> Void)?
    private let readBuffer = UnsafeMutableRawPointer.allocate(
        byteCount: PTYChannel.readChunkSize, alignment: 1)

    init(fd: Int32,
         writeCapacity: Int = PTYWriteBuffer.defaultCapacity,
         outputHighWater: Int = PTYOutputFlow.defaultHighWater) {
        self.fd = fd
        writes = PTYWriteBuffer(capacity: writeCapacity)
        flow = PTYOutputFlow(highWater: outputHighWater)
    }

    deinit {
        readBuffer.deallocate()
    }

    /// Begin reading. `onInputRefused` fires on main when a write was dropped
    /// because the pending-input cap was reached.
    func start(deliver: @escaping Delivery, onInputRefused: @escaping () -> Void) {
        queue.async { [self] in
            guard fd >= 0, readSource == nil else { return }
            self.deliver = deliver
            self.onInputRefused = onInputRefused
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler { [weak self] in self?.readAvailable() }
            src.setCancelHandler { [self] in sourceCancelled() }
            liveSources += 1
            readSource = src
            src.resume()
        }
    }

    /// Queue bytes for the child. Never blocks; order is preserved.
    func write(_ data: Data) {
        guard !data.isEmpty else { return }
        queue.async { [self] in
            guard fd >= 0 else { return }
            guard writes.enqueue(data) else {
                if let refused = onInputRefused { DispatchQueue.main.async(execute: refused) }
                return
            }
            drainWrites()
        }
    }

    func resize(cols: Int, rows: Int) {
        guard (1...Int(UInt16.max)).contains(cols), (1...Int(UInt16.max)).contains(rows) else { return }
        queue.async { [self] in
            guard fd >= 0 else { return }
            var ws = winsize()
            ws.ws_col = UInt16(cols); ws.ws_row = UInt16(rows)
            _ = ioctl(fd, TIOCSWINSZ, &ws)
        }
    }

    /// Close the master (hanging up the child's terminal). Idempotent.
    func close() {
        queue.async { [self] in closeLocked() }
    }

    // MARK: - Reading (on queue)

    private func readAvailable() {
        guard fd >= 0 else { return }
        let n = Darwin.read(fd, readBuffer, Self.readChunkSize)
        if n > 0 {
            let chunk = flow.received(Data(bytes: readBuffer, count: n))
            if let chunk { send(chunk) }
            if flow.shouldPauseReading, !readSuspended {
                readSource?.suspend()
                readSuspended = true
            }
        } else if n == 0 {
            closeLocked()                       // EOF
        } else if errno != EINTR && errno != EAGAIN {
            // EIO is how a pty master reports "the child side is gone".
            // EINTR / EAGAIN are not EOF: the source simply fires again.
            closeLocked()
        }
    }

    private func send(_ chunk: Data) {
        guard let deliver else { return }
        let ack: () -> Void = { [self] in
            queue.async { [self] in acknowledged() }
        }
        DispatchQueue.main.async { deliver(chunk, ack) }
    }

    private func acknowledged() {
        // Keep draining after close too: the child's last words (read just
        // before EOF) must still reach the screen.
        if let next = flow.acknowledged() { send(next) }
        if readSuspended, !flow.shouldPauseReading, let readSource {
            readSource.resume()
            readSuspended = false
        }
    }

    // MARK: - Writing (on queue)

    private func drainWrites() {
        let target = fd
        let result = writes.drain { buffer in
            let n = Darwin.write(target, buffer.baseAddress, buffer.count)
            if n >= 0 { return .wrote(n) }
            switch errno {
            case EAGAIN: return .wouldBlock
            case EINTR: return .interrupted
            default: return .failed
            }
        }
        switch result {
        case .blocked:
            armWriteSource()
        case .drained, .failed:
            // .failed: the child side is gone; the read path sees EOF/EIO and
            // closes. Either way stop watching for writability — a write source
            // left armed on an idle tty fires continuously.
            if writeArmed {
                writeSource?.suspend()
                writeArmed = false
            }
        }
    }

    private func armWriteSource() {
        guard !writeArmed else { return }
        if writeSource == nil {
            let src = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler { [weak self] in
                guard let self, self.fd >= 0 else { return }
                self.drainWrites()
            }
            src.setCancelHandler { [self] in sourceCancelled() }
            liveSources += 1
            writeSource = src
        }
        writeSource?.resume()
        writeArmed = true
    }

    // MARK: - Teardown (on queue)

    private func closeLocked() {
        guard fd >= 0 else { return }
        closingFD = fd
        fd = -1
        writes.removeAll()
        // A suspended source never runs its cancel handler (and must not be
        // released suspended), so resume before cancelling.
        if let readSource {
            if readSuspended { readSource.resume(); readSuspended = false }
            readSource.cancel()
        }
        if let writeSource {
            if !writeArmed { writeSource.resume() }
            writeArmed = false
            writeSource.cancel()
        }
        readSource = nil
        writeSource = nil
        closeFDIfUnwatched()
    }

    private func sourceCancelled() {
        liveSources -= 1
        closeFDIfUnwatched()
    }

    /// close(2) only once no dispatch source still watches the descriptor —
    /// closing under a live source lets the kernel hand the same number to a
    /// new file while the source can still fire for it.
    private func closeFDIfUnwatched() {
        guard closingFD >= 0, liveSources == 0 else { return }
        Darwin.close(closingFD)
        closingFD = -1
    }
}
