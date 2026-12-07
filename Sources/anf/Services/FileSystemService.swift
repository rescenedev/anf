import Foundation

/// Where potentially-blocking filesystem calls run instead of the Swift
/// cooperative pool. That pool is only core-count wide and its threads must
/// never block: a directory read, `statfs` or volume `resourceValues` against a
/// dead network mount sits in the kernel for the mount's full timeout (tens of
/// seconds), and a quad workspace parked on an offline NAS could park enough of
/// them to starve listings and sorts for perfectly healthy local panes.
///
/// Each lane is a concurrent GCD queue with a hard cap on in-flight jobs (the
/// rest wait FIFO), so a dead mount can pin at most `width` threads — GCD's own
/// thread ceiling is shared with the whole app. Listings and probes get separate
/// lanes so a pile of stuck probes can't delay a listing, or the reverse.
final class BlockingIO: @unchecked Sendable {
    /// Directory reads — the path a navigation waits on.
    static let listing = BlockingIO(label: "anf.io.listing", width: 16, qos: .userInitiated)
    /// Small volume/path questions (free space, locality, reachability).
    static let probe = BlockingIO(label: "anf.io.probe", width: 16, qos: .utility)

    private let queue: DispatchQueue
    private let width: Int
    private let lock = NSLock()
    private var running = 0
    private var waiting: [@Sendable () -> Void] = []

    init(label: String, width: Int, qos: DispatchQoS) {
        self.queue = DispatchQueue(label: label, qos: qos, attributes: .concurrent)
        self.width = max(1, width)
    }

    /// Run `work` on this lane and resume the caller with its result. The
    /// awaiting task suspends (freeing its cooperative thread) for as long as
    /// the syscall blocks.
    func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { cont in
            submit { cont.resume(returning: work()) }
        }
    }

    /// Callback form of `run`, for callers that aren't async.
    func submit(_ job: @escaping @Sendable () -> Void) {
        lock.lock()
        if running < width {
            running += 1
            lock.unlock()
            start(job)
        } else {
            waiting.append(job)
            lock.unlock()
        }
    }

    private func start(_ job: @escaping @Sendable () -> Void) {
        queue.async {
            job()
            self.finished()
        }
    }

    /// A slot freed up: hand it straight to the oldest waiter, if any.
    private func finished() {
        lock.lock()
        if waiting.isEmpty {
            running -= 1
            lock.unlock()
        } else {
            let next = waiting.removeFirst()
            lock.unlock()
            start(next)
        }
    }
}

/// One directory read. `complete == false` means the folder could not be read in
/// full (it vanished, the volume dropped mid-read, permission was refused…) —
/// `items` is then EMPTY, never a truncated listing, so nothing half-read can be
/// painted or cached as if it were the whole folder.
struct DirectoryListing: Sendable {
    let items: [FileItem]
    let complete: Bool

    static let failed = DirectoryListing(items: [], complete: false)
}

/// Directory loading off the main thread. Stateless + Sendable.
struct FileSystemService: Sendable {

