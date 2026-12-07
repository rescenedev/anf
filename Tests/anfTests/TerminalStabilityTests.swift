import Foundation
import CryptoKit
@testable import anf

/// Regressions from the terminal stability audit: input that must never block
/// or get truncated, output backpressure, and child/fd teardown. The pure
/// queueing logic is tested directly; the rest runs real children on a real pty
/// (only /bin tools, a few hundred ms each).
func runTerminalStabilityTests() {
    runPTYWriteBufferTests()
    runPTYOutputFlowTests()
    runPTYProcessTests()
}

// MARK: - Pure logic

private func runPTYWriteBufferTests() {
    /// A fake fd: accepts bytes according to a script of outcomes, recording
    /// what was "written" so order and completeness can be checked.
    final class FakeFD {
        var script: [PTYWriteOutcome]
        var written = Data()
        var calls = 0
        init(_ script: [PTYWriteOutcome]) { self.script = script }
        func write(_ buf: UnsafeRawBufferPointer) -> PTYWriteOutcome {
            calls += 1
            let outcome = script.isEmpty ? .wrote(buf.count) : script.removeFirst()
            if case .wrote(let n) = outcome { written.append(contentsOf: buf.prefix(n)) }
            return outcome
        }
    }

    T.group("PTYWriteBuffer keeps byte order across partial writes") {
        var buf = PTYWriteBuffer()
        T.expect(buf.enqueue(Data("hello ".utf8)), "first chunk queued")
        T.expect(buf.enqueue(Data("world".utf8)), "second chunk queued")
        let fd = FakeFD([.wrote(2), .wrote(1), .wrote(3), .wrote(4)])
        T.equal(buf.drain(fd.write), .drained, "drains fully")
        T.equal(String(decoding: fd.written, as: UTF8.self), "hello world", "nothing lost or reordered")
        T.expect(buf.isEmpty, "queue is empty after a full drain")
    }

    T.group("PTYWriteBuffer waits on EAGAIN and retries on EINTR") {
        var buf = PTYWriteBuffer()
        _ = buf.enqueue(Data("abcdef".utf8))
        let fd = FakeFD([.wrote(2), .interrupted, .wrote(1), .wouldBlock])
        T.equal(buf.drain(fd.write), .blocked, "EAGAIN parks the rest")
        T.equal(String(decoding: fd.written, as: UTF8.self), "abc", "EINTR lost nothing")
        T.equal(buf.pendingBytes, 3, "the unwritten tail is still queued")
        _ = buf.enqueue(Data("gh".utf8))
        T.equal(buf.drain(fd.write), .drained, "resumes when writable")
        T.equal(String(decoding: fd.written, as: UTF8.self), "abcdefgh", "tail then later input, in order")
    }

    T.group("PTYWriteBuffer is bounded and survives odd input") {
        var buf = PTYWriteBuffer(capacity: 10)
        T.expect(buf.enqueue(Data()), "empty data is accepted as a no-op (used to trap)")
        T.expect(buf.isEmpty, "empty data queues nothing")
        T.expect(buf.enqueue(Data(repeating: 1, count: 8)), "under the cap")
        T.expect(!buf.enqueue(Data(repeating: 2, count: 3)), "a chunk past the cap is refused")
        T.equal(buf.pendingBytes, 8, "a refused chunk is refused whole, not truncated")
        T.expect(buf.enqueue(Data(repeating: 3, count: 2)), "exactly filling the cap is fine")

        let dead = FakeFD([.wrote(4), .failed])
        T.equal(buf.drain(dead.write), .failed, "a dead fd fails the drain")
        T.expect(buf.isEmpty, "and discards the queue instead of retrying forever")

        var stuck = PTYWriteBuffer()
        _ = stuck.enqueue(Data("x".utf8))
        let zero = FakeFD([.wrote(0)])
        T.equal(stuck.drain(zero.write), .blocked, "a zero-byte write can't spin the loop")
        T.equal(zero.calls, 1, "one attempt, then wait")

        var big = PTYWriteBuffer()
        _ = big.enqueue(Data(repeating: 7, count: PTYWriteBuffer.maxWriteSize * 2 + 5))
        let fd = FakeFD([])
        T.equal(big.drain(fd.write), .drained, "large chunk drains")
        T.equal(fd.calls, 3, "offered in bounded slices")
        T.equal(fd.written.count, PTYWriteBuffer.maxWriteSize * 2 + 5, "every byte written")
    }
}

private func runPTYOutputFlowTests() {
    T.group("PTYOutputFlow delivers one chunk at a time and coalesces the rest") {
        var flow = PTYOutputFlow(highWater: 10)
        T.equal(flow.received(Data("a".utf8)), Data("a".utf8), "idle: first bytes go out immediately")
        T.isNil(flow.received(Data("bc".utf8)), "in flight: later bytes wait")
        T.isNil(flow.received(Data("de".utf8)), "…and keep waiting")
        T.expect(!flow.shouldPauseReading, "below high water keeps reading")
        T.isNil(flow.received(Data("0123456".utf8)), "still one in flight")
        T.expect(flow.shouldPauseReading, "at high water the reader must stop")
        T.equal(flow.acknowledged(), Data("bcde0123456".utf8), "ack releases ONE coalesced chunk, in order")
        T.expect(!flow.shouldPauseReading, "draining lifts the pause")
        T.isNil(flow.acknowledged(), "nothing pending → nothing to deliver")
        T.equal(flow.received(Data("z".utf8)), Data("z".utf8), "idle again: immediate")
    }
}

