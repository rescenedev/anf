import AppKit
import Observation

/// Conflict policy for copying/moving into a folder that already has an item
/// with the same name.
enum ConflictPolicy {
    case keepBoth    // auto-rename "name 2"
    case overwrite   // trash the existing item first (recoverable)
    case skip
}

/// Cross-thread cancellation checked between items WITHOUT a MainActor hop —
/// awaiting the main actor once per item costs seconds across 26k items.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// All copy/move traffic goes through here: name-conflict resolution up front,
/// the work itself off the main thread with byte-progress + cancellation, undo
/// registration and one error alert at the end. Small jobs never show UI.
@MainActor
@Observable
final class FileTransfer {
    static let shared = FileTransfer()

    // Progress HUD state (read by the SwiftUI overlay). DERIVED from `jobs` by
    // refreshHUD() — never written directly by a job.
    private(set) var isActive = false
    private(set) var label = ""
    private(set) var fraction: Double = 0

    /// A running job's handle: its identity in `jobs` plus the cancel flag its
    /// workers poll. Sendable so off-main work can carry it.
    struct Job: Sendable {
        let id: Int
        let cancel: CancelFlag
        /// True once Cancel was pressed while THIS job was running.
        var isCancelled: Bool { cancel.isSet }
    }

    /// Per-job HUD state. The singleton used to hold ONE job's worth (a single
    /// cancel flag, a single done bit, a shared "cancel requested"), so a paste
    /// started during a long trash stole the Cancel button, the first job to
    /// finish hid the HUD over the one still running, and the "cancelled" alert
    /// could be blamed on the wrong job.
    private struct JobState {
        var label: String
        var fraction: Double = 0
        /// The 400ms grace elapsed — this job wants the HUD.
        var hudDue = false
        /// Bumped per (re)arm so a stale delayed-HUD task can't resurrect the
        /// overlay after a pause (the no-Trash confirm) or the job's end.
        var armGeneration = 0
        let cancel: CancelFlag
    }
    @ObservationIgnored private var jobs: [Int: JobState] = [:]
    @ObservationIgnored private var nextJobID = 0
    /// Small jobs never flash UI: the HUD appears only for a job still running
    /// after this long.
    private static let hudDelayNanos: UInt64 = 400_000_000

    /// Jobs currently running (HUD shown or not).
    var activeJobCount: Int { jobs.count }

    /// Cancel EVERY running job. The HUD is one shared overlay with one Cancel
    /// button and no per-job rows, so "stop" can only honestly mean "stop
    /// everything in flight"; each job then reports its own cancellation.
    func cancel() {
        jobs.values.forEach { $0.cancel.set() }
    }

    // MARK: - Job bookkeeping (shared by transfer, trash, undo, duplicate, batch rename)

    /// Register a job. Its HUD arms itself (delayed); call `endJob` exactly once.
    func beginJob(label: String) -> Job {
        nextJobID &+= 1
        let job = Job(id: nextJobID, cancel: CancelFlag())
        jobs[job.id] = JobState(label: label, cancel: job.cancel)
        armHUD(for: job)
        return job
    }

    func endJob(_ job: Job) {
        jobs.removeValue(forKey: job.id)
        refreshHUD()
    }

    func setLabel(_ label: String, for job: Job) {
        update(job) { $0.label = label }
    }

    /// Ignored once the job has ended — a late progress push from a worker must
    /// not move another job's bar.
    func setFraction(_ fraction: Double, for job: Job) {
        update(job) { $0.fraction = Swift.min(Swift.max(fraction, 0), 1) }
    }

    /// Take this job's HUD down while one of its modal dialogs is up.
    func pauseHUD(for job: Job) {
        update(job) { $0.hudDue = false; $0.armGeneration += 1 }
    }

