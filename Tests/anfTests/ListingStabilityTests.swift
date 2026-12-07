import Foundation
import Observation
@testable import anf

/// Stability of the directory-loading layer: what a reload may do to the inline
/// tree and the selection, which sort is allowed to commit where, how the
/// watchers notice a folder disappearing, and the pure decisions (volume
/// locality, refresh gating, buffer parsing, sort ordering) behind paths that
/// can't be staged headlessly — a dead network mount above all.
func runListingStabilityTests() {
    runListingPureTests()
    MainActor.assumeIsolated { runListingModelTests() }
}

// MARK: - Helpers

private let fm = FileManager.default

private func makeDir(_ tag: String) -> URL {
    let dir = fm.temporaryDirectory.appendingPathComponent("anf\(tag)-\(UUID().uuidString)")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func touch(_ url: URL, _ text: String = "x") {
    try? text.write(to: url, atomically: true, encoding: .utf8)
}

@MainActor
private func pump(_ seconds: TimeInterval = 30, until done: () -> Bool) {
    let deadline = Date().addingTimeInterval(seconds)
    while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
}

/// Calls `check` at EVERY publish of `items` (synchronously, at the
/// `itemsVersion` bump that follows each one), so a state that is only on screen
/// for a moment — rows of the wrong folder, a tree that collapses and regrows —
/// is caught even though no amount of pumping could observe it afterwards.
@MainActor
private func onEveryPublish(_ m: BrowserModel, _ check: @escaping @MainActor () -> Void) {
    withObservationTracking { _ = m.itemsVersion } onChange: {
        MainActor.assumeIsolated {
            check()
            onEveryPublish(m, check)
        }
    }
}

/// Holds every slot of a `BlockingIO` lane until `release()`, so a directory
/// read queued behind it is "slow" for exactly as long as the test wants.
private final class LaneBlocker: @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private let width: Int
    init(_ lane: BlockingIO, width: Int) {
        self.width = width
        let gate = self.gate
        for _ in 0..<width { lane.submit { gate.wait() } }
    }
    func release() { for _ in 0..<width { gate.signal() } }
}

private func item(_ name: String, dir: Bool = false, size: Int64 = 0) -> FileItem {
    FileItem.remote(url: URL(fileURLWithPath: "/x/\(name)"), name: name, isDir: dir,
                    isSymlink: false, size: size, modified: .distantPast)
}

// MARK: - Pure decisions + services

