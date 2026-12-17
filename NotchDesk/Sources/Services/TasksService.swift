import Combine
import Foundation
import NotchDeskCore
import UserNotifications

/// Tasks + reminders. Local-first; Calendar/Reminders integration
/// is opt-in and never required for local tasks.
/// Reminders: a task with a future due date gets a system
/// Notification at the due time (identifier `notchdesk.task.<id>`,
/// cancelled on complete/delete/reschedule), and a due task also
/// leaves one row in the Notification Centre (kind.task) via
/// `centreAlertHandler` — checked on launch and panel expand,
/// because there is no background tick and the centre row is
/// history, not the alert itself. The system notification is the
/// alert; it fires even while NotchDesk is not running.
/// @unchecked Sendable: state is written on the main
/// queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class TasksService: ObservableObject, @unchecked Sendable {
    @Published private(set) var tasks: [TaskItem] = []
    /// A failed load is NOT an empty task list.
    @Published private(set) var loadFailed = false
    /// The last save failure, in plain words, or nil.
    @Published private(set) var saveError: String?
    /// Posts a due task to the Notification Centre (kind.task).
    /// Wired by AppState, same pattern as TimerService's handler —
    /// the service never touches NotificationService directly.
    var centreAlertHandler: ((String, String) -> Void)?
    /// Tests turn this off so seeding due tasks never schedules
    /// real system notifications in the test host.
    var schedulesSystemReminders = true
    private let storage: Storage
    private let defaults: UserDefaults
    /// Task IDs already posted to the centre, so a due task
    /// alerts once, not on every panel expand. Cleared for a
    /// task when its due date changes (re-armed); pruned when
    /// the task is deleted. Delete-all-data sweeps it with
    /// every other `notchdesk.*` key; reset-settings must not
    /// touch it (it is not a setting).
    private let centrePostedKey = "notchdesk.task.centrePosted"
    private let notificationRequestedKey = "notchdesk.task.notificationRequested"

    init(storage: Storage, defaults: UserDefaults = .standard) {
        self.storage = storage
        self.defaults = defaults
        load()
        pruneTrash()
    }

    /// Re-reads from SQLite (panel Retry / storage recovery).
    func reload() { load(); pruneTrash(); retryPendingNextOccurrence() }

    /// Every write goes through here: failures surface in
    /// `saveError`, never vanish. Returns false on failure:
    /// The caller rolls its in-memory change back, so memory never
    /// shows a write the disk refused.
    @discardableResult
    private func write(_ sql: String, params: [SQLiteValue]) -> Bool {
        do { try storage.execute(sql, params: params); saveError = nil; return true }
        catch { saveError = "Couldn’t save your tasks: \(error.localizedDescription)"; return false }
    }

    private func load() {
        do {
            let rows = try storage.query(
                "SELECT id, title, notes, due_at, is_completed, completed_at, created_at, recurrence, source_note_id, trashed_at FROM tasks WHERE trashed_at IS NULL ORDER BY is_completed ASC, due_at IS NULL, due_at ASC, created_at DESC;",
                params: [])
            tasks = rows.compactMap { row in
                guard let idStr = row["id"]?.asText, let id = UUID(uuidString: idStr),
                      let title = row["title"]?.asText,
                      let created = row["created_at"]?.asTimeInterval else { return nil }
                let due = row["due_at"]?.asTimeInterval.map { Date(timeIntervalSince1970: $0) }
                let completed = row["completed_at"]?.asTimeInterval.map { Date(timeIntervalSince1970: $0) }
                let rec = TaskItem.Recurrence(rawValue: row["recurrence"]?.asText ?? "none") ?? .none
                let source = row["source_note_id"]?.asText.flatMap(UUID.init(uuidString:))
                return TaskItem(id: id, title: title, notes: row["notes"]?.asText, dueAt: due,
                                isCompleted: (row["is_completed"]?.asInt ?? 0) == 1, completedAt: completed,
                                createdAt: Date(timeIntervalSince1970: created),
                                recurrence: rec, sourceNoteID: source)
            }
            loadFailed = false
        } catch { tasks = []; loadFailed = true }
    }

    @discardableResult
    func create(title: String, dueAt: Date? = nil, recurrence: TaskItem.Recurrence = .none, sourceNoteID: UUID? = nil) -> TaskItem {
        let task = TaskItem(id: UUID(), title: title, notes: nil, dueAt: dueAt, isCompleted: false,
                            completedAt: nil, createdAt: Date(), recurrence: recurrence, sourceNoteID: sourceNoteID)
        // Persist first — a failed INSERT must not leave a
        // phantom task that vanishes on relaunch, and the reminder
        // is only scheduled for a task that really saved. The task
        // is still returned so callers can keep working with it;
        // it is not in `tasks` until a save succeeds.
        guard save(task) else { return task }
        tasks.insert(task, at: 0)
        rescheduleReminder(for: task)
        return task
    }

    /// Creates a task from a note in one keystroke.
    /// Due-date words in the line that becomes the task ("call
    /// the bank tomorrow", "submit friday") set the due date
    /// (NoteParsing.parseDueDate had no production call
    /// site, so the differentiator never set one). Only the
    /// task's own text is parsed, never the whole note: a stray
    /// "friday" three paragraphs down must not date the task.
    @discardableResult
    func createFromNote(_ note: Note, selectedLine: String? = nil) -> TaskItem {
        let title = NoteParsing.taskTitle(from: note.body, selectedLine: selectedLine)
        return create(title: title, dueAt: NoteParsing.parseDueDate(title), sourceNoteID: note.id)
    }

    /// Edits a task from the panel editor (due-date and
    /// recurrence had no UI at all). A blank title keeps the old
    /// one — the editor never blanks a task by accident. A due
    /// date change re-arms the centre alert and reschedules the
    /// System reminder; clearing the due date cancels both.
    func update(_ task: TaskItem, title: String, dueAt: Date?, recurrence: TaskItem.Recurrence) {
        guard let idx = tasks.firstIndex(where: { $0.id == task.id }) else { return }
        let previous = tasks[idx]
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTitle.isEmpty { tasks[idx].title = cleanTitle }
        let dueChanged = tasks[idx].dueAt != dueAt
        tasks[idx].dueAt = dueAt
        tasks[idx].recurrence = recurrence
        // A failed write restores the pre-edit task, and the
        // Centre mark + system reminder only move when the edit
        // really saved — clearing them on a failed edit would
        // silence the reminder for the due date still on disk.
        guard save(tasks[idx]) else { tasks[idx] = previous; return }
        if dueChanged { clearCentrePosted(task.id) }
        rescheduleReminder(for: tasks[idx])
    }

    func toggleComplete(_ task: TaskItem) {
        // Retry a next occurrence whose save failed
        // earlier — completing any task is the next moment the
        // database is known to be reachable again.
        retryPendingNextOccurrence()
        guard let idx = tasks.firstIndex(where: { $0.id == task.id }) else { return }
        let previous = tasks[idx]
        tasks[idx].isCompleted.toggle()
        tasks[idx].completedAt = tasks[idx].isCompleted ? Date() : nil
        // The completing save must succeed before the next
        // occurrence is scheduled — completing a task that never
        // saved must not spawn its successor — and before the
        // reminder moves either.
        guard save(tasks[idx]) else { tasks[idx] = previous; return }
        if tasks[idx].isCompleted, tasks[idx].recurrence != .none {
            // Recurring task: completing it schedules the next occurrence.
            scheduleNextOccurrence(of: tasks[idx])
        }
        // Completed: no reminder. Un-completed with a future due
        // date: the reminder comes back.
        rescheduleReminder(for: tasks[idx])
    }

    func delete(_ task: TaskItem) {
        // DELETE first — the reminder and the centre mark are
        // only cancelled when the row is really gone. Cancelling
        // them on a failed DELETE silenced the reminders for a
        // task that is still on disk (and still listed after reload).
        guard write("DELETE FROM tasks WHERE id = ?;", params: [.text(task.id.uuidString)]) else { return }
        tasks.removeAll { $0.id == task.id }
        trashedTasks.removeAll { $0.id == task.id }
        cancelReminder(for: task.id)
        clearCentrePosted(task.id)
    }

    /// Trashed tasks (30-day trash, mirror of the notes
    /// and clipboard trash). Loaded on demand so the Tasks
    /// Panel can offer Restore; the trash itself is pruned by age
    /// in `pruneTrash`. Before this, the panel's delete button
    /// hard-deleted on one tap with no confirmation and no
    /// recovery — the only feature in the app without the trash
    /// pattern ('s rule: over-cap/over-age data is trashed,
    /// never hard-deleted, except rows already in trash past
    /// 30 days).
    @Published private(set) var trashedTasks: [TaskItem] = []

    func loadTrashed() {
        do {
            let rows = try storage.query(
                "SELECT id, title, notes, due_at, is_completed, completed_at, created_at, recurrence, source_note_id, trashed_at FROM tasks WHERE trashed_at IS NOT NULL ORDER BY trashed_at DESC LIMIT 100;",
                params: [])
            trashedTasks = rows.compactMap { row in
                guard let idStr = row["id"]?.asText, let id = UUID(uuidString: idStr),
                      let title = row["title"]?.asText,
                      let created = row["created_at"]?.asTimeInterval,
                      let trashed = row["trashed_at"]?.asTimeInterval else { return nil }
                let due = row["due_at"]?.asTimeInterval.map { Date(timeIntervalSince1970: $0) }
                let completed = row["completed_at"]?.asTimeInterval.map { Date(timeIntervalSince1970: $0) }
                let rec = TaskItem.Recurrence(rawValue: row["recurrence"]?.asText ?? "none") ?? .none
                let source = row["source_note_id"]?.asText.flatMap(UUID.init(uuidString:))
                return TaskItem(id: id, title: title, notes: row["notes"]?.asText, dueAt: due,
                                isCompleted: (row["is_completed"]?.asInt ?? 0) == 1, completedAt: completed,
                                createdAt: Date(timeIntervalSince1970: created),
                                recurrence: rec, sourceNoteID: source,
                                trashedAt: Date(timeIntervalSince1970: trashed))
            }
        } catch { trashedTasks = [] }
    }

    /// Moves a task to trash instead of deleting it. The system
    /// reminder is cancelled and the centre mark cleared (a
    /// trashed task is not due), and both come back on restore
    /// via rescheduleReminder / the centre check re-arming.
    func trash(_ task: TaskItem) {
        // Write first — removing from memory before the
        // UPDATE succeeds hid the task even though the row was
        // still live on disk.
        guard write("UPDATE tasks SET trashed_at = ? WHERE id = ?;",
                    params: [.real(Date().timeIntervalSince1970), .text(task.id.uuidString)]) else { return }
        tasks.removeAll { $0.id == task.id }
        cancelReminder(for: task.id)
        clearCentrePosted(task.id)
        loadTrashed()
    }

    /// Restores a trashed task to the list. The restored task
    /// keeps its original created_at and due date, so it slots
    /// back into the load order (open first, then due date,
    /// then newest) instead of jumping to the top as if new.
    /// The reminder is rescheduled for a still-future due date.
    func restore(_ task: TaskItem) {
        // Write first — the task stays in trash when the
        // UPDATE fails, instead of appearing restored while the
        // row is still trashed on disk.
        guard write("UPDATE tasks SET trashed_at = NULL WHERE id = ?;",
                    params: [.text(task.id.uuidString)]) else { return }
        trashedTasks.removeAll { $0.id == task.id }
        var restored = task
        restored.trashedAt = nil
        tasks.append(restored)
        tasks.sort {
            if $0.isCompleted != $1.isCompleted { return !$0.isCompleted }
            switch ($0.dueAt, $1.dueAt) {
            case (nil, nil): break
            case (nil, _): return false
            case (_, nil): return true
            case (let a?, let b?): if a != b { return a < b }
            }
            return $0.createdAt > $1.createdAt
        }
        rescheduleReminder(for: restored)
    }

    /// Hard-deletes trashed tasks older than 30 days (mirror of
    /// notesService.pruneTrash). Called on load so the trash
    /// cannot grow forever; a task inside its 30 days is never
    /// touched.'s rule applies here too: only rows already
    /// in trash past 30 days are deleted — nothing else.
    func pruneTrash() {
        let cutoff = Date().addingTimeInterval(-30 * 86_400).timeIntervalSince1970
        write("DELETE FROM tasks WHERE trashed_at IS NOT NULL AND trashed_at < ?;",
              params: [.real(cutoff)])
        // LoadTrashed re-reads disk either way, so a failed
        // DELETE leaves the trash exactly as it is on disk instead
        // of hiding rows the delete never removed.
        loadTrashed()
    }

    var openTasks: [TaskItem] { tasks.filter { !$0.isCompleted } }
    var overdueTasks: [TaskItem] { openTasks.filter { $0.isOverdue } }
    var todaysTasks: [TaskItem] {
        openTasks.filter { task in
            guard let due = task.dueAt else { return false }
            return Calendar.current.isDateInToday(due)
        }
    }

    /// Creates the next occurrence of a recurring task. The old
    /// code created a one-off (recurrence.none, no sourceNoteID) dated from
    /// the OLD due date, so a daily task recurred once and an overdue task
    /// created a next occurrence already in the past. Now: recurrence and
    /// source note are preserved, and the next date is based on the later
    /// of the old due date and today.
    /// A recurring task with NO due date
    /// used to recur never (the guard returned) — it now bases
    /// on today at 09:00. And the time of day is preserved: the
    /// old `max(due, startOfDay)` base moved a 15:00 daily task
    /// to midnight. The next occurrence is due + interval,
    /// stepped forward until it is in the future, so completing
    /// A long-overdue task never creates a past-dated one.
    /// The next occurrence that fails to save used to be
    /// silently lost — create returns the task but does not
    /// insert it when the INSERT fails, and the `_ =` call site
    /// discarded it. The failed occurrence is now kept in
    /// pendingNextOccurrence, surfaced in saveError, and retried
    /// on the next toggleComplete and on reload.
    private var pendingNextOccurrence: TaskItem?

    private func scheduleNextOccurrence(of task: TaskItem) {
        guard let next = Self.nextOccurrence(dueAt: task.dueAt, recurrence: task.recurrence, now: Date()) else { return }
        let created = create(title: task.title, dueAt: next, recurrence: task.recurrence, sourceNoteID: task.sourceNoteID)
        // Create only inserts into `tasks` when the save
        // succeeds — containment is the honest success test.
        guard tasks.contains(where: { $0.id == created.id }) else {
            pendingNextOccurrence = created
            saveError = "Couldn’t create the next occurrence of “\(task.title)” (\(saveError ?? "save failed")). It will be retried."
            return
        }
        pendingNextOccurrence = nil
    }

    /// Retries a next occurrence whose save failed.
    /// A retry that fails again keeps the pending occurrence
    /// (with the retry's fresh id — the old id was never saved,
    /// so nothing on disk references it).
    private func retryPendingNextOccurrence() {
        guard let pending = pendingNextOccurrence else { return }
        let created = create(title: pending.title, dueAt: pending.dueAt, recurrence: pending.recurrence, sourceNoteID: pending.sourceNoteID)
        guard tasks.contains(where: { $0.id == created.id }) else {
            pendingNextOccurrence = created
            saveError = "Couldn’t create the next occurrence of “\(pending.title)” (\(saveError ?? "save failed")). It will be retried."
            return
        }
        pendingNextOccurrence = nil
    }

    /// The next due date for a recurring task, strictly after
    /// `now`, preserving the due time of day. No due date bases
    /// on today 09:00 (the parseDueDate convention). Pure, so
    /// the recurrence rules are testable without the service.
    static func nextOccurrence(dueAt: Date?, recurrence: TaskItem.Recurrence, now: Date) -> Date? {
        guard recurrence != .none else { return nil }
        let calendar = Calendar.current
        var candidate = dueAt ?? calendar.date(bySettingHour: 9, minute: 0, second: 0, of: now) ?? now
        // Step by the interval until the candidate is in the
        // future. The cap keeps an ancient due date (or a clock
        // gone wrong) from looping forever: 400 daily steps is
        // over a year of catch-up, far beyond any real task.
        for _ in 0..<400 {
            let stepped: Date?
            switch recurrence {
            case .daily: stepped = calendar.date(byAdding: .day, value: 1, to: candidate)
            case .weekly: stepped = calendar.date(byAdding: .day, value: 7, to: candidate)
            case .monthly: stepped = calendar.date(byAdding: .month, value: 1, to: candidate)
            case .none: stepped = nil
            }
            guard let next = stepped else { return nil }
            candidate = next
            if candidate > now { return candidate }
        }
        return candidate > now ? candidate : nil
    }

    // MARK: - Reminders

    static func reminderIdentifier(for id: UUID) -> String { "notchdesk.task.\(id.uuidString)" }

    /// (Re)schedules the system reminder for a task: any pending
    /// request is removed first, then a new one is added only
    /// for an open task with a future due date. A past due date
    /// schedules nothing — the centre check and the overdue
    /// state cover it, and a calendar trigger in the past would
    /// fire unpredictably.
    private func rescheduleReminder(for task: TaskItem) {
        guard schedulesSystemReminders else { return }
        let centre = UNUserNotificationCenter.current()
        centre.removePendingNotificationRequests(withIdentifiers: [Self.reminderIdentifier(for: task.id)])
        guard !task.isCompleted, let due = task.dueAt, due > Date() else { return }
        requestNotificationPermissionIfNeeded()
        let content = UNMutableNotificationContent()
        content.title = "Task due"
        content.body = task.title
        content.sound = .default
        let components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: due)
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        centre.add(UNNotificationRequest(identifier: Self.reminderIdentifier(for: task.id),
                                         content: content, trigger: trigger))
    }

    private func cancelReminder(for id: UUID) {
        guard schedulesSystemReminders else { return }
        UNUserNotificationCenter.current()
            .removePendingNotificationRequests(withIdentifiers: [Self.reminderIdentifier(for: id)])
    }

    /// Asks for notification permission at the point of use —
    /// the first time a reminder is actually scheduled — the
    /// same pattern as TimerService. If the user declines, the
    /// System drops the request silently; the centre row and
    /// the overdue state still work, and Privacy Centre shows
    /// the permission state.
    private func requestNotificationPermissionIfNeeded() {
        guard !defaults.bool(forKey: notificationRequestedKey) else { return }
        defaults.set(true, forKey: notificationRequestedKey)
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Posts one Notification Centre row per newly-due task
    /// (kind.task). Called on launch and panel expand —
    /// there is no background tick, and the system notification
    /// is the timely alert; this row is the history. A task
    /// posts once per due date: changing the due date re-arms
    /// it (update clears the mark), deleting prunes it.
    func checkDueTasks(now: Date = Date()) {
        var posted = Set(defaults.stringArray(forKey: centrePostedKey) ?? [])
        var changed = false
        for task in tasks where !task.isCompleted {
            guard let due = task.dueAt, due <= now,
                  !posted.contains(task.id.uuidString) else { continue }
            centreAlertHandler?("Task due", task.title)
            posted.insert(task.id.uuidString)
            changed = true
        }
        // Prune marks for deleted tasks so the set cannot grow
        // forever. Completed tasks keep their mark: un-completing
        // an overdue task must not re-alert for the same due date.
        let liveIDs = Set(tasks.map { $0.id.uuidString })
        let pruned = posted.intersection(liveIDs)
        if pruned != posted { posted = pruned; changed = true }
        if changed { defaults.set(Array(posted), forKey: centrePostedKey) }
    }

    private func clearCentrePosted(_ id: UUID) {
        var posted = Set(defaults.stringArray(forKey: centrePostedKey) ?? [])
        if posted.remove(id.uuidString) != nil {
            defaults.set(Array(posted), forKey: centrePostedKey)
        }
    }

    /// Writes one task row (insert or upsert). Returns false on any
    /// failure and sets saveError; the caller rolls its in-memory
    /// change back (same contract as SnippetsService.save).
    @discardableResult
    private func save(_ task: TaskItem) -> Bool {
        return write("""
            INSERT INTO tasks (id, title, notes, due_at, is_completed, completed_at, created_at, recurrence, source_note_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET title=excluded.title, notes=excluded.notes, due_at=excluded.due_at,
            is_completed=excluded.is_completed, completed_at=excluded.completed_at, recurrence=excluded.recurrence;
            """,
            params: [.text(task.id.uuidString), .text(task.title), task.notes.map(SQLiteValue.text) ?? .null,
                     // Due_at / completed_at / created_at are REAL
                     // write.real, or load reads them back as floats
                     // and.asInt drops the row on restart.
                     task.dueAt.map { SQLiteValue.real($0.timeIntervalSince1970) } ?? .null,
                     .integer(task.isCompleted ? 1 : 0),
                     task.completedAt.map { SQLiteValue.real($0.timeIntervalSince1970) } ?? .null,
                     .real(task.createdAt.timeIntervalSince1970),
                     .text(task.recurrence.rawValue),
                     task.sourceNoteID.map { SQLiteValue.text($0.uuidString) } ?? .null])
    }
}