    /// Show this job in the HUD if it is still running after the grace period.
    func armHUD(for job: Job) {
        update(job) { $0.armGeneration += 1 }
        guard let generation = jobs[job.id]?.armGeneration else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.hudDelayNanos)
            guard let self, self.jobs[job.id]?.armGeneration == generation else { return }
            self.update(job) { $0.hudDue = true }
        }
    }

    /// Throttled progress push from a background worker.
    nonisolated static func pushFraction(_ f: Double, for job: Job) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { FileTransfer.shared.setFraction(f, for: job) }
        }
    }

    private func update(_ job: Job, _ change: (inout JobState) -> Void) {
        guard var state = jobs[job.id] else { return }
        change(&state)
        jobs[job.id] = state
        refreshHUD()
    }

    /// Recompute the observable HUD surface from the jobs that are due: visible
    /// while ANY is running; one job shows its own label and progress, several
    /// show a count and their mean progress. Assigns only on change so progress
    /// pushes don't invalidate the overlay for nothing.
    private func refreshHUD() {
        let due = jobs.sorted { $0.key < $1.key }.map(\.value).filter(\.hudDue)
        let newLabel: String
        switch due.count {
        case 0:  newLabel = label
        case 1:  newLabel = due[0].label
        default: newLabel = L("\(due.count) operations in progress…", "작업 \(due.count)개 진행 중…")
        }
        let newFraction = due.isEmpty ? 0 : due.map(\.fraction).reduce(0, +) / Double(due.count)
        if isActive != !due.isEmpty { isActive = !due.isEmpty }
        if label != newLabel { label = newLabel }
        if fraction != newFraction { fraction = newFraction }
    }

    /// Copy or move `sources` into `destination`. Asks once about name conflicts,
    /// shows a progress HUD for big jobs, records undo, reports errors, then
    /// calls `completion` on the main actor.
    func transfer(_ sources: [URL], into destination: URL, move: Bool,
                  completion: @escaping () -> Void = {}) {
        let candidates = sources.filter { $0.deletingLastPathComponent().path != destination.path || !move }
        // A folder can't go into itself or its own subtree: copyItem recurses
        // A/B/A/B/… until PATH_MAX and leaves the junk tree with no undo record.
        // Guarded HERE (not per call site) so paste, pane-to-pane copy and drops
        // all get it — the drop handlers used to be the only ones that checked.
        let nested = candidates.filter { Self.isSameOrInside(destination, of: $0) }
        FileOperations.presentFailures(
            move ? L("Couldn’t move", "이동하지 못했습니다") : L("Couldn’t copy", "복사하지 못했습니다"),
            nested.map { L("“\($0.lastPathComponent)” can’t be placed inside itself.",
                           "“\($0.lastPathComponent)” 항목은 자기 자신 안에 넣을 수 없습니다.") })
        let sources = candidates.filter { !Self.isSameOrInside(destination, of: $0) }
        guard !sources.isEmpty else { completion(); return }

        // 1) Resolve name conflicts with EXISTING items at the destination. Only a
        // real on-disk collision prompts (Keep Both / Replace / Skip); the choice
        // then governs the whole batch. No collision → no prompt, plain keep-both.
        let conflictFM = FileManager.default
        let conflicts = sources.filter {
            conflictFM.fileExists(atPath: destination.appendingPathComponent($0.lastPathComponent).path)
        }
        let policy: ConflictPolicy
        if conflicts.isEmpty {
            policy = .keepBoth
        } else if let chosen = askConflictPolicy(conflictCount: conflicts.count,
                                                 firstName: conflicts[0].lastPathComponent) {
            policy = chosen
        } else {
            completion(); return   // user cancelled the whole transfer
        }

        // 2) Build the (src, dest) plan + any overwrite victims. Within-batch
        // same-name sources always keep both (#76), independent of `policy`.
        let (fullPlan, overwriteVictims) = Self.buildPlan(sources: sources,
                                                          destination: destination, policy: policy)
        guard !fullPlan.isEmpty else { completion(); return }

        // Overwrite = trash the existing items first so the destination slot is
        // free for copying. We trash directly (not via FileOperations.moveToTrash)
        // so we control the undo record: victims are bundled with the copy undo
        // below, not recorded as an independent step. If the copy entirely fails
        // the victims are immediately restored from Trash (FT-001 data-loss fix).
        var victimPairs: [(original: URL, trashed: URL)] = []
        var untrashable = Set<String>()
        var replaceFailures: [String] = []
        for url in overwriteVictims {
            var t: NSURL?
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: &t)
                if let t = t as URL? { victimPairs.append((url, t)) }
            } catch {
                // Trash failed (typical on a no-Trash network share) — the existing
                // item stays, so its source must NOT be copied onto the occupied
                // slot: drop it from the plan and say why, instead of letting the
                // copy fail there and its cleanup touch the user's file.
                untrashable.insert(url.path)
                replaceFailures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        let plan = Self.planSkipping(destinations: untrashable, in: fullPlan)
        guard !plan.isEmpty else {
            FileOperations.presentFailures(L("Couldn’t replace", "덮어쓰지 못했습니다"), replaceFailures)
            completion(); return
        }

        // 3) EVERYTHING heavy runs off the main thread; the HUD is time-based —
        // it appears only if the job is still running after 400ms, so small
        // jobs never flash UI. Progress is item-count based: pre-sizing a
        // 26k-entry tree cost ~1s (and used to beachball right here) for
        // nothing more than fraction weighting.
        let verb = move ? L("Moving…", "이동 중…") : L("Copying…", "복사 중…")

        let job = beginJob(label: L("Preparing…", "준비 중…"))
        let flag = job.cancel

        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                () -> (done: [(from: URL, to: URL)], undoCreated: [URL], failures: [String],
                       incomplete: String?) in
                let fm = FileManager.default
                var failures: [String] = []

                // A single big folder copies child-by-child: APFS clones per
                // file either way, but this gives real progress and lets cancel
                // actually stop mid-tree instead of after the whole folder.
                var work = plan
                var expandedRoot: URL?
                if !move, plan.count == 1,
                   (try? plan[0].src.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                   let kids = try? fm.contentsOfDirectory(at: plan[0].src,
                                                          includingPropertiesForKeys: nil,
                                                          options: []),
                   kids.count >= 16,
                   (try? fm.createDirectory(at: plan[0].dest,
                                            withIntermediateDirectories: false)) != nil {
                    expandedRoot = plan[0].dest
                    work = kids.map { ($0, plan[0].dest.appendingPathComponent($0.lastPathComponent)) }
                }

                // Snapshot into immutable locals so the concurrent closures below
                // don't capture the mutable `work`.
                let workCount = work.count
                let firstSrc = work[0].src
                let trackBytes = Self.byteTrackTotal(of: work.map(\.src))
                let jobLabel = Self.transferLabel(verb: verb, count: workCount, first: firstSrc)
                await MainActor.run { FileTransfer.shared.setLabel(jobLabel, for: job) }

                var done: [(URL, URL)] = []
                // Byte-accurate progress + mid-file cancel for a few big files
                // (#63): copyfile's status callback reports the bytes as they land
                // (no frozen 0% / stuck 99%) and aborts mid-file when Cancel is
                // pressed. Only for COPY (move keeps moveItem); nil total or a
                // folder/large batch → plain copyItem with item-count progress.
                let byteCopy = (trackBytes != nil) && !move
                var copiedPerFile = [Int64](repeating: 0, count: work.count)
                var lastBytePush = ContinuousClock.now
                // Concurrency by volume: a same-volume move is an instant metadata
                // rename → serial. A local APFS copy clones cheaply → every core. But
                // a NETWORK copy/move (real bytes over one SMB connection) thrashes if
                // we open dozens of streams → cap at 4. Cross-volume move = real
                // copy+delete (moveItem does it internally), so it's capped too — and
                // now actually parallel instead of serial (N-006).
                let destDir = plan[0].dest.deletingLastPathComponent()
                let sameVolume = Self.volumeID(of: plan[0].src) == Self.volumeID(of: destDir)
                let destLocal = Self.isLocalVolume(destDir)
                let cap = (move && sameVolume) ? 1 : (destLocal ? ProcessInfo.processInfo.activeProcessorCount : 4)
                let lock = NSLock()
                var completed = 0
                var lastPushed = ContinuousClock.now
                Self.boundedForEach(work.count, maxConcurrent: cap, useAllCores: destLocal) { i in
                    if flag.isSet { return }
                    let (src, dest) = work[i]
                    var okPair: (URL, URL)?
                    var failure: String?
                    if byteCopy, let total = trackBytes {
                        switch Self.copyFileCancellable(from: src, to: dest, cancel: flag, onProgress: { thisCopied in
                            lock.lock()
                            copiedPerFile[i] = thisCopied
                            let sum = copiedPerFile.reduce(0, +)
                            let now = ContinuousClock.now
                            let push = now - lastBytePush > .milliseconds(80)
                            if push { lastBytePush = now }
                            lock.unlock()
                            if push { Self.pushFraction(Swift.min(Double(sum) / Double(total), 0.99), for: job) }
                        }) {
                        case .copied:          okPair = (src, dest)
                        case .cancelled:       break   // Cancel pressed mid-file; partial already removed
                        case .failed(let msg): failure = "\(src.lastPathComponent): \(msg)"
                        }
                    } else {
                        // A failed MOVE is left exactly as it is: cross-volume it
                        // is copy-then-delete, and if the delete half is what failed
                        // the destination may hold the only copy of some files.
                        var problem: String?
                        if move {
                            do { try FileManager.default.moveItem(at: src, to: dest) }
                            catch { problem = error.localizedDescription }
                        } else {
                            problem = Self.copyItemRemovingPartial(from: src, to: dest)
                        }
                        if let problem { failure = "\(src.lastPathComponent): \(problem)" }
                        else { okPair = (src, dest) }
                    }
                    lock.lock()
                    if let okPair { done.append(okPair) }
                    if let failure { failures.append(failure) }
                    completed += 1
                    let n = completed
                    let now = ContinuousClock.now
                    let push = now - lastPushed > .milliseconds(80) || n == work.count
                    if push { lastPushed = now }
                    lock.unlock()
                    if push && trackBytes == nil { Self.pushFraction(Double(n) / Double(work.count), for: job) }
                }
                // If the destination folder was pre-created for expansion but every
                // child copy failed, the empty stub directory would be orphaned with
                // no undo record (result.done is empty, so nothing is recorded).
                // Remove it so the user isn't left with a stray empty folder (FT-003).
                if let root = expandedRoot, done.isEmpty {
                    try? fm.removeItem(at: root)
                    expandedRoot = nil
                }
                // The expanded root was made with createDirectory, so it has none
                // of the source folder's tags, xattrs, permissions or dates. Stamp
                // them on LAST: adding children bumps the folder's mtime, and a
                // read-only source mode applied first would block its own children.
                if let root = expandedRoot { Self.copyFolderMetadata(from: plan[0].src, to: root) }
                // A kept root that is missing children LOOKS like a finished copy
                // under its final name — say so in the alert (undo removes it).
                let incomplete = expandedRoot.flatMap { root in
                    done.count < workCount
                        ? Self.incompleteFolderNote(name: root.lastPathComponent,
                                                    copied: done.count, total: workCount)
                        : nil
                }
                // Undo for an expanded folder targets the top-level destination,
                // not 26k children.
                let undoCreated = expandedRoot.map { [$0] } ?? done.map(\.1)
                return (done, undoCreated, failures, incomplete)
            }.value

            guard let self else { return }
            self.endJob(job)
            // Victims whose replacement never arrived (failed or cancelled before
            // its turn) go straight back from the Trash — per item, not only when
            // the WHOLE batch failed: cancelling a 1,000-file Replace after 10 used
            // to leave 990 originals in the Trash behind a "10 items kept" alert
            // (FT-001 follow-up). What stays trashed was genuinely replaced.
            let replacedPairs = await Task.detached(priority: .userInitiated) {
                Self.restoreUnreplacedVictims(victimPairs)
            }.value
            // Record the victim trash BEFORE the copy undo so ⌘Z applied in
            // order first removes the copies, then restores the victims — one
            // logical "revert overwrite" gesture for the user. Recorded even
            // when nothing was copied: a victim that could not be put back (its
            // slot is occupied by a partial) must not sit in the Trash with no
            // ⌘Z to bring it home.
            if !replacedPairs.isEmpty {
                FileUndo.shared.record(.trash(replacedPairs))
            }
            if !result.done.isEmpty {
                FileUndo.shared.record(move
                    ? .move(result.done.map { (from: $0.from, to: $0.to) })
                    : .created(result.undoCreated))
            }
            if job.isCancelled {
                FileOperations.presentFailures(
                    move ? L("Move cancelled", "이동이 취소되었습니다") : L("Copy cancelled", "복사가 취소되었습니다"),
                    [result.incomplete
                        ?? L("\(result.done.count) completed item(s) were kept.", "완료된 \(result.done.count)개 항목은 유지됩니다.")])
            }
            let incompleteNote = job.isCancelled ? [] : [result.incomplete].compactMap { $0 }
            FileOperations.presentFailures(move ? L("Couldn’t move", "이동하지 못했습니다") : L("Couldn’t copy", "복사하지 못했습니다"),
                                           replaceFailures + incompleteNote + result.failures)
            completion()
        }
    }

    // MARK: - Bulk trash / delete

    /// Move `items` to the Trash with the transfer HUD's recipe: everything
    /// heavy off the main thread, the delayed progress HUD, cancel, one alert.
    /// Looping `trashItem` on the main actor beachballed for MINUTES on a
    /// network share (9,780 items = 9,780 sequential SMB round-trips, and on a
    /// no-Trash volume a second 9,780-round-trip delete loop after the confirm).
    /// Volumes with no Trash still get the Finder-style confirmed immediate
    /// delete — the dialog runs on main between the two off-main phases.
    /// Undo for the trashed portion is recorded here; `completion` runs on the
    /// main actor after everything (including a declined confirm) settles.
    func trashItems(_ items: [FileItem], completion: @escaping @MainActor () -> Void = {}) {
        guard !items.isEmpty else { completion(); return }

        let job = beginJob(label: L("Moving to Trash…", "휴지통으로 이동 중…"))
        let flag = job.cancel

        // Trash concurrency is capped at 4 everywhere: unlike a copy, trashItem
        // round-trips the DesktopServices daemon per item, and when that daemon
        // is busy/wedged (observed under heavy overnight mds load — even a
        // single trashItem blocked for minutes) extra in-flight calls only pile
        // up. Four keeps batches quick in the normal case without dogpiling a
        // struggling daemon; the off-main design already keeps the UI live.
        let cap = 4

        Task { @MainActor [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                () -> (pairs: [(original: URL, trashed: URL)], noTrash: [FileItem], failures: [String]) in
                let trashDir = FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first
                let lock = NSLock()
                var pairs: [(original: URL, trashed: URL)] = []
                var noTrash: [FileItem] = []
                var failures: [String] = []
                var completed = 0
                var lastPushed = ContinuousClock.now
                Self.boundedForEach(items.count, maxConcurrent: cap) { i in
                    if flag.isSet { return }
                    let outcome = FileOperations.trashOne(items[i], trashDir: trashDir)
                    lock.lock()
                    switch outcome {
                    case .trashed(let original, let trashed): pairs.append((original, trashed))
                    case .trashedUntracked: break
                    case .noTrash(let item): noTrash.append(item)
                    case .failed(let msg): failures.append(msg)
                    }
                    completed += 1
                    let n = completed
                    let now = ContinuousClock.now
                    let push = now - lastPushed > .milliseconds(80) || n == items.count
                    if push { lastPushed = now }
                    lock.unlock()
                    if push { Self.pushFraction(Double(n) / Double(items.count), for: job) }
                }
                return (pairs, noTrash, failures)
            }.value

            guard let self else { return }
            if !outcome.pairs.isEmpty {
                FileUndo.shared.record(.trash(outcome.pairs))
            }
            var failures = outcome.failures

            // The volume can't trash these (no .Trashes — typical on network
            // shares). Finder-style confirmed immediate delete, NOT undoable.
            // Hide the HUD while the modal is up; skip entirely on cancel.
            if !outcome.noTrash.isEmpty, !flag.isSet {
                self.pauseHUD(for: job)
                if FileOperations.confirmPermanentDelete(outcome.noTrash) {
                    self.setFraction(0, for: job)
                    self.setLabel(L("Deleting…", "삭제 중…"), for: job)
                    self.armHUD(for: job)
                    let deleteFailures = await Task.detached(priority: .userInitiated) {
                        () -> [String] in
                        let lock = NSLock()
                        var failures: [String] = []
                        var completed = 0
                        var lastPushed = ContinuousClock.now
                        let doomed = outcome.noTrash
                        Self.boundedForEach(doomed.count, maxConcurrent: cap) { i in
                            if flag.isSet { return }
                            var failure: String?
                            do { try FileManager.default.removeItem(at: doomed[i].url) }
                            catch { failure = "\(doomed[i].name): \(error.localizedDescription)" }
                            lock.lock()
                            if let failure { failures.append(failure) }
                            completed += 1
                            let n = completed
                            let now = ContinuousClock.now
                            let push = now - lastPushed > .milliseconds(80) || n == doomed.count
                            if push { lastPushed = now }
                            lock.unlock()
                            if push { Self.pushFraction(Double(n) / Double(doomed.count), for: job) }
                        }
                        return failures
                    }.value
                    failures.append(contentsOf: deleteFailures)
                }
            }

            self.endJob(job)
            if job.isCancelled {
                FileOperations.presentFailures(
                    L("Delete cancelled", "삭제가 취소되었습니다"),
                    [L("Items already moved to the Trash stay there (undo restores them).",
                       "이미 휴지통으로 이동된 항목은 그대로 남습니다 (⌘Z로 복원).")])
            }
            FileOperations.presentFailures(L("Couldn’t delete", "삭제하지 못했습니다"), failures)
            completion()
        }
    }
}
