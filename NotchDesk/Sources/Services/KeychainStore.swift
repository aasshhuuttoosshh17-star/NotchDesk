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
///
/// Prompt discipline matters as much as storage. Reading the
/// secret data is what makes macOS show the "enter your login
/// keychain password" dialog, and a locally built app is
/// re-signed on every build, so "Always Allow" cannot carry
/// across builds. This store therefore reads the secret only
/// when a message is actually being sent (`load()`), caches
/// it in memory for the rest of the launch, and answers
/// "is a key saved?" / "which key is saved?" without touching
/// the secret at all (`hasKey()`, `maskedDescription()`).
/// Opening the app, the Home tab, or Settings never prompts.
enum KeychainStore {
    /// Why saving failed. The OSStatus is kept for diagnosis
    /// but carries no part of the key itself.
    enum StoreError: Error, Equatable, Sendable, LocalizedError {
        case emptyKey
        case implausibleKey
        case osStatus(OSStatus)

        var userMessage: String {
            switch self {
            case .emptyKey:
                return "Paste your Gemini API key first."
            case .implausibleKey:
                return "That doesn't look like a Gemini API key "
                    + "(keys are long, with no spaces). Copy the "
                    + "whole key from Google AI Studio and try again."
            case .osStatus:
                return "The key could not be saved to the macOS "
                    + "Keychain. Unlock your Mac and try again."
            }
        }

        var errorDescription: String? { userMessage }
    }

    /// Whether a key exists, distinguishing "none saved" from
    /// "saved but not readable right now" (locked keychain /
    /// access denied) — the UI wording differs: one says add a
    /// key, the other says unlock/allow.
    enum KeyAvailability: Equatable, Sendable {
        case present
        case missing
        case unavailable
    }

    /// Result of reading the secret, same distinction.
    enum LoadResult: Equatable, Sendable {
        case key(String)
        case missing
        case unavailable
    }

