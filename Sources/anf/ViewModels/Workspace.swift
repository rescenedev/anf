import SwiftUI
import Observation

// MARK: - Favorites (persisted, zero-config)

/// User-pinned folders, auto-saved to UserDefaults so they survive relaunch
/// with no setup. Stored as plain paths.
@MainActor
@Observable
final class FavoritesStore {
    /// One store shared by every window — each window used to build its own
    /// instance over the SAME UserDefaults key, so a favorite added in window A
    /// went stale in window B and B's next whole-array save silently overwrote
    /// A's addition (data loss). A single @Observable instance keeps all windows
    /// in sync, matching the smartFolders singleton.
    static let shared = FavoritesStore()

    private(set) var items: [URL]
    private let key = "anf.favorites.v1"

    private let importedKey = "anf.favorites.importedPaths"
    /// Set once the default folders (Home/Desktop/…) have been seeded into the
    /// editable favorites — the #61 merge of the old auto "Favorites" section and
    /// the user "Pinned" section into one Finder-style editable list.
    private let seededKey = "anf.favorites.seededDefaults.v2"

    init() {
        let paths = UserDefaults.standard.stringArray(forKey: key) ?? []
        items = paths.map { URL(fileURLWithPath: $0) }
        importFromSettings()
    }

    /// On first run under the merged model, fold the default favorite folders in
    /// front of any pins the user already had, so the unified "Favorites" section
    /// starts populated exactly like before — but now fully editable (#61).
    func seedDefaultsIfNeeded(_ defaults: [URL]) {
        guard !UserDefaults.standard.bool(forKey: seededKey) else { return }
        UserDefaults.standard.set(true, forKey: seededKey)
        let have = Set(items.map(\.standardizedFileURL.path))
        let fresh = defaults.filter { !have.contains($0.standardizedFileURL.path) }
        guard !fresh.isEmpty else { return }
        items = fresh + items
        persist()
    }

    /// Import a `"favorites": ["~/Code", "/Volumes/x", …]` list from the ⌘,
    /// settings file — handy for migrating a long Finder favorites list to a new
    /// machine. Each path is imported ONCE (tracked in `importedKey`), so a
    /// favorite you later remove in-app won't keep coming back; adding new paths
    /// to the JSON imports just those on next launch.
    /// JSON paths array for the current pins, to paste into the settings file.
    func exportPaths() -> [String] { items.map(\.path) }

    private func importFromSettings() {
        let dict = Keymap.settingsDict(fileAt: Keymap.fileURL)
        // Accept either key; "pinned" matches the sidebar section, "favorites" is
        // the original name.
        let list = ((dict["pinned"] as? [String]) ?? []) + ((dict["favorites"] as? [String]) ?? [])
        guard !list.isEmpty else { return }
        let fm = FileManager.default
        var imported = Set(UserDefaults.standard.stringArray(forKey: importedKey) ?? [])
        var changed = false, importedChanged = false
        for raw in list {
            let path = Self.cleanFavoritePath(raw)
            guard !path.isEmpty, !imported.contains(path) else { continue }
            imported.insert(path); importedChanged = true
            let url = URL(fileURLWithPath: path)
            if fm.fileExists(atPath: path), !contains(url) { items.append(url); changed = true }
        }
        if importedChanged { UserDefaults.standard.set(Array(imported), forKey: importedKey) }
        if changed { persist() }
    }

    /// Normalise a favorites-JSON entry into a usable path: trim whitespace, strip
    /// one layer of surrounding quotes (users sometimes shell-quote a path with
    /// spaces inside the JSON string — issue #31), then expand a leading `~`.
    static func cleanFavoritePath(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count >= 2,
           (s.hasPrefix("'") && s.hasSuffix("'")) || (s.hasPrefix("\"") && s.hasSuffix("\"")) {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s.isEmpty ? "" : (s as NSString).expandingTildeInPath
    }

    func contains(_ url: URL) -> Bool {
        items.contains { $0.path == url.path }
    }

    func toggle(_ url: URL) {
        if contains(url) { remove(url) } else { add(url) }
    }

    /// Only real on-disk locations can be favorited. ⌘⇧D / the toolbar star are
    /// available on virtual (anf://recents, smart folders) and remote (sftp://)
    /// locations too — favoriting one persisted a garbage path that became a
    /// broken favorite after relaunch.
    nonisolated static func isFavoritable(_ url: URL) -> Bool { url.isFileURL && !url.path.isEmpty }

    func add(_ url: URL) {
        guard Self.isFavoritable(url), !contains(url) else { return }
        items.append(url); persist()
    }

    func remove(_ url: URL) {
        items.removeAll { $0.path == url.path }; persist()
    }

    /// Drop folders into the pins at `index`, preserving the dropped order:
    /// brand-new folders are added, already-pinned ones relocate to the drop
    /// point (drag a folder onto the sidebar to pin / rearrange, issue #53).
    /// Non-directories are ignored. Returns how many folders ended up placed.
    @discardableResult
    func drop(_ urls: [URL], at index: Int) -> Int {
        let folders = urls.filter(Self.isDirectory)
        guard !folders.isEmpty else { return 0 }
        items = Self.placing(items.map(\.path), drop: folders.map(\.path), at: index)
            .map { URL(fileURLWithPath: $0) }
        persist()
        // `placing` always inserts every dropped folder, so the count placed is
        // just the de-duplicated folder count.
        var seen = Set<String>()
        return folders.filter { seen.insert($0.path).inserted }.count
    }

    private func persist() {
        UserDefaults.standard.set(items.map(\.path), forKey: key)
    }

    static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
    }

