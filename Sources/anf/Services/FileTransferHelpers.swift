import AppKit

/// FileTransfer's stateless helpers — path guards, plan building, the conflict
/// prompt, volume probes, bounded concurrency and the cancellable single-file
/// copy. Split from FileTransfer.swift so the job orchestration there stays
/// readable; nothing here touches the HUD/job state.
extension FileTransfer {

    // MARK: - Helpers

    /// True when `destination` is `source` itself or lies inside its subtree —
    /// i.e. putting `source` into `destination` would nest it in itself. Pure
    /// path logic (standardized, component-wise so "/a/bc" is not inside "/a/b").
    nonisolated static func isSameOrInside(_ destination: URL, of source: URL) -> Bool {
        let dest = destination.standardizedFileURL.pathComponents
        let src = source.standardizedFileURL.pathComponents
        return dest.count >= src.count && Array(dest.prefix(src.count)) == src
    }

    /// The plan minus entries whose destination path is in `destinations` (the
    /// overwrite victims that could not be moved to the Trash).
    nonisolated static func planSkipping(destinations: Set<String>,
                                         in plan: [(src: URL, dest: URL)]) -> [(src: URL, dest: URL)] {
        destinations.isEmpty ? plan : plan.filter { !destinations.contains($0.dest.path) }
    }

    /// Put back every overwrite victim whose original slot is still empty after
    /// the job (its replacement never arrived). Returns the pairs that remain in
    /// the Trash — the ones a copy really replaced. Off-main only (file IO).
    nonisolated static func restoreUnreplacedVictims(
        _ victims: [(original: URL, trashed: URL)]
    ) -> [(original: URL, trashed: URL)] {
        let fm = FileManager.default
        return victims.filter { pair in
            guard !fm.fileExists(atPath: pair.original.path) else { return true }
            return (try? fm.moveItem(at: pair.trashed, to: pair.original)) == nil
        }
    }

    /// Plan (src, dest) pairs for the batch under a conflict `policy`, plus the
    /// existing items a `.overwrite` should trash first. Two distinct concerns:
    ///  • collision with an EXISTING on-disk item → governed by `policy`.
    ///  • collision with a name already claimed by an earlier source in THIS batch
    ///    (e.g. report.txt from two folders in a Recents/search view) → ALWAYS keep
    ///    both, independent of `policy`, or one is silently lost (#76 data loss).
    /// Pure planning (no IO mutation) so it is unit-tested directly across policies.
    static func buildPlan(sources: [URL], destination: URL, policy: ConflictPolicy)
        -> (plan: [(src: URL, dest: URL)], victims: [URL]) {
        var plan: [(src: URL, dest: URL)] = []
        var victims: [URL] = []
        var claimed = Set<String>()
        let fm = FileManager.default
        for src in sources {
            let plain = destination.appendingPathComponent(src.lastPathComponent)
            let claimedInBatch = claimed.contains(plain.path.lowercased())
            let existsOnDisk = fm.fileExists(atPath: plain.path)
            let dest: URL
            if claimedInBatch {
                // Within-batch duplicate: keep both no matter the policy (#76).
                dest = FileOperations.uniqueURL(for: src.lastPathComponent, in: destination, reserved: claimed)
            } else if existsOnDisk {
                switch policy {
                case .skip: continue
                case .overwrite:
                    victims.append(plain)
                    dest = plain
                case .keepBoth:
                    dest = FileOperations.uniqueURL(for: src.lastPathComponent, in: destination, reserved: claimed)
                }
            } else {
                dest = plain
            }
            claimed.insert(dest.path.lowercased())
            plan.append((src, dest))
        }
        return (plan, victims)
    }

