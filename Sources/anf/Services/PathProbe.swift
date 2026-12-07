import Foundation

/// Filesystem checks that won't freeze the UI on a stale network mount.
///
/// `FileManager.fileExists` / volume `resourceValues` block the *calling* thread
/// for the mount's full TCP timeout (tens of seconds) when an SMB/AFP/NFS share
/// has gone away. Run on the main thread — as session restore does on relaunch —
/// that beachballs the whole app when the last folder lived on a now-unreachable
/// share. These run the blocking call on a background queue and give up after a
/// short timeout, treating "no answer in time" as unreachable.
enum PathProbe {
    /// True only if `path` is an existing directory that answered within `timeout`.
    /// A stale mount that never answers is reported unreachable (`false`) rather
    /// than hanging the caller.
    static func isDirectory(_ path: String, timeout: TimeInterval = 1.5) -> Bool {
        run(timeout: timeout, key: Self.statKey(path)) { Self.statIsDirectory(path) } ?? false
    }

    /// True only if `path` can actually be OPENED as a directory within `timeout`.
    /// Unlike `isDirectory` (a `stat`, which the kernel serves from cache for a
    /// disconnected mount's *root*), `opendir` contacts the server — so this is the
    /// reliable "is the volume actually reachable" test, even at the mount root.
    static func canListDirectory(_ path: String, timeout: TimeInterval = 1.5) -> Bool {
        run(timeout: timeout, key: "opendir:" + path) {
            guard let dir = opendir(path) else { return false }
            closedir(dir)
            return true
        } ?? false
    }

    /// Concurrently test many paths, returning the subset that are existing
    /// directories answering within a SINGLE `timeout` window. Session restore on
    /// relaunch validates every saved tab; probing them one-at-a-time summed a
    /// blocking 1.5s per dead-mount tab (a quad Workspace parked on an offline NAS
    /// froze launch for seconds). Probing concurrently bounds the whole restore to
    /// one timeout, and a deleted LOCAL folder still resolves instantly.
    static func existingDirectories(_ paths: [String], timeout: TimeInterval = 1.5) -> Set<String> {
        let unique = Set(paths)
        guard !unique.isEmpty else { return [] }
        // Start (or join) every probe first, THEN wait — one shared deadline.
        let probes = unique.map { path in
            (path, probe(key: Self.statKey(path)) { Self.statIsDirectory(path) })
        }
        let deadline = Date().addingTimeInterval(timeout)
        return Set(probes.compactMap { path, probe in
            probe.wait(until: deadline) == true ? path : nil
        })
    }

    private static func statKey(_ path: String) -> String { "stat:" + path }

    private static func statIsDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// Run `work` on a background queue, returning its result, or `nil` if it
    /// didn't finish within `timeout`. On timeout the worker thread is abandoned
    /// (not cancelled) — it unblocks on its own when the mount finally times out,
    /// which is far cheaper than a frozen UI.
    ///
    /// `key` names what is being probed. While a probe for a key is still
    /// outstanding, later callers WAIT ON THAT ONE instead of starting another:
    /// without it every stall retry abandoned one more thread in `opendir` on a
    /// permanently dead mount (one per backoff tick), until GCD's thread limit
    /// was reached and every queue in the app stalled. With it a dead path costs
    /// exactly one parked thread, however often it is asked about. Callers
    /// sharing a key must run equivalent work returning the same type.
    static func run<T: Sendable>(timeout: TimeInterval, key: String? = nil,
                                 _ work: @escaping @Sendable () -> T) -> T? {
        probe(key: key, work).wait(until: Date().addingTimeInterval(timeout))
    }

    /// Number of probes still running — for tests and diagnostics.
    static var outstandingProbeCount: Int {
        registryLock.lock(); defer { registryLock.unlock() }
        return registry.count
    }

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [String: AnyObject] = [:]

    /// The outstanding probe for `key`, or a newly started one.
    private static func probe<T: Sendable>(key: String?, _ work: @escaping @Sendable () -> T) -> Probe<T> {
        registryLock.lock()
        if let key, let running = registry[key] as? Probe<T> {
            registryLock.unlock()
            return running
        }
        let fresh = Probe<T>()
        if let key { registry[key] = fresh }
        registryLock.unlock()
        DispatchQueue.global(qos: .userInitiated).async {
            let value = work()
            // Unregister BEFORE publishing: a caller arriving after the answer
            // exists must start a fresh probe, not read a stale one.
            if let key {
                registryLock.lock()
                if registry[key] === fresh { registry[key] = nil }
                registryLock.unlock()
            }
            fresh.finish(value)
        }
        return fresh
    }

    /// One in-flight probe; any number of callers may wait on it.
    private final class Probe<T>: @unchecked Sendable {
        private let condition = NSCondition()
        private var value: T?

        func finish(_ result: T) {
            condition.lock(); value = result; condition.broadcast(); condition.unlock()
        }

        func wait(until deadline: Date) -> T? {
            condition.lock(); defer { condition.unlock() }
            while value == nil {
                if !condition.wait(until: deadline) { break }
            }
            return value
        }
    }
}
