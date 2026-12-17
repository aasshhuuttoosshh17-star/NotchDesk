import Combine
import Foundation

/// In-app Notification Centre. This service owns the only
/// Notification history NotchDesk has: the `app_notifications` table
/// (v2 schema, Storage.v2Statements). macOS offers no sanctioned API
/// to intercept system notifications (BLOCKED), so this
/// Centre never claims to show them — only what NotchDesk itself
/// posts: timer alerts, automation `.notify` results, and any future
/// in-app producer.
/// The `kind` contract (closed here): producers write the
/// `AppNotification.Kind` raw value as the `kind` column — the
/// Automation executor writes `"automation"`, which is
/// `Kind.automation.rawValue`, and `load` decodes every row back
/// through `Kind(rawValue:)`. A row whose kind string no producer
/// knows is counted in `corruptCount` and skipped, never deleted
/// (same rule as AutomationService's corrupt recipes).
/// What does NOT post here, deliberately:
/// - Calendar reminders: creates one user-chosen EKAlarm per
/// event (including "No reminder"), delivered by the system
/// Calendar app. Posting an in-app row as well would double-alert
/// every event, and would alert for events the user explicitly
/// set no reminder on. `Kind.calendar` rows are still decoded,
/// listed and filterable if any ever exist; no v1 producer writes
/// them. The F17 "centre will consume CalendarService.events"
/// Comment is corrected in CalendarService.swift to state this.
/// - Quiet hours, snoozing, priority and batching: P1
/// (Smart Notifications, v1.1–v1.2). Not in v1, and no "mute
/// notifications" automation action exists (BLOCKED).
/// The per-kind toggles in Settings control only whether a kind
/// is recorded in this centre; they never touch the system
/// Notification permission or the timer's UN alert.
/// Retention (spec is silent; these are decisions, recorded
/// here so a reviewer can challenge them): at most 200 rows
/// (same cap as automation run history), pruned on post; rows
/// older than 30 days are deleted on load. A dropped post (kind
/// disabled in Settings) is reported as `.droppedDisabled`, never
/// as a success — the automation executor turns that into an
/// honest run outcome instead of claiming it "showed" anything.
/// Threading: NOT @MainActor-isolated, like every other service
/// (AppState.init constructs it, and under Swift 6 a
/// main-actor-isolated initializer cannot be called from
/// non-isolated code). SQLite writes go through
/// storage's own serial queue and are thread-safe; every
/// @Published mutation is hopped to the main thread (see
/// `publish(_:)`), so no non-main @Published write is introduced.
/// @unchecked Sendable: @Published state is written on the
/// main queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class NotificationService: ObservableObject, @unchecked Sendable {
    /// Newest first, at most `maxStored` (pruned in SQLite too).
    @Published private(set) var notifications: [AppNotification] = []
    /// True when the last load from SQLite failed, so the panel can
    /// show a data error with a retry instead of an empty list that
    /// looks like "no notifications yet" (no silent
    /// failures).
    @Published private(set) var loadFailed = false
    /// Last persist failure, if any. Cleared on the next successful save.
    @Published private(set) var saveError: String?
    /// Rows in app_notifications whose kind/UUID/date could not be
    /// decoded. They stay in the database (never deleted silently)
    /// But are not loaded into memory. The panel shows the count.
    @Published private(set) var corruptCount = 0

    /// Maximum rows kept, newest first. Matches the automation run
    /// history cap (AutomationService runs, newest 200).
    static let maxStored = 200
    /// Rows older than this are deleted on load. 30 days matches the
    /// Clipboard trash retention — long enough to be a history,
    /// short enough that the centre never becomes an archive.
    static let retentionDays = 30

    /// Whether a kind is recorded in the centre, wired by AppState
    /// to SettingsStore. Nil = enabled (tests and any caller that
    /// never wires it still post).
    var isEnabledProvider: ((AppNotification.Kind) -> Bool)?

    /// No Equatable: the `.posted` case carries an AppNotification,
    /// which is not Equatable, and callers pattern-match the result
    /// (the executor maps each case to an honest outcome) rather
    /// than comparing it.
    enum PostResult {
        case posted(AppNotification)
        case droppedDisabled
        case failed(String)
    }

    private let storage: Storage

    init(storage: Storage) {
        self.storage = storage
        load()
    }

    var unreadCount: Int { notifications.filter { !$0.isRead }.count }

    func unreadCount(for kind: AppNotification.Kind) -> Int {
        notifications.filter { $0.kind == kind && !$0.isRead }.count
    }

    func count(for kind: AppNotification.Kind) -> Int {
        notifications.filter { $0.kind == kind }.count
    }

    // MARK: - Post

    /// records one notification. Returns `.posted` only when the row
    /// is in SQLite and in memory; `.droppedDisabled` when the kind
    /// is off in Settings (nothing written, not an error); `.failed`
    /// With the reason when the write failed (nothing recorded, and
    /// `saveError` is set — a failed persist never leaves a phantom
    /// row in the list, the class).
    @discardableResult
    func post(kind: AppNotification.Kind, title: String, body: String = "",
              actionPanel: String? = nil) -> PostResult {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return .failed("A notification needs a title.") }
        guard isEnabledProvider?(kind) ?? true else { return .droppedDisabled }
        let note = AppNotification(kind: kind, title: cleanTitle, body: body, actionPanel: actionPanel)
        do {
            try storage.execute(
                "INSERT INTO app_notifications (id, kind, title, body, created_at, is_read, action_panel) VALUES (?, ?, ?, ?, ?, 0, ?);",
                params: [.text(note.id.uuidString), .text(kind.rawValue), .text(note.title), .text(note.body),
                         .real(note.createdAt.timeIntervalSince1970),
                         note.actionPanel.map { SQLiteValue.text($0) } ?? .null])
        } catch {
            let message = "Couldn’t save the notification: \(error.localizedDescription)"
            publish { self.saveError = message }
            return .failed(message)
        }
        publish {
            self.notifications.insert(note, at: 0)
            self.saveError = nil
        }
        pruneToCap()
        return .posted(note)
    }

    // MARK: - Read / dismiss

    /// re-reads from SQLite (panel Retry button after a load failure).
    func reload() { load() }

    /// Marks one notification read. False when the row is missing or
    /// the write failed — memory is only updated on a successful
    /// write, so the list never claims a state SQLite disagrees with.
    @discardableResult
    func markRead(_ id: UUID) -> Bool {
        do {
            // The UPDATE succeeds with zero rows affected for
            // A missing id, and Storage.execute returns Void, so the
            // old code returned true for a row that does not exist —
            // contradicting this doc. Check existence first; a
            // missing row is a quiet false, not an error to show.
            let found = try storage.query(
                "SELECT 1 AS found FROM app_notifications WHERE id = ? LIMIT 1;",
                params: [.text(id.uuidString)])
            guard !found.isEmpty else { return false }
            try storage.execute("UPDATE app_notifications SET is_read = 1 WHERE id = ?;",
                                params: [.text(id.uuidString)])
        } catch {
            publish { self.saveError = "Couldn’t mark the notification read: \(error.localizedDescription)" }
            return false
        }
        publish {
            if let index = self.notifications.firstIndex(where: { $0.id == id }) {
                self.notifications[index].isRead = true
            }
            self.saveError = nil
        }
        return true
    }

    /// Marks every notification read. True even when nothing was
    /// unread (a no-op, not a failure).
    @discardableResult
    func markAllRead() -> Bool {
        do {
            try storage.execute("UPDATE app_notifications SET is_read = 1 WHERE is_read = 0;", params: [])
        } catch {
            publish { self.saveError = "Couldn’t mark all notifications read: \(error.localizedDescription)" }
            return false
        }
        publish {
            for index in self.notifications.indices { self.notifications[index].isRead = true }
            self.saveError = nil
        }
        return true
    }

    /// Deletes one notification. False when the write failed — the
    /// row stays in the list, so a failed delete never looks like a
    /// success (the class, F17).
    @discardableResult
    func delete(_ id: UUID) -> Bool {
        do {
            // Same trap as markRead — the DELETE
            // succeeds with zero rows affected for a missing id,
            // and Storage.execute returns Void, so the old code
            // returned true for a row that does not exist.
            // Check existence first; a missing row is a quiet
            // false, not an error to show.
            let found = try storage.query(
                "SELECT 1 AS found FROM app_notifications WHERE id = ? LIMIT 1;",
                params: [.text(id.uuidString)])
            guard !found.isEmpty else { return false }
            try storage.execute("DELETE FROM app_notifications WHERE id = ?;", params: [.text(id.uuidString)])
        } catch {
            publish { self.saveError = "Couldn’t delete the notification: \(error.localizedDescription)" }
            return false
        }
        publish {
            self.notifications.removeAll { $0.id == id }
            self.saveError = nil
        }
        return true
    }

    /// Deletes every notification. False when the write failed — the
    /// list is left untouched.
    @discardableResult
    func clearAll() -> Bool {
        do {
            try storage.execute("DELETE FROM app_notifications;", params: [])
        } catch {
            publish { self.saveError = "Couldn’t clear notifications: \(error.localizedDescription)" }
            return false
        }
        publish {
            self.notifications = []
            self.saveError = nil
        }
        return true
    }

    /// Deletes only the notifications already read. False when the
    /// write failed — the list is left untouched.
    @discardableResult
    func clearRead() -> Bool {
        do {
            try storage.execute("DELETE FROM app_notifications WHERE is_read = 1;", params: [])
        } catch {
            publish { self.saveError = "Couldn’t clear read notifications: \(error.localizedDescription)" }
            return false
        }
        publish {
            self.notifications.removeAll { $0.isRead }
            self.saveError = nil
        }
        return true
    }

    // MARK: - Private

    private func load() {
        // Retention first (best effort — a failed delete must not
        // block the load, and the in-memory filter below keeps old
        // rows out of the list even if the delete failed).
        if let cutoff = Calendar.current.date(byAdding: .day, value: -Self.retentionDays, to: Date()) {
            try? storage.execute("DELETE FROM app_notifications WHERE created_at < ?;",
                                 params: [.real(cutoff.timeIntervalSince1970)])
        }
        do {
            let rows = try storage.query(
                "SELECT id, kind, title, body, created_at, is_read, action_panel FROM app_notifications ORDER BY created_at DESC, rowid DESC LIMIT \(Self.maxStored);",
                params: [])
            let cutoff = Calendar.current.date(byAdding: .day, value: -Self.retentionDays, to: Date())
            var loaded: [AppNotification] = []
            var corrupt = 0
            for row in rows {
                guard let idStr = row["id"]?.asText, let id = UUID(uuidString: idStr),
                      let kindRaw = row["kind"]?.asText, let kind = AppNotification.Kind(rawValue: kindRaw),
                      let title = row["title"]?.asText,
                      let created = row["created_at"]?.asTimeInterval else {
                    corrupt += 1
                    continue
                }
                // Belt and braces with the retention delete above: a
                // row older than the cutoff never reaches the list,
                // even if the delete failed.
                let createdAt = Date(timeIntervalSince1970: created)
                if let cutoff, createdAt < cutoff { continue }
                loaded.append(AppNotification(id: id, kind: kind, title: title,
                                              body: row["body"]?.asText ?? "",
                                              createdAt: createdAt,
                                              isRead: (row["is_read"]?.asInt ?? 0) == 1,
                                              actionPanel: row["action_panel"]?.asText))
            }
            let loadedCopy = loaded
            let corruptCopy = corrupt
            publish {
                self.notifications = loadedCopy
                self.corruptCount = corruptCopy
                self.loadFailed = false
            }
        } catch {
            // The old code cleared the in-memory list on a load
            // failure, so a row posted moments earlier could vanish
            // from the screen in the same interaction that reported
            // it posted (post → pruneToCap → load fails). Keep the
            // last-known list and corruptCount; only the failure flag
            // changes. At init there was never a successful load, so
            // the list is already empty and keeping it is the same as
            // clearing it. The panel shows the load-error state with
            // retry either way — the rows are intact in SQLite.
            publish {
                self.loadFailed = true
            }
        }
    }

    /// Deletes everything beyond the newest `maxStored` rows. Runs
    /// after a successful post only; a failed prune never fails the
    /// post (the row is already saved), and the list is reloaded
    /// from SQLite afterwards so memory and disk cannot disagree
    /// about which rows survived.
    private func pruneToCap() {
        guard let count = try? storage.query("SELECT COUNT(*) AS n FROM app_notifications;", params: [])
            .first?["n"]?.asInt, count > Self.maxStored else { return }
        do {
            try storage.execute(
                "DELETE FROM app_notifications WHERE id NOT IN (SELECT id FROM app_notifications ORDER BY created_at DESC, rowid DESC LIMIT \(Self.maxStored));",
                params: [])
        } catch {
            // A failed prune used to leave 201 rows in memory
            // and in SQLite until the next post retried it — the cap
            // was enforced only on the success path. Reload anyway:
            // The SELECT LIMIT 200 in load caps the in-memory list
            // even though the DELETE failed. Surface the drift in
            // saveError instead of staying silent about it (load
            // does not clear saveError, so the message survives the
            // reload). The next post retries the prune.
            publish { self.saveError = "Couldn’t prune old notifications: \(error.localizedDescription)" }
            load()
            return
        }
        load()
    }

    /// Every @Published mutation goes through here so no write ever
    /// happens off the main thread, whichever thread called post /
    /// markRead / delete. the old code used
    /// `DispatchQueue.main.sync` for the off-main hop, which is safe
    /// only while every producer runs on the main thread — verified
    /// true today (timer ticker via DispatchQueue.main.async,
    /// Automation handle on main) — but deadlocks the moment a
    /// future background producer posts while the main thread waits
    /// on it, and nothing in the type system prevents one (the
    /// service is deliberately not @MainActor-isolated, per).
    /// `main.async` is safe instead: post writes to SQLite before
    /// publishing, so the row is durable before the list updates,
    /// and a one-runloop delay in the list is invisible. The
    /// main-thread inline branch is unchanged, so tests (which run
    /// on the main thread) still see every mutation synchronously.
    private func publish(_ update: @escaping () -> Void) {
        if Thread.isMainThread { update() }
        else { DispatchQueue.main.async(execute: update) }
    }
}
