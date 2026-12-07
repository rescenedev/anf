import AppKit

/// Off-main versions of the file operations that used to loop on the main
/// actor: ⌘D on a big folder ran `copyItem` there, and a batch rename made one
/// blocking round-trip per item — a beachball with no way out on a network
/// share. Same recipe as FileTransfer: work off the main thread, the delayed
/// HUD with Cancel (a FileTransfer job), ONE undo record and ONE alert at the
/// end, then `completion` on the main actor.
extension FileOperations {

    // MARK: - Duplicate

    /// ⌘D. `completion` receives the copies that were made (for selection).
    static func duplicateInBackground(_ items: [FileItem],
                                      completion: @escaping @MainActor ([URL]) -> Void = { _ in }) {
        let urls = items.map(\.url)
        guard let first = urls.first else { completion([]); return }
        let job = FileTransfer.shared.beginJob(label: FileTransfer.transferLabel(
            verb: L("Duplicating…", "복제 중…"), count: urls.count, first: first))
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) {
                performDuplicate(urls, cancel: job.cancel) { finished in
                    FileTransfer.pushFraction(Double(finished) / Double(urls.count), for: job)
                }
            }.value
            FileTransfer.shared.endJob(job)
            if !result.created.isEmpty { FileUndo.shared.record(.created(result.created)) }
            if job.isCancelled {
                presentFailures(L("Duplicate cancelled", "복제가 취소되었습니다"),
                                [L("\(result.created.count) completed item(s) were kept.",
                                   "완료된 \(result.created.count)개 항목은 유지됩니다.")])
            }
            presentFailures(L("Couldn’t duplicate", "복제하지 못했습니다"), result.failures)
            completion(result.created)
        }
    }

    // MARK: - Batch rename

    struct RenameRequest: Sendable {
        let url: URL
        let newName: String
    }

    /// Rename many items as ONE operation: one undo step (RN-001) and one
    /// alert listing every failure — N name collisions used to raise N modal
    /// alerts in a row. `outcomes` is index-aligned with `requests`; items a
    /// cancel never reached come back `.unchanged`.
    /// `avoidCollisions` appends " 2", " 3"… instead of failing on a taken name
    /// (the AI rename panel's contract; find/replace reports the collision).
    static func renameBatch(_ requests: [RenameRequest], avoidCollisions: Bool = false,
                            completion: @escaping @MainActor (_ outcomes: [RenameOutcome]) -> Void = { _ in }) {
        guard !requests.isEmpty else { completion([]); return }
        let job = FileTransfer.shared.beginJob(
            label: L("Renaming…", "이름 변경 중…") + L(" (\(requests.count) items)", " (\(requests.count)개 항목)"))
        Task { @MainActor in
            let outcomes = await Task.detached(priority: .userInitiated) {
                performRenames(requests, avoidCollisions: avoidCollisions, cancel: job.cancel) { finished in
                    FileTransfer.pushFraction(Double(finished) / Double(requests.count), for: job)
                }
            }.value
            FileTransfer.shared.endJob(job)
            let moved: [(from: URL, to: URL)] = zip(requests, outcomes).compactMap { request, outcome in
                if case .renamed(let dest) = outcome { return (from: request.url, to: dest) }
                return nil
            }
            if !moved.isEmpty { FileUndo.shared.record(.move(moved)) }
            if job.isCancelled {
                presentFailures(L("Rename cancelled", "이름 변경이 취소되었습니다"),
                                [L("\(moved.count) item(s) were already renamed (undo reverts them).",
                                   "\(moved.count)개 항목은 이미 변경되었습니다 (⌘Z로 되돌리기).")])
            }
            presentFailures(L("Couldn’t rename", "이름을 바꾸지 못했습니다"), outcomes.compactMap {
                if case .failed(let why) = $0 { return why }
                return nil
            })
            completion(outcomes)
        }
    }

    /// The rename loop — serial on purpose: with `avoidCollisions` each name is
    /// chosen against what the previous renames in this batch left on disk.
    /// No UI, no undo record. Thread-safe; run it off the main thread.
    nonisolated static func performRenames(
        _ requests: [RenameRequest], avoidCollisions: Bool,
        cancel: CancelFlag? = nil, onProgress: ((Int) -> Void)? = nil
    ) -> [RenameOutcome] {
        var outcomes: [RenameOutcome] = []
        outcomes.reserveCapacity(requests.count)
        for (index, request) in requests.enumerated() {
            if cancel?.isSet == true {
                outcomes.append(.unchanged)
                continue
            }
            // Validate BEFORE uniquifying: the collision probe builds a path from
            // the name, and must never be handed "../x".
            if avoidCollisions, case .success(let name) = FileNameRules.validated(request.newName) {
                let free = uniqueName(in: request.url.deletingLastPathComponent(),
                                      fileName: name, excluding: request.url)
                outcomes.append(renameOne(request.url, to: free))
            } else {
                outcomes.append(renameOne(request.url, to: request.newName))
            }
            onProgress?(index + 1)
        }
        return outcomes
    }

    nonisolated private static func isSameFile(_ a: URL, _ b: URL) -> Bool {
        func id(_ u: URL) -> (dev_t, ino_t)? {
            var s = stat()
            return lstat(u.path, &s) == 0 ? (s.st_dev, s.st_ino) : nil
        }
        guard let x = id(a), let y = id(b) else { return false }
        return x == y
    }

    /// A non-colliding name in `dir` (appends " 1", " 2"…), ignoring the source.
    nonisolated static func uniqueName(in dir: URL, fileName: String, excluding source: URL) -> String {
        let fm = FileManager.default
        let ns = fileName as NSString
        let ext = ns.pathExtension
        let base = ns.deletingPathExtension
        func make(_ n: Int) -> String {
            let stem = n == 0 ? base : "\(base) \(n)"
            return ext.isEmpty ? stem : "\(stem).\(ext)"
        }
        var n = 0
        while true {
            let candidate = make(n)
            let dest = dir.appendingPathComponent(candidate)
            // Same FILE, not same URL: on a case-insensitive volume a case-only
            // rename (report.pdf → Report.pdf) "exists" under a different URL.
            if !fm.fileExists(atPath: dest.path) || dest == source || isSameFile(dest, source) {
                return candidate
            }
            n += 1
        }
    }
}
