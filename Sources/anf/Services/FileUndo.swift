import AppKit

/// Undo/redo for file operations (⌘Z / ⌘⇧Z). Each mutating operation records an
/// `Op`; undoing performs its inverse and pushes that onto the redo stack.
/// Deliberately file-system-truth based: if the user (or another app) moved
/// things since, the inverse just fails item-by-item and reports.
///
/// The inverse runs OFF the main thread: ⌘Z after a cross-volume or network
/// move of a big tree is a full copy+delete inside `moveItem`, which used to
/// beachball the app with no way to cancel. So undo()/redo() only REQUEST a
/// step; requests run strictly one at a time, in order (a second ⌘Z waits for
/// the first — the stacks are never touched by two steps at once), each as a
/// FileTransfer job (delayed HUD + Cancel). Await `waitUntilIdle()` — or pump
/// the run loop until `isBusy` is false — to observe the result.
@MainActor
final class FileUndo {
    static let shared = FileUndo()

    enum Op: Sendable {
        /// Items moved/renamed: each (from → to). Inverse moves them back.
        case move([(from: URL, to: URL)])
        /// Items newly created (copy results, duplicates, new folders).
        /// Inverse trashes them.
        case created([URL])
        /// Items trashed: (original location, location inside the Trash).
        /// Inverse moves them back out of the Trash.
        case trash([(original: URL, trashed: URL)])
    }

    private(set) var undoStack: [Op] = []
    private(set) var redoStack: [Op] = []
    private let maxDepth = 50

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    private enum Direction { case undo, redo }

    /// Requested steps not yet started (the one in flight is not in here).
    private var queue: [Direction] = []
    private var draining = false
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    /// Bumped by record(): a step that was in flight across a new operation
    /// must not resurrect the redo history that operation just invalidated.
    private var recordEpoch = 0

    /// A step is running or queued; the stacks are settled only when false.
    var isBusy: Bool { draining }

