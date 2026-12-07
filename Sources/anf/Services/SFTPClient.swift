import Foundation

/// One entry from a remote `ls -la` listing.
struct RemoteEntry: Sendable {
    let name: String
    let isDir: Bool
    let isSymlink: Bool
    let size: Int64
    let modified: Date
}

/// Lists and fetches remote files over SFTP without a terminal — the GUI pane
/// browses a host exactly like a local folder. Each operation drives a one-shot
/// `sftp -b -` batch process; an SSH ControlMaster connection is shared across
/// calls (`~/.anf/cm-*`) so navigation after the first hop is fast. Key/agent
/// auth only (BatchMode) — password-only hosts should connect once in a terminal.
enum SFTPClient {
    /// Shared options: reuse one multiplexed SSH connection, fail fast instead of
    /// hanging on a password prompt. `host` must already be validated — see
    /// `SSHTarget`; the `--` is a second fence so it can never be read as an option.
    private static func baseArgs(_ host: String) -> [String] {
        let cm = NSHomeDirectory() + "/.anf/cm-%r@%h:%p"
        try? FileManager.default.createDirectory(
            atPath: NSHomeDirectory() + "/.anf", withIntermediateDirectories: true)
        return [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=12",
            // A connection that dies mid-transfer is noticed by ssh itself within
            // ~a minute, so the long download timeout below is only a backstop.
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=4",
            "-o", "ControlMaster=auto",
            "-o", "ControlPath=\(cm)",
            "-o", "ControlPersist=180",
            "-b", "-", "--", host,
        ]
    }

    private static var sftpPath: String { ExternalTools.path("sftp") ?? "/usr/bin/sftp" }

    private static func invalidHost(_ host: String) -> SFTPError {
        .message(L("‘\(host)’ is not a valid host name.", "‘\(host)’은(는) 올바른 호스트 이름이 아닙니다."))
    }

    /// Absolute path of the remote home directory (resolves `.`).
    static func home(_ host: String) async -> String {
        guard SSHTarget.isValid(host) else { return "/" }
        // BlockingWork, not Task.detached: the wait on sftp must not park one of
        // the cooperative pool's few threads (see BlockingWork).
        return await BlockingWork.run { _ in
            let out = ExternalTools.run(sftpPath, baseArgs(host),
                                        stdin: "pwd\n", env: ["LC_ALL": "C"], maxLines: 50, timeout: 20)
            for line in out {
                if let r = line.range(of: "Remote working directory: ") {
                    return String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                }
            }
            return "/"
        }
    }

    /// Directory listing of `path` on `host`. Throws a user-facing message on
    /// connection/permission failure.
    static func list(host: String, path: String) async throws -> [RemoteEntry] {
        guard SSHTarget.isValid(host) else { throw invalidHost(host) }
        let quoted = try shq(path)
        return try await BlockingWork.run { _ in
            Result { () throws -> [RemoteEntry] in
                let cmd = "ls -la \(quoted)\n"
                let maxLines = 100_000
                let out = ExternalTools.run(sftpPath, baseArgs(host),
                                            stdin: cmd, env: ["LC_ALL": "C"], maxLines: maxLines, timeout: 30)
                // Don't truncate silently (N-007): if we hit the cap the directory is
                // huge and the listing is partial — surface it in the trace log.
                if out.count >= maxLines {
                    Trace.log("SFTP: \(host):\(path) listing hit the \(maxLines)-line cap — directory may be truncated")
                }
                var entries: [RemoteEntry] = []
                var sawListing = false
                for line in out {
                    if line.hasPrefix("ls ") || line.hasPrefix("sftp>") { continue }
                    if let e = parse(line) {
                        sawListing = true
                        if e.name == "." || e.name == ".." { continue }
                        entries.append(e)
                    }
                }
                if !sawListing {
                    let err = out.first(where: { $0.lowercased().contains("not found")
                        || $0.lowercased().contains("permission denied")
                        || $0.lowercased().contains("connection")
                        || $0.lowercased().contains("could not") })
                    throw SFTPError.message(err ?? L("Couldn’t connect to ‘\(host)’. Check that key authentication works.", "‘\(host)’에 연결하지 못했습니다. 키 인증이 가능한지 확인하세요."))
                }
                return entries
            }
        }.get()
    }

    /// Backstop for a download. Generous on purpose: a multi-GB file over a slow
    /// link is legitimate, and a dead connection is already caught by the
    /// ServerAlive options in `baseArgs` long before this fires.
    static let downloadTimeout: TimeInterval = 6 * 60 * 60

