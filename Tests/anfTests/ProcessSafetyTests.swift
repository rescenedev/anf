import Foundation
@testable import anf

/// Regressions from the stability audit of external processes, search and
/// remote access: runs that must end on time (timeout, cancel, output cap) no
/// matter what the tool's children do, plus the argv/host boundaries.
/// Behavioural where possible — real children via /bin/sh, /bin/sleep,
/// /usr/bin/yes, /usr/bin/zip, /usr/bin/git.
func runProcessSafetyTests() {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("anfproc-\(UUID().uuidString)")
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }

    final class Box<V>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: V
        init(_ v: V) { stored = v }
        var value: V {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
        func mutate(_ f: (inout V) -> Void) { lock.lock(); f(&stored); lock.unlock() }
    }

    func timed<V>(_ body: () -> V) -> (value: V, seconds: TimeInterval) {
        let start = Date()
        let v = body()
        return (v, Date().timeIntervalSince(start))
    }

    /// True once `pid` is gone (polls: a killed orphan is reaped asynchronously).
    func dies(_ pid: pid_t, within seconds: TimeInterval = 3) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if kill(pid, 0) != 0 { return true }
            usleep(20_000)
        }
        return false
    }

    /// Run async work from this synchronous harness without blocking the pool.
    func blockingAwait<V>(seconds: TimeInterval = 20, _ op: @escaping @Sendable () async -> V) -> V? {
        let box = Box<V?>(nil)
        let done = DispatchSemaphore(value: 0)
        Task.detached { box.value = await op(); done.signal() }
        _ = done.wait(timeout: .now() + seconds)
        return box.value
    }

    func write(_ text: String, _ url: URL) { try? text.write(to: url, atomically: true, encoding: .utf8) }

    // MARK: ProcessRunner

    T.group("exec: output, exit status, stdin, cwd, env") {
        let r = ExternalTools.exec("/bin/sh", ["-c", "cat; pwd; echo $ANF_T; exit 3"],
                                   cwd: URL(fileURLWithPath: "/usr"), stdin: "from-stdin\n",
                                   env: ["ANF_T": "from-env"], timeout: 10)
        T.equal(r.lines(), ["from-stdin", "/usr", "from-env"], "stdin, cwd and env reach the tool")
        T.equal(r.status, 3, "exit code is reported")
        T.equal(r.end, .exited, "a normal exit is .exited")
        T.expect(!r.succeeded, "non-zero exit is not success")
        T.expect(ExternalTools.exec("/usr/bin/true", [], timeout: 10).succeeded, "exit 0 succeeds")

        let missing = ExternalTools.exec("/nonexistent/anf-tool", [], timeout: 5)
        T.equal(missing.end, .launchFailed, "a missing binary is a launch failure, not a hang")
        T.equal(ExternalTools.run("/nonexistent/anf-tool", []), [], "run() of a missing binary → no lines")

        // 1 MB through cat: stdin must be fed while stdout is drained, or both
        // sides block on full pipes.
        let big = String(repeating: "0123456789abcdef", count: 65_536)
        let echoed = ExternalTools.exec("/bin/cat", [], stdin: big, timeout: 20)
        T.equal(echoed.stdout.count, big.utf8.count, "large stdin round-trips without deadlock")
    }

    T.group("timeout kills the whole process group, even when a grandchild holds the pipe") {
        // sh backgrounds a sleep (which inherits stdout) and waits. Killing only
        // sh left the sleep holding the pipe, so the old reader blocked for 30 s.
        let t = timed {
            ExternalTools.exec("/bin/sh", ["-c", "/bin/sleep 30 & echo $!; wait"], timeout: 0.4)
        }
        T.equal(t.value.end, .timedOut, "reported as timed out")
        T.expect(t.seconds < 3, "returns promptly after the timeout (took \(t.seconds)s)")
        if let pid = t.value.lines().first.flatMap({ pid_t($0) }) {
            T.expect(dies(pid), "the grandchild was killed with its group")
        } else {
            T.expect(false, "expected the grandchild pid on stdout before the timeout")
        }

        // The classic shape: a pipeline whose members outlive the shell.
        let pipeline = timed {
            ExternalTools.run("/bin/sh", ["-c", "/bin/sleep 30 | /bin/cat"], timeout: 0.4)
        }
        T.expect(pipeline.seconds < 3, "`sh -c \"a | b\"` honours its timeout (took \(pipeline.seconds)s)")
    }

    T.group("an orphan holding stdout can't stall a finished tool") {
        // The tool exits at once; a daemonized child keeps the pipe. No timeout
        // is given — the old reader waited for EOF for the orphan's lifetime.
        let t = timed {
            ExternalTools.exec("/bin/sh", ["-c", "/bin/sleep 6 >&1 & echo done"])
        }
        T.equal(t.value.lines(), ["done"], "output of the finished tool is returned")
        T.equal(t.value.status, 0, "with its real exit status")
        T.expect(t.seconds < 4, "without waiting for the orphan (took \(t.seconds)s)")
    }

    T.group("cancellation kills the child") {
        let flag = CancelFlag()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { flag.set() }
        let t = timed {
            ExternalTools.exec("/bin/sh", ["-c", "echo $$; exec /bin/sleep 30"], cancel: flag)
        }
        T.equal(t.value.end, .cancelled, "reported as cancelled")
        T.expect(t.seconds < 3, "returns promptly after cancel (took \(t.seconds)s)")
        if let pid = t.value.lines().first.flatMap({ pid_t($0) }) {
            T.expect(dies(pid), "the cancelled child is dead")
        } else {
            T.expect(false, "expected the child pid on stdout")
        }

        let preset = CancelFlag(); preset.set()
        let marker = base.appendingPathComponent("never-ran")
        let r = ExternalTools.exec("/usr/bin/touch", [marker.path], cancel: preset)
        T.equal(r.end, .cancelled, "an already-cancelled run is refused")
        T.expect(!fm.fileExists(atPath: marker.path), "…and never spawns the tool")
    }

    T.group("output caps bound memory and stop the tool") {
        // `yes` never stops on its own: returning at all proves it was killed.
        let lines = timed { ExternalTools.exec("/usr/bin/yes", [], maxLines: 1000, timeout: 20) }
        T.equal(lines.value.end, .outputCapped, "line cap ends the run")
        T.equal(lines.value.lines().count, 1000, "exactly the capped number of lines")
        T.equal(lines.value.stdout.count, 2000, "nothing buffered past the cap")
        T.expect(lines.seconds < 5, "line cap returns promptly (took \(lines.seconds)s)")

        let bytes = timed { ExternalTools.exec("/usr/bin/yes", [], maxBytes: 1 << 20, timeout: 20) }
        T.equal(bytes.value.end, .outputCapped, "byte cap ends the run")
        T.equal(bytes.value.stdout.count, 1 << 20, "exactly the byte cap is kept")
        T.expect(bytes.seconds < 5, "byte cap returns promptly (took \(bytes.seconds)s)")

        T.equal(ExternalTools.run("/usr/bin/yes", [], maxLines: 7, timeout: 20).count, 7,
                "run() applies the cap while reading, not after buffering everything")
        // Blank lines are not results: the cap counts what the caller receives.
        T.equal(ExternalTools.run("/usr/bin/printf", ["a\\n\\n\\nb\\nc\\n"], maxLines: 2, timeout: 10),
                ["a", "b"], "empty lines don't count toward maxLines")
        T.equal(ExternalTools.run("/usr/bin/printf", ["a\\nb"], timeout: 10), ["a", "b"],
                "an unterminated last line is kept")
        // A status-only run must survive output far past any cap.
        let chatty = ExternalTools.exec("/bin/sh", ["-c", "/usr/bin/yes | /usr/bin/head -c 3000000; exit 7"],
                                        maxBytes: 1024, discardOutput: true, timeout: 20)
        T.equal(chatty.status, 7, "discardOutput: the tool runs to its own exit despite the cap")
        T.equal(chatty.stdout.count, 0, "…and nothing is kept")
    }

    T.group("BlockingWork bridges Task cancellation to the child process") {
        let started = DispatchSemaphore(value: 0)
        let end = Box<ProcessResult.End?>(nil)
        let done = DispatchSemaphore(value: 0)
        let task = Task.detached {
            let e = await BlockingWork.run { cancel -> ProcessResult.End in
                started.signal()
                return ExternalTools.exec("/bin/sleep", ["30"], cancel: cancel).end
            }
            end.value = e
            done.signal()
        }
        _ = started.wait(timeout: .now() + 10)
        usleep(200_000)
        let cancelledAt = Date()
        task.cancel()
        let finished = done.wait(timeout: .now() + 5) == .success
        T.expect(finished, "cancelling the Task ends the blocking work")
        T.equal(end.value, .cancelled, "…by killing the child, not by waiting it out")
        T.expect(Date().timeIntervalSince(cancelledAt) < 3, "…promptly")
    }

    // MARK: Search argv

    T.group("search needles can never be parsed as options") {
        let root = URL(fileURLWithPath: "/tmp/root")
        let fdArgs = PaletteSearch.fdNameArgs(root: root, needle: "--exec=touch", cap: 5)
        T.equal(Array(fdArgs.suffix(3)), ["--", "--exec=touch", "/tmp/root"],
                "fd: needle sits after `--`, right before the path")
        T.expect(fdArgs.firstIndex(of: "--fixed-strings")! < fdArgs.firstIndex(of: "--")!,
                 "fd: the matcher option stays before `--`")
        let korean = PaletteSearch.fdNameArgs(root: root, needle: "한글", cap: 5)
        T.equal(korean[korean.count - 3], "--", "fd: NFC|NFD alternation is also fenced")
        T.expect(korean[korean.count - 2].contains("|"), "fd: Korean still searches both normalizations")
        T.expect(!korean.contains("--fixed-strings"), "fd: alternation is a regex, not a literal")

        let rgArgs = PaletteSearch.rgContentArgs(root: root, needle: "-e")
        T.expect(rgArgs.contains("--regexp=-e"), "rg: needle is glued to its flag")
        T.equal(Array(rgArgs.suffix(2)), ["--", "/tmp/root"], "rg: `--` ends options before the path")
        T.equal(PaletteSearch.rgContentArgs(root: root, needle: "한글").filter { $0.hasPrefix("--regexp=") }.count,
                2, "rg: Korean still searches both normalizations")
        T.expect(PaletteSearch.fdNamesTimeout > 0, "fd name search is time-bounded")

        T.equal(PaletteSearch.mdfindNameArgs(root: root, needle: "report"),
                ["-onlyin", "/tmp/root", "-name", "report"], "mdfind: plain needle uses -name")
        let dashed = PaletteSearch.mdfindNameArgs(root: root, needle: "-live'x")
        T.equal(dashed, ["-onlyin", "/tmp/root", "kMDItemFSName == '*-livex*'cd"],
                "mdfind: a dash-leading needle becomes a predicate (mdfind has no `--`)")
        T.expect(!dashed.contains { $0.hasPrefix("-") && $0 != "-onlyin" },
                 "mdfind: no argument but -onlyin starts with a dash")
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/mdfind") {
            let hits = PaletteSearch.mdfindNames(root: URL(fileURLWithPath: "/usr/bin"),
                                                 needle: "--no-such-option", cap: 5) ?? []
            T.expect(hits.allSatisfy { $0.path.hasPrefix("/usr/bin/") },
                     "mdfind: usage text never turns into result rows")
        }
    }

    T.group("live fd/rg: a dash-leading query searches instead of running an option") {
        let dir = base.appendingPathComponent("search")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        write("needle --exec inside", dir.appendingPathComponent("a--exec-notes.txt"))
        let marker = base.appendingPathComponent("pwned")
        if ExternalTools.available("fd") {
            let hits = PaletteSearch.fdNames(root: dir, needle: "--exec", cap: 10) ?? []
            T.equal(hits.map(\.lastPathComponent), ["a--exec-notes.txt"], "fd finds the file by its dashed name")
            _ = PaletteSearch.fdNames(root: dir, needle: "--exec=/usr/bin/touch \(marker.path)", cap: 10)
            T.expect(!fm.fileExists(atPath: marker.path), "fd did not execute the injected command")
        }
        if ExternalTools.available("rg") {
            let hits = PaletteSearch.rgContent(root: dir, needle: "--exec", cap: 10) ?? []
            T.equal(hits.map(\.lastPathComponent), ["a--exec-notes.txt"], "rg finds dashed text in contents")
        }
        let cancelled = CancelFlag(); cancelled.set()
        T.equal(PaletteSearch.fmNames(root: dir, needle: "exec", maxDepth: 3, cap: 10, cancel: cancelled), [],
                "the FileManager walk stops on the cancel flag")
        T.equal(PaletteSearch.fmNames(root: dir, needle: "exec", maxDepth: 3, cap: 10).count, 1,
                "…and still works without one")
        T.equal(PaletteSearch.imageFiles(under: dir, limit: 10, cancel: cancelled), [],
                "the image walk stops on the cancel flag")
    }

    // MARK: Hosts / SFTP

    T.group("SSH targets that would be parsed as options are rejected") {
        for ok in ["host", "user@host.example.com", "server-1_test", "192.168.0.10", "[::1]", "개발서버"] {
            T.expect(SSHTarget.isValid(ok), "valid: \(ok)")
        }
        for bad in ["", "-oProxyCommand=touch /tmp/x", "-v", "user@-oProxyCommand=x",
                    "host name", "host\nls", "a/b", "user@", "host\t"] {
            T.expect(!SSHTarget.isValid(bad), "rejected: \(bad.debugDescription)")
        }
        T.equal(TerminalSession.remoteArgs(target: "user@host"), ["--", "user@host"],
                "terminal ssh/sftp argv fences the host with `--`")
        T.equal(TerminalSession.remoteArgs(target: "host", options: ["-i", "/k"]), ["-i", "/k", "--", "host"],
                "key option stays before the fence")
        T.isNil(TerminalSession.remoteArgs(target: "-oProxyCommand=x"), "option-shaped host → nothing to spawn")
    }

    T.group("SFTP batch quoting refuses control characters") {
        T.equal(try SFTPClient.shq("/a \"b\"\\c"), "\"/a \\\"b\\\"\\\\c\"", "quotes and backslashes are escaped")
        var threw = false
        do { _ = try SFTPClient.shq("/tmp/x\nrm /important") } catch { threw = true }
        T.expect(threw, "a newline (a second batch command) is rejected")
        threw = false
        do { _ = try SFTPClient.shq("/tmp/\u{1B}[2J") } catch { threw = true }
        T.expect(threw, "other control characters are rejected")
    }

    T.group("SFTP download: listed size is checked, option-shaped hosts never spawn") {
        T.equal(SFTPClient.expectedSize(in: ["sftp> ls -la \"/f\"",
                                             "-rw-r--r--    1 u g  4804 Nov 13  2023 /f"]), 4804,
                "size comes from the listing line")
        T.isNil(SFTPClient.expectedSize(in: ["lrwxrwxrwx    1 u g  7 Jun  3 04:54 /l -> /t"]),
                "a symlink's listed size is the link's — not used")
        T.isNil(SFTPClient.expectedSize(in: ["sftp> get x", "Fetching x"]), "no listing → no size check")
        T.isNil(SFTPClient.expectedSize(in: ["-rw-r--r--    1 u g  1 Nov 13  2023 /f1",
                                             "-rw-r--r--    1 u g  2 Nov 13  2023 /f2"]),
                "an ambiguous (globbed) listing → no size check")

        let marker = base.appendingPathComponent("proxy-ran")
        let evil = "-oProxyCommand=/usr/bin/touch \(marker.path)"
        let outcome = blockingAwait { () -> String in
            do { _ = try await SFTPClient.download(host: evil, remotePath: "/etc/hosts"); return "ok" }
            catch { return "threw" }
        }
        T.equal(outcome, "threw", "download with an option-shaped host fails up front")
        let listing = blockingAwait { () -> String in
            do { _ = try await SFTPClient.list(host: evil, path: "/"); return "ok" } catch { return "threw" }
        }
        T.equal(listing, "threw", "list with an option-shaped host fails up front")
        T.expect(!fm.fileExists(atPath: marker.path), "…and the injected command never ran")
    }

    // MARK: PathProbe / tool lookup

    T.group("PathProbe: one in-flight probe per key, however often it is asked") {
        let runs = Box(0)
        let key = "test:" + UUID().uuidString
        let before = PathProbe.outstandingProbeCount
        // Five retries against a "dead mount" (work that outlives every timeout).
        for _ in 0..<5 {
            let r = PathProbe.run(timeout: 0.05, key: key) { () -> Bool in
                runs.mutate { $0 += 1 }
                Thread.sleep(forTimeInterval: 0.8)
                return true
            }
            T.isNil(r, "a stuck probe reports no answer within the timeout")
        }
        T.equal(runs.value, 1, "the retries shared ONE worker instead of parking five threads")
        T.equal(PathProbe.outstandingProbeCount - before, 1, "exactly one probe is outstanding")
        // A caller willing to wait gets the shared probe's answer.
        let joined = PathProbe.run(timeout: 3, key: key) { () -> Bool in runs.mutate { $0 += 1 }; return false }
        T.equal(joined, true, "a later caller receives the outstanding probe's result")
        T.equal(runs.value, 1, "…without running its own work")
        // Once answered, the key is free again.
        let fresh = PathProbe.run(timeout: 3, key: key) { () -> Bool in runs.mutate { $0 += 1 }; return false }
        T.equal(fresh, false, "after completion a new probe runs")
        T.equal(runs.value, 2, "…exactly once")
        T.equal(PathProbe.outstandingProbeCount, before, "no probe left registered")
    }

    T.group("ToolPathCache: lookups are cached, refreshed off-thread, never re-waited") {
        let calls = Box(0)
        let answer = Box<String?>("/opt/bin/tool")
        let cache = ToolPathCache(ttl: 0.2, firstLookupTimeout: 1.0) { _ in
            calls.mutate { $0 += 1 }
            return answer.value
        }
        for _ in 0..<50 { T.equal(cache.path("tool"), "/opt/bin/tool", "cached answer") }
        T.equal(calls.value, 1, "50 lookups stat the filesystem once")

        answer.value = nil                       // tool uninstalled
        Thread.sleep(forTimeInterval: 0.25)      // past the TTL
        T.equal(cache.path("tool"), "/opt/bin/tool", "a stale answer is served immediately…")
        let deadline = Date().addingTimeInterval(3)
        while cache.path("tool") != nil, Date() < deadline { usleep(10_000) }
        T.isNil(cache.path("tool"), "…and replaced by the background refresh")

        // A PATH entry on a dead mount: the resolver blocks far past the timeout.
        let slowCalls = Box(0)
        let slow = ToolPathCache(ttl: 30, firstLookupTimeout: 0.1) { _ in
            slowCalls.mutate { $0 += 1 }
            Thread.sleep(forTimeInterval: 0.8)
            return "/slow/tool"
        }
        let first = timed { slow.path("tool") }
        T.isNil(first.value, "no answer in time → treated as not installed")
        T.expect(first.seconds < 0.6, "the first lookup waits only its timeout (took \(first.seconds)s)")
        let again = timed { (0..<20).map { _ in slow.path("tool") } }
        T.expect(again.seconds < 0.3, "later lookups don't wait at all (took \(again.seconds)s)")
        T.equal(slowCalls.value, 1, "…and don't start another stuck lookup")
        Thread.sleep(forTimeInterval: 1.0)
        T.equal(slow.path("tool"), "/slow/tool", "the real answer lands once the filesystem responds")
    }

    // MARK: Document zip entries

    T.group("unzipEntry: an entry that inflates past the cap is refused, not buffered") {
        let dir = base.appendingPathComponent("zip")
        try? fm.createDirectory(at: dir.appendingPathComponent("word"), withIntermediateDirectories: true)
        // 8 MB of one repeated byte deflates to a few KB — a miniature zip bomb.
        let body = Data(repeating: 0x41, count: 8 << 20)
        try? body.write(to: dir.appendingPathComponent("word/document.xml"))
        let docx = dir.appendingPathComponent("bomb.docx")
        ExternalTools.run("/usr/bin/zip", ["-q", "-r", docx.path, "word"], cwd: dir, timeout: 60)
        let size = ((try? fm.attributesOfItem(atPath: docx.path))?[.size] as? NSNumber)?.intValue ?? 0
        T.expect(size > 0 && size < 1 << 20, "fixture is a small archive (\(size) bytes)")

        T.equal(DocxStructure.unzipEntry(docx, "word/document.xml")?.count, 8 << 20,
                "an entry under the cap is read whole")
        T.isNil(DocxStructure.unzipEntry(docx, "word/document.xml", maxBytes: 1 << 20),
                "an entry over the cap yields no preview")
        T.equal(DocxStructure.unzipEntry(docx, "word/document.xml", maxBytes: 8 << 20)?.count, 8 << 20,
                "an entry exactly at the cap is still accepted")
        T.isNil(DocxStructure.unzipEntry(docx, "word/missing.xml"), "a missing entry → nil")
        T.equal(HwpxStructure.sectionEntries(of: dir.appendingPathComponent("none.hwpx")), [],
                "listing a missing archive → no sections")
    }

    // MARK: Vault

    T.group("vault: ignores outside the vault don't hide files; uncaptured content is reported") {
        let git = "/usr/bin/git"
        guard fm.isExecutableFile(atPath: git) else { return }
        let dir = base.appendingPathComponent("vault")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        write("keep", dir.appendingPathComponent("notes.txt"))
        T.expect(VaultService.initVault(at: dir), "vault initialises")

        // Stand-in for the user's global ignore file (core.excludesFile).
        let excludes = base.appendingPathComponent("global-ignore")
        write("*.log\n", excludes)
        ExternalTools.run(git, ["-C", dir.path, "config", "core.excludesFile", excludes.path], timeout: 30)
        write("precious log", dir.appendingPathComponent("app.log"))
        T.expect(VaultService.snapshot(at: dir, label: "log"), "a file matched only by the excludes file is snapshotted")
        T.expect(!VaultService.hasUncommittedChanges(at: dir), "…leaving the tree clean")
        guard let snap = VaultService.snapshots(at: dir).first else {
            T.expect(false, "expected a snapshot"); return
        }
        try? fm.removeItem(at: dir.appendingPathComponent("app.log"))
        T.expect(VaultService.deletedSince(snap, at: dir).contains("app.log"),
                 "…and is recoverable from the timeline")

        // A nested repository is stored as a contentless gitlink; an ignored file
        // is not stored at all. Neither may pass for "protected".
        let nested = dir.appendingPathComponent("project")
        try? fm.createDirectory(at: nested, withIntermediateDirectories: true)
        write("code", nested.appendingPathComponent("main.swift"))
        ExternalTools.run(git, ["-C", nested.path, "init", "-q"], timeout: 30)
        ExternalTools.run(git, ["-C", nested.path, "add", "--all"], timeout: 30)
        ExternalTools.run(git, ["-C", nested.path, "-c", "user.name=t", "-c", "user.email=t@t",
                                "commit", "-q", "-m", "c"], timeout: 30)
        write("*.tmp\n" + VaultService.defaultIgnore, dir.appendingPathComponent(".gitignore"))
        write("scratch", dir.appendingPathComponent("draft.tmp"))
        write("more", dir.appendingPathComponent("plain.txt"))
        _ = VaultService.snapshot(at: dir, label: "nested")
        let unprotected = VaultService.unprotectedPaths(
            among: [nested, dir.appendingPathComponent("draft.tmp"), dir.appendingPathComponent("plain.txt")],
            at: dir)
        T.equal(unprotected.map { Set($0) }, Set(["project", "draft.tmp"]),
                "nested repo + ignored file are reported; the plain file is not")
        T.equal(VaultService.unprotectedPaths(among: [dir.appendingPathComponent("plain.txt")], at: dir), [],
                "a captured file reports nothing")
        T.isNil(VaultService.unprotectedPaths(among: [base.appendingPathComponent("search/x")],
                                              at: base.appendingPathComponent("search")),
                "when git can't answer (not a repo) the result is nil, not \"all protected\"")
        // Not a repo → git can't answer → conservatively "has changes".
        T.expect(VaultService.hasUncommittedChanges(at: base.appendingPathComponent("search")),
                 "an unverifiable tree is never reported clean")
    }
}
