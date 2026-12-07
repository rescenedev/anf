import SwiftUI
import AppKit
import Observation

/// The single source of truth for a window: where we are, what's there,
/// what's selected, and how it's presented. Lives on the main actor.
@MainActor
@Observable
final class BrowserModel: Identifiable {
    let id = UUID()

    // Navigation
    private(set) var currentURL: URL
    private(set) var back: [URL] = []
    private(set) var forward: [URL] = []

    // Contents
    private(set) var allItems: [FileItem] = []
    /// The local folder `allItems` was read from (nil for remote/virtual
    /// listings). `currentURL` moves the moment navigation starts; this only
    /// moves when a listing lands — the stall path needs to tell them apart.
    @ObservationIgnored private var listedURL: URL?
    private(set) var isLoading = false {
        // A load just finished — the moment a watcher event that arrived
        // during it (and was refused) can finally run.
        didSet { if oldValue, !isLoading { flushPendingRefreshSoon() } }
    }
    /// The current folder exists but isn't readable (TCC / POSIX permissions) —
    /// shown instead of a misleading "empty folder".
    private(set) var accessDenied = false
    /// The current folder no longer exists (deleted/renamed underneath the tab,
    /// on a volume that is otherwise fine). Distinct from `accessDenied`, which
    /// used to be raised for this too and told the user to go fix permissions.
    private(set) var folderMissing = false
    /// The folder's volume became unreachable mid-session (network mount blipped:
    /// NAS sleep, wifi drop, VPN reconnect). We hold the last listing and auto-retry
    /// instead of blanking + showing a misleading permission error — that flicker is
    /// what users read as "the network drive is unstable".
    private(set) var networkStalled = false

    /// When set, this tab is "locked" to a folder (issue #14): re-selecting the tab
    /// snaps it back here, so it works like a pinned quick-access tab (★). nil =
    /// free tab. Enforced by `PaneModel.activeIndex`.
    var lockedURL: URL?
    var isLocked: Bool { lockedURL != nil }
    /// Lock to the current folder, or unlock if already locked.
    func toggleLock() { lockedURL = isLocked ? nil : currentURL }

    /// Sorted + filtered listing — what the views render. Cached because for big
    /// directories (tens of thousands of entries) re-sorting on every property
    /// read (SwiftUI re-renders, selection math, etc.) is the dominant cost. We
    /// recompute only when `allItems`, `sort` or `filterText` actually change.
    private(set) var items: [FileItem] = []

    /// Bumped whenever `items` changes, so the AppKit table view knows to reload
    /// without diffing the array itself.
    private(set) var itemsVersion = 0

    // MARK: - Inline tree (list mode)
    /// True when the current folder's volume probed as non-local (SMB/NFS…).
    /// Fed by the watcher's off-main locality probe; read by Workspace.save so
    /// network tabs survive a restore while their share is still unmounted (#101).
    @ObservationIgnored private(set) var isOnNetworkVolume = false
    /// A folder this tab was RESTORED knowing to be on a network volume. While
    /// its share isn't mounted the filesystem can't confirm that (the path just
    /// doesn't exist), so the saved answer stands until the volume gives one.
    @ObservationIgnored private var networkHintPath: String?

    /// Folders the user expanded inline in list mode. Their children are spliced
    /// into `items` indented, so selection/keyboard/sort all work unchanged.
    @ObservationIgnored private var expanded: Set<URL> = []
    /// Lazily-loaded raw children per expanded folder (sorted per-level on use).
    /// A reload keeps these on screen and replaces each one when its fresh read
    /// lands — see `refreshExpandedChildren`.
    @ObservationIgnored private var childCache: [URL: [FileItem]] = [:]
    @ObservationIgnored private var childSortedCache: [URL: [FileItem]] = [:]
    /// The read currently in flight per folder, by sequence number: a completion
    /// applies only if it is still the newest read asked for, so a reload can
    /// supersede a read that began before the change it is reloading for, and a
    /// navigation (which empties this) abandons them all.
    @ObservationIgnored private var loadingChildren: [URL: Int] = [:]
    @ObservationIgnored private var childLoadSeq = 0
    /// The sorted top level (without tree splicing) — cached so expand/collapse
    /// re-flattens WITHOUT re-sorting the whole listing each time.
    @ObservationIgnored private var sortedTop: [FileItem] = []
    /// Indent depth per row URL, rebuilt on every flatten (0 = top level).
    @ObservationIgnored private(set) var rowDepth: [URL: Int] = [:]

    func isExpandable(_ item: FileItem) -> Bool { viewMode == .list && item.isBrowsableContainer && !item.isParentRef }

    /// Whether to show the synthetic ".." parent row at the top of the listing
    /// (issue #12). List mode only, real (non-virtual) folders that have a parent,
    /// and not while Arrange-by grouping is active (group rows own the index math).
    var showsParentRow: Bool {
        viewMode == .list && !isVirtual && groupKey == .none && canGoUp
    }

    /// The row the keyboard cursor sits on, INCLUDING the synthetic ".." that
    /// `selectedItems` filters out — navigation (open/openSelected) uses this so
    /// the cursor can still act on the parent row.
    var cursorRowItem: FileItem? {
        // Trust selCursor only while the live selection still sits on that row.
        // A mouse click updates `selection` (the SwiftUI list binding) but NOT
        // selCursor, so it goes stale — often parked at row 0, the synthetic
        // ".." — which made Enter navigate up instead of renaming the selected
        // file/folder (regression after the ".." row landed). Mirror the guard
        // selectionCursorIndex already uses.
        if let c = selCursor, items.indices.contains(c), selection.contains(items[c].id) {
            return items[c]
        }
        if let id = selection.first { return items.first { $0.id == id } }
        return nil
    }
    func isExpanded(_ item: FileItem) -> Bool { expanded.contains(item.url) }
    func depth(of item: FileItem) -> Int { rowDepth[item.url] ?? 0 }

    /// The expanded folder row that contains this nested row (one level up), or
    /// nil at top level — used by ← to jump to and collapse the parent.
    func parentRow(of item: FileItem) -> FileItem? {
        let d = depth(of: item)
        guard d > 0, let idx = items.firstIndex(where: { $0.id == item.id }) else { return nil }
        var i = idx - 1
        while i >= 0 { if depth(of: items[i]) == d - 1 { return items[i] }; i -= 1 }
        return nil
    }