    /// Pure list transform behind `move`/`drop` (tested directly): drop
    /// `dropPaths` into `current` at `index`, removing any of them already
    /// present so they relocate rather than duplicate, and de-duplicating the
    /// dropped list itself. Order within the drop is preserved.
    static func placing(_ current: [String], drop dropPaths: [String], at index: Int) -> [String] {
        let dropSet = Set(dropPaths)
        // Removing relocated items that sit before the drop point shifts the
        // insertion index left by that many.
        let clamped = min(max(0, index), current.count)
        let removedBefore = current.prefix(clamped).filter { dropSet.contains($0) }.count
        var out = current.filter { !dropSet.contains($0) }
        let insertAt = min(max(0, clamped - removedBefore), out.count)
        var seen = Set<String>()
        let ordered = dropPaths.filter { seen.insert($0).inserted }
        out.insert(contentsOf: ordered, at: insertAt)
        return out
    }
}

// MARK: - Pane (a stack of tabs)

/// One on-screen panel: an ordered set of tabs, each its own `BrowserModel`.
@MainActor
@Observable
final class PaneModel: Identifiable {
    let id = UUID()
    private(set) var tabs: [BrowserModel]
    var activeIndex: Int = 0 {
        didSet {
            // Pure renumbering (a tab closed/moved elsewhere in the strip): the
            // SAME tab stays active, nobody was left or entered — no snapping.
            guard !renumbering else { return }
            // Snap the tab we just LEFT back to its lock, so a pinned tab always
            // rests at — and its chip is labeled with — its locked folder once
            // it's no longer active, instead of lingering on the temporary place
            // it was browsed to (the stale "!workingdir" label, issue #57).
            if oldValue != activeIndex, tabs.indices.contains(oldValue) {
                snapToLock(tabs[oldValue])
            }
            // A locked tab (issue #14) also snaps back to its pinned folder
            // whenever it becomes active — selecting/cycling to it returns there
            // even if it was navigated elsewhere meanwhile.
            guard tabs.indices.contains(activeIndex) else { return }
            snapToLock(tabs[activeIndex])
        }
    }

    @ObservationIgnored private var renumbering = false

    /// Point `activeIndex` at the tab that is ALREADY active after the tab array
    /// changed under it. Skips the didSet's lock-snapping: that is for real tab
    /// switches, and here it would yank a pinned tab the user is browsing in
    /// back to its lock just because a neighbour was closed or dragged.
    private func renumberActive(to index: Int) {
        renumbering = true
        activeIndex = index
        renumbering = false
    }

    /// Return a locked tab to its locked folder if it has wandered off.
    private func snapToLock(_ tab: BrowserModel) {
        guard let locked = tab.lockedURL,
              tab.currentURL.standardizedFileURL.path != locked.standardizedFileURL.path
        else { return }
        tab.navigate(to: locked)
    }

    /// "Focus my pane" — set by the workspace; propagated to every tab here.
    @ObservationIgnored var onActivity: (() -> Void)? {
        didSet { tabs.forEach { configure($0) } }
    }

    /// "Open the (global) terminal at this folder" — set by the workspace.
    @ObservationIgnored var onRequestTerminal: ((URL) -> Void)? {
        didSet { tabs.forEach { configure($0) } }
    }

    init(start: URL) {
        tabs = [BrowserModel(start: start)]
        tabs.forEach { configure($0) }
    }

    var current: BrowserModel { tabs[clampedIndex(activeIndex, count: tabs.count)] }

    private func configure(_ model: BrowserModel) {
        model.onActivity = onActivity
        model.onOpenTerminal = { [weak self] url in self?.onRequestTerminal?(url) }
    }

    func replaceTabs(_ models: [BrowserModel], activeIndex: Int) {
        guard !models.isEmpty else { return }
        models.forEach { configure($0) }
        tabs = models
        self.activeIndex = clampedIndex(activeIndex, count: models.count)
    }

    func newTab(at url: URL? = nil) {
        let target = url ?? current.currentURL
        let tab = BrowserModel(start: target)
        configure(tab)
        tabs.append(tab)
        activeIndex = tabs.count - 1
    }

    func closeTab(_ idx: Int) {
        guard tabs.count > 1, tabs.indices.contains(idx) else { return }
        let wasActive = activeIndex
        tabs.remove(at: idx)
        if idx < wasActive {
            // Everything right of the closed tab shifted left by one — follow the
            // active tab. Leaving the index alone silently switched the pane to
            // the right-hand neighbour whenever a tab LEFT of the active one closed.
            renumberActive(to: wasActive - 1)
        } else if activeIndex >= tabs.count {
            activeIndex = tabs.count - 1   // closed the active, last tab → its left neighbour
        }
    }

    func closeCurrent() { closeTab(activeIndex) }

    func select(_ idx: Int) { if tabs.indices.contains(idx) { activeIndex = idx } }

    func cycle(_ delta: Int) {
        guard !tabs.isEmpty else { return }
        activeIndex = (activeIndex + delta + tabs.count) % tabs.count
    }

    /// Drag-reorder a tab to a new position (issue #68); the same tab stays
    /// active after the move.
    func moveTab(from src: Int, to dst: Int) {
        guard tabs.indices.contains(src), tabs.indices.contains(dst), src != dst else { return }
        let active = tabs[activeIndex]
        var copy = tabs
        copy.insert(copy.remove(at: src), at: dst)
        tabs = copy
        if let i = tabs.firstIndex(where: { $0 === active }) { renumberActive(to: i) }
    }
}