// MARK: - Real pty

private func runPTYProcessTests() {
    func pump(seconds: TimeInterval = 10, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }
    func alive(_ pid: pid_t) -> Bool { Darwin.kill(pid, 0) == 0 }

    /// Collects output; acks automatically unless `autoAck` is turned off.
    final class Sink {
        var data = Data()
        var deliveries = 0
        var autoAck = true
        var held: [() -> Void] = []
        var exited = false
        var text: String { String(decoding: data, as: UTF8.self) }
        func attach(_ pty: PTYProcess) {
            pty.onOutput = { [self] chunk, ack in
                data.append(chunk); deliveries += 1
                if autoAck { ack() } else { held.append(ack) }
            }
            pty.onExit = { [self] _ in exited = true }
        }
        func releaseHeld() { let h = held; held = []; h.forEach { $0() } }
    }

    T.group("pty round-trip: input is echoed back by the child") {
        let pty = PTYProcess(); let sink = Sink(); sink.attach(pty)
        guard pty.spawn(executable: "/bin/cat", args: []) else {
            T.expect(false, "spawn /bin/cat on a pty"); return
        }
        pty.write("hello-pty\n")
        pty.write(Data())                       // used to trap on baseAddress!
        pump { sink.text.components(separatedBy: "hello-pty").count >= 3 }
        T.expect(sink.text.components(separatedBy: "hello-pty").count >= 3,
                 "tty echo + cat's own copy both arrive (got \(sink.text.debugDescription))")
        pty.kill()
        pump { sink.exited }
        T.expect(sink.exited, "kill() ends the child and onExit fires")
        T.isNil(pty.runningPID, "a reaped child is no longer signalable")
    }

    T.group("writing to a child that never reads does not block the caller") {
        let pty = PTYProcess(); let sink = Sink(); sink.attach(pty)
        guard pty.spawn(executable: "/bin/sleep", args: ["30"]) else {
            T.expect(false, "spawn /bin/sleep"); return
        }
        var refused = 0
        pty.onInputRefused = { refused += 1 }
        let start = Date()
        // Complete lines nobody reads: the tty's ~1 KB input queue fills and
        // stays full. (Without newlines a canonical tty just discards the
        // overflow, which would hide the stall.)
        let line = Data((String(repeating: "x", count: 63) + "\n").utf8)
        let megabyte = Data((0..<(1024 * 1024 / line.count)).flatMap { _ in line })
        for _ in 0..<9 { pty.write(megabyte) }
        let elapsed = Date().timeIntervalSince(start)
        T.expect(elapsed < 1.0, "9 MB into a stalled child returned in \(elapsed)s (used to hang)")
        pump(seconds: 3) { refused > 0 }
        T.equal(refused, 1, "input past the 8 MiB cap is refused whole, and reported")
        pty.kill()
        pump { sink.exited }
        T.expect(sink.exited, "the stalled child is still killable with input pending")
    }

    T.group("a large paste arrives complete and in order") {
        let pty = PTYProcess(); let sink = Sink(); sink.attach(pty)
        let count = 300_000
        // Raw mode so the tty passes bytes through untouched; READY marks the
        // moment stty has taken effect (writing earlier would hit the 1 KB
        // canonical line limit). No output newline translation either way.
        guard pty.spawn(executable: "/bin/sh",
                        args: ["-c", "stty raw -echo; echo READY; head -c \(count) | /sbin/md5; sleep 0.2"]) else {
            T.expect(false, "spawn /bin/sh"); return
        }
        pump { sink.text.contains("READY") }
        T.expect(sink.text.contains("READY"), "child reached raw mode")
        var payload = Data(capacity: count)
        for i in 0..<count { payload.append(UInt8(truncatingIfNeeded: i &* 31 &+ i / 251)) }
        // Several chunks, so ordering across queued chunks is exercised too.
        let step = 70_001
        var offset = 0
        while offset < count {
            pty.write(payload.subdata(in: offset..<min(offset + step, count)))
            offset += step
        }
        let expected = Insecure.MD5.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        pump(seconds: 20) { sink.text.contains(expected) || sink.exited }
        T.expect(sink.text.contains(expected),
                 "300 KB crossed the ~1 KB tty buffer intact (partial writes + EAGAIN)")
        pty.kill()
        pump { sink.exited }
    }

    T.group("output backpressure: an unacked consumer stops the flood, and nothing is lost") {
        let pty = PTYProcess(); let sink = Sink(); sink.attach(pty)
        sink.autoAck = false
        let count = 3_000_000
        guard pty.spawn(executable: "/bin/sh",
                        args: ["-c", "stty raw; head -c \(count) /dev/zero | tr '\\0' 'x'; sleep 0.2"]) else {
            T.expect(false, "spawn /bin/sh"); return
        }
        pump(seconds: 5) { sink.deliveries >= 1 }
        T.equal(sink.deliveries, 1, "first chunk is delivered immediately")
        pump(seconds: 1.0) { false }            // let the child flood as hard as it can
        T.equal(sink.deliveries, 1, "no second chunk while the first is unacked")
        T.expect(!sink.exited, "the producer is blocked on the full tty, not finished")
        let firstChunk = sink.data.count

        sink.releaseHeld()
        pump(seconds: 5) { sink.deliveries >= 2 }
        let second = sink.data.count - firstChunk
        T.expect(second >= PTYOutputFlow.defaultHighWater
                 && second <= PTYOutputFlow.defaultHighWater + 64 * 1024,
                 "the backlog behind an unacked chunk is coalesced into one bounded chunk (\(second) bytes)")

        sink.autoAck = true
        sink.releaseHeld()
        pump(seconds: 30) { sink.data.count >= count || sink.exited }
        pump(seconds: 2) { sink.data.count >= count }
        T.equal(sink.data.filter { $0 == UInt8(ascii: "x") }.count, count,
                "every byte arrives once the consumer catches up")
        pty.kill()
        pump { sink.exited }
    }

    T.group("a child inherits nothing but its tty") {
        // An earlier terminal's master used to leak into every later shell,
        // so closing the earlier terminal could never hang up its child.
        let first = PTYProcess(); let firstSink = Sink(); firstSink.attach(first)
        guard first.spawn(executable: "/bin/cat", args: []) else {
            T.expect(false, "spawn /bin/cat"); return
        }
        // A plain inheritable descriptor at a number nothing else uses, standing
        // in for any file/socket the app has open without close-on-exec.
        let marker: Int32 = 77
        let devNull = open("/dev/null", O_RDONLY)
        dup2(devNull, marker)
        close(devNull)
        defer { close(marker) }
        let second = PTYProcess(); let sink = Sink(); sink.attach(second)
        // `ls` itself holds two extra fds (3 and 4) while listing.
        guard second.spawn(executable: "/bin/sh",
                           args: ["-c", "echo FDS:$(ls /dev/fd | tr '\\n' ' '):END; sleep 0.2"]) else {
            T.expect(false, "spawn /bin/sh"); return
        }
        pump { sink.text.contains(":END") }
        let listed = sink.text.components(separatedBy: "FDS:").last?
            .components(separatedBy: ":END").first?
            .split(separator: " ").compactMap { Int($0) } ?? []
        T.expect(listed.contains(0) && listed.contains(2), "fd listing parsed (\(sink.text.debugDescription))")
        T.expect(!listed.contains(Int(marker)), "an inheritable app descriptor did not leak into the child")
        T.expect((listed.max() ?? 99) <= 4, "only stdin/stdout/stderr (+ls's own) are open: \(listed)")
        first.kill(); second.kill()
        pump { firstSink.exited && sink.exited }
        T.expect(firstSink.exited, "the first terminal's child hangs up while a later one existed")
    }

    T.group("kill() ends an interactive zsh (which ignores SIGTERM)") {
        guard FileManager.default.isExecutableFile(atPath: "/bin/zsh") else { return }
        let pty = PTYProcess(); let sink = Sink(); sink.attach(pty)
        guard pty.spawn(executable: "/bin/zsh", args: ["-f", "-i"]) else {
            T.expect(false, "spawn /bin/zsh"); return
        }
        pump(seconds: 5) { !sink.data.isEmpty }   // prompt is up → signals are set
        let start = Date()
        pty.kill()
        pump(seconds: 5) { sink.exited }
        T.expect(sink.exited, "zsh exited on hangup")
        T.expect(Date().timeIntervalSince(start) < 1.5, "…from SIGHUP itself, before the SIGKILL grace")
    }

    T.group("a child that ignores SIGHUP is SIGKILLed after the grace period") {
        let pty = PTYProcess(); let sink = Sink(); sink.attach(pty)
        pty.killGrace = 0.3
        guard pty.spawn(executable: "/bin/sh",
                        args: ["-c", "trap '' HUP; echo ARMED; while :; do sleep 1; done"]) else {
            T.expect(false, "spawn /bin/sh"); return
        }
        pump { sink.text.contains("ARMED") }
        pty.kill()
        pump(seconds: 0.15) { sink.exited }
        T.expect(!sink.exited, "SIGHUP alone does not stop it")
        pump(seconds: 5) { sink.exited }
        T.expect(sink.exited, "escalation kills it")
    }

    T.group("dropping a PTYProcess without kill() still ends its child") {
        var pid: pid_t = 0
        do {
            let pty = PTYProcess()
            guard pty.spawn(executable: "/bin/cat", args: []) else {
                T.expect(false, "spawn /bin/cat"); return
            }
            pid = pty.runningPID ?? 0
            T.expect(pid > 0 && alive(pid), "child is running")
        }
        // Deallocated here: deinit hangs up and closes the master.
        pump(seconds: 5) { !alive(pid) }
        T.expect(!alive(pid), "child was hung up and reaped after dealloc")
    }
}
