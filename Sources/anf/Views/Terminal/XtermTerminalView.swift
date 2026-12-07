import AppKit
import WebKit

/// Terminal view built on xterm.js + WKWebView, backed by a real PTY.
/// Significantly faster rendering than SwiftTerm on large outputs.
final class XtermTerminalView: NSView {
    private let webView: WKWebView
    private let pty = PTYProcess()
    private var ready = false
    /// The font the user asked for. Kept (not cleared once applied) because a
    /// reloaded page — see `webViewWebContentProcessDidTerminate` — comes back
    /// with the stylesheet defaults and needs them applied again.
    private var desiredFontSize: CGFloat?
    private var desiredFontFamily: String?
    /// PTY bytes that arrived before xterm.js finished loading (the shell prompt,
    /// an SSH/SFTP banner, MOTD). termWrite doesn't exist yet, so buffer and flush
    /// on pageReady instead of dropping them. Bounded without losing anything:
    /// past the cap the chunk's ack is withheld (`heldAcks`), which stops the
    /// PTY being read until the page is up.
    private var pendingOutput = Data()
    private let pendingOutputCap = 256 * 1024
    private var heldAcks: [() -> Void] = []
    /// Recent WebContent-process deaths, for the reload budget below.
    private var displayCrashes: [Date] = []
    /// The page was reloaded after its process died; say so once it is back.
    private var needsRestartNotice = false
    /// The WebContent process keeps dying — reloading was given up.
    private var displayAbandoned = false
    private var abandonedLabel: NSTextField?

    /// Reloads allowed within `crashWindow` before giving up, so a page that
    /// crashes on load can't spin a reload loop forever.
    private static let maxReloads = 3
    private static let crashWindow: TimeInterval = 60
    /// Safety net for the output ack: if the page never reports a chunk as
    /// parsed (hung or throttled web process), carry on after this long rather
    /// than leave the shell blocked on a full pty forever.
    private static let ackTimeout: TimeInterval = 2

    var onTitleChange: ((String) -> Void)?
    var onExit: (() -> Void)?

    // Prevent accidental window-move when clicking inside the terminal.
    override var mouseDownCanMoveWindow: Bool { false }
    // Allow the terminal to receive clicks even when the window is in the background.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        let cfg = WKWebViewConfiguration()
        cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")
        cfg.userContentController.add(WeakScriptHandler(), name: "placeholder") // filled below
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.setValue(false, forKey: "drawsBackground")
        // Disable WKWebView's own elastic scrolling so xterm.js handles scrollback.
        wv.enclosingScrollView?.verticalScrollElasticity = .none
        wv.enclosingScrollView?.horizontalScrollElasticity = .none
        wv.autoresizingMask = [.width, .height]
        webView = wv
        super.init(frame: frame)
        addSubview(wv)
        wv.frame = bounds

        let handlers = ScriptHandlers(view: self)
        cfg.userContentController.removeScriptMessageHandler(forName: "placeholder")
        cfg.userContentController.add(handlers, name: "input")
        cfg.userContentController.add(handlers, name: "resize")
        cfg.userContentController.add(handlers, name: "ready")
        wv.navigationDelegate = self

        loadPage()
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Launch process

    func startShell(at directory: URL) {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        launch(executable: shell, args: ["-il"],
               environment: ["HOME": NSHomeDirectory()], cwd: directory.path)
    }

    func startSSH(args: [String]) {
        launch(executable: "/usr/bin/ssh", args: args)
    }

    func startSFTP(args: [String]) {
        launch(executable: "/usr/bin/sftp", args: args)
    }

    private func launch(executable: String, args: [String],
                        environment: [String: String]? = nil, cwd: String? = nil) {
        pty.onOutput = { [weak self] data, ack in
            // View gone: ack so the PTY isn't left paused behind a dead consumer.
            guard let self else { ack(); return }
            self.send(data: data, ack: ack)
        }
        pty.onExit = { [weak self] _ in self?.onExit?() }
        // Input was refused because the child has megabytes unread — the same
        // "that didn't go in" signal a full text field gives.
        pty.onInputRefused = { NSSound.beep() }
        if !pty.spawn(executable: executable, args: args, environment: environment, cwd: cwd) {
            // No pty / fork failed: say so in the terminal instead of leaving a
            // blank view that looks like a hung shell.
            showNotice(L("Could not start the terminal process.",
                         "터미널 프로세스를 시작하지 못했습니다."))
            onExit?()
        }
    }

    func setFontSize(_ size: CGFloat) {
        desiredFontSize = size
        if ready { webView.evaluateJavaScript("window.termSetFontSize(\(size))") }
    }

