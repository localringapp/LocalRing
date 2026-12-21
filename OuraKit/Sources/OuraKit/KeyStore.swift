// The ring's 16-byte auth key in the Keychain. Readable after the first unlock (so background
// syncs work on a locked phone), never synced to iCloud, never logged or displayed.
import Foundation
import Security

/// The Keychain calls `KeyStore` makes. Unit tests swap in a stand-in: they must never touch a
/// real Keychain (on the Mac the same service name holds the real ring key).
struct KeychainCalls {
    var copy: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = { SecItemCopyMatching($0, $1) }
    var update: (CFDictionary, CFDictionary) -> OSStatus = { SecItemUpdate($0, $1) }
    var add: (CFDictionary) -> OSStatus = { SecItemAdd($0, nil) }
    var delete: (CFDictionary) -> OSStatus = { SecItemDelete($0) }
}

public enum KeyStore {
    static let service = "oura-ring-auth-key"
    /// One key per ring setup; the serial isn't known before the first connection, so a fixed account.
    static let account = "ring"
    /// Keys this one replaced, newest first. If a replaced key was the ring's only key, losing it
    /// would mean a factory reset, so the last three are kept (two wrong codes in a row still
    /// leave the right key here).
    static let previousAccounts = ["ring-previous", "ring-previous-2", "ring-previous-3"]
    static var keychain = KeychainCalls()

    public static func load() -> [UInt8]? { try? loadIfPresent() }

    /// Only item-not-found means a new setup. Never replace a temporarily
    /// unavailable item (for example, before the first unlock after a reboot).
    public static func loadIfPresent() throws -> [UInt8]? { try load(account: account) }

    /// The keys set aside by `replace`, newest first.
    public static func previous() -> [[UInt8]] { previousAccounts.compactMap { try? load(account: $0) } }

    private static func load(account: String) throws -> [UInt8]? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true]
        var out: CFTypeRef?
        let status = keychain.copy(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let d = out as? Data, d.count == 16 else {
            throw OuraError("Can't read the saved ring key. Unlock this iPhone and try again.")
        }
        return [UInt8](d)
    }

    /// Use `key` from now on (one moved from another phone, or a key file from the Mac). The key it
    /// replaces is set aside first; if that fails, nothing changes.
    public static func replace(with key: [UInt8]) throws {
        guard key.count == 16 else { throw OuraError("a ring key is 16 bytes") }
        if let old = try loadIfPresent(), old != key {
            // Oldest first, so each slot is copied down before it is written over. A key already
            // set aside is not stored twice.
            let previous = try previousAccounts.compactMap { try load(account: $0) }
            var kept = [old] + previous.filter { $0 != old && $0 != key }
            kept = Array(kept.prefix(previousAccounts.count))
            for (slot, k) in zip(previousAccounts, kept).reversed() { try save(k, account: slot) }
        }
        try save(key)
    }

    public static func save(_ key: [UInt8]) throws { try save(key, account: account) }

    private static func save(_ key: [UInt8], account: String) throws {
        guard key.count == 16 else { throw OuraError("a ring key is 16 bytes") }
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        // Change the item in place and add one only when there is none. (This used to delete the
        // item and then add it again: had the add failed, the key was gone.)
        let values: [String: Any] = [kSecValueData as String: Data(key),
                                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var st = keychain.update(base as CFDictionary, values as CFDictionary)
        if st == errSecItemNotFound {
            var add = base
            add.merge(values) { _, new in new }
            st = keychain.add(add as CFDictionary)
        }
        guard st == errSecSuccess else { throw OuraError("Keychain save failed (\(st))") }
    }

    /// Only these accounts belong to this app. Delete recovery keys first
    /// and the active one last, so a failed operation can be retried.
    public static func eraseRingKeys() throws {
        for name in previousAccounts + [account] {
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: name]
            let result = keychain.delete(q as CFDictionary)
            guard result == errSecSuccess || result == errSecItemNotFound else {
                throw OuraError("Couldn’t erase the pairing keys. Unlock this iPhone and try again.")
            }
        }
    }

    /// Make a new random key and keep it, for setting up a freshly reset ring from the phone alone.
    /// Saved before it goes to the ring, so a setup that fails partway can be retried with the same key.
    /// Only called when there is no key; if there is one after all, it is set aside, not lost.
    public static func create() throws -> [UInt8] {
        var key = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, key.count, &key) == errSecSuccess else { throw OuraError("no randomness for a key") }
        try replace(with: key)
        return key
    }

    #if os(macOS)
    /// Read a key file (32 hex characters, as the Mac tool writes it), store it, and delete the file.
    @discardableResult
    public static func importFile(at url: URL) throws -> String {
        let text = try String(contentsOf: url, encoding: .utf8)
        guard let key = fromHex(text), key.count == 16 else { throw OuraError("the key file is not 32 hex characters") }
        try replace(with: key)
        try FileManager.default.removeItem(at: url)
        return fingerprint(key)
    }
    #endif
}