// MARK: - Workspace (layout + panes + favorites)

enum PaneLayout: String, CaseIterable, Identifiable {
    case single, dual, rows, quad
    var id: String { rawValue }
    var count: Int {
        switch self { case .single: 1; case .dual, .rows: 2; case .quad: 4 }
    }
    var symbol: String {
        switch self {
        case .single: "square"
        case .dual:   "rectangle.split.2x1"
        case .rows:   "rectangle.split.1x2"
        case .quad:   "square.grid.2x2"
        }
    }
    var title: String {
        switch self {
        case .single: L("Single Pane (⌘1)", "단일창 (⌘1)")
        case .dual:   L("Two Panes (⌘2)", "2분할 좌우 (⌘2)")
        case .rows:   L("Two Rows (⌘3)", "2행 상하 (⌘3)")
        case .quad:   L("Four Panes (⌘4)", "4분할 (⌘4)")
        }
    }
}

/// Top-level window state: the pane layout, the panes themselves, which pane is
/// focused, and the shared favorites. The active pane's current tab is what the
/// toolbar, sidebar and keyboard all act on.
@MainActor
@Observable
final class WorkspaceModel {
    /// NotificationCenter tokens from init — removed on deinit. Block-based
    /// observers are retained by the center forever otherwise, so every closed
    /// window (each window owns a WorkspaceModel) would leave zombie observers
    /// firing on app-wide notifications. nonisolated(unsafe) + ObservationIgnored:
    /// written once in init, read once in (nonisolated) deinit — no concurrent
    /// access, and nothing observes it (the macro would otherwise wrap it).
    @ObservationIgnored private nonisolated(unsafe) var observerTokens: [any NSObjectProtocol] = []

    deinit {
        for t in observerTokens { NotificationCenter.default.removeObserver(t) }
    }

    var panes: [PaneModel]
    var activePane: Int = 0
    var layout: PaneLayout = .single
    var sidebarVisible = true
    /// Bottom status/path bar — hidden by default; 보기 메뉴 / ⌘/ toggles it.
    var pathBarVisible = false
    var inspectorVisible = false
    var inspectorWidth: CGFloat = 300
    var paletteVisible = false {
        didSet { InputGate.modalActive = paletteVisible }
    }
    /// First-launch shortcut cheat sheet (reopenable from the View menu).
    var showWelcome = !UserDefaults.standard.bool(forKey: "anf.welcomed.v1")
    // Shared across all windows so a favorite / SSH host / saved view added in one
    // window is visible in the others and no window's save clobbers another's.
    var favorites: FavoritesStore { .shared }
    var customSSH: CustomSSHStore { .shared }
    var ftpServers: FTPServersStore { .shared }
    var savedViews: SavedViewsStore { .shared }
    /// App-wide saved searches (singleton); exposed here so the sidebar can observe
    /// and list them alongside the per-window stores.
    var smartFolders: SmartFoldersStore { .shared }

    // Split proportions for the pane grid: fraction of width given to the left
    // column (dual/quad) and of height given to the top row (rows/quad).
    var splitRatioH: CGFloat = 0.5
    var splitRatioV: CGFloat = 0.5

    /// Font size for the inspector's text previews (markdown/json/plain text/
    /// office bodies). ⌘+ / ⌘− adjusts it while the inspector shows one; the
    /// choice persists across launches. Default leans large — previews are for
    /// reading, not editing.
    var previewTextSize: CGFloat = WorkspaceModel.loadPreviewTextSize() {
        didSet { UserDefaults.standard.set(Double(previewTextSize), forKey: Self.previewTextSizeKey) }
    }
    private static let previewTextSizeKey = "anf.previewTextSize"

    static func loadPreviewTextSize() -> CGFloat {
        let stored = UserDefaults.standard.double(forKey: previewTextSizeKey)
        return stored >= 9 && stored <= 28 ? CGFloat(stored) : 16
    }

    func bumpPreviewTextSize(_ direction: Int) {
        previewTextSize = min(max(previewTextSize + CGFloat(direction), 9), 28)
    }

    // MARK: - Global terminal drawer (one per window, full content width)

    /// Terminal sessions, shown as tabs in the drawer. `terminal` is the active one.
    private(set) var terminals: [TerminalSession] = []
    var activeTerminalIndex = 0
    var terminal: TerminalSession? {
        terminals.indices.contains(activeTerminalIndex) ? terminals[activeTerminalIndex] : nil
    }
    var showTerminal = false
    var terminalHeight: CGFloat = 280
    /// True once the user has dragged the divider — stops the auto 1/3-height
    /// default from overriding their chosen height on subsequent opens.
    var terminalHeightUserSet = false

    /// Font size for the terminal (⌘+ / ⌘− when the terminal is focused).
    var terminalFontSize: CGFloat = 13 {
        didSet { terminals.forEach { $0.applyFontSize(terminalFontSize) } }
    }

