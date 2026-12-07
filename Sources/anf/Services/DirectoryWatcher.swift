import Foundation
import CoreServices

/// Watches a SINGLE directory for changes and fires `onChange` (coalesced), so an
/// open tab refreshes when another app creates/moves/deletes a file in the folder
/// you're looking at.
///
/// Two implementations, chosen by volume:
/// - `FSEventDirectoryWatcher` for LOCAL volumes — `FSEventStreamCreate`, no file
///   descriptors, kernel-coalesced.
/// - `PollingDirectoryWatcher` for NETWORK mounts (SMB/AFP/NFS), where no kernel
///   notification API fires at all — the limitation is in the protocol, not the
///   API (Finder itself doesn't live-update a network share either). We re-list
///   on a low-frequency timer and diff a cheap signature.
///
/// Pick one with `DirectoryWatcherFactory.make(for:)`. `onChange` is delivered on
/// a background queue — hop to the main actor before touching the model.
///
/// `start` may BLOCK: the polling watcher takes a full listing of the folder as
/// its baseline before returning (so no change can slip in unseen between
/// "started" and "armed"), and that listing is seconds on a big SMB folder and
/// unbounded on a mount that just stalled. Call it OFF the main thread, then
/// hand the started watcher to its owner. `stop` never blocks.
protocol DirectoryWatcher: AnyObject, Sendable {
    func start(_ url: URL, onChange: @escaping @Sendable () -> Void)
    func stop()
}

/// What kind of volume a path lives on, as far as the filesystem will say.
enum VolumeLocality: Equatable, Sendable {
    /// The path answered and its volume is local.
    case local
    /// The path answered from a network volume — or it didn't answer, but lies
    /// under a network mount point we have seen before that is no longer
    /// mounted/answering (the share dropped; this is still a network folder).
    case network
    /// The path does not exist and nothing says a network share used to be
    /// there: a deleted folder. Not a network outage.
    case missing
    /// The volume gave no usable answer (timeout, I/O error, permission) and
    /// we have no history for the path.
    case unknown

    /// FSEvents can only serve a local volume. `.missing` is a local question
    /// too (the stream's watch-root flag reports the folder coming back);
    /// `.unknown` polls, which works on anything.
    var usesFSEvents: Bool { self == .local || self == .missing }
}

/// One `statfs(2)` result, reduced to what locality detection needs.
enum StatfsAnswer: Equatable, Sendable {
    case mounted(local: Bool, mountPoint: String)
    case missing   // ENOENT / ENOTDIR — the path itself is gone
    case failed    // anything else — the volume didn't give an answer
}

enum DirectoryWatcherFactory {
    /// Local volume → FSEvents; network/unknown → polling. NOTE: probing the
    /// volume can block on a stalled mount — call OFF the main thread.
    static func make(for url: URL) -> DirectoryWatcher {
        make(locality(of: url))
    }

    static func make(_ locality: VolumeLocality) -> DirectoryWatcher {
        locality.usesFSEvents ? FSEventDirectoryWatcher() : PollingDirectoryWatcher()
    }

    /// True when FSEvents should serve `url` — see `VolumeLocality.usesFSEvents`.
    /// A volume that gives no answer is NOT reported local: polling is the safe
    /// choice there. Blocks on a stalled mount — call OFF the main thread.
    static func isLocalVolume(_ url: URL) -> Bool {
        locality(of: url).usesFSEvents
    }

    /// Classify `url`'s volume. Blocks on a stalled mount — OFF the main thread.
    ///
    /// `statfs` (not `resourceValues(.volumeIsLocalKey)`): the Foundation call
    /// simply throws for a path that doesn't exist, and "threw" was read as
    /// "local" — so a network tab whose share wasn't mounted yet got persisted
    /// as a local tab and then dropped on the following launch, and showed "no
    /// permission" instead of the reconnect card. `statfs` says WHY it failed,
    /// and the mount point it reports lets a later miss be matched to a share.
    static func locality(of url: URL) -> VolumeLocality {
        let path = url.path
        let answer = statfsAnswer(path)
        switch answer {
        case .mounted(let local, let mountPoint):
            // Keep the memory honest in both directions: a USB disk later
            // mounted where a share used to be must not inherit its history.
            if local { NetworkMountMemory.forget(mountPoint) }
            else { NetworkMountMemory.remember(mountPoint) }
        case .missing, .failed:
            break
        }
        let known = NetworkMountMemory.mount(covering: path, among: NetworkMountMemory.all())
        return classify(path: answer, knownMount: known,
                        mountAnswer: { known.map(statfsAnswer) ?? .missing })
    }

