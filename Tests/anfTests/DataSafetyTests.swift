import AppKit
@testable import anf

/// Regressions from the stability audit: paths where a file operation or a
/// shortcut could destroy the wrong data, plus two index-out-of-range traps.
func runDataSafetyTests() {
    MainActor.assumeIsolated {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("anfsafe-\(UUID().uuidString)")
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        func pump(seconds: TimeInterval = 15, until done: () -> Bool) {
            let deadline = Date().addingTimeInterval(seconds)
            while !done() && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
        func write(_ text: String, _ url: URL) {
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
        func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

        T.group("copyFileCancellable never deletes a destination it did not create") {
            let from = base.appendingPathComponent("new.txt")
            let existing = base.appendingPathComponent("existing.txt")
            write("new", from); write("precious", existing)
            let outcome = FileTransfer.copyFileCancellable(from: from, to: existing,
                                                           cancel: CancelFlag()) { _ in }
            if case .failed = outcome { T.expect(true, "copy onto an occupied path fails") }
            else { T.expect(false, "expected .failed copying onto an existing file, got \(outcome)") }
            T.equal(read(existing), "precious", "the pre-existing file survives the failed copy")
        }

        T.group("isSameOrInside: a folder can't go into itself or its subtree") {
            let a = URL(fileURLWithPath: "/x/a")
            T.expect(FileTransfer.isSameOrInside(URL(fileURLWithPath: "/x/a"), of: a), "itself")
            T.expect(FileTransfer.isSameOrInside(URL(fileURLWithPath: "/x/a/b/c"), of: a), "descendant")
            T.expect(FileTransfer.isSameOrInside(URL(fileURLWithPath: "/x/a/b/../b"), of: a), "non-standardized descendant")
            T.expect(!FileTransfer.isSameOrInside(URL(fileURLWithPath: "/x/ab"), of: a), "name-prefix sibling is not inside")
            T.expect(!FileTransfer.isSameOrInside(URL(fileURLWithPath: "/x"), of: a), "parent is not inside")
        }

        T.group("transfer refuses to paste a folder into its own subfolder") {
            let a = base.appendingPathComponent("A")
            let b = a.appendingPathComponent("B")
            try? fm.createDirectory(at: b, withIntermediateDirectories: true)
            write("f", a.appendingPathComponent("f.txt"))
            var finished = false
            FileTransfer.shared.transfer([a], into: b, move: false) { finished = true }
            pump { finished }
            T.expect(finished, "transfer completed")
            T.equal((try? fm.contentsOfDirectory(atPath: b.path)) ?? ["?"], [],
                    "nothing was nested inside A/B")
        }

        T.group("planSkipping drops sources whose victim could not be trashed") {
            let plan: [(src: URL, dest: URL)] = [
                (URL(fileURLWithPath: "/s/a"), URL(fileURLWithPath: "/d/a")),
                (URL(fileURLWithPath: "/s/b"), URL(fileURLWithPath: "/d/b")),
            ]
            let kept = FileTransfer.planSkipping(destinations: ["/d/a"], in: plan)
            T.equal(kept.map(\.dest.path), ["/d/b"], "only the unoccupied destination stays planned")
            T.equal(FileTransfer.planSkipping(destinations: [], in: plan).count, 2, "nothing to skip → plan unchanged")
        }

        T.group("restoreUnreplacedVictims puts back victims whose slot stayed empty") {
            let dest = base.appendingPathComponent("victims")
            let trash = base.appendingPathComponent("faketrash")
            for d in [dest, trash] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
            // "replaced": its replacement arrived. "orphan": the copy never ran.
            write("replacement", dest.appendingPathComponent("replaced.txt"))
            write("old-replaced", trash.appendingPathComponent("replaced.txt"))
            write("old-orphan", trash.appendingPathComponent("orphan.txt"))
            let pairs = [
                (original: dest.appendingPathComponent("replaced.txt"), trashed: trash.appendingPathComponent("replaced.txt")),
                (original: dest.appendingPathComponent("orphan.txt"), trashed: trash.appendingPathComponent("orphan.txt")),
            ]
            let still = FileTransfer.restoreUnreplacedVictims(pairs)
            T.equal(still.map(\.original.lastPathComponent), ["replaced.txt"],
                    "only the genuinely replaced victim stays in the Trash")
            T.equal(read(dest.appendingPathComponent("orphan.txt")), "old-orphan", "the orphaned victim is back in place")
            T.equal(read(dest.appendingPathComponent("replaced.txt")), "replacement", "the arrived replacement is untouched")
        }

        T.group("zip arguments keep dash-leading names as paths") {
            let args = ArchiveService.zipArguments(dest: URL(fileURLWithPath: "/d/Archive.zip"),
                                                   names: ["-m", "b.txt"])
            T.equal(args, ["-r", "-q", "/d/Archive.zip", "./-m", "./b.txt"], "every name is ./-prefixed")
        }

        T.group("compressing a selection with a file named -m keeps the originals") {
            let dir = base.appendingPathComponent("zipdir")
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let dash = dir.appendingPathComponent("-m"), other = dir.appendingPathComponent("b.txt")
            write("dash", dash); write("other", other)
            guard let i1 = FileItem(url: dash), let i2 = FileItem(url: other) else {
                T.expect(false, "fixture items"); return
            }
            var finished = false
            ArchiveService.compress([i1, i2]) { finished = true }
            pump { finished }
            T.expect(finished, "compress completed")
            T.expect(fm.fileExists(atPath: dir.appendingPathComponent("Archive.zip").path), "archive created")
            T.equal(read(dash), "dash", "the -m file is still there")
            T.equal(read(other), "other", "the other original was not moved into the archive")
        }

        T.group("shift+arrow after the listing shrank under the anchor does not trap") {
            let dir = base.appendingPathComponent("shrink")
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for i in 0..<10 { write("x", dir.appendingPathComponent(String(format: "f%02d.txt", i))) }
            let m = BrowserModel(start: dir)
            pump(seconds: 30) { m.fileItems.count == 10 }
            guard m.fileItems.count == 10 else { T.expect(false, "shrink fixture loaded"); return }
            m.viewMode = .list
            m.select(m.fileItems[8])
            for _ in 0..<6 { m.moveSelection(by: -1, extend: true) }   // anchor f08, cursor f02
            for i in 4..<10 { try? fm.removeItem(at: dir.appendingPathComponent(String(format: "f%02d.txt", i))) }
            m.reload(preserveSelection: true)
            pump(seconds: 30) { !m.isLoading && m.fileItems.count == 4 }
            T.equal(m.fileItems.count, 4, "listing shrank below the old anchor")
            m.moveSelection(by: -1, extend: true)                      // trapped on items[lo...hi]
            T.expect(!m.selectedItems.isEmpty, "selection still extends after the shrink")
        }

        T.group("Quick Look data source tolerates a stale index") {
            let urls = [URL(fileURLWithPath: "/a"), URL(fileURLWithPath: "/b")]
            T.equal(KeyboardController.previewItem(at: 1, in: urls), urls[1], "in-range index resolves")
            T.isNil(KeyboardController.previewItem(at: 2, in: urls), "index past the shrunken selection → nil")
            T.isNil(KeyboardController.previewItem(at: -1, in: urls), "negative index → nil")
            T.isNil(KeyboardController.previewItem(at: 0, in: []), "empty selection → nil")
        }

        T.group("shortcut target: key window, else MAIN — never an unrelated window") {
            func win() -> NSWindow {
                let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                                 styleMask: [.titled], backing: .buffered, defer: true)
                w.isReleasedWhenClosed = false
                return w
            }
            let first = win(), second = win(), panel = win()   // panel: unregistered
            let registry: [ObjectIdentifier: String] = [ObjectIdentifier(first): "first",
                                                        ObjectIdentifier(second): "second"]
            let lookup: (NSWindow) -> String? = { registry[ObjectIdentifier($0)] }
            T.equal(WindowRegistry.target(key: second, main: first, lookup: lookup), "second", "a registered key window wins")
            T.equal(WindowRegistry.target(key: panel, main: second, lookup: lookup), "second",
                    "an auxiliary panel being key falls back to the MAIN window")
            T.isNil(WindowRegistry.target(key: panel, main: nil, lookup: lookup), "no registered window → nil")
        }

        T.group("auxiliary panels own their keys; only the preview popup drives the browser") {
            let p = EscPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                             styleMask: [.titled], backing: .buffered, defer: true)
            p.isReleasedWhenClosed = false
            T.expect(!p.drivesBrowserKeys, "an EscPanel does not forward browser shortcuts by default")
        }

        T.group("vault: OS metadata is not 'unprotected' user content") {
            T.expect(VaultService.isSystemMetadata("sub/.DS_Store"), ".DS_Store is bookkeeping")
            T.expect(VaultService.isSystemMetadata("sub/._photo.jpg"), "AppleDouble sidecar is bookkeeping")
            T.expect(VaultService.isSystemMetadata("\"sub dir/.DS_Store\""), "git-quoted path is unwrapped")
            T.expect(!VaultService.isSystemMetadata("node_modules/"), "an ignored folder is real content")
            T.expect(!VaultService.isSystemMetadata("notes/secret.env"), "an ignored file is real content")
        }

        T.group("a case-only rename is the same file, not a collision") {
            let dir = base.appendingPathComponent("caseonly")
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let source = dir.appendingPathComponent("report.pdf")
            write("x", source)
            // Only meaningful where the volume folds case (the macOS default).
            if fm.fileExists(atPath: dir.appendingPathComponent("Report.pdf").path) {
                T.equal(FileOperations.uniqueName(in: dir, fileName: "Report.pdf", excluding: source),
                        "Report.pdf", "re-casing a file keeps the requested name")
            }
            write("y", dir.appendingPathComponent("other.pdf"))
            T.equal(FileOperations.uniqueName(in: dir, fileName: "other.pdf", excluding: source),
                    "other 1.pdf", "a real collision still gets a counter")
        }

        T.group("a stall holds the listing only for the folder it was read from") {
            let nas = URL(fileURLWithPath: "/Volumes/nas/share")
            T.expect(BrowserModel.stallKeepsListing(listed: nas, current: nas), "blip while inside the folder → keep rows")
            T.expect(BrowserModel.stallKeepsListing(listed: URL(fileURLWithPath: "/Volumes/nas/share/"), current: nas),
                     "trailing slash is the same folder")
            T.expect(!BrowserModel.stallKeepsListing(listed: URL(fileURLWithPath: "/Users/me/Documents"), current: nas),
                     "navigated INTO a stalled volume → previous folder's rows are dropped")
            T.expect(!BrowserModel.stallKeepsListing(listed: nil, current: nas), "no local listing yet → nothing to hold")
        }
    }
}
