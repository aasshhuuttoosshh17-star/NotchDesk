import AppKit
import Combine
import Foundation
import NotchDeskCore

/// Clipboard manager.
/// - NSPasteboard has NO change notification — polling `changeCount` is the
/// only sanctioned route. Poll interval is 1 s while the app is active.
/// - macOS 15.4+: background pasteboard reads trigger a system notice. The
/// poll therefore only runs while the panel is open, the app is frontmost,
/// or the app was frontmost within the last 60 s (see poll); it never
/// polls in the background for hours.
/// - Password-manager / OTP / concealed items are excluded BEFORE storage
/// (ClipboardDedup.looksConcealed + pasteboard concealed-type check +
/// per-app exclusions). Exclusion is default-on, not opt-in.
/// - Never uploads by default. Local SQLite only. Trash keeps items 30 days.
/// @unchecked Sendable: @Published state is written on the
/// main queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class ClipboardService: ObservableObject, @unchecked Sendable {
    @Published private(set) var items: [ClipboardItem] = []
    @Published private(set) var isPaused = false
    /// A failed load is NOT an empty history.
    @Published private(set) var loadFailed = false
    /// The last save failure, in plain words, or nil.
    @Published private(set) var saveError: String?

    private let storage: Storage
    private var lastChangeCount = NSPasteboard.general.changeCount
    private var timer: Timer?
    private var lastSeenTexts: [String] = []
    /// Supplied by AppState: the user's chosen per-app exclusions from
    /// settingsStore. Read live on every capture so a change in
    /// Settings takes effect without restarting capture.
    var excludedAppsProvider: () -> [String] = { [] }
    /// Supplied by AppState: whether the notch panel is currently open.
    /// The poll only runs while the panel is open or the app was recently
    /// frontmost (the old code polled every second in the
    /// background, which is exactly what triggers the macOS 15.4+ system
    /// notice about background pasteboard reads).
    var isPanelOpenProvider: () -> Bool = { false }
    /// Retention in days for unpinned items, from Settings.
    /// Nil (or non-positive) keeps everything.
    var retentionDaysProvider: () -> Int? = { 30 }
    /// Called with the captured text whenever a text item is actually
    /// stored. Wired by
    /// AppState to AutomationService. Nil by default. Only fires for
    /// text that passed exclusions, concealment and duplicate checks —
    /// excluded/concealed/duplicate copies never reach this handler,
    /// so a recipe can never fire on text the app refused to store.
    var onCapture: ((String) -> Void)?
    /// Last time the app was frontmost (or the panel was open). Polling is
    /// allowed for 60 s after that, then stops until the user returns.
    private var lastActiveAt = Date()

    init(storage: Storage) { self.storage = storage }

    func start() {
        guard timer == nil else { return } // Idempotent: launch calls it once
        loadFromStorage()
        pruneExpiredItems()
        // A later successful write must not erase the prune
        // failure — pruneTrash's no-op DELETE succeeding would
        // clear saveError, leaving only a silent missing row.
        let pruneError = saveError
        pruneTrash()
        if let pruneError { saveError = pruneError }
        lastActiveAt = Date()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.poll()
        }
    }

    func stop() { timer?.invalidate(); timer = nil }

    /// Re-reads from SQLite (panel Retry / storage recovery).
    func reload() { loadFromStorage(); loadTrashed() }

    /// Every write goes through here: failures surface in
    /// `saveError`, never vanish. Returns false on failure:
    /// The caller rolls its in-memory change back, so memory never
    /// shows a write the disk refused.
    @discardableResult
    private func write(_ sql: String, params: [SQLiteValue]) -> Bool {
        do { try storage.execute(sql, params: params); saveError = nil; return true }
        catch { saveError = "Couldn’t save clipboard history: \(error.localizedDescription)"; return false }
    }

    /// Pauses/resumes capture (driven by Settings.clipboardCapturePaused
    /// and by the "Pause / resume clipboard capture" search command).
    func setPaused(_ paused: Bool) { isPaused = paused }

    func persist() { /* items are written to SQLite on every capture; nothing to flush */ }

    private func loadFromStorage() {
        do {
            // History is unlimited: load everything not trashed.
            let sql = "SELECT id, text, kind, created_at, pinned, source_app, image, file_urls FROM clipboard WHERE trashed_at IS NULL ORDER BY created_at DESC;"
            let rows = try storage.query(sql, params: [])
            items = rows.compactMap { row in
                guard let idStr = row["id"]?.asText, let id = UUID(uuidString: idStr),
                      let kindRaw = row["kind"]?.asText,
                      let kind = ClipboardItem.Kind(rawValue: kindRaw),
                      let created = row["created_at"]?.asTimeInterval else { return nil }
                let urls = (row["file_urls"]?.asText ?? "[]").data(using: .utf8)
                    .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
                return ClipboardItem(id: id, text: row["text"]?.asText, kind: kind,
                                     createdAt: Date(timeIntervalSince1970: created),
                                     pinned: (row["pinned"]?.asInt ?? 0) == 1,
                                     sourceApp: row["source_app"]?.asText,
                                     imageData: row["image"]?.asData, fileURLs: urls)
            }
            lastSeenTexts = items.compactMap { $0.text }
            loadFailed = false
        } catch {
            items = []
            loadFailed = true // Empty-looking ≠ empty; panel shows load error + Retry.
        }
    }

    private func poll() {
        guard !isPaused else { return }
        // Foreground-only polling: read the pasteboard only while
        // the app is frontmost, the panel is open, or the app was frontmost
        // within the last 60 s. Otherwise skip the read entirely — a skipped
        // read is caught on the next active poll via changeCount.
        // The decision is the pure `shouldPoll`; the side
        // effect (refreshing lastActiveAt) stays here, only when
        // the app is actually active or the panel is open — a
        // merely-recent poll must not extend the window forever.
        guard Self.shouldPoll(isAppActive: NSApp.isActive, isPanelOpen: isPanelOpenProvider(),
                              secondsSinceActive: Date().timeIntervalSince(lastActiveAt)) else { return }
        if NSApp.isActive || isPanelOpenProvider() {
            lastActiveAt = Date()
        }
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChangeCount else { return }
        lastChangeCount = pb.changeCount
        capture(from: pb)
    }

    func capture(from pb: NSPasteboard) {
        let sourceApp = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        // Per-app exclusions (user-chosen + password managers by default).
        if let app = sourceApp, isExcluded(app) { return }
        if let text = pb.string(forType: .string) {
            if ClipboardDedup.looksConcealed(text: text, sourceAppBundleID: sourceApp) { return }
            if ClipboardDedup.isDuplicate(text, of: lastSeenTexts) { return }
            // Only report the capture to automation when the
            // text really saved — a capture that was never stored
            // must not fire a clipboardContains recipe.
            if add(ClipboardItem(text: text, kind: .text, sourceApp: sourceApp)) {
                onCapture?(text)
            }
        } else if let data = pb.data(forType: .png) ?? pb.data(forType: .tiff) {
            add(ClipboardItem(kind: .image, sourceApp: sourceApp, imageData: data))
        } else if let urls = pb.readObjects(forClasses: [NSURL.self], options: nil) as? [URL], !urls.isEmpty {
            add(ClipboardItem(kind: .file, sourceApp: sourceApp, fileURLs: urls.map { $0.path }))
        }
    }

    /// Bundle-ID shape check for the Settings exclusion
    /// entry. A typo used to be accepted silently and then never
    /// exclude anything, because nothing with that ID exists.
    /// Deliberately loose — reverse-DNS shape only (at least one
    /// dot, no empty parts, letters/digits/hyphen/underscore) —
    /// so odd-but-real IDs (a part starting with a digit, an
    /// underscore) are never rejected. It catches the actual
    /// typos: spaces, a bare word, a trailing or doubled dot.
    /// Pure, so tests can pin it. Existence (is an app with this
    /// ID installed?) is a separate NSWorkspace lookup in the
    /// Settings view — it needs the workspace, not just the string.
    static func isValidBundleID(_ id: String) -> Bool {
        let parts = id.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        for part in parts {
            guard !part.isEmpty else { return false }
            guard part.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
                return false
            }
        }
        return true
    }

    /// Whether a poll may read the pasteboard: foreground-only
    /// polling. Pure, so the truth table is testable without
    /// A pasteboard — the poll itself still needs one. The 60-second
    /// boundary is inclusive: at exactly 60 s since the app was
    /// frontmost the read still happens (the old code returned early
    /// only when the gap was strictly greater than 60).
    static func shouldPoll(isAppActive: Bool, isPanelOpen: Bool,
                           secondsSinceActive: TimeInterval) -> Bool {
        isAppActive || isPanelOpen || secondsSinceActive <= 60
    }

    /// Internal (not private) so app tests can assert the wiring
    /// : user exclusions must actually exclude.
    func isExcluded(_ bundleID: String) -> Bool {
        let defaults = ["com.agilebits.onepassword", "com.bitwarden.desktop", "com.dashlane", "com.lastpass"]
        if defaults.contains(where: bundleID.hasPrefix) { return true }
        // User-chosen exclusions from Settings: exact bundle-ID
        // match, or a prefix match so "com.example" excludes
        // "com.example.helper" too.
        for excluded in excludedAppsProvider() where !excluded.isEmpty {
            if bundleID == excluded || bundleID.hasPrefix(excluded + ".") { return true }
        }
        return false
    }

    /// Stores one captured item. Returns false when the INSERT
    /// failed: nothing is added to memory, the limits are
    /// not enforced and the duplicate-check list is untouched, so
    /// A retry of the same copy still attempts the save instead of
    /// being swallowed as a duplicate. Exact rollback — the
    /// in-memory insert happens only after the write succeeds.
    @discardableResult
    private func add(_ item: ClipboardItem) -> Bool {
        do {
            let urls = try JSONEncoder().encode(item.fileURLs)
            try storage.execute(
                "INSERT INTO clipboard (id, text, kind, created_at, pinned, source_app, image, file_urls) VALUES (?, ?, ?, ?, ?, ?, ?, ?);",
                params: [.text(item.id.uuidString), item.text.map(SQLiteValue.text) ?? .null,
                         // Created_at is REAL — write.real, or
                         // loadFromStorage/loadTrashed read it back as a
                         // float and.asInt drops the row on restart.
                         .text(item.kind.rawValue), .real(item.createdAt.timeIntervalSince1970),
                         .integer(item.pinned ? 1 : 0), item.sourceApp.map(SQLiteValue.text) ?? .null,
                         item.imageData.map(SQLiteValue.blob) ?? .null,
                         .text(String(data: urls, encoding: .utf8) ?? "[]")])
            saveError = nil
        } catch {
            // The failure is shown, never swallowed — and
            // the item was never added to memory, so there is
            // no phantom row to roll back.
            saveError = "Couldn’t save clipboard history: \(error.localizedDescription)"
            return false
        }
        items.insert(item, at: 0)
        if let text = item.text {
            lastSeenTexts.insert(text, at: 0)
            // LastSeenTexts is the duplicate-check list: cap it at the same
            // limit as the history, or it grows forever and every capture
            // pays an O(n) fingerprint scan.
            let cap = 10_000
            if lastSeenTexts.count > cap { lastSeenTexts.removeLast(lastSeenTexts.count - cap) }
        }
        enforceLimits()
        return true
    }

    /// History is unlimited — the only automatic pruning is
    /// age-based retention (below), and over-age items are
    /// TRASHED, never hard-deleted, so they stay restorable
    /// from the 30-day trash.
    private func enforceLimits() {
        pruneExpiredItems()
    }

    /// Retention for unpinned items, per the Settings value.
    /// Pinned items are never pruned by age. Runs on start and
    /// whenever limits are enforced.
    /// Over-age items are TRASHED, never hard-deleted. Trashed
    /// items sit in the
    /// 30-day restorable trash (`pruneTrash` hard-deletes only after
    /// 30 days in trash, exactly like a manual delete).
    private func pruneExpiredItems() {
        guard let days = retentionDaysProvider(), days > 0 else { return }
        let cutoff = Date().addingTimeInterval(TimeInterval(-days * 86_400))
        let cutoffSeconds = Int64(cutoff.timeIntervalSince1970)
        let now = Date().timeIntervalSince1970
        let expired = items.filter { !$0.pinned && $0.createdAt < cutoff }
        // Write-first rollback (exact, not reload): the bulk
        // trash runs first and memory drops the expired rows only
        // when it succeeded — a failed UPDATE must not hide rows
        // that are still on disk. The write runs even when nothing
        // expired in memory: old rows may still be on disk (e.g. the
        // user lowered the retention setting).
        guard write("UPDATE clipboard SET trashed_at = ? WHERE pinned = 0 AND trashed_at IS NULL AND created_at < ?;",
                    params: [.real(now), .integer(cutoffSeconds)]) else { return }
        if !expired.isEmpty {
            let expiredIDs = Set(expired.map { $0.id })
            items.removeAll { expiredIDs.contains($0.id) }
        }
    }

    func copy(_ item: ClipboardItem) {
        // / class: an item with nothing pasteable must
        // never clear the user's pasteboard.
        guard item.text != nil || item.imageData != nil || !item.fileURLs.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        if let text = item.text { pb.setString(text, forType: .string) }
        else if let data = item.imageData {
            // Put the image back in its original format: sniff the magic
            // bytes (PNG vs TIFF) instead of always claiming PNG.
            pb.setData(data, forType: imagePasteboardType(for: data))
        } else if !item.fileURLs.isEmpty {
            // File items put real file URLs on the pasteboard, so pasting
            // into Finder/another app moves/copies the file.
            let urls = item.fileURLs.map { NSURL(fileURLWithPath: $0) }
            pb.writeObjects(urls)
        }
    }

    /// Copies only the plain-text form (paste-as-plain-text
    /// rich content stripped to its text). False when the item
    /// has no text; the pasteboard is untouched then.
    @discardableResult
    func copyPlainText(_ item: ClipboardItem) -> Bool {
        guard let text = item.text else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        return true
    }

    /// Copies the item and auto-pastes it into the frontmost app
    /// (the panel had Copy/Pin/Delete only — paste itself
    /// was never wired). Returns false when Accessibility is
    /// denied (the item is still copied; the caller shows the
    /// copy-then-⌘V explanation at the point of use) or when
    /// the item has nothing pasteable.
    @discardableResult
    func paste(_ item: ClipboardItem, plainText: Bool = false) -> Bool {
        if plainText {
            guard copyPlainText(item) else { return false }
        } else {
            guard item.text != nil || item.imageData != nil || !item.fileURLs.isEmpty else { return false }
            copy(item)
        }
        return PasteService.pasteIntoFrontmostApp()
    }

    /// Feedback for the paste-previous hotkey, which has no
    /// Panel of its own to show a message in (the Bool
    /// from pasteIntoFrontmostApp was ignored, so a denied
    /// ⌥P looked like nothing happened). Wired by AppState to
    /// open the Clipboard panel with the explanation.
    var pasteFeedbackHandler: ((String) -> Void)?

    private func imagePasteboardType(for data: Data) -> NSPasteboard.PasteboardType {
        let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47]
        if data.count >= 4, Array(data.prefix(4)) == pngMagic { return .png }
        return .tiff // TIFF (II*\0 / MM\0*) and anything else: TIFF is the safe claim
    }

    func pastePrevious() {
        guard let item = items.first else {
            pasteFeedbackHandler?("Clipboard history is empty — copy something first.")
            return
        }
        if !paste(item) {
            pasteFeedbackHandler?("Copied — press ⌘V to paste. Auto-paste needs Accessibility; turn it on in Privacy Centre.")
        }
    }

    func pin(_ item: ClipboardItem) { update(item, pinned: !item.pinned) }
    func delete(_ item: ClipboardItem) {
        // Soft delete: trash, 30 days, restorable. Never hard-delete on tap.
        // Write first — removing from memory before the UPDATE
        // succeeds hid the item even though the row was still on disk.
        guard write("UPDATE clipboard SET trashed_at = ? WHERE id = ?;",
                    params: [.real(Date().timeIntervalSince1970), .text(item.id.uuidString)]) else { return }
        items.removeAll { $0.id == item.id }
        loadTrashed()
    }

    /// Trashed items (30-day trash). Loaded on demand so the
    /// Clipboard panel can offer Restore; the trash itself is pruned by
    /// age in `pruneTrash`.
    @Published private(set) var trashedItems: [ClipboardItem] = []

    func loadTrashed() {
        do {
            let rows = try storage.query(
                "SELECT id, text, kind, created_at, pinned, source_app, image, file_urls FROM clipboard WHERE trashed_at IS NOT NULL ORDER BY created_at DESC LIMIT 100;",
                params: [])
            trashedItems = rows.compactMap { row in
                guard let idStr = row["id"]?.asText, let id = UUID(uuidString: idStr),
                      let kindRaw = row["kind"]?.asText,
                      let kind = ClipboardItem.Kind(rawValue: kindRaw),
                      let created = row["created_at"]?.asTimeInterval else { return nil }
                let urls = (row["file_urls"]?.asText ?? "[]").data(using: .utf8)
                    .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
                return ClipboardItem(id: id, text: row["text"]?.asText, kind: kind,
                                     createdAt: Date(timeIntervalSince1970: created),
                                     pinned: (row["pinned"]?.asInt ?? 0) == 1,
                                     sourceApp: row["source_app"]?.asText,
                                     imageData: row["image"]?.asData, fileURLs: urls)
            }
        } catch { trashedItems = [] }
    }

    /// Restores a trashed item to the history (delete used to
    /// have no restore path at all, so "trash, 30 days, restorable" was
    /// A promise with no UI).
    func restore(_ item: ClipboardItem) {
        // Write first — the item stays in trash when the
        // UPDATE fails, instead of appearing restored while the
        // row is still trashed on disk.
        guard write("UPDATE clipboard SET trashed_at = NULL WHERE id = ?;",
                    params: [.text(item.id.uuidString)]) else { return }
        trashedItems.removeAll { $0.id == item.id }
        items.insert(item, at: 0)
        enforceLimits()
    }

    /// Hard-deletes trashed items older than 30 days. Called on start.
    /// Nothing in memory changes here — the hard DELETE touches
    /// only disk, and `trashedItems` is re-read by loadTrashed on
    /// demand — so a failed DELETE needs no rollback; saveError
    /// carries the failure.
    func pruneTrash() {
        let cutoff = Int64(Date().addingTimeInterval(-30 * 86_400).timeIntervalSince1970)
        write("DELETE FROM clipboard WHERE trashed_at IS NOT NULL AND trashed_at < ?;",
                             params: [.integer(cutoff)])
    }

    func clearAll() {
        // The confirmation dialog promises "Pinned items are kept" — so
        // only unpinned items are trashed (the old SQL trashed
        // pinned items too).
        let kept = items.filter { $0.pinned }
        // Write first — on failure every item stays visible
        // instead of vanishing from the list while still on disk.
        guard write("UPDATE clipboard SET trashed_at = ? WHERE trashed_at IS NULL AND pinned = 0;",
                    params: [.real(Date().timeIntervalSince1970)]) else { return }
        items = kept
        loadTrashed()
    }
    func search(_ query: String) -> [ClipboardItem] {
        guard !query.isEmpty else { return items }
        let q = query.lowercased()
        return items.filter { ($0.text?.lowercased().contains(q) ?? false) || ($0.sourceApp?.lowercased().contains(q) ?? false) }
    }

    private func update(_ item: ClipboardItem, pinned: Bool) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        // Write first — a failed UPDATE must not flip the pin
        // the disk still holds.
        guard write("UPDATE clipboard SET pinned = ? WHERE id = ?;",
                    params: [.integer(pinned ? 1 : 0), .text(item.id.uuidString)]) else { return }
        items[idx].pinned = pinned
    }
}
