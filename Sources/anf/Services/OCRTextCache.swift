import Foundation

/// OCR results keyed by path + mtime, shared by content search and (later) the
/// inspector. Mirrors DocumentTextCache: OCR is far heavier than unzip (hundreds
/// of ms per image), so caching matters even more — without it every keystroke
/// in the palette would re-OCR every image in scope. Overlapping sweeps for the
/// same file wait on the first instead of duplicating the work.
final class OCRTextCache: @unchecked Sendable {
    static let shared = OCRTextCache()

    private let cond = NSCondition()
    private var map: [String: (mtime: Date, text: String)] = [:]
    private var inFlight: Set<String> = []
    // OCR text is usually small, so keep plenty cached — but bound the bytes
    // too: scanned full-page documents are tens of KB each.
    private var lru = CostBoundedLRU(maxCount: 512, maxCost: 16 * 1024 * 1024)

    /// Cached OCR text, recognizing (and caching, including empty results) on
    /// miss. Empty is cached too so text-free images aren't re-OCR'd forever.
    func text(for url: URL) -> String? {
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

        let recognized = OCRService.recognizeText(in: url) ?? ""

        cond.lock()
        map[path] = (mtime, recognized)
        for evicted in lru.insert(path, cost: recognized.utf8.count) {
            map.removeValue(forKey: evicted)
        }
        inFlight.remove(path)
        cond.broadcast()
        cond.unlock()
        return recognized.isEmpty ? nil : recognized
    }

    /// Already cached (any mtime)? Lets callers prefer cheap hits without
    /// blocking on a cold OCR pass.
    func cached(for url: URL) -> String? {
        cond.lock(); defer { cond.unlock() }
        return map[url.path]?.text
    }
}