    /// Cheap shape sanity, deliberately permissive about the
    /// exact format (Google has changed key prefixes before):
    /// a real key is long and uses only letters, digits and
    /// `-_.`. Anything else is a paste mistake (a URL, an
    /// email, half a key), caught before it overwrites a
    /// working key or burns a validation round-trip.
    static func looksLikeKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard trimmed.count >= 20 else { return false }
        return trimmed.allSatisfy {
            $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_"
                || $0 == "."
        }
    }

    private static let service = "com.notchdesk.starvii"
    private static let account = "gemini-api-key"

    /// Last four characters of the saved key, kept in
    /// UserDefaults so Settings can show "••••1234" without
    /// reading the secret (and prompting) just to render.
    /// Four characters identify which key is saved; they are
    /// not usable as a credential on their own.
    private static let hintDefaultsKey = "starviiKeyHint"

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

    // MARK: - In-memory cache

    /// The key once read this launch. Sending a second message
    /// must not mean a second Keychain read — and, on a fresh
    /// local build, a second password dialog.
    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cachedKey: String?

    private static func cached() -> String? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cachedKey
    }

    private static func setCache(_ key: String?) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        cachedKey = key
    }

    private static func storeHint(for key: String) {
        if key.count > 4 {
            UserDefaults.standard.set(
                String(key.suffix(4)), forKey: hintDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(
                forKey: hintDefaultsKey)
        }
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
        guard looksLikeKey(trimmed) else {
            throw StoreError.implausibleKey
        }
        let data = Data(trimmed.utf8)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String:
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]

        // Replace rather than update. An item created by an
        // older build carries that build's access list, so
        // updating or reading it from a newer build is exactly
        // what triggers the password dialog. A fresh item is
        // owned by the current build, which macOS then trusts
        // without asking. The caller still holds the pasted
        // key if the add fails, so nothing is lost by deleting
        // first — Settings keeps the field filled for a retry.
        // Check the delete's status: if it failed for a real
        // reason (locked keychain, denied), adding would either
        // duplicate-fail or leave the old item shadowing the
        // new one. Updating in place is the fallback; only a
        // confirmed success may touch the cache/hint below.
        let deleteStatus = SecItemDelete(baseQuery as CFDictionary)
        if deleteStatus != errSecSuccess,
           deleteStatus != errSecItemNotFound {
            let updateStatus = SecItemUpdate(
                baseQuery as CFDictionary,
                attributes as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw StoreError.osStatus(updateStatus)
            }
            setCache(trimmed)
            storeHint(for: trimmed)
            return
        }
        var addQuery = baseQuery
        for (name, value) in attributes { addQuery[name] = value }
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            let updateStatus = SecItemUpdate(
                baseQuery as CFDictionary,
                attributes as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw StoreError.osStatus(updateStatus)
            }
        } else {
            guard addStatus == errSecSuccess else {
                throw StoreError.osStatus(addStatus)
            }
        }
        setCache(trimmed)
        storeHint(for: trimmed)
    }

    /// The saved key, or nil when there is none. This is the
    /// one operation that reads the secret, so it is called
    /// only when a message is being sent — never at launch,
    /// never to render a tab. Any Keychain error (including a
    /// locked Mac, or the user clicking Deny) also reads as
    /// nil: the caller can only act on "no usable key right
    /// now", and the key itself is never logged to explain
    /// why. A successful read is cached for this launch.
    static func load() -> String? {
        if case .key(let key) = loadResult() { return key }
        return nil
    }

    /// The key already read this launch, if any — never
    /// prompts. Used for best-effort cleanup (deleting
    /// Google-side uploads) that must not pop a password
    /// dialog just because the user deleted a chat.
    static func cachedKeyIfAvailable() -> String? { cached() }

    static func loadResult() -> LoadResult {
        if let cached = cached() { return .key(cached) }
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(
            query as CFDictionary, &item)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess,
              let data = item as? Data,
              let key = String(data: data, encoding: .utf8)
        else { return .unavailable }
        let trimmed = key.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .missing }
        setCache(trimmed)
        // Keys saved before the hint existed get one now, so
        // Settings can show the masked form prompt-free from
        // the next launch on.
        storeHint(for: trimmed)
        return .key(trimmed)
    }

    /// Remove the key. Deleting when nothing is stored is a
    /// success, not an error — the end state is the same.
    /// Any other failure throws and leaves cache/hint alone,
    /// so the UI never claims "removed" while the key is
    /// still in the Keychain.
    static func delete() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess
                || status == errSecItemNotFound else {
            throw StoreError.osStatus(status)
        }
        setCache(nil)
        UserDefaults.standard.removeObject(
            forKey: hintDefaultsKey)
    }

    /// Whether a key is saved, answered from the item's
    /// attributes only. Attributes are not the secret, so
    /// this never shows the password dialog — which is the
    /// whole point: it runs at launch and on every tab open.
    /// `kSecUseAuthenticationUISkip` guarantees that even on a
    /// locked keychain this returns "not right now" instead
    /// of prompting; the next tab open re-checks.
    static func hasKey() -> Bool {
        availability() == .present
    }

    /// Attribute-only availability (never prompts): success =
    /// present, item-not-found = genuinely no key, anything
    /// else (locked, denied) = a key may exist but cannot be
    /// confirmed right now.
    static func availability() -> KeyAvailability {
        if cached() != nil { return .present }
        var query = baseQuery
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationUI as String] =
            kSecUseAuthenticationUISkip
        var item: CFTypeRef?
        let status = SecItemCopyMatching(
            query as CFDictionary, &item)
        switch status {
        case errSecSuccess: return .present
        case errSecItemNotFound: return .missing
        default: return .unavailable
        }
    }

    /// A display-safe hint of which key is saved, e.g.
    /// "••••1234", so Settings can confirm a key exists
    /// without ever showing it — and without reading the
    /// secret, so rendering Settings never prompts. Nil when
    /// no hint is known yet (a key saved by an older build);
    /// Settings then shows a plain "Saved in your Keychain".
    static func maskedDescription() -> String? {
        guard let hint = UserDefaults.standard.string(
            forKey: hintDefaultsKey), !hint.isEmpty
        else { return nil }
        return "••••" + hint
    }
}