private func runListingPureTests() {
    T.group("sort: descending is a strict ordering with deterministic ties") {
        let fs = FileSystemService()
        let desc = SortOrder(key: .size, ascending: false)
        // Folders all tie on size 0 — the case `!ascending` got wrong.
        let mixed = [item("b", dir: true), item("small", size: 10), item("c", dir: true),
                     item("big", size: 900), item("a", dir: true), item("twin2", size: 10)]
        T.equal(fs.sorted(mixed, by: desc).map(\.name), ["a", "b", "c", "big", "small", "twin2"],
                "size ↓: folders first in name order, files big→small, equal sizes by name")
        T.equal(fs.sorted(mixed, by: SortOrder(key: .size, ascending: true)).map(\.name),
                ["a", "b", "c", "small", "twin2", "big"], "size ↑: ties still in name order")
        T.equal(fs.sorted(mixed.reversed(), by: SortOrder(key: .dateModified, ascending: false)).map(\.name),
                ["a", "b", "c", "big", "small", "twin2"], "date ↓ with identical dates: name order, not input order")
        // A listing that is nothing BUT ties must come out identically whatever
        // order it went in (it used to depend on the sort's internal moves).
        let names = (0..<3000).map { "f\($0)" }
        let ties = names.map { item($0, dir: true) }
        let once = fs.sorted(ties.shuffled(), by: desc).map(\.name)
        T.equal(once, fs.sorted(ties.reversed(), by: desc).map(\.name),
                "all-tie listing sorts the same from any input order")
        T.equal(Array(once.prefix(3)), ["f0", "f1", "f2"], "…and that order is natural name order")
        T.equal(fs.sorted([item("a"), item("c"), item("b")],
                          by: SortOrder(key: .name, ascending: false)).map(\.name),
                ["c", "b", "a"], "name ↓ unchanged")
    }

    T.group("FastDirRead: failure is distinct from a listing; corrupt buffers are rejected") {
        let missing = "/no/such/path/anf-\(UUID().uuidString)"
        if case .failure(let f) = FastDirRead.read(path: missing) {
            T.expect(f.stage == .open && f.code == ENOENT && f.partial == 0, "missing dir → open/ENOENT")
        } else { T.expect(false, "missing dir must fail") }
        let listing = FileSystemService.listFastSync(of: URL(fileURLWithPath: missing), showHidden: true)
        T.expect(!listing.complete && listing.items.isEmpty, "unreadable folder → incomplete AND empty, never partial")
        let empty = makeDir("fdr")
        defer { try? fm.removeItem(at: empty) }
        let ok = FileSystemService.listFastSync(of: empty, showHidden: true)
        T.expect(ok.complete && ok.items.isEmpty, "a genuinely empty folder is a COMPLETE listing")

        // One hand-packed entry: length | returned attrs (name + objtype) |
        // name reference | objtype | "ab\0" + pad.
        func entry(length: UInt32, nameOffset: Int32, nameLength: UInt32) -> [UInt8] {
            var bytes: [UInt8] = []
            func put<V>(_ v: V) { withUnsafeBytes(of: v) { bytes.append(contentsOf: $0) } }
            put(length)
            put(UInt32(0x8000_0009)); put(UInt32(0)); put(UInt32(0)); put(UInt32(0)); put(UInt32(0))
            put(nameOffset); put(nameLength)
            put(UInt32(2))                       // VDIR
            bytes.append(contentsOf: [0x61, 0x62, 0, 0])
            return bytes
        }
        func parses(_ bytes: [UInt8]) -> [FastDirEntry]? {
            var out: [FastDirEntry] = []
            let ok = bytes.withUnsafeBytes { FastDirRead.parse($0, count: 1, into: &out) }
            return ok ? out : nil
        }
        let good = parses(entry(length: 40, nameOffset: 12, nameLength: 3))
        T.equal(good?.first?.name, "ab", "a well-formed entry parses")
        T.equal(good?.first?.isDir, true, "…with its type")
        T.isNil(parses(entry(length: 0, nameOffset: 12, nameLength: 3)), "zero length → rejected (would loop in place)")
        T.isNil(parses(entry(length: 4096, nameOffset: 12, nameLength: 3)), "length past the buffer → rejected")
        T.isNil(parses(entry(length: 40, nameOffset: 4000, nameLength: 3)), "name offset past the entry → rejected")
        T.isNil(parses(entry(length: 40, nameOffset: -64, nameLength: 3)), "negative name offset → rejected")
        T.isNil(parses(entry(length: 40, nameOffset: 12, nameLength: 2)), "name not NUL-terminated in bounds → rejected")
    }

    T.group("watch baseline: an unlistable folder is a change, not the sentinel") {
        var unseeded = WatchBaseline()
        T.expect(unseeded.changed(to: nil), "first look always reconciles — even if the folder is already gone")
        T.expect(!unseeded.changed(to: nil), "still gone → no storm")
        T.expect(unseeded.changed(to: 7), "folder came back → change")
        var seeded = WatchBaseline()
        seeded.seed(7)
        T.expect(!seeded.changed(to: 7), "same contents → no change")
        T.expect(seeded.changed(to: nil), "folder vanished → change")
        seeded.seed(0)
        T.expect(seeded.changed(to: nil), "a real signature of 0 is still not 'failed'")
        T.isNil(PollingDirectoryWatcher.signature(of: URL(fileURLWithPath: "/no/such/anf-\(UUID().uuidString)")),
                "signature of a missing folder is nil")
    }

    T.group("FSEvents watcher reports the watched folder itself disappearing") {
        let dir = makeDir("gone")
        let w = FSEventDirectoryWatcher()
        let sem = DispatchSemaphore(value: 0)
        w.start(dir) { sem.signal() }
        Thread.sleep(forTimeInterval: 0.4)   // let the stream arm
        try? fm.removeItem(at: dir)          // the FIRST event is the folder vanishing
        let fired = sem.wait(timeout: .now() + 10) == .success
        w.stop()
        T.expect(fired, "deleting the watched folder fires onChange")
    }

    T.group("polling watcher is armed when start returns, and notices deletion") {
        let dir = makeDir("pollgone")
        touch(dir.appendingPathComponent("a.txt"))
        let w = PollingDirectoryWatcher(interval: 0.2)
        let sem = DispatchSemaphore(value: 0)
        w.start(dir) { sem.signal() }
        T.expect(sem.wait(timeout: .now() + 0.7) == .timedOut, "an unchanged folder stays quiet")
        try? fm.removeItem(at: dir)
        let fired = sem.wait(timeout: .now() + 3) == .success
        w.stop()
        T.expect(fired, "the folder being removed is detected")
    }

    T.group("volume locality: a missing path is not 'local', and never downgrades a known share") {
        typealias F = DirectoryWatcherFactory
        let nas = StatfsAnswer.mounted(local: false, mountPoint: "/Volumes/nas")
        T.equal(F.classify(path: .mounted(local: true, mountPoint: "/"), knownMount: nil, mountAnswer: { .missing }),
                .local, "answering local volume → local")
        T.equal(F.classify(path: nas, knownMount: nil, mountAnswer: { .missing }), .network, "answering share → network")
        T.equal(F.classify(path: .missing, knownMount: nil, mountAnswer: { .missing }),
                .missing, "deleted folder with no share history → missing (not a network outage)")
        T.equal(F.classify(path: .missing, knownMount: "/Volumes/nas", mountAnswer: { .missing }),
                .network, "path under a remembered share whose mount point is gone → network")
        T.equal(F.classify(path: .missing, knownMount: "/Volumes/nas",
                           mountAnswer: { .mounted(local: true, mountPoint: "/") }),
                .network, "…or whose mount point is now just a local directory → network")
        T.equal(F.classify(path: .missing, knownMount: "/Volumes/nas", mountAnswer: { nas }),
                .missing, "share still mounted, subfolder deleted → missing")
        T.equal(F.classify(path: .failed, knownMount: "/Volumes/nas", mountAnswer: { .failed }),
                .network, "silent path under a remembered share → network")
        T.equal(F.classify(path: .failed, knownMount: nil, mountAnswer: { .failed }), .unknown, "silent, no history → unknown")

        T.expect(VolumeLocality.local.usesFSEvents && VolumeLocality.missing.usesFSEvents, "local/missing → FSEvents")
        T.expect(!VolumeLocality.network.usesFSEvents && !VolumeLocality.unknown.usesFSEvents,
                 "network/unknown → polling (the safe choice)")

        let mounts: Set<String> = ["/Volumes/nas", "/Volumes/nas/deep"]
        T.equal(NetworkMountMemory.mount(covering: "/Volumes/nas/deep/x", among: mounts), "/Volumes/nas/deep", "deepest mount wins")
        T.equal(NetworkMountMemory.mount(covering: "/Volumes/nas", among: mounts), "/Volumes/nas", "the mount point itself is covered")
        T.isNil(NetworkMountMemory.mount(covering: "/Volumes/nas2/x", among: mounts), "prefix match is per path component")

        T.expect(BrowserModel.resolveNetwork(.network, hinted: false), "network answer → network")
        T.expect(!BrowserModel.resolveNetwork(.local, hinted: true), "a volume that answers local overrides the hint")
        T.expect(BrowserModel.resolveNetwork(.missing, hinted: true), "missing must not downgrade a known network tab")
        T.expect(BrowserModel.resolveNetwork(.unknown, hinted: true), "unknown must not downgrade a known network tab")
        T.expect(!BrowserModel.resolveNetwork(.missing, hinted: false), "missing with no history stays local (Trash / deleted temp)")

        // Real filesystem: the temp dir is local; once deleted it is MISSING.
        let dir = makeDir("loc")
        T.equal(F.locality(of: dir), .local, "temp dir → local")
        try? fm.removeItem(at: dir)
        T.equal(F.locality(of: dir), .missing, "deleted temp dir → missing")
        T.expect(F.isLocalVolume(dir), "…which FSEvents still serves")
    }

    T.group("refresh gate") {
        T.expect(BrowserModel.canRefreshNow(editing: false, loading: false, sorting: false, stalled: false), "idle → refresh")
        T.expect(!BrowserModel.canRefreshNow(editing: true, loading: false, sorting: false, stalled: false), "rename open → defer")
        T.expect(!BrowserModel.canRefreshNow(editing: false, loading: true, sorting: false, stalled: false), "loading → defer")
        T.expect(!BrowserModel.canRefreshNow(editing: false, loading: false, sorting: true, stalled: false), "sort in flight → defer")
        T.expect(!BrowserModel.canRefreshNow(editing: false, loading: false, sorting: false, stalled: true), "stalled → defer")
    }

    T.group("BlockingIO: bounded width, every job runs") {
        let lane = BlockingIO(label: "anf.test.io", width: 3, qos: .utility)
        final class Tally: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var live = 0, peak = 0, ran = 0
            func enter() { lock.lock(); live += 1; peak = max(peak, live); lock.unlock() }
            func leave() { lock.lock(); live -= 1; ran += 1; lock.unlock() }
        }
        let tally = Tally()
        let all = DispatchGroup()
        for _ in 0..<24 {
            all.enter()
            lane.submit {
                tally.enter()
                Thread.sleep(forTimeInterval: 0.01)
                tally.leave()
                all.leave()
            }
        }
        T.expect(all.wait(timeout: .now() + 20) == .success, "queued jobs all complete")
        T.equal(tally.ran, 24, "every job ran exactly once")
        T.expect(tally.peak <= 3, "never more than `width` in flight (peak \(tally.peak))")
        T.expect(tally.peak >= 2, "…and it does run them concurrently")
    }
}

