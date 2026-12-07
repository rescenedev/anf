import AppKit

/// Native sidebar: an `NSOutlineView` source list (no SwiftUI). Sections are
/// collapsible group rows; highlight follows anf's single-highlight rule
/// (Workspace context owns it; otherwise the row matching the current folder).
/// Built with AppKit because SwiftUI's List kept fighting us on hit areas and
/// row behaviors.
@MainActor
final class SidebarViewController: NSViewController, NSOutlineViewDataSource,
                                   NSOutlineViewDelegate {

    // MARK: Node model

    enum Section: String, CaseIterable {
        case favorites, pinned, workspace, smartFolders, locations, ssh, ftp
        var title: String {
            switch self {
            case .ftp:          "FTP"
            case .favorites:    L("Favorites", "즐겨찾기")
            case .pinned:       L("Pinned", "핀")
            case .workspace:    "Workspace"
            case .smartFolders: L("Smart Folders", "스마트 폴더")
            case .locations:    L("Locations", "위치")
            case .ssh:          "SSH"
            }
        }
        var defaultsKey: String { "anf.sidebar.open.\(rawValue)" }
    }

    final class Node {
        enum Kind {
            case header(Section)
            case folder(name: String, symbol: String, url: URL, removable: Bool, ejectable: Bool)
            case workspaceRow(SavedView)
            case smartFolderRow(SmartFolder)
            case sshRow(SSHHost, CustomSSHHost?)
            case ftpRow(FTPServer)
        }
        let kind: Kind
        var children: [Node] = []
        init(_ kind: Kind) { self.kind = kind }
    }

    private let workspace: WorkspaceModel
    private var roots: [Node] = []
    private var outline: NSOutlineView!
    private var locations: [SidebarItem] = []
    private var sshHosts: [SSHHost] = []
    private var didBecomeActiveObserver: NSObjectProtocol?   // removed in deinit (G-004)

    init(workspace: WorkspaceModel) {
        self.workspace = workspace
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    private var model: BrowserModel { workspace.active }
    private var trashPath: String? {
        FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first?.path
    }

    // MARK: View setup

    override func loadView() {
        let outline = SidebarOutlineView()
        outline.controller = self
        self.outline = outline
        outline.headerView = nil
        // Cells provide their own insets; automatic sidebar styling doubles them.
        outline.style = .plain
        outline.floatsGroupRows = false
        outline.rowSizeStyle = .custom
        outline.rowHeight = 26
        outline.indentationPerLevel = 0
        outline.selectionHighlightStyle = .none   // highlight drawn per-row by state
        outline.backgroundColor = .clear
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(rowClicked)
        outline.autoresizesOutlineColumn = false
        outline.intercellSpacing = NSSize(width: 0, height: 2)
        outline.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: true)
        outline.setDraggingSourceOperationMask([.copy], forLocal: false)
        // Accept folder drops onto the Favorites section — add a favorite, or
        // reorder an existing one (issues #53, #61).
        outline.registerForDraggedTypes([.fileURL])

        let col = NSTableColumn(identifier: .init("main"))
        col.resizingMask = .autoresizingMask
        outline.addTableColumn(col)
        outline.outlineTableColumn = col

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .windowBackgroundColor
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 8, left: 6, bottom: 10, right: 6)

        view = scroll
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        rebuildTree()
        observeStructure()
        observeSelection()
        Task { [weak self] in
            let locs = await Task.detached(priority: .utility) { SidebarBuilder.locations() }.value
            let hosts = await Task.detached(priority: .utility) { SSHConfig.hosts() }.value
            guard let self else { return }
            self.locations = locs
            self.sshHosts = hosts
            self.rebuildTree()
        }
        // Re-scan when anf becomes active: a permission granted while we were in
        // the background (iCloud Drive / Files & Folders) can newly expose
        // folders — pick them up without a relaunch (reported: iCloud missing
        // until restart). favorites() is recomputed inside rebuildTree().
        // Keep the token so deinit can unregister: a block-based observer is RETAINED
        // by NotificationCenter and fires on every app activation forever otherwise —
        // each closed window leaves a stale block doing a background scan (G-004).
        didBecomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { [weak self] in
                    let locs = await Task.detached(priority: .utility) { SidebarBuilder.locations() }.value
                    guard let self else { return }
                    self.locations = locs
                    self.rebuildTree()
                }
            }
        }
    }

    deinit {
        if let didBecomeActiveObserver { NotificationCenter.default.removeObserver(didBecomeActiveObserver) }
    }

    /// Observation-driven refresh: any tracked model change rebuilds the tree.
    /// Inputs that change the sidebar's STRUCTURE (rows added/removed) — these
    /// need a full rebuildTree.
    private func observeStructure() {
        withObservationTracking {
            _ = workspace.favorites.items
            _ = workspace.savedViews.views
            _ = workspace.smartFolders.folders
            _ = workspace.customSSH.hosts
            _ = workspace.ftpServers.servers
            _ = workspace.terminals.map(\.isRunning)
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.rebuildTree()
                self.observeStructure()
            }
        }
    }

    /// Inputs that only move the HIGHLIGHT (which row is "current"). Rebuilding
    /// the whole tree on every folder navigation walked all favorites/ws/ssh and
    /// reloaded the outline per arrow-key — now just repaint the visible rows.
    private func observeSelection() {
        withObservationTracking {
            _ = workspace.activeViewID
            _ = workspace.showTerminal
            _ = workspace.activeTerminalIndex
            _ = workspace.active.currentURL
            _ = workspace.activePane
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.refreshHighlights()
                self.observeSelection()
            }
        }
    }

    /// Repaint only the on-screen rows' highlight pills — no tree rebuild, no
    /// reloadData (which would collapse groups and lose scroll position).
    private func refreshHighlights() {
        syncSelection()
        let rows = outline.rows(in: outline.visibleRect)
        guard rows.length > 0 else { return }
        for row in rows.location ..< rows.location + rows.length {
            guard let node = outline.item(atRow: row) as? Node,
                  let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarRowCell
            else { continue }
            cell.setHighlighted(isHighlighted(node) || isKeyboardCursor(row: row, node: node))
        }
    }

    /// The pill normally marks WHERE YOU ARE (navigation state), and arrows
    /// onto a folder navigate — so cursor and pill coincide. On a row arrows
    /// only select (an SSH host, an FTP server, a saved view) nothing navigates,
    /// and with the native selection highlight off the cursor was invisible:
    /// Return then opened a connection to a host the user couldn't see was
    /// selected. Draw the pill there too while the sidebar has keyboard focus.
    private func isKeyboardCursor(row: Int, node: Node) -> Bool {
        guard row == outline.selectedRow, outline.window?.firstResponder === outline else { return false }
        if case .header = node.kind { return false }
        return !Self.arrowKeyActivates(node.kind)
    }

    /// The outline moved its selection by keyboard without activating a row.
    func keyboardCursorMoved() { refreshHighlights() }

    private func syncSelection() {
        let selected = outline.selectedRow
        // The keyboard cursor is parked on a row arrows don't activate (an SSH
        // host, a saved view, a header): leave it there while the sidebar has
        // focus, or the next highlight refresh would yank it back to the
        // current folder and the user could never reach Return on that row.
        if outline.window?.firstResponder === outline,
           let node = outline.item(atRow: selected) as? Node,
           !Self.arrowKeyActivates(node.kind) {
            return
        }
        let highlighted = (0..<outline.numberOfRows).filter {
            guard let node = outline.item(atRow: $0) as? Node else { return false }
            return isHighlighted(node)
        }
        let row = Self.selectionRow(current: selected, highlighted: highlighted)
        outline.selectRowIndexes(row.map { IndexSet(integer: $0) } ?? IndexSet(),
                                 byExtendingSelection: false)
    }

    /// Which row the outline selection should sit on, given the rows that
    /// represent the active location. A folder can appear twice (Favorites AND
    /// Locations): always taking the first match snapped the selection back up
    /// to Favorites every time ↓ reached the Locations copy, so keyboard
    /// traversal looped. Keep the current row when it is already a match.
    nonisolated static func selectionRow(current: Int, highlighted: [Int]) -> Int? {
        highlighted.contains(current) ? current : highlighted.first
    }

    /// Whether walking onto a row with ↑/↓ may activate it. Arrow-to-navigate
    /// is for places you can browse past for free: local folders, Recents,
    /// smart folders. Rows whose activation connects, can prompt, or swaps the
    /// pane layout (SSH hosts, FTP servers, saved views, remote-URL favorites)
    /// would do that once per row passed — those wait for Return or a click.
    nonisolated static func arrowKeyActivates(_ kind: Node.Kind) -> Bool {
        switch kind {
        case .folder(_, _, let url, _, _):
            return url.isFileURL || url.scheme == "anf"
        case .smartFolderRow:
            return true
        case .header, .workspaceRow, .sshRow, .ftpRow:
            return false
        }
    }

    /// `viaArrowKey`: the selection just moved with ↑/↓ (see arrowKeyActivates);
    /// false for Return, which activates any row like a click does.
    func activateSelectedRow(viaArrowKey: Bool = true) {
        let row = outline.selectedRow
        if viaArrowKey {
            guard let node = outline.item(atRow: row) as? Node,
                  Self.arrowKeyActivates(node.kind) else { return }
        }
        activate(row: row)
    }

    /// Whether a node is the current highlight target (matches viewFor's logic).
    private func isHighlighted(_ node: Node) -> Bool {
        switch node.kind {
        case .folder(_, _, let url, _, _):
            return workspace.activeViewID == nil
                && url.standardizedFileURL.path == model.currentURL.standardizedFileURL.path
        case .workspaceRow(let view):
            return workspace.activeViewID == view.id
        case .smartFolderRow(let folder):
            return workspace.activeViewID == nil
                && model.currentURL.absoluteString == folder.url.absoluteString
        case .sshRow(let host, _):
            return workspace.showTerminal && workspace.terminal?.sshHost == host.alias
        case .ftpRow(let server):
            return workspace.activeViewID == nil
                && model.ftpLocation?.serverURL == server.location.serverURL
        case .header:
            return false
        }
    }

    // MARK: Tree

    private func rebuildTree() {
        var roots: [Node] = []

        func header(_ s: Section, _ children: [Node]) -> Node? {
            guard !children.isEmpty else { return nil }
            let h = Node(.header(s)); h.children = children; return h
        }

        // One Finder-style editable Favorites section (#61): "Recents" leads as a
        // fixed virtual anf:// row, followed by the user's favorites — seeded with
        // the default folders on first run, then fully editable (drag to add,
        // reorder, right-click to remove). The header always shows so it stays a
        // drop target even when emptied.
        workspace.favorites.seedDefaultsIfNeeded(SidebarBuilder.defaultFavoriteURLs())
        let favNode = Node(.header(.favorites))
        favNode.children = [
            Node(.folder(name: L("Recents", "최근"), symbol: "clock",
                         url: BrowserModel.recentsURL, removable: false, ejectable: false))
        ]
        favNode.children += workspace.favorites.items.map { url in
            let d = SidebarBuilder.describeFavorite(url)
            return Node(.folder(name: d.name, symbol: d.symbol, url: url,
                                removable: true, ejectable: false))
        }
        roots.append(favNode)
        if let ws = header(.workspace, workspace.savedViews.views.map {
            Node(.workspaceRow($0))
        }) { roots.append(ws) }
        // Smart Folders always shows its header (even when empty) so the "+" to
        // create the first saved search is reachable.
        let smartHeader = Node(.header(.smartFolders))
        smartHeader.children = workspace.smartFolders.folders.map { Node(.smartFolderRow($0)) }
        roots.append(smartHeader)
        if let locs = header(.locations, locations.map {
            Node(.folder(name: $0.name, symbol: $0.symbol, url: $0.url,
                         removable: false, ejectable: $0.ejectable))
        }) { roots.append(locs) }

        var seen = Set<String>()
        var sshNodes: [Node] = sshHosts.compactMap { h in
            seen.insert(h.alias).inserted ? Node(.sshRow(h, nil)) : nil
        }
        for custom in workspace.customSSH.hosts where seen.insert(custom.target).inserted {
            sshNodes.append(Node(.sshRow(SSHHost(alias: custom.target, hostName: custom.host), custom)))
        }
        let sshHeader = Node(.header(.ssh)); sshHeader.children = sshNodes
        roots.append(sshHeader)

        // FTP always shows its header (even when empty) so the "+" that adds the
        // first server is reachable — same rule as Smart Folders.
        let ftpHeader = Node(.header(.ftp))
        ftpHeader.children = workspace.ftpServers.servers.map { Node(.ftpRow($0)) }
        roots.append(ftpHeader)

        self.roots = roots
        outline.reloadData()
        for root in roots {
            guard case .header(let s) = root.kind else { continue }
            let open = UserDefaults.standard.object(forKey: s.defaultsKey) as? Bool ?? true
            if open { outline.expandItem(root) } else { outline.collapseItem(root) }
        }
        syncSelection()
    }

    // MARK: Data source

    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Node)?.children.count ?? roots.count
    }

    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? Node)?.children[index] ?? roots[index]
    }

    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool {
        if case .header = (item as! Node).kind { return true }
        return false
    }

    func outlineView(_ o: NSOutlineView, isGroupItem item: Any) -> Bool {
        if case .header = (item as! Node).kind { return true }
        return false
    }

    func outlineViewItemDidExpand(_ n: Notification) { persistDisclosure(n, open: true) }
    func outlineViewItemDidCollapse(_ n: Notification) { persistDisclosure(n, open: false) }
    private func persistDisclosure(_ n: Notification, open: Bool) {
        guard let node = n.userInfo?["NSObject"] as? Node,
              case .header(let s) = node.kind else { return }
        UserDefaults.standard.set(open, forKey: s.defaultsKey)
    }

    // MARK: Cells

    func outlineView(_ o: NSOutlineView, viewFor c: NSTableColumn?, item: Any) -> NSView? {
        let node = item as! Node
        switch node.kind {
        case .header(let s):
            let cell = SidebarHeaderCell.make(o)
            cell.configure(title: s.title,
                           showsAdd: s == .ssh || s == .smartFolders || s == .ftp,
                           onAdd: { [weak self] in
                               switch s {
                               case .smartFolders: self?.addSmartFolder()
                               case .ftp:          self?.workspace.connectFTPPrompt()
                               default:            self?.addSSHHost()
                               }
                           })
            return cell

        case .folder(let name, let symbol, let url, _, _):
            let cell = SidebarRowCell.make(o)
            let isTrash = url.path == trashPath
            let highlighted = workspace.activeViewID == nil
                && url.standardizedFileURL.path == model.currentURL.standardizedFileURL.path
            cell.configure(text: name,
                           symbol: isTrash ? "trash" : symbol,
                           tint: .controlAccentColor,
                           highlighted: highlighted, dot: nil)
            return cell

        case .workspaceRow(let view):
            let cell = SidebarRowCell.make(o)
            let symbol = PaneLayout(rawValue: view.snapshot.layout)?.symbol ?? "macwindow"
            cell.configure(text: view.name, symbol: symbol, tint: .controlAccentColor,
                           highlighted: workspace.activeViewID == view.id, dot: nil)
            return cell

        case .smartFolderRow(let folder):
            let cell = SidebarRowCell.make(o)
            let highlighted = workspace.activeViewID == nil
                && model.currentURL.absoluteString == folder.url.absoluteString
            cell.configure(text: folder.name, symbol: "folder.badge.gearshape",
                           tint: .controlAccentColor, highlighted: highlighted, dot: nil)
            return cell

        case .sshRow(let host, _):
            let cell = SidebarRowCell.make(o)
            let session = workspace.terminals.first { $0.sshHost == host.alias }
            let selected = workspace.showTerminal && workspace.terminal?.sshHost == host.alias
            let dot: NSColor? = session == nil ? nil
                : (session!.isRunning ? .systemGreen : NSColor.secondaryLabelColor.withAlphaComponent(0.5))
            cell.configure(text: host.alias, symbol: "terminal", tint: .systemGreen,
                           highlighted: selected, dot: dot)
            cell.toolTip = "ssh \(host.subtitle)"
            return cell

        case .ftpRow(let server):
            let cell = SidebarRowCell.make(o)
            // Highlighted while this pane is browsing that server — compare the
            // login, not the folder, so it stays lit as the user navigates down.
            let highlighted = workspace.activeViewID == nil
                && model.ftpLocation?.serverURL == server.location.serverURL
            cell.configure(text: server.label,
                           symbol: server.location.isTLS ? "lock.icloud" : "network",
                           tint: .systemTeal, highlighted: highlighted, dot: nil)
            cell.toolTip = server.url.absoluteString
            return cell
        }
    }

    func outlineView(_ o: NSOutlineView, shouldSelectItem item: Any) -> Bool { true }

    func outlineView(_ o: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        if case .header = (item as! Node).kind { return 24 }
        return 26
    }

    // MARK: Clicks

    @objc private func rowClicked() {
        let row = outline.clickedRow
        activate(row: row)
        // Clicking a folder hands the keyboard to its file list (Finder does
        // the same). Rows that connect or rearrange (SSH, FTP, saved views) and
        // headers keep focus here, which is also how keyboard navigation of
        // the sidebar is entered.
        if let node = outline.item(atRow: row) as? Node, Self.clickReturnsFocus(node.kind) {
            KeyboardController.refocusContent(in: view.window)
        }
    }

    static func clickReturnsFocus(_ kind: Node.Kind) -> Bool {
        switch kind {
        case .folder, .smartFolderRow: return true
        default: return false
        }
    }

    private func activate(row: Int) {
        guard row >= 0, let node = outline.item(atRow: row) as? Node else { return }
        switch node.kind {
        case .header:
            break   // disclosure handles it
        case .folder(_, _, let url, _, _):
            if url.scheme == "anf" {
                model.navigate(to: url)        // virtual location (Recents) — no pin machinery
            } else if NSEvent.modifierFlags.contains(.option) {
                model.navigate(to: url)        // navigate just this pane
            } else {
                // In a split this navigates only the focused pane; from a single
                // pane it may restore the pin's remembered split arrangement.
                workspace.openPinned(url)
            }
        case .workspaceRow(let view):
            workspace.applyView(view)
        case .smartFolderRow(let folder):
            model.navigate(to: folder.url)
        case .sshRow(let host, let custom):
            if let custom { workspace.openSSH(custom) } else { workspace.openSSH(host.alias) }
        case .ftpRow(let server):
            workspace.openFTP(server.url)
        }
    }

    // MARK: Context menus

    func menu(forRow row: Int) -> NSMenu? {
        guard row >= 0, let node = outline.item(atRow: row) as? Node else { return nil }
        let menu = NSMenu()
        func add(_ title: String, destructive: Bool = false, _ action: @escaping () -> Void) {
            let mi = NSMenuItem(title: title, action: #selector(MenuTarget.fire), keyEquivalent: "")
            let t = MenuTarget(action); mi.target = t; mi.representedObject = t
            menu.addItem(mi)
        }

        switch node.kind {
        case .header:
            return nil

        case .folder(let name, _, let url, let removable, let ejectable):
            add(L("Open in New Tab", "새 탭으로 열기")) { [weak self] in
                self?.workspace.activePaneModel.newTab(at: url)
            }
            add(L("Open in This Pane", "이 pane에서 열기")) { [weak self] in
                self?.model.navigate(to: url)
            }
            if url.path == trashPath {
                menu.addItem(.separator())
                add(L("Empty Trash…", "휴지통 비우기…")) { [weak self] in
                    ArchiveService.emptyTrash { self?.model.reload() }
                }
            }
            if ejectable {
                menu.addItem(.separator())
                add(L("Eject ‘\(name)’", "‘\(name)’ 추출")) { [weak self] in self?.eject(url, name: name) }
            }
            if removable {
                menu.addItem(.separator())
                add(L("Remove from Sidebar", "사이드바에서 제거")) { [weak self] in
                    self?.workspace.favorites.remove(url)
                }
            }

        case .workspaceRow(let view):
            add(L("Switch to This Layout", "이 레이아웃으로 전환")) { [weak self] in
                self?.workspace.applyView(view)
            }
            add(L("Overwrite with Current Layout", "현재 레이아웃으로 덮어쓰기")) { [weak self] in
                guard let self else { return }
                self.workspace.savedViews.update(id: view.id, snapshot: self.workspace.captureSnapshot())
            }
            add(L("Rename…", "이름 변경…")) { [weak self] in
                guard let self,
                      let name = TextPrompt.run(title: L("Rename Workspace", "Workspace 이름 변경"),
                                                message: "",
                                                defaultValue: view.name,
                                                action: L("Save", "저장")) else { return }
                self.workspace.savedViews.rename(id: view.id, to: name)
            }
            menu.addItem(.separator())
            add(L("Delete", "삭제")) { [weak self] in
                self?.workspace.savedViews.remove(id: view.id)
            }

        case .smartFolderRow(let folder):
            add(L("Edit…", "편집…")) { [weak self] in self?.editSmartFolder(folder) }
            menu.addItem(.separator())
            add(L("Delete", "삭제")) { SmartFoldersStore.shared.remove(id: folder.id) }

        case .sshRow(let host, let custom):
            let target = custom?.target ?? host.alias
            add(L("Open over SFTP", "SFTP로 열기")) { [weak self] in self?.workspace.openRemote(target) }
            add(L("Connect in anf", "anf에서 연결")) { [weak self] in
                if let custom { self?.workspace.openSSH(custom) } else { self?.workspace.openSSH(host.alias) }
            }
            add(L("SFTP (Terminal)", "SFTP (터미널)")) { [weak self] in self?.workspace.openSFTP(target) }
            add(L("Mount over SFTP", "SFTP 마운트해서 열기")) { [weak self] in self?.workspace.mountSFTP(target) }
            add(L("Connect with Ghostty", "Ghostty로 연결")) { TerminalLauncher.ssh(target) }
            if custom != nil {
                menu.addItem(.separator())
                add(L("Remove from Sidebar", "사이드바에서 제거")) { [weak self] in
                    self?.workspace.customSSH.remove(target: host.alias)
                }
            }

        case .ftpRow(let server):
            add(L("Connect", "연결")) { [weak self] in self?.workspace.openFTP(server.url) }
            add(L("Open in New Tab", "새 탭으로 열기")) { [weak self] in
                guard let self else { return }
                // Open the tab where we are, then connect *into* it — starting the
                // tab at the ftp:// URL would skip openFTP's password prompt.
                self.workspace.activePaneModel.newTab()
                self.workspace.openFTP(server.url)
            }
            add(L("Edit Address…", "주소 편집…")) { [weak self] in
                self?.workspace.connectFTPPrompt(defaultValue: server.url.absoluteString)
            }
            add(L("Forget Password", "비밀번호 삭제")) {
                Keychain.delete(server.location.secretAccount)
            }
            menu.addItem(.separator())
            // Removing also drops the saved password (FTPServersStore.remove).
            add(L("Remove from Sidebar", "사이드바에서 제거")) {
                FTPServersStore.shared.remove(id: server.id)
            }
        }
        return menu
    }

    // MARK: Drag source (folders out)

    func outlineView(_ o: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        // Only real folders are draggable — never the virtual "Recents" anf:// row.
        if case .folder(_, _, let url, _, _) = (item as! Node).kind, url.isFileURL {
            return url as NSURL
        }
        return nil
    }

    // MARK: Drop target (edit the Favorites section: add / reorder, issue #61)

    /// The Favorites section header — the drop target. Its first child is the
    /// fixed "Recents" row; the editable favorites follow.
    private var favoritesHeaderNode: Node? {
        roots.first { if case .header(.favorites) = $0.kind { return true } else { return false } }
    }
    /// Fixed, non-editable rows at the top of Favorites ("Recents"), which the
    /// store indices sit past — a drop never lands above them.
    private let favoritesFixedPrefix = 1

    private func droppedFileURLs(_ info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    func outlineView(_ o: NSOutlineView, validateDrop info: NSDraggingInfo,
                     proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard let fav = favoritesHeaderNode,
              info.draggingPasteboard.canReadObject(forClasses: [NSURL.self],
                  options: [.urlReadingFileURLsOnly: true]) else { return [] }
        // Redirect any drop landing inside Favorites to a clean between-rows
        // insertion (never above the fixed Recents row) so the user sees the drop
        // line, not a row highlight. Dropping ON a row (index −1) inserts at it.
        let count = fav.children.count
        if let node = item as? Node {
            if case .header(.favorites) = node.kind {
                o.setDropItem(fav, dropChildIndex: index < 0 ? count : max(favoritesFixedPrefix, index))
            } else if let childIdx = fav.children.firstIndex(where: { $0 === node }) {
                o.setDropItem(fav, dropChildIndex: max(favoritesFixedPrefix, index < 0 ? childIdx : index))
            } else {
                return []
            }
        } else {
            return []
        }
        // Internal reorder = move; a folder dragged in from elsewhere = copy.
        return (info.draggingSource as? NSOutlineView) === outline ? .move : .copy
    }

    func outlineView(_ o: NSOutlineView, acceptDrop info: NSDraggingInfo,
                     item: Any?, childIndex index: Int) -> Bool {
        let urls = droppedFileURLs(info)
        guard !urls.isEmpty else { return false }
        // Section child index → store index, past the fixed Recents prefix.
        let at = index < 0 ? workspace.favorites.items.count
                           : max(0, index - favoritesFixedPrefix)
        return workspace.favorites.drop(urls, at: at) > 0
    }

    // MARK: Actions

    private func addSSHHost() {
        guard let custom = SSHPrompt.run() else { return }
        workspace.customSSH.add(custom)
    }

    /// Create a saved search scoped to the focused folder (or home if the pane is
    /// on a virtual/remote location), then jump into it.
    private func addSmartFolder() {
        let here = model.currentURL
        let scope = here.isFileURL ? here : FileManager.default.homeDirectoryForCurrentUser
        guard let r = SmartFolderPrompt.run(scopeName: BrowserModel.displayName(for: scope)) else { return }
        let folder = SmartFolder(name: r.name, scopePath: scope.path, rule: r.rule)
        SmartFoldersStore.shared.add(folder)
        model.navigate(to: folder.url)
    }

    private func editSmartFolder(_ folder: SmartFolder) {
        guard let r = SmartFolderPrompt.run(
            scopeName: BrowserModel.displayName(for: URL(fileURLWithPath: folder.scopePath)),
            existing: (folder.name, folder.rule)) else { return }
        SmartFoldersStore.shared.rename(id: folder.id, to: r.name)
        SmartFoldersStore.shared.update(id: folder.id, rule: r.rule)
        if model.currentURL.absoluteString == folder.url.absoluteString { model.reload() }
    }

    private func eject(_ url: URL, name: String) {
        // unmountAndEjectDevice is synchronous and can block for many seconds on a
        // slow/network volume (SMB) — run it off the main thread so the UI never
        // beachballs, then update the sidebar / report failure back on main.
        Task { [weak self] in
            let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
                do { try NSWorkspace.shared.unmountAndEjectDevice(at: url); return .success(()) }
                catch { return .failure(error) }
            }.value
            guard let self else { return }
            switch result {
            case .success:
                // Off-main like viewDidLoad's scan: enumerating mounted volumes
                // can block on a dead network mount — likely right after an eject.
                let locs = await Task.detached(priority: .utility) { SidebarBuilder.locations() }.value
                self.locations = locs
                self.rebuildTree()
            case .failure(let error):
                FileOperations.presentFailures(
                    L("Could not eject ‘\(name)’", "‘\(name)’을(를) 추출하지 못했습니다"),
                    [error.localizedDescription])
            }
        }
    }
}

/// Outline view that routes right-clicks to the controller's menus.
final class SidebarOutlineView: NSOutlineView {
    weak var controller: SidebarViewController?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 {
            // Return / Enter: the explicit way to activate rows that arrow
            // keys only select (SSH, FTP, saved views).
            controller?.activateSelectedRow(viaArrowKey: false)
            return
        }
        super.keyDown(with: event)
        if event.keyCode == 125 || event.keyCode == 126 {
            controller?.activateSelectedRow()
            controller?.keyboardCursorMoved()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        return controller?.menu(forRow: row(at: point))
    }
}