    /// Download `remotePath` from `host` to a temp file and return its local URL.
    ///
    /// The transfer goes to a fresh `.part` name and is moved into place only
    /// after it is PROVEN complete: sftp exited 0 without being cut off, and the
    /// byte count matches the size the server reported. Checking merely that the
    /// file exists opened truncated files when the transfer was cut short, and
    /// let a copy left by an earlier open pass for a download that had failed.
    static func download(host: String, remotePath: String) async throws -> URL {
        guard SSHTarget.isValid(host) else { throw invalidHost(host) }
        let name = (remotePath as NSString).lastPathComponent
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("anf-sftp", isDirectory: true)
            .appendingPathComponent(host, isDirectory: true)
        let local = dir.appendingPathComponent(name.isEmpty ? "download" : name)
        let partial = dir.appendingPathComponent(".\(UUID().uuidString).part")
        // `-ls`: the "-" prefix keeps the batch going if the listing fails (some
        // servers refuse to `ls` a single file); the size check is then skipped
        // and the exit status of `get` alone decides.
        let batch = "-ls -la \(try shq(remotePath))\nget \(try shq(remotePath)) \(try shq(partial.path))\n"
        return try await BlockingWork.run { _ in
            Result { () throws -> URL in
                let fm = FileManager.default
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                // Drop a copy from a previous open so a failure can't "succeed" on it.
                try? fm.removeItem(at: local)
                defer { try? fm.removeItem(at: partial) }      // no-op once moved into place
                let result = ExternalTools.exec(sftpPath, baseArgs(host), stdin: batch,
                                                env: ["LC_ALL": "C"], maxBytes: 1 << 20,
                                                timeout: downloadTimeout)
                let failure = SFTPError.message(
                    L("Couldn’t download ‘\(name)’.", "‘\(name)’ 다운로드에 실패했습니다."))
                guard result.succeeded else {
                    Trace.log("SFTP: download of \(host):\(remotePath) failed (\(result.end), exit \(result.status.map(String.init) ?? "-"))")
                    throw failure
                }
                guard let got = (try? fm.attributesOfItem(atPath: partial.path))?[.size] as? NSNumber else {
                    throw failure
                }
                if let expected = expectedSize(in: result.lines()), got.int64Value != expected {
                    Trace.log("SFTP: download of \(host):\(remotePath) is \(got.int64Value) bytes, server reported \(expected)")
                    throw failure
                }
                // rename(2), not moveItem: it replaces atomically, so opening the
                // same remote file twice at once no longer fails the slower
                // download with "already exists" — the later copy simply wins.
                guard rename(partial.path, local.path) == 0 else {
                    Trace.log("SFTP: could not move download into place (errno \(errno))")
                    throw failure
                }
                return local
            }
        }.get()
    }

    /// The size the server listed for the file about to be fetched, or nil when
    /// it can't be trusted for a byte-for-byte check: no listing line, a symlink
    /// (whose listed size is the link's, not the target's), or more than one
    /// entry (sftp globs remote names, so a name with `*?[` can list several).
    static func expectedSize(in output: [String]) -> Int64? {
        let entries = output.compactMap(parse)
        guard entries.count == 1, let entry = entries.first,
              !entry.isSymlink, !entry.isDir else { return nil }
        return entry.size
    }

    // MARK: - Parsing

    /// Parse one OpenSSH `ls -la` line:
    /// `drwxr-xr-x    2 user  group      4096 Jun  3 04:54 name with spaces`
    /// Internal (not private) so unit tests can exercise the parser directly.
    static func parse(_ line: String) -> RemoteEntry? {
        let pattern = #"^([dlbcps\-])[rwxXsStT\-]{9}[@+\.]?\s+\d+\s+\S+\s+\S+\s+(\d+)\s+(\w{3}\s+\d+\s+[\d:]+)\s+(.+)$"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let typeR = Range(m.range(at: 1), in: line),
              let sizeR = Range(m.range(at: 2), in: line),
              let dateR = Range(m.range(at: 3), in: line),
              let nameR = Range(m.range(at: 4), in: line) else { return nil }
        let type = String(line[typeR])
        let size = Int64(line[sizeR]) ?? 0
        var name = String(line[nameR])
        let isSymlink = type == "l"
        if isSymlink, let arrow = name.range(of: " -> ") {   // strip "link -> target"
            name = String(name[..<arrow.lowerBound])
        }
        // `ls -la` omits the year for files newer than ~6 months; ListingDate
        // stamps those with the right year (see it for the roll-back rule).
        return RemoteEntry(name: name, isDir: type == "d", isSymlink: isSymlink,
                           size: size, modified: ListingDate.parse(String(line[dateR])))
    }

    /// Quote a path for an sftp batch line. Throws on control characters: the
    /// batch is line-oriented, so a newline inside a (legal, if hostile) remote
    /// file name would end the command and run the rest as a second one.
    static func shq(_ s: String) throws -> String {
        guard !s.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw SFTPError.message(L("The path contains control characters and can’t be used over SFTP.",
                                      "경로에 제어 문자가 있어 SFTP로 사용할 수 없습니다."))
        }
        return "\"" + s.replacingOccurrences(of: "\\", with: "\\\\")
                      .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

/// Validation for a host string about to become an ssh/sftp ARGUMENT. Hosts
/// arrive from URLs, ~/.ssh/config aliases and typed input; one beginning with
/// "-" (`-oProxyCommand=…`) is parsed by ssh as an option and runs a command.
/// Unlike `TerminalLauncher.sanitizedHost` (which strips, for a shell string)
/// this REJECTS: silently connecting to a different host than the one named is
/// worse than an error. Nothing here passes through a shell, so the rule is
/// only what argv safety needs — ssh config aliases may be non-ASCII.
enum SSHTarget {
    static func isValid(_ target: String) -> Bool {
        guard !target.isEmpty, !target.hasPrefix("-") else { return false }
        // No whitespace/control characters (argument or batch-line splitting) and
        // no "/" (the host also names a temp directory).
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard !target.unicodeScalars.contains(where: { forbidden.contains($0) }),
              !target.contains("/") else { return false }
        // user@host: the host part is what ssh resolves — it gets the same rule.
        if let at = target.lastIndex(of: "@") {
            let host = target[target.index(after: at)...]
            guard !host.isEmpty, !host.hasPrefix("-") else { return false }
        }
        return true
    }
}

enum SFTPError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
}
