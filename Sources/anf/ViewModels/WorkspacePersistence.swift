import Foundation

/// How a tab's location is written into saved state (window state, Workspaces,
/// pin snapshots) and read back.
///
/// Saved state used to keep only `currentURL.path` and rebuild a FILE url from
/// it, so a remote tab at `sftp://host/etc` came back as the LOCAL `/etc`, and
/// a virtual `anf://recents` tab as a local path that doesn't exist. A local
/// folder is still stored as its plain absolute path (old saved state reads
/// back unchanged, and an old build reading new state still understands every
/// local tab); anything else is stored as its full URL string. The two can't
/// collide: a local path always starts with "/", a URL string with a scheme.
///
/// Remote tabs are restored to their real location, not to a local stand-in:
/// the listing is asynchronous, key-auth only with a connect timeout, and an
/// unreachable host shows the pane's own error card — nothing blocks launch.
/// (State saved before this change has only the path of a remote tab, so
/// that one tab still reopens locally once — the scheme was never recorded.)
enum TabLocation {
    static func persisted(_ url: URL) -> String {
        url.isFileURL ? url.path : url.absoluteString
    }

    static func url(from stored: String) -> URL {
        if !stored.hasPrefix("/"), let url = URL(string: stored),
           let scheme = url.scheme, !scheme.isEmpty, !url.isFileURL {
            return url
        }
        return URL(fileURLWithPath: stored)
    }

    /// A plain local path — the only kind worth probing on disk.
    static func isLocalPath(_ stored: String) -> Bool { url(from: stored).isFileURL }
}

/// Clamp an index read from saved state into `0..<count`. Saved state is
/// external data: a negative or oversized index (hand-edited or corrupt
/// defaults) used to reach `panes[-1]` and crash at launch, every launch.
func clampedIndex(_ index: Int, count: Int) -> Int {
    max(0, min(index, count - 1))
}

/// The remembered split arrangement per pinned folder — ONE source of truth
/// for every window. Each window used to load its own copy of the whole
/// dictionary at launch and write the whole copy back on save, so two windows
/// took turns erasing each other's pins (last writer wins). Now every read and
/// write goes through the stored dictionary itself, one entry at a time: a
/// window only ever changes the pin it is in. No in-memory cache on purpose —
/// the dictionary is a handful of small snapshots and is touched on pin clicks
/// and saves, not per frame, and a cache would be a second truth to go stale.
@MainActor
enum PinSnapshotStore {
    private static let key = "anf.pinSnapshots.v1"

    private static func load() -> [String: ViewSnapshot] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: ViewSnapshot].self, from: data)
        else { return [:] }
        return decoded
    }

    static func snapshot(for path: String) -> ViewSnapshot? { load()[path] }

    /// Set (or, with nil, forget) one pin's arrangement, leaving the rest alone.
    static func set(_ snapshot: ViewSnapshot?, for path: String) {
        let current = load()
        guard current[path] != snapshot else { return }   // nothing to write
        let updated = current.filter { $0.key != path }
            .merging(snapshot.map { [path: $0] } ?? [:]) { _, new in new }
        if let data = try? JSONEncoder().encode(updated) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
