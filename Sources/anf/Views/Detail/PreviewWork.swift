import Foundation

/// Reads at most `cap` bytes of a file for the "capped" text previews.
///
/// The previews used to do `Data(contentsOf:options: .mappedIfSafe)` and THEN
/// `prefix(cap)`. `.mappedIfSafe` only maps files on internal fixed disks — on
/// SMB/NAS/USB it reads the whole file, so selecting a 20 GB log pulled 20 GB
/// into RAM to show 512 KB of it. A FileHandle read stops at the cap no matter
/// where the file lives.
enum BoundedFileRead {
    struct Result: Equatable, Sendable {
        let data: Data
        /// True when the file holds more than `data` (the preview shows a
        /// "truncated" footer / JSON falls back to plain text).
        let truncated: Bool
    }

    /// Chunked so a cancelled preview stops pulling bytes off a slow share
    /// instead of finishing a multi-megabyte read nobody will look at.
    private static let chunk = 256 * 1024

    /// nil when the file can't be opened, or the caller cancelled mid-read.
    static func read(_ url: URL, cap: Int,
                     isCancelled: () -> Bool = { false }) -> Result? {
        guard cap >= 0, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        // One byte past the cap tells "exactly cap" from "more than cap" even
        // when the size attribute is unavailable or stale (growing log, FUSE).
        let want = cap + 1
        var data = Data()
        while data.count < want {
            if isCancelled() { return nil }
            guard let part = try? handle.read(upToCount: min(chunk, want - data.count)),
                  !part.isEmpty else { break }
            data.append(part)
        }
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size]
                    as? NSNumber)?.intValue ?? 0
        let truncated = data.count > cap || size > cap
        return Result(data: data.count > cap ? Data(data.prefix(cap)) : data, truncated: truncated)
    }
}

/// Pure pacing rule for inspector preview work (tested): a lone selection
/// starts its extraction immediately, but one that follows another within
/// `burstWindow` (a held arrow key) waits `settle` first — and is cancelled
/// during that wait if the selection moves on, so rows the cursor merely
/// passes never start an OCR / unzip at all. Same idea as QLLoadPacing.
enum PreviewPacing {
    static let burstWindow: Double = 0.30
    static let settle: Double = 0.12

    static func delay(sinceLastRequest elapsed: Double) -> Double {
        elapsed >= burstWindow ? 0 : settle
    }
}

/// Runs blocking preview extraction (bounded file reads, OCR, `unzip` +
/// waitUntilExit, NSCondition waits in the text caches) for the inspector.
///
/// Two problems with the `Task.detached { … }.value` it replaces:
///  - `.task(id:)` cancellation never reached the detached task, so holding ↓
///    through 200 photos ran 200 accurate-OCR passes to completion;
///  - each one BLOCKED a cooperative-pool thread. That pool is only as wide as
///    the core count, so directory sorts for big folders queued behind them.
/// Here the work runs on a dedicated, narrow OperationQueue (plain GCD
/// threads, not the cooperative pool) bridged by a continuation; a job whose
/// task was cancelled before it reached the front of the queue is skipped
/// outright, and a running job gets the `CancelFlag` to poll between stages or
/// hand to ExternalTools (which kills the child process when it is set).
///
/// BlockingWork (ProcessRunner.swift) is the general-purpose version of this
/// bridge; previews add the narrow queue and the skip-if-already-cancelled
/// check because a held arrow key enqueues work far faster than it completes.
enum PreviewWork {
    /// Narrow on purpose: these jobs are I/O- or Vision-bound, and anything
    /// queued behind a cancelled selection is dropped without running.
    private static let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "anf.preview-work"
        q.maxConcurrentOperationCount = 3
        q.qualityOfService = .userInitiated
        return q
    }()

    @MainActor private static var lastRequest: Double = 0

    /// nil = cancelled (the selection moved on); the caller must not apply it.
    @MainActor
    static func run<T: Sendable>(
        _ body: @escaping @Sendable (CancelFlag) -> T
    ) async -> T? {
        let now = Date.timeIntervalSinceReferenceDate
        let wait = PreviewPacing.delay(sinceLastRequest: now - lastRequest)
        lastRequest = now
        if wait > 0 {
            // Throws on cancellation — exactly the "passed-over row" case.
            guard (try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))) != nil else { return nil }
        }
        return await perform(body)
    }

    /// The queue hop without the pacing — separate so tests can drive it.
    static func perform<T: Sendable>(
        _ body: @escaping @Sendable (CancelFlag) -> T
    ) async -> T? {
        let flag = CancelFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
                queue.addOperation {
                    guard !flag.isSet else { cont.resume(returning: nil); return }
                    let value = body(flag)
                    cont.resume(returning: flag.isSet ? nil : value)
                }
            }
        } onCancel: {
            flag.set()
        }
    }
}
