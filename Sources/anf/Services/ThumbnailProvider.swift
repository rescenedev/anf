import AppKit
import QuickLookThumbnailing

/// Rich Quick Look thumbnails for images/movies/pdf, generated asynchronously and
/// cached by (path + size bucket). Views ask once per appearance; the icon shows
/// instantly and the real thumbnail fades in when ready.
@MainActor
final class ThumbnailProvider {
    static let shared = ThumbnailProvider()
    private let cache = NSCache<NSString, NSImage>()
    private let generator = QLThumbnailGenerator.shared

    private init() {
        // Count alone is not a memory bound — 1,024 retina thumbnails at 168pt
        // can exceed 400MB. Cost-account by bitmap bytes and cap the total.
        cache.countLimit = 1_024
        cache.totalCostLimit = 64 * 1024 * 1024   // 64 MB of pixels
    }

    private static func cost(of image: NSImage) -> Int {
        Int(image.size.width * image.size.height) * 4 * 4   // RGBA × ~2x scale²
    }

    /// Bounds concurrent QL generation. Scrolling an image-heavy folder used to
    /// fire one `generateBestRepresentation` PER visible cell with no ceiling —
    /// hundreds in flight, none cancelled as they scrolled off. A small pool
    /// keeps the generator (and CPU/IO) from being flooded; off-screen cells
    /// just wait their turn or get superseded by `currentID` on arrival.
    private var running = 0
    private let maxConcurrent = 6
    /// Requests waiting for a slot. Served NEWEST-first and cancellable: FIFO
    /// with no cancellation meant a fast scroll through thousands of images
    /// generated every thumbnail it passed before the ones now on screen.
    /// Cells cancel their request on reuse, so this normally holds only live
    /// cells; the bound is a backstop for callers that never cancel.
    private var waiters = ThumbnailWaitQueue<CheckedContinuation<Bool, Never>>(maxPending: 2_048)
    private var nextWaiterID: UInt64 = 0

    /// False = no slot was taken (cancelled, or dropped as the oldest request
    /// of an overfull queue) — the caller must NOT release().
    private func acquire() async -> Bool {
        if Task.isCancelled { return false }
        if running < maxConcurrent { running += 1; return true }
        nextWaiterID &+= 1
        let id = nextWaiterID
        // Resumed with true by release(), which HANDS OFF its slot without
        // decrementing, so the slot is already counted — don't increment here.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                // Cancelled before we got to register: the onCancel hop below
                // would find nothing to remove, so bail here instead.
                if Task.isCancelled { cont.resume(returning: false); return }
                if let dropped = waiters.push(cont, id: id) { dropped.resume(returning: false) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.waiters.remove(id: id)?.resume(returning: false) }
        }
    }
    private func release() {
        // Transfer the slot directly to a waiter rather than decrement-then-let-the-
        // resumed-waiter-reincrement: resume() only schedules the continuation, so in
        // that gap a fresh acquire() could see the lowered count and overshoot the cap.
        if let next = waiters.popNewest() {
            next.resume(returning: true)
        } else {
            running -= 1
        }
    }

    private func key(_ url: URL, _ side: CGFloat) -> NSString {
        "\(url.path)@\(Int(side))" as NSString
    }

    func cached(for item: FileItem, side: CGFloat) -> NSImage? {
        cache.object(forKey: key(item.url, side))
    }

    /// Returns a thumbnail, generating it if needed. `nil` means "use the icon".
    func thumbnail(for item: FileItem, side: CGFloat) async -> NSImage? {
        guard item.supportsThumbnail else { return nil }
        let k = key(item.url, side)
        if let hit = cache.object(forKey: k) { return hit }

        guard await acquire() else { return nil }
        defer { release() }
        // Re-check the cache: while we waited for a slot another request for the
        // same file may have finished.
        if let hit = cache.object(forKey: k) { return hit }
        // Cancelled in the gap between being handed the slot and running.
        if Task.isCancelled { return nil }

        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let req = QLThumbnailGenerator.Request(
            fileAt: item.url,
            size: CGSize(width: side, height: side),
            scale: scale,
            representationTypes: .thumbnail
        )

        // Cancelling the request makes QL call the handler (with an error)
        // promptly, so the slot frees up for a cell that is still on screen.
        let generator = generator
        let image: NSImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                generator.generateBestRepresentation(for: req) { rep, _ in
                    cont.resume(returning: rep?.nsImage)
                }
            }
        } onCancel: {
            generator.cancel(req)
        }
        if let image { cache.setObject(image, forKey: k, cost: Self.cost(of: image)) }
        return image
    }
}

/// Pending-request order for the thumbnail pool, split out so the policy is
/// testable without continuations: newest request is served first, a request
/// can be withdrawn by id, and past `maxPending` the OLDEST one is dropped
/// (it is the least likely to still be on screen).
struct ThumbnailWaitQueue<Payload> {
    let maxPending: Int
    private var entries: [(id: UInt64, payload: Payload)] = []   // newest last

    init(maxPending: Int) { self.maxPending = max(1, maxPending) }

    var count: Int { entries.count }

    /// Enqueue; returns the payload dropped to stay within `maxPending`, if any.
    mutating func push(_ payload: Payload, id: UInt64) -> Payload? {
        entries.append((id, payload))
        return entries.count > maxPending ? entries.removeFirst().payload : nil
    }

    mutating func popNewest() -> Payload? { entries.popLast()?.payload }

    /// Withdraw a cancelled request; nil when it already left the queue.
    mutating func remove(id: UInt64) -> Payload? {
        guard let i = entries.lastIndex(where: { $0.id == id }) else { return nil }
        return entries.remove(at: i).payload
    }
}
