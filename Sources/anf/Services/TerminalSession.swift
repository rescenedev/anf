import AppKit
import Observation

/// An embedded terminal backed by xterm.js + a real PTY.
/// Replaces the previous SwiftTerm-based implementation.
@MainActor
@Observable
final class TerminalSession: NSObject, Identifiable {
    @ObservationIgnored let id = UUID()
    @ObservationIgnored let view: XtermTerminalView
    /// Set when this session is an `ssh <host>` connection.
    @ObservationIgnored let sshHost: String?
    /// The folder a local shell was started in (nil for ssh/sftp) — used to give
    /// each folder its own terminal so ⌃` opens the current folder's shell (#29).
    @ObservationIgnored let startDirectory: URL?
    private(set) var title: String
    private(set) var isRunning = true

    private init(title: String, sshHost: String? = nil, startDirectory: URL? = nil) {
        self.title = title
        self.sshHost = sshHost
        self.startDirectory = startDirectory
        view = XtermTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        super.init()
        view.onExit = { [weak self] in
            Task { @MainActor in self?.isRunning = false }
        }
    }

    static func shell(at directory: URL) -> TerminalSession {
        let session = TerminalSession(
            title: directory.lastPathComponent.isEmpty ? "/" : directory.lastPathComponent,
            startDirectory: directory
        )
        session.view.startShell(at: directory)
        return session
    }

    static func ssh(_ host: String) -> TerminalSession {
        let session = TerminalSession(title: "ssh \(host)", sshHost: host)
        if let args = Self.remoteArgs(target: host) { session.view.startSSH(args: args) }
        else { session.refuse(host) }
        return session
    }

    static func ssh(_ custom: CustomSSHHost) -> TerminalSession {
        let session = TerminalSession(title: "ssh \(custom.target)", sshHost: custom.target)
        // custom.sshArgs ends with the target; keep its options (-i key), re-add
        // the target behind the `--` fence.
        if let args = Self.remoteArgs(target: custom.target,
                                      options: Array(custom.sshArgs.dropLast())) {
            session.view.startSSH(args: args)
        } else {
            session.refuse(custom.target)
        }
        return session
    }

    static func sftp(_ host: String) -> TerminalSession {
        let session = TerminalSession(title: "sftp \(host)", sshHost: host)
        if let args = Self.remoteArgs(target: host) { session.view.startSFTP(args: args) }
        else { session.refuse(host) }
        return session
    }

    /// argv for ssh/sftp, or nil when `target` must not be passed at all. A
    /// target beginning with "-" (`-oProxyCommand=…`, from a URL or a typed
    /// host) is parsed by ssh as an OPTION and executes a command; `SSHTarget`
    /// rejects it and `--` ends option parsing as a second fence. Pure → tested.
    nonisolated static func remoteArgs(target: String, options: [String] = []) -> [String]? {
        guard SSHTarget.isValid(target) else { return nil }
        return options + ["--", target]
    }

    /// Nothing is spawned for an invalid host: mark the session ended and say
    /// why. (An alert rather than a line in the terminal: the view's notice
    /// channel is private to it.) Deferred a turn so the alert doesn't run a
    /// modal loop in the middle of the caller's tab bookkeeping.
    private func refuse(_ target: String) {
        isRunning = false
        // Control characters are dropped so the rejected text is shown inertly.
        let shown = String(String.UnicodeScalarView(
            target.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
        Task { @MainActor in
            FileOperations.presentFailures(
                L("Couldn’t connect", "연결하지 못했습니다"),
                [L("‘\(shown)’ is not a valid SSH host, so nothing was started.",
                   "‘\(shown)’은(는) 올바른 SSH 호스트가 아니어서 연결하지 않았습니다.")])
        }
    }

    func applyFontSize(_ size: CGFloat) {
        view.setFontSize(size)
    }

    /// Apply the user's terminal body font (terminalFont setting, #83).
    func applyFontFamily(_ family: String) {
        view.setFontFamily(family)
    }

    func focus() {
        view.window?.makeFirstResponder(view)
        view.focus()
    }

    /// Feed one command line to this session's shell (⌘K user scripts). Input
    /// goes to the PTY master, which buffers — safe to call right after
    /// startShell; the shell reads it as soon as it is up.
    func run(_ commandLine: String) {
        view.sendToShell(commandLine + "\n")
    }
}
