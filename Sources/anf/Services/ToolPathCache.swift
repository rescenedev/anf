import Foundation

/// Caches "where is tool X installed" lookups.
///
/// The lookup stats every candidate directory, and callers ask on the main
/// thread constantly (`FileIndex.build` runs on every activity). One PATH entry
/// on a dead network mount turned each of those stats into a multi-second UI
/// freeze. So:
///
/// - a known answer is returned immediately and, once older than `ttl`, refreshed
///   in the background (installing or removing a tool is picked up within one
///   TTL, without the caller ever waiting);
/// - the very first lookup waits at most `firstLookupTimeout` for an answer; if
///   the filesystem doesn't respond in time the tool counts as "not installed"
///   for now, and the real answer lands in the cache whenever the stat returns;
/// - at most one lookup per tool is ever in flight; callers arriving during
///   the first one share its wait window rather than adding their own.
final class ToolPathCache: @unchecked Sendable {
    private struct Entry {
        var path: String?
        var checkedAt: Date
        var refreshing: Bool
        /// False only for the first-lookup placeholder. Until an answer arrives
        /// callers may wait, but never past `waitUntil` — so a dead mount costs
        /// one bounded wait in total, not one per call.
        var answered: Bool
        var waitUntil: Date
    }

    private let ttl: TimeInterval
    private let firstLookupTimeout: TimeInterval
    private let resolve: @Sendable (String) -> String?
    private let condition = NSCondition()
    private var entries: [String: Entry] = [:]

    init(ttl: TimeInterval = 30, firstLookupTimeout: TimeInterval = 1.0,
         resolve: @escaping @Sendable (String) -> String?) {
        self.ttl = ttl
        self.firstLookupTimeout = firstLookupTimeout
        self.resolve = resolve
    }

    func path(_ name: String) -> String? {
        condition.lock(); defer { condition.unlock() }
        let now = Date()
        guard let entry = entries[name] else {
            let waitUntil = now.addingTimeInterval(firstLookupTimeout)
            entries[name] = Entry(path: nil, checkedAt: now, refreshing: true,
                                  answered: false, waitUntil: waitUntil)
            lookUp(name)
            return awaitFirstAnswer(name, until: waitUntil)
        }
        guard entry.answered else { return awaitFirstAnswer(name, until: entry.waitUntil) }
        if now.timeIntervalSince(entry.checkedAt) >= ttl, !entry.refreshing {
            entries[name]?.refreshing = true
            lookUp(name)
        }
        return entry.path
    }

    /// Caller holds `condition`.
    private func awaitFirstAnswer(_ name: String, until deadline: Date) -> String? {
        while entries[name]?.answered == false {
            if !condition.wait(until: deadline) { break }
        }
        return entries[name]?.path
    }

    private func lookUp(_ name: String) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let path = resolve(name)
            condition.lock()
            entries[name] = Entry(path: path, checkedAt: Date(), refreshing: false,
                                  answered: true, waitUntil: .distantPast)
            condition.broadcast()
            condition.unlock()
        }
    }
}
