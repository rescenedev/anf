import AppKit

/// Thin wrappers over Finder-style file actions. All user-facing, all on the main actor.
/// Mutating operations record themselves with `FileUndo` so ⌘Z can revert them,
/// and surface failures in one alert — errors are never silent.
@MainActor
enum FileOperations {

    static func open(_ item: FileItem) {
        NSWorkspace.shared.open(item.url)
    }

    static func reveal(_ items: [FileItem]) {
        NSWorkspace.shared.activateFileViewerSelecting(items.map(\.url))
    }

    static func openInTerminal(_ url: URL) {
        TerminalLauncher.openHere(url)
    }

    /// Open items with a specific app (F4). `app` may be an app name ("Typora"),
    /// a path ("/Applications/Typora.app"), or a bundle id — `open -a` resolves
    /// all three.
    static func openWith(_ items: [FileItem], app: String) {
        let paths = items.map(\.url.path)
        guard !paths.isEmpty, !app.isEmpty else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-a", app] + paths
        do { try p.run() }
        catch { presentFailures(L("Couldn’t open with \(app)", "\(app)(으)로 열지 못했습니다"), [error.localizedDescription]) }
    }

    /// One item's trash attempt — the per-item unit shared by the synchronous
    /// `moveToTrash` and FileTransfer's off-main bulk path.
    enum TrashOutcome {
        case trashed(original: URL, trashed: URL)
        /// Trash succeeded but the driver reported no location and the Trash
        /// search found nothing — gone, but not undoable (FO-001 tail case).
        case trashedUntracked
        case noTrash(FileItem)     // volume has no Trash (NSFeatureUnsupportedError)
        case failed(String)
    }

    /// What makes a file THAT file across a rename: device + inode. Trashing is
    /// a same-volume rename, so the trashed entry keeps the identity the
    /// original had — whatever name the Trash gave it.
    struct FileIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t