// MARK: - BrowserModel behaviour

@MainActor
private func runListingModelTests() {
    T.group("reload keeps a nested selection and the expanded rows (no rewrite to the folder)") {
        let dir = makeDir("treereload")
        defer { try? fm.removeItem(at: dir) }
        let y = dir.appendingPathComponent("Y"), z = y.appendingPathComponent("Z")
        try? fm.createDirectory(at: z, withIntermediateDirectories: true)
        touch(z.appendingPathComponent("deep.txt"))
        touch(dir.appendingPathComponent("top.txt"))

        let m = BrowserModel(start: dir)
        m.viewMode = .list
        pump { m.fileItems.count == 2 }
        guard let yItem = m.items.first(where: { $0.name == "Y" }) else { T.expect(false, "Y listed"); return }
        m.toggleExpand(yItem)
        pump { m.items.contains { $0.name == "Z" } }
        guard let zItem = m.items.first(where: { $0.name == "Z" }) else { T.expect(false, "Z listed"); return }
        m.toggleExpand(zItem)
        pump { m.items.contains { $0.name == "deep.txt" } }
        guard let deep = m.items.first(where: { $0.name == "deep.txt" }) else { T.expect(false, "deep.txt listed"); return }
        m.select(deep)

        var publishes = 0, withoutDeep = 0, selectionMoved = 0
        onEveryPublish(m) {
            publishes += 1
            if !m.items.contains(where: { $0.name == "deep.txt" }) { withoutDeep += 1 }
            if m.selection != [deep.id] { selectionMoved += 1 }
        }
        // Another app adds a file at top level → watcher → refresh.
        touch(dir.appendingPathComponent("new.txt"))
        m.externalRefresh()
        T.expect(m.items.contains { $0.name == "deep.txt" }, "the instant repaint still shows the expanded rows")
        pump { m.items.contains { $0.name == "new.txt" } && !m.isLoading }
        pump(0.4) { false }   // let both child re-reads land
        T.expect(publishes > 0, "the refresh published")
        T.equal(withoutDeep, 0, "expanded children never vanished during the reload")
        T.equal(selectionMoved, 0, "the selection was never rewritten")
        T.equal(m.selectedItems.map(\.name), ["deep.txt"], "the nested file is still the selection — not its folder")

        // The nested file is deleted by another app: it drops out of the
        // operable selection; it must NOT be re-homed onto folder Z.
        try? fm.removeItem(at: z.appendingPathComponent("deep.txt"))
        m.externalRefresh()
        pump { !m.items.contains { $0.name == "deep.txt" } && !m.isLoading }
        T.expect(!m.items.contains { $0.name == "deep.txt" }, "the deleted child leaves the tree")
        T.expect(m.selectedItems.isEmpty, "a vanished nested selection is not moved onto its parent folder")
        T.expect(m.isExpanded(zItem), "the folder stays expanded")
    }

    T.group("a sort in flight for folder A cannot commit into folder B") {
        let a = makeDir("sortA"), b = makeDir("sortB")
        defer { try? fm.removeItem(at: a); try? fm.removeItem(at: b) }
        // ≥2000 entries → the sort runs off-main and commits asynchronously.
        for i in 0..<2100 { fm.createFile(atPath: a.appendingPathComponent("a\(i).txt").path, contents: nil) }
        touch(b.appendingPathComponent("only.txt"))

        let m = BrowserModel(start: a)
        pump { m.fileItems.count == 2100 }
        T.equal(m.fileItems.count, 2100, "A loaded")
        var foreignRows = 0
        onEveryPublish(m) {
            guard m.currentURL == b else { return }
            if m.items.contains(where: { !$0.isParentRef && $0.name.hasPrefix("a") }) { foreignRows += 1 }
        }
        // Make B's read wait, so A's sort is guaranteed to finish first.
        let blocker = LaneBlocker(BlockingIO.listing, width: 16)
        m.sort = SortOrder(key: .size, ascending: false)   // async sort of A starts
        m.navigate(to: b)                                  // …and we leave
        pump(1.0) { foreignRows > 0 }                      // A's sort lands in here
        blocker.release()
        pump { !m.isLoading && m.fileItems.count == 1 }
        pump(0.2) { false }                                // first-row selection settles
        T.equal(foreignRows, 0, "A's rows were never published under B")
        T.equal(m.fileItems.map(\.name), ["only.txt"], "B shows B")
        T.equal(m.selectedItems.map(\.name), ["only.txt"], "first-row selection landed on a row of B")
    }

    T.group("a watcher event refused during an inline rename runs when the rename ends") {
        let dir = makeDir("pendingrename")
        defer { try? fm.removeItem(at: dir) }
        touch(dir.appendingPathComponent("a.txt"))
        let m = BrowserModel(start: dir)
        m.viewMode = .list
        pump { m.fileItems.count == 1 }
        m.select(m.items.first { $0.name == "a.txt" }!)
        m.beginRename()
        touch(dir.appendingPathComponent("c.txt"))
        m.externalRefresh()
        T.expect(m.editingItemID != nil, "the edit field is not yanked")
        T.expect(m.pendingExternalRefresh, "the refused refresh is remembered")
        T.expect(!m.items.contains { $0.name == "c.txt" }, "…and has not run yet")
        m.cancelRename()
        pump(5) { m.items.contains { $0.name == "c.txt" } }
        T.expect(m.items.contains { $0.name == "c.txt" }, "the change surfaces once the rename closes")
        T.expect(!m.pendingExternalRefresh, "nothing left pending")
        T.equal(m.selectedItems.map(\.name), ["a.txt"], "selection preserved by the deferred refresh")
    }

    T.group("a watcher event refused during a load runs after it, without cancelling selection intents") {
        let parent = makeDir("pendingload")
        defer { try? fm.removeItem(at: parent) }
        let dir = parent.appendingPathComponent("sub")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        touch(dir.appendingPathComponent("a.txt"))
        let m = BrowserModel(start: parent)
        m.viewMode = .list
        pump { m.fileItems.count == 1 }
        let blocker = LaneBlocker(BlockingIO.listing, width: 16)
        m.navigate(to: dir)                // load is now stuck behind the blocker
        T.expect(m.isLoading, "load in flight")
        m.externalRefresh()                // watcher event lands mid-load
        T.expect(m.pendingExternalRefresh, "refused refresh is remembered")
        blocker.release()
        pump { !m.isLoading && !m.pendingExternalRefresh && m.selectedItems.first?.name == "a.txt" }
        T.expect(!m.pendingExternalRefresh, "the pending refresh ran")
        T.equal(m.selectedItems.map(\.name), ["a.txt"],
                "the navigation's first-row selection survived the follow-up refresh")
    }

    T.group("revealFile selects when the listing commits — including a file newer than the listing") {
        let dir = makeDir("reveal")
        defer { try? fm.removeItem(at: dir) }
        let sub = dir.appendingPathComponent("sub")
        try? fm.createDirectory(at: sub, withIntermediateDirectories: true)
        for n in ["a.txt", "b.txt", "c.txt"] { touch(sub.appendingPathComponent(n)) }
        let m = BrowserModel(start: dir)
        m.viewMode = .list
        pump { m.fileItems.count == 1 }

        // Other folder, slow load: far longer than the old fixed 180ms wait.
        let blocker = LaneBlocker(BlockingIO.listing, width: 16)
        m.revealFile(sub.appendingPathComponent("b.txt"))
        pump(0.5) { false }
        T.expect(m.selectedItems.isEmpty, "nothing selected while the folder is still loading")
        blocker.release()
        pump { m.selectedItems.first?.name == "b.txt" }
        T.equal(m.selectedItems.map(\.name), ["b.txt"], "selected once the slow listing committed")

        // Same folder, settled listing that predates the file.
        touch(sub.appendingPathComponent("zz-new.txt"))
        m.revealFile(sub.appendingPathComponent("zz-new.txt"))
        pump(5) { m.selectedItems.first?.name == "zz-new.txt" }
        T.equal(m.selectedItems.map(\.name), ["zz-new.txt"], "a file newer than the listing is re-read and selected")

        // Same folder, already listed → immediate.
        m.revealFile(sub.appendingPathComponent("a.txt"))
        T.equal(m.selectedItems.map(\.name), ["a.txt"], "an already-listed file is selected synchronously")

        // A newer navigation cancels a reveal still waiting on its listing.
        let blocker2 = LaneBlocker(BlockingIO.listing, width: 16)
        m.navigate(to: dir)
        m.revealFile(sub.appendingPathComponent("c.txt"))   // navigates to sub, waits
        m.navigate(to: dir)                                 // user moves on
        blocker2.release()
        pump { !m.isLoading && !m.selectedItems.isEmpty }
        T.equal(m.currentURL.standardizedFileURL.path, dir.standardizedFileURL.path, "ended where the user went")
        T.equal(m.selectedItems.map(\.name), ["sub"], "the superseded reveal did not select anything")
    }

    T.group("a vanished local folder reads as missing, not as a permission problem") {
        let dir = makeDir("vanish")
        touch(dir.appendingPathComponent("a.txt"))
        let m = BrowserModel(start: dir)
        pump { m.fileItems.count == 1 }
        try? fm.removeItem(at: dir)
        m.reload()
        pump { !m.isLoading }
        T.expect(m.folderMissing, "deleted folder → folderMissing")
        T.expect(!m.accessDenied, "…and NOT access-denied")
        T.expect(!m.networkStalled, "…and not a network stall")
        T.equal(m.fileItems.count, 0, "the dead listing is cleared")
    }

    T.group("a tab restored as network stays network until its volume answers") {
        let gone = fm.temporaryDirectory.appendingPathComponent("anf-noshare-\(UUID().uuidString)")
        let m = BrowserModel(start: gone, knownNetwork: true)
        T.expect(m.isOnNetworkVolume, "restored network tab reports network before any probe")
        T.expect(!BrowserModel(start: gone).isOnNetworkVolume, "a plain tab does not")
        // Its share isn't mounted, so the path doesn't exist — which must read
        // as "reconnecting", not as a local folder nobody may open.
        pump { !m.isLoading }
        T.expect(m.networkStalled, "unmounted restored share → reconnect card")
        T.expect(!m.accessDenied && !m.folderMissing, "…not a permission/missing-folder verdict")
    }
}