    /// Suspends until every requested step has finished (returns at once if idle).
    func waitUntilIdle() async {
        guard draining else { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    func record(_ op: Op) {
        pushUndo(op)
        redoStack.removeAll()
        recordEpoch += 1
    }

    private func pushUndo(_ op: Op) {
        undoStack.append(op)
        if undoStack.count > maxDepth { undoStack.removeFirst() }
    }

    /// Request an undo. Returns false only when there is certainly nothing to
    /// undo (callers beep); true means the step was started or queued. The
    /// file work and the listing refresh happen asynchronously — see the type
    /// comment.
    @discardableResult
    func undo() -> Bool { request(.undo) }

    /// Request a redo; same contract as `undo()`.
    @discardableResult
    func redo() -> Bool { request(.redo) }

    private func request(_ direction: Direction) -> Bool {
        // While a step is in flight its op is popped and its inverse not yet
        // pushed, so "is there anything?" has no answer yet: queue the request
        // and let the step itself beep if it finds its stack empty.
        guard draining || (direction == .undo ? canUndo : canRedo) else { return false }
        queue.append(direction)
        if !draining {
            draining = true
            Task { @MainActor in await self.drain() }
        }
        return true
    }

    private func drain() async {
        while !queue.isEmpty {
            let direction = queue.removeFirst()
            let finished = await step(direction)
            // Cancel means "stop": drop the ⌘Z presses that were still waiting
            // rather than marching on down the stack.
            if !finished { queue.removeAll() }
        }
        draining = false
        let waiters = idleWaiters
        idleWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// Run one undo/redo step. Returns false when the user cancelled it.
    private func step(_ direction: Direction) async -> Bool {
        let popped = direction == .undo ? undoStack.popLast() : redoStack.popLast()
        guard let op = popped else {
            if NSApplication.shared.isRunning { NSSound.beep() }
            return true
        }
        let epoch = recordEpoch
        let job = FileTransfer.shared.beginJob(
            label: direction == .undo ? L("Undoing…", "실행 취소 중…") : L("Redoing…", "다시 실행 중…"))
        let outcome = await Task.detached(priority: .userInitiated) {
            Self.perform(inverseOf: op, job: job)
        }.value
        FileTransfer.shared.endJob(job)

        // What a cancel never reached goes back where it came from — still
        // undoable/redoable; what was done moves across as the inverse.
        switch direction {
        case .undo:
            if let rest = outcome.remainder { pushUndo(rest) }
            if let inverse = outcome.inverse, epoch == recordEpoch { redoStack.append(inverse) }
        case .redo:
            if let rest = outcome.remainder, epoch == recordEpoch { redoStack.append(rest) }
            if let inverse = outcome.inverse { pushUndo(inverse) }
        }
        // Refresh EVERY tab/pane showing a touched folder, not just the visible
        // active one (N-010 — same staleness N-002 fixed for forward ops).
        var dirs = affectedDirs(op)
        if let inverse = outcome.inverse { dirs.formUnion(affectedDirs(inverse)) }
        BrowserModel.broadcastDirsChanged(dirs)

        let cancelled = job.isCancelled && outcome.remainder != nil
        if cancelled {
            FileOperations.presentFailures(
                direction == .undo ? L("Undo cancelled", "실행 취소가 중단되었습니다")
                                   : L("Redo cancelled", "다시 실행이 중단되었습니다"),
                [L("The remaining items were left as they are; repeat the command to continue.",
                   "남은 항목은 그대로 두었습니다. 같은 명령을 다시 실행하면 이어서 처리합니다.")])
        }
        FileOperations.presentFailures(outcome.failureTitle, outcome.failures)
        return !cancelled
    }

    /// Parent directories touched by an op — the folders whose listings change.
    private func affectedDirs(_ op: Op) -> Set<String> {
        func parent(_ u: URL) -> String { u.deletingLastPathComponent().standardizedFileURL.path }
        switch op {
        case .move(let pairs):    return Set(pairs.flatMap { [parent($0.from), parent($0.to)] })
        case .created(let urls):  return Set(urls.map(parent))
        case .trash(let pairs):   return Set(pairs.flatMap { [parent($0.original), parent($0.trashed)] })
        }
    }

    private struct Outcome: Sendable {
        /// The op that would revert what was just done (what the opposite
        /// stack should hold), or nil if nothing succeeded.
        let inverse: Op?
        /// The part of the op a cancel never reached, or nil if all was tried.
        let remainder: Op?
        let failureTitle: String
        let failures: [String]
    }

    /// Execute the inverse of `op`, item by item, polling the job's cancel flag
    /// between items. Pure file work — off the main thread only.
    private nonisolated static func perform(inverseOf op: Op, job: FileTransfer.Job) -> Outcome {
        let fm = FileManager.default
        var failures: [String] = []
        var lastPushed = ContinuousClock.now
        func progress(_ finished: Int, of total: Int) {
            let now = ContinuousClock.now
            guard now - lastPushed > .milliseconds(80) || finished == total else { return }
            lastPushed = now
            FileTransfer.pushFraction(Double(finished) / Double(total), for: job)
        }
        let undoTitle = L("Couldn’t undo", "되돌리지 못했습니다")

        switch op {
        case .move(let pairs):
            // Newest movement first, so a chain a→b, b→c unwinds c→b, b→a.
            let ordered = Array(pairs.reversed())
            var done: [(from: URL, to: URL)] = []
            var untouched: [(from: URL, to: URL)] = []
            for (index, pair) in ordered.enumerated() {
                if job.cancel.isSet {
                    untouched = Array(ordered[index...].reversed())   // back in recorded order
                    break
                }
                do {
                    try fm.moveItem(at: pair.to, to: pair.from)
                    done.append((from: pair.to, to: pair.from))
                } catch { failures.append("\(pair.to.lastPathComponent): \(error.localizedDescription)") }
                progress(index + 1, of: ordered.count)
            }
            // `done` records the movements just performed; the op whose inverse
            // re-applies the original action is exactly that record. (Flipping it
            // here would make redo repeat the *undo* — and fail.)
            return Outcome(inverse: done.isEmpty ? nil : .move(done),
                           remainder: untouched.isEmpty ? nil : .move(untouched),
                           failureTitle: undoTitle, failures: failures)

        case .created(let urls):
            // Inverse of "these were created" = trash them again.
            let trashDir = fm.urls(for: .trashDirectory, in: .userDomainMask).first
            var trashedPairs: [(original: URL, trashed: URL)] = []
            var untouched: [URL] = []
            for (index, url) in urls.enumerated() {
                if job.cancel.isSet {
                    untouched = Array(urls[index...])
                    break
                }
                do {
                    // nil = trashed, but where can't be proven — gone, not redoable.
                    if let trashed = try FileOperations.trashTracked(url, trashDir: trashDir) {
                        trashedPairs.append((url, trashed))
                    }
                } catch let e as NSError
                            where e.domain == NSCocoaErrorDomain && e.code == NSFeatureUnsupportedError {
                    // Volume has no Trash (network share). Do NOT permanently delete on
                    // an undo without consent — the copy may have been edited since, and
                    // undo must never silently destroy data (N-011 허점). Refuse and
                    // report; the user can remove it manually.
                    failures.append(L("\(url.lastPathComponent): can’t undo on a volume without a Trash — delete it manually",
                                      "\(url.lastPathComponent): 휴지통이 없는 볼륨이라 되돌릴 수 없어요 — 직접 삭제하세요"))
                } catch { failures.append("\(url.lastPathComponent): \(error.localizedDescription)") }
                progress(index + 1, of: urls.count)
            }
            return Outcome(inverse: trashedPairs.isEmpty ? nil : .trash(trashedPairs),
                           remainder: untouched.isEmpty ? nil : .created(untouched),
                           failureTitle: undoTitle, failures: failures)

        case .trash(let pairs):
            // Inverse of "these were trashed" = restore from the Trash.
            var restored: [URL] = []
            var untouched: [(original: URL, trashed: URL)] = []
            for (index, pair) in pairs.enumerated() {
                if job.cancel.isSet {
                    untouched = Array(pairs[index...])
                    break
                }
                do {
                    try fm.moveItem(at: pair.trashed, to: pair.original)
                    restored.append(pair.original)
                } catch { failures.append("\(pair.original.lastPathComponent): \(error.localizedDescription)") }
                progress(index + 1, of: pairs.count)
            }
            // Redo = trash the restored items again. Return .created(restored originals)
            // so redo’s inverse calls trashItem and records the NEW trash location.
            // (We cannot reuse the old `trashed` URLs because moveItem already moved
            // those files out — FU-001: dead `stillTrashed` removed, behaviour unchanged.)
            return Outcome(inverse: restored.isEmpty ? nil : .created(restored),
                           remainder: untouched.isEmpty ? nil : .trash(untouched),
                           failureTitle: L("Couldn’t restore from Trash", "휴지통에서 복원하지 못했습니다"),
                           failures: failures)
        }
    }
}
