import Foundation
import Security

/// Thin wrapper over macOS Keychain Services for storing secrets (the Anthropic
/// API key). Secrets live ONLY here — never in the settings file or UserDefaults,
/// which are plaintext on disk. One generic-password item per `account` under
/// anf's service identifier, in the user's login keychain.
enum Keychain {
    private static let service = "com.anf.finder"

    /// Serializes every keychain call. `SecKeychainSetUserInteractionAllowed` is
    /// a PROCESS-global switch, and `get` runs on the main thread and on
    /// background threads at once: unguarded, one read's `defer` turned prompts
    /// back on in the middle of another read (which could then block on an
    /// invisible dialog — the very hang the switch exists to prevent), and a
    /// concurrent `set` could land inside a read's no-prompt window and fail.
    /// One lock around the toggle + call closes both. Recursive only as a guard
    /// against future nesting; reads fail fast, so the lock is held briefly.
    private static let lock = NSRecursiveLock()

    /// The stored secret for `account`, or nil if absent/empty.
    ///
    /// A READ must never block on a prompt. The key lives in the legacy login
    /// keychain, whose ACL pops a "allow access?" trust dialog when the calling
    /// binary's signature isn't on the item's trusted list — which happens every
    /// time a dev/ad-hoc build is re-signed, and in a headless/background context
    /// (a self-test, an AI-status check) that invisible dialog hangs the process
    /// on securityd forever. `SecKeychainSetUserInteractionAllowed(false)` makes
    /// the read fail fast (→ nil) instead of prompting. A properly-signed release
    /// already trusts itself, so the happy path is unchanged; setting the key
    /// (via the AI menu) still goes through the interactive `set` path.
    static func get(_ account: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(true) }
        var q = baseQuery(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data,
              let s = String(data: data, encoding: .utf8) else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Store the secret (updating in place if it already exists). A nil/blank
    /// value deletes the item instead. Returns whether the keychain accepted it.
    @discardableResult
    static func set(_ account: String, _ value: String?) -> Bool {
        let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return delete(account) }
        lock.lock(); defer { lock.unlock() }
        let data = Data(trimmed.utf8)
        let update = SecItemUpdate(baseQuery(account) as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return true }
        guard update == errSecItemNotFound else { return false }
        var add = baseQuery(account)
        add[kSecValueData as String] = data
        // Readable whenever the Mac has been unlocked once since boot — enough for
        // a background AI request, never synced off the device.
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func delete(_ account: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let status = SecItemDelete(baseQuery(account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private static func baseQuery(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }
}
