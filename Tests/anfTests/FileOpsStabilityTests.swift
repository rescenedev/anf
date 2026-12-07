import AppKit
@testable import anf

/// Undo/redo only REQUEST a step now (the file work runs off the main thread),
/// so a test that checks the result must let the step finish first. These wrap
/// the request + a run-loop pump until `FileUndo` is idle again.
@MainActor @discardableResult
func undoAndSettle() -> Bool {
    let requested = FileUndo.shared.undo()
    settleUndo()
    return requested
}

@MainActor @discardableResult
func redoAndSettle() -> Bool {
    let requested = FileUndo.shared.redo()
    settleUndo()
    return requested
}

/// Generous window: an undo of a trash round-trips the DesktopServices daemon,
/// which crawls during the midnight backup rush (see Harness.swift).
@MainActor
func settleUndo(seconds: TimeInterval = 120) {
    let deadline = Date().addingTimeInterval(seconds)
    while FileUndo.shared.isBusy && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
}

/// Regressions from the file-operation / workspace stability audit: main-thread
/// file work, rename escaping its folder, alert storms, partial folder copies,
/// single-job transfer state, wrong-file trash pairing, and index bookkeeping
/// in tabs and restored window state.
func runFileOpsStabilityTests() {
    MainActor.assumeIsolated {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("anfstab-\(UUID().uuidString)")
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        func pump(seconds: TimeInterval = 30, until done: () -> Bool) {
            let deadline = Date().addingTimeInterval(seconds)
            while !done() && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
        func write(_ text: String, _ url: URL) {
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
        func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
        func dir(_ name: String) -> URL {
            let u = base.appendingPathComponent(name)
            try? fm.createDirectory(at: u, withIntermediateDirectories: true)
            return u
        }
        func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }
        /// Collect every failure batch that would have raised an alert.
        @MainActor func capturingAlerts(_ body: @MainActor () -> Void) -> [(title: String, failures: [String])] {
            var seen: [(title: String, failures: [String])] = []
            FileOperations.failureObserver = { seen.append(($0, $1)) }
            defer { FileOperations.failureObserver = nil }
            body()
            return seen
        }
        // An unreadable file only blocks a copy for an unprivileged user.
        let canDenyRead = getuid() != 0

        // MARK: 1 — undo/redo off the main thread, strictly ordered

        T.group("undo runs off-main: the request returns before the file moves") {
            let d = dir("undo1")
            let a = d.appendingPathComponent("a.txt"), b = d.appendingPathComponent("b.txt")
            write("x", a)
            try? fm.moveItem(at: a, to: b)
            FileUndo.shared.record(.move([(from: a, to: b)]))

            T.expect(FileUndo.shared.undo(), "the undo request is accepted")
            T.expect(FileUndo.shared.isBusy, "the step is pending, not already done on the caller's stack")
            T.expect(exists(b), "nothing moved synchronously inside undo()")
            settleUndo()
            T.expect(!FileUndo.shared.isBusy, "idle once the step finished")
            T.expect(exists(a) && !exists(b), "the move was reverted")
            T.expect(FileUndo.shared.canRedo, "the inverse landed on the redo stack")
            T.expect(redoAndSettle(), "redo is accepted")
            T.expect(exists(b) && !exists(a), "redo re-applied the move")
            undoAndSettle()
        }

        T.group("queued ⌘Z presses run one at a time, in stack order") {
            let d = dir("undo2")
            let a = d.appendingPathComponent("a.txt"), b = d.appendingPathComponent("b.txt")
            let c = d.appendingPathComponent("c.txt")
            write("x", a)
            try? fm.moveItem(at: a, to: b)
            FileUndo.shared.record(.move([(from: a, to: b)]))
            try? fm.moveItem(at: b, to: c)
            FileUndo.shared.record(.move([(from: b, to: c)]))
            let depth = FileUndo.shared.undoStack.count

            // Second undo arrives while the first is in flight: it must wait and
            // then take the NEXT op (c→b, then b→a) — interleaved they'd fail.
            T.expect(FileUndo.shared.undo(), "first undo accepted")
            T.expect(FileUndo.shared.undo(), "second undo queued behind it")
            // …and a redo queued behind both sees the redo stack they produce.
            T.expect(FileUndo.shared.redo(), "redo queued behind the undos")
            var idle = false
            Task { @MainActor in await FileUndo.shared.waitUntilIdle(); idle = true }
            pump { idle }
            T.expect(idle, "waitUntilIdle resumes once the queue drained")
            T.expect(exists(b) && !exists(a) && !exists(c), "undo, undo, redo → the file rests at b")
            T.equal(FileUndo.shared.undoStack.count, depth - 1, "one op back on the undo stack")
            undoAndSettle()
            T.expect(exists(a), "a last undo brings it home")
        }

        // MARK: 2 — a rename can't leave its folder

        T.group("FileNameRules: one path component, never a path") {
            T.equal(FileNameRules.validated("  report.txt \n"), .success("report.txt"), "trimmed and accepted")
            T.equal(FileNameRules.validated("   "), .failure(.empty), "blank")
            T.equal(FileNameRules.validated("."), .failure(.dotSegment), "the folder itself")
            T.equal(FileNameRules.validated(".."), .failure(.dotSegment), "the parent")
            T.equal(FileNameRules.validated("../x"), .failure(.containsSlash), "parent traversal")
            T.equal(FileNameRules.validated("sub/x"), .failure(.containsSlash), "subfolder path")
            T.equal(FileNameRules.validated("/etc/passwd"), .failure(.containsSlash), "absolute path")
            T.equal(FileNameRules.validated("a\0b"), .failure(.containsNUL), "embedded NUL")
            T.equal(FileNameRules.validated("..hidden"), .success("..hidden"), "dots inside a real name are fine")
            T.equal(FileNameRules.validated("12:30 notes"), .success("12:30 notes"), "':' is a legal POSIX byte")
        }

        T.group("rename refuses names that would move the file elsewhere") {
            let d = dir("rn")
            let sub = dir("rn/sub")
            let f = d.appendingPathComponent("f.txt")
            write("keep", f)
            guard let item = FileItem(url: f) else { T.expect(false, "fixture item"); return }
            let depth = FileUndo.shared.undoStack.count
            let alerts = capturingAlerts {
                T.isNil(FileOperations.rename(item, to: "../escaped.txt"), "'../x' is refused")
                T.isNil(FileOperations.rename(item, to: "sub/inside.txt"), "'sub/x' is refused")
                T.isNil(FileOperations.rename(item, to: ".."), "'..' is refused")
            }
            T.equal(alerts.count, 3, "each refusal tells the user why")
            T.equal(read(f), "keep", "the file never left its folder")
            T.expect(!exists(base.appendingPathComponent("escaped.txt")), "nothing appeared in the parent")
            T.expect(!exists(sub.appendingPathComponent("inside.txt")), "nothing appeared in the subfolder")
            T.equal(FileUndo.shared.undoStack.count, depth, "refused renames record no undo")
        }

        // MARK: 3 — batch rename: off-main, one alert, one undo

        T.group("batch rename reports every failure in ONE alert and records ONE undo") {
            let d = dir("batch")
            let names = ["a1.txt", "a2.txt", "a3.txt", "ok.txt"]
            names.forEach { write($0, d.appendingPathComponent($0)) }
            write("taken", d.appendingPathComponent("taken.txt"))
            let requests = [
                FileOperations.RenameRequest(url: d.appendingPathComponent("a1.txt"), newName: "taken.txt"),
                .init(url: d.appendingPathComponent("a2.txt"), newName: "taken.txt"),
                .init(url: d.appendingPathComponent("a3.txt"), newName: "x/y.txt"),
                .init(url: d.appendingPathComponent("ok.txt"), newName: "fine.txt"),
            ]
            let depth = FileUndo.shared.undoStack.count
            var outcomes: [FileOperations.RenameOutcome]?
            let alerts = capturingAlerts {
                FileOperations.renameBatch(requests) { outcomes = $0 }
                T.isNil(outcomes, "the batch does not run inside the call (off-main)")
                pump { outcomes != nil }
            }
            T.equal(alerts.count, 1, "three failures → one alert, not three")
            T.equal(alerts.first?.failures.count, 3, "…listing all three")
            T.equal(outcomes?.last, .renamed(d.appendingPathComponent("fine.txt")), "the valid rename went through")
            T.equal(read(d.appendingPathComponent("taken.txt")), "taken", "a collision never overwrites")
            T.expect(exists(d.appendingPathComponent("a3.txt")), "the '/' name left its file in place")
            T.equal(FileUndo.shared.undoStack.count, depth + 1, "one coalesced undo for the batch")
            undoAndSettle()
            T.expect(exists(d.appendingPathComponent("ok.txt")), "undo reverts the batch")
        }

        T.group("performRenames(avoidCollisions:) keeps both, and still validates") {
            let d = dir("uniq")
            write("1", d.appendingPathComponent("one.txt"))
            write("2", d.appendingPathComponent("two.txt"))
            write("3", d.appendingPathComponent("three.txt"))
            let out = FileOperations.performRenames([
                .init(url: d.appendingPathComponent("one.txt"), newName: "same.txt"),
                .init(url: d.appendingPathComponent("two.txt"), newName: "same.txt"),
                .init(url: d.appendingPathComponent("three.txt"), newName: "../same.txt"),
            ], avoidCollisions: true)
            T.equal(out[0], .renamed(d.appendingPathComponent("same.txt")), "first takes the name")
            T.equal(out[1], .renamed(d.appendingPathComponent("same 1.txt")), "second is uniquified, not failed")
            if case .failed = out[2] { T.expect(true, "a path-like name is refused") }
            else { T.expect(false, "expected '../same.txt' to be refused, got \(out[2])") }
            T.expect(!exists(base.appendingPathComponent("same.txt")), "nothing escaped to the parent")
        }

        // MARK: 4 — partial folder copies

        T.group("a failed folder copy leaves no partial destination — and never removes a pre-existing one") {
            let src = dir("part/src")
            for i in 0..<6 { write("d\(i)", src.appendingPathComponent("f\(i).txt")) }
            let locked = src.appendingPathComponent("f3.txt")
            try? fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }
            if canDenyRead {
                let dest = base.appendingPathComponent("part/dest")
                T.notNil(FileTransfer.copyItemRemovingPartial(from: src, to: dest), "the copy fails on the unreadable child")
                T.expect(!FileTransfer.entryExists(dest), "the half-copied tree is removed")

                // ⌘D shares the helper: no "src copy" husk either.
                let made = FileOperations.performDuplicate([src])
                T.equal(made.created.count, 0, "duplicate reports the failure")
                T.expect(!exists(base.appendingPathComponent("part/src copy")), "no partial 'src copy' left behind")
            }
            let occupied = dir("part/occupied")
            write("mine", occupied.appendingPathComponent("keep.txt"))
            T.notNil(FileTransfer.copyItemRemovingPartial(from: src, to: occupied), "copy onto an occupied name fails")
            T.equal(read(occupied.appendingPathComponent("keep.txt")), "mine", "the pre-existing folder is untouched")
        }

        T.group("expanded folder copy: root metadata is carried over") {
            let src = dir("meta/tagged")
            for i in 0..<20 { write("d\(i)", src.appendingPathComponent("f\(i).txt")) }
            _ = "red".withCString { setxattr(src.path, "com.anf.test.tag", $0, 3, 0, 0) }
            let stamp = Date(timeIntervalSince1970: 1_000_000_000)
            try? fm.setAttributes([.posixPermissions: 0o750, .modificationDate: stamp], ofItemAtPath: src.path)
            let destDir = dir("meta/out")
            var finished = false
            FileTransfer.shared.transfer([src], into: destDir, move: false) { finished = true }
            pump { finished }
            let root = destDir.appendingPathComponent("tagged")
            T.equal((try? fm.contentsOfDirectory(atPath: root.path))?.count, 20, "all children copied")
            T.equal(getxattr(root.path, "com.anf.test.tag", nil, 0, 0, 0), 3, "the root's xattr (tags live here) came along")
            let attrs = try? fm.attributesOfItem(atPath: root.path)
            T.equal((attrs?[.posixPermissions] as? NSNumber)?.intValue, 0o750, "the root's permissions came along")
            T.equal(attrs?[.modificationDate] as? Date, stamp, "the root's modification date came along")
        }

        T.group("expanded folder copy that fails midway is reported as incomplete and stays undoable") {
            guard canDenyRead else { return }
            let src = dir("inc/big")
            for i in 0..<20 { write("d\(i)", src.appendingPathComponent("f\(i).txt")) }
            let locked = src.appendingPathComponent("f7.txt")
            try? fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }
            let destDir = dir("inc/out")
            var finished = false
            let alerts = capturingAlerts {
                FileTransfer.shared.transfer([src], into: destDir, move: false) { finished = true }
                pump { finished }
            }
            let root = destDir.appendingPathComponent("big")
            T.equal((try? fm.contentsOfDirectory(atPath: root.path))?.count, 19, "the readable children were kept")
            let note = FileTransfer.incompleteFolderNote(name: "big", copied: 19, total: 20)
            T.expect(alerts.contains { $0.failures.contains(note) }, "the alert says the folder is incomplete")
            if case .created(let urls)? = FileUndo.shared.undoStack.last {
                T.equal(urls.map(\.lastPathComponent), ["big"], "undo targets the incomplete folder as one unit")
            } else {
                T.expect(false, "the incomplete folder is recorded for undo")
            }
        }

        // MARK: 5 — per-job transfer state

        T.group("FileTransfer jobs: Cancel reaches every running job, and only those") {
            let ft = FileTransfer.shared
            pump(seconds: 5) { ft.activeJobCount == 0 }
            T.equal(ft.activeJobCount, 0, "no job left over from earlier groups")
            let first = ft.beginJob(label: "first")
            let second = ft.beginJob(label: "second")
            T.equal(ft.activeJobCount, 2, "both jobs are tracked")
            T.expect(!ft.isActive, "no HUD inside the grace period")
            pump(seconds: 3) { ft.isActive && ft.label != "first" }
            T.expect(ft.isActive, "the HUD shows once a job outlives the grace period")
            T.expect(ft.label != "first" && ft.label != "second", "two jobs → an aggregate label")
            ft.setFraction(1, for: first)
            T.equal(ft.fraction, 0.5, "progress is the mean of the running jobs")

            ft.endJob(first)
            T.expect(ft.isActive, "the first job finishing does NOT hide the HUD over the second")
            T.equal(ft.label, "second", "one job left → its own label")
            T.equal(ft.fraction, 0, "…and its own progress")

            ft.cancel()
            T.expect(second.isCancelled, "Cancel reaches the job still running")
            T.expect(!first.isCancelled, "a job that had already finished is not marked cancelled")
            let third = ft.beginJob(label: "third")
            T.expect(!third.isCancelled, "a job started after the Cancel is not cancelled by it")
            ft.endJob(second)
            ft.endJob(third)
            T.expect(!ft.isActive, "HUD hides when the last job ends")
            ft.setFraction(0.9, for: second)
            T.equal(ft.fraction, 0, "a late progress push from an ended job moves nothing")
        }

        T.group("Cancel reaches BOTH of two jobs started back to back") {
            let ft = FileTransfer.shared
            let a = ft.beginJob(label: "a"), b = ft.beginJob(label: "b")
            ft.cancel()
            T.expect(a.isCancelled && b.isCancelled, "the older job's flag wasn't orphaned by the newer one")
            ft.endJob(a); ft.endJob(b)
        }

        // MARK: 6 — trash fallback pairs by identity, not by name

        T.group("locateTrashed finds the file that was trashed, not an older namesake") {
            let trash = dir("faketrash")
            let home = dir("home")
            write("thrown away last year", trash.appendingPathComponent("doc.txt"))
            let doc = home.appendingPathComponent("doc.txt")
            write("just trashed", doc)
            let identity = FileOperations.FileIdentity(of: doc)
            T.notNil(identity, "identity is captured before trashing")
            // The Trash already holds a doc.txt, so the arrival gets renamed.
            let arrived = trash.appendingPathComponent("doc 14.32.05.txt")
            try? fm.moveItem(at: doc, to: arrived)
            let found = FileOperations.locateTrashed(identity, in: [trash])
            T.equal(found?.lastPathComponent, arrived.lastPathComponent, "the renamed arrival is paired")
            T.equal(found.flatMap(read), "just trashed", "…with the right content")

            // Not provably ours → no pairing at all (never the same-named older file).
            try? fm.removeItem(at: arrived)
            T.isNil(FileOperations.locateTrashed(identity, in: [trash]), "no identity match → untracked")
            T.isNil(FileOperations.locateTrashed(nil, in: [trash]), "no identity captured → untracked")
        }

        // MARK: 7 — tab index bookkeeping

        T.group("closing a tab LEFT of the active one keeps the same tab active") {
            let a = dir("ta"), b = dir("tb"), c = dir("tc"), elsewhere = dir("tx")
            let pane = PaneModel(start: a)
            pane.newTab(at: b)
            pane.newTab(at: c)                      // [a, b, c], c active
            let active = pane.current
            pane.closeTab(0)
            T.expect(pane.current === active, "still on c after closing a")
            T.equal(pane.activeIndex, 1, "its index followed it left")
            pane.closeTab(0)
            T.expect(pane.current === active, "…and after closing b")
            T.equal(pane.activeIndex, 0, "index 0 now")

            // Renumbering is not a tab switch: a pinned tab the user is browsing
            // in must not be snapped back to its lock by a neighbour closing.
            let p2 = PaneModel(start: a)
            p2.newTab(at: b)                        // [a, b], b active
            p2.current.toggleLock()                 // pin to b
            p2.current.navigate(to: elsewhere)      // browse away inside the pinned tab
            p2.closeTab(0)
            T.equal(p2.current.currentURL.standardizedFileURL.path, elsewhere.standardizedFileURL.path,
                    "closing a neighbour doesn't yank the pinned tab back to its lock")

            let p3 = PaneModel(start: a)
            p3.newTab(at: b)
            p3.newTab(at: c)
            p3.select(1)                            // b active
            let keep = p3.current
            p3.closeTab(2)
            T.expect(p3.current === keep, "closing a tab to the RIGHT leaves the active tab alone")
            p3.moveTab(from: 0, to: 1)
            T.expect(p3.current === keep, "drag-reordering keeps the same tab active")
        }

        // MARK: 8–10 — saved window state

        let stateKey = "anf.workspace.v1", pinKey = "anf.pinSnapshots.v1"
        let backups = [stateKey, pinKey].map { ($0, UserDefaults.standard.data(forKey: $0)) }
        defer {
            for (key, data) in backups {
                if let data { UserDefaults.standard.set(data, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        func cleanSlate() {
            UserDefaults.standard.removeObject(forKey: stateKey)
            UserDefaults.standard.removeObject(forKey: pinKey)
        }

        T.group("corrupt saved state: negative indices are clamped, not used") {
            cleanSlate()
            let d = dir("corrupt")
            let json: [String: Any] = [
                "layout": "dual", "activePane": -3, "sidebarVisible": true, "inspectorVisible": false,
                "panes": [
                    ["tabs": [["path": d.path, "viewMode": "list"]], "activeIndex": -5],
                    ["tabs": [["path": d.path, "viewMode": "list"]], "activeIndex": 99],
                ],
            ]
            UserDefaults.standard.set(try? JSONSerialization.data(withJSONObject: json), forKey: stateKey)
            let ws = WorkspaceModel()               // trapped on panes[-1] before the clamp
            T.expect(ws.layout == .dual, "the rest of the state still restores")
            T.equal(ws.activePane, 0, "a negative active pane clamps to 0")
            T.equal(ws.panes[0].activeIndex, 0, "a negative active tab clamps to 0")
            T.equal(ws.panes[1].activeIndex, 0, "an oversized active tab clamps to the last tab")
            T.equal(ws.active.currentURL.standardizedFileURL.path, d.standardizedFileURL.path,
                    "the active tab is reachable")

            ws.applySnapshot(ViewSnapshot(layout: "dual", activePane: -7, splitRatioH: 0.5, splitRatioV: 0.5,
                                          panes: [.init(tabs: [.init(path: d.path, viewMode: "list")], activeIndex: -2)]))
            T.equal(ws.activePane, 0, "a corrupt Workspace snapshot is clamped the same way")
            T.equal(ws.panes[0].activeIndex, 0, "…including its tab index")
            T.equal(clampedIndex(-1, count: 4), 0, "clamp: below range")
            T.equal(clampedIndex(9, count: 4), 3, "clamp: above range")
            T.equal(clampedIndex(2, count: 4), 2, "clamp: in range")
        }

        T.group("TabLocation: remote and virtual tabs keep their scheme") {
            let local = URL(fileURLWithPath: "/Users/me/Docs")
            T.equal(TabLocation.persisted(local), "/Users/me/Docs", "a local folder is still a plain path")
            T.equal(TabLocation.url(from: "/etc"), URL(fileURLWithPath: "/etc"), "an old-style path decodes as local")
            let sftp = URL(string: "sftp://build-host/etc")!
            T.equal(TabLocation.persisted(sftp), "sftp://build-host/etc", "a remote tab stores its full URL")
            let back = TabLocation.url(from: TabLocation.persisted(sftp))
            T.equal(back, sftp, "…and reads back as the same remote location")
            T.expect(!back.isFileURL, "sftp://host/etc does NOT come back as the local /etc")
            let ftp = URL(string: "ftps://user@files.example.com:2121/pub/a%20b")!
            T.equal(TabLocation.url(from: TabLocation.persisted(ftp)), ftp, "ftp(s) with user/port/escapes round-trips")
            T.expect(TabLocation.isLocalPath("/Volumes/nas/x") && !TabLocation.isLocalPath("sftp://h/x"),
                     "only local paths are probed on disk")
        }

        T.group("a virtual tab survives save → restore as itself") {
            cleanSlate()
            let ws = WorkspaceModel()
            ws.active.navigate(to: BrowserModel.recentsURL)
            ws.save()
            let ws2 = WorkspaceModel()
            T.equal(ws2.active.currentURL, BrowserModel.recentsURL,
                    "anf://recents reopens as Recents, not as a local path")
        }

        T.group("pin split memory is shared: one window's save can't erase another's pin") {
            cleanSlate()
            let a = dir("pinA"), b = dir("pinB"), c = dir("pinC")
            let win1 = WorkspaceModel(), win2 = WorkspaceModel()   // both loaded an empty pin memory
            win1.openPinned(a)
            win1.setLayout(.dual)
            win1.panes[1].current.navigate(to: c)
            win1.save()
            win2.openPinned(b)
            win2.setLayout(.dual)
            win2.save()
            // Window 1 saves again (a tab change, a divider drag…): with per-window
            // copies its stale dictionary — which never saw pin B — overwrote B.
            win1.save()
            T.notNil(PinSnapshotStore.snapshot(for: b.standardizedFileURL.path), "window 2's pin B is still remembered")
            T.notNil(PinSnapshotStore.snapshot(for: a.standardizedFileURL.path), "window 1's pin A is remembered too")
            // …and a third window sees both without a relaunch.
            let win3 = WorkspaceModel()
            win3.setLayout(.single)
            win3.openPinned(a)
            T.expect(win3.layout == .dual, "another window restores pin A's split from the shared memory")
        }
    }
}