        /// nil when the entry can't be stat'ed. `lstat`: a symlink is itself.
        init?(of url: URL) {
            var s = stat()
            guard lstat(url.path, &s) == 0 else { return nil }
            device = s.st_dev
            inode = s.st_ino
        }
    }

    /// Find the entry in `dirs` that IS `identity` — the fallback for a driver
    /// that trashes without reporting where. Matching by NAME paired the wrong
    /// file: when the Trash already held a same-named item the new arrival was
    /// renamed, the lookup found the OLDER one, and undo "restored" a file the
    /// user had thrown away long ago. No proof of identity → nil (untracked).
    nonisolated static func locateTrashed(_ identity: FileIdentity?, in dirs: [URL]) -> URL? {
        guard let identity else { return nil }
        let fm = FileManager.default
        for dir in dirs {
            let entries = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            if let hit = entries.first(where: { FileIdentity(of: $0) == identity }) { return hit }
        }
        return nil
    }

    /// Trash `url`; returns where it landed, or nil when it is gone but its
    /// Trash location can't be proven (so it must not be paired for undo).
    /// Throws exactly what `trashItem` throws. Thread-safe; off-main for bulk.
    nonisolated static func trashTracked(_ url: URL, trashDir: URL?) throws -> URL? {
        let fm = FileManager.default
        // Captured BEFORE trashing — afterwards there is nothing left to stat.
        let identity = FileIdentity(of: url)
        var trashedURL: NSURL?
        try fm.trashItem(at: url, resultingItemURL: &trashedURL)
        if let t = trashedURL as URL? { return t }
        // trashItem succeeded but didn't report the trash location (observed on
        // some AFP/third-party volume drivers — FO-001). Look in the Trash this
        // volume uses (external/network volumes have their own), resolved via
        // the parent since the item itself is gone — and only on this rare
        // path, so the common case pays no extra round trip.
        let volumeTrash = try? fm.url(for: .trashDirectory, in: .userDomainMask,
                                      appropriateFor: url.deletingLastPathComponent(), create: false)
        return locateTrashed(identity, in: [volumeTrash, trashDir].compactMap { $0 })
    }

    /// Try to trash a single item. Thread-safe (FileManager is), so bulk callers
    /// can run it off the main thread — 9,780 trashItem round-trips on an SMB
    /// share beachballed the UI for minutes when looped on the main actor.
    nonisolated static func trashOne(_ item: FileItem, trashDir: URL?) -> TrashOutcome {
        do {
            if let trashed = try trashTracked(item.url, trashDir: trashDir) {
                return .trashed(original: item.url, trashed: trashed)
            }
            return .trashedUntracked
        } catch let error as NSError
                    where error.domain == NSCocoaErrorDomain && error.code == NSFeatureUnsupportedError {
            return .noTrash(item)
        } catch {
            return .failed("\(item.name): \(error.localizedDescription)")
        }
    }

    /// Move to Trash. Returns (original, trashed-location) pairs — the trashed
    /// URL is what undo needs to put the file back. SYNCHRONOUS — for small
    /// batches and tests; the app's delete path goes through
    /// `FileTransfer.trashItems`, which runs this per-item unit off the main
    /// thread with progress + cancel.
    @discardableResult
    static func moveToTrash(_ items: [FileItem]) -> [(original: URL, trashed: URL)] {
        var pairs: [(original: URL, trashed: URL)] = []
        var noTrash: [FileItem] = []     // volume has no Trash (e.g. SMB/network shares)
        var failures: [String] = []
        let trashDir = FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first
        for item in items {
            switch trashOne(item, trashDir: trashDir) {
            case .trashed(let original, let trashed): pairs.append((original, trashed))
            case .trashedUntracked: break
            case .noTrash(let item): noTrash.append(item)
            case .failed(let msg): failures.append(msg)
            }
        }
        if !pairs.isEmpty {
            FileUndo.shared.record(.trash(pairs))
        }
        // The volume can't trash these (no .Trashes — typical on network shares).
        // Offer immediate permanent deletion, Finder-style. NOT undoable.
        if !noTrash.isEmpty, confirmPermanentDelete(noTrash) {
            for item in noTrash {
                do { try FileManager.default.removeItem(at: item.url) }
                catch { failures.append("\(item.name): \(error.localizedDescription)") }
            }
        }
        presentFailures(L("Couldn’t move to Trash", "휴지통으로 이동하지 못했습니다"), failures)
        return pairs
    }

    /// Confirm permanent deletion of items the volume can't trash. Returns true if
    /// the user agrees. Headless (tests) declines — never silently destroys data.
    /// Internal (not private): FileTransfer's off-main bulk path confirms here too.
    static func confirmPermanentDelete(_ items: [FileItem]) -> Bool {
        guard NSApplication.shared.isRunning else { return false }
        let names = items.prefix(5).map(\.name).joined(separator: "\n")
            + (items.count > 5 ? L("\nand \(items.count - 5) more", "\n외 \(items.count - 5)건") : "")
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = items.count == 1
            ? L("Delete “\(items[0].name)” immediately?", "“\(items[0].name)”을(를) 즉시 삭제할까요?")
            : L("Delete \(items.count) items immediately?", "\(items.count)개 항목을 즉시 삭제할까요?")
        alert.informativeText = L(
            "This volume has no Trash. The items will be deleted immediately and can’t be undone.\n\n\(names)",
            "이 볼륨에는 휴지통이 없습니다. 항목이 즉시 삭제되며 되돌릴 수 없습니다.\n\n\(names)")
        alert.addButton(withTitle: L("Delete Immediately", "즉시 삭제"))
        alert.addButton(withTitle: L("Cancel", "취소"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Create a new uniquely-named folder inside `parent`. Returns its URL.
    @discardableResult
    static func newFolder(in parent: URL, baseName: String = "untitled folder") -> URL? {
        let url = uniqueURL(for: baseName, in: parent)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            FileUndo.shared.record(.created([url]))
            return url
        } catch {
            presentFailures(L("Couldn’t create folder", "폴더를 만들지 못했습니다"), [error.localizedDescription])
            return nil
        }
    }

    /// `recordUndo: false` lets a batch (RenamePanel / batchRename) coalesce all
    /// renames into ONE undo op instead of flooding the 50-deep stack with a record
    /// per file (RN-001) — the caller records `.move(pairs)` once.
    @discardableResult
    static func rename(_ item: FileItem, to newName: String, recordUndo: Bool = true) -> URL? {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        // Blank or unchanged is "the user backed out", not an error — no alert.
        guard !trimmed.isEmpty, trimmed != item.name else { return nil }
        switch renameOne(item.url, to: trimmed) {
        case .renamed(let dest):
            if recordUndo { FileUndo.shared.record(.move([(from: item.url, to: dest)])) }
            return dest
        case .unchanged:
            return nil
        case .failed(let why):
            presentFailures(L("Couldn’t rename", "이름을 바꾸지 못했습니다"), [why])
            return nil
        }
    }

    enum RenameOutcome: Sendable, Equatable {
        case renamed(URL)
        case unchanged
        /// "<old name>: <reason>" — ready for the failure alert.
        case failed(String)
    }

    /// The per-item rename unit behind every entry point: validates the name
    /// (FileNameRules — one component, never a path), then renames in place.
    /// No UI, no undo record: callers decide how to report and coalesce.
    /// Thread-safe, so a batch can run it off the main thread.
    nonisolated static func renameOne(_ url: URL, to newName: String) -> RenameOutcome {
        let oldName = url.lastPathComponent
        switch FileNameRules.validated(newName) {
        case .failure(let problem):
            return .failed("\(oldName): \(problem.message)")
        case .success(let name):
            guard name != oldName else { return .unchanged }
            let dest = url.deletingLastPathComponent().appendingPathComponent(name)
            do {
                try FileManager.default.moveItem(at: url, to: dest)
                return .renamed(dest)
            } catch {
                return .failed("\(oldName): \(error.localizedDescription)")
            }
        }
    }

    /// Returns the created copy URLs so the caller can select them (issue #31:
    /// after ⌘D the copy is selected, ready to move/copy to the other pane).
    /// SYNCHRONOUS — for small batches and tests; the app's ⌘D goes through
    /// `duplicateInBackground`, which runs the same unit off the main thread.
    @discardableResult
    static func duplicate(_ items: [FileItem]) -> [URL] {
        let result = performDuplicate(items.map(\.url))
        if !result.created.isEmpty { FileUndo.shared.record(.created(result.created)) }
        presentFailures(L("Couldn’t duplicate", "복제하지 못했습니다"), result.failures)
        return result.created
    }

    /// The copy loop behind both duplicate entry points. No UI, no undo record.
    /// `cancel` is polled between items; `onProgress` gets the count finished.
    /// Thread-safe — run it off the main thread for anything that may be slow.
    nonisolated static func performDuplicate(
        _ urls: [URL], cancel: CancelFlag? = nil, onProgress: ((Int) -> Void)? = nil
    ) -> (created: [URL], failures: [String]) {
        let fm = FileManager.default
        var created: [URL] = []
        var failures: [String] = []
        for (index, url) in urls.enumerated() {
            if cancel?.isSet == true { break }
            let dir = url.deletingLastPathComponent()
            let base = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension
            // appendingPathExtension("") is undefined — on some runtime versions it
            // appends a trailing dot producing "Makefile copy." (FO-002). Build the
            // name via string interpolation (same as uniqueURL) when there's no ext.
            var dest = ext.isEmpty
                ? dir.appendingPathComponent("\(base) copy")
                : dir.appendingPathComponent("\(base) copy").appendingPathExtension(ext)
            var n = 2
            while fm.fileExists(atPath: dest.path) {
                dest = ext.isEmpty
                    ? dir.appendingPathComponent("\(base) copy \(n)")
                    : dir.appendingPathComponent("\(base) copy \(n)").appendingPathExtension(ext)
                n += 1
            }
            // A folder copy that dies midway must not leave a half "x copy"
            // behind looking finished — the helper removes only what it created.
            if let problem = FileTransfer.copyItemRemovingPartial(from: url, to: dest) {
                failures.append("\(url.lastPathComponent): \(problem)")
            } else {
                created.append(dest)
            }
            onProgress?(index + 1)
        }
        return (created, failures)
    }

    /// Next available "name", "name 2", "name 3"… in `dir`. `reserved` holds
    /// lowercased paths already claimed by an in-flight batch so two same-named
    /// sources don't both resolve to "name 2" and clobber each other (#76).
    static func uniqueURL(for name: String, in dir: URL, reserved: Set<String> = []) -> URL {
        let fm = FileManager.default
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var url = dir.appendingPathComponent(name)
        var n = 2
        while fm.fileExists(atPath: url.path) || reserved.contains(url.path.lowercased()) {
            let candidate = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            url = dir.appendingPathComponent(candidate)
            n += 1
        }
        return url
    }

    /// Test seam: sees every failure batch that would raise an alert, so tests
    /// can assert "ONE alert for the batch" without a modal. Never set in the app.
    static var failureObserver: ((_ title: String, _ failures: [String]) -> Void)?

    /// One alert for a batch of failures — errors must never be silent.
    static func presentFailures(_ title: String, _ failures: [String]) {
        guard !failures.isEmpty else { return }
        failureObserver?(title, failures)
        // Headless (unit tests, self-tests): a modal alert would hang — log instead.
        guard NSApplication.shared.isRunning else {
            NSLog("[anf] %@: %@", title, failures.joined(separator: "; "))
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = failures.prefix(5).joined(separator: "\n")
            + (failures.count > 5 ? L("\nand \(failures.count - 5) more", "\n외 \(failures.count - 5)건") : "")
        alert.addButton(withTitle: L("OK", "확인"))
        alert.runModal()
    }
}
