import AppKit
import Foundation
@testable import anf

/// Regression guards for the view-layer stability audit: previews that read or
/// ran more than they showed, main-thread work that scaled with folder size,
/// caches bounded by count only, and sidebar arrow keys that "activated" rows
/// with side effects. Each group pins the pure decision behind one fix.
func runViewStabilityTests() {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("anf-viewstab-\(UUID().uuidString)")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    T.group("BoundedFileRead: never returns more than the cap") {
        let big = dir.appendingPathComponent("big.log")
        try Data(repeating: 0x61, count: 10_000).write(to: big)
        let cut = BoundedFileRead.read(big, cap: 4_096)
        T.equal(cut?.data.count ?? -1, 4_096, "over-cap file is cut at the cap")
        T.expect(cut?.truncated == true, "over-cap file reports truncated")

        let exact = BoundedFileRead.read(big, cap: 10_000)
        T.equal(exact?.data.count ?? -1, 10_000, "file exactly at the cap is read whole")
        T.expect(exact?.truncated == false, "exactly-cap file is NOT truncated")

        let small = BoundedFileRead.read(big, cap: 1_000_000)
        T.equal(small?.data.count ?? -1, 10_000, "under-cap file is read whole")
        T.expect(small?.truncated == false, "under-cap file is not truncated")

        T.isNil(BoundedFileRead.read(dir.appendingPathComponent("missing.txt"), cap: 10),
                "unreadable file → nil")
        T.isNil(BoundedFileRead.read(big, cap: 4_096, isCancelled: { true }),
                "cancelled read → nil (no partial preview)")

        // A sparse 512 MB file: the old `Data(contentsOf:)` + prefix path would
        // have to materialize it off an external volume; the bounded read must
        // touch only the first cap bytes regardless of the file's size.
        let huge = dir.appendingPathComponent("huge.log")
        fm.createFile(atPath: huge.path, contents: Data("head".utf8))
        if let h = try? FileHandle(forWritingTo: huge) {
            try h.truncate(atOffset: 512 * 1024 * 1024)
            try h.close()
        }
        let clock = ContinuousClock()
        let t0 = clock.now
        let head = BoundedFileRead.read(huge, cap: 512 * 1024)
        let took = clock.now - t0
        T.equal(head?.data.count ?? -1, 512 * 1024, "huge file: exactly cap bytes read")
        T.expect(head?.truncated == true, "huge file: truncated")
        T.expect(head?.data.prefix(4) == Data("head".utf8), "huge file: it is the HEAD that is read")
        T.expect(took < .seconds(2), "huge file: bounded read is fast (\(took))")
    }

    T.group("BoundedFileRead: a multi-byte char cut at the cap doesn't garble the tail") {
        let url = dir.appendingPathComponent("korean.txt")
        try Data(String(repeating: "가", count: 500).utf8).write(to: url)   // 3 bytes each
        for extra in 1...2 {
            let read = BoundedFileRead.read(url, cap: 300 + extra)   // cut mid-character
            let s = TextDecoding.string(from: read?.data ?? Data())
            T.equal(s, String(repeating: "가", count: 100),
                    "cap cutting \(extra) byte(s) into a char drops only that char")
        }
    }

    T.group("PreviewPacing: lone selection is instant, a burst settles first") {
        T.equal(PreviewPacing.delay(sinceLastRequest: 5), 0, "lone selection → no delay")
        T.equal(PreviewPacing.delay(sinceLastRequest: PreviewPacing.burstWindow), 0, "boundary → no delay")
        T.equal(PreviewPacing.delay(sinceLastRequest: 0.03), PreviewPacing.settle,
                "held arrow key (30ms repeat) → debounced")
    }

    T.group("PreviewWork: cancelled work is skipped, live work returns") {
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var ran = false, result: Int??
            func markRan() { lock.lock(); ran = true; lock.unlock() }
            func set(_ r: Int?) { lock.lock(); result = .some(r); lock.unlock() }
            var didRun: Bool { lock.lock(); defer { lock.unlock() }; return ran }
            var value: Int?? { lock.lock(); defer { lock.unlock() }; return result }
        }
        func wait(_ sem: DispatchSemaphore) -> Bool { sem.wait(timeout: .now() + 10) == .success }

        let live = Box(); let liveDone = DispatchSemaphore(value: 0)
        Task.detached {
            live.set(await PreviewWork.perform { _ in live.markRan(); return 42 })
            liveDone.signal()
        }
        T.expect(wait(liveDone), "uncancelled work completes")
        T.expect(live.value == .some(42), "uncancelled work returns its value")

        // Cancelled before it starts: the body (an OCR pass / unzip in real
        // use) must never run, and the caller gets nil instead of a result.
        let dead = Box(); let deadDone = DispatchSemaphore(value: 0)
        let task = Task.detached {
            while !Task.isCancelled { await Task.yield() }   // hold until cancel() lands
            dead.set(await PreviewWork.perform { _ in dead.markRan(); return 7 })
            deadDone.signal()
        }
        task.cancel()
        T.expect(wait(deadDone), "cancelled work still resumes its caller")
        T.expect(!dead.didRun, "cancelled-before-start work never runs")
        T.expect(dead.value == .some(nil), "cancelled work yields nil, not a stale result")

        // Cancelled while running: the flag flips so the body can stop early,
        // and whatever it returns is discarded.
        let mid = Box(); let midDone = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        let running = Task.detached {
            mid.set(await PreviewWork.perform { cancel in
                started.signal()
                let deadline = Date().addingTimeInterval(10)
                while !cancel.isSet, Date() < deadline { usleep(2_000) }
                if cancel.isSet { mid.markRan() }
                return 1
            })
            midDone.signal()
        }
        T.expect(wait(started), "work started")
        running.cancel()
        T.expect(wait(midDone), "cancelled running work resumes its caller")
        T.expect(mid.didRun, "running work observes the cancel flag")
        T.expect(mid.value == .some(nil), "result of cancelled running work is discarded")
    }

    T.group("DocumentTextCache: a cancelled extraction is not cached as empty") {
        let url = dir.appendingPathComponent("cancel.pdf")
        guard writeStabilityPDF(to: url, text: "cancel me later") else {
            T.expect(false, "test PDF written"); return
        }
        let cancelled = CancelFlag(); cancelled.set()
        T.isNil(DocumentTextCache.shared.text(for: url, cancel: cancelled),
                "cancelled extraction returns nil")
        T.expect(DocumentTextCache.shared.text(for: url)?.contains("cancel me") == true,
                 "the next (live) lookup extracts for real instead of hitting a cached empty")
    }

    T.group("ListDiff: animated diff is bounded by absolute change count") {
        let ids = (0..<26_000).map { URL(fileURLWithPath: "/kr/file-\($0)") }
        T.expect(ListDiff.strategy(old: ids, new: Array(ids.dropLast(10_000))) == .reload,
                 "trashing 10k of 26k (>50% common) must NOT reach Myers")
        let kept = ids.enumerated().filter { $0.offset % 13 < 7 }.map(\.element)   // 14k survivors
        T.expect(kept.count * 2 > ids.count, "fixture: filter keeps >50%")
        T.expect(ListDiff.strategy(old: ids, new: kept) == .reload,
                 "filter keeping 14k of 26k → reload")
        T.expect(ListDiff.strategy(old: kept, new: ids) == .reload,
                 "clearing that filter (12k inserts) → reload")

        let cap = ListDiff.maxAnimatedChanges
        T.expect(ListDiff.strategy(old: ids, new: Array(ids.dropFirst(cap))) == .incremental,
                 "\(cap) removals still animate")
        T.expect(ListDiff.strategy(old: ids, new: Array(ids.dropFirst(cap + 1))) == .reload,
                 "\(cap + 1) removals → reload")

        // Rename = one removal + one insert.
        var renamed = ids; renamed[5] = URL(fileURLWithPath: "/kr/renamed")
        T.expect(ListDiff.strategy(old: ids, new: renamed) == .incremental, "rename animates")

        // Tiny membership change riding on a full reorder: change count is 1,
        // but Myers would see an edit distance ≈ 2N.
        var flipped = Array(ids.reversed()); flipped.append(URL(fileURLWithPath: "/kr/new"))
        T.expect(ListDiff.strategy(old: ids, new: flipped) == .reload,
                 "sort flip + one new file → reload, not a 52k-edit diff")

        // And the decision plus the diff it admits both stay cheap.
        let clock = ContinuousClock()
        let t0 = clock.now
        let trimmed = Array(ids.dropFirst(cap))
        if ListDiff.strategy(old: ids, new: trimmed) == .incremental {
            _ = trimmed.difference(from: ids)
        }
        T.expect(clock.now - t0 < .milliseconds(500), "worst admitted diff is fast (\(clock.now - t0))")
    }

    T.group("List header sort mirrors the model") {
        MainActor.assumeIsolated {
            for key in SortKey.allCases {
                let d = FileListView.sortDescriptor(for: SortOrder(key: key, ascending: false))
                let expected: String
                switch key {
                case .name: expected = "name"
                case .dateModified: expected = "date"
                case .size: expected = "size"
                case .kind: expected = "kind"
                }
                T.equal(d.key ?? "", expected, "descriptor key for \(key)")
                T.expect(!d.ascending, "direction carried for \(key)")
            }
        }
    }

    T.group("Context menu: tag checkmarks only for small selections") {
        let cap = FileItemMenu.tagCheckmarkSelectionCap
        T.expect(FileItemMenu.showsTagCheckmarks(selectionCount: 1), "single file → read tags")
        T.expect(FileItemMenu.showsTagCheckmarks(selectionCount: cap), "at the cap → read tags")
        T.expect(!FileItemMenu.showsTagCheckmarks(selectionCount: cap + 1), "past the cap → skip")
        T.expect(!FileItemMenu.showsTagCheckmarks(selectionCount: 26_000),
                 "⌘A in a 26k folder must not do 26k synchronous tag reads")
    }

    T.group("Docx table: rendered rows are capped") {
        let small = DocxTableLimit.split(rowCount: 12)
        T.expect(small.shown == 12 && small.hidden == 0, "small table shown whole")
        let edge = DocxTableLimit.split(rowCount: DocxTableLimit.maxRows)
        T.expect(edge.hidden == 0, "table at the cap has no footer")
        let big = DocxTableLimit.split(rowCount: 5_000)
        T.equal(big.shown, DocxTableLimit.maxRows, "5,000-row table renders only the cap")
        T.equal(big.hidden, 5_000 - DocxTableLimit.maxRows, "…and reports the rest")
        let empty = DocxTableLimit.split(rowCount: 0)
        T.expect(empty.shown == 0 && empty.hidden == 0, "empty table")
    }

    T.group("ThumbnailWaitQueue: newest first, cancellable, bounded") {
        var q = ThumbnailWaitQueue<String>(maxPending: 3)
        T.isNil(q.push("a", id: 1), "push within bound drops nothing")
        T.isNil(q.push("b", id: 2), "push within bound drops nothing")
        T.isNil(q.push("c", id: 3), "push within bound drops nothing")
        T.equal(q.push("d", id: 4) ?? "", "a", "overflow drops the OLDEST request")
        T.equal(q.count, 3, "bounded")
        T.equal(q.remove(id: 3) ?? "", "c", "a cancelled request is withdrawn by id")
        T.isNil(q.remove(id: 3), "withdrawing twice is a no-op")
        T.isNil(q.remove(id: 1), "an already-dropped request can't be withdrawn")
        T.equal(q.popNewest() ?? "", "d", "most recent request is served first")
        T.equal(q.popNewest() ?? "", "b", "then the next most recent")
        T.isNil(q.popNewest(), "empty queue")
    }

    T.group("CostBoundedLRU: bounded by bytes as well as count") {
        var lru = CostBoundedLRU(maxCount: 100, maxCost: 1_000)
        T.expect(lru.insert("a", cost: 400).isEmpty, "fits")
        T.expect(lru.insert("b", cost: 400).isEmpty, "fits")
        T.equal(lru.insert("c", cost: 400), ["a"], "byte budget evicts the least recent, count aside")
        T.equal(lru.totalCost, 800, "cost tracked after eviction")

        lru.touch("b")   // b is now most recent; c is the eviction candidate
        T.equal(lru.insert("d", cost: 300), ["c"], "touch protects a recently used entry")

        T.equal(lru.insert("d", cost: 100), [], "replacing an entry re-costs it")
        T.equal(lru.totalCost, 500, "replacement doesn't double-count")

        // One oversized body stays (re-extracting it per lookup is worse) but
        // pushes everything else out.
        T.equal(Set(lru.insert("huge", cost: 50_000)), ["b", "d"], "oversized entry evicts the rest")
        T.equal(lru.count, 1, "…and is itself kept")
        T.equal(lru.insert("tiny", cost: 1), ["huge"], "next insert reclaims the oversized entry")

        var byCount = CostBoundedLRU(maxCount: 2, maxCost: .max)
        _ = byCount.insert("1", cost: 1); _ = byCount.insert("2", cost: 1)
        T.equal(byCount.insert("3", cost: 1), ["1"], "count bound still applies")
    }

    T.group("Sidebar: arrow keys only activate side-effect-free rows") {
        typealias Kind = SidebarViewController.Node.Kind
        func folder(_ url: URL) -> Kind {
            .folder(name: "x", symbol: "folder", url: url, removable: false, ejectable: false)
        }
        T.expect(SidebarViewController.arrowKeyActivates(folder(URL(fileURLWithPath: "/tmp"))),
                 "local folder → arrow navigates")
        T.expect(SidebarViewController.arrowKeyActivates(folder(URL(string: "anf://recents")!)),
                 "virtual location (Recents) → arrow navigates")
        T.expect(!SidebarViewController.arrowKeyActivates(folder(URL(string: "sftp://host/home")!)),
                 "remote-URL favorite would connect → Return/click only")
        T.expect(!SidebarViewController.arrowKeyActivates(folder(URL(string: "ftp://host/")!)),
                 "ftp favorite would connect → Return/click only")
        T.expect(!SidebarViewController.arrowKeyActivates(
                    .sshRow(SSHHost(alias: "prod", hostName: "10.0.0.1"), nil)),
                 "SSH host must not spawn a session per row passed")
        T.expect(!SidebarViewController.arrowKeyActivates(.header(.locations)),
                 "header is disclosure only")
    }

    T.group("Sidebar: selection prefers the row already under the cursor") {
        // Home appears in Favorites (row 2) and Locations (row 9).
        T.equal(SidebarViewController.selectionRow(current: 9, highlighted: [2, 9]) ?? -1, 9,
                "cursor on the second copy stays there (no snap-back loop)")
        T.equal(SidebarViewController.selectionRow(current: 2, highlighted: [2, 9]) ?? -1, 2,
                "cursor on the first copy stays there")
        T.equal(SidebarViewController.selectionRow(current: 5, highlighted: [2, 9]) ?? -1, 2,
                "cursor elsewhere → first matching row")
        T.equal(SidebarViewController.selectionRow(current: -1, highlighted: [4]) ?? -1, 4,
                "no selection yet → the matching row")
        T.isNil(SidebarViewController.selectionRow(current: 3, highlighted: []),
                "nothing represents the active location → clear the selection")
    }
}

/// One page of text as a real PDF (DocumentTextTests keeps its own private copy).
private func writeStabilityPDF(to url: URL, text: String) -> Bool {
    var box = CGRect(x: 0, y: 0, width: 400, height: 200)
    guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else { return false }
    ctx.beginPDFPage(nil)
    let line = CTLineCreateWithAttributedString(NSAttributedString(
        string: text, attributes: [.font: NSFont.systemFont(ofSize: 16)]))
    ctx.textPosition = CGPoint(x: 20, y: 100)
    CTLineDraw(line, ctx)
    ctx.endPDFPage()
    ctx.closePDF()
    return true
}
