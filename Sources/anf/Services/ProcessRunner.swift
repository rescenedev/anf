import Foundation

/// How one external-tool run ended, plus what it wrote to stdout.
struct ProcessResult: Sendable {
    enum End: Sendable, Equatable {
        case exited          // ran to completion; `status` holds the exit code
        case timedOut        // outran its timeout and was killed
        case cancelled       // the caller's CancelFlag was set and it was killed
        case outputCapped    // hit the line/byte cap and was killed (output is truncated)
        case launchFailed    // never started (missing/non-executable binary)
    }
    let stdout: Data
    /// Exit code when the tool exited on its own; nil when it was killed by us or
    /// by a signal, or never launched.
    let status: Int32?
    let end: End

    /// Ran to completion with exit code 0 — the only state whose output is whole.
    var succeeded: Bool { end == .exited && status == 0 }

    /// stdout as non-empty lines. Lossy UTF-8: tools that emit some binary bytes
    /// (`unzip -p` over a whole archive) must not nuke the entire output — invalid
    /// bytes become U+FFFD and valid text is preserved.
    func lines(max: Int = .max) -> [String] {
        String(decoding: stdout, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .prefix(max).map(String.init)
    }
}

/// Spawns a tool and collects its stdout with a hard bound on time, memory and
/// lifetime. Foundation's `Process` + `readDataToEndOfFile` could guarantee none
/// of the three:
///
/// - **Time.** `terminate()` signals only the direct child. With `sh -c "a | b"`
///   (or any tool that forks) the grandchildren keep the stdout pipe open, so the
///   blocking read never returned and the "timeout" was a no-op. Here the child
///   leads its own process group, the whole group is signalled, and the reader
///   polls with a deadline instead of blocking on EOF — it returns on time no
///   matter who still holds the pipe.
/// - **Memory.** Output was buffered whole and only then trimmed to `maxLines`.
///   Here the reader stops (and kills the tool) the moment the line or byte cap
///   is reached, so a tool emitting gigabytes costs at most the cap.
/// - **Lifetime.** There was no way to stop a run early, so a superseded search
///   kept its `fd`/`rg` child alive to the end. A `CancelFlag` now ends it within
///   one poll slice.
enum ProcessRunner {
    /// Default stdout byte cap. Generous for listings and document XML, small
    /// enough that a runaway tool can't exhaust memory.
    static let defaultMaxBytes = 64 << 20

    /// How often the reader wakes to check the cancel flag / deadline while the
    /// tool is silent. Bounds cancel latency; cheap (a poll syscall).
    private static let slice: Int32 = 50   // ms

    /// After the direct child has exited, how long to keep waiting for EOF when
    /// nothing more arrives. A grandchild that daemonized (sshfs, an ssh
    /// ControlMaster) or an fd leaked into an unrelated fork can hold the pipe
    /// open indefinitely; the tool's own output is complete by then.
    private static let orphanGrace: UInt64 = 1_000_000_000   // ns

    static func run(_ exe: String, _ args: [String],
                    cwd: URL? = nil, stdin: String? = nil, env: [String: String]? = nil,
                    maxLines: Int? = nil, maxBytes: Int = defaultMaxBytes,
                    discardOutput: Bool = false,
                    timeout: TimeInterval? = nil, cancel: CancelFlag? = nil) -> ProcessResult {
        if cancel?.isSet == true { return ProcessResult(stdout: Data(), status: nil, end: .cancelled) }

        var outFDs: [Int32] = [-1, -1]
        guard pipe(&outFDs) == 0 else { return ProcessResult(stdout: Data(), status: nil, end: .launchFailed) }
        var inFDs: [Int32] = [-1, -1]
        if stdin != nil, pipe(&inFDs) != 0 {
            close(outFDs[0]); close(outFDs[1])
            return ProcessResult(stdout: Data(), status: nil, end: .launchFailed)
        }
        let pid = spawn(exe, args, cwd: cwd, env: env,
                        stdinFD: stdin == nil ? nil : inFDs[0], stdoutFD: outFDs[1])
        // The child owns its ends now; ours must close or we'd never see EOF.
        close(outFDs[1])
        if inFDs[0] >= 0 { close(inFDs[0]) }
        guard let pid else {
            close(outFDs[0])
            if inFDs[1] >= 0 { close(inFDs[1]) }
            return ProcessResult(stdout: Data(), status: nil, end: .launchFailed)
        }

        let readFD = outFDs[0]
        setNonBlocking(readFD)
        var writeFD = inFDs[1]
        let input = Array((stdin ?? "").utf8)
        var inputOffset = 0
        if writeFD >= 0 {
            setNonBlocking(writeFD)
            // A tool that exits before reading its stdin must give us EPIPE, not
            // a process-wide SIGPIPE that would take the whole app down.
            _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)
            if input.isEmpty { close(writeFD); writeFD = -1 }
        }