    /// Pure decision behind `locality(of:)`. `knownMount` is the remembered
    /// network mount point covering the path (if any); `mountAnswer` stats it
    /// and is only consulted when the path itself is missing.
    static func classify(path: StatfsAnswer, knownMount: String?,
                         mountAnswer: () -> StatfsAnswer) -> VolumeLocality {
        switch path {
        case .mounted(let local, _):
            return local ? .local : .network
        case .failed:
            return knownMount == nil ? .unknown : .network
        case .missing:
            guard let knownMount else { return .missing }
            // The share is still mounted right where we remember it, so the
            // volume is fine and it's only this folder that was deleted.
            if case .mounted(local: false, mountPoint: knownMount) = mountAnswer() { return .missing }
            return .network   // mount point gone / replaced / silent → share dropped
        }
    }

    static func statfsAnswer(_ path: String) -> StatfsAnswer {
        var s = statfs()
        guard statfs(path, &s) == 0 else {
            return (errno == ENOENT || errno == ENOTDIR) ? .missing : .failed
        }
        let mountPoint = withUnsafePointer(to: &s.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return .mounted(local: s.f_flags & UInt32(MNT_LOCAL) != 0, mountPoint: mountPoint)
    }
}

/// Mount points that have answered as NETWORK volumes, remembered across
/// launches. A share that isn't mounted leaves no trace in the filesystem — its
/// folder under /Volumes is simply absent, exactly like a deleted local folder —
/// so history is the only way to tell "the NAS isn't connected yet" from "this
/// folder is gone". Small and bounded; oldest entries fall off.
enum NetworkMountMemory {
    private static let defaultsKey = "anf.networkMounts"
    private static let capacity = 32
    private static let lock = NSLock()
    nonisolated(unsafe) private static var loaded: [String]?

    static func all() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        return Set(mounts())
    }

    static func remember(_ mountPoint: String) {
        guard mountPoint != "/", !mountPoint.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        let current = mounts()
        guard current.last != mountPoint else { return }   // hot path: already newest
        store(Array((current.filter { $0 != mountPoint } + [mountPoint]).suffix(capacity)))
    }

    static func forget(_ mountPoint: String) {
        lock.lock(); defer { lock.unlock() }
        let current = mounts()
        guard current.contains(mountPoint) else { return }
        store(current.filter { $0 != mountPoint })
    }

    /// The deepest remembered mount point that is `path` or an ancestor of it.
    /// Pure — matches whole path components ("/Volumes/nas" ≠ "/Volumes/nas2").
    static func mount(covering path: String, among mounts: Set<String>) -> String? {
        mounts.filter { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
            .max { $0.count < $1.count }
    }

    // Callers hold `lock`.
    private static func mounts() -> [String] {
        if let loaded { return loaded }
        let stored = UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []
        loaded = stored
        return stored
    }

    private static func store(_ mounts: [String]) {
        loaded = mounts
        UserDefaults.standard.set(mounts, forKey: defaultsKey)
    }
}

/// What a watcher last saw of its folder, and whether a new look differs.
/// The signature is OPTIONAL — nil means "the folder could not be listed" — so a
/// folder that is deleted, renamed or unmounted reads as a change like any
/// other. (It used to be the integer 0, which was also the unseeded baseline:
/// a folder that vanished before any other event compared equal and the tab
/// kept showing the dead listing.)
struct WatchBaseline: Sendable {
    private var seeded = false
    private var last: Int?

    /// Adopt `now` as the baseline without reporting a change.
    mutating func seed(_ now: Int?) {
        seeded = true
        last = now
    }