    /// Ask how to resolve name collisions for the batch. `nil` = the user cancelled
    /// the whole transfer. Headless (tests/self-tests) can't show a modal, so it
    /// defaults to the safe, non-destructive Keep Both.
    func askConflictPolicy(conflictCount: Int, firstName: String) -> ConflictPolicy? {
        guard NSApplication.shared.isRunning else { return .keepBoth }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = conflictCount == 1
            ? L("An item named “\(firstName)” already exists here.",
                "“\(firstName)” 항목이 이미 있습니다.")
            : L("\(conflictCount) items already exist here.",
                "이미 있는 항목이 \(conflictCount)개입니다.")
        alert.informativeText = conflictCount == 1
            ? L("Keep both, replace the existing item, or skip it?",
                "둘 다 두기, 기존 항목 덮어쓰기, 또는 건너뛰기를 선택하세요.")
            : L("Apply to all \(conflictCount) conflicting items: keep both, replace, or skip.",
                "겹치는 \(conflictCount)개 항목 모두에 적용: 둘 다 두기 · 덮어쓰기 · 건너뛰기.")
        // Keep Both is the default (safest, no data loss). Replace trashes the
        // existing item (recoverable); Skip leaves it untouched.
        alert.addButton(withTitle: L("Keep Both", "둘 다 두기"))   // .alertFirstButtonReturn
        alert.addButton(withTitle: L("Replace", "덮어쓰기"))       // .alertSecondButtonReturn
        alert.addButton(withTitle: L("Skip", "건너뛰기"))          // .alertThirdButtonReturn
        alert.addButton(withTitle: L("Cancel", "취소"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:  return .keepBoth
        case .alertSecondButtonReturn: return .overwrite
        case .alertThirdButtonReturn:  return .skip
        default:                       return nil   // Cancel
        }
    }

    /// Volume identifier for cross-volume move detection (nil on failure). Uses the
    /// device number (`st_dev`) — `URLResourceValues.volumeIdentifier` is an opaque
    /// object, never an `Int`, so the old `as? Int` cast was always nil (and made
    /// every move look same-volume → N-006 never parallelized). Walks up to the
    /// nearest existing ancestor so a not-yet-created destination still resolves.
    nonisolated static func volumeID(of url: URL) -> Int? {
        var dir = url
        while true {
            var s = stat()
            if stat(dir.path, &s) == 0 { return Int(s.st_dev) }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { return nil }   // reached "/" without a hit
            dir = parent
        }
    }

    /// Whether `url`'s volume is local (vs a network share). Defaults to local when
    /// unknown. Off-main only — `resourceValues` blocks on a stale mount.
    nonisolated static func isLocalVolume(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal ?? true
    }

    /// Run `body(0..<count)` with at most `maxConcurrent` running at once. Full-core
    /// → `concurrentPerform` (only when `useAllCores` is true AND the cap matches
    /// the core count); capped → a semaphore-bounded dispatch (so a network
    /// copy/move doesn't open dozens of byte streams over one SMB connection).
    /// `useAllCores` must be false for network destinations: on a 4-core machine
    /// a network cap of 4 would otherwise trip the `cap >= activeProcessorCount`
    /// condition and bypass the semaphore entirely (FT-002 / N-005 regression).
    /// Blocks the caller until done — call OFF the main thread.
    nonisolated static func boundedForEach(_ count: Int, maxConcurrent: Int,
                                           useAllCores: Bool = false,
                                           _ body: @escaping (Int) -> Void) {
        let cap = Swift.max(1, maxConcurrent)
        if count <= 1 || cap == 1 {
            for i in 0..<count { body(i) }
            return
        }
        if useAllCores && cap >= ProcessInfo.processInfo.activeProcessorCount {
            DispatchQueue.concurrentPerform(iterations: count, execute: body)
            return
        }
        let sem = DispatchSemaphore(value: cap)
        let group = DispatchGroup()
        let q = DispatchQueue.global(qos: .userInitiated)
        for i in 0..<count {
            sem.wait()
            group.enter()
            q.async { body(i); sem.signal(); group.leave() }
        }
        group.wait()
    }

    /// Total bytes for byte-accurate copy progress — but ONLY for a small batch
    /// of regular files. Sizing a big tree is the slow path we deliberately
    /// avoid, so a directory (or >64 items, or empty) returns nil to fall back to
    /// item-count progress (#63).
    nonisolated static func byteTrackTotal(of urls: [URL]) -> Int64? {
        guard (1...64).contains(urls.count) else { return nil }
        // Logical size (fileSize), NOT allocated size: copyfile preallocates the
        // destination's allocated blocks to the FULL size up front, so allocated
        // size can never measure progress — only the logical EOF grows as bytes
        // land. Polling allocated size pegged the bar near 100% (#63 follow-up).
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        var total: Int64 = 0
        for url in urls {
            guard let v = try? url.resourceValues(forKeys: keys), v.isRegularFile == true
            else { return nil }
            total += Int64(v.fileSize ?? 0)
        }
        return total > 0 ? total : nil
    }

    enum CopyOutcome: Equatable { case copied, cancelled; case failed(String) }

    /// Copy ONE regular file with `copyfile(3)` + a status callback, which gives
    /// two things FileManager.copyItem can't: live byte progress, and **mid-file
    /// cancellation** (Cancel did nothing while a big file was copying — #63).
    /// COPYFILE_CLONE keeps same-volume copies instant; a partial destination is
    /// removed on cancel/failure. `onProgress` is the cumulative bytes for THIS
    /// file.
    nonisolated static func copyFileCancellable(
        from src: URL, to dst: URL, cancel: CancelFlag,
        onProgress: @escaping (Int64) -> Void
    ) -> CopyOutcome {
        final class Ctx { let cancel: CancelFlag; let onProgress: (Int64) -> Void
            init(_ c: CancelFlag, _ p: @escaping (Int64) -> Void) { cancel = c; onProgress = p } }
        let ctx = Ctx(cancel, onProgress)
        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }

        let cb: @convention(c) (Int32, Int32, copyfile_state_t?,
                                UnsafePointer<CChar>?, UnsafePointer<CChar>?,
                                UnsafeMutableRawPointer?) -> Int32 = { what, stage, st, _, _, ctxPtr in
            guard let ctxPtr else { return COPYFILE_CONTINUE }
            let ctx = Unmanaged<Ctx>.fromOpaque(ctxPtr).takeUnretainedValue()
            if ctx.cancel.isSet { return COPYFILE_QUIT }
            if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS, let st {
                var copied: off_t = 0
                copyfile_state_get(st, UInt32(COPYFILE_STATE_COPIED), &copied)
                ctx.onProgress(Int64(copied))
            }
            return COPYFILE_CONTINUE
        }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB),
                           unsafeBitCast(cb, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX),
                           Unmanaged.passUnretained(ctx).toOpaque())

        let r = copyfile(src.path, dst.path, state, copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE))
        let err = errno   // read before any other call can clobber it
        if r == 0 { return .copied }
        // Drop OUR partial copy — but EEXIST means copyfile refused to touch an
        // item that was already there (COPYFILE_CLONE implies COPYFILE_EXCL), so
        // nothing of ours exists at `dst`. Removing it then deleted the user's
        // existing file: a Replace on a no-Trash share, or two pastes racing for
        // the same name, lost data exactly this way.
        if err != EEXIST { try? FileManager.default.removeItem(at: dst) }
        return cancel.isSet ? .cancelled : .failed(String(cString: strerror(err)))
    }

    /// True when ANYTHING occupies `url` — including a dangling symlink, which
    /// `fileExists` reports as absent.
    nonisolated static func entryExists(_ url: URL) -> Bool {
        var s = stat()
        return lstat(url.path, &s) == 0
    }

    /// `FileManager.copyItem`, minus the wreckage: a folder copy that fails
    /// midway (unreadable child, disk full, share dropped) leaves a partial tree
    /// under the FINAL name with no undo record — it looks like a finished copy.
    /// Remove it, but only when this call provably created it: the slot was
    /// empty beforehand AND the error isn't "already exists" (something else
    /// claimed the name between the check and the copy — that item isn't ours,
    /// the same care as copyFileCancellable's EEXIST). Returns nil on success,
    /// else the error text. Off-main only.
    nonisolated static func copyItemRemovingPartial(from src: URL, to dest: URL) -> String? {
        let fm = FileManager.default
        let occupiedBefore = entryExists(dest)
        do {
            try fm.copyItem(at: src, to: dest)
            return nil
        } catch {
            let ns = error as NSError
            let refusedExisting = ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteFileExistsError
            if !occupiedBefore, !refusedExisting, entryExists(dest) {
                try? fm.removeItem(at: dest)
            }
            return error.localizedDescription
        }
    }

    /// Stamp `source`'s own metadata — xattrs (Finder tags, comments, custom
    /// icon bit), ACL, permissions, flags, dates — onto the folder `created`,
    /// without touching its contents. For a root made with createDirectory
    /// instead of copied. Best effort: a failure costs metadata, never data.
    /// Off-main only.
    nonisolated static func copyFolderMetadata(from source: URL, to created: URL) {
        // COPYFILE_METADATA = xattrs + ACL + stat (mode/flags/access+modify
        // times) and never opens the data fork, so it is safe on a directory.
        _ = copyfile(source.path, created.path, nil, copyfile_flags_t(COPYFILE_METADATA))
        // copyfile's stat pass doesn't carry the creation date — set it explicitly.
        if let born = (try? source.resourceValues(forKeys: [.creationDateKey]))?.creationDate {
            try? FileManager.default.setAttributes([.creationDate: born], ofItemAtPath: created.path)
        }
        // …and both steps above can bump the modification date they just set.
        if let modified = (try? source.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
            try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: created.path)
        }
    }

    /// The alert line for a folder copy that stopped early. The folder stays
    /// (its finished children are real work) and stays undoable as one unit.
    nonisolated static func incompleteFolderNote(name: String, copied: Int, total: Int) -> String {
        L("“\(name)” is incomplete: only \(copied) of \(total) items were copied. Undo (⌘Z) removes it.",
          "“\(name)” 폴더는 불완전합니다: \(total)개 중 \(copied)개만 복사되었습니다. 실행 취소(⌘Z)로 제거할 수 있습니다.")
    }

    /// HUD label: a single item shows its name ("Copying bigfile.zip"); a batch
    /// shows the count.
    nonisolated static func transferLabel(verb: String, count: Int, first: URL) -> String {
        count == 1
            ? verb + " " + first.lastPathComponent
            : verb + L(" (\(count) items)", " (\(count)개 항목)")
    }

    /// Recursive size of `urls` (files + directory contents).
    nonisolated static func totalSize(of urls: [URL]) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .isDirectoryKey]
        for url in urls {
            guard let v = try? url.resourceValues(forKeys: keys) else { continue }
            if v.isDirectory == true {
                guard let en = fm.enumerator(at: url, includingPropertiesForKeys: Array(keys),
                                             options: []) else { continue }
                for case let f as URL in en {
                    let fv = try? f.resourceValues(forKeys: keys)
                    if fv?.isRegularFile == true { total += Int64(fv?.fileSize ?? 0) }
                }
            } else {
                total += Int64(v.fileSize ?? 0)
            }
        }
        return total
    }
}