        let start = DispatchTime.now().uptimeNanoseconds
        let deadline = timeout.map { start + UInt64(max(0, $0) * 1_000_000_000) }
        var out = Data()
        var lineCount = 0
        var lineHasContent = false
        var end = ProcessResult.End.exited
        var exited = false                 // direct child is a zombie (not reaped yet)
        var quietSince = start             // last output, or the moment the child exited
        var buffer = [UInt8](repeating: 0, count: 64 << 10)

        reading: while true {
            if cancel?.isSet == true { end = .cancelled; break }
            let now = DispatchTime.now().uptimeNanoseconds
            if let deadline, now >= deadline { end = .timedOut; break }
            if !exited, hasExited(pid) { exited = true; quietSince = now }
            if exited, now - quietSince > orphanGrace { break }

            var fds = [pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)]
            if writeFD >= 0 { fds.append(pollfd(fd: writeFD, events: Int16(POLLOUT), revents: 0)) }
            var wait = slice
            if let deadline { wait = Int32(min(UInt64(slice), (deadline - now) / 1_000_000 + 1)) }
            let ready = poll(&fds, nfds_t(fds.count), wait)
            if ready < 0 { if errno == EINTR { continue }; break }
            if ready == 0 { continue }

            if fds.count > 1, fds[1].revents != 0 {
                let n = input.withUnsafeBytes {
                    write(writeFD, $0.baseAddress! + inputOffset, input.count - inputOffset)
                }
                if n > 0 { inputOffset += n }
                let fatal = n < 0 && errno != EAGAIN && errno != EINTR
                if inputOffset >= input.count || fatal { close(writeFD); writeFD = -1 }
            }

            guard fds[0].revents != 0 else { continue }
            let n = read(readFD, &buffer, buffer.count)
            if n == 0 { break }                                    // EOF: every writer is gone
            if n < 0 { if errno == EAGAIN || errno == EINTR { continue }; break }
            quietSince = DispatchTime.now().uptimeNanoseconds
            // Run only for its exit status: drain and drop, so no amount of chatter
            // (git listing every committed file) can trip a cap and get it killed.
            if discardOutput { continue }
            var take = n
            if let maxLines {
                // Count only non-empty lines, matching `lines()` — so the cap means
                // "this many results", not "this many newlines".
                buffer.withUnsafeBytes { raw in
                    let base = raw.baseAddress!
                    var at = 0
                    while at < n {
                        guard let hit = memchr(base + at, 0x0A, n - at) else {
                            lineHasContent = true; break       // tail of an unfinished line
                        }
                        let newline = base.distance(to: UnsafeRawPointer(hit))
                        if newline > at || lineHasContent { lineCount += 1 }
                        lineHasContent = false
                        at = newline + 1
                        if lineCount >= maxLines { take = at; end = .outputCapped; break }
                    }
                }
            }
            if out.count + take > maxBytes { take = max(0, maxBytes - out.count); end = .outputCapped }
            out.append(contentsOf: buffer[0..<take])
            if end == .outputCapped { break reading }
        }

        if writeFD >= 0 { close(writeFD) }
        close(readFD)