    /// Record `now`; true when it differs from the last look. An unseeded
    /// baseline always reports a change, so the first look reconciles.
    mutating func changed(to now: Int?) -> Bool {
        defer { seed(now) }
        return !seeded || now != last
    }
}

/// FSEvents-backed watcher for local volumes.
/// `start`/`stop` are called by one owner at a time (started off-main, then
/// handed to the main actor); the baseline is confined to `queue`.
final class FSEventDirectoryWatcher: DirectoryWatcher, @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "anf.fswatch", qos: .utility)

    /// Boxes the Swift closure so it can ride through the C `info` pointer.
    private final class Box { let fn: @Sendable () -> Void; init(_ f: @escaping @Sendable () -> Void) { fn = f } }
    /// Last seen content signature — mutated only on `queue` (single-threaded),
    /// so a content-preserving FSEvent burst doesn't reload the UI forever.
    private final class SigHolder: @unchecked Sendable { var baseline = WatchBaseline() }

    func start(_ url: URL, onChange: @escaping @Sendable () -> Void) {
        stop()
        // FSEvents fire for metadata/atime/.DS_Store touches and other background
        // activity that doesn't change the visible listing. Without a guard, a
        // folder the system keeps touching (e.g. Desktop) reloads the UI every
        // 0.2s forever, which cancels in-flight interactions like drag (#76).
        // Re-list and compare a content signature; only notify on a real change —
        // the same dedup the polling watcher already does.
        // Leave the baseline UNSEEDED rather than taking the current signature, so
        // the FIRST fs event always fires exactly one reconciling reload. This closes
        // the race where a change lands between the displayed listing being read and
        // the watcher starting — otherwise that change's signature would already be
        // the baseline and the listing would stay permanently stale (#76). After the
        // first event the cached signature dedups the rest, so no storm returns.
        let sig = SigHolder()
        let gate: @Sendable () -> Void = {
            guard sig.baseline.changed(to: PollingDirectoryWatcher.signature(of: url)) else { return }
            onChange()
        }
        let info = Unmanaged.passRetained(Box(gate)).toOpaque()
        var ctx = FSEventStreamContext(
            version: 0, info: info, retain: nil,
            release: { ptr in if let ptr { Unmanaged<Box>.fromOpaque(ptr).release() } },
            copyDescription: nil)
        // No captures → converts to a C function pointer. We re-list the whole
        // folder on any event, so the event paths are ignored.
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<Box>.fromOpaque(info).takeUnretainedValue().fn()
        }
        let flags = UInt32(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
        guard let s = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &ctx,
            [url.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.2,                      // latency: coalesces bursts for free
            flags) else {
            Unmanaged<Box>.fromOpaque(info).release()
            return
        }
        FSEventStreamSetDispatchQueue(s, queue)
        FSEventStreamStart(s)
        stream = s
    }

    func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)   // fires ctx.release → frees the Box
        FSEventStreamRelease(s)
        stream = nil
    }

    deinit { stop() }
}

/// Timer-polling watcher for network mounts (and any volume FSEvents can't serve).
final class PollingDirectoryWatcher: DirectoryWatcher, @unchecked Sendable {
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "anf.pollwatch", qos: .utility)
    private let interval: TimeInterval

    /// The baseline for one `start`. Read and written ONLY on `queue` — it used
    /// to be a plain property written by `start` (main thread) and by the timer
    /// handler (the queue) with nothing serializing the two.
    private final class State: @unchecked Sendable { var baseline = WatchBaseline() }

    init(interval: TimeInterval = 4) { self.interval = interval }

    func start(_ url: URL, onChange: @escaping @Sendable () -> Void) {
        stop()
        let state = State()
        // The baseline listing runs on the watcher's own queue, and the caller
        // waits for it: once `start` returns the watcher is armed, so a change
        // made right after can't predate the baseline and go unseen. That wait
        // is a full directory read of a NETWORK folder — hence "call off-main".
        queue.sync { state.baseline.seed(Self.signature(of: url)) }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(500))
        t.setEventHandler {
            if state.baseline.changed(to: Self.signature(of: url)) { onChange() }
        }
        timer = t
        t.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    deinit { stop() }

    /// A cheap content fingerprint: entry count plus each name/size/mtime. Uses
    /// the same `getattrlistbulk` bulk read the listing does (works over SMB).
    /// nil when the folder can't be listed (gone, unmounted, unreadable) — kept
    /// distinct from every real fingerprint so disappearing counts as a change.
    static func signature(of url: URL) -> Int? {
        guard let entries = FastDirRead.list(path: url.path) else { return nil }
        var h = Hasher()
        h.combine(entries.count)
        for e in entries {
            h.combine(e.name)
            h.combine(e.size)
            h.combine(e.modified)
        }
        return h.finalize()
    }
}
