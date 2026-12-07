import Foundation

/// Locates and runs optional command-line tools (fd, ripgrep, fzf). A GUI app
/// launched from Finder does not inherit the user's shell `PATH`, so binaries are
/// found by probing the common install locations directly.
enum ExternalTools {
    private static let searchDirs: [String] = {
        let home = NSHomeDirectory()
        var dirs = [
            "/opt/homebrew/bin",      // Apple-silicon Homebrew
            "/usr/local/bin",         // Intel Homebrew
            "/usr/bin", "/bin",
            "\(home)/.cargo/bin",     // cargo-installed (fd/rg)
            "\(home)/.local/bin",
            "/opt/local/bin",         // MacPorts
            "/opt/zerobrew/prefix/bin",   // zerobrew prefix
            "/run/current-system/sw/bin", // Nix (system)
            "\(home)/.nix-profile/bin",   // Nix (user profile)
        ]
        // A Finder-launched app gets a minimal PATH, so also read the user's
        // login-shell PATH — this picks up non-standard prefixes (custom brews,
        // asdf, mise, etc.).
        dirs += loginShellPathDirs()
        var seen = Set<String>()
        return dirs.filter { !$0.isEmpty && seen.insert($0).inserted }
    }()

    private static let pathCacheKey = "anf.loginShellPath.v1"

    /// Login-shell PATH directories. Spawning `$SHELL -lc` can take 100–300ms with
    /// heavy dotfiles, and `searchDirs` is first evaluated on the UI path (first
    /// ⌘K / first index build) — so the result is cached in UserDefaults: cached
    /// value is returned instantly and a background refresh updates it for the
    /// next launch. Only the very first launch ever pays the synchronous cost.
    private static func loginShellPathDirs() -> [String] {
        if let cached = UserDefaults.standard.stringArray(forKey: pathCacheKey) {
            DispatchQueue.global(qos: .utility).async {
                let fresh = queryLoginShellPath()
                if !fresh.isEmpty, fresh != cached {
                    UserDefaults.standard.set(fresh, forKey: pathCacheKey)
                }
            }
            return cached
        }
        // First launch (no cache): NEVER block the UI on `$SHELL -lc`. searchDirs is
        // first evaluated on the main thread (first ⌘K / first index build), so a
        // heavy-dotfile shell would hitch launch. Query in the background to seed the
        // cache for the NEXT launch; this launch uses the standard prefixes only
        // (homebrew/cargo/nix/macports already covered above).
        DispatchQueue.global(qos: .utility).async {
            let dirs = queryLoginShellPath()
            if !dirs.isEmpty { UserDefaults.standard.set(dirs, forKey: pathCacheKey) }
        }
        return []
    }

    private static func queryLoginShellPath() -> [String] {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        // Bounded: dotfiles that wait on input or a dead mount would otherwise
        // park this background thread for the life of the app.
        let result = ProcessRunner.run(shell, ["-lc", "printf %s \"$PATH\""],
                                       maxBytes: 1 << 20, timeout: 15)
        guard result.succeeded, let s = String(data: result.stdout, encoding: .utf8) else { return [] }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":").map(String.init)
    }

    /// Absolute path of an executable, or nil if not installed. Cached (see
    /// `ToolPathCache`): this is asked on the main thread on every activity.
    static func path(_ name: String) -> String? { pathCache.path(name) }

    private static let pathCache = ToolPathCache { name in
        for dir in searchDirs {
            let p = dir + "/" + name
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    static func available(_ name: String) -> Bool { path(name) != nil }

    /// Run `exe args…`, returning stdout split into non-empty lines (capped).
    /// The tool is killed — process group and all — when it outruns `timeout`,
    /// when `cancel` is set, or once it has produced `maxLines` lines or
    /// `maxBytes` bytes; whatever it wrote until then is returned, so a slow scan
    /// never hangs the caller and a chatty one can't balloon memory.
    ///
    /// Blocks the calling thread: call it from a GCD queue or `BlockingWork.run`,
    /// not from a `Task.detached` body (that parks a cooperative-pool thread).
    /// Use `exec` when the exit status or the reason it stopped matters.
    @discardableResult
    static func run(_ exe: String, _ args: [String],
                    cwd: URL? = nil, stdin: String? = nil, env: [String: String]? = nil,
                    maxLines: Int = 500, timeout: TimeInterval? = nil,
                    maxBytes: Int = ProcessRunner.defaultMaxBytes,
                    cancel: CancelFlag? = nil) -> [String] {
        exec(exe, args, cwd: cwd, stdin: stdin, env: env, maxLines: maxLines,
             maxBytes: maxBytes, timeout: timeout, cancel: cancel).lines(max: maxLines)
    }

    /// Like `run`, but returns the raw stdout bytes together with the exit status
    /// and why the run ended — for callers that must tell "empty output" from
    /// "timed out" or "failed" (vault status, SFTP transfers, zip entry reads).
    /// `discardOutput` is for runs wanted only for their exit status: stdout is
    /// drained and dropped, so the caps never apply.
    static func exec(_ exe: String, _ args: [String],
                     cwd: URL? = nil, stdin: String? = nil, env: [String: String]? = nil,
                     maxLines: Int? = nil, maxBytes: Int = ProcessRunner.defaultMaxBytes,
                     discardOutput: Bool = false,
                     timeout: TimeInterval? = nil, cancel: CancelFlag? = nil) -> ProcessResult {
        ProcessRunner.run(exe, args, cwd: cwd, stdin: stdin, env: env, maxLines: maxLines,
                          maxBytes: maxBytes, discardOutput: discardOutput,
                          timeout: timeout, cancel: cancel)
    }
}