        if end != .exited {
            killGroup(pid)
            reap(pid, patience: 1.0)
            return ProcessResult(stdout: out, status: nil, end: end)
        }
        // stdout is closed (or orphan-held): wait for the exit code, still inside
        // the caller's deadline — a tool that closes stdout and then lingers must
        // not outlive its timeout either.
        var backoff: UInt32 = 200          // µs, doubling to 20 ms
        while true {
            if let reaped = reap(pid, patience: 0) {
                return ProcessResult(stdout: out, status: reaped.code, end: .exited)
            }
            let late = deadline.map { DispatchTime.now().uptimeNanoseconds >= $0 } ?? false
            if late || cancel?.isSet == true {
                killGroup(pid)
                reap(pid, patience: 1.0)
                return ProcessResult(stdout: out, status: nil, end: late ? .timedOut : .cancelled)
            }
            usleep(backoff)
            backoff = min(backoff * 2, 20_000)
        }
    }

    // MARK: - Spawn

    /// posix_spawn rather than Foundation.Process because Process can't put the
    /// child in its own process group — and without one there is nothing to
    /// signal but the direct child (see the type comment).
    private static func spawn(_ exe: String, _ args: [String], cwd: URL?, env: [String: String]?,
                              stdinFD: Int32?, stdoutFD: Int32) -> pid_t? {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        if let stdinFD {
            posix_spawn_file_actions_adddup2(&actions, stdinFD, 0)
        } else {
            // Never inherit our stdin: in its own (background) process group a
            // tool that reads the terminal would be stopped by SIGTTIN and hang.
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        }
        posix_spawn_file_actions_adddup2(&actions, stdoutFD, 1)
        // stderr → /dev/null, not a pipe: an unread pipe fills at ~64 KB and then
        // blocks the child on its stderr write forever (ET-001).
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        if let cwd { posix_spawn_file_actions_addchdir_np(&actions, cwd.path) }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // CLOEXEC_DEFAULT: the child gets ONLY fds 0–2. Otherwise the pipe ends of
        // every other in-flight run leak into it and hold those pipes open.
        // SETSIGDEF/SETSIGMASK: don't hand down ignored signals (an inherited
        // SIG_IGN on SIGPIPE keeps `yes | head`-style producers alive forever).
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
            | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attr, Int16(flags))
        posix_spawnattr_setpgroup(&attr, 0)
        var allSignals = sigset_t(), noSignals = sigset_t()
        sigfillset(&allSignals); sigemptyset(&noSignals)
        posix_spawnattr_setsigdefault(&attr, &allSignals)
        posix_spawnattr_setsigmask(&attr, &noSignals)

        // Merge onto the inherited environment (keep PATH etc.); caller's keys win.
        let merged = ProcessInfo.processInfo.environment.merging(env ?? [:]) { _, new in new }
        var argv: [UnsafeMutablePointer<CChar>?] = ([exe] + args).map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = merged.map { strdup("\($0)=\($1)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }

        var pid: pid_t = 0
        return posix_spawn(&pid, exe, &actions, &attr, &argv, &envp) == 0 ? pid : nil
    }

    private static func setNonBlocking(_ fd: Int32) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    }

    // MARK: - Exit / kill

    /// Whether the direct child has exited, WITHOUT reaping it. While it stays a
    /// zombie its pid — and therefore the process-group id — can't be recycled,
    /// which is what makes a later `kill(-pid)` safe.
    private static func hasExited(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        let r = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
        if r != 0 { return errno != EINTR }  // ECHILD: already gone
        return info.si_pid != 0              // 0 = still running (WNOHANG, no state change)
    }

    /// SIGTERM the whole group so tools can clean up (git removes its index.lock),
    /// then SIGKILL whatever ignored it. Only ever called before the leader is
    /// reaped (see `hasExited`).
    private static func killGroup(_ pid: pid_t) {
        kill(-pid, SIGTERM)
        var waited: UInt32 = 0
        while waited < 500_000, !hasExited(pid) { usleep(5_000); waited += 5_000 }
        kill(-pid, SIGKILL)
    }

    /// A collected child: its exit code, or nil if a signal ended it.
    private struct Reaped { let code: Int32? }

    /// Collect the child's exit status, polling for up to `patience` seconds.
    /// A process stuck in an uninterruptible syscall (I/O on a dead mount) can't
    /// die even on SIGKILL until that call returns; blocking on it here would
    /// re-create the hang, so such a child is handed to a kernel exit source and
    /// reaped whenever it finally goes — no thread is parked meanwhile.
    @discardableResult
    private static func reap(_ pid: pid_t, patience: TimeInterval) -> Reaped? {
        var waited: TimeInterval = 0
        while true {
            var raw: Int32 = 0
            let r = waitpid(pid, &raw, WNOHANG)
            if r == pid {
                let signalled = (raw & 0x7f) != 0
                return Reaped(code: signalled ? nil : (raw >> 8) & 0xff)
            }
            if r < 0, errno != EINTR { return Reaped(code: nil) }   // ECHILD: nothing left to reap
            if waited >= patience { break }
            usleep(5_000); waited += 0.005
        }
        guard patience > 0 else { return nil }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit,
                                                      queue: .global(qos: .utility))
        source.setEventHandler {
            var raw: Int32 = 0
            _ = waitpid(pid, &raw, WNOHANG)
            source.cancel()
        }
        source.resume()
        return nil
    }
}

/// Runs blocking work (process waits, pipe reads, slow syscalls) on a GCD
/// thread instead of Swift's cooperative pool. That pool has one thread per
/// core and never grows: a handful of `Task.detached` bodies parked in a read
/// on a dead mount starved every other detached task in the app — directory
/// loads included. GCD's pool does grow, and the awaiting task holds no thread.
///
/// Task cancellation is bridged to a `CancelFlag` handed to the work, because a
/// GCD thread has no current Task to ask (`Task.isCancelled` is always false
/// there) and `ProcessRunner` needs something it can poll.
enum BlockingWork {
    static func run<T>(qos: DispatchQoS.QoSClass = .userInitiated,
                       _ work: @escaping @Sendable (CancelFlag) -> T) async -> T {
        let flag = CancelFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<T, Never>) in
                DispatchQueue.global(qos: qos).async { cont.resume(returning: work(flag)) }
            }
        } onCancel: {
            flag.set()
        }
    }
}
