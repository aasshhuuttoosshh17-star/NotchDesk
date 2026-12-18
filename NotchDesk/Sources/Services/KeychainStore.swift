import Foundation
import Security

/// The user's Gemini API key, stored in the macOS Keychain —
/// never in UserDefaults, a file, or a log line. It is the
/// user's own credential for their own Google account, so it
/// stays on this Mac: `WhenUnlockedThisDeviceOnly` means it is
/// readable only while the Mac is unlocked and never syncs to
/// iCloud Keychain or another device.
///
/// Deliberately NOT `kSecUseDataProtectionKeychain`: NotchDesk
/// is not sandboxed and has no keychain-access-groups
/// entitlement, so the data-protection keychain would simply
/// fail. The classic file-based keychain is the right store
/// for this app, and a generic-password item is all a single
/// API key needs.
enum KeychainStore {
    /// Why saving failed. The OSStatus is kept for diagnosis
    /// but carries no part of the key itself.
    enum StoreError: Error, Equatable, Sendable {
        case emptyKey
        case osStatus(OSStatus)

        var userMessage: String {
            switch self {
            case .emptyKey:
                return "Paste your Gemini API key first."
            case .osStatus:
                return "The key could not be saved to the macOS "
                    + "Keychain. Unlock your Mac and try again."
            }
        }
    }

    private static let service = "com.notchdesk.starvii"
    private static let account = "gemini-api-key"

    /// The identity of the one item this store owns. Every
    /// operation starts from exactly this query so save, load
    /// and delete can never drift onto different items.
    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    /// Save (or replace) the key. Whitespace around a pasted
    /// key is trimmed — keys copied from a web page routinely
    /// arrive with a trailing newline, and sending that to
    /// Google would read as an invalid key. An empty key is
    /// an error, never a silent delete: removing the key is
    /// `delete()`'s job, asked for explicitly.
    static func save(key: String) throws {
        let trimmed = key.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw StoreError.emptyKey }
        let data = Data(trimmed.utf8)

        // Update first, add only if there is nothing to update.
        // This keeps one item across re-saves instead of
        // erroring on a duplicate or piling up stale keys.
        // Accessibility is set on both paths so an item created
        // by an older build is tightened to this-device-only
        // on its next save.
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String:
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(
            baseQuery as CFDictionary,
            attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw StoreError.osStatus(updateStatus)
        }
        var addQuery = baseQuery
        for (name, value) in attributes { addQuery[name] = value }
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw StoreError.osStatus(addStatus)
        }
    }

    /// The saved key, or nil when there is none. Any Keychain
    /// error (including a locked Mac) also reads as nil: the
    /// caller can only act on "no usable key right now", and
    /// the key itself is never logged to explain why.
    static func load() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(
            query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let key = String(data: data, encoding: .utf8)
        else { return nil }
        let trimmed = key.trimmingCharacters(
            in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Remove the key. Deleting when nothing is stored is a
    /// success, not an error — the end state is the same.
    static func delete() {
        SecItemDelete(baseQuery as CFDictionary)
    }

    static func hasKey() -> Bool {
        load() != nil
    }

    /// A display-safe hint of which key is saved, e.g.
    /// "••••1234", so Settings can confirm a key exists
    /// without ever showing it. A key of four characters or
    /// fewer is masked completely rather than revealed by
    /// its own hint. Nil when no key is saved.
    static func maskedDescription() -> String? {
        guard let key = load() else { return nil }
        guard key.count > 4 else { return "••••" }
        return "••••" + String(key.suffix(4))
    }
}