    /// Reads the contents of `url`, prefetching all resource keys in one shot so each
    /// `FileItem` is built without extra stat() calls. Runs off the cooperative pool.
    func contents(of url: URL, showHidden: Bool) async -> [FileItem] {
        await BlockingIO.listing.run {
            let fm = FileManager.default
            var options: FileManager.DirectoryEnumerationOptions = [.skipsSubdirectoryDescendants]
            if !showHidden { options.insert(.skipsHiddenFiles) }

            guard let urls = try? fm.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: Array(FileItem.resourceKeys),
                options: options
            ) else { return [] }

            return urls.compactMap { FileItem(url: $0) }
        }
    }

    /// Fast first-pass listing: only the keys needed to render names and sort
    /// (folder-ness), so a directory with tens of thousands of entries paints
    /// almost instantly. A folder that can't be read yields `[]`; use
    /// `listFast` when that must be told apart from a genuinely empty one.
    func contentsFast(of url: URL, showHidden: Bool) async -> [FileItem] {
        await listFast(of: url, showHidden: showHidden).items
    }

    /// `contentsFast` plus whether the read actually covered the whole folder.
    func listFast(of url: URL, showHidden: Bool) async -> DirectoryListing {
        await BlockingIO.listing.run { Self.listFastSync(of: url, showHidden: showHidden) }
    }

    /// Sync body of `listFast` — blocks for as long as the volume does, so only
    /// ever call it from a `BlockingIO` lane (or a test).
    static func listFastSync(of url: URL, showHidden: Bool) -> DirectoryListing {
        // In a vault, the .git store and .gitignore are anf's plumbing — drop
        // them unconditionally (even with hidden files shown) so the user
        // never sees that Git is running underneath.
        let vault = VaultService.isVault(url)
        @inline(__always) func vaultHidden(_ name: String) -> Bool {
            vault && (name == ".git" || name == ".gitignore")
        }
        // Windows leaves $RECYCLE.BIN-style clutter on volumes it touches;
        // hide it with dot-files unless "show hidden" is on (issue #53).
        @inline(__always) func winHidden(_ name: String) -> Bool {
            !showHidden && WindowsSystemFiles.isHidden(name)
        }
        // Native bulk read (no per-item stat). Falls back to FileManager if
        // getattrlistbulk is unavailable for this volume — or broke part-way,
        // in which case the half-read entries are discarded, not shown.
        if let entries = FastDirRead.list(path: url.path) {
            let parentPath = url.path
            // Build the items across all cores — URL construction alone is
            // ~100ms for 26k entries, so parallelising it is a real win.
            var out = [FileItem?](repeating: nil, count: entries.count)
            out.withUnsafeMutableBufferPointer { buf in
                // Each iteration writes only its own slot, so sharing the
                // buffer across the workers is race-free.
                nonisolated(unsafe) let slots = buf
                DispatchQueue.concurrentPerform(iterations: entries.count) { i in
                    let e = entries[i]
                    if (showHidden || !e.isHidden) && !vaultHidden(e.name) && !winHidden(e.name) {
                        slots[i] = FileItem.fast(parentPath: parentPath, entry: e)
                    }
                }
            }
            return DirectoryListing(items: out.compactMap { $0 }, complete: true)
        }
        let fm = FileManager.default
        var options: FileManager.DirectoryEnumerationOptions = [.skipsSubdirectoryDescendants]
        if !showHidden { options.insert(.skipsHiddenFiles) }
        guard let urls = try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: Array(FileItem.fastKeys),
            options: options
        ) else { return .failed }
        let items = urls.compactMap { u -> FileItem? in
            let name = u.lastPathComponent
            return (vaultHidden(name) || winHidden(name)) ? nil : FileItem(fastURL: u)
        }
        return DirectoryListing(items: items, complete: true)
    }

    /// Recursively sum the allocated size of everything under `url`. Off the main thread.
    func directorySize(of url: URL) async -> Int64 {
        // A whole-tree walk can run for minutes (and hang on a dead mount), so
        // it gets neither a cooperative thread nor one of the bounded lanes.
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                cont.resume(returning: Self.directorySizeSync(of: url))
            }
        }
    }

    /// Sync body: NSDirectoryEnumerator's iteration is sync-only API, so keep the
    /// whole walk in a synchronous frame rather than inside the async closure.
    private static func directorySizeSync(of url: URL) -> Int64 {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey]
        guard let en = fm.enumerator(at: url, includingPropertiesForKeys: Array(keys),
                                     options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in en {
            let v = try? f.resourceValues(forKeys: keys)
            if v?.isRegularFile == true {
                total += Int64(v?.totalFileAllocatedSize ?? v?.fileSize ?? 0)
            }
        }
        return total
    }

    /// Filter by name (if any) then sort. Pure + Sendable so it can run off the
    /// main thread for large directories.
    func filteredSorted(_ items: [FileItem], filter: String, by order: SortOrder) -> [FileItem] {
        var result = items
        if !filter.isEmpty {
            result = result.filter { $0.name.localizedCaseInsensitiveContains(filter) }
        }
        // Fast path for the common name sort — see fastNameSort below.
        if order.key == .name {
            return Self.fastNameSort(result, ascending: order.ascending)
        }
        return sorted(result, by: order)
    }

    /// Name sort an order of magnitude faster than per-comparison collation: the
    /// first 16 lowercased UTF-8 bytes pack into two big-endian UInt64s, so the
    /// vast majority of the ~n·log n comparisons are two integer compares; only
    /// same-prefix ties fall back to a memcmp of the full key. Keys build in
    /// parallel. For NFC text (incl. Hangul, dictionary-ordered in Unicode) byte
    /// order matches expectations. 26k Hangul names: ~480ms → ~40ms.
    /// Natural-sort key for `name` (issue #34): each maximal run of ASCII digits
    /// is encoded as `0x00` marker + significant-digit count + the digits +
    /// original length, so comparing two keys byte-wise orders numbers
    /// numerically ("2" < "10") while everything else stays lowercased byte order
    /// (unchanged for non-numeric names like Hangul). The 0x00 marker can't appear
    /// in a real filename, so it never collides; it sorts numbers before letters,
    /// matching localizedStandardCompare. The trailing original-length byte breaks
    /// ties between leading-zero variants ("1" before "01").
    static func naturalKey(_ name: String) -> [UInt8] {
        let b = Array(name.lowercased().utf8)
        var key: [UInt8] = []
        key.reserveCapacity(b.count + 8)
        var i = 0
        while i < b.count {
            if b[i] >= 0x30 && b[i] <= 0x39 {   // ASCII digit run
                var j = i
                while j < b.count, b[j] >= 0x30, b[j] <= 0x39 { j += 1 }
                let origLen = j - i
                var s = i
                while s < j - 1 && b[s] == 0x30 { s += 1 }   // drop leading zeros for value
                key.append(0x00)                              // numeric-run marker
                key.append(UInt8(min(j - s, 250)))           // significant-digit count
                key.append(contentsOf: b[s..<j])             // the digits
                key.append(UInt8(min(origLen, 250)))         // tiebreak: original length
                i = j
            } else {
                key.append(b[i]); i += 1
            }
        }
        return key
    }

    static func fastNameSort(_ items: [FileItem], ascending asc: Bool) -> [FileItem] {
        struct Key {
            var hi: UInt64 = 0, lo: UInt64 = 0
            var full: [UInt8] = []
            var dir = false
            var idx: Int32 = 0
        }
        let n = items.count
        var keys = [Key](repeating: Key(), count: n)
        keys.withUnsafeMutableBufferPointer { buf in
            let chunks = max(1, min(8, n / 2_048))
            let per = (n + chunks - 1) / chunks
            DispatchQueue.concurrentPerform(iterations: chunks) { c in
                for i in (c * per) ..< min((c + 1) * per, n) {
                    var k = Key(dir: items[i].isBrowsableContainer, idx: Int32(i))
                    k.full = naturalKey(items[i].name)
                    for (j, byte) in k.full.prefix(16).enumerated() {
                        if j < 8 { k.hi |= UInt64(byte) << (56 - j * 8) }
                        else { k.lo |= UInt64(byte) << (56 - (j - 8) * 8) }
                    }
                    buf[i] = k
                }
            }
        }
        keys.sort { a, b in
            if a.dir != b.dir { return a.dir }            // folders first, always
            if a.hi != b.hi { return asc ? a.hi < b.hi : a.hi > b.hi }
            if a.lo != b.lo { return asc ? a.lo < b.lo : a.lo > b.lo }
            let cmp = a.full.withUnsafeBufferPointer { ab in
                b.full.withUnsafeBufferPointer { bb -> Int32 in
                    let m = min(ab.count, bb.count)
                    let c = m == 0 ? 0 : memcmp(ab.baseAddress!, bb.baseAddress!, m)
                    if c != 0 { return c }
                    return Int32(ab.count) - Int32(bb.count)
                }
            }
            if cmp == 0 { return false }
            return asc ? cmp < 0 : cmp > 0
        }
        return keys.map { items[Int($0.idx)] }
    }

    /// Sort a snapshot. Directories always float to the top, matching Finder behaviour.
    ///
    /// Descending is the ascending comparison with its operands SWAPPED, never
    /// `!ascending(a, b)`: negation answers "a before b" for equal keys in both
    /// directions, which is not a strict weak ordering — and every folder ties
    /// on size 0, so sorting a folder-heavy listing by size was undefined
    /// behaviour for the sort (arbitrary order that changed between reloads).
    /// Ties fall back to name order, then to input position, so equal keys
    /// always come out the same way.
    func sorted(_ items: [FileItem], by order: SortOrder) -> [FileItem] {
        // Size and kind tie constantly (a 26k folder-only listing sorted by size
        // is nothing BUT ties), so name-order the input once and let the index
        // tiebreak below BE the name tiebreak — far cheaper than a collation
        // call per tied pair. Dates rarely tie, so there the pre-pass would be
        // pure overhead; a tie falls back to comparing the two names directly.
        let presorted = order.key == .size || order.key == .kind
        let base = presorted ? Self.fastNameSort(items, ascending: true) : items
        let compare = Self.comparator(for: order.key)
        let nameBreaksTies = order.key == .dateModified
        let indexed = base.indices.sorted { i, j in
            let a = base[i], b = base[j]
            if a.isBrowsableContainer != b.isBrowsableContainer {
                return a.isBrowsableContainer
            }
            switch order.ascending ? compare(a, b) : compare(b, a) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: break
            }
            if nameBreaksTies {
                switch a.name.localizedStandardCompare(b.name) {
                case .orderedAscending: return true
                case .orderedDescending: return false
                case .orderedSame: break
                }
            }
            return i < j
        }
        return indexed.map { base[$0] }
    }

    /// Three-way ascending comparison for `key` — three-way (not a Bool) so a
    /// tie is visible to the caller and each pair is compared only once.
    private static func comparator(for key: SortKey) -> (FileItem, FileItem) -> ComparisonResult {
        func threeWay<V: Comparable>(_ x: V, _ y: V) -> ComparisonResult {
            x < y ? .orderedAscending : (y < x ? .orderedDescending : .orderedSame)
        }
        switch key {
        case .name:
            return { $0.name.localizedStandardCompare($1.name) }
        case .dateModified:
            return { threeWay($0.modified, $1.modified) }
        case .size:
            return { threeWay($0.size, $1.size) }
        case .kind:
            return {
                let ka = $0.contentType?.localizedDescription ?? $0.ext
                let kb = $1.contentType?.localizedDescription ?? $1.ext
                return ka.localizedStandardCompare(kb)
            }
        }
    }
}
