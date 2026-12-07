import Foundation

/// Extracted document bodies (path + mtime keyed), shared by the palette's
/// content search and the inspector preview. Without it every keystroke in the
/// palette re-extracted every PDF/office file in scope — typing a 4-character
/// query meant 4 full extraction sweeps. With it only the first sweep pays;
/// the rest match against cached text in microseconds.
final class DocumentTextCache: @unchecked Sendable {
    static let shared = DocumentTextCache()

    private let cond = NSCondition()
    private var map: [String: (mtime: Date, text: String)] = [:]
    private var inFlight: Set<String> = []  // being extracted right now
    // Entry count alone was the only bound, on the assumption that bodies are
    // tens of KB — but a 200-page PDF or a big xlsx is several MB of text, and
    // 256 of those held hundreds of MB for the life of the app.
    private var lru = CostBoundedLRU(maxCount: 256, maxCost: 48 * 1024 * 1024)

    /// Cached body text, extracting (and caching — including empty results,
    /// so unextractable files aren't retried) on miss. Safe to call from
    /// concurrent sweeps: when two overlapping queries hit the same file, the
    /// second WAITS for the first extraction instead of duplicating the work
    /// (a stacked cold sweep used to extract the same big PDF twice).
    ///
    /// `cancel` (inspector previews): when set mid-extraction the child `unzip`
    /// is killed and the partial body is NOT cached — caching it would pin a
    /// truncated/empty result on a file the user simply arrowed past.
    func text(for url: URL, cancel: CancelFlag? = nil) -> String? {
        let path = url.path
        let mtime = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate]
            as? Date ?? .distantPast

        cond.lock()
        while inFlight.contains(path) { cond.wait() }
        if let hit = map[path], hit.mtime == mtime {
            lru.touch(path)
            let text = hit.text
            cond.unlock()
            return text.isEmpty ? nil : text
        }
        inFlight.insert(path)
        cond.unlock()

        let extracted = DocumentText.extract(url, cancel: cancel) ?? ""

        cond.lock()
        if cancel?.isSet == true {
            inFlight.remove(path)
            cond.broadcast()
            cond.unlock()
            return nil
        }
        map[path] = (mtime, extracted)
        for evicted in lru.insert(path, cost: extracted.utf8.count) {
            map.removeValue(forKey: evicted)
        }
        inFlight.remove(path)
        cond.broadcast()
        cond.unlock()
        return extracted.isEmpty ? nil : extracted
    }
}

/// LRU bookkeeping bounded by entry count AND total cost (bytes), shared by the
/// text / OCR / label caches. Holds keys only — the owning cache keeps the
/// values and drops whatever `insert` reports evicted. Not thread-safe: each
/// cache mutates it under its own lock.
struct CostBoundedLRU {
    let maxCount: Int
    let maxCost: Int
    private var order: [String] = []        // most recently used last
    private var costs: [String: Int] = [:]
    private(set) var totalCost = 0

    init(maxCount: Int, maxCost: Int) {
        self.maxCount = maxCount
        self.maxCost = maxCost
    }

    var count: Int { order.count }

    /// Mark `key` most recently used (no-op for an unknown key).
    mutating func touch(_ key: String) {
        guard costs[key] != nil else { return }
        order.removeAll { $0 == key }
        order.append(key)
    }

    /// Record `key` (new or replaced) as most recent and return the keys that
    /// must be dropped to get back under both bounds. `key` itself is never
    /// evicted: one oversized document stays cached (re-extracting it on every
    /// lookup would be worse) and simply pushes everything else out.
    mutating func insert(_ key: String, cost: Int) -> [String] {
        totalCost += max(cost, 0) - (costs[key] ?? 0)
        costs[key] = max(cost, 0)
        order.removeAll { $0 == key }
        order.append(key)
        var evicted: [String] = []
        while order.count > 1, order.count > maxCount || totalCost > maxCost {
            let victim = order.removeFirst()
            totalCost -= costs.removeValue(forKey: victim) ?? 0
            evicted.append(victim)
        }
        return evicted
    }
}