    /// User-chosen terminal body font (the "terminalFont" setting, #83), mirrored
    /// to UserDefaults by Keymap from the settings file. Empty = built-in default.
    var terminalFontFamily: String {
        (UserDefaults.standard.string(forKey: "anf.terminalFont") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Clamp the drawer height. When `available` (the content height) is known the
    /// drawer may grow up to 80% of it; otherwise a generous absolute cap applies.
    static func clampTerminalHeight(_ h: CGFloat, available: CGFloat? = nil) -> CGFloat {
        let cap = available.map { max(200, $0 * 0.8) } ?? 1400
        return min(max(h, 120), cap)
    }

    func bumpTerminalFontSize(_ direction: Int) {
        terminalFontSize = min(max(terminalFontSize + CGFloat(direction), 8), 24)
        save()
    }

    func openTerminal(at directory: URL) {
        // Per-folder: reuse a live local shell started in THIS folder, else open a
        // new tab for it — so each folder tab gets its own terminal (#29).
        let target = directory.standardizedFileURL
        if let i = terminals.firstIndex(where: {
            $0.sshHost == nil && $0.isRunning && $0.startDirectory?.standardizedFileURL == target
        }) {
            activeTerminalIndex = i
        } else {
            addTerminalTab(.shell(at: directory))
        }
        showTerminal = true
    }

    func openSSH(_ host: String) {
        if focusExistingSSHTab(host) { return }
        addTerminalTab(.ssh(host))
        showTerminal = true
    }

    func openSSH(_ custom: CustomSSHHost) {
        if focusExistingSSHTab(custom.target) { return }
        addTerminalTab(.ssh(custom))
        showTerminal = true
    }

    /// Open an SFTP session to `host` in the global terminal drawer.
    func openSFTP(_ host: String) {
        addTerminalTab(.sftp(host))
        showTerminal = true
    }

    /// Sessions live as tabs: opening another host ADDS a tab (the old PTY keeps
    /// running in its own tab) instead of replacing the drawer's only session.
    private func addTerminalTab(_ s: TerminalSession) {
        s.applyFontSize(terminalFontSize)
        let font = terminalFontFamily
        if !font.isEmpty { s.applyFontFamily(font) }
        terminals.append(s)
        activeTerminalIndex = terminals.count - 1
    }

    private func focusExistingSSHTab(_ host: String) -> Bool {
        guard let i = terminals.firstIndex(where: { $0.sshHost == host && $0.isRunning }) else {
            return false
        }
        activeTerminalIndex = i
        showTerminal = true
        terminals[i].focus()
        return true
    }

    /// Close one terminal tab (kills its PTY). Closing the last hides the drawer.
    /// Drag-reorder a terminal session tab (issue #68); keeps focus on it.
    func moveTerminal(from src: Int, to dst: Int) {
        guard terminals.indices.contains(src), terminals.indices.contains(dst), src != dst else { return }
        let active = terminals[activeTerminalIndex]
        var copy = terminals
        copy.insert(copy.remove(at: src), at: dst)
        terminals = copy
        if let i = terminals.firstIndex(where: { $0 === active }) { activeTerminalIndex = i }
    }

    func closeTerminal(at index: Int) {
        guard terminals.indices.contains(index) else { return }
        terminals[index].view.terminate()
        terminals.remove(at: index)
        if terminals.isEmpty {
            showTerminal = false
            activeTerminalIndex = 0
        } else if index < activeTerminalIndex {
            // Sessions right of the closed one shifted left — stay on the SAME
            // session instead of silently switching to its right neighbour.
            activeTerminalIndex -= 1
        } else if activeTerminalIndex >= terminals.count {
            activeTerminalIndex = terminals.count - 1
        }
    }

    /// Kill every terminal session of this workspace (its window is closing).
    /// Without this the shells/ssh sessions keep running, master fds open, until
    /// the app quits. `showTerminal` is left alone: it is persisted drawer state.
    func terminateAllTerminals() {
        terminals.forEach { $0.view.terminate() }
        terminals = []
        activeTerminalIndex = 0
    }

    /// Browse `host` over SFTP directly in the active pane (no terminal, no
    /// sshfs/macFUSE) — the remote home opens as a normal folder listing.
    func openRemote(_ host: String) {
        activePaneModel.current.openRemote(host: host)
    }

    /// Browse a saved `ftp(s)://` server in the active pane (curl-driven, no mount).
    func openFTP(_ url: URL) {
        activePaneModel.current.openFTP(url)
    }

    /// Ask for an FTP address, then connect. `defaultValue` pre-fills the field so
    /// "Edit…" on a saved server reopens it with its own address.
    func connectFTPPrompt(defaultValue: String = "ftp://") {
        activePaneModel.current.connectFTPPrompt(defaultValue: defaultValue)
    }

    /// Mount `host` over SFTP (sshfs) and open it in the active pane, so the
    /// remote filesystem is browsed like a local folder. Requires sshfs.
    func mountSFTP(_ host: String) {
        RemoteMount.shared.mount(host: host) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let url):
                self.activePaneModel.current.navigate(to: url)
            case .failure(let message):
                RemoteMount.presentError(message)
            }
        }
    }

    /// `available` is the live content width — the inspector may take up to 55%
    /// of it (≈ half the window). Without a measurement only a sanity cap applies.
    static func clampInspectorWidth(_ w: CGFloat, available: CGFloat? = nil) -> CGFloat {
        let cap = available.map { max(320, $0 * 0.55) } ?? 2000
        return min(max(w, 220), cap)
    }

    static func clampSplitRatio(_ r: CGFloat) -> CGFloat {
        min(max(r, 0.15), 0.85)
    }

    /// "60% · 40%" — the split shown in the divider HUD while dragging (issue #12).
    /// The two halves always sum to 100 so rounding never shows e.g. 60% · 41%.
    nonisolated static func splitLabel(_ ratio: CGFloat) -> String {
        let left = Int((ratio * 100).rounded())
        return "\(left)% · \(100 - left)%"
    }

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        panes = (0..<4).map { _ in PaneModel(start: home) }
        restore()
        wireActivity()
        // "previewTextSize" in the ⌘, settings file applies live on reload.
        observerTokens.append(NotificationCenter.default.addObserver(
            forName: Keymap.previewTextSizeChanged, object: nil, queue: .main
        ) { [weak self] note in
            guard let size = note.object as? CGFloat else { return }
            MainActor.assumeIsolated { self?.previewTextSize = size }
        })
        // A file op (move/trash/rename) in one tab broadcasts the directories it
        // touched; refresh every OTHER tab/pane showing them, so a source folder
        // open in another tab doesn't go stale (FSEvents lands too, but ~0.2s
        // later and not at all on network mounts' polling interval).
        observerTokens.append(NotificationCenter.default.addObserver(
            forName: BrowserModel.dirsChangedNote, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self,
                      let dirs = note.userInfo?["dirs"] as? Set<String> else { return }
                let except = note.userInfo?["except"] as? UUID
                for pane in self.panes {
                    for tab in pane.tabs where tab.id != except {
                        // externalRefresh, NOT reload(): this is a change made
                        // OUTSIDE the tab, and a plain reload clears the tab's
                        // selection — whose didSet fires onActivity and yanks
                        // activePane to whatever pane refreshed last (focus
                        // stolen by a background pane after every file op, the
                        // #47 bug class). externalRefresh also defers while an
                        // inline rename is open there.
                        if dirs.contains(tab.currentURL.standardizedFileURL.path) { tab.externalRefresh() }
                    }
                }
            }
        })
        // The window that was main most recently owns the saved layout (see save()).
        observerTokens.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let window = note.object as? NSWindow,
                      WindowRegistry.workspace(for: window) === self else { return }
                Self.layoutOwner = self
            }
        })
        // Index the focused folder's subtree (not all of home) so the first ⌘K is
        // instant and the scope follows the focused pane.
        FileIndex.shared.build(for: active.currentURL)
        // Debug hook: ANF_LAYOUT=single|dual|rows|quad forces the initial layout
        // (headless visual verification — clicks can't be synthesized here).
        if let forced = ProcessInfo.processInfo.environment["ANF_LAYOUT"],
           let l = PaneLayout(rawValue: forced) {
            layout = l
            activePane = clampedIndex(activePane, count: l.count)
        }
    }

    /// Make any interaction inside a pane mark it active, so ⌘T / shortcuts target
    /// the pane the user is actually working in.
    private func wireActivity() {
        for (i, pane) in panes.enumerated() {
            pane.onActivity = { [weak self] in
                guard let self else { return }
                self.activePane = i
                FileIndex.shared.build(for: self.active.currentURL)
            }
            pane.onRequestTerminal = { [weak self] url in self?.openTerminal(at: url) }
        }
    }

    // MARK: - Persistence (zero-config: restored automatically on launch)

    private static let stateKey = "anf.workspace.v1"

    private struct TabState: Codable {
        var path: String; var viewMode: String; var locked: String?
        /// Tab lives on a network volume — restore keeps it even while the
        /// share is unmounted, instead of dropping the tab (and pin) forever (#101).
        var network: Bool?
    }
    private struct PaneState: Codable { var tabs: [TabState]; var activeIndex: Int }
    private struct State: Codable {
        var layout: String
        var activePane: Int
        var sidebarVisible: Bool
        var inspectorVisible: Bool
        var inspectorWidth: Double?
        var pathBarVisible: Bool?
        var splitRatioH: Double?
        var splitRatioV: Double?
        var terminalFontSize: Double?
        var terminalHeight: Double?
        var terminalHeightUserSet: Bool?
        var panes: [PaneState]
    }

    /// The workspace whose window was MAIN most recently. There is one saved
    /// layout (`anf.workspace.v1`) but every window saves — on losing key, on
    /// close, and all of them at quit — so the layout restored at next launch
    /// was whichever window happened to write last (at quit: the last one in
    /// the registry, not the one the user was looking at). Deliberate rule:
    /// the next launch restores the window the user last worked in. Restoring
    /// EVERY window is a separate feature this does not attempt.
    private static weak var layoutOwner: WorkspaceModel?

    /// Whether this workspace may write the shared layout key. A workspace with
    /// no registered window (tests, headless harnesses) always may; among real
    /// windows only the owner may — unless the owner's window is gone.
    private var ownsSavedLayout: Bool {
        let live = WindowRegistry.controllers.map(\.workspace)
        guard live.contains(where: { $0 === self }) else { return true }
        // A window is shown before it is registered, so its very first
        // become-main can slip past the observer — fall back to asking AppKit.
        // …so ask AppKit FIRST: a window opened with ⌘N never became the stored
        // owner, and quitting from it restored the older window's layout. The
        // stored owner only answers when no window is main (app deactivated).
        let owner = WindowRegistry.workspace(for: NSApplication.shared.mainWindow) ?? Self.layoutOwner
        guard let owner, live.contains(where: { $0 === owner }) else { return true }
        return owner === self
    }

    func save() {
        // Pin memory is shared data, keyed per pin: it is saved for EVERY window.
        defer { rememberPinContext() }
        guard ownsSavedLayout else { return }
        let state = State(
            layout: layout.rawValue,
            activePane: activePane,
            sidebarVisible: sidebarVisible,
            inspectorVisible: inspectorVisible,
            inspectorWidth: inspectorWidth,
            pathBarVisible: pathBarVisible,
            splitRatioH: splitRatioH,
            splitRatioV: splitRatioV,
            terminalFontSize: terminalFontSize,
            terminalHeight: Double(terminalHeight),
            terminalHeightUserSet: terminalHeightUserSet,
            // Only visible panes persist: setLayout resets newly revealed panes
            // to the current folder anyway, so saving hidden panes' tabs only
            // resurrects dead listings (a hidden 26k tab cost ~15MB at launch).
            panes: panes.prefix(layout.count).map { pane in
                PaneState(
                    tabs: pane.tabs.map {
                        TabState(path: TabLocation.persisted($0.currentURL), viewMode: $0.viewMode.rawValue,
                                 locked: $0.lockedURL.map(TabLocation.persisted),   // persist tab pin (issue #29)
                                 network: $0.isOnNetworkVolume ? true : nil)
                    },
                    activeIndex: pane.activeIndex
                )
            }
        )
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: Self.stateKey)
        }
        // (The deferred rememberPinContext keeps the active pin's remembered
        // split in lockstep — layout edits, tab changes and ratio drags all
        // funnel through save — so quitting mid-context still restores it.)
    }

    private func restore() {
        guard let data = UserDefaults.standard.data(forKey: Self.stateKey),
              let state = try? JSONDecoder().decode(State.self, from: data) else { return }

        // Restore the full window arrangement: pane layout (1/2/rows/4) along
        // with per-pane tabs and their view modes below.
        if let l = PaneLayout(rawValue: state.layout) { layout = l }
        sidebarVisible = state.sidebarVisible
        inspectorVisible = state.inspectorVisible
        if let w = state.inspectorWidth {
            inspectorWidth = Self.clampInspectorWidth(CGFloat(w))
        }
        if let p = state.pathBarVisible { pathBarVisible = p }
        if let r = state.splitRatioH { splitRatioH = Self.clampSplitRatio(CGFloat(r)) }
        if let r = state.splitRatioV { splitRatioV = Self.clampSplitRatio(CGFloat(r)) }
        if let fs = state.terminalFontSize {
            terminalFontSize = min(max(CGFloat(fs), 8), 24)
        }
        // Terminal drawer height was saved on every divider drag but never restored
        // (issue #29) — it reset to the default each launch. userSet stops the auto
        // 1/3-height default from overriding the user's chosen height.
        if let th = state.terminalHeight { terminalHeight = Self.clampTerminalHeight(CGFloat(th)) }
        if let u = state.terminalHeightUserSet { terminalHeightUserSet = u }

        // `PathProbe` (not `fm.fileExists`): a folder on a now-unreachable network
        // share blocks the main thread for the mount's full timeout, beachballing
        // relaunch when a saved folder lived on that share. Probe EVERY saved tab
        // path across all panes concurrently in one timeout window, not one blocking
        // probe per tab (which summed to seconds for a multi-tab NAS Workspace).
        let validPaths = PathProbe.existingDirectories(
            state.panes.prefix(panes.count).flatMap { $0.tabs.map(\.path) }.filter(TabLocation.isLocalPath))
        for (i, paneState) in state.panes.enumerated() where i < layout.count && i < panes.count {
            // Network tabs are kept even when their path doesn't answer: right
            // after login the share simply isn't MOUNTED yet — dropping the tab
            // here (and then saving that state) permanently lost the user's
            // pinned network folder (#101). The reconnect card + auto-remount
            // handle the not-yet-mounted window at runtime.
            // Remote/virtual tabs (stored as a URL, see TabLocation) have nothing
            // on disk to probe — they come back as what they were.
            let validTabs = paneState.tabs.filter {
                validPaths.contains($0.path) || $0.network == true || !TabLocation.isLocalPath($0.path)
            }
            guard !validTabs.isEmpty else { continue }
            let pane = panes[i]
            let models = validTabs.map { ts -> BrowserModel in
                // knownNetwork: an unmounted share can't answer "are you network?",
                // and an unknown answer must not downgrade the saved fact — or the
                // next save drops the flag and the launch after that drops the tab.
                let m = BrowserModel(start: TabLocation.url(from: ts.path),
                                     knownNetwork: ts.network == true)
                if let vm = ViewMode(rawValue: ts.viewMode) { m.setRestoredViewMode(vm) }
                if let lp = ts.locked { m.lockedURL = TabLocation.url(from: lp) }   // restore tab pin (#29)
                return m
            }
            pane.replaceTabs(models, activeIndex: clampedIndex(paneState.activeIndex, count: models.count))
        }
        // Saved state is external data — a negative index must not reach panes[-1].
        activePane = clampedIndex(state.activePane, count: layout.count)
    }

    // MARK: - Saved Views (named window arrangements)

    /// Snapshot the current pane layout + tabs so it can be recalled later.
    func captureSnapshot() -> ViewSnapshot {
        ViewSnapshot(
            layout: layout.rawValue,
            activePane: activePane,
            splitRatioH: Double(splitRatioH),
            splitRatioV: Double(splitRatioV),
            panes: panes.prefix(layout.count).map { pane in
                ViewSnapshot.Pane(
                    tabs: pane.tabs.map {
                        ViewSnapshot.Tab(path: TabLocation.persisted($0.currentURL), viewMode: $0.viewMode.rawValue,
                                         network: $0.isOnNetworkVolume ? true : nil)
                    },
                    activeIndex: pane.activeIndex)
            }
        )
    }

    /// Restore a saved arrangement: layout, split ratios and each pane's tabs.
    func applySnapshot(_ snap: ViewSnapshot) {
        if let l = PaneLayout(rawValue: snap.layout) { layout = l }
        splitRatioH = Self.clampSplitRatio(CGFloat(snap.splitRatioH))
        splitRatioV = Self.clampSplitRatio(CGFloat(snap.splitRatioV))
        let validPaths = PathProbe.existingDirectories(
            snap.panes.prefix(panes.count).flatMap { $0.tabs.map(\.path) }.filter(TabLocation.isLocalPath))
        for (i, paneState) in snap.panes.enumerated() where i < panes.count {
            // Same keep-network / keep-remote rules as restore() — see there (#101).
            let validTabs = paneState.tabs.filter {
                validPaths.contains($0.path) || $0.network == true || !TabLocation.isLocalPath($0.path)
            }
            guard !validTabs.isEmpty else { continue }
            let models = validTabs.map { ts -> BrowserModel in
                // knownNetwork: an unmounted share can't answer "are you network?",
                // and an unknown answer must not downgrade the saved fact — or the
                // next save drops the flag and the launch after that drops the tab.
                let m = BrowserModel(start: TabLocation.url(from: ts.path),
                                     knownNetwork: ts.network == true)
                if let vm = ViewMode(rawValue: ts.viewMode) { m.setRestoredViewMode(vm) }
                return m
            }
            panes[i].replaceTabs(models, activeIndex: clampedIndex(paneState.activeIndex, count: models.count))
        }
        activePane = clampedIndex(snap.activePane, count: layout.count)
        save()
    }

    /// Save the current arrangement under `name`.
    func saveCurrentView(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let snap = captureSnapshot()
        // Saving the exact same arrangement twice just highlights the existing
        // Workspace instead of creating a duplicate row.
        if let existing = savedViews.views.first(where: { $0.snapshot == snap }) {
            activeViewID = existing.id
            return
        }
        let view = SavedView(name: trimmed, snapshot: snap)
        savedViews.add(view)
        // The window currently *is* this arrangement — make it the active context.
        activeViewID = view.id
    }

    /// The Workspace (saved view) currently providing the window's arrangement —
    /// drives the sidebar highlight. This is a *context*, not a location: it stays
    /// active while the user navigates panes/tabs inside it, and clears only when
    /// the structure changes (another Workspace applied, or the layout edited).
    var activeViewID: UUID?

    func applyView(_ view: SavedView) {
        rememberPinContext()
        activePinPath = nil
        activeViewID = view.id
        applySnapshot(view.snapshot)
    }

    /// One-deep backup of the last multi-pane arrangement, captured whenever a
    /// layout change collapses panes. Restored via 보기 → 마지막 분할 배치 복원.
    @ObservationIgnored private var lastSplitBackup: ViewSnapshot?

    func restoreLastSplit() {
        guard let snap = lastSplitBackup else { NSSound.beep(); return }
        activeViewID = nil
        applySnapshot(snap)
    }

    var hasLastSplitBackup: Bool { lastSplitBackup != nil }

    // MARK: - Pinned-folder split memory

    /// The pinned folder the window is currently "in" (set by openPinned). While
    /// set, every save() keeps that pin's arrangement up to date, so pin A →
    /// split & arrange → pin B → pin A restores A's split exactly.
    @ObservationIgnored private var activePinPath: String?
    /// The last multi-pane arrangement per pinned folder lives in
    /// `PinSnapshotStore` — shared by every window, persisted across launches.
    /// Single-pane contexts are intentionally NOT remembered: a pin click is a
    /// plain "go there" unless the user split while inside it.

    /// Record (or forget) the arrangement of the pin context this window is in
    /// (or is leaving): a split is worth coming back to; collapsing to a single
    /// pane dissolves it. Touches only this pin's entry.
    private func rememberPinContext() {
        guard let path = activePinPath else { return }
        PinSnapshotStore.set(layout.count > 1 ? captureSnapshot() : nil, for: path)
    }

    var activePaneModel: PaneModel { panes[clampedIndex(activePane, count: panes.count)] }
    var active: BrowserModel { activePaneModel.current }

    func focusPane(_ i: Int) {
        // Only mutate when it actually changes: clicking inside the already-active
        // pane shouldn't fire an observation → re-render on every click (#73).
        if panes.indices.contains(i), activePane != i { activePane = i }
    }

    func cyclePane(_ delta: Int) {
        let n = layout.count
        activePane = (activePane + delta + n) % n
    }

    /// Sidebar folder click. In a SPLIT layout it navigates only the focused
    /// pane (issue #3: people park a network drive in one pane and browse local
    /// folders in the other — a click must never clobber the opposite pane).
    /// In single layout, a pin that had a split going restores that whole
    /// arrangement; otherwise it just navigates.
    func openPinned(_ url: URL) {
        if layout.count > 1 {
            // Pure navigation: leave the pin-context machinery alone so the
            // current context keeps tracking this (still-live) arrangement.
            active.navigate(to: url)
            return
        }
        rememberPinContext()
        activePinPath = nil   // cleared during the transition so save() can't
                              // stamp the old pin with the new arrangement
        let path = url.standardizedFileURL.path
        if let snap = PinSnapshotStore.snapshot(for: path) {
            // This pin had a split going — bring the whole arrangement back.
            activeViewID = nil
            applySnapshot(snap)
        } else {
            active.navigate(to: url)
        }
        activePinPath = path
    }

    func setLayout(_ l: PaneLayout) {
        // Editing the layout by hand leaves the saved Workspace's arrangement —
        // drop the context highlight. (applySnapshot sets `layout` directly, so
        // applying a Workspace doesn't pass through here.)
        activeViewID = nil
        let oldCount = layout.count
        let here = active.currentURL
        // Shrinking discards a hand-built arrangement — keep one automatic
        // backup so an accidental ⌘1 isn't destructive (보기 → 복원).
        if l.count < oldCount, oldCount > 1 {
            lastSplitBackup = captureSnapshot()
        }
        layout = l
        // Splitting starts every newly revealed pane at the folder being split
        // (not whatever stale tabs it held), so 1→4 shows four copies of the
        // current directory; the user then arranges each pane and saves the
        // result as a Workspace. Panes that were already visible keep theirs.
        if l.count > oldCount {
            for i in oldCount..<min(l.count, panes.count) {
                // Reuse the pane's existing model when it already shows `here` —
                // a fresh BrowserModel forces SwiftUI to rebuild that pane's
                // table view, which is the entire cost of ⌘1–4 on big folders.
                if panes[i].tabs.count == 1, panes[i].current.currentURL == here { continue }
                panes[i].replaceTabs([BrowserModel(start: here)], activeIndex: 0)
            }
        }
        if activePane >= l.count { activePane = 0 }
        save()
    }

    /// Close the focused pane: collapse to a single pane showing one of the other
    /// (surviving) panes. No-op in single layout.
    func closeActivePane() {
        guard layout.count > 1 else { NSSound.beep(); return }
        let survivorIdx = (0..<layout.count).first { $0 != activePane } ?? 0
        if survivorIdx != 0 {
            let survivor = panes[survivorIdx]
            let movedTabs = survivor.tabs
            let movedIdx = survivor.activeIndex
            panes[0].replaceTabs(movedTabs, activeIndex: movedIdx)
            // The survivor slot just handed its live BrowserModel instances to
            // pane 0 — it must NOT keep referencing them, or a later split reuses
            // this hidden pane and the two panes share one model and move in
            // lockstep (#50). Reset it to a fresh, independent model.
            let folder = movedTabs[min(movedIdx, movedTabs.count - 1)].currentURL
            survivor.replaceTabs([BrowserModel(start: folder)], activeIndex: 0)
        }
        activePane = 0
        setLayout(.single)
    }

    func toggleFavoriteCurrent() {
        favorites.toggle(active.currentURL)
    }

    /// What ⌃` (and the toolbar button) does — pure show/hide so it's unit-testable
    /// without a live PTY. The terminal carries its OWN tabs now, so toggling no
    /// longer spawns a per-folder shell; it just reveals or hides the drawer (#76).
    enum TerminalToggle: Equatable { case hide, show }
    static func terminalToggleAction(showing: Bool) -> TerminalToggle {
        showing ? .hide : .show
    }

    func toggleTerminal() {
        switch Self.terminalToggleAction(showing: showTerminal) {
        case .hide:
            showTerminal = false   // keep sessions running; just hide the drawer
        case .show:
            // First open: give the drawer one shell so it isn't empty. Started at
            // the current folder as a convenience, not as a per-folder binding.
            if terminals.isEmpty { addTerminalTab(.shell(at: active.currentURL)) }
            showTerminal = true
            focusActiveTerminal()
        }
    }

    /// Toolbar terminal button (#76): always open — or focus — a shell for the
    /// CURRENT folder tab, so each folder tab gets its own terminal at its own
    /// location. It never hides on a repeat press (that was perceived as the old
    /// "it just toggles" behavior, #76); use ⌃` or the drawer's ∨ button to hide.
    /// Run a saved user script (⌘K, #103 follow-up) in the built-in terminal at
    /// the active folder — reuses that folder's live shell if one exists.
    func runScript(_ script: URL) {
        openTerminal(at: active.currentURL)
        terminal?.run(UserScripts.command(for: script))
    }

    func openTerminalForActiveFolder() {
        openTerminal(at: active.currentURL)
        focusActiveTerminal()
    }

    /// The "+" in the terminal drawer: always open a fresh terminal tab, started at
    /// the current folder. This is the terminal's own tabbing — independent of the
    /// file-browser's folder tabs (#76).
    func newTerminalTab() {
        addTerminalTab(.shell(at: active.currentURL))
        showTerminal = true
        focusActiveTerminal()
    }

    /// Hand keyboard focus to the active terminal once SwiftUI re-inserts its view
    /// into a window. Retry briefly, but stop if the drawer closed or the active
    /// session changed in the meantime (don't steal focus back).
    private func focusActiveTerminal() {
        guard let t = terminal else { return }
        func tryFocus(_ remaining: [Double]) {
            guard showTerminal, terminal === t else { return }
            if t.view.window != nil { t.focus(); return }
            guard let next = remaining.first else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + next) {
                tryFocus(Array(remaining.dropFirst()))
            }
        }
        tryFocus([0.0, 0.08, 0.2])
    }

    /// Mdir-style: copy/move the active pane's selection into the next visible pane.
    func transferToOtherPane(move: Bool) {
        guard layout.count > 1 else { NSSound.beep(); return }
        let src = active
        let destPane = panes[(activePane + 1) % layout.count]
        let dest = destPane.current
        guard dest.currentURL.path != src.currentURL.path else { NSSound.beep(); return }
        // externalRefresh: the change lands in dest from OUTSIDE it — a plain
        // reload would clear dest's selection and steal the pane focus.
        src.copySelection(into: dest.currentURL, move: move) { dest.externalRefresh() }
    }
}