    /// The nearest expanded folder above this row — so ← keeps closing opened
    /// folders one by one, walking upward.
    func nearestExpandedAbove(of item: FileItem) -> FileItem? {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return nil }
        var i = idx - 1
        while i >= 0 {
            let it = items[i]
            if it.isBrowsableContainer, expanded.contains(it.url) { return it }
            i -= 1
        }
        return nil
    }

    /// Select a single row and keep the keyboard cursor/anchor in sync, so the
    /// next ↑/↓ continues from here (used by ← tree navigation).
    func select(_ item: FileItem) {
        selection = [item.id]
        selCursor = items.firstIndex { $0.id == item.id }
        selAnchor = selCursor
    }

    /// Expand/collapse a folder row inline (list mode). Re-flattens from the
    /// cached sorted top level — no full re-sort, so it stays snappy.
    func toggleExpand(_ item: FileItem) {
        guard isExpandable(item) else { return }
        let collapsing = expanded.contains(item.url)
        if collapsing {
            expanded.remove(item.url)
        } else {
            expanded.insert(item.url)
            if childCache[item.url] == nil { loadChildren(item.url) }
        }
        reflattenTree()
        // ONLY a collapse re-homes the selection. This used to run on every
        // re-flatten, including the ones a reload causes while it re-reads the
        // expanded folders: a file selected two levels deep was briefly absent,
        // got "repaired" onto its parent FOLDER, and the next ⌘⌫ / Enter then
        // hit the folder. A row that is gone for any other reason (deleted by
        // another app) just drops out of `selectedItems`, as at top level.
        if collapsing { repairOrphanedSelection() }
    }

    /// → in list mode: open the selected folder if it's collapsed, otherwise step
    /// the cursor to the next row. Mashing → therefore expands every folder it
    /// lands on and walks the whole tree top-to-bottom — "open everything" on one
    /// key. Returns false (let the native view handle →) only when not applicable.
    @discardableResult
    func expandOrAdvance() -> Bool {
        guard viewMode == .list, let it = selectedItems.first,
              let idx = index(of: it.id) else { return false }
        // Collapsed folder → expand it in place. Children load asynchronously, so
        // the cursor stays put; the next → press (children present by then) dives in.
        if isExpandable(it) && !isExpanded(it) {
            toggleExpand(it)
            return true
        }
        // Expanded but children not spliced in yet → wait here so we don't skip
        // over them to a sibling on the race; the next press lands on the child.
        if isExpandable(it) && isExpanded(it) && childCache[it.url] == nil {
            return true
        }
        // Expanded folder (children present) or a leaf → advance to the next row.
        // For an expanded folder the next row IS its first child (flattenTree
        // splices children right after the parent), so this dives in.
        let next = idx + 1
        guard next < items.count else { return true }   // bottom: keep the cursor put
        select(items[next])
        return true
    }

    /// Rebuild `items` from the cached sorted top + expansions, without sorting.
    private func reflattenTree() {
        if sortedTop.isEmpty { recomputeItems(); return }
        publishItems(base: sortedTop, treeOn: treeOn)
    }

    /// Whether `items` currently carries spliced-in children. Grouping
    /// (Arrange-by) and the disclosure tree are mutually exclusive.
    private var treeOn: Bool { viewMode == .list && !expanded.isEmpty && groupKey == .none }

    /// A different folder starts collapsed, and nothing still being read for the
    /// old one may land in it.
    private func resetTree() {
        expanded.removeAll()
        childCache.removeAll()
        childSortedCache.removeAll()
        loadingChildren.removeAll()
        rowDepth.removeAll()
    }

    /// Reload support for the inline tree. Expanded folders KEEP their current
    /// children on screen while each is re-read behind them (they used to be
    /// dropped up front, so every watcher event or paste made the nested rows
    /// vanish and trickle back one folder at a time — taking any selection
    /// inside them along). Collapsed folders' caches are simply forgotten.
    private func refreshExpandedChildren() {
        childCache = childCache.filter { expanded.contains($0.key) }
        childSortedCache = childSortedCache.filter { expanded.contains($0.key) }
        for url in childCache.keys { loadChildren(url, refresh: true) }
    }

    /// If a collapse hid the selected row(s), land the selection on the nearest
    /// surviving ancestor folder so the cursor never vanishes (and ↑ doesn't jump
    /// to the bottom). Works no matter which folder up the chain was collapsed.
    private func repairOrphanedSelection() {
        guard !selection.isEmpty, selectedItems.isEmpty, let lost = selection.first else { return }
        // Match by standardized PATH (URL == is too strict — trailing slash /
        // encoding differ between a folder row and a child's parent URL).
        var u = lost.deletingLastPathComponent()
        while u.path.count > 1 {
            let target = u.standardizedFileURL.path
            if let i = items.firstIndex(where: { $0.url.standardizedFileURL.path == target }) {
                selection = [items[i].id]
                selCursor = i
                selAnchor = i
                return
            }
            u = u.deletingLastPathComponent()
        }
        selCursor = nil; selAnchor = nil   // nothing left → fresh cursor (↑/↓ from top)
    }

    /// Sorted children for a folder (cached; invalidated when sort/filter change).
    private func childSorted(_ url: URL) -> [FileItem]? {
        if let s = childSortedCache[url] { return s }
        guard let raw = childCache[url] else { return nil }
        let s = fs.filteredSorted(raw, filter: filterText, by: sort)
        childSortedCache[url] = s
        return s
    }

    func setExpanded(_ item: FileItem, _ on: Bool) {
        if on == expanded.contains(item.url) { return }
        toggleExpand(item)
    }

    /// Read `url`'s children and splice them in. `refresh` starts a new read even
    /// if one is already in flight — that one began before whatever prompted the
    /// reload, so its answer may already be out of date.
    private func loadChildren(_ url: URL, refresh: Bool = false) {
        guard refresh || loadingChildren[url] == nil else { return }
        childLoadSeq += 1
        let seq = childLoadSeq
        loadingChildren[url] = seq
        let hidden = showHidden
        Task { [weak self] in
            guard let self else { return }
            let listing = await self.fs.listFast(of: url, showHidden: hidden)
            // Superseded by a newer read of this folder, or the tree was reset.
            guard self.loadingChildren[url] == seq else { return }
            self.loadingChildren[url] = nil
            let known = self.childCache[url]
            // A read that failed (volume blipped) keeps the rows we have; with
            // nothing to keep it records "no children" so → doesn't wait forever.
            let kids = listing.complete ? listing.items : (known ?? [])
            guard kids != known else { return }   // nothing changed → no repaint
            self.childCache[url] = kids
            self.childSortedCache[url] = nil
            if self.expanded.contains(url) { self.reflattenTree() }
        }
    }

    /// Splice expanded folders' children into the sorted top level, recording
    /// each row's depth. Children are sorted per level with the same order.
    private func flattenTree(_ top: [FileItem]) -> [FileItem] {
        var out: [FileItem] = []
        out.reserveCapacity(top.count)
        var depth: [URL: Int] = [:]
        func walk(_ list: [FileItem], _ d: Int) {
            for it in list {
                depth[it.url] = d
                out.append(it)
                guard it.isBrowsableContainer, expanded.contains(it.url) else { continue }
                if let kids = childSorted(it.url) {
                    walk(kids, d + 1)
                } else {
                    loadChildren(it.url)   // self-heals: re-flattens when loaded
                }
            }
        }
        walk(top, 0)
        rowDepth = depth
        return out
    }

    // Presentation
    /// True while restoring a folder's remembered view mode, so the didSet
    /// doesn't write the restored value back as a user preference.
    @ObservationIgnored private var applyingFolderViewMode = false
    var viewMode: ViewMode = .list {
        didSet {
            guard viewMode != oldValue else { return }
            // The disclosure tree AND the ".." parent row are both list-only, so a
            // switch into or out of list mode must rebuild `items` (add/remove the
            // parent row; splice/unsplice the tree).
            if (viewMode == .list) != (oldValue == .list) || !expanded.isEmpty { recomputeItems() }
            guard !applyingFolderViewMode else { return }
            ViewModePrefs.shared.set(viewMode, for: currentURL)
        }
    }
    var sort = SortOrder() { didSet { recomputeItems() } }
    /// How the listing is grouped ("Arrange by"). App-wide and persisted; `.none`
    /// is a plain flat list. Grouping disables the expand tree.
    var groupKey: GroupKey = GroupKey(rawValue: UserDefaults.standard.string(forKey: "anf.groupKey") ?? "") ?? .none {
        didSet {
            guard groupKey != oldValue else { return }
            UserDefaults.standard.set(groupKey.rawValue, forKey: "anf.groupKey")
            recomputeItems()
        }
    }
    /// Header ranges for the current grouped `items` (empty when not grouped).
    private(set) var groupRanges: [FileGroup] = []
    /// True while an Arrange-by grouping is active (the views insert headers).
    var grouped: Bool { !groupRanges.isEmpty }
    var showHidden = false { didSet { reload() } }
    /// Icon and text sizes are app-wide preferences: every tab — including ones
    /// created later by splits, Workspace restores or relaunch — starts at the
    /// size the user last chose (⌘±) instead of snapping back to the default.
    var iconSize: Double = UserDefaults.standard.object(forKey: "anf.iconSize") as? Double ?? 84 {
        didSet { UserDefaults.standard.set(iconSize, forKey: "anf.iconSize") }
    }
    var textScale: Double = UserDefaults.standard.object(forKey: "anf.textScale") as? Double ?? 1.0 {
        didSet { UserDefaults.standard.set(textScale, forKey: "anf.textScale") }
    }
    var filterText = "" { didSet { if filterText != oldValue { recomputeItems() } } }
    var inspectorVisible = false
    var sidebarVisible = true

    // Selection — changing it marks this tab/pane as the active one.
    var selection: Set<FileItem.ID> = [] {
        didSet { selectedItemsCache = nil; selectedBytesCache = nil; onActivity?() }
    }

    /// Memoised `selectedItems`. The naive computed property filters the whole
    /// 26k-item listing on EVERY read, and it's read per keystroke and per render
    /// (inspector, path bar status, keyboard). Invalidate on selection/items change.
    @ObservationIgnored private var selectedItemsCache: [FileItem]?
    @ObservationIgnored private var selectedBytesCache: Int64?

    /// Total byte size of the selection, memoised — the path/status bar sums it on
    /// every render, which is O(selection) and adds up during rapid multi-select.
    /// Invalidated wherever `selectedItemsCache` is.
    var selectedByteCount: Int64 {
        _ = selection      // register the observable dependencies before the cache
        _ = itemsVersion
        if let c = selectedBytesCache { return c }
        let bytes = selectedItems.reduce(Int64(0)) { $0 + $1.size }
        selectedBytesCache = bytes
        return bytes
    }

    /// Live column count of the icon grid, reported by the view, so ↑/↓ can jump a
    /// whole row instead of stepping one item.
    @ObservationIgnored var gridColumns: Int = 1

    /// The scroll view currently presenting this tab's listing (list table or
    /// icon grid), reported by the view, so PgUp/PgDn/Home/End can scroll it —
    /// the views aren't reliably first responder with the global key monitor.
    @ObservationIgnored weak var contentScrollView: NSScrollView?

    /// Keyboard-selection anchor/cursor indices. Shift-extension grows the
    /// selection from the anchor to the moving cursor — a contiguous run in
    /// list/columns, a rectangle in the icon/gallery grid.
    @ObservationIgnored private var selAnchor: Int?
    @ObservationIgnored private var selCursor: Int?

    /// The moving end of a keyboard selection, if still in sync with the live
    /// selection — the grid/table scrolls to follow THIS (not the topmost item),
    /// so shift+↓ / shift+PgDn reveal the growing edge.
    var selectionCursorIndex: Int? {
        guard let c = selCursor, c < items.count, selection.contains(items[c].id) else { return nil }
        return c
    }

    /// Called whenever the user interacts here, so the owning pane can become active.
    @ObservationIgnored var onActivity: (() -> Void)?

    /// Opens anf's embedded terminal at a directory (set by the owning pane).
    @ObservationIgnored var onOpenTerminal: ((URL) -> Void)?

    private let fs = FileSystemService()
    private var loadToken = 0
    /// Bumped on every `recomputeItems` AND every `reload`; an async sort only
    /// commits if still current. The reload bump matters: navigating away while
    /// a big folder's sort is in flight used to let that sort land in the NEXT
    /// folder (its rows under the new path, and "listing committed" satisfied
    /// early so the first-row selection picked one of them).
    private var itemsToken = 0
    /// The token of the async sort still running for the current listing, if
    /// any — until it commits, the listing on screen isn't the loaded one yet.
    @ObservationIgnored private var sortingToken: Int?
    /// What the `…WhenLoaded` selection intents wait on. Bumped by every reload
    /// except a background refresh of the same folder, which must not cancel a
    /// pending "select the new folder / first row" (see `externalRefresh`).
    @ObservationIgnored private var waitEpoch = 0
    /// A watcher event arrived while a refresh had to be refused (load in
    /// flight, inline rename open). The watcher has already moved its baseline,
    /// so nothing would ever announce that change again — remember to refresh.
    @ObservationIgnored private(set) var pendingExternalRefresh = false

    /// Live folder watcher (FSEvents on local volumes, polling on network mounts)
    /// so an open tab refreshes when another app changes the folder. `watchedURL`
    /// tracks what we're watching so a same-folder reload doesn't churn it.
    @ObservationIgnored private var watcher: DirectoryWatcher?
    @ObservationIgnored private var watchedURL: URL?

    /// `knownNetwork`: the tab is being restored from a session that recorded
    /// it as living on a network volume. Carried so a save made before (or
    /// without) the share answering doesn't re-record it as a local tab, which
    /// the following launch would then drop as "folder doesn't exist" (#101).
    init(start: URL = FileManager.default.homeDirectoryForCurrentUser, knownNetwork: Bool = false) {
        self.currentURL = start
        if knownNetwork {
            isOnNetworkVolume = true
            networkHintPath = start.standardizedFileURL.path
        }
        applyFolderViewMode()
        reload()
    }

    deinit { watcher?.stop() }

    /// Restore this folder's remembered view mode — its own setting or the
    /// nearest ancestor's (subfolders follow the parent unless overridden).
    private func applyFolderViewMode() {
        guard let m = ViewModePrefs.shared.mode(for: currentURL), m != viewMode else { return }
        applyingFolderViewMode = true
        viewMode = m
        applyingFolderViewMode = false
    }

    /// Apply a tab's view mode saved in a Workspace/session snapshot WITHOUT
    /// recording it as a user preference. Plain `m.viewMode = vm` ran the didSet,
    /// which wrote it to ViewModePrefs and DELETED that folder's whole subtree of
    /// per-folder prefs — so restoring a Workspace clobbered the user's saved
    /// view-mode choices. The snapshot mode is authoritative for THIS tab only.
    func setRestoredViewMode(_ vm: ViewMode) {
        guard vm != viewMode else { return }
        applyingFolderViewMode = true
        viewMode = vm
        applyingFolderViewMode = false
    }

    // MARK: - Derived

    /// Rebuild the cached `items` from `allItems` applying the current filter and
    /// sort. The sort uses locale-aware collation which is genuinely expensive for
    /// big Korean-named directories (tens of thousands of entries), so for large
    /// listings it runs off the main thread to keep navigation/scrolling smooth.
    /// Small listings sort inline to avoid a one-frame flicker.
    private func recomputeItems() {
        itemsToken += 1
        sortingToken = nil
        // Virtual listings (Recents, smart folders) keep their supplied order —
        // recency for Recents — so they bypass the sort/cache/tree pipeline.
        if isVirtual {
            let filter = filterText
            let filtered = filter.isEmpty ? allItems
                : allItems.filter { $0.name.localizedCaseInsensitiveContains(filter) }
            sortedTop = filtered
            publishItems(base: filtered, treeOn: false)
            return
        }
        let snapshot = allItems
        let filter = filterText
        let order = sort
        let fs = self.fs
        // Key the cache by the folder these rows were READ from, not by
        // `currentURL`: mid-navigation the two differ (the path has moved, the
        // rows haven't), and a re-sort in that window filed the old folder's
        // rows under the new folder's name. nil for remote listings.
        let origin = listedURL
        let cacheURL = origin
        let hidden = showHidden
        func cache(_ computed: [FileItem]) {
            // A stall shows an EMPTY placeholder for a folder that was never
            // read — cached, it fast-painted "empty folder" after the reconnect.
            guard filter.isEmpty, !networkStalled, let url = cacheURL else { return }
            ListingCache.shared.put(url: url, hidden: hidden, sort: order,
                                    all: snapshot, sorted: computed)
        }
        // Splice expanded folders' children in (list mode only) AFTER caching the
        // flat sorted list — the cache stays the plain listing; the tree is view
        // state.
        let treeOn = self.treeOn
        childSortedCache.removeAll(keepingCapacity: true)   // sort/filter may have changed
        if snapshot.count < 2_000 {
            let sorted = fs.filteredSorted(snapshot, filter: filter, by: order)
            cache(sorted)
            sortedTop = sorted
            publishItems(base: sorted, treeOn: treeOn)
            return
        }
        let token = itemsToken
        sortingToken = token
        Task.detached(priority: .userInitiated) {
            let computed = fs.filteredSorted(snapshot, filter: filter, by: order)
            await MainActor.run { [weak self] in
                // Still the newest request AND still the same folder's rows —
                // the token is the guard; the folder check is the belt for any
                // path that might swap the listing without a recompute.
                guard let self, self.itemsToken == token else { return }
                self.sortingToken = nil
                guard self.listedURL == origin else { return }
                cache(computed)
                self.sortedTop = computed
                self.publishItems(base: computed, treeOn: treeOn)
            }
        }
    }

    /// Publish `base` as the visible `items`, applying grouping (Arrange-by) or the
    /// expand tree. Grouping reorders into buckets and fills `groupRanges`; with no
    /// grouping the flat (optionally tree-flattened) list is used and `groupRanges`
    /// clears. Keyboard navigation always sees the resulting flat `items`.
    private func publishItems(base: [FileItem], treeOn: Bool) {
        if groupKey != .none {
            let g = FileGrouping.group(base, by: groupKey)
            groupRanges = g.groups
            rowDepth = [:]
            items = g.items
        } else {
            groupRanges = []
            var flat = treeOn ? flattenTree(base) : { rowDepth = [:]; return base }()
            // Orthodox ".." parent row at the very top (issue #12). Prepended AFTER
            // sort/tree so it's always first; excluded from `selectedItems` so no
            // operation can touch it; opening it calls goUp().
            if showsParentRow { flat.insert(.parent(of: currentURL), at: 0) }
            items = flat
        }
        itemsVersion &+= 1
        selectedItemsCache = nil
        selectedBytesCache = nil
        flushPendingRefreshSoon()   // a deferred sort committing ends the "busy" window too
    }

    var selectedItems: [FileItem] {
        // ALWAYS read the observable inputs BEFORE the cache check: with
        // @Observable, a SwiftUI body only re-renders if it READ the property.
        // Returning the memo on a warm cache skipped `selection`, so whichever
        // view evaluated after another reader warmed the cache registered no
        // dependency at all and went permanently stale (the inspector stopped
        // following arrow-key selection — issue report 2026-06-13).
        let sel = selection
        _ = itemsVersion
        if let cached = selectedItemsCache { return cached }
        // The synthetic ".." row is never an operable selection — filtering it here
        // is the single chokepoint that keeps every file operation (trash, copy,
        // rename, duplicate, drag, inspector) from ever acting on the parent dir.
        let computed = sel.isEmpty ? [] : items.filter { sel.contains($0.id) && !$0.isParentRef }
        selectedItemsCache = computed
        return computed
    }

    /// The listing WITHOUT the synthetic ".." parent row — the real file entries.
    /// Use this when you mean "the files in this folder" rather than "the rows on
    /// screen" (which may include the navigation chrome). (issue #12)
    var fileItems: [FileItem] { items.contains { $0.isParentRef } ? items.filter { !$0.isParentRef } : items }

    var canGoBack: Bool { !back.isEmpty }
    var canGoForward: Bool { !forward.isEmpty }
    var canGoUp: Bool {
        if isVirtual { return false }
        return isRemote ? remotePath != "/" : currentURL.path != "/"
    }

    // MARK: - Remote (SFTP / FTP)

    /// True when the current location is browsed over the network rather than
    /// read from disk — `sftp://host/path` or `ftp(s)://host/path`.
    var isRemote: Bool { isSFTP || ftpLocation != nil }

    /// The SSH-backed remote scheme specifically (served by SFTPClient).
    var isSFTP: Bool { currentURL.scheme == "sftp" }

    /// The current location parsed as an FTP address, or nil if it isn't one.
    var ftpLocation: FTPLocation? { FTPLocation.parse(currentURL) }

    // MARK: - Virtual locations (Recents, Smart Folders)

    /// True when the current location is a synthetic `anf://…` listing (Recents,
    /// a smart folder) rather than a real directory.
    var isVirtual: Bool { currentURL.scheme == "anf" }

    /// The "Recents" virtual location — a recency-ordered list of recently opened
    /// files, populated from `RecentFiles`.
    static let recentsURL = URL(string: "anf://recents")!

    /// Human-readable label for any location, used by the tab strip and path bar.
    /// Virtual `anf://` URLs get a friendly name; real folders use the leaf name.
    static func displayName(for url: URL) -> String {
        if url.scheme == "anf" {
            switch url.host {
            case "recents": return L("Recents", "최근")
            case "smartfolder":
                let id = UUID(uuidString: url.lastPathComponent)
                return id.flatMap { SmartFoldersStore.shared.folder(id: $0)?.name }
                    ?? L("Smart Folder", "스마트 폴더")
            default:        return url.host ?? "anf"
            }
        }
        return url.path == "/" ? "Macintosh HD" : url.lastPathComponent
    }

    /// The label shown on a tab chip. A locked tab keeps its LOCKED folder name as
    /// its identity (Windows Commander style) so selecting another tab never
    /// relabels it to wherever it was last browsed; while it's actively browsed to
    /// a different working dir (before it snaps back on re-selection) it shows
    /// "!workingdir" to flag that the pin is temporarily pointing elsewhere. (#12)
    static func tabTitle(current: URL, locked: URL?) -> String {
        func nonEmpty(_ s: String) -> String { s.isEmpty ? "/" : s }
        guard let locked else { return nonEmpty(displayName(for: current)) }
        if current.standardizedFileURL.path != locked.standardizedFileURL.path {
            return "!" + nonEmpty(displayName(for: current))
        }
        return nonEmpty(displayName(for: locked))
    }

    var remoteHost: String? { currentURL.host }
    var remotePath: String { let p = currentURL.path; return p.isEmpty ? "/" : p }
    /// Set while a remote listing fails, so the view can show the reason.
    private(set) var remoteError: String?

    /// Synthetic address for a remote path; reuses the normal navigation/history.
    /// The `host` is an ~/.ssh/config alias, which can legitimately contain "/",
    /// "@", etc. (VSCode-style "homelab/nuc/-root", issue #70). Those aren't valid
    /// in a URL host, so percent-encode the alias into the host position — and
    /// since `URL.host` decodes it back, `remoteHost` keeps returning the full
    /// alias with no change needed on the read side.
    static func remoteURL(host: String, path: String) -> URL {
        var hostAllowed = CharacterSet.alphanumerics
        hostAllowed.insert(charactersIn: "-._~")   // RFC 3986 unreserved
        let h = host.addingPercentEncoding(withAllowedCharacters: hostAllowed) ?? host
        let p = path.hasPrefix("/") ? path : "/" + path
        let pe = p.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? p
        return URL(string: "sftp://\(h)\(pe)") ?? URL(string: "sftp://\(h)/")!
    }

    /// Another path on the same remote server as `base`, whatever its scheme.
    /// FTP addresses carry a user and port that the sftp-shaped builder above
    /// would drop, so they're rebuilt from the base URL instead.
    static func remoteURL(like base: URL, path: String) -> URL {
        if let ftp = FTPLocation.parse(base) { return ftp.url(path: path) }
        return remoteURL(host: base.host ?? "", path: path)
    }

    /// Open a host's home directory in this pane as a browsable remote folder.
    func openRemote(host: String) {
        remoteError = nil
        isLoading = true
        Task { @MainActor in
            let home = await SFTPClient.home(host)
            navigate(to: Self.remoteURL(host: host, path: home))
        }
    }

    /// Open an `ftp(s)://` address in this pane. Asks for the password when the
    /// address names a user and the Keychain has nothing stored for them yet;
    /// an anonymous address (no user) connects straight away.
    func openFTP(_ url: URL) {
        guard let loc = FTPLocation.parse(url) else { NSSound.beep(); return }
        if let user = loc.user, !user.isEmpty, Keychain.get(loc.secretAccount) == nil {
            let password = TextPrompt.runSecure(
                title: L("FTP Password", "FTP 비밀번호"),
                message: L("Password for ‘\(loc.label)’:", "‘\(loc.label)’의 비밀번호:"),
                placeholder: L("Password", "비밀번호"),
                action: L("Connect", "연결"))
            guard let password else { return }   // cancelled
            // Blank is legitimate (some servers accept an empty password), and
            // Keychain.set treats it as a delete — so only store a real one.
            if !password.isEmpty { Keychain.set(loc.secretAccount, password) }
        }
        remoteError = nil
        navigate(to: loc.url(path: loc.path))
    }

    /// Breadcrumb trail from root to the current directory. Built forward from
    /// Foundation's path components — walking *up* with deletingLastPathComponent
    /// can fail to reach a fixed point for some URLs and spin forever.
    var pathComponents: [URL] {
        if isVirtual { return [currentURL] }
        if isRemote {
            var urls = [Self.remoteURL(like: currentURL, path: "/")]
            var path = ""
            for part in remotePath.split(separator: "/") {
                path += "/" + part
                urls.append(Self.remoteURL(like: currentURL, path: path))
            }
            return urls
        }
        let parts = currentURL.standardizedFileURL.pathComponents
        var urls: [URL] = []
        // `isDirectory: true` on BOTH builders is deliberate: the no-flag forms stat
        // the filesystem to decide the trailing slash, which on a network path is a
        // main-thread round-trip whose result varies with latency — yielding
        // nondeterministic crumb URLs that churn the path bar's ForEach ids and drop
        // clicks (N-004). Explicit-directory URLs are stat-free and stable.
        var url = URL(fileURLWithPath: "/", isDirectory: true)
        urls.append(url)
        for part in parts where part != "/" {
            url.appendPathComponent(part, isDirectory: true)
            urls.append(url)
        }
        return urls
    }

    /// "23.4 GB available" for the current folder's volume. Computed off the main
    /// thread and stored here: the volume `resourceValues` call blocks the caller
    /// for the mount's full timeout on a stale network share, so reading it during
    /// the path-bar render (every frame) would beachball. Empty for remote folders.
    private(set) var freeSpaceLabel: String = ""

    /// Recompute `freeSpaceLabel` for `currentURL` off the main thread, then publish
    /// it back. Stale-mount-safe: the blocking `resourceValues` runs on the probe
    /// lane (NOT a cooperative-pool thread, which a dead mount would pin for its
    /// whole timeout), so it can hang without freezing the UI or starving other
    /// panes' listings. Called from `reload()`.
    private func refreshFreeSpace() {
        guard currentURL.isFileURL else { freeSpaceLabel = ""; return }
        let url = currentURL
        Task { [weak self] in
            let bytes = await BlockingIO.probe.run {
                (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                    .volumeAvailableCapacityForImportantUsage
            }
            guard let self, self.currentURL == url else { return }
            self.freeSpaceLabel = bytes.map {
                L("\(Format.bytes($0)) available", "\(Format.bytes($0)) 사용 가능")
            } ?? ""
        }
    }

    // MARK: - Navigation

    func navigate(to url: URL, recordHistory: Bool = true, returningFrom: URL? = nil) {
        onActivity?()
        // Compare by normalized path for local URLs so a trailing-slash/encoding
        // difference (e.g. a path-bar crumb vs the stored currentURL) neither wrongly
        // no-ops nor forces a redundant reload. Remote/virtual URLs compare exactly.
        let alreadyHere = url.isFileURL && currentURL.isFileURL
            ? url.standardizedFileURL.path == currentURL.standardizedFileURL.path
            : url == currentURL
        guard !alreadyHere else { return }
        if recordHistory {
            back.append(currentURL)
            forward.removeAll()
        }
        currentURL = url
        resetTree()                        // fresh folder = collapsed
        if url.isFileURL {                 // local-only bookkeeping
            RecentFolders.shared.record(url)
            FileIndex.shared.build(for: url)   // pre-index for instant ⌘K filename search
            VisualIndex.shared.build(for: url) // background image classification (resumable)
        }
        applyFolderViewMode()
        reload()
        // Going up to an ancestor → land on the child we came from. Otherwise land
        // with the first row selected so keyboard navigation continues immediately.
        // revealFile and friends overwrite this with their own selection afterwards
        // (this only fills an EMPTY selection).
        if let returningFrom {
            selectReturning(to: url, from: returningFrom)
        } else {
            selectFirstWhenLoaded()
        }
    }

    func open(_ item: FileItem) {
        if item.isParentRef { goUp(); return }
        if isRemote {
            if item.isDirectory {
                navigate(to: item.url)
            } else {
                openRemoteFile(item)
            }
            return
        }
        if item.isBrowsableContainer {
            navigate(to: item.url)
        } else {
            RecentFiles.shared.record(item.url)   // backs the Recents location
            FileOperations.open(item)
        }
    }

    /// Download a remote file to a temp dir, then open it with the default app.
    private func openRemoteFile(_ item: FileItem) {
        Task { @MainActor in
            do {
                let local: URL
                if let ftp = FTPLocation.parse(item.url) {
                    local = try await FTPClient.download(ftp)
                } else if let host = remoteHost {
                    local = try await SFTPClient.download(host: host, remotePath: item.url.path)
                } else {
                    return
                }
                NSWorkspace.shared.open(local)
            } catch {
                // FTP's LIST can't say what a symlink points at, so links to
                // directories arrive looking like files (ftp.gnu.org's /gnu/git →
                // gnuit is one). A link that refuses to download is almost always
                // one of those — browse into it instead of reporting a failure.
                if item.isSymlink, FTPLocation.parse(item.url) != nil {
                    navigate(to: item.url)
                    return
                }
                RemoteMount.presentError(error.localizedDescription)
            }
        }
    }

    func goBack() {
        guard let prev = back.popLast() else { return }
        let left = currentURL          // the folder we're leaving
        forward.append(currentURL)
        currentURL = prev
        resetTree()
        applyFolderViewMode()
        reload()
        // Returning to an ancestor: land on the child we'd descended into, not the
        // top of the list, so the eye stays where it was.
        selectReturning(to: prev, from: left)
    }

    func goForward() {
        guard let next = forward.popLast() else { return }
        back.append(currentURL)
        currentURL = next
        resetTree()
        applyFolderViewMode()
        reload()
        selectFirstWhenLoaded()
    }

    func goUp() {
        guard canGoUp else { return }
        let left = currentURL
        if isRemote {
            let parent = (remotePath as NSString).deletingLastPathComponent
            navigate(to: Self.remoteURL(like: currentURL, path: parent.isEmpty ? "/" : parent),
                     returningFrom: left)
            return
        }
        navigate(to: currentURL.deletingLastPathComponent(), returningFrom: left)
    }

    /// The direct child of `parent` that lies on the path down to `descendant`,
    /// or nil if `descendant` isn't actually under `parent`.
    private func childOnPath(from parent: URL, toward descendant: URL) -> URL? {
        let p = parent.standardizedFileURL.pathComponents
        let d = descendant.standardizedFileURL.pathComponents
        guard d.count > p.count, Array(d.prefix(p.count)) == p else { return nil }
        return parent.appendingPathComponent(d[p.count])
    }

    /// After returning to `parent`, select the child we came from (`left`); falls
    /// back to the first row if that child isn't in the listing.
    private func selectReturning(to parent: URL, from left: URL) {
        if let child = childOnPath(from: parent, toward: left) {
            selectChildWhenLoaded(child)
        } else {
            selectFirstWhenLoaded()
        }
    }

    /// Wait for the listing owned by `token` to commit (itemsVersion bump).
    /// Returns false when superseded by a newer load or the cap expires.
    /// This used to be a fixed 20×50ms poll inlined at every call site — on a
    /// slow NFS folder (e.g. backing out of a huge listing whose abandoned read
    /// still clogs the connection) the fresh listing can take well over 1s, and
    /// the give-up left the user with NO selection: keyboard flow stranded
    /// until a click. Wait as long as the load is still CURRENT instead; a
    /// newer navigation cancels via the token.
    /// The token is `waitEpoch`, not `loadToken`: a background refresh of the
    /// SAME folder (a watcher event) re-reads the listing but leaves the intent
    /// — "select the folder I just created" — as valid as it was.
    private func listingCommitted(after versionBefore: Int, token: Int) async -> Bool {
        for _ in 0..<1200 {   // 60s cap — a truly stalled mount is handled by the stall machinery
            guard token == waitEpoch else { return false }
            if itemsVersion != versionBefore { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    /// After an async load lands, put the selection on the first row so keyboard
    /// navigation continues immediately (going up otherwise left nothing focused).
    private func selectFirstWhenLoaded() {
        let token = waitEpoch
        // Wait for the NEW listing to commit (version bump), not merely for items
        // to be non-empty — the previous folder's items are still in place while
        // the load runs, and selecting one of those ids left an invisible
        // "1 selected" pointing at a row that no longer exists.
        let versionBefore = itemsVersion
        Task { @MainActor in
            guard await listingCommitted(after: versionBefore, token: token) else { return }
            // Land on the first REAL item, never the synthetic ".." row.
            if selection.isEmpty, let first = items.first(where: { !$0.isParentRef }) {
                selection = [first.id]
            }
        }
    }

    /// (Re)attach the live folder watcher for `currentURL`. No-op if we're already
    /// watching this folder; stops the watcher for virtual/remote/non-file URLs.
    /// The local-vs-network probe AND the watcher's start both run OFF the main
    /// thread: the probe can block on a stalled mount, and a polling watcher
    /// (chosen precisely for network volumes) takes a full listing as its
    /// baseline before `start` returns — seconds on a 26k-entry SMB folder.
    /// The started watcher is then handed to the main actor.
    private func startWatchingIfNeeded() {
        // Headless (unit tests / self-tests): don't spin up FSEvents/polling for
        // every transient model — tests drive externalRefresh() and the watcher
        // classes directly. Only the real running app watches folders live.
        guard NSApplication.shared.isRunning else { return }
        let url = currentURL
        guard url.isFileURL, !isVirtual, !isRemote else {
            watcher?.stop(); watcher = nil; watchedURL = nil
            isOnNetworkVolume = false   // not a folder on any mounted volume
            return
        }
        guard url != watchedURL else { return }   // already watching this folder
        watchedURL = url
        watcher?.stop(); watcher = nil
        let onChange: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.externalRefresh() }
        }
        Task { [weak self] in
            let (locality, started) = await BlockingIO.probe.run { () -> (VolumeLocality, DirectoryWatcher) in
                let locality = DirectoryWatcherFactory.locality(of: url)
                let w = DirectoryWatcherFactory.make(locality)
                w.start(url, onChange: onChange)
                return (locality, w)
            }
            // Navigated away mid-probe (or the tab closed): the watcher we just
            // started belongs to nobody — stop it or its stream fires forever.
            guard let self, self.currentURL == url else { started.stop(); return }
            // Cached for persistence: save() must know "is this tab on a
            // network volume" without a volume call (which blocks on a
            // stalled mount). The watcher probe already paid for the answer.
            self.isOnNetworkVolume = Self.resolveNetwork(locality, hinted: self.isNetworkHinted(url))
            if locality == .local || locality == .network { self.networkHintPath = nil }
            // Two probes for the same folder can be in flight (navigate away
            // and back before the first resolves); replacing the reference
            // without stop() would leak the earlier FSEvents stream, which
            // keeps firing refreshes forever.
            self.watcher?.stop()
            self.watcher = started
        }
    }

    /// Whether `url` is the folder this tab was restored knowing to be network.
    private func isNetworkHinted(_ url: URL) -> Bool {
        networkHintPath != nil && networkHintPath == url.standardizedFileURL.path
    }

    /// Is this folder on a network volume? Only a volume that actually ANSWERED
    /// may say so either way. A path that is missing or silent tells us nothing
    /// about what used to be mounted there, so it keeps whatever was known —
    /// an unknown must never downgrade a network tab to local (that is what got
    /// not-yet-mounted shares persisted as local and then dropped, #101).
    /// Pure so it's unit-testable without a real mount.
    nonisolated static func resolveNetwork(_ locality: VolumeLocality, hinted: Bool) -> Bool {
        switch locality {
        case .network: return true
        case .local: return false
        case .missing, .unknown: return hinted
        }
    }

    /// A folder change made by ANOTHER app (or the watcher's poll) landed — re-read
    /// the listing WITHOUT touching the selection, so the current folder neither
    /// flickers nor steals pane focus (selection.didSet fires onActivity). Vanished
    /// items drop out of `selectedItems` on their own. DEFERS while an inline
    /// rename is open or a load/sort/stall is in flight (#47): the watcher has
    /// already consumed the event (its baseline moved before it called us), so
    /// simply returning lost the change until the folder happened to change
    /// again. It runs as soon as the blocking condition clears.
    func externalRefresh() {
        guard Self.canRefreshNow(editing: editingItemID != nil, loading: isLoading,
                                 sorting: sortingToken != nil, stalled: networkStalled) else {
            pendingExternalRefresh = true
            return
        }
        // keepWaiters: this re-reads the same folder behind the user's back; a
        // "select X once it's listed" still waiting is exactly as valid after.
        reload(preserveSelection: true, keepWaiters: true)
    }

    /// Pure gate for `externalRefresh` — any of these means "not now, later".
    nonisolated static func canRefreshNow(editing: Bool, loading: Bool, sorting: Bool, stalled: Bool) -> Bool {
        !editing && !loading && !sorting && !stalled
    }

    /// Something that was blocking a refresh may have just cleared. Deferred to
    /// the next main-actor turn: the callers are mid-way through committing a
    /// listing (or ending a rename that is about to reload anyway), and
    /// starting a reload from inside that would interleave with it.
    private func flushPendingRefreshSoon() {
        guard pendingExternalRefresh else { return }
        Task { @MainActor [weak self] in
            guard let self, self.pendingExternalRefresh else { return }
            self.externalRefresh()   // re-checks the gate; `reload` clears the flag
        }
    }

    /// After a delete commits, land the selection on the row now occupying the
    /// deleted row's slot (clamped to the end) — i.e. the nearest survivor, which
    /// is what Finder selects after ⌘⌫. Only fills an EMPTY selection, so undo /
    /// explicit reselection is never fought.
    private func selectNeighborWhenLoaded(near index: Int) {
        let token = waitEpoch
        let versionBefore = itemsVersion
        Task { @MainActor in
            guard await listingCommitted(after: versionBefore, token: token) else { return }
            let visible = items.filter { !$0.isParentRef }
            if selection.isEmpty, !visible.isEmpty {
                selection = [visible[min(index, visible.count - 1)].id]
            }
        }
    }

    /// After the new listing commits, select the item matching `child` (and scroll
    /// to it). Falls back to the first row if it isn't present.
    private func selectChildWhenLoaded(_ child: URL) {
        let token = waitEpoch
        let versionBefore = itemsVersion
        let wanted = child.standardizedFileURL.path
        Task { @MainActor in
            guard await listingCommitted(after: versionBefore, token: token) else { return }
            if let match = items.first(where: { $0.url.standardizedFileURL.path == wanted }) {
                selection = [match.id]
            } else if selection.isEmpty, let first = items.first {
                selection = [first.id]
            }
        }
    }

    // MARK: - Loading

    /// `preserveSelection: true` is for an external-change refresh (live folder
    /// watcher): it must NOT clear the selection, because `selection.didSet` fires
    /// `onActivity` — which makes the pane active and steals focus — and the
    /// clear→re-select cycle visibly flickers. With it preserved, vanished items
    /// just drop out of `selectedItems` (publishItems recomputes it) and nothing
    /// touches `selection`, so no flicker and no focus theft (#47).
    /// The "reconnecting to network drive" stall is only for a NETWORK volume that
    /// blipped. A LOCAL path that won't list (a deleted folder, ~/.Trash, or a
    /// permission-restricted folder) is NOT a network stall — it gets the normal
    /// empty/access-denied handling. Pure so it's unit-testable without a real mount.
    static func shouldNetworkStall(reachable: Bool, isLocal: Bool) -> Bool {
        !reachable && !isLocal
    }

    /// A stall holds the on-screen listing only when that listing IS the stalled
    /// folder's (a mount that blipped while you were in it). After navigating
    /// into a stalled volume the rows still belong to the previous folder.
    static func stallKeepsListing(listed: URL?, current: URL) -> Bool {
        listed?.standardizedFileURL.path == current.standardizedFileURL.path
    }

    /// `keepWaiters: true` is for a background refresh of the folder already on
    /// screen: pending `…WhenLoaded` selection intents stay armed (see `waitEpoch`).
    func reload(preserveSelection: Bool = false, keepWaiters: Bool = false) {
        loadToken += 1
        if !keepWaiters { waitEpoch += 1 }
        // A sort still running was for the listing this load replaces. Without
        // this, a big folder's sort outlived a navigation and committed its rows
        // into the next folder.
        itemsToken += 1
        sortingToken = nil
        pendingExternalRefresh = false   // this read is at least as new as the event
        let token = loadToken
        let url = currentURL
        let hidden = showHidden
        isLoading = true
        FileTags.clearColorCache()   // tags may have changed since last listing
        refreshExpandedChildren()    // re-read expanded folders behind their current rows
        let priorSelection = selection   // restored if this turns out to be a stall
        if !preserveSelection { selection.removeAll() }
        refreshFreeSpace()
        startWatchingIfNeeded()
        // Both flags describe a LOCAL folder; left set, a remote/virtual listing
        // that happens to be empty inherited the previous folder's verdict.
        if isVirtual || isRemote { accessDenied = false; folderMissing = false }
        if isVirtual { reloadVirtual(token: token); return }
        if isRemote { reloadRemote(token: token); return }
        // Paint the last known listing instantly (no read, no sort) — the fresh
        // bulk read below lands ~100ms later and diff-replaces any change.
        // The cache holds the flat sorted listing; only fast-paint it when not
        // grouped, otherwise an ungrouped flash precedes the regroup.
        if filterText.isEmpty, groupKey == .none,
           let hit = ListingCache.shared.get(url: url, hidden: hidden, sort: sort) {
            allItems = hit.all
            listedURL = url
            sortedTop = hit.sorted
            // Route through publishItems (not a raw `items =`) so the synthetic
            // ".." row is prepended on the cache fast-paint too — otherwise it
            // vanished as soon as a folder's listing was cached (issue #12).
            // `treeOn`, not a flat paint: on a same-folder reload the expanded
            // children are still cached, and painting without them collapsed
            // the tree for a frame on every refresh. (A navigation has already
            // reset the tree, so this is false there.)
            publishItems(base: hit.sorted, treeOn: treeOn)
        }
        let hinted = isNetworkHinted(url)
        Task {
            // Single bulk pass: name + type + size + dates for every entry in a
            // few syscalls, no per-item stat. `listFast` already carries the
            // metadata the columns need, so there is no slow second pass. A read
            // that failed or broke part-way comes back EMPTY (never truncated)
            // and takes the probe branch below like any other unlistable folder.
            let loaded = await fs.listFast(of: url, showHidden: hidden).items
            guard token == loadToken else { return }
            // An empty result is ambiguous: genuinely empty, permission-denied, or
            // the volume just went away (network blip). Probe OFF-MAIN — both
            // `fileExists` and `isReadableFile` block on a stale mount and would
            // beachball if run here — to tell them apart.
            if loaded.isEmpty {
                // `canListDirectory` (opendir), not `isDirectory` (stat): a dropped
                // mount's ROOT still stats from cache, so stat would miss a stall at
                // the share root — opendir actually contacts the server.
                // The locality probe ALSO blocks on a stalled mount (statfs), so
                // it must run in this same off-main probe — not on the main
                // actor — or it would beachball on exactly the network stall
                // this branch exists to detect. And on the probe lane rather
                // than a cooperative-pool thread, which a dead mount would pin.
                let probe = await BlockingIO.probe.run { () -> (reachable: Bool, exists: Bool, readable: Bool, locality: VolumeLocality) in
                    (PathProbe.canListDirectory(url.path),
                     FileManager.default.fileExists(atPath: url.path),
                     FileManager.default.isReadableFile(atPath: url.path),
                     DirectoryWatcherFactory.locality(of: url))
                }
                guard token == loadToken else { return }
                // A path that is gone/silent says nothing about its volume, so
                // it only counts as network if we already knew it was.
                let isLocal = !Self.resolveNetwork(probe.locality, hinted: hinted)
                // The "reconnecting to network drive" stall only makes sense for a
                // NETWORK volume that blipped. A LOCAL path that won't list (e.g.
                // ~/.Trash, or a permission-restricted folder) is not a network stall —
                // falsely showing that card on the Trash was reported. So gate the
                // stall on a non-local volume; a local failure falls through to the
                // normal empty/access-denied handling below.
                // The probe's answer, NOT a fresh locality call: that blocks ~30s
                // on the very stalled mount this branch detects — recomputing it
                // here would beachball the main thread at exactly the moment the
                // probe was made to avoid.
                if Self.shouldNetworkStall(reachable: probe.reachable, isLocal: isLocal) {
                    // Volume unreachable → hold the last listing + selection, flag the
                    // stall, and retry until it comes back. Don't wipe `allItems`.
                    networkStalled = true
                    if Self.stallKeepsListing(listed: listedURL, current: url) {
                        if !preserveSelection { selection = priorSelection }
                    } else {
                        // Navigated INTO a stalled volume: what's on screen is the
                        // PREVIOUS folder. Holding it (and its selection) under the
                        // new path let ⌘⌫ / a drag act on files of a folder the path
                        // bar no longer names — show the card over an empty listing.
                        allItems = []
                        listedURL = url
                        selection.removeAll()
                        recomputeItems()
                    }
                    selectedItemsCache = nil
                    isLoading = false
                    scheduleStallRetry(token: token)
                    return
                }
                networkStalled = false
                allItems = loaded
                listedURL = url
                // "No permission" only for a folder that is actually THERE. One
                // that was deleted/renamed under the tab is missing, not locked.
                accessDenied = probe.exists && !probe.readable
                folderMissing = !probe.exists
                recomputeItems()
                isLoading = false
                return
            }
            networkStalled = false
            allItems = loaded
            listedURL = url
            accessDenied = false
            folderMissing = false
            recomputeItems()
            isLoading = false
        }
    }

    /// While a network mount is stalled, poll cheaply for the volume to come back,
    /// then do a full reload — instead of re-running the ~30s-blocking directory
    /// read every cycle. Backs off 1.5s → 3 → 6 → … → 30s. A new `loadToken`
    /// (user navigated) cancels the chain.
    private func scheduleStallRetry(token: Int, attempt: Int = 0) {
        let secs = min(1.5 * pow(2, Double(attempt)), 30)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
            guard token == loadToken, networkStalled else { return }
            let url = currentURL
            // Cheap reachability poll off-main; only pay for a full reload once the
            // volume answers again.
            let back = await BlockingIO.probe.run {
                PathProbe.canListDirectory(url.path)
            }
            guard token == loadToken, networkStalled else { return }
            if back { reload() }
            else { scheduleStallRetry(token: token, attempt: min(attempt + 1, 5)) }
        }
    }

    /// Load the current remote directory (SFTP or FTP) and map it onto FileItems.
    private func reloadRemote(token: Int) {
        let base = currentURL
        let path = remotePath
        let hidden = showHidden
        Task { @MainActor in
            do {
                let entries: [RemoteEntry]
                if let ftp = FTPLocation.parse(base) {
                    entries = try await FTPClient.list(ftp)
                } else if let host = base.host {
                    entries = try await SFTPClient.list(host: host, path: path)
                } else {
                    return
                }
                guard token == loadToken else { return }
                listedURL = nil
                allItems = entries
                    .filter { hidden || (!$0.name.hasPrefix(".") && !WindowsSystemFiles.isHidden($0.name)) }
                    .map { e in
                        FileItem.remote(
                            url: Self.remoteURL(like: base, path: joinRemote(path, e.name)),
                            name: e.name, isDir: e.isDir, isSymlink: e.isSymlink,
                            size: e.size, modified: e.modified)
                    }
                remoteError = nil
                recomputeItems()
                isLoading = false
            } catch {
                guard token == loadToken else { return }
                allItems = []; listedURL = nil; recomputeItems()
                remoteError = error.localizedDescription
                isLoading = false
            }
        }
    }

    private func joinRemote(_ base: String, _ name: String) -> String {
        base == "/" ? "/" + name : base + "/" + name
    }

    /// Populate a virtual `anf://…` listing. Recents resolves the recency-ordered
    /// file list (dropping any that no longer exist) into FileItems; the order is
    /// preserved (recomputeItems skips sorting for virtual locations).
    private func reloadVirtual(token: Int) {
        let host = currentURL.host
        Task { @MainActor in
            let built: [FileItem]
            switch host {
            case "recents":
                let urls = RecentFiles.shared.items
                // Recent files can live on a share that has since gone away —
                // these stats block like any other, so off the cooperative pool.
                built = await BlockingIO.listing.run {
                    let fm = FileManager.default
                    return urls.compactMap { fm.fileExists(atPath: $0.path) ? FileItem(url: $0) : nil }
                }
            case "smartfolder":
                let folder = UUID(uuidString: currentURL.lastPathComponent)
                    .flatMap { SmartFoldersStore.shared.folder(id: $0) }
                if let folder {
                    built = await Task.detached(priority: .userInitiated) {
                        SmartFolderQuery.evaluate(folder).compactMap { FileItem(url: $0) }
                    }.value
                } else {
                    built = []
                }
            default:
                built = []
            }
            guard token == loadToken else { return }
            allItems = built
            listedURL = nil
            recomputeItems()
            isLoading = false
        }
    }


    // MARK: - iCloud

    /// Kick off the iCloud download for a placeholder and refresh that one item
    /// in place once the content lands — size and preview update, selection and
    /// scroll position survive (no full reload).
    func downloadFromCloud(_ item: FileItem) {
        guard item.isCloudPlaceholder else { return }
        try? FileManager.default.startDownloadingUbiquitousItem(at: item.url)
        let url = item.url
        let token = loadToken
        Task { @MainActor in
            for _ in 0..<240 {   // poll ~2 min max, every 0.5s
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard token == loadToken else { return }   // navigated away
                let fresh = URL(fileURLWithPath: url.path)   // bypass cached values
                let status = (try? fresh.resourceValues(
                    forKeys: [.ubiquitousItemDownloadingStatusKey]))?
                    .ubiquitousItemDownloadingStatus
                if status == .current || status == .downloaded { break }
            }
            guard token == loadToken else { return }
            refreshItem(at: url)
        }
    }

    /// Re-stat a single entry and swap it into the listing (immutably).
    private func refreshItem(at url: URL) {
        guard let fresh = FileItem(url: URL(fileURLWithPath: url.path)) else { return }
        guard let idx = allItems.firstIndex(where: { $0.url == url }) else { return }
        allItems[idx] = fresh
        recomputeItems()
    }

    // MARK: - Actions

    func trashSelection() {
        let targets = selectedItems
        guard !targets.isEmpty else { return }
        let folder = currentURL
        // Where the selection sat in listing order — after the delete lands, the
        // nearest surviving row inherits the selection (Finder behavior). Without
        // this ⌘⌫ left NOTHING selected, stranding the keyboard until a click.
        let anchor = items.filter { !$0.isParentRef }
            .firstIndex { selection.contains($0.id) } ?? 0
        // In a Vault, snapshot the current state BEFORE deleting so the files are
        // recoverable from the timeline even after the Trash is emptied — that's the
        // whole Vault promise (V-002). Snapshot off-main (git), then trash.
        // isVault calls FileManager.fileExists twice — blocking on a stall-mounted
        // network folder this can take ~30s on the main thread (BM-001). Run it
        // off-main alongside the snapshot Task.
        let label = L("Before deleting \(targets.count) item(s)", "\(targets.count)개 삭제 전 자동 저장")
        Task { @MainActor in
            let isVault = await Task.detached(priority: .userInitiated) {
                VaultService.isVault(folder)
            }.value
            guard isVault else {
                // Off-main bulk path: looping trashItem here beachballed for
                // minutes on big network-share selections (each item is a
                // blocking round-trip; a no-Trash volume then loops removeItem
                // on top). The HUD/cancel come with it.
                FileTransfer.shared.trashItems(targets) { [weak self] in
                    guard let self else { return }
                    self.reload()
                    self.selectNeighborWhenLoaded(near: anchor)
                    self.broadcast(dirs: [folder.standardizedFileURL.path])
                }
                return
            }
            let snapped = await Task.detached(priority: .userInitiated) {
                VaultService.snapshot(at: folder, label: label)
            }.value
            // If the snapshot didn't take AND the tree still has uncommitted changes,
            // the files being deleted may have no recovery point — abort rather than
            // risk an unrecoverable delete (V-002-A, mirrors V-001-A).
            if !snapped {
                let dirty = await Task.detached(priority: .userInitiated) {
                    VaultService.hasUncommittedChanges(at: folder)
                }.value
                if dirty {
                    FileOperations.presentFailures(
                        L("Couldn’t protect before deleting", "삭제 전에 보호하지 못했어요"),
                        [L("The vault couldn’t snapshot the current state, so the delete was cancelled to avoid unrecoverable loss.",
                           "현재 상태를 스냅샷하지 못해, 복구 불가능한 손실을 막기 위해 삭제를 취소했어요.")])
                    return
                }
            }
            // A snapshot does not hold everything: a nested git repo is stored as
            // a bare commit id and ignored files not at all. Deleting those is
            // still allowed (they go to the Trash) — but not silently under the
            // "protected by the vault" promise.
            let urls = targets.map(\.url)
            let unprotected = await Task.detached(priority: .userInitiated) {
                VaultService.unprotectedPaths(among: urls, at: folder)
            }.value
            guard Self.confirmUnprotectedDelete(unprotected) else { return }
            FileTransfer.shared.trashItems(targets) { [weak self] in
                guard let self else { return }
                self.reload()
                self.selectNeighborWhenLoaded(near: anchor)
                self.broadcast(dirs: [folder.standardizedFileURL.path])
            }
        }
    }

    /// Ask before trashing vault items the snapshot couldn't capture. `nil` =
    /// git couldn't say, which is asked about too. Headless runs can't show a
    /// modal and proceed (the items still land in the Trash).
    private static func confirmUnprotectedDelete(_ unprotected: [String]?) -> Bool {
        if let unprotected, unprotected.isEmpty { return true }
        guard NSApplication.shared.isRunning else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Some items aren’t in the vault snapshot", "일부 항목은 볼트 스냅샷에 들어 있지 않습니다")
        let list = unprotected.map { paths in
            paths.prefix(5).joined(separator: "\n")
                + (paths.count > 5 ? L("\nand \(paths.count - 5) more", "\n외 \(paths.count - 5)건") : "")
        } ?? L("The vault couldn’t check what the snapshot covers.", "스냅샷이 무엇을 담았는지 볼트가 확인하지 못했습니다.")
        alert.informativeText = list + "\n\n" + L(
            "They will move to the Trash, but can’t be restored from the vault timeline once the Trash is emptied.",
            "휴지통으로 이동하지만, 휴지통을 비운 뒤에는 볼트 타임라인에서 복원할 수 없습니다.")
        alert.addButton(withTitle: L("Move to Trash", "휴지통으로 이동"))
        alert.addButton(withTitle: L("Cancel", "취소"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    func duplicateSelection() {
        let folder = currentURL
        // Off-main: ⌘D on a big folder (or anything on a network share) ran
        // copyItem on the main actor — a beachball with no cancel.
        FileOperations.duplicateInBackground(selectedItems) { [weak self] copies in
            guard let self else { return }
            self.broadcast(dirs: [folder.standardizedFileURL.path])
            // The user may have navigated away while a long copy ran — don't
            // yank this tab's listing/selection around for another folder.
            guard self.currentURL == folder else { return }
            self.reload()
            // Select the new copies so they're ready to move/copy to the other pane
            // without reaching for the mouse (issue #31).
            self.selectWhenLoaded(copies)
        }
    }

    func makeNewFolder() {
        if let url = FileOperations.newFolder(in: currentURL) {
            // A live filter would hide "untitled folder" — the selection/rename
            // below could then never land and the user got a folder they could
            // neither see nor name (#42 P1). Creating something new is a clear
            // signal the user is done narrowing; drop the filter first.
            if !filterText.isEmpty { filterText = "" }
            reload()
            broadcast(dirs: [currentURL.standardizedFileURL.path])
            // Select the new folder once the reload lands AND begin renaming it,
            // Finder-style, so the user can type the name immediately (issue #31).
            selectWhenLoaded([url], renameFirst: true)
        }
    }

    /// After the next listing commit, select `urls` (matched by standardized path,
    /// since FastDirRead may return a different URL form than the create call —
    /// BM-002) and, when `renameFirst`, begin inline-renaming the first one. This
    /// lands a freshly created folder / duplicate focused and actionable (issue
    /// #31) without a fragile fixed delay.
    private func selectWhenLoaded(_ urls: [URL], renameFirst: Bool = false) {
        guard !urls.isEmpty else { return }
        let token = waitEpoch
        var versionBefore = itemsVersion
        let targets = Set(urls.map { $0.standardizedFileURL.path })
        Task { @MainActor in
            // Wait for listing commits (not a fixed 1.25s — the #99 give-up
            // class: a slow NFS reload outlived the poll and the fresh folder
            // never got selected/renamed). Each commit gets one match attempt;
            // a miss waits for the next commit while this load stays current.
            for _ in 0..<8 {
                guard await listingCommitted(after: versionBefore, token: token) else { return }
                versionBefore = itemsVersion
                let hits = items.filter { targets.contains($0.url.standardizedFileURL.path) }
                if let first = hits.first {
                    selection = Set(hits.map { $0.id })
                    selCursor = items.firstIndex { $0.id == first.id }
                    selAnchor = selCursor
                    if renameFirst { editingItemID = first.id }
                    return
                }
            }
        }
    }

    /// Finder-style Get Info (⌘⌥I) for each selected item (or the current folder
    /// if nothing is selected).
    func showGetInfo() {
        let targets = selectedItems.isEmpty
            ? (FileItem(url: currentURL).map { [$0] } ?? [])
            : selectedItems
        for item in targets.prefix(8) {
            // preserveSelection: a tag/rename tweak in Get Info re-reads the SAME
            // folder — clearing the selection here made it vanish under the user.
            GetInfoPanel.show(for: item) { [weak self] in self?.reload(preserveSelection: true) }
        }
    }

    /// Toggle a colour tag on every selected item, then refresh so the swatch
    /// updates in the list. The tag write is a synchronous DesktopServices XPC
    /// call, so do it OFF the main thread (it beachballed a large selection), with
    /// ONE batched `mdimport` instead of one process per file; reload on the main
    /// actor once the writes land.
    func toggleTag(_ tag: String) {
        let urls = selectedItems.map(\.url)
        guard !urls.isEmpty else { return }
        Task { @MainActor [weak self] in
            await Task.detached(priority: .userInitiated) {
                for url in urls { FileTags.toggle(tag, on: url, reindex: false) }
                FileTags.reindex(urls)   // one batched mdimport for the whole selection
            }.value
            // preserveSelection: the files just tagged stay selected — the reload
            // only repaints the colour swatches.
            self?.reload(preserveSelection: true)
        }
    }

    // MARK: - Vault

    /// Protect a folder with a time-travel Vault (defaults to the open folder).
    func enableVault(_ target: URL? = nil) {
        let url = target ?? currentURL
        VaultWatcher.shared.enable(url) { [weak self] ok in
            if ok { self?.reload() }
            else { FileOperations.presentFailures(
                L("Couldn’t create Vault", "Vault를 만들지 못했습니다"),
                // Not a nag — most Macs already have git. A one-line way out for
                // the rare machine (often a non-developer's) that doesn't.
                [L("Vault needs the system git. Install it by running this in Terminal: xcode-select --install",
                   "Vault에는 시스템 git이 필요합니다. 터미널에서 다음을 실행하면 설치됩니다: xcode-select --install")]) }
        }
    }

    func confirmDisableVault(_ target: URL? = nil) {
        let url = target ?? currentURL
        let alert = NSAlert()
        alert.messageText = L("Turn off Vault for this folder?", "이 폴더의 Vault를 끌까요?")
        alert.informativeText = L("Your files stay. The version history and protection are removed.",
                                  "파일은 그대로 유지됩니다. 버전 히스토리와 보호만 제거됩니다.")
        alert.addButton(withTitle: L("Turn Off", "끄기"))
        alert.addButton(withTitle: L("Cancel", "취소"))
        if alert.runModal() == .alertFirstButtonReturn {
            VaultWatcher.shared.disable(url)
            reload()
        }
    }

    func revealSelection() {
        FileOperations.reveal(selectedItems.isEmpty ? [] : selectedItems)
    }

    func selectAll() { selection = Set(items.map(\.id)) }

    /// Navigate to a file's parent folder and select the file once the listing
    /// lands (used by the ⌘K palette).
    ///
    /// Selection waits for the listing to COMMIT (`selectWhenLoaded`, cancelled
    /// by a newer navigation) — it used to be a blind 180ms sleep, which missed
    /// the file whenever the folder took longer than that to list (any network
    /// folder) and could select into whatever folder the user had moved on to.
    func revealFile(_ url: URL) {
        let parent = url.deletingLastPathComponent()
        let wanted = url.standardizedFileURL.path
        if parent.standardizedFileURL.path != currentURL.standardizedFileURL.path {
            navigate(to: parent)
        } else if !isLoading {
            // Already here with a settled listing: select now if the row exists.
            if let match = items.first(where: { $0.url.standardizedFileURL.path == wanted }) {
                select(match)
                return
            }
            // Not listed — the file is newer than the listing (the palette's
            // index can be ahead of it). Re-read, then select.
            reload(preserveSelection: true)
        }
        selectWhenLoaded([url])
    }

    // MARK: - Keyboard-driven actions

    func openSelected() {
        // Use the cursor row (which may be "..") so ⌘↓ on the parent row goes up;
        // selectedItems excludes "..", so fall back to it for normal files.
        if let item = cursorRowItem ?? selectedItems.first { open(item) }
        else if let first = items.first { open(first) }
    }

    /// Move the (single) selection up/down the visible list.
    /// `rowJump` marks ↑/↓ in the icon grid (delta == one grid row). When such a
    /// jump would overshoot the grid — e.g. a single row, or the last partial
    /// row — we step to the adjacent item instead, so ↑/↓ still flip through
    /// photos one at a time rather than snapping to the first/last item.
    func moveSelection(by delta: Int, extend: Bool = false, rowJump: Bool = false) {
        let n = items.count
        guard n > 0 else { return }
        // Current cursor: the tracked one if still in sync with the live selection.
        // A click or navigation desyncs it — then re-derive from the selection in
        // listing order (Set iteration order is arbitrary) and drop the stale
        // anchor, so the next shift+arrow extends from where the user clicked.
        let tracked: Int? = {
            if let c = selCursor, c < n, selection.contains(items[c].id) { return c }
            return nil
        }()
        let current = tracked ?? items.firstIndex { selection.contains($0.id) }
        if tracked == nil { selAnchor = current }
        let cursor: Int
        if rowJump, viewMode == .icons, grouped, let cur = current {
            // Grouped icon grid: each group is its own section starting on a fresh
            // row, so a uniform `cols` stride crosses group boundaries at the wrong
            // column. Use group-aware geometry instead.
            cursor = Self.groupAwareRowTarget(current: cur, down: delta > 0,
                                              cols: gridColumns, groups: groupRanges, itemCount: n)
        } else {
            var effective = delta
            if rowJump, !extend, let cur = current, cur + delta < 0 || cur + delta > n - 1 {
                let step = delta > 0 ? 1 : -1          // no row that way → adjacent item
                if cur + step >= 0, cur + step <= n - 1 { effective = step }
            }
            cursor = min(max((current ?? (effective >= 0 ? -1 : n)) + effective, 0), n - 1)
        }

        if !extend {
            selAnchor = cursor
            selCursor = cursor
            selection = [items[cursor].id]
            return
        }
        // Only `selCursor` is re-validated above. The anchor can outlive a shrink
        // of `items` (external delete, collapsed folder, filter) while the cursor
        // row survives — an anchor past the end trapped on `items[lo...hi]`.
        let anchor = selAnchor.flatMap { $0 < n ? $0 : nil } ?? (current ?? cursor)
        selAnchor = anchor
        selCursor = cursor
        if viewMode == .icons, !grouped {
            // Icon grid: rectangular block with the anchor and cursor as
            // opposite corners (spreadsheet-style). Backtracking shrinks it.
            let cols = max(1, gridColumns)
            let rows = min(anchor / cols, cursor / cols)...max(anchor / cols, cursor / cols)
            let band = min(anchor % cols, cursor % cols)...max(anchor % cols, cursor % cols)
            var sel = Set<FileItem.ID>()
            for r in rows {
                for c in band where r * cols + c < n {
                    sel.insert(items[r * cols + c].id)
                }
            }
            selection = sel
        } else {
            // List/columns/gallery — and the GROUPED icon grid, whose per-section
            // grids make a single rectangle undefined: contiguous reading-order range.
            let lo = min(anchor, cursor), hi = max(anchor, cursor)
            selection = Set(items[lo...hi].map(\.id))
        }
    }

    /// Vertical (↑/↓) target index in the GROUPED icon grid, where each group is
    /// its own section starting on a fresh row — so a uniform `cols` stride lands on
    /// the wrong column across a group boundary (and can jump a header into the next
    /// group's interior). Stays in the current group's column, then drops into the
    /// adjacent group's first/last row at the same column. Pure → unit-tested.
    nonisolated static func groupAwareRowTarget(current: Int, down: Bool, cols rawCols: Int,
                                                groups: [FileGroup], itemCount: Int) -> Int {
        let cols = max(1, rawCols)
        guard let gi = groups.firstIndex(where: { $0.range.contains(current) }) else {
            return min(max(current + (down ? cols : -cols), 0), max(0, itemCount - 1))
        }
        let g = groups[gi].range
        let col = (current - g.lowerBound) % cols
        let rowInGroup = (current - g.lowerBound) / cols
        if down {
            let below = g.lowerBound + (rowInGroup + 1) * cols + col
            if below < g.upperBound { return below }                 // cell directly below exists
            if g.lowerBound + (rowInGroup + 1) * cols < g.upperBound {
                return g.upperBound - 1                               // partial row below has no col c → its last item
            }
            if gi + 1 < groups.count {                               // next group's first row, same col
                let h = groups[gi + 1].range
                return min(h.lowerBound + col, h.upperBound - 1)
            }
            return g.upperBound - 1                                   // last group → clamp to its end
        } else {
            if rowInGroup > 0 {
                return g.lowerBound + (rowInGroup - 1) * cols + col   // cell above (a full row) always has col c
            }
            if gi > 0 {                                              // previous group's last row, same col
                let h = groups[gi - 1].range
                let rows = (h.count + cols - 1) / cols
                let lastRowStart = h.lowerBound + (rows - 1) * cols
                return min(lastRowStart + col, h.upperBound - 1)
            }
            return g.lowerBound                                       // first group → clamp to its start
        }
    }

    // MARK: Type-to-select (Finder typeahead)

    @ObservationIgnored private var typeahead = ""
    @ObservationIgnored private var typeaheadDeadline = Date.distantPast
    /// Per-item search keys, rebuilt only when the listing changes — a keystroke
    /// must not re-derive 26k jamo expansions.
    @ObservationIgnored private var typeaheadKeys: [String] = []
    @ObservationIgnored private var typeaheadKeysVersion = -1

    /// Row index for an id in the current listing — O(1) via a map rebuilt once
    /// per listing change. The table/grid selection sync used to scan all items
    /// per selection change (every arrow key in a 26k folder).
    @ObservationIgnored private var idIndexCache: [FileItem.ID: Int] = [:]
    @ObservationIgnored private var idIndexVersion = -1

    func index(of id: FileItem.ID) -> Int? {
        if idIndexVersion != itemsVersion {
            idIndexVersion = itemsVersion
            idIndexCache = Dictionary(items.enumerated().map { ($0.element.id, $0.offset) },
                                      uniquingKeysWith: { a, _ in a })
        }
        return idIndexCache[id]
    }

    /// Lowercased + jamo-expanded keys for the current listing, index-aligned
    /// with `items`. Shared by typeahead and the palette's local filter so the
    /// per-keystroke work is a byte-wise `contains`, never a 26k Unicode
    /// case-fold on the main thread.
    func nameSearchKeys() -> [String] {
        if typeaheadKeysVersion != itemsVersion {
            typeaheadKeysVersion = itemsVersion
            typeaheadKeys = items.map { HangulJamo.searchKey($0.name) }
        }
        return typeaheadKeys
    }

    /// 초성 keys (one lead consonant per syllable, "금융위원회" → "ㄱㅇㅇㅇㅎ"),
    /// index-aligned with `items`. A consonants-only query can never appear in
    /// the full jamo key (vowels interleave), so it matches against these.
    @ObservationIgnored private var choseongKeys: [String] = []
    @ObservationIgnored private var choseongKeysVersion = -1

    func nameChoseongKeys() -> [String] {
        if choseongKeysVersion != itemsVersion {
            choseongKeysVersion = itemsVersion
            choseongKeys = items.map { HangulJamo.choseongKey($0.name) }
        }
        return choseongKeys
    }

    /// Finder's type-to-select: typing jumps the selection to the first item
    /// whose name starts with the typed prefix; quick successive keys accumulate
    /// ("pl" → "playground") and the buffer resets after a short pause. Korean
    /// matches by jamo ("ㅍ" finds "플레이그라운드"). `fallback` is the physical
    /// key's latin letter — under the Korean IME the C key arrives as "ㅊ", and
    /// when that finds no prefix the latin letter is tried so c still hits
    /// "cli". With no prefix match anywhere the alphabetically nearest follower
    /// is selected, like Finder.
    @discardableResult
    func typeSelect(_ typed: String, fallback: String? = nil, now: Date = Date()) -> Bool {
        guard !items.isEmpty else { return false }
        if now > typeaheadDeadline { typeahead = "" }
        typeaheadDeadline = now.addingTimeInterval(0.8)
        _ = nameSearchKeys()

        func select(_ i: Int) {
            selection = [items[i].id]
            selAnchor = i
            selCursor = i
        }
        // Prefix match, preferring what the IME produced over the raw key.
        // A consonants-only buffer also tries the 초성 keys — ㄱㅇㅇ must reach
        // 금융위원회 even though the full jamo key interleaves vowels.
        for candidate in [typed, fallback].compactMap({ $0 }) {
            let buffer = typeahead + candidate
            let query = HangulJamo.searchKey(buffer)
            if let hit = typeaheadKeys.firstIndex(where: { $0.hasPrefix(query) }) {
                typeahead += candidate
                select(hit)
                return true
            }
            // `contains`, not prefix: kr-style names lead with "(부처명)" and
            // nobody types the parenthesis — jump to the first item whose
            // syllable leads contain the typed run.
            if HangulJamo.isChoseongQuery(buffer),
               let hit = nameChoseongKeys().firstIndex(where: { $0.contains(buffer) }) {
                typeahead += candidate
                select(hit)
                return true
            }
        }
        // No prefix anywhere → nearest follower in name order (Finder behaviour).
        typeahead += typed
        let query = HangulJamo.searchKey(typeahead)
        var after: (index: Int, key: String)?
        var last: (index: Int, key: String)?
        for (i, key) in typeaheadKeys.enumerated() {
            if key > query, after == nil || key < after!.key { after = (i, key) }
            if last == nil || key > last!.key { last = (i, key) }
        }
        guard let target = after?.index ?? last?.index else { return false }
        select(target)
        return true
    }

    func bumpScale(_ direction: Int) {
        if viewMode == .icons {
            iconSize = min(max(iconSize + Double(direction) * 14, 40), 168)
        } else {
            // Finder's list view has exactly two text sizes — ⌘+ goes large,
            // ⌘− back to normal. No zoom ladder.
            textScale = direction > 0 ? 1.25 : 1.0
        }
    }

    /// Paths marked by ⌘X — the next paste MOVES them instead of copying.
    private static var cutPaths: Set<String> = []

    func copySelectionToPasteboard() {
        let urls = selectedItems.map(\.url)
        guard !urls.isEmpty else { return }
        Self.cutPaths = []
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls as [NSURL])
    }

    func cutSelectionToPasteboard() {
        let urls = selectedItems.map(\.url)
        guard !urls.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls as [NSURL])
        Self.cutPaths = Set(urls.map(\.path))
    }

    func copyPathToPasteboard() {
        let paths = (selectedItems.isEmpty ? [currentURL] : selectedItems.map(\.url)).map(\.path)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(paths.joined(separator: "\n"), forType: .string)
    }

    /// ⌥⇧⌘C — the folder being viewed, regardless of selection (the first row
    /// is auto-selected, so ⌘⌥C alone can practically never reach it).
    func copyCurrentFolderPath() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(currentURL.path, forType: .string)
    }

    func pasteFromPasteboard() {
        let pb = NSPasteboard.general
        guard let urls = pb.readObjects(forClasses: [NSURL.self]) as? [URL], !urls.isEmpty else { return }
        // A paste of ⌘X-marked items is a move (Finder semantics); the cut mark
        // clears after one paste so repeat-pastes copy.
        let isCut = Set(urls.map(\.path)) == Self.cutPaths
        if isCut { Self.cutPaths = [] }
        FileTransfer.shared.transfer(urls, into: currentURL, move: isCut) { [weak self] in
            // preserveSelection: pasting adds files to the SAME folder — the
            // user's existing selection has no reason to vanish.
            self?.reload(preserveSelection: true)
        }
    }

    /// Copy the current selection into another directory (used by Mdir-style
    /// pane-to-pane transfers). `onDone` runs after the (async) transfer lands —
    /// the destination pane reloads there, not before.
    // MARK: - Cross-tab change broadcast
    //
    // anf has no live folder watcher, so a tab/pane that is *not* the one
    // performing a file op would otherwise go stale (e.g. the source folder after
    // a drag-move into another pane). After an op, broadcast the affected
    // directories; the workspace reloads every OTHER tab/pane showing them.
    static let dirsChangedNote = Notification.Name("anf.dirsChanged")

    private static func notifyDirsChanged(_ dirs: Set<String>, except: UUID) {
        NotificationCenter.default.post(name: dirsChangedNote, object: nil,
                                        userInfo: ["dirs": dirs, "except": except])
    }

    /// Broadcast affected dirs from a NON-model context (undo/redo): no originating
    /// tab to exclude, so EVERY tab/pane showing one of `dirs` reloads.
    static func broadcastDirsChanged(_ dirs: Set<String>) {
        let nonEmpty = dirs.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return }
        NotificationCenter.default.post(name: dirsChangedNote, object: nil, userInfo: ["dirs": nonEmpty])
    }

    private func broadcast(dirs: Set<String>) {
        let nonEmpty = dirs.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return }
        Self.notifyDirsChanged(nonEmpty, except: id)
    }

    private func parentDirs(of urls: [URL]) -> Set<String> {
        Set(urls.map { $0.deletingLastPathComponent().standardizedFileURL.path })
    }

    func copySelection(into destination: URL, move: Bool, onDone: @escaping () -> Void = {}) {
        let urls = selectedItems.map(\.url)
        guard !urls.isEmpty, destination != currentURL else { return }
        FileTransfer.shared.transfer(urls, into: destination, move: move) { [weak self] in
            guard let self else { onDone(); return }
            // preserveSelection: same folder re-read; on a move the vanished
            // items drop out of selectedItems on their own.
            self.reload(preserveSelection: true)
            var dirs: Set<String> = [destination.standardizedFileURL.path]
            if move { dirs.formUnion(self.parentDirs(of: urls)) }
            self.broadcast(dirs: dirs)
            onDone()
        }
    }

    func openTerminalHere() {
        let target = selectedItems.first.flatMap { $0.isBrowsableContainer ? $0.url : nil } ?? currentURL
        if let onOpenTerminal { onOpenTerminal(target) }      // embedded terminal
        else { FileOperations.openInTerminal(target) }        // fallback: external
    }

    /// The row currently being renamed inline (Finder-style edit in place). The
    /// content views show an editable field for this item instead of a label.
    var editingItemID: FileItem.ID? {
        // The rename closed: a watcher refresh held back to protect the edit
        // field can run now (a no-op if the commit reloads anyway).
        didSet { if oldValue != nil, editingItemID == nil { flushPendingRefreshSoon() } }
    }

    /// Begin inline rename on the (single) selection.
    func beginRename() {
        // Return on the synthetic ".." row navigates up instead of renaming —
        // the parent row has no name to edit and Enter-to-go-up is what users
        // expect there (issue #12). selectedItems excludes "..", so check the
        // cursor row directly.
        if let cursor = cursorRowItem, cursor.isParentRef { open(cursor); return }
        guard let item = selectedItems.first else { return }
        editingItemID = item.id
    }

    func cancelRename() { editingItemID = nil }

    /// Commit an inline rename; no-op if the name is unchanged or empty.
    func commitRename(_ item: FileItem, to newName: String) {
        editingItemID = nil
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != item.name else { return }
        if let dest = FileOperations.rename(item, to: trimmed) {
            // Don't assign `selection = [dest.standardizedFileURL]` directly: a folder
            // dest has no trailing slash but FastDirRead emits directory URLs WITH one,
            // and FileItem.id is that raw URL — so the ids never match and the new
            // folder loses focus after renaming (issue #36). selectWhenLoaded matches
            // by standardized path and selects the real item id.
            reload(); selectWhenLoaded([dest])
            broadcast(dirs: [currentURL.standardizedFileURL.path])
        }
    }

    /// Legacy modal rename (kept for menu use).
    func renameSelected() {
        guard let item = selectedItems.first else { return }
        guard let newName = TextPrompt.run(title: L("Rename", "이름 변경"), message: L("New name for ‘\(item.name)’:", "‘\(item.name)’의 새 이름:"),
                                           defaultValue: item.name, action: L("Rename", "변경")) else { return }
        if let dest = FileOperations.rename(item, to: newName) {
            reload(); selectWhenLoaded([dest])   // match by path, not raw URL id (issue #36)
        }
    }

    /// Accept dropped file URLs into `destination` (a folder, or the current dir).
    /// Split-pane drag defaults to copy; hold ⌘ to move (#76).
    func acceptDrop(_ urls: [URL], into destination: URL, copy: Bool) {
        let destPath = destination.standardizedFileURL.path
        // A drop of items already living in `destination` is a no-op for BOTH copy
        // and move — an accidental nudge of a selected item onto its own folder must
        // never fabricate a "name 2" duplicate (#76 regression). anf reserves no
        // gesture for an in-place duplicate; ⌘ is move, plain is copy-across.
        let incoming = urls.filter {
            $0.deletingLastPathComponent().standardizedFileURL.path != destPath
        }
        guard !incoming.isEmpty else { return }
        FileTransfer.shared.transfer(incoming, into: destination, move: !copy) { [weak self] in
            guard let self else { return }
            // preserveSelection: receiving a drop adds files to the SAME folder.
            self.reload(preserveSelection: true)
            var dirs: Set<String> = [destination.standardizedFileURL.path]
            if !copy { dirs.formUnion(self.parentDirs(of: incoming)) }
            self.broadcast(dirs: dirs)
        }
    }

    /// Batch rename the selection by find/replace on each name.
    func batchRename() {
        let targets = selectedItems
        guard targets.count > 1 else { renameSelected(); return }
        guard let (find, replace) = TextPrompt.runPair(
            title: L("Rename \(targets.count) Items", "\(targets.count)개 항목 이름 변경"),
            message: L("Replace text in each name:", "각 이름에서 찾아 바꿀 텍스트:"),
            label1: L("Find", "찾기"), label2: L("Replace with", "바꾸기"), action: L("Rename", "변경")),
              !find.isEmpty else { return }
        let requests = targets.compactMap { item -> FileOperations.RenameRequest? in
            let newName = item.name.replacingOccurrences(of: find, with: replace)
            return newName == item.name ? nil : .init(url: item.url, newName: newName)
        }
        // Off-main, one coalesced undo for the whole batch (RN-001) and ONE alert
        // for every failure: the per-item rename blocked the main actor once per
        // file on a network share and raised a modal per name collision.
        FileOperations.renameBatch(requests) { [weak self] _ in self?.reload() }
    }

    /// Bumped to ask the path bar to begin inline path editing (⌘L / "Go to
    /// Folder"). The `PathBarView` observes this counter and, on each change,
    /// swaps its breadcrumbs for a focused text field pre-filled with the current
    /// path (issue #14). A counter rather than a Bool so repeated ⌘L always
    /// re-triggers, even if the field is already showing.
    private(set) var pathEditRequests = 0

    /// Trigger the inline path editor. ⌘L, the "Go to Folder…" menu, and a click
    /// on the path bar's empty area all route here.
    func beginPathEdit() { pathEditRequests += 1 }

    /// Navigate to a typed/pasted path (the inline path editor's commit action,
    /// also the old modal prompt's). Validation runs OFF the main thread: a path
    /// on a slow/disconnected network mount makes `fileExists` block for the
    /// mount's full timeout, which would freeze the UI the instant the user hits
    /// Return. Beeps if it isn't a reachable directory.
    func navigateToTypedPath(_ raw: String) {
        let expanded = (raw.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        guard !expanded.isEmpty else { return }
        Task { @MainActor in
            let isDir = await Task.detached(priority: .userInitiated) { () -> Bool in
                var dir: ObjCBool = false
                return FileManager.default.fileExists(atPath: expanded, isDirectory: &dir) && dir.boolValue
            }.value
            if isDir { navigate(to: URL(fileURLWithPath: expanded)) }
            else { NSSound.beep() }
        }
    }

    /// Legacy modal "Go to Folder" prompt, kept as a fallback for headless/edge
    /// cases. The primary path is now the inline editor via `beginPathEdit()`.
    func goToFolderPrompt() {
        guard let raw = TextPrompt.run(title: L("Go to Folder", "폴더로 이동"),
                                       message: L("Enter or paste a path:", "경로를 입력하거나 붙여넣기:"),
                                       defaultValue: currentURL.path, action: L("Go", "이동")) else { return }
        navigateToTypedPath(raw)
    }

    /// Mount a network share (smb://…, afp://…, nfs://…) from inside anf so a
    /// disconnected volume can be reconnected without bouncing to Finder (#76).
    /// macOS shows its own auth sheet; on success the active pane opens the mount.
    func connectToServerPrompt() {
        guard let raw = TextPrompt.run(
            title: L("Connect to Server", "서버에 연결"),
            message: L("Enter a server address (e.g. smb://host/share):",
                       "서버 주소를 입력하세요 (예: smb://host/share):"),
            defaultValue: "smb://", action: L("Connect", "연결")) else { return }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else { NSSound.beep(); return }
        // FTP goes to our own browser, not NetFS: macOS dropped FTP volume
        // mounting years ago, so NetFSMountURLSync just fails on an ftp:// URL.
        if let loc = FTPLocation.parse(url) {
            FTPServersStore.shared.add(FTPServer(loc))
            openFTP(url)
            return
        }
        guard NetworkMount.isMountable(trimmed) else { NSSound.beep(); return }
        NetworkMount.mount(url) { [weak self] mountPoint, error in
            guard let self else { return }
            if let mountPoint {
                self.navigate(to: mountPoint)
            } else if let error, !error.isEmpty {
                let alert = NSAlert()
                alert.messageText = L("Connection Failed", "연결 실패")
                alert.informativeText = error
                alert.runModal()
            }
        }
    }

    /// Connect to an FTP/FTPS server typed as an address and browse it in this
    /// pane. The server is remembered in the sidebar's FTP section; the password
    /// (asked for by `openFTP`) goes to the Keychain, never to UserDefaults.
    func connectFTPPrompt(defaultValue: String = "ftp://") {
        guard let raw = TextPrompt.run(
            title: L("Connect to FTP Server", "FTP 서버에 연결"),
            message: L("Enter an FTP address (e.g. ftp://user@host/folder). Use ftps:// for TLS.",
                       "FTP 주소를 입력하세요 (예: ftp://사용자@호스트/폴더). TLS는 ftps://를 사용하세요."),
            defaultValue: defaultValue, action: L("Connect", "연결")) else { return }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let loc = FTPLocation.parse(url) else {
            NSSound.beep(); return
        }
        FTPServersStore.shared.add(FTPServer(loc))
        openFTP(url)
    }
}