    /// Set the terminal body font (terminalFont setting, #83). The fallback chain
    /// for Nerd Font icons / CJK / emoji is preserved on the JS side.
    func setFontFamily(_ family: String) {
        desiredFontFamily = family
        if ready {
            let escaped = family.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "")
            webView.evaluateJavaScript("window.termSetFontFamily(\"\(escaped)\")")
        }
    }

    func focus() { webView.window?.makeFirstResponder(webView) }

    /// Programmatic input to the shell, same path as keystrokes (⌘K scripts).
    func sendToShell(_ string: String) { pty.write(string) }

    func terminate() { pty.kill() }

    // MARK: - Internals

    private func loadPage() {
        guard let url = anfResourceBundle?.url(forResource: "terminal", withExtension: "html",
                                               subdirectory: "xterm") else {
            // Fallback: load from build directory
            let fallback = URL(fileURLWithPath: #file)
                .deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Resources/xterm/terminal.html")
            webView.loadFileURL(fallback, allowingReadAccessTo: fallback.deletingLastPathComponent())
            return
        }
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }

    fileprivate func pageReady() {
        ready = true
        // The terminal smoke test (ANF_TERMINAL_SMOKE=1) listens for this to
        // prove xterm resources load from the SHIPPED bundle, not the dev tree.
        NotificationCenter.default.post(name: .init("anf.terminal.pageReady"), object: nil)
        if let size = desiredFontSize { setFontSize(size) }
        if let family = desiredFontFamily { setFontFamily(family) }
        if needsRestartNotice {
            needsRestartNotice = false
            // The scrollback lived in the dead process; the shell did not.
            showNotice(L("Terminal display restarted — earlier output was lost. The session is still running.",
                         "터미널 화면이 다시 시작되어 이전 출력이 사라졌습니다. 세션은 계속 실행 중입니다."))
        }
        // Flush bytes that arrived pre-load; the acks withheld for them are
        // released once the page has actually parsed that backlog.
        let buffered = pendingOutput
        let held = heldAcks
        pendingOutput = Data()
        heldAcks = []
        if buffered.isEmpty {
            held.forEach { $0() }
        } else {
            writeToTerminal(buffered) { held.forEach { $0() } }
        }
        // Give WKWebView first-responder status so keyboard and scroll events arrive.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.focus()
        }
    }

    fileprivate func handleInput(_ string: String) {
        pty.write(string)
    }

    fileprivate func handleResize(cols: Int, rows: Int) {
        pty.resize(cols: cols, rows: rows)
    }

    private func send(data: Data, ack: @escaping () -> Void) {
        if displayAbandoned { ack(); return }   // nothing to draw on: discard
        guard ready else {
            // xterm.js (termWrite) isn't defined yet — buffer instead of dropping.
            // Chunks arrive one at a time and are themselves bounded, so this
            // tops out near the cap plus one chunk.
            pendingOutput.append(data)
            if pendingOutput.count < pendingOutputCap { ack() } else { heldAcks.append(ack) }
            return
        }
        writeToTerminal(data, ack: ack)
    }

    /// xterm's own flow-control hook: `term.write(data, callback)` calls back
    /// once the chunk has been PARSED, not merely queued — so acking from it
    /// keeps xterm's internal write buffer (which silently discards past 50 MB)
    /// as bounded as ours. Falls back to the plain page hook if `term` isn't
    /// reachable. Bytes travel as a base64 argument: no string splicing, and
    /// control characters can't break the script.
    private static let writeScript = """
        const bytes = Uint8Array.from(atob(b64), c => c.charCodeAt(0));
        return new Promise(resolve => {
          if (typeof term !== 'undefined' && term && typeof term.write === 'function') {
            term.write(bytes, () => resolve(true));
          } else {
            window.termWrite(bytes);
            resolve(true);
          }
        });
        """

    private func writeToTerminal(_ data: Data, ack: @escaping () -> Void = {}) {
        // Exactly-once ack from whichever comes first: the page's "parsed"
        // callback, a failed call (process died mid-write), or the watchdog.
        var acked = false
        let finish = {
            guard !acked else { return }
            acked = true
            ack()
        }
        let watchdog = DispatchWorkItem(block: finish)
        webView.callAsyncJavaScript(Self.writeScript,
                                    arguments: ["b64": data.base64EncodedString()],
                                    in: nil, in: .page) { _ in
            watchdog.cancel()
            finish()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.ackTimeout, execute: watchdog)
    }

    /// A dim one-line message from anf itself, on its own line. Buffered like
    /// any other output if the page isn't up yet.
    private func showNotice(_ text: String) {
        send(data: Data("\r\n\u{1B}[2m[\(text)]\u{1B}[0m\r\n".utf8), ack: {})
    }

    private func showAbandonedLabel() {
        guard abandonedLabel == nil else { return }
        let label = NSTextField(wrappingLabelWithString:
            L("The terminal display keeps crashing. Close this session and open a new one.",
              "터미널 화면이 계속 중단됩니다. 이 세션을 닫고 새로 열어 주세요."))
        label.alignment = .center
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
        ])
        abandonedLabel = label
    }
}

// MARK: - WebContent process death

extension XtermTerminalView: WKNavigationDelegate {
    /// The WebContent process was killed (jetsam, crash). The xterm page is
    /// gone but the shell is not: without this the view stays blank with
    /// `ready == true` and every later byte is evaluated into a dead page.
    /// Reload the page; output buffers (then backpressures) until its `ready`
    /// message arrives, exactly as on first load.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false
        let now = Date()
        displayCrashes = displayCrashes.filter { now.timeIntervalSince($0) < Self.crashWindow } + [now]
        guard displayCrashes.count <= Self.maxReloads else {
            // Give up on the display, but keep draining the PTY (discarding) so
            // whatever is running isn't frozen mid-write on a full tty.
            displayAbandoned = true
            pendingOutput = Data()
            let held = heldAcks
            heldAcks = []
            held.forEach { $0() }
            showAbandonedLabel()
            return
        }
        needsRestartNotice = true
        loadPage()
    }
}

// MARK: - Script message handler

private final class ScriptHandlers: NSObject, WKScriptMessageHandler {
    weak var view: XtermTerminalView?
    init(view: XtermTerminalView) { self.view = view }

    func userContentController(_ controller: WKUserContentController,
                                didReceive message: WKScriptMessage) {
        guard let view else { return }
        switch message.name {
        case "input":
            if let s = message.body as? String { view.handleInput(s) }
        case "resize":
            if let d = message.body as? [String: Any],
               let c = d["cols"] as? Int, let r = d["rows"] as? Int {
                view.handleResize(cols: c, rows: r)
            }
        case "ready":
            view.pageReady()
        default: break
        }
    }
}

// Prevents retain cycle (WKWebView strongly retains script handlers).
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {}
}
