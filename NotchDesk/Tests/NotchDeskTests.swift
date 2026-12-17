import AppKit
import Combine
import EventKit
import NotchDeskCore
import ServiceManagement
import UserNotifications
import XCTest
@testable import NotchDesk

/// App-level tests (run on macOS CI only). Storage is pointed at a temp
/// directory so tests never touch real user data.
final class StorageTests: XCTestCase {
    var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        Storage.testDirectory = dir
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        Storage.testDirectory = nil
        super.tearDown()
    }

    // A corrupt database file must fail open loudly (the
    // integrity check), never open "fine" and fail per-query in
    // every service while the panels look empty.
    func testCorruptDatabaseFailsOpen() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("this is not a sqlite database".utf8)
            .write(to: dir.appendingPathComponent("notchdesk.sqlite"))
        let storage = Storage()
        XCTAssertThrowsError(try storage.open(),
                             "a corrupt database must throw on open, not pretend to be empty")
        XCTAssertFalse(storage.isOpen)
    }

    // The move-aside recovery keeps the damaged file (never
    // deletes data) and a fresh database then opens and migrates.
    func testMoveDatabaseAsideKeepsDamagedFileAndFreshOpenWorks() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("this is not a sqlite database".utf8)
            .write(to: dir.appendingPathComponent("notchdesk.sqlite"))
        let storage = Storage()
        XCTAssertThrowsError(try storage.open())
        let moved = try storage.moveDatabaseAside()
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path),
                      "the damaged database must be kept in Backups/, never deleted")
        XCTAssertTrue(moved.lastPathComponent.hasPrefix("damaged-"))
        try storage.open()
        try storage.migrate()
        XCTAssertTrue(storage.isOpen)
    }

    // Services distinguish load failure from genuinely
    // empty, and a save against a closed database records a
    // saveError instead of vanishing silently.
    func testServiceLoadAndSaveFailureAreVisible() {
        let storage = Storage() // Never opened
        let notes = NotesService(storage: storage)
        XCTAssertTrue(notes.loadFailed, "load against a closed database must set loadFailed")
        _ = notes.create(body: "typed into a broken database")
        XCTAssertNotNil(notes.saveError, "a failed save must surface, never vanish")
        let tasks = TasksService(storage: storage)
        XCTAssertTrue(tasks.loadFailed)
        let shelf = FileShelfService(storage: storage)
        XCTAssertTrue(shelf.loadFailed)
        let clipboard = ClipboardService(storage: storage)
        clipboard.reload()
        XCTAssertTrue(clipboard.loadFailed)
    }

    // The migration must create EVERY table, not just the first
    // statement's (clipboard). The old test only asserted the clipboard
    // table, which is why the bug shipped.
    func testOpenAndMigrateCreatesTables() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let rows = try storage.query("SELECT name FROM sqlite_master WHERE type='table';", params: [])
        let names = Set(rows.compactMap { $0["name"]?.asText })
        for table in ["clipboard", "notes", "tasks", "focus_sessions", "workspaces", "snippets", "shelf", "search_index",
                      "automation_recipes", "automation_runs", "app_notifications"] {
            XCTAssertTrue(names.contains(table), "missing table: \(table)")
        }
        // V5 is the current schema: fresh installs get v1+v2+v3+v4+v5 in one
        // migrate (automation_recipes, automation_runs,
        // app_notifications, workspaces.last_used_at, snippets trigger /
        // folder / updated_at / last_used_at / use_count, workspaces
        // context_note / git_status / shortcut / widgets / is_builtin /
        // updated_at / window_layout). The old assertion said 1 — that
        // was the v1-only schema; migrate now ends at 6, so asserting
        // 1 would fail on a correct migration. Found while fixing
        // the idempotency test could not pass as written even
        // with the backup fixed. (added v5: automation_runs.source.
        // Added v6: tasks.trashed_at.)
        let version = try storage.query("PRAGMA user_version;", params: []).first?["user_version"]?.asInt
        XCTAssertEqual(version, 6)
        // The indexes the plan asked for exist, not just the tables.
        let indexRows = try storage.query("SELECT name FROM sqlite_master WHERE type='index';", params: [])
        let indexes = Set(indexRows.compactMap { $0["name"]?.asText })
        XCTAssertTrue(indexes.contains("idx_clipboard_created"), "missing index: idx_clipboard_created")
        XCTAssertTrue(indexes.contains("idx_notes_updated"), "missing index: idx_notes_updated")
        // Asserted only the v1 indexes.
        // The v2 indexes and the workspaces.last_used_at column are
        // asserted here too — a v2 statement silently failing to create
        // an index would otherwise have passed this suite.
        XCTAssertTrue(indexes.contains("idx_notifications_created"), "missing index: idx_notifications_created")
        XCTAssertTrue(indexes.contains("idx_automation_runs_recipe"), "missing index: idx_automation_runs_recipe")
        let workspaceColumns = try storage.query("PRAGMA table_info(workspaces);", params: [])
        let columnNames = Set(workspaceColumns.compactMap { $0["name"]?.asText })
        XCTAssertTrue(columnNames.contains("last_used_at"), "missing column: workspaces.last_used_at")
        // The v3 snippet columns (trigger / folder / updated_at /
        // last_used_at / use_count) exist after migration.
        let snippetColumns = try storage.query("PRAGMA table_info(snippets);", params: [])
        let snippetColumnNames = Set(snippetColumns.compactMap { $0["name"]?.asText })
        for column in ["trigger", "folder", "updated_at", "last_used_at", "use_count"] {
            XCTAssertTrue(snippetColumnNames.contains(column), "missing column: snippets.\(column)")
        }
        // The v4 workspace columns exist after migration.
        for column in ["context_note", "git_status", "shortcut", "widgets", "is_builtin", "updated_at", "window_layout"] {
            XCTAssertTrue(columnNames.contains(column), "missing column: workspaces.\(column)")
        }
        // The v6 tasks column exists after migration.
        let tasksColumns = try storage.query("PRAGMA table_info(tasks);", params: [])
        let tasksColumnNames = Set(tasksColumns.compactMap { $0["name"]?.asText })
        XCTAssertTrue(tasksColumnNames.contains("trashed_at"), "missing column: tasks.trashed_at")
        // Migrating twice is safe (idempotent) and keeps version 6.
        // The second call used to throw (backup filename had
        // second precision and copyItem throws when the destination
        // exists) — the backup is now uniquely named and non-fatal, and
        // no backup is taken at all when nothing will migrate.
        try storage.migrate()
        let version2 = try storage.query("PRAGMA user_version;", params: []).first?["user_version"]?.asInt
        XCTAssertEqual(version2, 6)
    }

    // : the UUID half of two backups taken in the
    // same second must get distinct filenames and neither may throw.
    // The old second-precision name collided and copyItem threw. This
    // calls backup(to:) twice directly with the filenames migrate
    // generates; resetting user_version to 1 between migrate calls
    // would NOT work — the v2 ALTER TABLE ADD COLUMN is not idempotent,
    // so the second migrate would throw on the duplicate column, not
    // on the backup. The uniqueness property lives in the filename, so
    // it is pinned here at the backup level.
    func testTwoBackupsInSameSecondDoNotCollide() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let dir = Storage.backupDirectory
        let first = dir.appendingPathComponent("pre-migrate-\(UUID().uuidString).sqlite")
        let second = dir.appendingPathComponent("pre-migrate-\(UUID().uuidString).sqlite")
        XCTAssertNotEqual(first.lastPathComponent, second.lastPathComponent)
        try storage.backup(to: first)   // Must not throw
        try storage.backup(to: second)  // Same second, must not throw
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path),
                      "first backup missing after backup(to:)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path),
                      "second backup missing after backup(to:) — same-second collision")
    }

    // The backup must contain committed data
    // still living in the WAL. The old copyItem backup copied
    // only the main file, so this note — written after the
    // last checkpoint — was missing from the backup. No
    // checkpoint is forced here on purpose.
    func testBackupIncludesUncheckpointedWALData() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let notes = NotesService(storage: storage)
        _ = notes.create(body: "written into the WAL")
        let backupURL = Storage.backupDirectory
            .appendingPathComponent(Storage.preMigrationBackupName())
        try storage.backup(to: backupURL)

        // Read the backup back as its own database.
        Storage.testDirectory = backupURL.deletingLastPathComponent()
            .appendingPathComponent("restore-check-\(UUID().uuidString)")
        defer { Storage.testDirectory = dir }
        try FileManager.default.createDirectory(at: Storage.testDirectory!,
                                                withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: backupURL,
            to: Storage.testDirectory!.appendingPathComponent("notchdesk.sqlite"))
        let restored = Storage()
        try restored.open()
        let rows = try restored.query("SELECT body FROM notes;", params: [])
        XCTAssertEqual(rows.compactMap { $0["body"]?.asText }, ["written into the WAL"],
                       "backup must include uncheckpointed WAL commits")
        restored.close()
    }

    // Backup names sort chronologically, and
    // pruneBackups keeps the newest by creation date — the
    // old mtime ordering was arbitrary because copyItem
    // backups inherited the source file's mtime.
    func testPruneBackupsKeepsNewestByCreationDate() throws {
        let older = Storage.preMigrationBackupName(now: Date(timeIntervalSince1970: 1_700_000_000))
        let newer = Storage.preMigrationBackupName(now: Date(timeIntervalSince1970: 1_700_000_100))
        XCTAssertLessThan(older, newer, "backup names must sort chronologically")
        XCTAssertTrue(older.hasPrefix("pre-migrate-"))

        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let backupsDir = Storage.backupDirectory
        // Migrate took its own pre-migration backup; clear it
        // so exactly the six test backups are pruned.
        for url in try FileManager.default.contentsOfDirectory(
            at: backupsDir, includingPropertiesForKeys: nil)
        where url.lastPathComponent.hasPrefix("pre-migrate-") {
            try FileManager.default.removeItem(at: url)
        }
        // Six backups with known distinct creation dates and
        // deliberately REVERSED modification dates: mtime
        // ordering would keep the wrong five.
        var urls: [URL] = []
        for i in 0..<6 {
            let url = backupsDir.appendingPathComponent(
                "pre-migrate-2020010\(i)T000000.000Z-test\(i).sqlite")
            try Data("backup \(i)".utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.creationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(i) * 100),
                 .modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(5 - i) * 100)],
                ofItemAtPath: url.path)
            urls.append(url)
        }
        storage.pruneBackups(keeping: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls[0].path),
                       "the oldest backup by creation date must be pruned")
        for url in urls.dropFirst() {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                          "newer backup \(url.lastPathComponent) must be kept")
        }
    }

    func testInsertAndQueryRoundTrip() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        try storage.execute("INSERT INTO notes (id, body, created_at, updated_at, pinned, tags) VALUES (?, ?, ?, ?, ?, ?);",
                            params: [.text("test-id"), .text("hello"), .integer(1), .integer(1), .integer(0), .text("[]")])
        let rows = try storage.query("SELECT body FROM notes WHERE id = ?;", params: [.text("test-id")])
        XCTAssertEqual(rows.first?["body"]?.asText, "hello")
    }

    func testNotesServiceCRUD() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = NotesService(storage: storage)
        let note = service.create(body: "# Shopping\n- milk")
        XCTAssertEqual(note.title, "Shopping")
        service.update(note, body: "# Shopping\n- milk\n- bread")
        XCTAssertEqual(service.notes.first?.body.contains("bread"), true)
        XCTAssertEqual(service.search("bread").count, 1)
        service.trash(note)
        XCTAssertTrue(service.notes.isEmpty)
    }

    // Tag search is a substring match, not exact-only —
    // "shop" must find a note tagged "shopping", and a leading
    // "#" in the query must not defeat the match.
    func testNotesTagSearchIsSubstring() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = NotesService(storage: storage)
        _ = service.create(body: "Buy milk #shopping")
        _ = service.create(body: "Deploy notes #work")
        XCTAssertEqual(service.search("shop").count, 1, "substring tag match")
        XCTAssertEqual(service.search("#shopping").count, 1, "leading # is stripped for tag matching")
        XCTAssertEqual(service.search("SHOPPING").count, 1, "tag matching is case-insensitive")
        XCTAssertEqual(service.search("nothing").count, 0)
    }

    // A note must survive a fresh service instance
    // reading the same database — the old load read created_at /
    // updated_at with.asInt, which is nil for a REAL column, so
    // every note vanished on restart. This test would fail on the
    // broken code (reloaded.notes is empty) and passes with
    // asTimeInterval +.real writes.
    func testNotesReloadFromFreshServiceKeepsTimestamps() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = NotesService(storage: storage)
        let note = service.create(body: "# Reload\nkeep me")
        service.update(note, body: "# Reload\nkeep me\n- more")
        let updatedAt = try XCTUnwrap(service.notes.first?.updatedAt)

        let reloaded = NotesService(storage: storage)
        XCTAssertEqual(reloaded.notes.count, 1, "note vanished on reload")
        let loaded = try XCTUnwrap(reloaded.notes.first)
        XCTAssertEqual(loaded.id, note.id)
        XCTAssertEqual(loaded.body, "# Reload\nkeep me\n- more")
        XCTAssertEqual(loaded.createdAt.timeIntervalSince1970,
                       note.createdAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(loaded.updatedAt.timeIntervalSince1970,
                       updatedAt.timeIntervalSince1970, accuracy: 0.001)
    }

    func testTasksServiceFromNote() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let notes = NotesService(storage: storage)
        let tasks = TasksService(storage: storage)
        let note = notes.create(body: "- [ ] Call the bank")
        let task = tasks.createFromNote(note, selectedLine: "- [ ] Call the bank")
        XCTAssertEqual(task.title, "Call the bank")
        XCTAssertEqual(tasks.openTasks.count, 1)
        tasks.toggleComplete(task)
        XCTAssertTrue(tasks.openTasks.isEmpty)
    }

    // A task must survive a fresh service instance,
    // with its due date, completion date and creation date intact.
    // The old load read created_at / due_at / completed_at with
    // .asInt, which is nil for a REAL column, so every task vanished
    // on restart. This test would fail on the broken code.
    func testTasksReloadFromFreshServiceKeepsDates() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = TasksService(storage: storage)
        let due = Date().addingTimeInterval(3600)
        let task = service.create(title: "Pay the bill", dueAt: due)
        service.toggleComplete(task)
        let completedAt = try XCTUnwrap(service.tasks.first?.completedAt)

        let reloaded = TasksService(storage: storage)
        XCTAssertEqual(reloaded.tasks.count, 1, "task vanished on reload")
        let loaded = try XCTUnwrap(reloaded.tasks.first)
        XCTAssertEqual(loaded.id, task.id)
        XCTAssertTrue(loaded.isCompleted)
        XCTAssertEqual(loaded.dueAt?.timeIntervalSince1970 ?? 0,
                       due.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(loaded.completedAt?.timeIntervalSince1970 ?? 0,
                       completedAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(loaded.createdAt.timeIntervalSince1970,
                       task.createdAt.timeIntervalSince1970, accuracy: 0.001)
    }

    // A failed persist must roll the in-memory change back —
    // and the reminder / centre state must only move when the write
    // really landed. Same trigger harness as the Snippets
    // tests. This fails on the pre-fix code: create left a phantom
    // task, toggleComplete spawned a next occurrence for a
    // completion that never saved, and delete cancelled the reminder
    // and cleared the centre mark for a task still on disk.
    func testFailedTaskCreateUpdateCompleteDeleteRollBack() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let suite = "notchdesk-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = TasksService(storage: storage, defaults: defaults)
        service.schedulesSystemReminders = false
        var posted: [String] = []
        service.centreAlertHandler = { _, title in posted.append(title) }
        let centreKey = "notchdesk.task.centrePosted"
        func centrePosted(_ id: UUID) -> Bool {
            (defaults.stringArray(forKey: centreKey) ?? []).contains(id.uuidString)
        }
        let blockInserts = "CREATE TRIGGER block_tasks_inserts BEFORE INSERT ON tasks BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;"
        let blockUpdates = "CREATE TRIGGER block_tasks_updates BEFORE UPDATE ON tasks BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;"
        let blockDeletes = "CREATE TRIGGER block_tasks_deletes BEFORE DELETE ON tasks BEGIN SELECT RAISE(ABORT, 'deletes blocked for test'); END;"

        // Create with writes blocked: no phantom task.
        try storage.execute(blockInserts, params: [])
        try storage.execute(blockUpdates, params: [])
        _ = service.create(title: "never saved")
        XCTAssertTrue(service.tasks.isEmpty,
                      "the unpersisted task must not linger in memory")
        XCTAssertNotNil(service.saveError, "the failure must still surface")
        XCTAssertEqual(TasksService(storage: storage, defaults: defaults).tasks.count, 0)
        try storage.execute("DROP TRIGGER block_tasks_inserts;", params: [])
        try storage.execute("DROP TRIGGER block_tasks_updates;", params: [])

        // A due RECURRING task, posted to the centre once.
        let task = service.create(title: "Overdue thing",
                                  dueAt: Date().addingTimeInterval(-3600), recurrence: .daily)
        service.checkDueTasks()
        XCTAssertEqual(posted, ["Overdue thing"])
        XCTAssertTrue(centrePosted(task.id))

        // Writes blocked: completing must not spawn a successor, an
        // edit must not move the title/due date or clear the centre
        // mark, and a delete must not cancel the reminder or clear
        // the mark. The UPDATE trigger blocks ONLY this row (WHEN
        // OLD.id =...): the completing save is an upsert, so its
        // UPDATE on conflict aborts — while a successor INSERT can
        // still succeed. That is the point: on the pre-fix code the
        // next occurrence was scheduled BEFORE the completing save,
        // so it was created even though the completion never saved.
        // (The id is a test-generated UUID, safe to interpolate;
        // bound parameters are not allowed in a trigger definition.)
        try storage.execute(
            "CREATE TRIGGER block_task_update BEFORE UPDATE ON tasks WHEN OLD.id = '\(task.id.uuidString)' BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;",
            params: [])
        try storage.execute(blockDeletes, params: [])
        service.toggleComplete(task)
        XCTAssertFalse(try XCTUnwrap(service.tasks.first { $0.id == task.id }).isCompleted)
        XCTAssertEqual(service.tasks.count, 1,
                       "no next occurrence may be scheduled for a completion that never saved")
        service.update(task, title: "edited but not saved",
                       dueAt: Date().addingTimeInterval(3600), recurrence: .weekly)
        let afterFailedEdit = try XCTUnwrap(service.tasks.first { $0.id == task.id })
        XCTAssertEqual(afterFailedEdit.title, "Overdue thing")
        XCTAssertEqual(afterFailedEdit.recurrence, .daily)
        XCTAssertTrue(centrePosted(task.id),
                      "a failed edit must not clear the centre mark for the due date still on disk")
        service.delete(task)
        XCTAssertTrue(service.tasks.contains(where: { $0.id == task.id }),
                      "a failed DELETE must not hide the task")
        XCTAssertTrue(centrePosted(task.id),
                      "a failed delete must not clear the centre mark")
        XCTAssertNotNil(service.saveError)
        XCTAssertEqual(TasksService(storage: storage, defaults: defaults).tasks.count, 1)
        try storage.execute("DROP TRIGGER block_task_update;", params: [])
        try storage.execute("DROP TRIGGER block_tasks_deletes;", params: [])

        // Recovery: deleting works, and the centre mark goes with it.
        service.delete(task)
        XCTAssertTrue(service.tasks.isEmpty)
        XCTAssertFalse(centrePosted(task.id))
        XCTAssertNil(service.saveError)

        // Recurring success path: completing a daily task schedules
        // exactly one next occurrence, dated in the future.
        let daily = service.create(title: "Daily thing",
                                   dueAt: Date().addingTimeInterval(3600), recurrence: .daily)
        service.toggleComplete(daily)
        XCTAssertEqual(service.tasks.count, 2)
        let next = try XCTUnwrap(service.tasks.first { $0.id != daily.id })
        XCTAssertEqual(next.recurrence, .daily)
        XCTAssertTrue((next.dueAt ?? .distantPast) > Date(),
                      "the next occurrence must be in the future")
        XCTAssertNil(service.saveError)
    }

    // When the next occurrence's save fails, the occurrence
    // must not be silently lost — it is kept as pending and
    // retried on the next reload, not dropped. The trigger blocks
    // only INSERTs of a fresh row (NEW.id!= the completed task's
    // id): the completion upsert still lands, so the failure is
    // exactly the successor's.
    func testFailedNextOccurrenceIsRetriedAfterReload() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let suite = "notchdesk-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = TasksService(storage: storage, defaults: defaults)
        service.schedulesSystemReminders = false
        let daily = service.create(title: "Daily thing",
                                   dueAt: Date().addingTimeInterval(3600), recurrence: .daily)
        try storage.execute(
            "CREATE TRIGGER block_successor_insert BEFORE INSERT ON tasks WHEN NEW.id != '\(daily.id.uuidString)' BEGIN SELECT RAISE(ABORT, 'successor blocked for test'); END;",
            params: [])
        service.toggleComplete(daily)
        XCTAssertTrue(try XCTUnwrap(service.tasks.first { $0.id == daily.id }).isCompleted,
                      "the completion itself must still save")
        XCTAssertEqual(service.tasks.count, 1,
                       "no successor yet — its save failed")
        XCTAssertNotNil(service.saveError)
        XCTAssertTrue(service.saveError?.contains("will be retried") == true,
                      "the failure must say the occurrence will be retried")
        try storage.execute("DROP TRIGGER block_successor_insert;", params: [])
        service.reload()
        XCTAssertEqual(service.tasks.count, 2,
                       "the pending next occurrence must appear once the store is reachable again")
        let next = try XCTUnwrap(service.tasks.first { $0.id != daily.id })
        XCTAssertEqual(next.recurrence, .daily)
        XCTAssertTrue((next.dueAt ?? .distantPast) > Date(),
                      "the retried occurrence must be dated in the future")
        XCTAssertNil(service.saveError, "a successful retry clears the error")
    }


    // The debounced auto-save path — the mechanism views actually
    // rely on — must persist without any explicit save call. The old
    // test only ever called save directly, so a broken auto-save sink
    // would have passed the suite.
    func testSettingsStoreAutoSavesWithoutExplicitSave() {
        let suite = "com.notchdesk.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults)
        store.timerWorkMinutes = 33
        store.theme = .dark
        // The auto-save is debounced 0.3 s on the main run loop; spin
        // the run loop long enough for the save to fire, then reload
        // without ever calling save.
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.timerWorkMinutes, 33)
        XCTAssertEqual(reloaded.theme, .dark)
    }

    // Reset removes ONLY SettingsStore-owned keys — timer state and
    // Automation guards must survive it.
    func testResetSettingsLeavesTimerAndAutomationKeysIntact() {
        let suite = "com.notchdesk.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let protected: [String: Any] = [
            "notchdesk.timer.snapshot": Data([7]),
            "notchdesk.timer.sessionsCount": 3,
            "notchdesk.automation.lastTimeFire": ["recipe": "2026-12-17"],
            "notchdesk.automation.lastPoll": 1_700_000_000.0,
        ]
        for (key, value) in protected { defaults.set(value, forKey: key) }
        let store = SettingsStore(defaults: defaults)
        store.theme = .dark
        store.timerWorkMinutes = 33
        store.save()
        store.resetToDefaults()
        for (key, value) in protected {
            XCTAssertNotNil(defaults.object(forKey: key),
                            "reset must never delete \(key)")
            if let data = value as? Data {
                XCTAssertEqual(defaults.data(forKey: key), data, "\(key) changed by reset")
            }
        }
        // And the settings themselves really did reset.
        XCTAssertEqual(store.theme, .system)
        XCTAssertEqual(store.timerWorkMinutes, 25)
        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.theme, .system)
        XCTAssertEqual(reloaded.timerWorkMinutes, 25)
    }

    // The timer uses the durations from Settings, not defaults.
    func testTimerServiceAppliesSettingsConfig() {
        let service = TimerService()
        defer { service.stop() }
        service.applyDurations(workMinutes: 45, shortBreakMinutes: 10, longBreakMinutes: 20)
        XCTAssertEqual(service.config.workSeconds, 45 * 60)
        XCTAssertEqual(service.config.shortBreakSeconds, 10 * 60)
        XCTAssertEqual(service.config.longBreakSeconds, 20 * 60)
    }

    // (service level): the panel calls the no-arg resume, which
    // must restore the paused phase. The break half of this is covered by
    // the Core FocusTimer tests; here we assert the service round-trips a
    // paused work phase through pause/resume.
    func testTimerServicePauseResumeRoundTrip() {
        let service = TimerService()
        defer { service.stop() }
        service.startWork()
        service.pause()
        XCTAssertEqual(service.phase, .paused)
        service.resume()
        XCTAssertEqual(service.phase, .work)
    }



    // The flush NotesPanelView performs when the selection
    // changes — synchronously writing the outgoing note's draft BEFORE
    // the selection moves — must persist. This pins the service-level
    // contract the view's flush relies on (update writes to SQLite
    // synchronously); the SwiftUI debounce timing itself would
    // need a UI-test host to prove.
    func testNotesAutosaveFlushPersistsBeforeSwitch() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = NotesService(storage: storage)
        let first = service.create(body: "first note")
        _ = service.create(body: "second note")
        // Simulate the view: the user typed in the first note, then
        // switched within the 0.5 s debounce window — the flush writes
        // the draft synchronously before the selection moves.
        service.update(first, body: "first note — edited just before switching")
        // Reload from disk: the edited body must be there.
        let reloaded = NotesService(storage: storage)
        XCTAssertEqual(reloaded.notes.first(where: { $0.id == first.id })?.body,
                       "first note — edited just before switching")
    }

    // Update with the note's own unchanged body must be a
    // no-op — it must not bump updatedAt. The debounced autosave fires
    // on every programmatic draft reset (note switch, onAppear) with
    // the newly selected note's own body; without this guard the list
    // (ordered by updated_at DESC) reordered itself ~500 ms after
    // every switch. The view-level guard in NotesPanelView stops the
    // task being scheduled at all; this pins the service-level
    // backstop that protects every caller.
    func testNotesUpdateWithUnchangedBodyDoesNotBumpUpdatedAt() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = NotesService(storage: storage)
        let note = service.create(body: "stable body")
        let before = service.notes.first(where: { $0.id == note.id })?.updatedAt
        service.update(note, body: "stable body")
        let after = service.notes.first(where: { $0.id == note.id })?.updatedAt
        XCTAssertEqual(after, before, "update() with an unchanged body must not bump updatedAt")
        // …and the guard must not swallow a real edit.
        service.update(note, body: "stable body — edited")
        XCTAssertEqual(service.notes.first(where: { $0.id == note.id })?.body, "stable body — edited")
        XCTAssertNotEqual(service.notes.first(where: { $0.id == note.id })?.updatedAt, before,
                          "a real edit must still bump updatedAt")
    }

    // A failed persist must roll the in-memory change back, so
    // memory and disk never disagree with only a banner as the trace.
    // Same harness as the Snippets tests: SQLite triggers abort
    // the write (RAISE(ABORT)) while SELECT still works — no
    // failing-store injection exists (Storage is concrete, not the
    // storageProtocol), so the trigger is the seam. This fails on
    // the pre-fix code: create left a phantom note, update kept the
    // unsaved body, trash hid the note, restore resurrected it, and
    // importNotes counted chunks that never saved.
    func testFailedNoteCreateUpdateTrashRestoreRollBack() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = NotesService(storage: storage)
        let blockInserts = "CREATE TRIGGER block_notes_inserts BEFORE INSERT ON notes BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;"
        let blockUpdates = "CREATE TRIGGER block_notes_updates BEFORE UPDATE ON notes BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;"

        // Create + import with writes blocked: nothing is kept, nothing counts.
        try storage.execute(blockInserts, params: [])
        try storage.execute(blockUpdates, params: [])
        let phantom = service.create(body: "never saved")
        XCTAssertTrue(service.notes.isEmpty,
                      "the unpersisted note must not linger in memory")
        XCTAssertFalse(service.notes.contains(where: { $0.id == phantom.id }))
        XCTAssertNotNil(service.saveError, "the failure must still surface")
        XCTAssertEqual(service.importNotes(from: "one\n---\n\ntwo"), 0,
                       "chunks that never saved must not count as imported")
        XCTAssertTrue(service.notes.isEmpty)
        XCTAssertEqual(NotesService(storage: storage).notes.count, 0,
                       "and nothing was written to disk either")
        try storage.execute("DROP TRIGGER block_notes_inserts;", params: [])
        try storage.execute("DROP TRIGGER block_notes_updates;", params: [])

        // A real note, then writes blocked again: edit / pin / trash
        // all leave the disk state untouched in memory.
        let note = service.create(body: "keep me")
        XCTAssertEqual(service.notes.count, 1)
        let originalUpdatedAt = try XCTUnwrap(service.notes.first { $0.id == note.id }).updatedAt
        try storage.execute(blockInserts, params: [])
        try storage.execute(blockUpdates, params: [])
        service.update(note, body: "edited but not saved")
        let afterFailedEdit = try XCTUnwrap(service.notes.first { $0.id == note.id })
        XCTAssertEqual(afterFailedEdit.body, "keep me",
                       "memory must keep the body that is still on disk")
        XCTAssertEqual(afterFailedEdit.updatedAt, originalUpdatedAt,
                       "a rolled-back edit must not bump updatedAt")
        service.togglePin(note)
        XCTAssertFalse(try XCTUnwrap(service.notes.first { $0.id == note.id }).pinned,
                       "a failed pin must not flip the pin the disk still holds")
        service.trash(note)
        XCTAssertTrue(service.notes.contains(where: { $0.id == note.id }),
                      "a failed trash must not hide the note")
        XCTAssertTrue(service.trashedNotes.isEmpty, "and it must not appear in trash either")
        XCTAssertNotNil(service.saveError)
        XCTAssertEqual(NotesService(storage: storage).notes.first { $0.id == note.id }?.body, "keep me")
        try storage.execute("DROP TRIGGER block_notes_inserts;", params: [])
        try storage.execute("DROP TRIGGER block_notes_updates;", params: [])

        // Recovery: trash works again, and a restore blocked mid-way
        // leaves the note in trash.
        service.trash(note)
        XCTAssertTrue(service.notes.isEmpty)
        XCTAssertEqual(service.trashedNotes.count, 1)
        try storage.execute(blockUpdates, params: [])
        service.restore(note)
        XCTAssertTrue(service.notes.isEmpty,
                      "a failed restore must not resurrect the note")
        XCTAssertEqual(service.trashedNotes.count, 1, "it must stay in trash")
        XCTAssertNotNil(service.saveError)
        try storage.execute("DROP TRIGGER block_notes_updates;", params: [])
        service.restore(note)
        XCTAssertEqual(service.notes.count, 1)
        XCTAssertTrue(service.trashedNotes.isEmpty)
        XCTAssertNil(service.saveError)
    }

    // A note whose create failed used to
    // stay a dead editor — update no-op'd because the note
    // was not in `notes`, so every autosave of the typing was
    // silently dropped. Now update recovers it: the upsert
    // inserts the row and the note joins the list.
    func testFailedNoteCreateIsRecoveredByUpdate() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = NotesService(storage: storage)
        let blockInserts = "CREATE TRIGGER block_notes_inserts BEFORE INSERT ON notes BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;"
        let blockUpdates = "CREATE TRIGGER block_notes_updates BEFORE UPDATE ON notes BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;"
        try storage.execute(blockInserts, params: [])
        try storage.execute(blockUpdates, params: [])
        let phantom = service.create(body: "first draft")
        XCTAssertTrue(service.notes.isEmpty, "the unpersisted note must not linger in memory")
        // Autosave while writes are still blocked: attempted,
        // fails honestly, and nothing is silently dropped —
        // the text stays in the editor for the next autosave.
        service.update(phantom, body: "still typing")
        XCTAssertTrue(service.notes.isEmpty)
        XCTAssertNotNil(service.saveError)
        try storage.execute("DROP TRIGGER block_notes_inserts;", params: [])
        try storage.execute("DROP TRIGGER block_notes_updates;", params: [])
        // The next autosave recovers the note with its latest text.
        service.update(phantom, body: "recovered text")
        XCTAssertNil(service.saveError)
        XCTAssertEqual(service.notes.count, 1,
                       "update() must recover a note whose create() failed")
        XCTAssertEqual(service.notes.first?.body, "recovered text")
        XCTAssertEqual(NotesService(storage: storage).notes.first?.body, "recovered text",
                       "the recovered note must be on disk, not just in memory")
    }

    // The terminate/resign-active flush contract. AppState
    // exposes flushPendingNoteDraft, which NotesPanelView registers
    // with the current draft on every draft/selection change;
    // appDelegate calls it from applicationWillTerminate and
    // applicationWillResignActive. Invoking it must persist the draft
    // through the service. Honest limit: this pins the AppState-level
    // contract only — the view-side registration and the AppDelegate
    // call sites need a manual check (type, then quit within
    // 500 ms; the text must survive relaunch).
    func testAppStateNoteDraftFlushContract() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let state = AppState()
        defer { state.timer.stop() }
        let note = state.notes.create(body: "original")
        // Simulate the view registering its draft: a closure that
        // writes the current draft through the service, as
        // NotesPanelView.registerDraftFlush does.
        state.flushPendingNoteDraft = { [weak state] in
            guard let state else { return }
            if let current = state.notes.notes.first(where: { $0.id == note.id }),
               current.body != "edited just before quitting" {
                state.notes.update(current, body: "edited just before quitting")
            }
        }
        // Simulate AppDelegate.applicationWillTerminate.
        state.flushPendingNoteDraft?()
        let reloaded = NotesService(storage: storage)
        XCTAssertEqual(reloaded.notes.first(where: { $0.id == note.id })?.body,
                       "edited just before quitting",
                       "the terminate flush must persist the pending draft")
        // No registration, no crash: invoking a nil flush (the Notes
        // Panel never appeared) must be a safe no-op.
        state.flushPendingNoteDraft = nil
        state.flushPendingNoteDraft?()
    }


    // AppState against a corrupt database records the
    // storage error (the panel's data-error state keys off it),
    // services report loadFailed instead of looking new/empty,
    // and move-aside recovery clears the error.
    func testAppStateStorageErrorAndRecovery() throws {
        let dir = try XCTUnwrap(Storage.testDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("this is not a sqlite database".utf8)
            .write(to: dir.appendingPathComponent("notchdesk.sqlite"))
        let state = AppState()
        defer { state.timer.stop(); state.clipboard.stop(); state.automation.stop() }
        XCTAssertNotNil(state.appStateStorageError,
                        "corrupt database must surface as a data error, not empty panels")
        XCTAssertTrue(state.notes.loadFailed)
        XCTAssertFalse(state.retryStorage(), "retry against the same corrupt file must keep failing honestly")
        XCTAssertNotNil(state.appStateStorageError)
        XCTAssertNil(state.moveDatabaseAsideAndRetry(),
                     "move-aside + fresh database must recover")
        XCTAssertNil(state.appStateStorageError)
        XCTAssertFalse(state.notes.loadFailed)
    }


    // User-chosen exclusions actually exclude (exact match and
    // sub-bundle prefix), while other apps are unaffected.
    func testClipboardUserExclusionsApplied() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = ClipboardService(storage: storage)
        service.excludedAppsProvider = { ["com.example.secret"] }
        XCTAssertTrue(service.isExcluded("com.example.secret"))
        XCTAssertTrue(service.isExcluded("com.example.secret.helper"))
        XCTAssertFalse(service.isExcluded("com.example.other"))
        XCTAssertFalse(service.isExcluded("com.apple.Notes"))
        XCTAssertTrue(service.isExcluded("com.agilebits.onepassword"))
    }

    // The exclusion entry refuses shapes that can never be
    // A bundle ID, so a typo is caught at entry instead of
    // silently never excluding anything. The check is loose on
    // purpose: odd-but-real IDs (digits, underscores) pass.
    func testExcludedAppBundleIDShape() {
        XCTAssertTrue(ClipboardService.isValidBundleID("com.example.app"))
        XCTAssertTrue(ClipboardService.isValidBundleID("com.example"))
        XCTAssertTrue(ClipboardService.isValidBundleID("com.apple.Music"))
        XCTAssertTrue(ClipboardService.isValidBundleID("com.example.my_app"))
        XCTAssertTrue(ClipboardService.isValidBundleID("com.example.2fa"))
        XCTAssertFalse(ClipboardService.isValidBundleID("example"),
                       "a bare word has no dot and can never be a bundle ID")
        XCTAssertFalse(ClipboardService.isValidBundleID("com.example."),
                       "a trailing dot leaves an empty part")
        XCTAssertFalse(ClipboardService.isValidBundleID("com..example.app"),
                       "a doubled dot leaves an empty part")
        XCTAssertFalse(ClipboardService.isValidBundleID("com.example app"),
                       "a space is never in a bundle ID")
        XCTAssertFalse(ClipboardService.isValidBundleID("com/example/app"),
                       "slashes are never in a bundle ID")
        XCTAssertFalse(ClipboardService.isValidBundleID(""))
    }

    // The.integer branch of SQLiteValue.asTimeInterval is
    // never exercised by any reload test — every timestamp column has
    // REAL affinity, so even a bound.integer reads back as.real
    // (see the clipboard test below: its "legacy integer row" is
    // stored as REAL despite its name). Pin the branch directly, so
    // A legacy INTEGER timestamp still loads if one ever appears.
    // This fails on code that only accepts.real.
    func testAsTimeIntervalAcceptsIntegerAndReal() {
        XCTAssertEqual(SQLiteValue.integer(1_700_000_000).asTimeInterval, 1_700_000_000)
        XCTAssertEqual(SQLiteValue.real(1_700_000_000.5).asTimeInterval, 1_700_000_000.5)
        XCTAssertEqual(SQLiteValue.integer(0).asTimeInterval, 0)
        XCTAssertNil(SQLiteValue.text("1700000000").asTimeInterval)
        XCTAssertNil(SQLiteValue.null.asTimeInterval)
    }

    // Clipboard history and trash must survive a
    // fresh service instance. Rows are seeded with both a bound
    // .integer timestamp and a.real one — but the created_at column
    // has REAL affinity, so SQLite stores BOTH as REAL (the
    // "legacy integer row" below is a REAL row despite its name; the
    // .integer branch of asTimeInterval is pinned by
    // testAsTimeIntervalAcceptsIntegerAndReal, not by this test).
    // Before the fix, the old.asInt load dropped both rows. This
    // test would fail on the broken code (items and trashedItems
    // both empty).
    func testClipboardReloadFromFreshServiceKeepsHistoryAndTrash() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let now = Date().timeIntervalSince1970
        try storage.execute(
            "INSERT INTO clipboard (id, text, kind, created_at, pinned, source_app, file_urls) VALUES (?, ?, ?, ?, ?, ?, ?);",
            params: [.text(UUID().uuidString), .text("legacy integer row"), .text("text"),
                     .integer(Int64(now)), .integer(0), .null, .text("[]")])
        try storage.execute(
            "INSERT INTO clipboard (id, text, kind, created_at, pinned, source_app, file_urls) VALUES (?, ?, ?, ?, ?, ?, ?);",
            params: [.text(UUID().uuidString), .text("real row"), .text("text"),
                     .real(now), .integer(0), .null, .text("[]")])
        let trashedID = UUID().uuidString
        try storage.execute(
            "INSERT INTO clipboard (id, text, kind, created_at, pinned, source_app, file_urls, trashed_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?);",
            params: [.text(trashedID), .text("trashed row"), .text("text"),
                     .real(now), .integer(0), .null, .text("[]"), .real(now)])

        let service = ClipboardService(storage: storage)
        service.start()
        defer { service.stop() }
        XCTAssertEqual(service.items.count, 2, "clipboard history vanished on reload")
        XCTAssertTrue(service.items.contains { $0.text == "legacy integer row" },
                      "legacy row (bound as .integer, stored as REAL) did not load")
        XCTAssertTrue(service.items.contains { $0.text == "real row" })
        XCTAssertEqual(service.items.first?.createdAt.timeIntervalSince1970 ?? 0,
                       now, accuracy: 1.0)
        service.loadTrashed()
        XCTAssertEqual(service.trashedItems.count, 1, "trashed item vanished on reload")
        XCTAssertEqual(service.trashedItems.first?.id.uuidString, trashedID)
    }


    // The foreground-only poll gate as a truth
    // table — the poll itself needs a real pasteboard, but the
    // decision does not. The 60-second boundary is inclusive.
    func testClipboardPollGateTruthTable() {
        XCTAssertTrue(ClipboardService.shouldPoll(isAppActive: true, isPanelOpen: false,
                                                  secondsSinceActive: 3600),
                      "a frontmost app always polls")
        XCTAssertTrue(ClipboardService.shouldPoll(isAppActive: false, isPanelOpen: true,
                                                  secondsSinceActive: 3600),
                      "an open panel always polls")
        XCTAssertTrue(ClipboardService.shouldPoll(isAppActive: false, isPanelOpen: false,
                                                  secondsSinceActive: 59),
                      "a recently-frontmost app still polls")
        XCTAssertTrue(ClipboardService.shouldPoll(isAppActive: false, isPanelOpen: false,
                                                  secondsSinceActive: 60),
                      "exactly 60 s still polls (the old code returned early only past 60)")
        XCTAssertFalse(ClipboardService.shouldPoll(isAppActive: false, isPanelOpen: false,
                                                   secondsSinceActive: 61),
                       "past 60 s in the background the poll must skip the read")
    }

    // A failed persist must roll the in-memory change back, so
    // memory and disk never disagree with only a banner as the trace.
    // Same trigger harness as the Snippets tests; captures go
    // through the real pasteboard, as in the other clipboard tests.
    // This fails on the pre-fix code: a failed capture left a phantom
    // item (and poisoned the duplicate check, so retrying the same
    // text was swallowed), a failed delete/clear-all hid items that
    // were still on disk, and a failed restore resurrected one.
    func testFailedClipboardWritesRollBack() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = ClipboardService(storage: storage)
        service.start()
        defer { service.stop() }
        let pb = NSPasteboard.general
        func capture(_ text: String) {
            pb.clearContents()
            pb.setString(text, forType: .string)
            service.capture(from: pb)
        }
        let blockInserts = "CREATE TRIGGER block_clipboard_inserts BEFORE INSERT ON clipboard BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;"
        let blockUpdates = "CREATE TRIGGER block_clipboard_updates BEFORE UPDATE ON clipboard BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;"

        // Capture with INSERT blocked: nothing is kept, and the failed
        // capture does not poison the duplicate check — retrying the
        // same text after writes recover still stores it.
        try storage.execute(blockInserts, params: [])
        capture("never saved")
        XCTAssertTrue(service.items.isEmpty,
                      "the unpersisted item must not linger in memory")
        XCTAssertNotNil(service.saveError, "the failure must still surface")
        let diskRows = try storage.query("SELECT COUNT(*) AS c FROM clipboard;", params: [])
        XCTAssertEqual(diskRows.first?["c"]?.asInt, 0, "and nothing was written to disk either")
        try storage.execute("DROP TRIGGER block_clipboard_inserts;", params: [])
        capture("never saved")
        XCTAssertEqual(service.items.count, 1,
                       "retrying the same text must store it once writes recover")
        XCTAssertNil(service.saveError)

        // Writes blocked: pin / delete / clear-all leave the disk
        // state untouched in memory.
        let item = try XCTUnwrap(service.items.first)
        try storage.execute(blockUpdates, params: [])
        service.pin(item)
        XCTAssertFalse(try XCTUnwrap(service.items.first { $0.id == item.id }).pinned,
                       "a failed pin must not flip the pin the disk still holds")
        service.delete(item)
        XCTAssertTrue(service.items.contains(where: { $0.id == item.id }),
                      "a failed delete must not hide the item")
        XCTAssertTrue(service.trashedItems.isEmpty)
        service.clearAll()
        XCTAssertTrue(service.items.contains(where: { $0.id == item.id }),
                      "a failed clear-all must not empty the list")
        XCTAssertNotNil(service.saveError)
        try storage.execute("DROP TRIGGER block_clipboard_updates;", params: [])

        // Recovery: delete works, and a restore blocked mid-way
        // leaves the item in trash.
        service.delete(item)
        XCTAssertTrue(service.items.isEmpty)
        service.loadTrashed()
        XCTAssertEqual(service.trashedItems.count, 1)
        try storage.execute(blockUpdates, params: [])
        service.restore(item)
        XCTAssertTrue(service.items.isEmpty,
                      "a failed restore must not resurrect the item")
        XCTAssertEqual(service.trashedItems.count, 1, "it must stay in trash")
        XCTAssertNotNil(service.saveError)
        try storage.execute("DROP TRIGGER block_clipboard_updates;", params: [])
        service.restore(item)
        XCTAssertEqual(service.items.count, 1)
        XCTAssertTrue(service.trashedItems.isEmpty)
        XCTAssertNil(service.saveError)
    }

    // A failed retention prune must not hide rows that are
    // still on disk — the expired item stays visible until the
    // trash write really lands. (start preserves the prune
    // failure across pruneTrash's no-op DELETE, so the banner
    // is not erased by a later success.)
    func testFailedClipboardPruneKeepsExpiredItems() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let old = Date().addingTimeInterval(-40 * 86_400).timeIntervalSince1970
        try storage.execute(
            "INSERT INTO clipboard (id, text, kind, created_at, pinned, source_app, file_urls) VALUES (?, ?, ?, ?, ?, ?, ?);",
            params: [.text(UUID().uuidString), .text("expired item"), .text("text"),
                     .real(old), .integer(0), .null, .text("[]")])
        try storage.execute(
            "CREATE TRIGGER block_clipboard_updates BEFORE UPDATE ON clipboard BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;",
            params: [])
        let service = ClipboardService(storage: storage)
        service.start()
        defer { service.stop() }
        XCTAssertTrue(service.items.contains(where: { $0.text == "expired item" }),
                      "a failed prune must not hide an expired row that is still on disk")
        XCTAssertNotNil(service.saveError, "the prune failure must still surface")
        try storage.execute("DROP TRIGGER block_clipboard_updates;", params: [])
        // Recovery: a fresh service prunes the expired row into trash.
        let recovered = ClipboardService(storage: storage)
        recovered.start()
        defer { recovered.stop() }
        XCTAssertFalse(recovered.items.contains(where: { $0.text == "expired item" }))
        recovered.loadTrashed()
        XCTAssertTrue(recovered.trashedItems.contains(where: { $0.text == "expired item" }),
                      "the expired row must land in trash once writes recover")
    }

    // A shelved file must survive a fresh service
    // instance, with its added and expiry dates intact. The old
    // load read added_at / expires_at with.asInt, which is nil
    // for a REAL column, so every shelved file vanished on restart.
    // This test would fail on the broken code.
    func testFileShelfReloadFromFreshServiceKeepsDates() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let fileURL = dir.appendingPathComponent("reload-test.txt")
        try "shelf me".write(to: fileURL, atomically: true, encoding: .utf8)
        let service = FileShelfService(storage: storage)
        XCTAssertTrue(service.add(url: fileURL, maxBytes: 10_000_000, expiryDays: 7))
        XCTAssertEqual(service.files.count, 1)
        let addedAt = try XCTUnwrap(service.files.first).addedAt
        let expiresAt = try XCTUnwrap(service.files.first?.expiresAt)

        let reloaded = FileShelfService(storage: storage)
        XCTAssertEqual(reloaded.files.count, 1, "shelved file vanished on reload")
        let loaded = try XCTUnwrap(reloaded.files.first)
        XCTAssertEqual(loaded.name, "reload-test.txt")
        XCTAssertEqual(loaded.addedAt.timeIntervalSince1970,
                       addedAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(loaded.expiresAt?.timeIntervalSince1970 ?? 0,
                       expiresAt.timeIntervalSince1970, accuracy: 0.001)
    }

    // Folders and unreadable/missing files
    // must be refused with the real reason — the old add
    // accepted a directory (its attribute size is tiny) and
    // defaulted a failed size read to 0.
    func testFileShelfRejectsFoldersAndUnreadableFiles() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = FileShelfService(storage: storage)

        let folder = dir.appendingPathComponent("a-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertFalse(service.add(url: folder, maxBytes: 10_000_000, expiryDays: 7),
                       "a folder must not be shelved as a file")
        XCTAssertTrue(service.files.isEmpty)
        XCTAssertTrue(service.lastAddError?.contains("folder") == true,
                      "the refusal must name the real reason")

        let missing = dir.appendingPathComponent("does-not-exist.txt")
        XCTAssertFalse(service.add(url: missing, maxBytes: 10_000_000, expiryDays: 7),
                       "a missing file must not be shelved at size 0")
        XCTAssertTrue(service.files.isEmpty)
        XCTAssertNotNil(service.lastAddError)

        let unreadable = dir.appendingPathComponent("unreadable.txt")
        try "secret".write(to: unreadable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000],
                                              ofItemAtPath: unreadable.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644],
                                                   ofItemAtPath: unreadable.path)
        }
        XCTAssertFalse(service.add(url: unreadable, maxBytes: 10_000_000, expiryDays: 7),
                       "an unreadable file must be refused")
        XCTAssertTrue(service.files.isEmpty)

        // A real file still adds, and clears the refusal.
        let real = dir.appendingPathComponent("real.txt")
        try "shelf me".write(to: real, atomically: true, encoding: .utf8)
        XCTAssertTrue(service.add(url: real, maxBytes: 10_000_000, expiryDays: 7))
        XCTAssertNil(service.lastAddError)
        XCTAssertEqual(service.files.count, 1)
    }

    // The same file dropped twice must not
    // create two rows; pinning must persist and exempt the file
    // from expiry; Reveal of a moved/deleted file must say so.
    func testShelfDuplicateDropIsRefused() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = FileShelfService(storage: storage)
        let fileURL = dir.appendingPathComponent("dup.txt")
        try "dup".write(to: fileURL, atomically: true, encoding: .utf8)
        XCTAssertTrue(service.add(url: fileURL, maxBytes: 10_000_000, expiryDays: 7))
        XCTAssertFalse(service.add(url: fileURL, maxBytes: 10_000_000, expiryDays: 7),
                       "dropping the same file twice must not duplicate the row")
        XCTAssertEqual(service.files.count, 1)
        XCTAssertTrue(service.lastAddError?.contains("already") == true)
    }

    func testShelfPinPersistsAndSkipsExpiry() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = FileShelfService(storage: storage)
        let pinnedURL = dir.appendingPathComponent("pinned.txt")
        let plainURL = dir.appendingPathComponent("plain.txt")
        try "pin me".write(to: pinnedURL, atomically: true, encoding: .utf8)
        try "prune me".write(to: plainURL, atomically: true, encoding: .utf8)
        XCTAssertTrue(service.add(url: pinnedURL, maxBytes: 10_000_000, expiryDays: 7))
        XCTAssertTrue(service.add(url: plainURL, maxBytes: 10_000_000, expiryDays: 7))
        service.setPinned(service.files.first(where: { $0.name == "pinned.txt" })!, pinned: true)
        XCTAssertTrue(service.files.first(where: { $0.name == "pinned.txt" })?.pinned == true)
        XCTAssertTrue(service.files.first?.name == "pinned.txt", "pinned files sort first")
        // Force both expiries into the past, then reload (init
        // runs pruneExpired): the pinned file must survive.
        let past = Date().addingTimeInterval(-3600).timeIntervalSince1970
        try storage.execute("UPDATE shelf SET expires_at = ?;", params: [.real(past)])
        let reloaded = FileShelfService(storage: storage)
        XCTAssertEqual(reloaded.files.count, 1, "only the pinned file may survive expiry")
        XCTAssertEqual(reloaded.files.first?.name, "pinned.txt")
        XCTAssertTrue(reloaded.files.first?.pinned == true, "the pin must survive reload")
    }

    func testShelfRevealMissingFileReturnsFalse() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = FileShelfService(storage: storage)
        let fileURL = dir.appendingPathComponent("gone.txt")
        try "gone".write(to: fileURL, atomically: true, encoding: .utf8)
        XCTAssertTrue(service.add(url: fileURL, maxBytes: 10_000_000, expiryDays: 7))
        try FileManager.default.removeItem(at: fileURL)
        XCTAssertFalse(service.revealInFinder(service.files.first!),
                       "Reveal of a moved/deleted file must report failure, not silently do nothing")
    }

    // Remove / setPinned / clear used to
    // mutate the in-memory list and ignore the save failure —
    // the shelf looked emptied or unpinned while every row was
    // still in the database, and the files reappeared on
    // restart. Now each rolls the in-memory change back when
    // the write fails, exactly as add already did.
    func testShelfRemovePinClearRollBackOnSaveFailure() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = FileShelfService(storage: storage)
        let firstURL = dir.appendingPathComponent("first.txt")
        let secondURL = dir.appendingPathComponent("second.txt")
        try "one".write(to: firstURL, atomically: true, encoding: .utf8)
        try "two".write(to: secondURL, atomically: true, encoding: .utf8)
        XCTAssertTrue(service.add(url: firstURL, maxBytes: 10_000_000, expiryDays: 7))
        XCTAssertTrue(service.add(url: secondURL, maxBytes: 10_000_000, expiryDays: 7))
        XCTAssertEqual(service.files.count, 2)
        // Every write now fails: the database handle is closed.
        storage.close()
        let first = try XCTUnwrap(service.files.first(where: { $0.name == "first.txt" }))
        let second = try XCTUnwrap(service.files.first(where: { $0.name == "second.txt" }))

        service.remove(first)
        XCTAssertNotNil(service.saveError, "the failed remove must surface")
        XCTAssertTrue(service.files.contains { $0.id == first.id },
                      "a failed remove must not drop the file from the shelf")

        service.setPinned(second, pinned: true)
        XCTAssertNotNil(service.saveError, "the failed pin must surface")
        XCTAssertFalse(service.files.first(where: { $0.id == second.id })?.pinned == true,
                       "a failed pin must not change the pin state")

        service.clear()
        XCTAssertNotNil(service.saveError, "the failed clear must surface")
        XCTAssertEqual(service.files.count, 2, "a failed clear must not empty the shelf")
    }

    // The keycode table covers the full alphabet and rejects
    // unknown keys instead of silently returning Space (49).
    func testHotkeyKeyCodes() {
        XCTAssertEqual(HotkeyManager.keyCode(for: "g"), 5)
        XCTAssertEqual(HotkeyManager.keyCode(for: "r"), 15)
        XCTAssertEqual(HotkeyManager.keyCode(for: "m"), 46)
        XCTAssertEqual(HotkeyManager.keyCode(for: "t"), 17)
        XCTAssertEqual(HotkeyManager.keyCode(for: "space"), 49)
        XCTAssertEqual(HotkeyManager.keyCode(for: "return"), 36)
        XCTAssertEqual(HotkeyManager.keyCode(for: "f5"), 96)
        XCTAssertEqual(HotkeyManager.keyCode(for: "up"), 126)
        XCTAssertNil(HotkeyManager.keyCode(for: "§"))
        XCTAssertNil(HotkeyManager.keyCode(for: ""))
    }

    // Built-in commands are real search results now.
    func testSearchReturnsBuiltinCommands() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = SearchService(storage: storage)
        let results = service.search("new note", notes: [], clipboard: [], snippets: [])
        XCTAssertTrue(results.contains { if case .runCommand("new-note") = $0.action { return true }; return false },
                      "expected a 'New note' command result")
        let focus = service.search("start focus", notes: [], clipboard: [], snippets: [])
        XCTAssertTrue(focus.contains { if case .runCommand("start-focus") = $0.action { return true }; return false })
    }

    // (a) commands used to need score >= 60 while every
    // other kind needed > 0, so a weak (fuzzy-only) command
    // match never appeared — "nw nt" is a subsequence of
    // "New note" (score ~47) and must now return the command.
    // (b) task search used to score the title only, so a query
    // matching only the task's notes found nothing.
    func testSearchCoverageAsymmetries() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = SearchService(storage: storage)
        let fuzzy = service.search("nw nt", notes: [], clipboard: [], snippets: [])
        XCTAssertTrue(fuzzy.contains { if case .runCommand("new-note") = $0.action { return true }; return false },
                      "a fuzzy command match (score > 0) must appear, as other kinds do")
        let task = TaskItem(id: UUID(), title: "Call", notes: "Call the bank about the mortgage",
                            dueAt: nil, isCompleted: false, completedAt: nil,
                            createdAt: Date(), recurrence: .none, sourceNoteID: nil)
        let byNotes = service.search("mortgage", notes: [], clipboard: [], snippets: [], tasks: [task])
        XCTAssertTrue(byNotes.contains { $0.kind == .task },
                      "a query matching only a task's notes must find the task")
        let byTitle = service.search("Call", notes: [], clipboard: [], snippets: [], tasks: [task])
        XCTAssertTrue(byTitle.contains { $0.kind == .task })
    }

    // Perform must return false when the
    // action could not be done — an unknown command id, or a
    // workspace that no longer exists. The old code returned
    // true for both, so the panel claimed success for an action
    // that never ran.
    func testPerformReturnsFalseForUnknownCommandAndMissingWorkspace() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let state = AppState()
        defer { state.timer.stop() }
        let service = SearchService(storage: storage)

        let unknown = SearchService.Result(id: "cmd-unknown", title: "Unknown",
                                           subtitle: nil, kind: .command,
                                           action: .runCommand("no-such-command"))
        XCTAssertFalse(service.perform(unknown, appState: state),
                       "an unknown command id must not report success")

        let missing = SearchService.Result(id: "ws-missing", title: "Gone",
                                           subtitle: nil, kind: .workspace,
                                           action: .restoreWorkspace(UUID()))
        XCTAssertFalse(service.perform(missing, appState: state),
                       "restoring a workspace that no longer exists must not report success")

        let known = SearchService.Result(id: "cmd-settings", title: "Settings",
                                         subtitle: nil, kind: .command,
                                         action: .runCommand("open-settings"))
        XCTAssertTrue(service.perform(known, appState: state),
                      "a known command must still report success")
        XCTAssertEqual(state.activePanel, .settings)
    }

    // Search must refresh a stale
    // installed-apps cache — an app installed while the panel
    // stayed open never appeared in results, because only the
    // panel's onAppear refreshed it. The test installs a fake
    // app into ~/Applications after the cache is populated, then
    // searches: on the pre-fix code the app never appears.
    func testSearchRefreshesStaleInstalledAppsCache() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = SearchService(storage: storage)
        service.installedAppsCacheMaxAge = 0 // Every search re-enumerates
        _ = service.refreshInstalledApps() // Populate the cache first
        XCTAssertFalse(service.installedApps().contains { $0.bundleID == "com.notchdesk.test.app" })

        let homeApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications")
        try FileManager.default.createDirectory(at: homeApps, withIntermediateDirectories: true)
        let appURL = homeApps.appendingPathComponent("__NotchDeskTestApp__.app")
        try? FileManager.default.removeItem(at: appURL) // Leftover from a crashed earlier run
        defer { try? FileManager.default.removeItem(at: appURL) }
        try FileManager.default.createDirectory(at: appURL.appendingPathComponent("Contents"),
                                                withIntermediateDirectories: true)
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>com.notchdesk.test.app</string>
            <key>CFBundleName</key><string>__NotchDeskTestApp__</string>
            </dict></plist>
            """
        try plist.write(to: appURL.appendingPathComponent("Contents/Info.plist"),
                        atomically: true, encoding: .utf8)

        let results = service.search("__NotchDeskTestApp__", notes: [], clipboard: [], snippets: [])
        XCTAssertTrue(results.contains { if case .launchApp("com.notchdesk.test.app") = $0.action { return true }; return false },
                      "a newly installed app must appear in search without relaunching")
    }

    // The calculation result displays "= 408" but copies
    // just "408" — pasting "= 408" into a document or a
    // spreadsheet cell is never what the user wants.
    func testCalculationCopiesNumberWithoutEqualsSign() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = SearchService(storage: storage)
        XCTAssertEqual(service.evaluateCalculation("12*34"), "408")
        let results = service.search("12*34", notes: [], clipboard: [], snippets: [])
        guard let calc = results.first(where: { $0.kind == .calculation }) else {
            return XCTFail("a calculation query must return a calculation result")
        }
        XCTAssertEqual(calc.title, "= 408", "the row still shows the equals sign")
        if case .copyText(let text) = calc.action {
            XCTAssertEqual(text, "408", "copying the result must not include the equals sign")
        } else {
            XCTFail("the calculation action must be a plain-text copy")
        }
    }

    // A calculation result must always copy with a dot
    // decimal separator — the formatter is pinned to en_US_POSIX,
    // so "1/3" copies as "0.333333" even on a device whose locale
    // writes decimals with a comma. Note: this test only turns red
    // on a non-US-locale host (or a host whose default locale uses
    // A comma); on a US host it pins the behaviour instead.
    func testCalculationUsesDotDecimalSeparator() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = SearchService(storage: storage)
        XCTAssertEqual(service.evaluateCalculation("1/3"), "0.333333")
        XCTAssertEqual(service.evaluateCalculation("2.5+2.5"), "5")
    }

    // A perfect note match outranks a weak app match (global
    // ranking, not kind grouping). the old query "deploy" was
    // machine-dependent — an installed app named e.g. "Deploy" would
    // outrank the note on that host. The query is now a nonsense
    // token ("zqxwvj") that no installed or running app can match:
    // No app name contains it, and the subsequence fuzzy match would
    // need z-q-x-w-v-j in order in one app title. The note carries
    // the token in its body, so the test still proves a note match
    // outranks any app match — on every machine. includeFiles is off
    // so the Spotlight file cache cannot contribute a stray match.
    func testSearchRanksGlobally() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = SearchService(storage: storage)
        service.includeFiles = false
        let note = Note(body: "zqxwvj deploy checklist")
        let results = service.search("zqxwvj", notes: [note], clipboard: [], snippets: [])
        XCTAssertFalse(results.isEmpty)
        XCTAssertEqual(results.first?.kind, .note)
    }

    // There is no FTS index any more — it was
    // built once, never queried and never kept fresh. Search
    // reads the in-memory services, so a note is findable the
    // moment it exists, with no index build step. (Replaces
    // testSearchIndexBuildAndDelete, which pinned the dead
    // machinery.)
    func testSearchFindsNoteBodyWithoutIndex() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = SearchService(storage: storage)
        let note = Note(body: "Quarterly report\nthe zebra budget is approved")
        let results = service.search("zebra", notes: [note], clipboard: [], snippets: [])
        XCTAssertTrue(results.contains { $0.kind == .note },
                      "note body text must be searchable without any index")
        let rows = try storage.query("SELECT COUNT(*) AS c FROM search_index;", params: [])
        XCTAssertEqual(rows.first?["c"]?.asInt, 0,
                       "nothing writes the reserved search_index table")
    }

    // Per-kind caps apply AFTER the
    // global sort. Eight weak clipboard matches in source order
    // must not crowd out the one exact match that comes last;
    // Clipboard matches full text (not just the 120-char
    // preview); snippets match body/tags; tasks, workspaces,
    // recipes and settings are searchable kinds.
    func testSearchCapsAfterSortAndWidenedMatching() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = SearchService(storage: storage)
        service.includeFiles = false
        var clipboard: [ClipboardItem] = (0..<8).map { i in
            ClipboardItem(text: "deploy checklist item \(i) with extra words to dilute the match")
        }
        clipboard.append(ClipboardItem(text: "deploy"))
        let results = service.search("deploy", notes: [], clipboard: clipboard, snippets: [])
        let clipResults = results.filter { $0.kind == .clipboard }
        XCTAssertEqual(clipResults.count, 5, "clipboard kind cap is 5")
        XCTAssertEqual(clipResults.first?.title, "deploy",
                       "the exact match must survive the cap")
        // Full-text clipboard matching beyond the preview.
        let longText = String(repeating: "padding ", count: 40) + "needleword"
        let longItem = ClipboardItem(text: longText)
        XCTAssertFalse(longItem.preview.contains("needleword"))
        let deep = service.search("needleword", notes: [], clipboard: [longItem], snippets: [])
        XCTAssertTrue(deep.contains { $0.kind == .clipboard },
                      "clipboard search must match full text, not only the preview")
        // Snippet body + tags.
        let snippet = Snippet(title: "Greeting", body: "hello there", tags: ["salutation"])
        let byTag = service.search("salutation", notes: [], clipboard: [], snippets: [snippet])
        XCTAssertTrue(byTag.contains { $0.kind == .snippet },
                      "snippet search must match tags")
        // Tasks / workspaces / recipes / settings kinds.
        let task = TaskItem(id: UUID(), title: "Book flights", notes: nil, dueAt: nil,
                            isCompleted: false, completedAt: nil, createdAt: Date(),
                            recurrence: .none, sourceNoteID: nil)
        let workspace = Workspace(name: "Flights research")
        let recipe = AutomationRecipe(name: "Morning flights", triggers: [.manual],
                                      actions: [.notify(title: "Hi", body: "")])
        let kinds = service.search("flights", notes: [], clipboard: [], snippets: [],
                                   tasks: [task], workspaces: [workspace], recipes: [recipe])
        XCTAssertTrue(kinds.contains { $0.kind == .task }, "tasks must be searchable")
        XCTAssertTrue(kinds.contains { $0.kind == .workspace }, "workspaces must be searchable")
        XCTAssertTrue(kinds.contains { $0.kind == .recipe }, "recipes must be searchable")
        let settings = service.search("privacy", notes: [], clipboard: [], snippets: [])
        XCTAssertTrue(settings.contains { $0.kind == .setting },
                      "settings sections must be searchable")
    }

    // Perform reports failure honestly —
    // whitespace copy leaves the pasteboard untouched (
    // guard), a missing file/app returns false, and the
    // new-note command selects the note it created.
    func testSearchPerformHonesty() throws {
        let state = AppState()
        defer { state.timer.stop() }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString("keep me", forType: .string)
        let whitespace = SearchService.Result(
            id: "snip-x", title: "Blank", subtitle: "Snippet",
            kind: .snippet, action: .copyText("   \n  "))
        XCTAssertFalse(state.search.perform(whitespace, appState: state),
                       "whitespace-only copy must fail, not clear the pasteboard")
        XCTAssertEqual(pb.string(forType: .string), "keep me")
        let missingFile = SearchService.Result(
            id: "file-x", title: "gone.txt", subtitle: nil,
            kind: .file, action: .openFile(path: "/nonexistent/gone.txt"))
        XCTAssertFalse(state.search.perform(missingFile, appState: state),
                       "opening a missing file must report failure")
        let missingApp = SearchService.Result(
            id: "app-x", title: "Ghost", subtitle: "Application",
            kind: .app, action: .launchApp(bundleID: "com.example.doesnotexist"))
        XCTAssertFalse(state.search.perform(missingApp, appState: state),
                       "launching a missing app must report failure")
        let newNote = SearchService.Result(
            id: "cmd-new-note", title: "New note", subtitle: "Command",
            kind: .command, action: .runCommand("new-note"))
        XCTAssertTrue(state.search.perform(newNote, appState: state))
        XCTAssertNotNil(state.pendingNoteID,
                        "new-note command must select the created note")
        XCTAssertTrue(state.notes.notes.contains { $0.id == state.pendingNoteID })
    }

    // Plain-text copy, the nothing-pasteable
    // guard, and paste-previous feedback. Paste itself needs
    // accessibility + a frontmost app (Mac check); the copy
    // paths and the denial feedback are pinned here.
    func testClipboardPlainTextAndPasteFeedback() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = ClipboardService(storage: storage)
        let pb = NSPasteboard.general
        // Plain-text copy puts only the string form.
        let rich = ClipboardItem(text: "plain words")
        XCTAssertTrue(service.copyPlainText(rich))
        XCTAssertEqual(pb.string(forType: .string), "plain words")
        // No text → false, pasteboard untouched.
        let imageOnly = ClipboardItem(text: nil, kind: .image, imageData: Data([0x89, 0x50, 0x4E, 0x47]))
        XCTAssertFalse(service.copyPlainText(imageOnly))
        XCTAssertEqual(pb.string(forType: .string), "plain words",
                       "a failed plain-text copy must not clear the pasteboard")
        // Nothing pasteable → copy is a no-op, paste fails.
        let empty = ClipboardItem(text: nil, kind: .unknown)
        service.copy(empty)
        XCTAssertEqual(pb.string(forType: .string), "plain words",
                       "copying an empty item must not clear the pasteboard")
        XCTAssertFalse(service.paste(empty))
        // Paste-previous on empty history explains itself.
        var feedback: [String] = []
        service.pasteFeedbackHandler = { feedback.append($0) }
        service.pastePrevious()
        XCTAssertEqual(feedback.count, 1)
        XCTAssertTrue(feedback.first?.contains("empty") == true,
                      "empty-history paste-previous must say so, not silently no-op")
    }

    // Launch must never re-register over a
    // System Settings opt-out. The old init called
    // applyLaunchAtLogin unconditionally, so disabling
    // NotchDesk in Login Items lasted until the next launch.
    func testLaunchAtLoginSyncRule() {
        typealias Action = AppState.LaunchAtLoginSyncAction
        // First run: register per the default.
        XCTAssertEqual(AppState.launchAtLoginSyncAction(persisted: false, setting: true, status: .notRegistered),
                       Action.register)
        // Opted out in System Settings: adopt off, register nothing.
        XCTAssertEqual(AppState.launchAtLoginSyncAction(persisted: true, setting: true, status: .requiresApproval),
                       Action.setSetting(false))
        // Enabled in System Settings directly: toggle agrees.
        XCTAssertEqual(AppState.launchAtLoginSyncAction(persisted: true, setting: false, status: .enabled),
                       Action.setSetting(true))
        // Registration lost but intent saved on: restore it.
        XCTAssertEqual(AppState.launchAtLoginSyncAction(persisted: true, setting: true, status: .notRegistered),
                       Action.register)
        // Saved off, not registered: stays off.
        XCTAssertEqual(AppState.launchAtLoginSyncAction(persisted: true, setting: false, status: .notRegistered),
                       Action.setSetting(false))
        // Dev build SMAppService cannot see: leave alone.
        XCTAssertEqual(AppState.launchAtLoginSyncAction(persisted: true, setting: true, status: .notFound),
                       Action.none)
    }

    // Network rates — delta math, 32-bit
    // wrap, interfaces appearing/disappearing.
    func testNetworkRatesDeltaWrapAndChurn() {
        // 2 MB down, 500 KB up over 2 s on one interface.
        let rates = SystemMetricsService.networkRates(
            previous: ["en0": (received: 1_000_000, sent: 500_000)],
            current: ["en0": (received: 3_000_000, sent: 1_000_000)],
            elapsed: 2)
        XCTAssertEqual(rates?.down, 1000) // KB/s
        XCTAssertEqual(rates?.up, 250)

        // Counter wrapped past 4 GB: 100 bytes after wrap from
        // 4_294_967_200 is 196 bytes of traffic, not negative.
        let wrapped = SystemMetricsService.networkRates(
            previous: ["en0": (received: 4_294_967_200, sent: 0)],
            current: ["en0": (received: 100, sent: 0)],
            elapsed: 1)
        XCTAssertEqual(wrapped?.down ?? -1, 0.196, accuracy: 0.001)

        // An interface that appears mid-interval invents nothing:
        // Only the matched interface counts.
        let churn = SystemMetricsService.networkRates(
            previous: ["en0": (received: 0, sent: 0)],
            current: ["en0": (received: 1000, sent: 0),
                      "en5": (received: 999_000_000, sent: 0)],
            elapsed: 1)
        XCTAssertEqual(churn?.down, 1)

        // No matched interface / no elapsed time: nil (n/a).
        XCTAssertNil(SystemMetricsService.networkRates(
            previous: ["en0": (received: 0, sent: 0)],
            current: ["en5": (received: 1000, sent: 0)], elapsed: 1))
        XCTAssertNil(SystemMetricsService.networkRates(
            previous: ["en0": (received: 0, sent: 0)],
            current: ["en0": (received: 1000, sent: 0)], elapsed: 0))
    }

    // Progress interpolation.
    func testInterpolatedPosition() {
        let sampled = Date(timeIntervalSince1970: 1000)
        // Playing: advances with elapsed time.
        XCTAssertEqual(MediaService.interpolatedPosition(
            position: 60, sampledAt: sampled, isPlaying: true,
            duration: 240, now: sampled.addingTimeInterval(30)), 90)
        // Paused: frozen at the sample.
        XCTAssertEqual(MediaService.interpolatedPosition(
            position: 60, sampledAt: sampled, isPlaying: false,
            duration: 240, now: sampled.addingTimeInterval(30)), 60)
        // Clamped at the duration, never past the end.
        XCTAssertEqual(MediaService.interpolatedPosition(
            position: 230, sampledAt: sampled, isPlaying: true,
            duration: 240, now: sampled.addingTimeInterval(30)), 240)
        // No sampled position: nil, panel shows no bar.
        XCTAssertNil(MediaService.interpolatedPosition(
            position: nil, sampledAt: sampled, isPlaying: true,
            duration: 240, now: sampled))
    }

    // Skipping posts a centre row; idle
    // skip posts nothing.
    func testSkipPostsCentreAlert() {
        let timer = TimerService()
        timer.resetForDataErasure() // Force idle regardless of host state
        var alerts: [(String, String)] = []
        timer.centreAlertHandler = { alerts.append(($0, $1)) }

        timer.skip() // Idle: no-op
        XCTAssertTrue(alerts.isEmpty, "skipping from idle must post nothing")

        timer.startWork()
        timer.skip() // Work -> break
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts.first?.0, "Focus skipped — take a break")

        timer.skip() // Break -> idle
        XCTAssertEqual(alerts.count, 2)
        XCTAssertEqual(alerts.last?.0, "Break skipped")
        XCTAssertEqual(timer.phase, .idle)
        timer.stop()
    }

    // Skipping a PAUSED stopwatch must not
    // post "Break skipped" — a stopwatch was never a break.
    // (Unpaused stopwatch skip was already silent; the paused
    // branch matched `prePausePhase!=.work`, which a paused
    // stopwatch satisfies.) A paused break must still post it,
    // so the fix narrows the branch instead of removing it.
    func testSkipPausedStopwatchPostsNoBreakSkipped() {
        let timer = TimerService()
        timer.resetForDataErasure() // Force idle regardless of host state
        var alerts: [(String, String)] = []
        timer.centreAlertHandler = { alerts.append(($0, $1)) }

        timer.startStopwatch()
        timer.pause()
        XCTAssertEqual(timer.phase, .paused)
        timer.skip() // Paused stopwatch -> idle
        XCTAssertEqual(timer.phase, .idle)
        XCTAssertTrue(alerts.isEmpty,
                      "skipping a paused stopwatch must post no centre row, not \"Break skipped\"")
        XCTAssertEqual(timer.completedSessionsToday, 0,
                       "a stopwatch is never a Pomodoro session")

        // The narrowed branch still fires for a real paused break.
        timer.startWork()
        timer.skip() // Work -> break
        XCTAssertEqual(alerts.count, 1)
        timer.pause()
        timer.skip() // Paused break -> idle
        XCTAssertEqual(alerts.count, 2)
        XCTAssertEqual(alerts.last?.0, "Break skipped")
        timer.stop()
    }



    // AppState forwards the
    // low-frequency services' objectWillChange, so a view
    // observing only AppState refreshes when e.g. Settings or
    // keep Awake changes. (Timer/metrics/media are
    // deliberately not forwarded — their readers observe them
    // directly.)
    func testAppStateForwardsServiceChanges() {
        let state = AppState()
        defer { state.timer.stop() }
        var publishes = 0
        let cancellable = state.objectWillChange.sink { _ in publishes += 1 }
        defer { cancellable.cancel() }

        state.settings.reduceMotion.toggle()
        XCTAssertGreaterThan(publishes, 0,
                             "a Settings change must republish through AppState")
        let afterSettings = publishes
        state.clipboard.setPaused(!state.clipboard.isPaused)
        XCTAssertGreaterThan(publishes, afterSettings,
                             "a clipboard change must republish through AppState")
        state.settings.reduceMotion.toggle() // restore
    }

    // A pending note ID expires and does not
    // survive a panel collapse.
    func testPendingNoteIDExpiresAndClearsOnCollapse() {
        let state = AppState()
        defer { state.timer.stop() }
        let id = UUID()
        state.pendingNoteID = id
        XCTAssertEqual(state.consumePendingNoteID(), id,
                       "a fresh pending ID is consumed")
        XCTAssertNil(state.pendingNoteID, "consuming clears the pending ID")

        state.pendingNoteID = id
        XCTAssertNil(state.consumePendingNoteID(
                        now: Date().addingTimeInterval(AppState.pendingNoteMaxAge + 1)),
                     "an expired pending ID must not reselect")
        XCTAssertNil(state.pendingNoteID, "an expired ID is cleared, not left pending")

        state.pendingNoteID = id
        state.collapsePanel()
        XCTAssertNil(state.pendingNoteID,
                     "collapsing the panel clears the pending ID")
    }

    // The clipboard pending ID behaves exactly like the
    // note one — fresh IDs consume, expired IDs do not
    // rescroll, and a collapse clears it.
    func testPendingClipboardItemIDExpiresAndClearsOnCollapse() {
        let state = AppState()
        defer { state.timer.stop() }
        let id = UUID()
        state.pendingClipboardItemID = id
        XCTAssertEqual(state.consumePendingClipboardItemID(), id,
                       "a fresh pending clipboard ID is consumed")
        XCTAssertNil(state.pendingClipboardItemID, "consuming clears the pending ID")

        state.pendingClipboardItemID = id
        XCTAssertNil(state.consumePendingClipboardItemID(
                        now: Date().addingTimeInterval(AppState.pendingNoteMaxAge + 1)),
                     "an expired pending clipboard ID must not scroll")
        XCTAssertNil(state.pendingClipboardItemID, "an expired ID is cleared, not left pending")

        state.pendingClipboardItemID = id
        state.collapsePanel()
        XCTAssertNil(state.pendingClipboardItemID,
                     "collapsing the panel clears the pending clipboard ID")
    }

    // Motion tokens honour Reduce Motion at
    // the definition site.
    func testMotionTokensHonourReduceMotion() {
        let previous = DesignTokens.userReduceMotion
        defer { DesignTokens.userReduceMotion = previous }
        DesignTokens.userReduceMotion = true
        XCTAssertEqual(DesignTokens.panelSpring, .linear(duration: 0.01),
                       "panelSpring must collapse under Reduce Motion")
        XCTAssertEqual(DesignTokens.hoverSpring, .linear(duration: 0.01),
                       "hoverSpring must collapse under Reduce Motion")
    }

    // Restore uses the config passed to
    // init (Settings durations), and a work phase that expired
    // while closed is recorded in Sessions today — once.
    func testTimerRestoreUsesInitConfigAndRecordsExpiredSession() throws {
        let suite = "com.notchdesk.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // Work phase ended 10 s ago; no sessions recorded yet.
        let snapshot = FocusTimer.Snapshot(
            phase: .work, phaseEndsAt: Date().addingTimeInterval(-10),
            remainingWhenPaused: nil, prePausePhase: nil,
            completedWorkSessions: 0, startedAt: nil)
        defaults.set(try JSONEncoder().encode(snapshot),
                     forKey: "notchdesk.timer.snapshot")
        // Short break is 5 s: with the init config the break
        // (started 10 s ago) has also ended → idle. With the
        // old default durations (5 min break) it would still
        // be in the break — that was.
        let config = FocusTimer.Config(workSeconds: 600, shortBreakSeconds: 5,
                                       longBreakSeconds: 60, sessionsBeforeLongBreak: 4)
        let timer = TimerService(config: config, defaults: defaults)
        defer { timer.stop() }
        XCTAssertEqual(timer.phase, .idle,
                       "restore must advance with the init config, not defaults")
        XCTAssertEqual(timer.completedSessionsToday, 1,
                       "a session that expired while closed counts today")

        // Relaunch must not record it again: restore persisted
        // the advanced state.
        let relaunched = TimerService(config: config, defaults: defaults)
        defer { relaunched.stop() }
        XCTAssertEqual(relaunched.completedSessionsToday, 1,
                       "restore must not double-count on relaunch")
    }

    // Skipping a running work session
    // records it; skipping the break does not add another;
    // stopping a paused session does not count as completed.
    func testTimerSkipRecordsSessionToday() {
        let suite = "com.notchdesk.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // No notification-permission request from a unit test.
        defaults.set(true, forKey: "notchdesk.timer.notificationRequested")
        let timer = TimerService(defaults: defaults)
        defer { timer.stop() }
        XCTAssertEqual(timer.completedSessionsToday, 0)
        timer.startWork()
        timer.skip() // Work → break
        XCTAssertEqual(timer.completedSessionsToday, 1,
                       "skipping work must record the session")
        timer.skip() // Break → idle
        XCTAssertEqual(timer.completedSessionsToday, 1,
                       "skipping a break must not add a session")
        timer.startWork()
        timer.pause()
        timer.skip() // Paused work → idle (Stop)
        XCTAssertEqual(timer.completedSessionsToday, 1,
                       "stopping a paused session is not a completed session")
    }

    // A skipped work session now writes a row to the
    // focus_sessions table (dead schema until now) and shows
    // in the panel's history list; a stopwatch run writes
    // nothing — it is not a Pomodoro session.
    func testTimerSessionHistoryIsRecorded() throws {
        let suite = "com.notchdesk.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "notchdesk.timer.notificationRequested")
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let timer = TimerService(defaults: defaults, storage: storage)
        defer { timer.stop() }
        timer.startWork()
        timer.skip() // Work → break: session completes
        XCTAssertEqual(timer.sessionsToday.count, 1,
                       "a completed work session must appear in history")
        let rows = try storage.query(
            "SELECT kind, completed FROM focus_sessions WHERE completed = 1;")
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?["kind"]?.asText, "work")
        XCTAssertEqual(timer.sessionsToday.first?.minutes, 1,
                       "a sub-minute session shows as 1 min, never 0")

        timer.startStopwatch()
        timer.stopStopwatch()
        XCTAssertEqual(timer.sessionsToday.count, 1,
                       "the stopwatch must not add a session")
        XCTAssertEqual(try storage.query("SELECT id FROM focus_sessions;").count, 1)
    }

    // A work phase that expired while the
    // app was closed must be counted AND appear in history,
    // with its true start and end — the old restore counted it
    // against the snapshot's phaseEndsAt and wrote no row, so
    // the panel's count and its history list disagreed.
    func testRestoreExpiredWorkSessionRecordsCountAndHistory() throws {
        let suite = "com.notchdesk.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "notchdesk.timer.notificationRequested")
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let endedAt = Date().addingTimeInterval(-10)
        let startedAt = endedAt.addingTimeInterval(-1500)
        let snapshot = FocusTimer.Snapshot(
            phase: .work, phaseEndsAt: endedAt,
            remainingWhenPaused: nil, prePausePhase: nil,
            completedWorkSessions: 0, startedAt: startedAt)
        defaults.set(try JSONEncoder().encode(snapshot),
                     forKey: "notchdesk.timer.snapshot")
        let config = FocusTimer.Config(workSeconds: 1500, shortBreakSeconds: 300,
                                       longBreakSeconds: 900, sessionsBeforeLongBreak: 4)
        let timer = TimerService(config: config, defaults: defaults, storage: storage)
        defer { timer.stop() }
        XCTAssertEqual(timer.completedSessionsToday, 1,
                       "a session that expired while closed counts today")
        XCTAssertEqual(timer.sessionsToday.count, 1,
                       "the same session must appear in history, or count and history disagree")
        let rows = try storage.query(
            "SELECT started_at, ended_at FROM focus_sessions WHERE completed = 1;")
        XCTAssertEqual(rows.count, 1, "the restored session must have a history row")
        XCTAssertEqual(rows.first?["started_at"]?.asTimeInterval ?? 0,
                       startedAt.timeIntervalSince1970, accuracy: 1.0)
        XCTAssertEqual(rows.first?["ended_at"]?.asTimeInterval ?? 0,
                       endedAt.timeIntervalSince1970, accuracy: 1.0)

        // Relaunch must not record it again.
        let relaunched = TimerService(config: config, defaults: defaults, storage: storage)
        defer { relaunched.stop() }
        XCTAssertEqual(relaunched.completedSessionsToday, 1,
                       "restore must not double-count on relaunch")
        XCTAssertEqual(relaunched.sessionsToday.count, 1)
        XCTAssertEqual(try storage.query("SELECT id FROM focus_sessions;").count, 1,
                       "restore must not double-write the row on relaunch")
    }

    // Today's history is sessions that
    // ENDED today. A session that started before midnight and
    // ended after it belongs to today's history — the old
    // started_at filter dropped exactly that row while the
    // count still included it.
    func testSessionsTodayIncludesSessionEndingToday() throws {
        let suite = "com.notchdesk.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "notchdesk.timer.notificationRequested")
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let dayStart = Calendar.current.startOfDay(for: Date())
        let straddlingStart = dayStart.addingTimeInterval(-600)
        let straddlingEnd = dayStart.addingTimeInterval(600)
        let yesterdayStart = dayStart.addingTimeInterval(-3600)
        let yesterdayEnd = dayStart.addingTimeInterval(-600)
        try storage.execute(
            "INSERT INTO focus_sessions (id, started_at, ended_at, kind, completed) VALUES (?, ?, ?, 'work', 1);",
            params: [.text(UUID().uuidString), .real(straddlingStart.timeIntervalSince1970),
                     .real(straddlingEnd.timeIntervalSince1970)])
        try storage.execute(
            "INSERT INTO focus_sessions (id, started_at, ended_at, kind, completed) VALUES (?, ?, ?, 'work', 1);",
            params: [.text(UUID().uuidString), .real(yesterdayStart.timeIntervalSince1970),
                     .real(yesterdayEnd.timeIntervalSince1970)])
        let timer = TimerService(defaults: defaults, storage: storage)
        defer { timer.stop() }
        timer.loadSessionsToday(now: dayStart.addingTimeInterval(3600))
        XCTAssertEqual(timer.sessionsToday.count, 1,
                       "a session that ended today belongs to today's history even when it started yesterday")
        XCTAssertEqual(timer.sessionsToday.first?.startedAt.timeIntervalSince1970 ?? 0,
                       straddlingStart.timeIntervalSince1970, accuracy: 0.001)
    }

    // Without storage the timer works fully and keeps no
    // history — the storage parameter is optional by design.
    func testTimerWorksWithoutStorage() {
        let suite = "com.notchdesk.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "notchdesk.timer.notificationRequested")
        let timer = TimerService(defaults: defaults)
        defer { timer.stop() }
        timer.startWork()
        XCTAssertEqual(timer.phase, .work)
        timer.skip()
        XCTAssertEqual(timer.completedSessionsToday, 1)
        XCTAssertTrue(timer.sessionsToday.isEmpty,
                      "no storage, no history rows — and no crash")
    }

    // The day is re-checked (the ticker calls
    // refreshSessionsDay every second), so the count resets
    // after midnight without any user action.
    func testTimerSessionsResetAfterMidnight() {
        let suite = "com.notchdesk.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let timer = TimerService(defaults: defaults)
        defer { timer.stop() }
        let yesterday = Calendar.current.date(
            byAdding: .day, value: -1, to: Calendar.current.startOfDay(for: Date()))!
        defaults.set(yesterday, forKey: "notchdesk.timer.sessionsDay")
        defaults.set(3, forKey: "notchdesk.timer.sessionsCount")
        timer.refreshSessionsDay()
        XCTAssertEqual(timer.completedSessionsToday, 0,
                       "yesterday's count must not show today")
        // Same-day stored count is honoured.
        defaults.set(Calendar.current.startOfDay(for: Date()),
                     forKey: "notchdesk.timer.sessionsDay")
        defaults.set(2, forKey: "notchdesk.timer.sessionsCount")
        timer.refreshSessionsDay()
        XCTAssertEqual(timer.completedSessionsToday, 2)
    }

    // Calendar events in universal search.
    func testSearchFindsCalendarEvents() {
        let service = SearchService(storage: Storage())
        service.includeFiles = false
        service.includeClipboard = false
        let event = CalendarEvent(
            id: "evt-1", eventIdentifier: "evt", title: "Design review",
            startDate: Date().addingTimeInterval(3600),
            endDate: Date().addingTimeInterval(7200),
            isAllDay: false, timeZone: .current,
            calendarTitle: "Work", calendarIdentifier: "cal-1",
            location: "Studio B")
        let byTitle = service.search("design", notes: [], clipboard: [],
                                     snippets: [], events: [event])
        XCTAssertTrue(byTitle.contains { $0.kind == .calendarEvent },
                      "an event must be findable by title")
        let byLocation = service.search("studio", notes: [], clipboard: [],
                                        snippets: [], events: [event])
        XCTAssertTrue(byLocation.contains { $0.kind == .calendarEvent },
                      "an event must be findable by location")
    }

    // / (export): "Export all my data" must carry EVERY
    // section, not just notes/tasks/clipboard/snippets + 5 settings
    // (the old export). Seeds one item in every section — including
    // both trashes — builds the export the way the button does, and
    // round-trips it through JSON. Fails on the old code: no
    // dataExport type existed and the button dropped most sections.
    func testDataExportCoversEverySection() throws {
        let state = AppState()
        defer { state.timer.stop() }
        XCTAssertNil(state.appStateStorageError)
        _ = state.notes.create(body: "export note #tag")
        let trashedNote = state.notes.create(body: "export trashed note")
        state.notes.trash(trashedNote)
        _ = state.tasks.create(title: "export task")
        let trashedTask = state.tasks.create(title: "export trashed task")
        state.tasks.trash(trashedTask)
        // A completed focus session, so focusSessions is seeded.
        try state.storage.execute(
            "INSERT INTO focus_sessions (id, started_at, ended_at, kind, completed) VALUES (?, ?, ?, ?, ?);",
            params: [.text(UUID().uuidString), .real(now - 1500), .real(now), .text("work"), .integer(1)])
        _ = state.snippets.create(title: "export snippet", body: "snippet body")
        let now = Date().timeIntervalSince1970
        try state.storage.execute(
            "INSERT INTO clipboard (id, text, kind, created_at, pinned, source_app, file_urls) VALUES (?, ?, ?, ?, ?, ?, ?);",
            params: [.text(UUID().uuidString), .text("export clipboard"), .text("text"),
                     .real(now), .integer(0), .null, .text("[]")])
        try state.storage.execute(
            "INSERT INTO clipboard (id, text, kind, created_at, pinned, source_app, file_urls, trashed_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?);",
            params: [.text(UUID().uuidString), .text("export trashed clipboard"), .text("text"),
                     .real(now), .integer(0), .null, .text("[]"), .real(now)])
        state.clipboard.reload()
        let shelfFile = dir.appendingPathComponent("export-shelf.txt")
        try "shelf me".write(to: shelfFile, atomically: true, encoding: .utf8)
        XCTAssertTrue(state.shelf.add(url: shelfFile, maxBytes: 10_000_000, expiryDays: 7))
        let recipeResult = state.automation.create(
            name: "export recipe", triggers: [.manual],
            actions: [.notify(title: "Export", body: "test")])
        guard case .success(let recipe) = recipeResult else {
            XCTFail("automation create failed: \(recipeResult)"); return
        }
        // A finished run row, so automationRuns is seeded too.
        try state.storage.execute(
            "INSERT INTO automation_runs (id, recipe_id, started_at, finished_at, status, detail, source) VALUES (?, ?, ?, ?, ?, ?, ?);",
            params: [.text(UUID().uuidString), .text(recipe.id.uuidString),
                     .real(now), .real(now), .text("succeeded"), .null, .text("manual")])
        state.automation.reload()
        state.notifications.post(kind: .timer, title: "Export notification")
        state.settings.devPinnedProjects = ["/tmp/export-project"]

        let export = DataExport.build(appState: state)
        // FormatVersion bumped 1 → 2 when the focus-sessions
        // and trashed-tasks sections were added (the struct's own
        // documented rule: bump when a section is added).
        XCTAssertEqual(export.formatVersion, 2)
        XCTAssertTrue(export.notes.contains { $0.body.contains("export note") })
        XCTAssertTrue(export.trashedNotes.contains { $0.body.contains("export trashed note") },
                      "trashed notes must be in the export, marked as trash")
        XCTAssertTrue(export.tasks.contains { $0.title == "export task" })
        XCTAssertTrue(export.trashedTasks.contains { $0.title == "export trashed task" },
                      "trashed tasks must be in the export, marked as trash")
        XCTAssertEqual(export.focusSessions.count, 1,
                       "completed focus sessions must be in the export")
        XCTAssertEqual(export.focusSessions.first?.endedAt.timeIntervalSince1970, now, accuracy: 0.01)
        XCTAssertTrue(export.clipboard.contains { $0.text == "export clipboard" })
        XCTAssertTrue(export.trashedClipboard.contains { $0.text == "export trashed clipboard" },
                      "trashed clipboard items must be in the export, marked as trash")
        XCTAssertTrue(export.snippets.contains { $0.title == "export snippet" })
        XCTAssertFalse(export.workspaces.isEmpty, "workspaces must be in the export")
        XCTAssertTrue(export.automationRecipes.contains { $0.name == "export recipe" })
        XCTAssertEqual(export.automationRuns.count, 1, "automation run history must be in the export")
        XCTAssertTrue(export.shelfFiles.contains { $0.name == "export-shelf.txt" },
                      "shelf references must be in the export")
        XCTAssertTrue(export.notifications.contains { $0.title == "Export notification" })
        XCTAssertEqual(export.pinnedDevProjects, ["/tmp/export-project"])
        XCTAssertEqual(export.hotkeys["notch"], "option:space")
        XCTAssertGreaterThan(export.settings.count, 20,
                             "the full settings set must be in the export, not five keys")
        XCTAssertNotNil(export.settings["theme"])
        XCTAssertNotNil(export.settings["shelfMaxBytes"])
        // The encode the button does must succeed and round-trip.
        let data = try export.encode()
        let decoded = try JSONDecoder().decode(DataExport.self, from: data)
        XCTAssertEqual(decoded.notes.count, export.notes.count)
        XCTAssertEqual(decoded.trashedClipboard.count, export.trashedClipboard.count)
        XCTAssertEqual(decoded.settings.count, export.settings.count)
    }

    // Trashed notes are loadable, restorable,
    // and pruned after 30 days — the old code set trashed_at with
    // no loader, so a deleted note was invisible and unrecoverable
    // forever. The 30-day prune is the only hard delete.
    func testNotesTrashRestoreAndPrune() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = NotesService(storage: storage)
        let keep = service.create(body: "keep me")
        let trashed = service.create(body: "delete me")
        service.trash(trashed)
        XCTAssertFalse(service.notes.contains { $0.id == trashed.id })
        XCTAssertTrue(service.trashedNotes.contains { $0.id == trashed.id },
                      "trashed note must be loadable for the Trash section")
        XCTAssertNotNil(service.trashedNotes.first { $0.id == trashed.id }?.trashedAt)
        // Restore brings it back to the list.
        let toRestore = try XCTUnwrap(service.trashedNotes.first { $0.id == trashed.id })
        service.restore(toRestore)
        XCTAssertTrue(service.notes.contains { $0.id == trashed.id },
                      "restore must return the note to the list")
        XCTAssertTrue(service.trashedNotes.isEmpty)
        // A note trashed 31 days ago is pruned; a fresh trash is not.
        let now = Date().timeIntervalSince1970
        try storage.execute(
            "INSERT INTO notes (id, body, created_at, updated_at, pinned, tags, trashed_at) VALUES (?, ?, ?, ?, ?, ?, ?);",
            params: [.text(UUID().uuidString), .text("ancient trash"), .real(now),
                     .real(now), .integer(0), .text("[]"), .real(now - 31 * 86_400)])
        let fresh = service.create(body: "fresh trash")
        service.trash(fresh)
        XCTAssertEqual(service.trashedNotes.count, 1, "trash() must reload the trash list")
        service.pruneTrash()
        service.loadTrashed()
        XCTAssertEqual(service.trashedNotes.map(\.body), ["fresh trash"],
                       "only trash older than 30 days is hard-deleted")
        XCTAssertTrue(service.notes.contains { $0.id == keep.id })
    }

    // Deleting a task moves it to a 30-day
    // restorable trash instead of hard-deleting it on one tap.
    // This fails on the pre-fix code: delete ran a hard DELETE
    // and there was no trashed_at column, no trash list, and no
    // restore path at all.
    func testTasksTrashRestoreAndPrune() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = TasksService(storage: storage)
        service.schedulesSystemReminders = false
        let keep = service.create(title: "keep me")
        let trashed = service.create(title: "delete me")
        service.trash(trashed)
        XCTAssertFalse(service.tasks.contains { $0.id == trashed.id })
        XCTAssertTrue(service.trashedTasks.contains { $0.id == trashed.id },
                      "trashed task must be loadable for the Trash section")
        XCTAssertNotNil(service.trashedTasks.first { $0.id == trashed.id }?.trashedAt)
        // The row is still on disk, only marked trashed.
        let rows = try storage.query("SELECT trashed_at FROM tasks WHERE id = ?;",
                                     params: [.text(trashed.id.uuidString)])
        XCTAssertNotNil(try XCTUnwrap(rows.first)["trashed_at"]?.asTimeInterval)
        // Restore brings it back to the list.
        let toRestore = try XCTUnwrap(service.trashedTasks.first { $0.id == trashed.id })
        service.restore(toRestore)
        XCTAssertTrue(service.tasks.contains { $0.id == trashed.id },
                      "restore must return the task to the list")
        XCTAssertTrue(service.trashedTasks.isEmpty)
        XCTAssertNil(service.tasks.first { $0.id == trashed.id }?.trashedAt)
        // A task trashed 31 days ago is pruned; a fresh trash is not.
        let now = Date().timeIntervalSince1970
        try storage.execute(
            "INSERT INTO tasks (id, title, notes, due_at, is_completed, completed_at, created_at, recurrence, source_note_id, trashed_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
            params: [.text(UUID().uuidString), .text("ancient trash"), .null, .null, .integer(0), .null,
                     .real(now), .text("none"), .null, .real(now - 31 * 86_400)])
        let fresh = service.create(title: "fresh trash")
        service.trash(fresh)
        XCTAssertEqual(service.trashedTasks.count, 1, "trash() must reload the trash list")
        service.pruneTrash()
        service.loadTrashed()
        XCTAssertEqual(service.trashedTasks.map(\.title), ["fresh trash"],
                       "only trash older than 30 days is hard-deleted")
        XCTAssertTrue(service.tasks.contains { $0.id == keep.id })
        // Permanent delete from trash removes the row for good.
        service.delete(fresh)
        service.loadTrashed()
        XCTAssertTrue(service.trashedTasks.isEmpty)
        let gone = try storage.query("SELECT id FROM tasks WHERE id = ?;",
                                     params: [.text(fresh.id.uuidString)])
        XCTAssertTrue(gone.isEmpty, "delete() from trash must remove the row")
    }

    // Markdown/plain-text export and import
    // round-trip. The old exportMarkdown had zero call sites and
    // import did not exist, so notes could not leave or enter
    // the app as text at all.
    func testNotesExportImportRoundTrip() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let service = NotesService(storage: storage)
        _ = service.create(body: "# Shopping\n- milk #groceries")
        _ = service.create(body: "Call the bank tomorrow")
        let markdown = service.exportMarkdown()
        XCTAssertTrue(markdown.contains("# Shopping"))
        XCTAssertTrue(markdown.contains("Call the bank tomorrow"))
        let plain = service.exportPlainText()
        XCTAssertFalse(plain.contains("# Shopping"),
                       "plain-text export must not carry Markdown heading markers")
        XCTAssertTrue(plain.contains("Shopping"))
        // Import into a fresh notebook: both notes come back.
        // (testDirectory is a static override — point it at a
        // second directory so the import target is a different
        // database file; the first service is not used after.)
        let dir2 = dir.appendingPathComponent("import-target")
        try FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)
        Storage.testDirectory = dir2
        defer { Storage.testDirectory = dir }
        let storage2 = Storage()
        try storage2.open()
        try storage2.migrate()
        let imported = NotesService(storage: storage2)
        XCTAssertEqual(imported.importNotes(from: markdown), 2)
        XCTAssertEqual(imported.notes.count, 2)
        XCTAssertTrue(imported.notes.contains { $0.body.contains("milk") })
        XCTAssertTrue(imported.notes.contains { $0.tags.contains("groceries") },
                      "tags re-derive from the imported body")
        // A file without separators is one note; an empty file is
        // zero notes (the panel says so, never pretends).
        XCTAssertEqual(imported.importNotes(from: "just one note"), 1)
        XCTAssertEqual(imported.importNotes(from: "  \n\n  "), 0)
        XCTAssertEqual(imported.notes.count, 3)
    }

    // Note → task parses due-date words from
    // the task's own text. parseDueDate had no production call
    // site, so "call the bank tomorrow" made an undated task.
    func testCreateFromNoteParsesDueDate() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let suite = UserDefaults(suiteName: "notchdesk-test-\(UUID().uuidString)")!
        let tasks = TasksService(storage: storage, defaults: suite)
        tasks.schedulesSystemReminders = false
        let note = Note(body: "Errands\n- [ ] Call the bank tomorrow\n- Buy milk")
        let task = tasks.createFromNote(note, selectedLine: "- [ ] Call the bank tomorrow")
        XCTAssertEqual(task.title, "Call the bank tomorrow")
        let due = try XCTUnwrap(task.dueAt, "due-date words in the line must set the due date")
        XCTAssertTrue(Calendar.current.isDateInTomorrow(due))
        XCTAssertEqual(Calendar.current.component(.hour, from: due), 9)
        // No due words → no due date (never invent one).
        let plain = tasks.createFromNote(Note(body: "Buy milk"))
        XCTAssertNil(plain.dueAt)
    }

    // Recurrence preserves the time of
    // day, steps past now when long overdue, and works with no
    // due date at all (bases on today 09:00). The old code
    // returned nil without a due date and moved a 15:00 daily
    // task to midnight via max(due, startOfDay).
    func testNextOccurrencePreservesTimeAndCatchesUp() {
        let calendar = Calendar.current
        let now = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        let yesterday15 = calendar.date(byAdding: .day, value: -1,
                                        to: calendar.date(bySettingHour: 15, minute: 0, second: 0, of: now)!)!
        let next = TasksService.nextOccurrence(dueAt: yesterday15, recurrence: .daily, now: now)
        XCTAssertNotNil(next)
        XCTAssertEqual(calendar.component(.hour, from: next!), 15,
                       "the due time of day must survive recurrence")
        XCTAssertTrue(calendar.isDateInToday(next!), "yesterday 15:00 daily → today 15:00")
        // Long overdue: steps forward until future, never past-dated.
        let ancient = calendar.date(byAdding: .day, value: -40, to: yesterday15)!
        let caughtUp = TasksService.nextOccurrence(dueAt: ancient, recurrence: .weekly, now: now)
        XCTAssertNotNil(caughtUp)
        XCTAssertGreaterThan(caughtUp!, now)
        XCTAssertEqual(calendar.component(.hour, from: caughtUp!), 15)
        // No due date: bases on today 09:00, so daily → tomorrow 09:00.
        let noDue = TasksService.nextOccurrence(dueAt: nil, recurrence: .daily, now: now)
        XCTAssertNotNil(noDue, "a recurring task with no due date must still recur")
        XCTAssertTrue(calendar.isDateInTomorrow(noDue!))
        XCTAssertEqual(calendar.component(.hour, from: noDue!), 9)
        XCTAssertNil(TasksService.nextOccurrence(dueAt: yesterday15, recurrence: .none, now: now))
    }

    // A due task posts one centre row, once
    // per due date. Changing the due date re-arms; deleting
    // prunes the mark. Kind.task had no producer before.
    func testCheckDueTasksPostsOncePerDueDate() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let suite = UserDefaults(suiteName: "notchdesk-test-\(UUID().uuidString)")!
        let tasks = TasksService(storage: storage, defaults: suite)
        tasks.schedulesSystemReminders = false
        var posted: [(String, String)] = []
        tasks.centreAlertHandler = { posted.append(($0, $1)) }
        let overdue = tasks.create(title: "Overdue thing",
                                   dueAt: Date().addingTimeInterval(-3600))
        _ = tasks.create(title: "Future thing",
                         dueAt: Date().addingTimeInterval(3600))
        tasks.checkDueTasks()
        XCTAssertEqual(posted.map(\.1), ["Overdue thing"],
                       "only the due task posts a centre row")
        tasks.checkDueTasks()
        XCTAssertEqual(posted.count, 1, "a due task posts once, not on every check")
        // Reschedule into the past again → re-armed, posts again.
        tasks.update(overdue, title: "Overdue thing",
                     dueAt: Date().addingTimeInterval(-60), recurrence: .none)
        tasks.checkDueTasks()
        XCTAssertEqual(posted.count, 2, "a due-date change re-arms the centre alert")
        // Completed tasks never post.
        let done = tasks.create(title: "Done thing",
                                dueAt: Date().addingTimeInterval(-3600))
        tasks.toggleComplete(done)
        tasks.checkDueTasks()
        XCTAssertEqual(posted.count, 2, "a completed task must not post")
        // Editor basics: blank title keeps the old one.
        tasks.update(overdue, title: "   ", dueAt: nil, recurrence: .weekly)
        let edited = try XCTUnwrap(tasks.tasks.first { $0.id == overdue.id })
        XCTAssertEqual(edited.title, "Overdue thing")
        XCTAssertNil(edited.dueAt)
        XCTAssertEqual(edited.recurrence, .weekly)
    }

    // / (click-outside): the panel collapses on a
    // plain click outside, never on a drag (file drag to the
    // Shelf starts outside), never with a sheet attached, and
    // never for clicks that land on the panel.
    func testOutsideClickCollapseRule() {
        let frame = NSRect(x: 100, y: 100, width: 400, height: 300)
        // Plain click outside → collapse.
        XCTAssertTrue(NotchPanel.shouldCollapseForOutsideClick(
            down: NSPoint(x: 10, y: 10), up: NSPoint(x: 11, y: 10),
            panelFrame: frame, hasAttachedSheet: false))
        // Click inside → no.
        XCTAssertFalse(NotchPanel.shouldCollapseForOutsideClick(
            down: NSPoint(x: 200, y: 200), up: NSPoint(x: 200, y: 200),
            panelFrame: frame, hasAttachedSheet: false))
        // Drag from outside ending outside (dragging in another
        // app) → no.
        XCTAssertFalse(NotchPanel.shouldCollapseForOutsideClick(
            down: NSPoint(x: 10, y: 10), up: NSPoint(x: 60, y: 10),
            panelFrame: frame, hasAttachedSheet: false))
        // Drag from outside ending on the panel (file drop) → no.
        XCTAssertFalse(NotchPanel.shouldCollapseForOutsideClick(
            down: NSPoint(x: 10, y: 10), up: NSPoint(x: 200, y: 200),
            panelFrame: frame, hasAttachedSheet: false))
        // Sheet attached (editor) → never collapse under it.
        XCTAssertFalse(NotchPanel.shouldCollapseForOutsideClick(
            down: NSPoint(x: 10, y: 10), up: NSPoint(x: 10, y: 10),
            panelFrame: frame, hasAttachedSheet: true))
    }

    // / (hotkey): a rebind that cannot register
    // keeps the old shortcut. The Carbon-failure path needs
    // another app owning the combination (Mac check); the
    // guard paths are pinned here — unmappable key returns
    // false and changes nothing, same shortcut is a no-op
    // success. The old rebind unregistered the old hotkey,
    // ignored failure, saved and returned true.
    func testRebindGuardsKeepOldShortcut() {
        let state = AppState()
        defer { state.timer.stop() }
        let manager = HotkeyManager(appState: state)
        let before = manager.shortcut(for: .toggleNotch)
        XCTAssertFalse(manager.rebind(action: .toggleNotch,
                                      to: HotkeyConflict.Shortcut(option: true, key: "§")),
                       "an unmappable key must fail the rebind")
        XCTAssertEqual(manager.shortcut(for: .toggleNotch), before,
                       "a failed rebind must keep the old shortcut saved")
        XCTAssertTrue(manager.rebind(action: .toggleNotch, to: before),
                      "rebinding to the current shortcut is a no-op success")
        XCTAssertEqual(manager.shortcut(for: .toggleNotch), before)
    }

    // The quick-note hotkey creates a note and selects
    // it — opening a bare Notes panel forced two more steps
    // before the user could type.
    func testQuickNoteHotkeyCreatesAndSelectsNote() {
        let state = AppState()
        defer { state.timer.stop() }
        let manager = HotkeyManager(appState: state)
        let before = state.notes.notes.count
        manager.perform(.quickNote)
        XCTAssertEqual(state.notes.notes.count, before + 1,
                       "the quick-note hotkey must create a note")
        XCTAssertEqual(state.activePanel, .notes)
        XCTAssertNotNil(state.pendingNoteID,
                        "the new note must be pending selection")
        XCTAssertTrue(state.notes.notes.contains { $0.id == state.pendingNoteID },
                      "the pending note must be the one just created")
    }

    // The AppState executor branches, called directly
    // (executeAutomationAction is internal for this). Each
    // branch must report honestly — a missing workspace, an
    // uninstalled app, a partial restore and a paused stopwatch
    // must never read as success.
    func testExecutorMissingWorkspaceFailsHonestly() {
        let state = AppState()
        defer { state.timer.stop() }
        let outcome = state.executeAutomationAction(.openWorkspace(workspaceID: UUID()))
        XCTAssertFalse(outcome.isSuccess)
        XCTAssertEqual(outcome.message, "Workspace no longer exists.")
    }

    func testExecutorPartialWorkspaceRestoreIsFailure() throws {
        let state = AppState()
        defer { state.timer.stop() }
        let created = try state.workspaces.create(
            name: "Exec Partial", appBundleIDs: ["com.example.does-not-exist"]).get()
        let outcome = state.executeAutomationAction(.openWorkspace(workspaceID: created.id))
        XCTAssertFalse(outcome.isSuccess, "a partly-opened workspace is a failure, not a success")
        XCTAssertTrue(outcome.message.contains("only partly opened"),
                      "the summary must name what did not open")
    }

    func testExecutorOpenAppNotInstalledFailsHonestly() {
        let state = AppState()
        defer { state.timer.stop() }
        let outcome = state.executeAutomationAction(.openApp(bundleID: "com.example.does-not-exist"))
        XCTAssertFalse(outcome.isSuccess)
        XCTAssertTrue(outcome.message.contains("is not installed"))
    }

    func testExecutorQuitAppNotRunningFailsHonestly() {
        let state = AppState()
        defer { state.timer.stop() }
        let outcome = state.executeAutomationAction(.quitApp(bundleID: "com.example.does-not-exist"))
        XCTAssertFalse(outcome.isSuccess)
        XCTAssertTrue(outcome.message.contains("is not running"))
    }

    func testExecutorNotifyWritesToCentre() {
        let state = AppState()
        defer { state.timer.stop() }
        let outcome = state.executeAutomationAction(
            .notify(title: "Executor hello", body: "from the test"))
        XCTAssertTrue(outcome.isSuccess)
        XCTAssertTrue(outcome.message.contains("Showed notification"))
        XCTAssertTrue(state.notifications.notifications.contains { $0.title == "Executor hello" },
                      "a notify action must land in the in-app centre")
    }

    func testExecutorCreateNoteAndTask() {
        let state = AppState()
        defer { state.timer.stop() }
        XCTAssertTrue(state.executeAutomationAction(.createNote(text: "Executor note")).isSuccess)
        XCTAssertTrue(state.notes.notes.contains { $0.body == "Executor note" })
        XCTAssertTrue(state.executeAutomationAction(.createTask(title: "Executor task")).isSuccess)
        XCTAssertTrue(state.tasks.tasks.contains { $0.title == "Executor task" })
    }

    func testExecutorStartFocusBranches() {
        let state = AppState()
        defer { state.timer.stop() }
        // Already running: nothing to start, still success.
        state.timer.startWork()
        XCTAssertTrue(state.executeAutomationAction(.startFocus).isSuccess)
        XCTAssertTrue(state.executeAutomationAction(.startFocus).message.contains("already running"))
        // Paused focus resumes.
        state.timer.pause()
        let resumed = state.executeAutomationAction(.startFocus)
        XCTAssertTrue(resumed.isSuccess)
        XCTAssertTrue(resumed.message.contains("Resumed the paused focus session"))
        XCTAssertEqual(state.timer.phase, .work)
        // A paused stopwatch is NOT focus: starting focus
        // ends the stopwatch and starts work instead of claiming
        // A resume.
        state.timer.startStopwatch()
        state.timer.pause()
        XCTAssertEqual(state.timer.pausedPhase, .stopwatch)
        let started = state.executeAutomationAction(.startFocus)
        XCTAssertTrue(started.isSuccess)
        XCTAssertTrue(started.message.contains("Started a focus session"))
        XCTAssertEqual(state.timer.phase, .work)
    }

    func testExecutorPauseResumeClipboardGoesThroughSettings() {
        let state = AppState()
        defer { state.timer.stop() }
        XCTAssertTrue(state.executeAutomationAction(.pauseClipboard).isSuccess)
        XCTAssertTrue(state.settings.clipboardCapturePaused,
                      "pause must go through Settings so a restart agrees")
        XCTAssertTrue(state.executeAutomationAction(.resumeClipboard).isSuccess)
        XCTAssertFalse(state.settings.clipboardCapturePaused)
    }

    // VolumeService reads real CoreAudio state. A set test
    // would move the machine's actual volume, so it stays a
    // manual Mac check (drag the slider, watch the system volume
    // change); this pins the read contract instead: the value is
    // always in range, and availability and the error agree —
    // unavailable must say why, available must not carry an error.
    func testVolumeServiceReportsItsStateHonestly() {
        let service = VolumeService()
        service.refresh()
        XCTAssertTrue((0...1).contains(service.volume),
                      "volume must always be a 0...1 scalar")
        if service.isAvailable {
            XCTAssertNil(service.lastError)
        } else {
            XCTAssertNotNil(service.lastError,
                            "an unavailable volume service must say why")
        }
    }

    // The expanded panel fits the display — full size
    // when the visible frame has room, compact when it does
    // not. The boundary is 16pt of breathing room on each side.
    func testPanelSizeChoosesCompactForSmallDisplays() {
        XCTAssertEqual(DesignTokens.panelSize(forVisibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 944)),
                       DesignTokens.panelSize)
        XCTAssertEqual(DesignTokens.panelSize(forVisibleFrame: NSRect(x: 0, y: 0, width: 576, height: 496)),
                       DesignTokens.panelSize,
                       "exactly full size + 16pt margin still fits")
        XCTAssertEqual(DesignTokens.panelSize(forVisibleFrame: NSRect(x: 0, y: 0, width: 575, height: 496)),
                       DesignTokens.panelSizeCompact,
                       "one point too narrow falls back to compact")
        XCTAssertEqual(DesignTokens.panelSize(forVisibleFrame: NSRect(x: 0, y: 0, width: 1280, height: 480)),
                       DesignTokens.panelSizeCompact,
                       "a short display gets the compact panel even when wide enough")
    }

    // / (snap): AX coordinates are top-left origin,
    // AppKit frames bottom-left. The old snap wrote AppKit Y as
    // AX Y — top/bottom halves swapped, everything offset by
    // the menu bar. Pin the conversion, incl. other screens.
    func testSnapTargetRectConversion() {
        // Primary screen 1512×982, visible frame under a 25pt menu bar.
        let visible = NSRect(x: 0, y: 0, width: 1512, height: 957)
        let left = WindowService.axTargetRect(snap: .leftHalf, visibleFrame: visible,
                                              primaryScreenHeight: 982)
        XCTAssertEqual(left, NSRect(x: 0, y: 25, width: 756, height: 957),
                       "left half sits under the menu bar in AX coordinates")
        let top = WindowService.axTargetRect(snap: .topHalf, visibleFrame: visible,
                                             primaryScreenHeight: 982)
        let bottom = WindowService.axTargetRect(snap: .bottomHalf, visibleFrame: visible,
                                                primaryScreenHeight: 982)
        XCTAssertEqual(top.origin.y, 25, "top half is at the TOP in AX coordinates")
        XCTAssertGreaterThan(bottom.origin.y, top.origin.y,
                             "bottom half is below top half (they used to swap)")
        XCTAssertEqual(bottom.maxY, 982, "bottom half reaches the screen bottom")
        let maximise = WindowService.axTargetRect(snap: .maximise, visibleFrame: visible,
                                                  primaryScreenHeight: 982)
        XCTAssertEqual(maximise, NSRect(x: 0, y: 25, width: 1512, height: 957))
        // Second screen to the right: X carries over, Y flips the same.
        let rightScreen = NSRect(x: 1512, y: 0, width: 1512, height: 957)
        let rightHalf = WindowService.axTargetRect(snap: .rightHalf, visibleFrame: rightScreen,
                                                   primaryScreenHeight: 982)
        XCTAssertEqual(rightHalf, NSRect(x: 1512 + 756, y: 25, width: 756, height: 957))
        // Screen above the primary: AX Y goes negative — correct.
        let aboveScreen = NSRect(x: 0, y: 982, width: 1512, height: 957)
        let aboveMax = WindowService.axTargetRect(snap: .maximise, visibleFrame: aboveScreen,
                                                  primaryScreenHeight: 982)
        XCTAssertEqual(aboveMax.origin.y, -957)
        // The inverse flip round-trips.
        XCTAssertEqual(WindowService.appKitRect(fromAX: left, primaryScreenHeight: 982),
                       NSRect(x: 0, y: 0, width: 756, height: 957))
    }

    // The exported settings dictionary covers every setting,
    // in stored form. A new setting added to SettingsStore without
    // an export entry fails the count here (see exportDictionary's
    // comment) — update both together.
    func testSettingsExportDictionaryCoversAllSettings() {
        let suite = UserDefaults(suiteName: "notchdesk-test-\(UUID().uuidString)")!
        let store = SettingsStore(defaults: suite)
        let dict = store.exportDictionary()
        // 24 plain settings + 6 shortcuts (removed the
        // analytics flag in; adds
        // hidePanelDuringFocus; removed the calendar/system
        // Notification toggles); notch position, active
        // workspace and last-update-check are absent until set.
        XCTAssertEqual(dict.count, 30)
        XCTAssertNil(dict["analyticsEnabled"],
                     "no analytics setting exists to export")
        XCTAssertEqual(dict["crashReportsEnabled"], "false",
                       "crash reports default off — opt-in only")
        XCTAssertEqual(dict["hidePanelDuringFocus"], "false",
                       "focus mode defaults off")
        XCTAssertEqual(dict["theme"], "system")
        XCTAssertEqual(dict["clipboardRetentionDays"], "30")
        XCTAssertEqual(dict["shelfMaxBytes"], String(500 * 1024 * 1024))
        XCTAssertEqual(dict["shortcut.notch"], "option:space")
        XCTAssertEqual(dict["notifyTimerEnabled"], "true")
        store.activeWorkspaceID = UUID()
        store.notchPosition = CGPoint(x: 10, y: 20)
        let withOptionals = store.exportDictionary()
        XCTAssertEqual(withOptionals.count, 32)
        XCTAssertEqual(withOptionals["notchPosition"], "10.0,20.0")
    }

    // A backup restores the database as it was,
    // the current database is moved aside (listed as a pre-restore
    // backup, never deleted), and listBackups finds them newest
    // first. The old app had no restore at all — backups sat in
    // backups/ unlisted.
    func testBackupRestoreRoundTrip() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let notes = NotesService(storage: storage)
        _ = notes.create(body: "before backup")
        // WAL mode: checkpoint so the copied file actually holds
        // the commit (a bare copyItem of the main file can be
        // stale without its -wal sidecar).
        try storage.execute("PRAGMA wal_checkpoint(TRUNCATE);", params: [])
        let backupsDir = dir.appendingPathComponent("Backups")
        try FileManager.default.createDirectory(at: backupsDir, withIntermediateDirectories: true)
        let backupURL = backupsDir.appendingPathComponent("pre-migrate-v4-test.sqlite")
        try storage.backup(to: backupURL)
        _ = notes.create(body: "after backup")
        XCTAssertEqual(notes.notes.count, 2)

        try storage.restoreBackup(from: backupURL)
        let restored = NotesService(storage: storage)
        XCTAssertEqual(restored.notes.map(\.body), ["before backup"],
                       "restore must bring back the backup's data")
        // The pre-restore database was kept, not deleted.
        let listed = Storage.listBackups()
        XCTAssertTrue(listed.contains { $0.name.hasPrefix("pre-restore-") },
                      "the database that was current before the restore must be kept")
        XCTAssertTrue(listed.contains { $0.name == "pre-migrate-v4-test.sqlite" })
        if listed.count > 1 {
            XCTAssertGreaterThanOrEqual(listed[0].modifiedAt, listed[1].modifiedAt,
                                        "backups list newest first")
        }
    }

    // Restoring a backup must copy its -wal /
    // shm sidecars alongside the main file. A damaged- backup
    // moved aside by the data-error recovery carries live
    // sidecars; copying only the main file silently discards
    // the uncheckpointed transactions in its -wal. This fails
    // on the pre-fix code: the restored database is missing the
    // note that lived only in the backup's -wal.
    func testRestoreBackupCopiesSidecars() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let notes = NotesService(storage: storage)
        _ = notes.create(body: "wal-only data")
        // Do NOT checkpoint: in WAL mode the commit lives in the
        // wal until a checkpoint merges it into the main file.
        // The -wal must actually hold the commit, or the test
        // cannot distinguish the fix from no fix.
        let dbURL = Storage.databaseURL
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        let walSize = (try? FileManager.default.attributesOfItem(atPath: walURL.path)[.size] as? Int) ?? 0
        XCTAssertGreaterThan(walSize, 0, "test setup: the note's commit must be in the -wal, not yet checkpointed")
        // A moved-aside damaged backup: the raw main file plus
        // its sidecars, exactly as moveDatabaseAside leaves them.
        let backupURL = dir.appendingPathComponent("damaged-sidecar-test.sqlite")
        try FileManager.default.copyItem(at: dbURL, to: backupURL)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: dbURL.path + suffix)
            if FileManager.default.fileExists(atPath: sidecar.path) {
                try FileManager.default.copyItem(at: sidecar, to: URL(fileURLWithPath: backupURL.path + suffix))
            }
        }
        _ = notes.create(body: "current data")

        try storage.restoreBackup(from: backupURL)
        let restored = NotesService(storage: storage)
        XCTAssertTrue(restored.notes.contains { $0.body == "wal-only data" },
                      "restore must copy the backup's -wal, or uncheckpointed transactions are lost")
        XCTAssertFalse(restored.notes.contains { $0.body == "current data" },
                       "the restore must replace the current database with the backup")
    }

    // Restoring a corrupt backup fails honestly and leaves
    // the current database fully intact — a bad backup must never
    // destroy current data.
    func testRestoreCorruptBackupLeavesCurrentDataIntact() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let notes = NotesService(storage: storage)
        _ = notes.create(body: "precious current data")
        let corruptURL = dir.appendingPathComponent("pre-migrate-corrupt.sqlite")
        try Data("this is not a sqlite database".utf8).write(to: corruptURL)

        XCTAssertThrowsError(try storage.restoreBackup(from: corruptURL),
                             "a corrupt backup must fail the restore, not replace the database")
        XCTAssertTrue(storage.isOpen, "the database must be open again after a failed restore")
        let after = NotesService(storage: storage)
        XCTAssertTrue(after.notes.contains { $0.body == "precious current data" },
                      "current data must survive a failed restore")
    }

    // Delete-all-data wipes the database, the backups and every
    // notchdesk.* defaults key, then restarts on a fresh empty
    // database — and is the ONLY action that sweeps by prefix
    // (reset-settings must not).
    func testDeleteAllDataWipesLocalState() throws {
        let state = AppState()
        defer { state.timer.stop() }
        XCTAssertNil(state.appStateStorageError)
        _ = state.notes.create(body: "delete me")
        UserDefaults.standard.set("test-marker", forKey: "notchdesk.fixrun18.marker")
        XCTAssertNotNil(UserDefaults.standard.string(forKey: "notchdesk.fixrun18.marker"))

        XCTAssertNil(state.deleteAllData(), "delete-all must succeed on a healthy database")
        XCTAssertTrue(state.notes.notes.isEmpty, "notes must be gone after delete-all")
        XCTAssertTrue(state.tasks.tasks.isEmpty)
        XCTAssertNil(UserDefaults.standard.string(forKey: "notchdesk.fixrun18.marker"),
                     "every notchdesk.* key must be swept by delete-all")
        XCTAssertTrue(state.storage.isOpen, "a fresh database must be open after delete-all")
        XCTAssertNil(state.appStateStorageError)
        // The fresh database is usable straight away.
        _ = state.notes.create(body: "first note after delete-all")
        XCTAssertEqual(state.notes.notes.count, 1)
    }
}

// MARK: - Dev Mode service
final class DevModeServiceTests: XCTestCase {
    private var tmp: URL!
    private var suite: String!

    override func setUp() {
        super.setUp()
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        suite = "com.notchdesk.tests.\(UUID().uuidString)"
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tmp)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func makeService() -> DevModeService {
        DevModeService(settings: SettingsStore(defaults: UserDefaults(suiteName: suite)!))
    }

    private func makeRepo(at relative: String) {
        let dir = tmp.appendingPathComponent(relative)
        try! FileManager.default.createDirectory(at: dir.appendingPathComponent(".git"),
                                                 withIntermediateDirectories: true)
    }

    /// Spins the main run loop until the background scan publishes (or
    /// 5 s pass). The scan finishes on the main queue, so the run loop
    /// is what delivers it on the test thread — the same pattern as
    /// testSettingsStoreAutoSavesWithoutExplicitSave. Waits for
    /// lastScannedAt rather than watching isScanning go true→false:
    /// Since scan dispatches its opening step to the main
    /// queue, isScanning is still false the moment scan returns,
    /// and a tiny scan could also flip it both ways inside one
    /// run-loop spin. lastScannedAt is set exactly once, at the end.
    private func waitForScan(_ service: DevModeService) {
        let deadline = Date().addingTimeInterval(5)
        while service.lastScannedAt == nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertNotNil(service.lastScannedAt, "scan did not finish within 5 s")
        XCTAssertFalse(service.isScanning, "scan finished but isScanning stayed true")
    }

    func testScanFindsReposUnderGivenRoots() {
        makeRepo(at: "alpha")
        makeRepo(at: "group/beta")
        let service = makeService()
        service.scan(roots: [tmp])
        waitForScan(service)
        XCTAssertEqual(service.repos.map(\.name), ["alpha", "beta"])
        XCTAssertNotNil(service.lastScannedAt)
        // A successful scan must not carry an error — the
        // old test never asserted scanError, so a stale error
        // from an earlier failure would have gone unnoticed.
        XCTAssertNil(service.scanError)
    }

    // Roots that were supplied but none of which exist
    // must say so — an empty list with no error reads as "no
    // repos here", which is the wrong answer when the folders
    // themselves are gone.
    func testScanWithAllRootsMissingSetsError() {
        let service = makeService()
        service.scan(roots: [tmp.appendingPathComponent("gone-one"),
                             tmp.appendingPathComponent("gone-two")])
        waitForScan(service)
        XCTAssertTrue(service.repos.isEmpty)
        XCTAssertNotNil(service.scanError)
    }

    func testScanWithNoRootsSetsError() {
        let service = makeService()
        service.scan(roots: [])
        waitForScan(service)
        XCTAssertTrue(service.repos.isEmpty)
        XCTAssertNotNil(service.scanError)
    }

    func testScanWhileScanningIsIgnored() {
        makeRepo(at: "alpha")
        let service = makeService()
        service.scan(roots: [tmp])
        service.scan(roots: [tmp]) // Second call while running: no-op
        waitForScan(service)
        XCTAssertEqual(service.repos.map(\.name), ["alpha"])
    }

    /// Regression: scan called OFF the main thread must
    /// still publish every @Published change ON the main thread. The
    /// old code set isScanning/scanError synchronously on the
    /// caller's thread, so the sink below recorded a background
    /// publication. objectWillChange fires on the writing thread,
    /// which is what makes this observable without a UI host. The
    /// lock guards the record array: on the broken code the sink
    /// really is called from two threads.
    func testScanFromBackgroundThreadPublishesOnMain() {
        makeRepo(at: "alpha")
        let service = makeService()
        let lock = NSLock()
        var publishedOnMain: [Bool] = []
        let cancellable = service.objectWillChange.sink { _ in
            lock.lock(); publishedOnMain.append(Thread.isMainThread); lock.unlock()
        }
        defer { cancellable.cancel() }
        let root = tmp!
        DispatchQueue.global(qos: .userInitiated).sync { [weak service] in
            service?.scan(roots: [root])
        }
        waitForScan(service)
        XCTAssertEqual(service.repos.map(\.name), ["alpha"])
        lock.lock(); let record = publishedOnMain; lock.unlock()
        XCTAssertFalse(record.isEmpty, "scan must publish its state changes")
        XCTAssertTrue(record.allSatisfy { $0 },
                      "every scan publication must be on the main thread, got \(record)")
    }

    func testPinnedProjectsAddRemoveAndMissing() {
        let service = makeService()
        let real = tmp.appendingPathComponent("MyApp").path
        try! FileManager.default.createDirectory(atPath: real, withIntermediateDirectories: true)
        service.addPinnedProject(path: real)
        service.addPinnedProject(path: real) // Duplicate is ignored
        service.addPinnedProject(path: "/does/not/exist")
        XCTAssertEqual(service.pinnedProjects.map(\.path), [real, "/does/not/exist"])
        XCTAssertEqual(service.pinnedProjects.map(\.exists), [true, false])
        service.removePinnedProject(path: real)
        XCTAssertEqual(service.pinnedProjects.map(\.path), ["/does/not/exist"])
    }

    // The 50-pin cap and the empty-string guard. The
    // cap is a silent ignore (pinning is a quiet action), so the
    // only way to catch a regression is to count: 51 adds must
    // leave 50 pins, and an empty path must change nothing.
    func testPinnedProjectsEnforceCapAndRejectEmptyPath() {
        let service = makeService()
        service.addPinnedProject(path: "")
        XCTAssertTrue(service.pinnedProjects.isEmpty,
                      "an empty path must not be pinned")
        for i in 0..<51 {
            service.addPinnedProject(path: "/projects/app-\(i)")
        }
        XCTAssertEqual(service.pinnedProjects.count, 50,
                       "pins stop at 50")
        XCTAssertFalse(service.pinnedProjects.contains { $0.path == "/projects/app-50" },
                       "the 51st pin must be ignored, not appended")
        XCTAssertEqual(service.pinnedProjects.first?.path, "/projects/app-0")
        XCTAssertEqual(service.pinnedProjects.last?.path, "/projects/app-49")
    }

    /// Regression: pinning/removing must PUBLISH from the
    /// service the dashboard observes. The old `pinnedProjects` was a
    /// plain computed var with the right values but no publication, so
    /// the row never appeared until an unrelated redraw — asserting
    /// the values alone (as testPinnedProjectsAddRemoveAndMissing
    /// does) passes on the broken code. Asserting the publication is
    /// what catches the defect. No UI-test host needed: the service is
    /// an ObservableObject, so a Combine sink on objectWillChange plus
    /// the main run loop is enough.
    func testPinningPublishesChange() {
        let service = makeService()
        var published = 0
        let cancellable = service.objectWillChange.sink { _ in published += 1 }
        defer { cancellable.cancel() }

        service.addPinnedProject(path: "/some/project")
        waitForPublication { published > 0 }
        XCTAssertGreaterThan(published, 0, "adding a pin must publish so the dashboard redraws")
        XCTAssertEqual(service.pinnedProjects.map(\.path), ["/some/project"])

        published = 0
        service.removePinnedProject(path: "/some/project")
        waitForPublication { published > 0 }
        XCTAssertGreaterThan(published, 0, "removing a pin must publish so the dashboard redraws")
        XCTAssertTrue(service.pinnedProjects.isEmpty)
    }

    /// Regression: pinning/removing must persist
    /// SYNCHRONOUSLY, not only via SettingsStore's 0.3 s debounced
    /// auto-save — quitting inside that window used to lose the pin.
    /// Asserting the defaults value immediately, with no run-loop
    /// spin (so the debounce cannot have fired), is what catches it:
    /// On the old code both reads below see the pre-change value.
    func testPinningPersistsImmediatelyWithoutDebounce() {
        let service = makeService()
        let key = "notchdesk.devPinnedProjects"
        service.addPinnedProject(path: "/some/project")
        XCTAssertEqual(UserDefaults(suiteName: suite)?.stringArray(forKey: key),
                       ["/some/project"],
                       "pin must be in UserDefaults at once, not after the 0.3 s debounce")
        service.removePinnedProject(path: "/some/project")
        XCTAssertEqual(UserDefaults(suiteName: suite)?.stringArray(forKey: key),
                       [],
                       "removal must be in UserDefaults at once, not after the 0.3 s debounce")
    }

    /// Spins the main run loop until `condition` is true (or 2 s
    /// pass), so Combine deliveries scheduled on the main queue are
    /// received. The @Published assignment in add/remove publishes
    /// synchronously, so this normally returns at once; the spin is
    /// insurance if publication ever becomes asynchronous.
    private func waitForPublication(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(2)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }
}

// MARK: - Snippets service
final class SnippetsServiceTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        Storage.testDirectory = dir
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        Storage.testDirectory = nil
        super.tearDown()
    }

    private func makeService() throws -> (Storage, SnippetsService) {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        return (storage, SnippetsService(storage: storage))
    }

    /// Creates, failing the test with the service's reason when the
    /// service refuses — so a rejection is a test failure, not a crash.
    /// Returns a placeholder on failure so the test can continue and
    /// fail on the assertion, rather than trapping the whole run.
    private func mustCreate(_ service: SnippetsService, title: String, body: String = "echo hello",
                            language: String? = nil, tags: [String] = [],
                            trigger: String? = nil, folder: String? = nil) -> Snippet {
        let result = service.create(title: title, body: body, language: language,
                                    tags: tags, trigger: trigger, folder: folder)
        guard case .success(let snippet) = result else {
            XCTFail("create failed: \(result)")
            return Snippet(title: "test failure placeholder", body: "")
        }
        return snippet
    }

    func testSnippetsAreUnlimited() throws {
        let (_, service) = try makeService()
        for i in 0..<25 {
            _ = mustCreate(service, title: "Snippet \(i)")
        }
        XCTAssertEqual(service.snippets.count, 25)
    }

    func testCreateUpdateDeleteRoundTripPersistsAcrossReload() throws {
        let (storage, service) = try makeService()
        let created = mustCreate(service, title: "Deploy", body: "ssh prod deploy",
                                 language: "Shell", tags: ["ops"], trigger: ";dep", folder: "Work")
        XCTAssertEqual(service.snippets.count, 1)

        // A fresh service on the same database re-reads every field,
        // including the v3 columns — a column the SELECT forgets would
        // come back nil here instead of failing loudly.
        let reloaded = SnippetsService(storage: storage)
        XCTAssertEqual(reloaded.snippets.count, 1)
        let loaded = try XCTUnwrap(reloaded.snippets.first)
        XCTAssertEqual(loaded.id, created.id)
        XCTAssertEqual(loaded.title, "Deploy")
        XCTAssertEqual(loaded.body, "ssh prod deploy")
        XCTAssertEqual(loaded.language, "Shell")
        XCTAssertEqual(loaded.tags, ["ops"])
        XCTAssertEqual(loaded.trigger, ";dep")
        XCTAssertEqual(loaded.folder, "Work")
        XCTAssertEqual(loaded.useCount, 0)
        XCTAssertNil(loaded.lastUsedAt)

        let updated = try XCTUnwrap(reloaded.snippets.first)
        let result = reloaded.update(updated, title: "Deploy prod", body: "ssh prod deploy --force",
                                     language: "Shell", tags: ["ops", "prod"],
                                     trigger: ";dep2", folder: "Work")
        guard case .success(let saved) = result else {
            return XCTFail("update failed: \(result)")
        }
        XCTAssertEqual(saved.title, "Deploy prod")
        XCTAssertEqual(saved.trigger, ";dep2")
        XCTAssertEqual(SnippetsService(storage: storage).snippets.first?.body,
                       "ssh prod deploy --force")

        reloaded.delete(saved)
        XCTAssertTrue(reloaded.snippets.isEmpty)
        XCTAssertTrue(SnippetsService(storage: storage).snippets.isEmpty)
    }

    func testCreateRejectsEmptySnippetAndDerivesTitleFromBody() throws {
        let (_, service) = try makeService()
        let empty = service.create(title: "   ", body: "   ")
        guard case .failure(let error) = empty else {
            return XCTFail("blank snippet must be rejected, got \(empty)")
        }
        XCTAssertEqual(error, .emptySnippet)
        XCTAssertTrue(service.snippets.isEmpty)

        let derived = mustCreate(service, title: "", body: "Hello world\nsecond line")
        XCTAssertEqual(derived.title, "Hello world")
    }

    // The folder list dedupes
    // case-insensitively, so filtering/renaming/deleting must
    // too — a snippet stored under "work" hid when the retained
    // filter was "Work".
    func testSnippetFolderFilterIsCaseInsensitive() throws {
        let (_, service) = try makeService()
        _ = mustCreate(service, title: "A", body: "a", folder: "work")
        _ = mustCreate(service, title: "B", body: "b", folder: "Work")
        XCTAssertEqual(service.folders, ["work"], "one folder, first-seen casing")
        XCTAssertEqual(service.snippets(in: "Work").count, 2,
                       "both snippets must show under the retained \"Work\" filter")
        XCTAssertEqual(service.snippets(in: "WORK").count, 2)
        XCTAssertTrue(service.renameFolder("WORK", to: "Personal"),
                      "rename must find the folder regardless of case")
        XCTAssertEqual(service.snippets(in: "Personal").count, 2)
        XCTAssertEqual(service.deleteFolder("PERSONAL"), 2,
                       "delete must move both snippets to Unfiled regardless of case")
        XCTAssertEqual(service.snippets(in: nil).count, 2)
    }

    func testTriggerMustBeUniqueCaseInsensitively() throws {
        let (_, service) = try makeService()
        let first = mustCreate(service, title: "Signature", body: "Best, Ash", trigger: ";sig")
        // Same trigger in different case is the same trigger.
        let clash = service.create(title: "Other", body: "x", trigger: ";SIG")
        guard case .failure(let error) = clash else {
            return XCTFail("duplicate trigger must be rejected, got \(clash)")
        }
        XCTAssertEqual(error, .duplicateTrigger(";SIG"))
        // Keeping its own trigger on edit is not a duplicate.
        let kept = service.update(first, title: "Signature", body: "Best, Alex", trigger: ";sig")
        guard case .success = kept else {
            return XCTFail("keeping its own trigger must succeed, got \(kept)")
        }
        // Taking another snippet's trigger is.
        let second = mustCreate(service, title: "Thanks", body: "Thanks!", trigger: ";thx")
        let stolen = service.update(second, title: "Thanks", body: "Thanks!", trigger: ";sig")
        guard case .failure(let stolenError) = stolen else {
            return XCTFail("taking another snippet's trigger must fail, got \(stolen)")
        }
        XCTAssertEqual(stolenError, .duplicateTrigger(";sig"))
    }

    func testInvalidTriggerRejected() throws {
        let (_, service) = try makeService()
        XCTAssertEqual(service.create(title: "A", body: "x", trigger: "s").failure, .invalidTrigger)
        XCTAssertEqual(service.create(title: "A", body: "x", trigger: "has space").failure,
                       .invalidTrigger)
        XCTAssertTrue(service.snippets.isEmpty)
    }


    func testFoldersRenameAndDelete() throws {
        let (_, service) = try makeService()
        _ = mustCreate(service, title: "A", folder: "Work")
        _ = mustCreate(service, title: "B", folder: "Work")
        _ = mustCreate(service, title: "C", folder: "Personal")
        _ = mustCreate(service, title: "D")
        XCTAssertEqual(service.folders, ["Personal", "Work"])
        XCTAssertEqual(service.snippets(in: "Work").count, 2)
        XCTAssertEqual(service.snippets(in: nil).count, 1)

        XCTAssertTrue(service.renameFolder("Work", to: "Job"))
        XCTAssertEqual(service.folders, ["Job", "Personal"])
        XCTAssertEqual(service.snippets(in: "Job").count, 2)
        // Renaming onto an existing folder would merge two folders
        // silently, so it is refused.
        XCTAssertFalse(service.renameFolder("Job", to: "Personal"))
        // / the refusal is case-insensitive — renaming
        // onto "personal" while "Personal" exists must also be
        // refused, or snippets split across two folders that differ
        // only by case. This fails on the pre-fix code (exact-match
        // contains let "personal" through).
        XCTAssertFalse(service.renameFolder("Job", to: "personal"))
        XCTAssertFalse(service.renameFolder("Job", to: "PERSONAL"))
        XCTAssertFalse(service.renameFolder("Missing", to: "Elsewhere"))
        XCTAssertFalse(service.renameFolder("Job", to: "   "))

        XCTAssertEqual(service.deleteFolder("Job"), 2)
        XCTAssertEqual(service.folders, ["Personal"])
        XCTAssertEqual(service.snippets(in: nil).count, 3)
        // Folders dedup is case-insensitive too — a snippet
        // filed under "personal" must not add a second entry next to
        // "Personal". This fails on the pre-fix code (case-sensitive
        // set kept both).
        _ = mustCreate(service, title: "E", folder: "personal")
        XCTAssertEqual(service.folders.filter { $0.lowercased() == "personal" }.count, 1)
    }

    func testSearchMatchesTriggerTagsAndFolder() throws {
        let (_, service) = try makeService()
        _ = mustCreate(service, title: "Deploy", body: "run the deploy",
                       tags: ["ops"], trigger: ";dep", folder: "Work")
        _ = mustCreate(service, title: "Shopping", body: "buy milk")
        XCTAssertEqual(service.search(";dep").count, 1)
        XCTAssertEqual(service.search("OPS").count, 1)
        XCTAssertEqual(service.search("work").count, 1)
        XCTAssertEqual(service.search("milk").count, 1)
        XCTAssertEqual(service.search("nothing matches this").count, 0)
        XCTAssertEqual(service.search("").count, 2)
    }

    func testExpandCopiesBodyRecordsUseAndFindsTriggerInTypedText() throws {
        // Host caveat: expand really pastes when Accessibility is
        // granted to the test runner. CI runners are not trusted, so
        // this resolves to.copied there; do not run this suite on a
        // host that has granted the test runner Accessibility while
        // another app is frontmost.
        let (_, service) = try makeService()
        let snippet = mustCreate(service, title: "Signature", body: "Best, Alex",
                                 trigger: ";sig")
        let result = service.expand(snippet)
        switch result {
        case .pasted, .copied:
            break // Accessibility state on the host decides which; both
            // Are honest outcomes, and the body must be on the clipboard.
        case .notFound, .emptyBody:
            return XCTFail("expand of a real snippet must paste or copy, got \(result)")
        }
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "Best, Alex")
        let used = try XCTUnwrap(service.snippets.first { $0.id == snippet.id })
        XCTAssertEqual(used.useCount, 1)
        XCTAssertNotNil(used.lastUsedAt)
        XCTAssertNil(service.saveError)

        // Typed text ending in the trigger expands, with words before it.
        let typed = service.expand(typedText: "Thanks ;sig")
        switch typed {
        case .pasted, .copied: break
        case .notFound, .emptyBody:
            return XCTFail("typed expansion must find ;sig, got \(typed)")
        }
        XCTAssertEqual(service.snippets.first { $0.id == snippet.id }?.useCount, 2)
        // No trigger matches, and an empty body never touches the
        // pasteboard (clearing the user's clipboard to paste nothing
        // would destroy what they copied).
        XCTAssertEqual(service.expand(typedText: "no trigger here").isNotFound, true)
        let empty = mustCreate(service, title: "Blank", body: "")
        // Note: create with an empty body but a title succeeds; expand
        // must refuse it without clearing the pasteboard.
        XCTAssertEqual(service.expand(empty).isEmptyBody, true)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "Best, Alex")
        // / a whitespace-only body is creatable the same
        // way (title + spaces), and expand must refuse it the same
        // way — the pasteboard still holds the previous content.
        // This fails on the pre-fix code: expand only guarded
        // body.isEmpty, so it cleared the pasteboard and set " ".
        let whitespace = mustCreate(service, title: "Spaces", body: "   \n  ")
        XCTAssertEqual(service.expand(whitespace).isEmptyBody, true)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "Best, Alex")
        // And the use count was not bumped for a refused expansion.
        XCTAssertEqual(service.snippets.first { $0.id == whitespace.id }?.useCount, 0)
    }

    // The backward-compatible Snippet decoder must actually
    // decode the pre-F14 JSON shape (no trigger/folder/updatedAt/
    // lastUsedAt/useCount keys). Nothing in the app decodes a Snippet
    // from JSON today, so this test is the only proof the compatibility
    // property holds — if it is ever deleted, this test goes red first.
    // The decoder itself is kept, not deleted: the property is worth
    // keeping, proven by this test.
    func testSnippetDecodesPreF14JSONShape() throws {
        let id = UUID()
        let json = """
        {"id":"\(id.uuidString)","title":"Old snippet","body":"hello","createdAt":1700000000}
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let snippet = try decoder.decode(Snippet.self, from: json)
        XCTAssertEqual(snippet.id, id)
        XCTAssertEqual(snippet.title, "Old snippet")
        XCTAssertEqual(snippet.body, "hello")
        XCTAssertEqual(snippet.createdAt, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertNil(snippet.trigger)
        XCTAssertNil(snippet.folder)
        XCTAssertEqual(snippet.updatedAt, snippet.createdAt)
        XCTAssertNil(snippet.lastUsedAt)
        XCTAssertEqual(snippet.useCount, 0)
        // And a full snippet still round-trips through the same decoder.
        let (_, service) = try makeService()
        let full = mustCreate(service, title: "Full", body: "x", trigger: ";f", folder: "Work")
        let encoded = try JSONEncoder().encode(full)
        let roundTripped = try JSONDecoder().decode(Snippet.self, from: encoded)
        XCTAssertEqual(roundTripped.id, full.id)
        XCTAssertEqual(roundTripped.trigger, ";f")
        XCTAssertEqual(roundTripped.folder, "Work")
    }

    func testUpdateWithNoChangesDoesNotBumpUpdatedAt() throws {
        let (storage, service) = try makeService()
        let snippet = mustCreate(service, title: "Stable", body: "same")
        // Force updated_at far in the past, then reload: an unchanged
        // update must leave it alone, a real edit
        // must move it forward. Timestamps are stored as REAL doubles
        // with sub-second precision (an old comment said whole
        // seconds); the forced value of 1000 only makes the no-op /
        // edit contrast observable, it is not working around
        // whole-second storage.
        try storage.execute("UPDATE snippets SET updated_at = 1000 WHERE id = ?;",
                            params: [.text(snippet.id.uuidString)])
        let reloaded = SnippetsService(storage: storage)
        let loaded = try XCTUnwrap(reloaded.snippets.first)
        XCTAssertEqual(loaded.updatedAt, Date(timeIntervalSince1970: 1000))
        let noOp = reloaded.update(loaded, title: "Stable", body: "same")
        guard case .success(let unchanged) = noOp else {
            return XCTFail("unchanged update must succeed, got \(noOp)")
        }
        XCTAssertEqual(unchanged.updatedAt, Date(timeIntervalSince1970: 1000))
        let edited = reloaded.update(loaded, title: "Stable", body: "changed")
        guard case .success(let changed) = edited else {
            return XCTFail("real edit must succeed, got \(edited)")
        }
        XCTAssertGreaterThan(changed.updatedAt, Date(timeIntervalSince1970: 1000))
    }

    // A failed persist must roll the in-memory change back,
    // so memory and disk never disagree with only a banner as the
    // trace. No failing-store injection exists (class —
    // storage is final and SnippetsService takes the concrete
    // type, not StorageProtocol), so each failure is produced
    // with a SQLite trigger that aborts the write (RAISE(ABORT)
    // Makes sqlite3_step return SQLITE_CONSTRAINT, and
    // storage.execute throws on anything but DONE/ROW — the
    // pattern), while SELECT still works. Both INSERT and UPDATE
    // triggers are installed where save's upsert is the write,
    // so the test does not depend on which one SQLite fires for
    // an ON CONFLICT DO UPDATE.
    func testFailedCreateRollsBackAndReportsSaveFailed() throws {
        let (storage, service) = try makeService()
        try storage.execute(
            "CREATE TRIGGER block_snippet_inserts BEFORE INSERT ON snippets BEGIN SELECT RAISE(ABORT, 'inserts blocked for test'); END;",
            params: [])
        let result = service.create(title: "Phantom", body: "never saved")
        guard case .failure(.saveFailed) = result else {
            return XCTFail("a failed write must report .saveFailed, got \(result)")
        }
        XCTAssertTrue(service.snippets.isEmpty,
                      "the unpersisted snippet must not linger in memory")
        XCTAssertNotNil(service.saveError, "the failure must still surface")
        XCTAssertTrue(SnippetsService(storage: storage).snippets.isEmpty,
                      "and it was never on disk either")
        // Recovery: once writes work again, creating succeeds and
        // the error clears.
        try storage.execute("DROP TRIGGER block_snippet_inserts;", params: [])
        _ = mustCreate(service, title: "Real", body: "saved")
        XCTAssertEqual(service.snippets.count, 1)
        XCTAssertNil(service.saveError)
    }

    func testFailedUpdateAndDeleteRollBackToDiskState() throws {
        let (storage, service) = try makeService()
        let first = mustCreate(service, title: "First", body: "one")
        _ = mustCreate(service, title: "Second", body: "two")
        let originalIndex = try XCTUnwrap(service.snippets.firstIndex { $0.id == first.id })
        let originalUpdatedAt = try XCTUnwrap(service.snippets.first { $0.id == first.id }).updatedAt

        try storage.execute(
            "CREATE TRIGGER block_snippet_inserts BEFORE INSERT ON snippets BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;",
            params: [])
        try storage.execute(
            "CREATE TRIGGER block_snippet_updates BEFORE UPDATE ON snippets BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;",
            params: [])
        let edit = service.update(first, title: "First edited", body: "one edited")
        guard case .failure(.saveFailed) = edit else {
            return XCTFail("a failed edit must report .saveFailed, got \(edit)")
        }
        let afterFailedEdit = try XCTUnwrap(service.snippets.first { $0.id == first.id })
        XCTAssertEqual(afterFailedEdit.title, "First",
                       "memory must keep the row that is still on disk")
        XCTAssertEqual(afterFailedEdit.body, "one")
        XCTAssertEqual(afterFailedEdit.updatedAt, originalUpdatedAt,
                       "a rolled-back edit must not bump updatedAt")
        XCTAssertNotNil(service.saveError)
        XCTAssertEqual(SnippetsService(storage: storage).snippets.first { $0.id == first.id }?.title,
                       "First")
        try storage.execute("DROP TRIGGER block_snippet_inserts;", params: [])
        try storage.execute("DROP TRIGGER block_snippet_updates;", params: [])

        try storage.execute(
            "CREATE TRIGGER block_snippet_deletes BEFORE DELETE ON snippets BEGIN SELECT RAISE(ABORT, 'deletes blocked for test'); END;",
            params: [])
        XCTAssertFalse(service.delete(first),
                       "a failed DELETE must report false")
        XCTAssertEqual(service.snippets.firstIndex { $0.id == first.id }, originalIndex,
                       "the snippet must be put back where it was, not resurrected later")
        XCTAssertNotNil(service.saveError)
        XCTAssertEqual(SnippetsService(storage: storage).snippets.count, 2,
                       "the row really is still on disk")
        try storage.execute("DROP TRIGGER block_snippet_deletes;", params: [])
        XCTAssertTrue(service.delete(first), "deleting works again once writes recover")
        XCTAssertEqual(service.snippets.count, 1)
        XCTAssertNil(service.saveError)
    }

    func testFailedFolderRenameAndDeleteReloadFromDisk() throws {
        let (storage, service) = try makeService()
        // Created B-then-A so the Work ids come out [A, B]: the
        // rename loop hits the failing row first and the succeeding
        // row second, which is the order that used to clear saveError.
        _ = mustCreate(service, title: "B", folder: "Work")
        _ = mustCreate(service, title: "A", folder: "Work")
        _ = mustCreate(service, title: "C", folder: "Personal")
        // Only A's write aborts: a partial rename, one row moved on
        // disk and one not.
        try storage.execute(
            "CREATE TRIGGER block_a_inserts BEFORE INSERT ON snippets WHEN NEW.title = 'A' BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;",
            params: [])
        try storage.execute(
            "CREATE TRIGGER block_a_updates BEFORE UPDATE ON snippets WHEN NEW.title = 'A' BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;",
            params: [])
        XCTAssertFalse(service.renameFolder("Work", to: "Job"),
                       "a partially failed rename must report false")
        XCTAssertEqual(service.snippets(in: "Work").map(\.title), ["A"],
                       "memory must match disk: A stayed in Work")
        XCTAssertEqual(service.snippets(in: "Job").map(\.title), ["B"],
                       "and B really did move to Job")
        XCTAssertNotNil(service.saveError,
                        "the later row's successful save must not erase the failure trace")
        XCTAssertEqual(SnippetsService(storage: storage).snippets(in: "Work").map(\.title), ["A"])
        try storage.execute("DROP TRIGGER block_a_inserts;", params: [])
        try storage.execute("DROP TRIGGER block_a_updates;", params: [])

        // A fully blocked folder delete moves nothing and says so.
        try storage.execute(
            "CREATE TRIGGER block_snippet_inserts BEFORE INSERT ON snippets BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;",
            params: [])
        try storage.execute(
            "CREATE TRIGGER block_snippet_updates BEFORE UPDATE ON snippets BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;",
            params: [])
        XCTAssertEqual(service.deleteFolder("Job"), 0,
                       "no row moved, so the count must be 0, not the attempted count")
        XCTAssertEqual(service.snippets(in: "Job").map(\.title), ["B"],
                       "B must still be in Job in memory, as on disk")
        XCTAssertNotNil(service.saveError)
        try storage.execute("DROP TRIGGER block_snippet_inserts;", params: [])
        try storage.execute("DROP TRIGGER block_snippet_updates;", params: [])
        XCTAssertEqual(service.deleteFolder("Job"), 1, "recovery: the move works again")
        XCTAssertTrue(service.snippets(in: "Job").isEmpty)
        XCTAssertNil(service.saveError)
    }

    func testFailedRecordUseRollsBackCounters() throws {
        // Same pasteboard host caveat as the expand test above.
        let (storage, service) = try makeService()
        let snippet = mustCreate(service, title: "Signature", body: "Best, Alex",
                                 trigger: ";sig")
        try storage.execute(
            "CREATE TRIGGER block_snippet_inserts BEFORE INSERT ON snippets BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;",
            params: [])
        try storage.execute(
            "CREATE TRIGGER block_snippet_updates BEFORE UPDATE ON snippets BEGIN SELECT RAISE(ABORT, 'writes blocked for test'); END;",
            params: [])
        let result = service.expand(snippet)
        switch result {
        case .pasted, .copied: break // The expansion itself still happens
        case .notFound, .emptyBody:
            return XCTFail("expand of a real snippet must paste or copy, got \(result)")
        }
        let after = try XCTUnwrap(service.snippets.first { $0.id == snippet.id })
        XCTAssertEqual(after.useCount, 0,
                       "counters must not claim a use the disk never recorded")
        XCTAssertNil(after.lastUsedAt)
        XCTAssertNotNil(service.saveError)
        XCTAssertEqual(SnippetsService(storage: storage).snippets.first { $0.id == snippet.id }?.useCount, 0)
    }
}

private extension Result where Success == Snippet, Failure == SnippetsService.SnippetSaveError {
    /// The failure, if the call was rejected — so tests can assert on
    /// the exact reason instead of only "it failed".
    var failure: SnippetsService.SnippetSaveError? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

private extension SnippetsService.ExpansionResult {
    var isNotFound: Bool {
        if case .notFound = self { return true }
        return false
    }
    var isEmptyBody: Bool {
        if case .emptyBody = self { return true }
        return false
    }
}

// MARK: - Workspace Memory
final class WorkspaceServiceTests: XCTestCase {
    private var dir: URL!
    private var suite: String!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        Storage.testDirectory = dir
        suite = "com.notchdesk.tests.\(UUID().uuidString)"
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        Storage.testDirectory = nil
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func makeService() throws -> (Storage, WorkspaceService) {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let settings = SettingsStore(defaults: UserDefaults(suiteName: suite)!)
        let service = WorkspaceService(storage: storage, settings: settings, windows: WindowService())
        return (storage, service)
    }

    /// Creates, failing the test with the service's reason when the
    /// service refuses — so a rejection is a test failure, not a crash.
    private func mustCreate(_ service: WorkspaceService, name: String,
                            appBundleIDs: [String] = [], folders: [String] = [],
                            noteIDs: [UUID] = [], gitRepoPath: String? = nil,
                            contextNote: String? = nil,
                            shortcut: HotkeyConflict.Shortcut? = nil,
                            widgetIDs: [String] = WorkspaceWidget.all.map(\.rawValue)) -> Workspace {
        let result = service.create(name: name, appBundleIDs: appBundleIDs, folders: folders,
                                    noteIDs: noteIDs, gitRepoPath: gitRepoPath, contextNote: contextNote,
                                    shortcut: shortcut, widgetIDs: widgetIDs)
        guard case .success(let workspace) = result else {
            XCTFail("create failed: \(result)")
            return Workspace(name: "test failure placeholder")
        }
        return workspace
    }

    func testCustomWorkspacesAreUnlimitedAndDuplicateNamesRejected() throws {
        let (_, service) = try makeService()
        for i in 0..<10 {
            _ = mustCreate(service, name: "Workspace \(i)")
        }
        XCTAssertEqual(service.customCount, 10)
        let duplicate = service.create(name: "Workspace 0", appBundleIDs: [], folders: [],
                                       noteIDs: [], gitRepoPath: nil, contextNote: nil,
                                       shortcut: nil,
                                       widgetIDs: WorkspaceWidget.all.map(\.rawValue))
        guard case .failure(.duplicateName) = duplicate else {
            return XCTFail("duplicate name must be rejected, got \(duplicate)")
        }
    }

    func testSeedsThreeBuiltInsOnFirstLoad() throws {
        let (_, service) = try makeService()
        XCTAssertEqual(service.workspaces.map(\.name), ["College", "Programming", "Personal"])
        XCTAssertTrue(service.workspaces.allSatisfy(\.isBuiltIn))
        XCTAssertEqual(service.workspaces.map(\.shortcut?.description), ["⌥⇧1", "⌥⇧2", "⌥⇧3"])
        XCTAssertTrue(service.workspaces.allSatisfy { $0.widgetIDs == WorkspaceWidget.all.map(\.rawValue) })
        XCTAssertTrue(service.workspaces.allSatisfy { $0.contextNote != nil })
        // A fresh service on the same database does not seed again.
        let (_, reloaded) = try makeService()
        XCTAssertEqual(reloaded.workspaces.map(\.name), ["College", "Programming", "Personal"])
        XCTAssertEqual(reloaded.workspaces.count, 3)
    }

    // Load must dedupe apps, folders, and note IDs —
    // the old code deduped widgets only, so a row written with
    // duplicates (by an older build, or a hand-edited database)
    // Came back with the same app listed twice and the same
    // note pinned twice.
    func testLoadDedupesAppsFoldersAndNoteIDs() throws {
        let (storage, service) = try makeService()
        let noteID = UUID()
        let now = Date().timeIntervalSince1970
        try storage.execute(
            """
            INSERT INTO workspaces (id, name, apps, folders, note_ids, created_at, is_builtin)
            VALUES (?, ?, ?, ?, ?, ?, ?);
            """,
            params: [.text(UUID().uuidString), .text("Dupes"),
                     .text(#"["com.apple.TextEdit","com.apple.TextEdit","com.apple.Safari"]"#),
                     .text(#"["/tmp","/tmp","/Users/test"]"#),
                     .text("[\"\(noteID.uuidString)\",\"\(noteID.uuidString)\"]"),
                     .real(now), .integer(0)])
        service.reload()
        let dupes = try XCTUnwrap(service.workspaces.first { $0.name == "Dupes" })
        XCTAssertEqual(dupes.appBundleIDs, ["com.apple.TextEdit", "com.apple.Safari"])
        XCTAssertEqual(dupes.folders, ["/tmp", "/Users/test"])
        XCTAssertEqual(dupes.noteIDs, [noteID])
    }

    // The save-failure reconcile path, without injecting a
    // failing store — a SQLite trigger aborts every INSERT on the
    // Workspaces table (the pattern), so create's save fails
    // and the reconcile in save must drop the unpersisted row
    // from memory instead of leaving a phantom workspace. No
    // storageProtocol injection was needed after all: the trigger
    // makes the real store fail exactly where the code must cope.
    func testFailedCreateLeavesNoPhantomWorkspace() throws {
        let (storage, service) = try makeService()
        try storage.execute(
            "CREATE TRIGGER block_workspace_inserts BEFORE INSERT ON workspaces BEGIN SELECT RAISE(ABORT, 'inserts blocked for test'); END;",
            params: [])
        let before = service.workspaces.count // 3 built-ins
        let result = service.create(name: "Doomed")
        guard case .failure = result else {
            return XCTFail("create must fail when the INSERT is blocked")
        }
        XCTAssertEqual(service.workspaces.count, before,
                       "a failed save must not leave a phantom workspace in memory")
        XCTAssertFalse(service.workspaces.contains { $0.name == "Doomed" })
        XCTAssertNotNil(service.saveError, "a failed save must be visible, not silent")
        // And disk agrees: a reload keeps it gone.
        service.reload()
        XCTAssertFalse(service.workspaces.contains { $0.name == "Doomed" })
        XCTAssertEqual(service.workspaces.count, before)
    }

    func testCreateUpdateDeleteRoundTripPersistsAcrossReload() throws {
        let (storage, service) = try makeService()
        let noteID = UUID()
        let created = mustCreate(service, name: "Side Project",
                                 appBundleIDs: ["com.apple.TextEdit"], folders: ["/tmp"],
                                 noteIDs: [noteID], gitRepoPath: "/tmp", contextNote: "Weekend work",
                                 shortcut: HotkeyConflict.Shortcut(option: true, shift: true, key: "9"),
                                 widgetIDs: ["clock", "recent"])
        XCTAssertEqual(service.workspaces.count, 4) // 3 built-ins + 1 custom

        // A fresh service on the same database re-reads every field,
        // including the v4 columns — a column the SELECT forgets would
        // come back nil here instead of failing loudly.
        let reloaded = WorkspaceService(storage: storage,
                                        settings: SettingsStore(defaults: UserDefaults(suiteName: suite)!),
                                        windows: WindowService())
        XCTAssertEqual(reloaded.workspaces.count, 4)
        let loaded = try XCTUnwrap(reloaded.workspaces.first { $0.id == created.id })
        XCTAssertEqual(loaded.name, "Side Project")
        XCTAssertEqual(loaded.appBundleIDs, ["com.apple.TextEdit"])
        XCTAssertEqual(loaded.folders, ["/tmp"])
        XCTAssertEqual(loaded.noteIDs, [noteID])
        XCTAssertEqual(loaded.gitRepoPath, "/tmp")
        XCTAssertEqual(loaded.contextNote, "Weekend work")
        XCTAssertEqual(loaded.shortcut?.description, "⌥⇧9")
        XCTAssertEqual(loaded.widgetIDs, ["clock", "recent"])
        XCTAssertFalse(loaded.isBuiltIn)
        // /tmp is not a Git repo: the async refresh leaves the
        // snapshot nil rather than inventing a branch.
        XCTAssertNil(loaded.gitBranch)
        XCTAssertNil(loaded.gitStatus)

        let updated = try XCTUnwrap(reloaded.workspaces.first { $0.id == created.id })
        let result = reloaded.update(updated, name: "Side Project 2",
                                     appBundleIDs: ["com.apple.TextEdit"],
                                     folders: ["/tmp"], noteIDs: [noteID],
                                     gitRepoPath: "/tmp", contextNote: "Weekend work",
                                     shortcut: HotkeyConflict.Shortcut(option: true, shift: true, key: "9"),
                                     widgetIDs: ["clock"])
        guard case .success(let saved) = result else {
            return XCTFail("update failed: \(result)")
        }
        XCTAssertEqual(saved.name, "Side Project 2")
        XCTAssertEqual(saved.widgetIDs, ["clock"])
        XCTAssertEqual(WorkspaceService(storage: storage,
                                       settings: SettingsStore(defaults: UserDefaults(suiteName: suite)!),
                                       windows: WindowService())
                        .workspaces.first { $0.id == created.id }?.name, "Side Project 2")

        reloaded.delete(saved)
        XCTAssertEqual(reloaded.workspaces.count, 3)
        XCTAssertEqual(WorkspaceService(storage: storage,
                                       settings: SettingsStore(defaults: UserDefaults(suiteName: suite)!),
                                       windows: WindowService()).workspaces.count, 3)
    }


    func testBuiltInCannotBeDeleted() throws {
        let (_, service) = try makeService()
        let college = try XCTUnwrap(service.workspaces.first { $0.name == "College" })
        XCTAssertFalse(service.delete(college))
        XCTAssertEqual(service.workspaces.count, 3)
        // But a built-in CAN be edited (rename, apps, shortcut).
        guard case .success(let renamed) = service.update(college, name: "College 2026") else {
            return XCTFail("renaming a built-in must work")
        }
        XCTAssertEqual(renamed.name, "College 2026")
        XCTAssertTrue(renamed.isBuiltIn)
    }



    func testSeedDoesNotDuplicateRenamedBuiltIn() throws {
        let (storage, service) = try makeService()
        // Simulate a rename made before duplicate-name rejection
        // existed: "College" renamed onto "Programming". The next
        // load must not seed a phantom fourth built-in for the
        // "missing" College name — three built-ins already exist
        // . On the pre-fix code this reload seeds a new
        // "College" and the count becomes 4.
        try storage.execute("UPDATE workspaces SET name = 'Programming' WHERE name = 'College';",
                            params: [])
        let reloaded = WorkspaceService(storage: storage,
                                        settings: SettingsStore(defaults: UserDefaults(suiteName: suite)!),
                                        windows: WindowService())
        XCTAssertEqual(reloaded.workspaces.count, 3)
        XCTAssertEqual(reloaded.workspaces.filter(\.isBuiltIn).count, 3)
        XCTAssertEqual(reloaded.workspaces.map(\.name), ["Programming", "Programming", "Personal"])
    }

    func testUpdateWithNoChangesDoesNotBumpUpdatedAt() throws {
        let (storage, service) = try makeService()
        let workspace = mustCreate(service, name: "Stable")
        // Force updated_at far in the past, then reload: an unchanged
        // update must leave it alone, a real edit
        // must move it forward. Timestamps are stored as REAL doubles
        // with sub-second precision; the forced value of 1000 only
        // makes the no-op / edit contrast observable.
        try storage.execute("UPDATE workspaces SET updated_at = 1000 WHERE id = ?;",
                            params: [.text(workspace.id.uuidString)])
        let reloaded = WorkspaceService(storage: storage,
                                        settings: SettingsStore(defaults: UserDefaults(suiteName: suite)!),
                                        windows: WindowService())
        let loaded = try XCTUnwrap(reloaded.workspaces.first { $0.id == workspace.id })
        XCTAssertEqual(loaded.updatedAt, Date(timeIntervalSince1970: 1000))
        let noOp = reloaded.update(loaded, name: "Stable")
        guard case .success(let unchanged) = noOp else {
            return XCTFail("unchanged update must succeed, got \(noOp)")
        }
        XCTAssertEqual(unchanged.updatedAt, Date(timeIntervalSince1970: 1000))
        let edited = reloaded.update(loaded, name: "Stable 2")
        guard case .success(let changed) = edited else {
            return XCTFail("real edit must succeed, got \(edited)")
        }
        XCTAssertGreaterThan(changed.updatedAt, Date(timeIntervalSince1970: 1000))
    }

    func testPreF15WorkspaceRowLoadsWithDefaults() throws {
        let (storage, _) = try makeService()
        // A row written by the pre-schema: only v1 columns, no
        // V4 values (updated_at NULL — the migration backfill ran
        // before this row was inserted, so the load fallback is what
        // must cover it, not the migration).
        try storage.execute(
            "INSERT INTO workspaces (id, name, apps, folders, note_ids, git_repo, git_branch, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?);",
            params: [.text(UUID().uuidString), .text("Old"), .text("[]"), .text("[]"), .text("[]"),
                     .null, .null, .real(1000)])
        let reloaded = WorkspaceService(storage: storage,
                                        settings: SettingsStore(defaults: UserDefaults(suiteName: suite)!),
                                        windows: WindowService())
        let loaded = try XCTUnwrap(reloaded.workspaces.first { $0.name == "Old" })
        XCTAssertEqual(loaded.widgetIDs, WorkspaceWidget.all.map(\.rawValue))
        XCTAssertFalse(loaded.isBuiltIn)
        XCTAssertEqual(loaded.updatedAt, Date(timeIntervalSince1970: 1000))
        XCTAssertTrue(loaded.windowLayout.isEmpty)
        XCTAssertNil(loaded.shortcut)
        XCTAssertNil(loaded.contextNote)
        XCTAssertNil(loaded.gitStatus)
    }

    // The v4 backfill `UPDATE workspaces SET updated_at =
    // created_at` is unpinned by testPreF15WorkspaceRowLoadsWithDefaults
    // that test inserts its row AFTER migration and relies on
    // load's fallback, so a migration that skipped the backfill
    // would still pass. This test builds a real v3 database (v1+v2+v3
    // statements only, user_version 3) containing a workspace row,
    // runs migrate, and asserts the backfill itself wrote
    // updated_at == created_at. It fails on a migration without the
    // backfill: updated_at stays NULL.
    func testV4BackfillSetsUpdatedAtFromCreatedAt() throws {
        let storage = Storage()
        try storage.open()
        for statement in Storage.v1Statements + Storage.v2Statements + Storage.v3Statements {
            try storage.execute(statement, params: [])
        }
        let versionBefore = try storage.query("PRAGMA user_version;", params: []).first?["user_version"]?.asInt
        XCTAssertEqual(versionBefore, 3, "test setup: the database must be at v3 before migrate()")
        let id = UUID()
        try storage.execute(
            "INSERT INTO workspaces (id, name, apps, folders, note_ids, git_repo, git_branch, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?);",
            params: [.text(id.uuidString), .text("PreF15"), .text("[]"), .text("[]"), .text("[]"),
                     .null, .null, .real(1000)])
        try storage.migrate()
        let rows = try storage.query("SELECT created_at, updated_at FROM workspaces WHERE id = ?;",
                                     params: [.text(id.uuidString)])
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row["updated_at"]?.asTimeInterval, row["created_at"]?.asTimeInterval,
                       "v4 backfill must set updated_at = created_at")
        XCTAssertEqual(row["updated_at"]?.asTimeInterval, 1000)
        let versionAfter = try storage.query("PRAGMA user_version;", params: []).first?["user_version"]?.asInt
        XCTAssertEqual(versionAfter, Storage.latestVersion)
        // And the service sees the backfilled value on load, not
        // just the raw row: updatedAt comes from the migration,
        // not the load fallback.
        let reloaded = WorkspaceService(storage: storage,
                                        settings: SettingsStore(defaults: UserDefaults(suiteName: suite)!),
                                        windows: WindowService())
        let loaded = try XCTUnwrap(reloaded.workspaces.first { $0.id == id })
        XCTAssertEqual(loaded.updatedAt, Date(timeIntervalSince1970: 1000))
    }

    func testWorkspaceDecodesPreF15JSONShape() throws {
        // The backward-compatible decoder (Models.swift): a pre-F15
        // JSON shape without the new keys decodes instead of dropping
        // the workspace. Build the old shape by encoding a full
        // workspace and stripping the keys — the default date
        // strategy is the same on both sides, so no hand-computed
        // reference-date values are needed.
        let (_, service) = try makeService()
        let full = mustCreate(service, name: "Full", contextNote: "ctx",
                              shortcut: HotkeyConflict.Shortcut(option: true, shift: true, key: "8"))
        let encoded = try JSONEncoder().encode(full)
        var dict = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        for key in ["contextNote", "gitStatus", "shortcutEncoded", "widgetIDs", "isBuiltIn", "updatedAt", "windowLayout"] {
            dict.removeValue(forKey: key)
        }
        let stripped = try JSONSerialization.data(withJSONObject: dict)
        let decoded = try JSONDecoder().decode(Workspace.self, from: stripped)
        XCTAssertEqual(decoded.id, full.id)
        XCTAssertEqual(decoded.name, "Full")
        XCTAssertEqual(decoded.widgetIDs, WorkspaceWidget.all.map(\.rawValue))
        XCTAssertFalse(decoded.isBuiltIn)
        XCTAssertEqual(decoded.updatedAt, decoded.createdAt)
        XCTAssertTrue(decoded.windowLayout.isEmpty)
        XCTAssertNil(decoded.shortcut)
    }

    func testRestoreReportsMissingAppsAndFolders() throws {
        let (_, service) = try makeService()
        let workspace = mustCreate(service, name: "Broken",
                                   appBundleIDs: ["com.example.notanapp"],
                                   folders: ["/definitely/not/a/real/folder"])
        let result = service.restore(workspace)
        // A fake bundle ID has no URL, so it is missing, not opened;
        // A missing folder is reported, not opened in Finder.
        XCTAssertEqual(result.missingApps, ["com.example.notanapp"])
        XCTAssertTrue(result.openedApps.isEmpty)
        XCTAssertEqual(result.missingFolders, ["folder"])
        XCTAssertTrue(result.openedFolders.isEmpty)
        XCTAssertTrue(result.summary.contains("not found"))
        // Restore makes the workspace active and records last use.
        XCTAssertEqual(service.activeWorkspace?.id, workspace.id)
        XCTAssertNotNil(service.workspaces.first { $0.id == workspace.id }?.lastUsedAt)
        XCTAssertNotNil(service.lastRestore)
    }



    func testDeleteClearsActiveWorkspace() throws {
        let (_, service) = try makeService()
        let workspace = mustCreate(service, name: "Temp")
        service.setActive(workspace)
        XCTAssertEqual(service.activeWorkspace?.id, workspace.id)
        XCTAssertTrue(service.delete(workspace))
        XCTAssertNil(service.activeWorkspace)
        // Deleting a workspace that no longer exists is false, not a crash.
        XCTAssertFalse(service.delete(workspace))
    }

    func testSetActivePersistsAcrossReload() throws {
        let (storage, service) = try makeService()
        let programming = try XCTUnwrap(service.workspaces.first { $0.name == "Programming" })
        service.setActive(programming)
        let reloaded = WorkspaceService(storage: storage,
                                        settings: SettingsStore(defaults: UserDefaults(suiteName: suite)!),
                                        windows: WindowService())
        XCTAssertEqual(reloaded.activeWorkspace?.id, programming.id)
    }

    // SetActive on the already-active workspace
    // must not fire the change handler again — restoring / re-activating
    // the same workspace is not a switch, and a second workspaceSwitched
    // event would re-fire "on workspace becomes active" recipes and
    // duplicate their notes/tasks. This fails on the pre-fix code (the
    // handler fired twice).
    func testSetActiveSameWorkspaceFiresChangeOnce() throws {
        let (_, service) = try makeService()
        let programming = try XCTUnwrap(service.workspaces.first { $0.name == "Programming" })
        var firedIDs: [UUID?] = []
        service.onActiveWorkspaceChange = { firedIDs.append($0) }
        service.setActive(programming)
        service.setActive(programming)
        XCTAssertEqual(firedIDs, [programming.id],
                       "re-activating the same workspace must not fire a second switch event")
        // A real switch still fires, and deactivation still fires.
        let college = try XCTUnwrap(service.workspaces.first { $0.name == "College" })
        service.setActive(college)
        service.setActive(nil)
        XCTAssertEqual(firedIDs, [programming.id, college.id, nil])
    }

    // A built-in seeded on a later load (partial seed) takes
    // its spec position immediately, not after the customs until
    // the next relaunch.
    func testPartiallySeededBuiltInSortsIntoPlace() throws {
        let (storage, service) = try makeService()
        _ = mustCreate(service, name: "Custom")
        try storage.execute("DELETE FROM workspaces WHERE name = 'Personal';", params: [])
        let reloaded = WorkspaceService(storage: storage,
                                        settings: SettingsStore(defaults: UserDefaults(suiteName: suite)!),
                                        windows: WindowService())
        XCTAssertEqual(reloaded.workspaces.map(\.name),
                       ["College", "Programming", "Personal", "Custom"])
    }

    // Unlinking the repo clears the stored Git snapshot, in
    // memory and on disk — no stale branch for an unlinked repo.
    func testUnlinkRepoClearsGitSnapshot() throws {
        let (storage, service) = try makeService()
        service.gitStatusReader = { _ in GitStatus(branch: "main") }
        let workspace = mustCreate(service, name: "Repo", gitRepoPath: "/tmp")
        XCTAssertTrue(service.applyGitRefresh(workspaceID: workspace.id, repoPath: "/tmp",
                                              status: GitStatus(branch: "main")))
        XCTAssertEqual(service.workspaces.first { $0.id == workspace.id }?.gitBranch, "main")
        let current = try XCTUnwrap(service.workspaces.first { $0.id == workspace.id })
        guard case .success(let unlinked) = service.update(current, name: "Repo", gitRepoPath: nil) else {
            return XCTFail("unlink update must succeed")
        }
        XCTAssertNil(unlinked.gitRepoPath)
        XCTAssertNil(unlinked.gitBranch)
        XCTAssertNil(unlinked.gitStatus)
        let reloaded = WorkspaceService(storage: storage,
                                        settings: SettingsStore(defaults: UserDefaults(suiteName: suite)!),
                                        windows: WindowService())
        XCTAssertNil(reloaded.workspaces.first { $0.id == workspace.id }?.gitBranch)
        XCTAssertNil(reloaded.workspaces.first { $0.id == workspace.id }?.gitStatus)
    }

    // Duplicate widget ids in a stored row are deduped on
    // load, first occurrence wins.
    func testLoadDedupesWidgetIDs() throws {
        let (storage, _) = try makeService()
        try storage.execute("UPDATE workspaces SET widgets = '[\"clock\",\"clock\",\"recent\",\"clock\"]' WHERE name = 'College';",
                            params: [])
        let reloaded = WorkspaceService(storage: storage,
                                        settings: SettingsStore(defaults: UserDefaults(suiteName: suite)!),
                                        windows: WindowService())
        XCTAssertEqual(reloaded.workspaces.first { $0.name == "College" }?.widgetIDs,
                       ["clock", "recent"])
    }

    // The built-in shortcuts pass the same validation a
    // user-picked shortcut gets (modifier present, not reserved),
    // and seeding drops a built-in shortcut another workspace
    // already holds instead of registering a conflict.
    func testBuiltInShortcutsPassValidation() throws {
        for definition in WorkspaceService.builtInDefinitions {
            let shortcut = definition.shortcut
            XCTAssertTrue(shortcut.command || shortcut.option || shortcut.control || shortcut.shift,
                          "\(definition.name) shortcut needs a modifier")
            XCTAssertFalse(HotkeyConflict.reserved.contains { $0.0 == shortcut },
                           "\(definition.name) shortcut must not be macOS-reserved")
        }
        let (storage, _) = try makeService()
        // College missing, but a custom workspace already holds
        // ⌥⇧1: the re-seeded College must come back without it.
        try storage.execute("DELETE FROM workspaces WHERE name = 'College';", params: [])
        try storage.execute(
            "INSERT INTO workspaces (id, name, apps, folders, note_ids, created_at, shortcut) VALUES (?, ?, ?, ?, ?, ?, ?);",
            params: [.text(UUID().uuidString), .text("Holder"), .text("[]"), .text("[]"),
                     .text("[]"), .real(1000), .text("option+shift:1")])
        let reloaded = WorkspaceService(storage: storage,
                                        settings: SettingsStore(defaults: UserDefaults(suiteName: suite)!),
                                        windows: WindowService())
        let college = try XCTUnwrap(reloaded.workspaces.first { $0.name == "College" })
        XCTAssertTrue(college.isBuiltIn)
        XCTAssertNil(college.shortcut)
        XCTAssertTrue(reloaded.saveError?.contains("College") ?? false)
    }

    // / the editor passes Sets as Arrays in arbitrary
    // order. Stored order is canonical, and an unchanged save in
    // A different order is a no-op (no updatedAt bump).
    func testEditorSetOrderSaveIsNoOp() throws {
        let (storage, service) = try makeService()
        let noteA = UUID()
        let noteB = UUID()
        let workspace = mustCreate(service, name: "Ordered",
                                   appBundleIDs: ["com.example.b", "com.example.a"],
                                   noteIDs: [noteB, noteA],
                                   widgetIDs: ["recent", "clock"])
        XCTAssertEqual(workspace.appBundleIDs, ["com.example.a", "com.example.b"])
        XCTAssertEqual(workspace.widgetIDs, ["clock", "recent"])
        XCTAssertEqual(workspace.noteIDs, [noteA, noteB].sorted { $0.uuidString < $1.uuidString })
        try storage.execute("UPDATE workspaces SET updated_at = 1000 WHERE id = ?;",
                            params: [.text(workspace.id.uuidString)])
        let reloaded = WorkspaceService(storage: storage,
                                        settings: SettingsStore(defaults: UserDefaults(suiteName: suite)!),
                                        windows: WindowService())
        let loaded = try XCTUnwrap(reloaded.workspaces.first { $0.id == workspace.id })
        // Same sets, reversed order — what Array(Set) can produce.
        let result = reloaded.update(loaded, name: "Ordered",
                                     appBundleIDs: ["com.example.b", "com.example.a"],
                                     noteIDs: [noteB, noteA],
                                     widgetIDs: ["recent", "clock"])
        guard case .success(let unchanged) = result else {
            return XCTFail("unchanged update must succeed, got \(result)")
        }
        XCTAssertEqual(unchanged.updatedAt, Date(timeIntervalSince1970: 1000))
        XCTAssertEqual(unchanged.appBundleIDs, ["com.example.a", "com.example.b"])
        XCTAssertEqual(unchanged.widgetIDs, ["clock", "recent"])
    }

    // / async enrichment whose inputs changed while it
    // ran is dropped at completion, never written over the edit.
    func testStaleGitAndLayoutEnrichmentDropped() throws {
        let (_, service) = try makeService()
        service.gitStatusReader = { _ in GitStatus(branch: "main") }
        let workspace = mustCreate(service, name: "Stale",
                                   appBundleIDs: ["com.apple.TextEdit"],
                                   gitRepoPath: "/tmp")
        // A Git read for a path that is no longer linked.
        XCTAssertFalse(service.applyGitRefresh(workspaceID: workspace.id, repoPath: "/somewhere/else",
                                               status: GitStatus(branch: "old-branch")))
        XCTAssertNotEqual(service.workspaces.first { $0.id == workspace.id }?.gitBranch, "old-branch")
        // A layout captured for a different app set.
        let staleLayout = ["com.example.other": WindowFrame(x: 999, y: 999, width: 10, height: 10)]
        XCTAssertFalse(service.applyCapturedLayout(workspaceID: workspace.id,
                                                   bundleIDs: ["com.example.other"],
                                                   layout: staleLayout))
        XCTAssertNotEqual(service.workspaces.first { $0.id == workspace.id }?.windowLayout, staleLayout)
        // The matching capture still applies.
        let layout = ["com.apple.TextEdit": WindowFrame(x: 1, y: 2, width: 300, height: 200)]
        XCTAssertTrue(service.applyCapturedLayout(workspaceID: workspace.id,
                                                  bundleIDs: ["com.apple.TextEdit"],
                                                  layout: layout))
        XCTAssertEqual(service.workspaces.first { $0.id == workspace.id }?.windowLayout, layout)
    }

    // / a failed/timed-out Git read keeps the
    // last-known snapshot marked stale; only a path provably no
    // longer a repo clears it.
    func testFailedGitReadKeepsLastKnownSnapshot() throws {
        let (_, service) = try makeService()
        let repo = dir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"),
                                                withIntermediateDirectories: true)
        service.gitStatusReader = { _ in GitStatus(branch: "main") }
        let workspace = mustCreate(service, name: "KeepSnapshot", gitRepoPath: repo.path)
        // Let the create-time refresh land before driving applies.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline
                && service.workspaces.first(where: { $0.id == workspace.id })?.gitStatus != "On main · Clean" {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(service.workspaces.first { $0.id == workspace.id }?.gitStatus, "On main · Clean")
        // Status unread (timeout): same branch keeps the counts,
        // marked stale — and the marker never stacks.
        XCTAssertTrue(service.applyGitRefresh(workspaceID: workspace.id, repoPath: repo.path,
                                              status: GitStatus(branch: "main", statusKnown: false)))
        XCTAssertEqual(service.workspaces.first { $0.id == workspace.id }?.gitStatus,
                       "On main · Clean" + WorkspaceService.gitStaleMarker)
        XCTAssertFalse(service.applyGitRefresh(workspaceID: workspace.id, repoPath: repo.path,
                                               status: GitStatus(branch: "main", statusKnown: false)))
        // HEAD unreadable but.git present: still kept.
        XCTAssertFalse(service.applyGitRefresh(workspaceID: workspace.id, repoPath: repo.path,
                                               status: nil))
        XCTAssertEqual(service.workspaces.first { $0.id == workspace.id }?.gitBranch, "main")
        // .git gone: provably not a repo — cleared.
        try FileManager.default.removeItem(at: repo.appendingPathComponent(".git"))
        XCTAssertTrue(service.applyGitRefresh(workspaceID: workspace.id, repoPath: repo.path,
                                              status: nil))
        XCTAssertNil(service.workspaces.first { $0.id == workspace.id }?.gitBranch)
        XCTAssertNil(service.workspaces.first { $0.id == workspace.id }?.gitStatus)
    }

    // Restore results are keyed by workspace id, and a
    // folder that exists but won't open is reported as a failure,
    // not as missing.
    func testRestoreResultKeyedByWorkspaceIDAndFailedFolders() throws {
        let (_, service) = try makeService()
        let workspace = mustCreate(service, name: "Keyed",
                                   folders: ["/definitely/not/a/real/folder"])
        let result = service.restore(workspace)
        XCTAssertEqual(result.workspaceID, workspace.id)
        XCTAssertEqual(result.missingFolders, ["folder"])
        XCTAssertTrue(result.failedFolders.isEmpty)
        let failed = WorkspaceService.RestoreResult(
            workspaceID: workspace.id, workspaceName: "Keyed", openedApps: [],
            openedAppBundleIDs: [], missingApps: [], failedApps: [], openedFolders: [],
            missingFolders: [], failedFolders: ["Docs"],
            layoutApplied: 0, layoutSkipped: 0, layoutNotAttempted: nil)
        XCTAssertTrue(failed.summary.contains("Couldn’t open 1 folder: Docs."))
        XCTAssertFalse(failed.summary.contains("no longer there"))
    }

    // / reset-to-defaults clears the active workspace
    // in the service too (the AppState.resetSettings sequence),
    // and the switch handler fires for the change to none.
    func testResetClearsActiveWorkspace() throws {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        let settings = SettingsStore(defaults: UserDefaults(suiteName: suite)!)
        let service = WorkspaceService(storage: storage, settings: settings, windows: WindowService())
        let programming = try XCTUnwrap(service.workspaces.first { $0.name == "Programming" })
        service.setActive(programming)
        XCTAssertEqual(service.activeWorkspace?.id, programming.id)
        var fired: [UUID?] = []
        service.onActiveWorkspaceChange = { fired.append($0) }
        settings.resetToDefaults()
        service.syncActiveFromSettings()
        XCTAssertNil(settings.activeWorkspaceID)
        XCTAssertNil(service.activeWorkspace)
        XCTAssertEqual(fired, [nil])
    }

    // Editing the active workspace refreshes the published copy
    // the dashboard reads (name/widgets), not just the list row.
    func testActiveWorkspaceCopyRefreshesOnEdit() throws {
        let (_, service) = try makeService()
        let programming = try XCTUnwrap(service.workspaces.first { $0.name == "Programming" })
        service.setActive(programming)
        guard case .success = service.update(programming, name: "Programming 2",
                                             widgetIDs: ["focus"]) else {
            return XCTFail("editing the active workspace must succeed")
        }
        XCTAssertEqual(service.activeWorkspace?.name, "Programming 2")
        XCTAssertEqual(service.activeWorkspace?.widgetIDs, ["focus"])
    }
}

private extension Result where Success == Workspace, Failure == WorkspaceService.WorkspaceSaveError {
    /// The failure, if the call was rejected — so tests can assert on
    /// the exact reason instead of only "it failed" (same helper as
    /// the SnippetsService one above).
    var failure: WorkspaceService.WorkspaceSaveError? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

// MARK: - Automation recipes
final class AutomationServiceTests: XCTestCase {
    private var dir: URL!
    private var suite: String!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        Storage.testDirectory = dir
        suite = "com.notchdesk.tests.\(UUID().uuidString)"
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        Storage.testDirectory = nil
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func makeService() throws -> (Storage, AutomationService) {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        // The service persists its once-per-day fired keys in
        // UserDefaults — tests pass the per-test suite so a test run
        // never writes fired keys into the runner's real defaults, and
        // two services built by makeService in one test share the
        // suite (the restart simulation in
        // testTimeTriggerDoesNotFireTwiceAfterRestart).
        let service = AutomationService(storage: storage, defaults: UserDefaults(suiteName: suite)!)
        // The stub executor: tests assert the service's behaviour and
        // history, not the real services (those are wired in AppState).
        service.actionExecutor = { _ in .succeeded("stub ok") }
        return (storage, service)
    }

    /// Creates, failing the test with the service's reason when the
    /// service refuses — so a rejection is a test failure, not a crash.
    private func mustCreate(_ service: AutomationService, name: String,
                            triggers: [AutomationRules.Trigger] = [.manual],
                            actions: [AutomationRules.Action] = [.startFocus]) -> AutomationRecipe {
        let result = service.create(name: name, triggers: triggers, actions: actions)
        guard case .success(let recipe) = result else {
            XCTFail("create failed: \(result)")
            return AutomationRecipe(name: "test failure placeholder", triggers: [.manual], actions: [.startFocus])
        }
        return recipe
    }

    // MARK: Tables and schema version (v5 added by, v6 by)

    func testAutomationTablesExistAndUserVersionIsSix() throws {
        let (storage, _) = try makeService()
        let rows = try storage.query("SELECT name FROM sqlite_master WHERE type='table';", params: [])
        let names = rows.compactMap { $0["name"]?.asText }
        XCTAssertTrue(names.contains("automation_recipes"), "v2 table must exist")
        XCTAssertTrue(names.contains("automation_runs"), "v2 table must exist")
        XCTAssertTrue(names.contains("app_notifications"), "v2 table must exist")
        // Added no migration (tables from v2); added v5
        // (automation_runs.source); added v6 (tasks.trashed_at).
        // A future migration must bump this number.
        let version = try storage.query("PRAGMA user_version;", params: []).first?["user_version"]?.asInt
        XCTAssertEqual(version, 6)
        let runColumns = try storage.query("PRAGMA table_info(automation_runs);", params: [])
        XCTAssertTrue(runColumns.contains { $0["name"]?.asText == "source" },
                      "missing column: automation_runs.source")
    }

    // MARK: CRUD

    func testCreateUpdateDeleteRoundTripPersistsAcrossReload() throws {
        let (storage, service) = try makeService()
        let recipe = mustCreate(service, name: "Morning")
        XCTAssertEqual(service.recipes.count, 1)
        let updated = service.update(recipe, name: "Morning v2", isEnabled: false,
                                     triggers: [.focusStarted], actions: [.createNote(text: "Standup")])
        guard case .success(let edited) = updated else {
            return XCTFail("update failed: \(updated)")
        }
        XCTAssertEqual(edited.name, "Morning v2")
        XCTAssertFalse(edited.isEnabled)
        // A no-op update is a success that changes nothing.
        let noop = service.update(edited, name: "Morning v2", isEnabled: false,
                                  triggers: [.focusStarted], actions: [.createNote(text: "Standup")])
        XCTAssertNil(noop.failure)
        // Reload from a fresh service on the same database.
        let reloaded = AutomationService(storage: storage)
        XCTAssertEqual(reloaded.recipes.count, 1)
        XCTAssertEqual(reloaded.recipes.first?.name, "Morning v2")
        XCTAssertFalse(reloaded.recipes.first?.isEnabled ?? true)
        XCTAssertTrue(reloaded.delete(edited))
        XCTAssertTrue(reloaded.recipes.isEmpty)
        XCTAssertFalse(reloaded.delete(edited))
        let reloadedAgain = AutomationService(storage: storage)
        XCTAssertTrue(reloadedAgain.recipes.isEmpty)
    }


    func testDuplicateNameRejectedCaseInsensitively() throws {
        let (_, service) = try makeService()
        _ = mustCreate(service, name: "Morning")
        let duplicate = service.create(name: "  morning  ", triggers: [.manual], actions: [.startFocus])
        guard case .failure(let error) = duplicate else {
            return XCTFail("duplicate name must be rejected, got \(duplicate)")
        }
        XCTAssertEqual(error, .duplicateName("morning"))
        // Renaming a different recipe onto an existing name is the
        // same rejection.
        let other = mustCreate(service, name: "Evening")
        let renamed = service.update(other, name: "MORNING", isEnabled: true,
                                     triggers: [.manual], actions: [.startFocus])
        XCTAssertNotNil(renamed.failure)
    }

    func testValidationRejected() throws {
        let (_, service) = try makeService()
        // Result has no isFailure property: use the.failure helper
        // (defined below) instead.
        XCTAssertNotNil(service.create(name: "", triggers: [.manual], actions: [.startFocus]).failure)
        XCTAssertNotNil(service.create(name: "OK", triggers: [], actions: [.startFocus]).failure)
        XCTAssertNotNil(service.create(name: "OK", triggers: [.manual], actions: []).failure)
        XCTAssertNotNil(service.create(name: "OK", triggers: [.manual], actions: [.createNote(text: "  ")]).failure)
    }

    func testCorruptRowIsCountedNotLoaded() throws {
        let (storage, _) = try makeService()
        try storage.execute(
            "INSERT INTO automation_recipes (id, name, is_enabled, triggers, actions, created_at) VALUES (?, ?, 1, ?, ?, ?);",
            params: [.text(UUID().uuidString), .text("Broken"),
                     .text(#"[{"kind":"teleport"}]"#), .text(#"[{"kind":"startFocus"}]"#),
                     .real(Date().timeIntervalSince1970)])
        let reloaded = AutomationService(storage: storage)
        XCTAssertEqual(reloaded.corruptRecipeCount, 1)
        XCTAssertTrue(reloaded.recipes.isEmpty, "the corrupt row must not load as a recipe")
        XCTAssertFalse(reloaded.loadFailed)
    }

    // MARK: Running

    func testManualRunViaStubExecutorRecordsHistory() throws {
        let (_, service) = try makeService()
        let recipe = mustCreate(service, name: "Morning")
        let outcome = service.run(recipe, source: .manual)
        guard case .completed(let run) = outcome else {
            return XCTFail("manual run must complete, got \(outcome)")
        }
        XCTAssertEqual(run.status, .succeeded)
        // The detail is per-action lines ("• Start a focus session:
        // Stub ok"), not the raw executor message.
        XCTAssertTrue(run.detail?.contains("stub ok") ?? false)
        XCTAssertEqual(service.runs.count, 1)
        let stored = try XCTUnwrap(service.recipes.first { $0.id == recipe.id })
        XCTAssertEqual(stored.runCount, 1)
        XCTAssertNotNil(stored.lastRunAt)
        // Reload: the run history survives.
        let (_, reloaded) = try makeService()
        XCTAssertEqual(reloaded.runs.count, 1)
        XCTAssertEqual(reloaded.runs.first?.status, .succeeded)
    }

    func testFailingActionRecordsFailedRunWithDetail() throws {
        let (_, service) = try makeService()
        service.actionExecutor = { _ in .failed("app is not installed") }
        let recipe = mustCreate(service, name: "Open missing app")
        let outcome = service.run(recipe, source: .manual)
        guard case .completed(let run) = outcome else {
            return XCTFail("failing run must still complete, got \(outcome)")
        }
        XCTAssertEqual(run.status, .failed)
        XCTAssertTrue(run.detail?.contains("app is not installed") ?? false)
    }

    func testDestructiveManualRunNeedsConfirmationThenRuns() throws {
        let (_, service) = try makeService()
        let recipe = mustCreate(service, name: "Wipe", actions: [.clearClipboard])
        // RunOutcome is not Equatable, so match the case instead of ==.
        guard case .needsConfirmation = service.run(recipe, source: .manual) else {
            return XCTFail("unconfirmed destructive run must ask first")
        }
        XCTAssertTrue(service.runs.isEmpty, "an unconfirmed run must not be recorded as a run")
        guard case .completed(let run) = service.run(recipe, source: .manual, confirmed: true) else {
            return XCTFail("confirmed run must complete")
        }
        XCTAssertEqual(run.status, .succeeded)
        XCTAssertEqual(service.runs.count, 1)
    }

    func testDestructiveAutomaticRunIsBlockedNotConfirmed() throws {
        let (_, service) = try makeService()
        let recipe = mustCreate(service, name: "Wipe", triggers: [.focusStarted], actions: [.clearClipboard])
        // The automatic destructive block returns.completed with a
        // CANCELLED run (not.blocked): the block IS the recorded
        // outcome, so the user can see the recipe tried to run and
        // why it did not.
        let outcome = service.run(recipe, source: .automatic)
        guard case .completed(let run) = outcome else {
            return XCTFail("automatic destructive run must complete as cancelled, got \(outcome)")
        }
        XCTAssertEqual(run.status, .cancelled)
        XCTAssertTrue(run.detail?.contains("never runs on its own") ?? false)
        XCTAssertEqual(service.runs.count, 1)
    }

    func testRecipesAreUnlimited() throws {
        let (_, service) = try makeService()
        for i in 0..<10 {
            _ = mustCreate(service, name: "Recipe \(i)")
        }
        XCTAssertEqual(service.recipes.count, 10)
    }

    func testAutomaticRunsAreUnlimited() throws {
        let (_, service) = try makeService()
        let recipe = mustCreate(service, name: "Focus start", triggers: [.focusStarted], actions: [.startFocus])
        for _ in 0..<5 {
            let outcome = service.run(recipe, source: .automatic)
            guard case .completed(let run) = outcome else {
                return XCTFail("automatic run must complete, got \(outcome)")
            }
            XCTAssertEqual(run.status, .succeeded)
        }
        XCTAssertEqual(service.automaticRunsUsedThisMonth(), 5)
    }

    // A cancelled automatic run must not write one history row per
    // trigger event — the 200-row cap would evict genuine history.
    // At most one cancelled row per recipe per day per reason.
    func testCancelledAutomaticRunWritesOneRowPerDayPerReason() throws {
        let (storage, service) = try makeService()
        let destructive = mustCreate(service, name: "Wipe", triggers: [.focusStarted], actions: [.clearClipboard])
        for _ in 0..<3 {
            guard case .completed(let run) = service.run(destructive, source: .automatic) else {
                return XCTFail("a destructive automatic run must complete as cancelled")
            }
            XCTAssertEqual(run.status, .cancelled)
        }
        XCTAssertEqual(service.runs.count, 1,
                       "three identical destructive blocks in one day must leave one row")
        let rows = try storage.query("SELECT id FROM automation_runs WHERE status = 'cancelled';")
        XCTAssertEqual(rows.count, 1, "and only one row on disk")
        // A genuine run is unaffected by the dedup.
        guard case .completed = service.run(destructive, source: .manual) else {
            return XCTFail("manual run must work")
        }
        XCTAssertEqual(service.runs.count, 2, "a manual run after the block adds its own row")
    }

    func testPausedRecipeDoesNotRun() throws {
        let (_, service) = try makeService()
        let recipe = mustCreate(service, name: "Paused", triggers: [.focusStarted], actions: [.startFocus])
        XCTAssertTrue(service.setEnabled(recipe, enabled: false))
        service.handle(event: .focusStarted)
        XCTAssertTrue(service.runs.isEmpty)
    }

    func testNilExecutorBlocksRunHonestly() throws {
        let (_, service) = try makeService()
        service.actionExecutor = nil
        let recipe = mustCreate(service, name: "No executor")
        let outcome = service.run(recipe, source: .manual)
        guard case .blocked(let reason) = outcome else {
            return XCTFail("a run with no executor must be blocked, got \(outcome)")
        }
        XCTAssertFalse(reason.isEmpty)
        XCTAssertTrue(service.runs.isEmpty, "a blocked run with no executor records nothing")
    }

    // MARK: Trigger dispatch

    func testHandleDispatchesOnlyEnabledMatchingRecipes() throws {
        let (_, service) = try makeService()
        _ = mustCreate(service, name: "On focus", triggers: [.focusStarted], actions: [.startFocus])
        _ = mustCreate(service, name: "On app", triggers: [.appLaunched(bundleID: "com.apple.TextEdit")],
                       actions: [.startFocus])
        service.handle(event: .focusEnded)
        XCTAssertTrue(service.runs.isEmpty, "focusEnded must not fire a focusStarted recipe")
        service.handle(event: .focusStarted)
        XCTAssertEqual(service.runs.count, 1, "only the focusStarted recipe fires")
        service.handle(event: .appLaunched(bundleID: "com.apple.Safari"))
        XCTAssertEqual(service.runs.count, 1, "a different app must not fire the TextEdit recipe")
        service.handle(event: .appLaunched(bundleID: "com.apple.TextEdit"))
        XCTAssertEqual(service.runs.count, 2)
    }

    // An event arriving while a run executes
    // is queued and drained after it — it used to be dropped, so
    // its recipes never fired. A recipe whose own action fires
    // its trigger runs once per chain, never forever.
    func testEventsDuringRunAreQueuedNotDropped() throws {
        let (_, service) = try makeService()
        let first = mustCreate(service, name: "First", triggers: [.focusStarted],
                               actions: [.startFocus])
        let second = mustCreate(service, name: "Second", triggers: [.focusEnded],
                                actions: [.startFocus])
        // While "First" executes, its action fires focusEnded
        // (re-entrant handle, as openWorkspace → workspaceSwitched
        // does in the real wiring) and also re-fires focusStarted
        // (self-trigger). Both queue.
        var fired = false
        service.actionExecutor = { [weak service] _ in
            if !fired {
                fired = true
                service?.handle(event: .focusEnded)
                service?.handle(event: .focusStarted)
            }
            return .succeeded("stub ok")
        }
        service.handle(event: .focusStarted)
        // First ran once (self-trigger blocked by the chain),
        // second ran once from the queued focusEnded.
        XCTAssertEqual(service.runs.filter { $0.recipeID == first.id }.count, 1,
                       "a recipe must not trigger itself forever")
        XCTAssertEqual(service.runs.filter { $0.recipeID == second.id }.count, 1,
                       "an event during a run must queue and fire after it, not drop")
        // A later genuine event fires again — the chain resets.
        service.handle(event: .focusEnded)
        XCTAssertEqual(service.runs.filter { $0.recipeID == second.id }.count, 2)
    }

    func testTimeTriggerFiresOncePerDay() throws {
        let (_, service) = try makeService()
        let calendar = Calendar.current
        let now = calendar.date(bySettingHour: 9, minute: 1, second: 0, of: Date())!
        _ = mustCreate(service, name: "Nine o'clock",
                       triggers: [.timeOfDay(hour: 9, minute: 0, weekdays: nil)], actions: [.startFocus])
        service.checkTimeTriggers(now: now)
        XCTAssertEqual(service.runs.count, 1)
        // Same morning again: the recipe must not fire twice.
        service.checkTimeTriggers(now: now)
        service.checkTimeTriggers(now: calendar.date(byAdding: .minute, value: 2, to: now)!)
        XCTAssertEqual(service.runs.count, 1)
        // A different day fires again.
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)!
        service.checkTimeTriggers(now: tomorrow)
        XCTAssertEqual(service.runs.count, 2)
    }

    // The once-per-day guard must survive a
    // restart inside the grace window. Fire at 09:01, build a fresh
    // service on the same database AND the same UserDefaults suite
    // (makeService shares both), poll again at 09:03 — the recipe
    // must not fire a second time the same day. This fails on the
    // pre-fix code (the guard was in-memory only, so the fresh
    // service fired again).
    func testTimeTriggerDoesNotFireTwiceAfterRestart() throws {
        let (_, service) = try makeService()
        let calendar = Calendar.current
        let now = calendar.date(bySettingHour: 9, minute: 1, second: 0, of: Date())!
        _ = mustCreate(service, name: "Nine o'clock",
                       triggers: [.timeOfDay(hour: 9, minute: 0, weekdays: nil)], actions: [.startFocus])
        service.checkTimeTriggers(now: now)
        XCTAssertEqual(service.runs.count, 1)
        // Simulate a restart: a fresh service on the same database and
        // the same UserDefaults suite (makeService shares both).
        let (_, restarted) = try makeService()
        XCTAssertEqual(restarted.recipes.count, 1)
        restarted.checkTimeTriggers(now: calendar.date(byAdding: .minute, value: 2, to: now)!)
        XCTAssertEqual(restarted.runs.count, 1,
                       "restart inside the grace window must not fire the recipe twice in one day")
    }

    // A 23:59 trigger polled at 00:01 the next
    // day must still fire — the old code built the trigger date from
    // the poll day, so the delta was negative and the recipe was lost
    // for the day. This fails on the pre-fix code (no catch-up
    // existed). Separate test from the sleep case: two services in
    // one test share the test database, so one's run would leak into
    // the other's history count.
    func testTimeTriggerCatchesUpAcrossMidnight() throws {
        let (_, service) = try makeService()
        let calendar = Calendar.current
        _ = mustCreate(service, name: "Late night",
                       triggers: [.timeOfDay(hour: 23, minute: 59, weekdays: nil)], actions: [.startFocus])
        let beforeMidnight = calendar.date(bySettingHour: 23, minute: 58, second: 0, of: Date())!
        service.checkTimeTriggers(now: beforeMidnight)
        XCTAssertEqual(service.runs.count, 0, "23:59 has not happened yet")
        service.checkTimeTriggers(now: calendar.date(byAdding: .minute, value: 3, to: beforeMidnight)!)
        XCTAssertEqual(service.runs.count, 1, "23:59 trigger must fire at 00:01 the next day")
    }

    // A Mac asleep across the trigger time must
    // catch up within 60 minutes of it. Last poll 09:55, next poll
    // 10:20, trigger at 10:00 — the 5-minute grace has closed, but
    // the bounded catch-up still fires it. This fails on the pre-fix
    // code (no catch-up existed).
    func testTimeTriggerCatchesUpAfterSleep() throws {
        let (_, service) = try makeService()
        let calendar = Calendar.current
        _ = mustCreate(service, name: "Ten o'clock",
                       triggers: [.timeOfDay(hour: 10, minute: 0, weekdays: nil)], actions: [.startFocus])
        let beforeSleep = calendar.date(bySettingHour: 9, minute: 55, second: 0, of: Date())!
        service.checkTimeTriggers(now: beforeSleep)
        XCTAssertEqual(service.runs.count, 0, "10:00 has not happened yet")
        service.checkTimeTriggers(now: calendar.date(byAdding: .minute, value: 25, to: beforeSleep)!)
        XCTAssertEqual(service.runs.count, 1, "a trigger 20 minutes past must catch up after sleep")
    }

    // Bound: a gap over 60 minutes does NOT catch up — a
    // trigger whose time passed hours ago waits for tomorrow, as the
    // class header promises. Poll at 09:00, then at 10:30 for a 10:00
    // trigger: neither the 5-minute grace nor the catch-up applies.
    func testTimeTriggerDoesNotCatchUpAfterLongGap() throws {
        let (_, service) = try makeService()
        let calendar = Calendar.current
        _ = mustCreate(service, name: "Ten o'clock",
                       triggers: [.timeOfDay(hour: 10, minute: 0, weekdays: nil)], actions: [.startFocus])
        let morning = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: Date())!
        service.checkTimeTriggers(now: morning)
        service.checkTimeTriggers(now: calendar.date(byAdding: .minute, value: 90, to: morning)!)
        XCTAssertEqual(service.runs.count, 0,
                       "a 10:00 trigger must not fire at 10:30 after a 90-minute gap")
    }

    // A run blocked by a nil executor must not
    // consume the trigger for the day. Poll with no executor (blocked,
    // nothing recorded), restore the executor, poll again — the recipe
    // must fire once. Fails on the pre-fix code (the trigger was marked
    // fired before run, so the second poll skipped it).
    func testNilExecutorDoesNotConsumeTimeTriggerForTheDay() throws {
        let (_, service) = try makeService()
        let calendar = Calendar.current
        _ = mustCreate(service, name: "Nine o'clock",
                       triggers: [.timeOfDay(hour: 9, minute: 0, weekdays: nil)], actions: [.startFocus])
        let now = calendar.date(bySettingHour: 9, minute: 1, second: 0, of: Date())!
        service.actionExecutor = nil
        service.checkTimeTriggers(now: now)
        XCTAssertEqual(service.runs.count, 0, "a blocked run records nothing")
        service.actionExecutor = { _ in .succeeded("stub ok") }
        service.checkTimeTriggers(now: calendar.date(byAdding: .minute, value: 2, to: now)!)
        XCTAssertEqual(service.runs.count, 1,
                       "restoring the executor must let the trigger fire — it was never marked")
    }

    // The once-per-day key must
    // survive a trigger reorder. Fire, swap the recipe's trigger order,
    // poll again the same day — the time trigger must not fire twice.
    // (The key is the trigger's content, not its index — F16-B9 — and
    // now persists that key, so the reorder case matters across
    // restarts too.) Fails on index-keyed code.
    func testTimeTriggerOncePerDaySurvivesReorder() throws {
        let (_, service) = try makeService()
        let calendar = Calendar.current
        let recipe = mustCreate(service, name: "Morning",
                                triggers: [.timeOfDay(hour: 9, minute: 0, weekdays: nil), .focusStarted],
                                actions: [.startFocus])
        let now = calendar.date(bySettingHour: 9, minute: 1, second: 0, of: Date())!
        service.checkTimeTriggers(now: now)
        XCTAssertEqual(service.runs.count, 1)
        // Reorder the triggers (time trigger moves to second place).
        let reordered = service.update(recipe, name: "Morning", isEnabled: true,
                                       triggers: [.focusStarted, .timeOfDay(hour: 9, minute: 0, weekdays: nil)],
                                       actions: [.startFocus])
        guard case .success = reordered else {
            return XCTFail("reorder update failed: \(reordered)")
        }
        service.checkTimeTriggers(now: calendar.date(byAdding: .minute, value: 2, to: now)!)
        XCTAssertEqual(service.runs.count, 1,
                       "reordering triggers must not let a fired time trigger fire again")
    }

    func testDeleteCascadesRunHistory() throws {
        let (storage, service) = try makeService()
        let recipe = mustCreate(service, name: "Doomed")
        _ = service.run(recipe, source: .manual)
        XCTAssertEqual(service.runs.count, 1)
        XCTAssertTrue(service.delete(recipe))
        XCTAssertTrue(service.runs.isEmpty)
        let reloaded = AutomationService(storage: storage)
        XCTAssertTrue(reloaded.runs.isEmpty, "history must not survive its recipe")
    }

    // A run interrupted by a crash or force-quit
    // stays `.running` in SQLite; on load it must be reconciled to
    // `.failed` with an "Interrupted" reason, in both the database and
    // the in-memory list. This fails on the pre-fix code (loadRuns
    // loaded the row as-is, so the panel showed "is running" forever).
    func testInterruptedRunIsReconciledOnLoad() throws {
        let (storage, _) = try makeService()
        try storage.execute(
            "INSERT INTO automation_runs (id, recipe_id, started_at, finished_at, status, detail) VALUES (?, ?, ?, ?, ?, ?);",
            params: [.text(UUID().uuidString), .text(UUID().uuidString),
                     .real(Date().timeIntervalSince1970), .null, .text("running"), .null])
        let reloaded = AutomationService(storage: storage, defaults: UserDefaults(suiteName: suite)!)
        XCTAssertEqual(reloaded.runs.count, 1)
        XCTAssertEqual(reloaded.runs.first?.status, .failed)
        XCTAssertTrue(reloaded.runs.first?.detail?.contains("Interrupted") ?? false)
        XCTAssertNotNil(reloaded.runs.first?.finishedAt)
        // And the database row itself was rewritten, not just the
        // memory: a second reload must still see it as failed, never
        // running again.
        let reloadedAgain = AutomationService(storage: storage, defaults: UserDefaults(suiteName: suite)!)
        XCTAssertEqual(reloadedAgain.runs.first?.status, .failed)
    }

    // The installed-app check the editor warns
    // with — a bundle ID no app has must read false, so the warning
    // fires; a stock app must read true. (The warning UI itself needs
    // A UI-test host; this pins the check it relies on.)
    func testIsInstalledAppChecksExistence() throws {
        let (_, service) = try makeService()
        XCTAssertTrue(service.isInstalledApp(bundleID: "com.apple.TextEdit"),
                      "TextEdit ships with macOS — the check must find it")
        XCTAssertFalse(service.isInstalledApp(bundleID: "com.example.does.not.exist"))
        XCTAssertFalse(service.isInstalledApp(bundleID: ""))
        XCTAssertFalse(service.isInstalledApp(bundleID: "   "))
    }

    // A cancelled run is still an attempt — the
    // recipe row's lastRunAt must be set by it, so the list stops
    // saying "Never run" for a recipe whose history shows the blocks.
    // RunCount is NOT bumped (it counts executed runs). Fails on the
    // pre-fix code (recordRun never touched the recipe row).
    func testCancelledRunUpdatesRecipeLastRunAt() throws {
        let (_, service) = try makeService()
        let recipe = mustCreate(service, name: "Wipe", triggers: [.focusStarted], actions: [.clearClipboard])
        XCTAssertNil(service.recipes.first { $0.id == recipe.id }?.lastRunAt)
        let outcome = service.run(recipe, source: .automatic)
        guard case .completed(let run) = outcome else {
            return XCTFail("automatic destructive run must complete as cancelled, got \(outcome)")
        }
        XCTAssertEqual(run.status, .cancelled)
        let stored = try XCTUnwrap(service.recipes.first { $0.id == recipe.id })
        XCTAssertNotNil(stored.lastRunAt, "a cancelled run must still stamp lastRunAt")
        XCTAssertEqual(stored.runCount, 0, "a cancelled run never executed, so runCount stays 0")
        // And it persists: a fresh service reads the same lastRunAt.
        let (_, reloaded) = try makeService()
        XCTAssertNotNil(reloaded.recipes.first { $0.id == recipe.id }?.lastRunAt)
    }

    // If the run row cannot be saved, the recipe
    // must not run and then report success while the history shows
    // nothing. Sabotage the database (drop the runs table) so the
    // insert fails, then run: the outcome must be a failed run saying
    // the history could not be saved, and no action may have run.
    // This fails on the pre-fix code (the run executed, reported
    // success, and the history showed nothing). The finish-retry half
    // of has no test: it cannot be reached without injecting a
    // failing store.
    func testRunFailsHonestlyWhenHistoryCannotBeSaved() throws {
        let (storage, service) = try makeService()
        var executed = false
        service.actionExecutor = { _ in executed = true; return .succeeded("stub ok") }
        let recipe = mustCreate(service, name: "Doomed history")
        try storage.execute("DROP TABLE automation_runs;", params: [])
        let outcome = service.run(recipe, source: .manual)
        guard case .completed(let run) = outcome else {
            return XCTFail("run must complete as a failed run, got \(outcome)")
        }
        XCTAssertEqual(run.status, .failed)
        XCTAssertTrue(run.detail?.contains("Could not save the run history") ?? false)
        XCTAssertFalse(executed, "no action may run when its history row cannot be saved")
        XCTAssertTrue(service.runs.isEmpty, "a run with no saved row must not appear in history")
        XCTAssertNotNil(service.saveError)
    }

    // When the count query fails the service must
    // return nil, never 0 — 0 would let the panel claim "0 of 100"
    // While enforcement blocks every automatic run. Drop the runs table
    // so the COUNT fails. The panel label itself ("couldn't load the
    // count") needs a UI-test host — Mac/manual check only, same class
    // as /.
    func testAutomaticRunsUsedReturnsNilWhenCountFails() throws {
        let (storage, service) = try makeService()
        try storage.execute("DROP TABLE automation_runs;", params: [])
        XCTAssertNil(service.automaticRunsUsedThisMonth(),
                     "a failed count must be nil, not 0 — the panel must say it could not load the count")
    }

    // The monthly automatic-run count counts automatic runs only;
    // manual runs must never move the counter.
    func testManualRunsDoNotCountAsAutomatic() throws {
        let (storage, service) = try makeService()
        let recipe = mustCreate(service, name: "Cap check")
        XCTAssertEqual(service.automaticRunsUsedThisMonth(), 0)
        _ = service.run(recipe, source: .manual)
        _ = service.run(recipe, source: .manual)
        XCTAssertEqual(service.runs.count, 2)
        XCTAssertTrue(service.runs.allSatisfy { $0.source == .manual },
                      "manual runs must record their source")
        XCTAssertEqual(service.automaticRunsUsedThisMonth(), 0,
                       "manual runs must not count as automatic")
        _ = service.run(recipe, source: .automatic)
        XCTAssertEqual(service.runs.first?.source, .automatic)
        XCTAssertEqual(service.automaticRunsUsedThisMonth(), 1,
                       "an executed automatic run counts exactly once")
        // The source survives a reload (it is stored, not in-memory).
        let reloaded = AutomationService(storage: storage, defaults: UserDefaults(suiteName: suite)!)
        XCTAssertEqual(reloaded.automaticRunsUsedThisMonth(), 1)
        XCTAssertEqual(reloaded.runs.filter { $0.source == .manual }.count, 2)
    }
}

private extension Result where Success == AutomationRecipe, Failure == AutomationService.AutomationSaveError {
    /// The failure, if the call was rejected — so tests can assert on
    /// the exact reason instead of only "it failed".
    var failure: AutomationService.AutomationSaveError? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

// MARK: - Calendar
// The fake store holds events in memory and answers from them: it
// deliberately does NOT pre-filter by date (it returns everything),
// so the service's own window/past/sort/cap filtering is what the
// tests prove. The fake's save never touches the real Calendar
// database — no event is ever written to the user's real calendar
// by these tests.
@MainActor
final class CalendarServiceTests: XCTestCase {
    private final class FakeCalendarStore: CalendarStore {
        var status: EKAuthorizationStatus = .fullAccess
        var grantOnRequest = true
        var requestCalls = 0
        var storedEvents: [EKEvent] = []
        var calendarsToReturn: [EKCalendar] = []
        var defaultCalendar: EKCalendar?
        var savedEvents: [EKEvent] = []
        var removedEvents: [EKEvent] = []
        /// Only used to mint EKEvent objects; never asked to save or
        /// read a real calendar.
        let backing = EKEventStore()

        func authorizationStatus() -> EKAuthorizationStatus { status }

        func requestFullAccess(completion: @escaping (Bool, Error?) -> Void) {
            requestCalls += 1
            if grantOnRequest { status = .fullAccess }
            completion(grantOnRequest, nil)
        }

        func calendars(for entityType: EKEntityType) -> [EKCalendar] { calendarsToReturn }

        func predicateForEvents(withStart start: Date, end: Date, calendars: [EKCalendar]?) -> NSPredicate {
            // The fake does not filter: the service must.
            NSPredicate(value: true)
        }

        func events(matching predicate: NSPredicate) -> [EKEvent] { storedEvents }

        var defaultCalendarForNewEvents: EKCalendar? { defaultCalendar }

        func save(_ event: EKEvent, span: EKSpan) throws {
            savedEvents.append(event)
            if !storedEvents.contains(where: { $0 === event }) { storedEvents.append(event) }
        }

        func remove(_ event: EKEvent, span: EKSpan) throws {
            removedEvents.append(event)
            storedEvents.removeAll { $0 === event }
        }

        func makeEvent() -> EKEvent { EKEvent(eventStore: backing) }
    }

    private func makeEKEvent(store: EKEventStore, title: String, start: Date, end: Date,
                             isAllDay: Bool = false, location: String? = nil,
                             notes: String? = nil, url: URL? = nil,
                             alarmOffsets: [TimeInterval] = []) -> EKEvent {
        let event = EKEvent(eventStore: store)
        event.title = title
        event.startDate = start
        event.endDate = end
        event.isAllDay = isAllDay
        event.location = location
        event.notes = notes
        event.url = url
        event.alarms = alarmOffsets.map { EKAlarm(relativeOffset: $0) }
        return event
    }

    private func makeService(status: EKAuthorizationStatus = .fullAccess,
                             events: [EKEvent] = []) -> (FakeCalendarStore, CalendarService) {
        let store = FakeCalendarStore()
        store.status = status
        store.storedEvents = events
        let service = CalendarService(store: store)
        return (store, service)
    }

    // MARK: Access state

    func testStateMapping() {
        XCTAssertEqual(CalendarService.state(for: .notDetermined), .notAsked)
        XCTAssertEqual(CalendarService.state(for: .fullAccess), .granted)
        // Write-only is NOT granted for reading: a service that
        // claimed it could list events on a write-only grant would
        // show an empty agenda as if there were no meetings.
        XCTAssertEqual(CalendarService.state(for: .writeOnly), .writeOnly)
        XCTAssertEqual(CalendarService.state(for: .denied), .denied)
        XCTAssertEqual(CalendarService.state(for: .restricted), .denied)
    }

    func testWriteOnlyAndDeniedShowNoEvents() {
        let (_, writeOnly) = makeService(status: .writeOnly, events: [
            makeEKEvent(store: EKEventStore(), title: "Hidden", start: Date().addingTimeInterval(3600),
                        end: Date().addingTimeInterval(7200))])
        XCTAssertEqual(writeOnly.accessState, .writeOnly)
        XCTAssertTrue(writeOnly.events.isEmpty, "write-only must never list events it cannot read")

        let (_, denied) = makeService(status: .denied)
        XCTAssertEqual(denied.accessState, .denied)
        XCTAssertTrue(denied.events.isEmpty)
    }

    func testRequestAccessOnlyPromptsWhenNotDetermined() async {
        // After a denial macOS will not show the prompt again, so
        // asking again would silently do nothing — the service must
        // not even call request, it just re-reads the state.
        let (deniedStore, denied) = makeService(status: .denied)
        denied.requestAccess()
        XCTAssertEqual(deniedStore.requestCalls, 0, "must not re-prompt after a denial")
        XCTAssertEqual(denied.accessState, .denied)

        let (store, service) = makeService(status: .notDetermined)
        service.requestAccess()
        XCTAssertEqual(store.requestCalls, 1)
        // The grant lands in a main-actor Task (the real store calls
        // its completion on an arbitrary queue), so it is not visible
        // synchronously. Wait for it with a bounded deadline instead
        // of a fixed number of yields: 20 yields is not
        // enough on a loaded runner, and the test would go red for
        // scheduling reasons, not for a product bug. Sleeping
        // suspends the main actor, so the grant Task gets to run.
        let deadline = Date().addingTimeInterval(5)
        while service.accessState != .granted && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(service.accessState, .granted, "a granted request must refresh into the granted state")
    }

    // MARK: Refresh filtering

    func testRefreshFiltersPastAndOutOfWindowEvents() async {
        let now = Date()
        let startOfToday = Calendar.current.startOfDay(for: now)
        let backing = EKEventStore()
        let past = makeEKEvent(store: backing, title: "Past",
                               start: now.addingTimeInterval(-7200), end: now.addingTimeInterval(-3600))
        let future = makeEKEvent(store: backing, title: "Future",
                                 start: now.addingTimeInterval(3600), end: now.addingTimeInterval(7200))
        // 10 days out: beyond the 7-day window the service promises.
        let far = makeEKEvent(store: backing, title: "Far",
                              start: now.addingTimeInterval(10 * 86_400), end: now.addingTimeInterval(10 * 86_400 + 3600))
        let allDayToday = makeEKEvent(store: backing, title: "All-day today",
                                      start: startOfToday, end: startOfToday.addingTimeInterval(86_400), isAllDay: true)
        let allDayYesterday = makeEKEvent(store: backing, title: "All-day yesterday",
                                          start: startOfToday.addingTimeInterval(-86_400),
                                          end: startOfToday, isAllDay: true)
        let (_, service) = makeService(events: [far, past, allDayYesterday, allDayToday, future])
        await service.waitForPendingRefresh() // Refresh is async
        XCTAssertEqual(service.events.map(\.title), ["All-day today", "Future"],
                       "only upcoming events inside the 7-day window may be listed")
    }

    func testRefreshWindowBoundaryExcludesDaySeven() async {
        // / the window is the next 7 days including
        // today — [today 00:00, today+7d 00:00). An event starting
        // exactly 7 days from today at 09:00 is OUT; one starting
        // 6 days out is IN. (A boundary at exactly today+7d 00:00
        // is out by the same rule — startDate < end fails.)
        let now = Date()
        let startOfToday = Calendar.current.startOfDay(for: now)
        let backing = EKEventStore()
        let daySix = Calendar.current.date(byAdding: .day, value: 6, to: startOfToday)!
            .addingTimeInterval(9 * 3600)
        let daySeven = Calendar.current.date(byAdding: .day, value: 7, to: startOfToday)!
            .addingTimeInterval(9 * 3600)
        let inWindow = makeEKEvent(store: backing, title: "Day six",
                                   start: daySix, end: daySix.addingTimeInterval(3600))
        let outOfWindow = makeEKEvent(store: backing, title: "Day seven",
                                      start: daySeven, end: daySeven.addingTimeInterval(3600))
        let (_, service) = makeService(events: [outOfWindow, inWindow])
        await service.waitForPendingRefresh() // Refresh is async
        XCTAssertEqual(service.events.map(\.title), ["Day six"],
                       "the day-7 boundary is exclusive: exactly 7 days out is not listed")
    }

    func testRefreshCapsAt200Events() async {
        let backing = EKEventStore()
        var events: [EKEvent] = []
        for i in 0..<201 {
            events.append(makeEKEvent(store: backing, title: "Event \(i)",
                                      start: Date().addingTimeInterval(Double(3600 + i * 60)),
                                      end: Date().addingTimeInterval(Double(7200 + i * 60))))
        }
        let (_, service) = makeService(events: events)
        await service.waitForPendingRefresh() // Refresh is async
        XCTAssertEqual(service.events.count, CalendarService.fetchCap)
        // / the survivors must be the EARLIEST 200 —
        // the fetch is sorted before the cap, so the last one kept
        // is "Event 199" and the flag says the list was cut.
        XCTAssertTrue(service.didHitCap, "a fetch over the cap must say so, so the panel can show it")
        XCTAssertEqual(service.events.last?.title, "Event 199",
                       "the cap keeps the earliest events; the latest ones are the ones dropped")
        // And a refresh under the cap clears the flag again.
        let (_, small) = makeService(events: [events[0]])
        await small.waitForPendingRefresh()
        XCTAssertFalse(small.didHitCap)
        XCTAssertEqual(small.events.count, 1)
    }

    // MARK: Mapping

    func testMapExtractsMeetingLinkAndAlarms() {
        let backing = EKEventStore()
        let ek = makeEKEvent(store: backing, title: "Planning",
                             start: Date().addingTimeInterval(3600), end: Date().addingTimeInterval(7200),
                             location: "Room 4",
                             notes: "Bring the roadmap",
                             url: URL(string: "https://zoom.us/j/1234567890"),
                             alarmOffsets: [-900])
        let mapped = CalendarService.map(ek)
        XCTAssertEqual(mapped.title, "Planning")
        XCTAssertEqual(mapped.meetingLink?.provider, .zoom)
        XCTAssertEqual(mapped.alarmMinutesBefore, [15])
        XCTAssertEqual(mapped.location, "Room 4")
        XCTAssertEqual(mapped.calendarTitle, "Calendar", "an event with no calendar maps to a plain fallback, never nil")
    }

    func testMapDropsAlarmsSetAfterTheStart() {
        let backing = EKEventStore()
        let ek = makeEKEvent(store: backing, title: "Late alarm",
                             start: Date().addingTimeInterval(3600), end: Date().addingTimeInterval(7200),
                             alarmOffsets: [300, -900])
        let mapped = CalendarService.map(ek)
        XCTAssertEqual(mapped.alarmMinutesBefore, [15],
                       "a +5 min (after-start) alarm is not a reminder for this event")
    }

    func testMapRoundsSubMinuteAlarmsToNearestMinute() {
        // A 30-second alarm truncated to 0 minutes read "at
        // the start time"; rounding puts it at 1 minute before.
        // 90 seconds is 1.5 minutes, which rounds to 2.
        let backing = EKEventStore()
        let thirty = makeEKEvent(store: backing, title: "Thirty seconds",
                                 start: Date().addingTimeInterval(3600), end: Date().addingTimeInterval(7200),
                                 alarmOffsets: [-30])
        XCTAssertEqual(CalendarService.map(thirty).alarmMinutesBefore, [1])
        let ninety = makeEKEvent(store: backing, title: "Ninety seconds",
                                 start: Date().addingTimeInterval(3600), end: Date().addingTimeInterval(7200),
                                 alarmOffsets: [-90])
        XCTAssertEqual(CalendarService.map(ninety).alarmMinutesBefore, [2])
    }

    func testMapGivesUntitledEventABlankTitle() {
        let backing = EKEventStore()
        let ek = makeEKEvent(store: backing, title: "   ",
                             start: Date().addingTimeInterval(3600), end: Date().addingTimeInterval(7200))
        XCTAssertEqual(CalendarService.map(ek).title, "Untitled event")
    }

    // MARK: Create

    func testCreateRejectsBlankTitleAndBadTimes() {
        let (_, service) = makeService()
        let now = Date()
        switch service.createEvent(title: "   ", start: now, end: now.addingTimeInterval(3600),
                                   isAllDay: false, calendarIdentifier: nil, location: nil,
                                   notes: nil, meetingURL: nil, alarmMinutesBefore: nil) {
        case .failure(let error): XCTAssertEqual(error, .validation("Give the event a title."))
        case .success: XCTFail("a blank title must not create an event")
        }
        switch service.createEvent(title: "OK", start: now.addingTimeInterval(3600), end: now,
                                   isAllDay: false, calendarIdentifier: nil, location: nil,
                                   notes: nil, meetingURL: nil, alarmMinutesBefore: nil) {
        case .failure(let error): XCTAssertEqual(error, .validation("The end time must be after the start time."))
        case .success: XCTFail("an end before the start must not create an event")
        }
    }

    func testCreateWithoutWritableCalendarFailsHonestly() {
        let (_, service) = makeService()
        let now = Date()
        switch service.createEvent(title: "OK", start: now.addingTimeInterval(3600),
                                   end: now.addingTimeInterval(7200), isAllDay: false,
                                   calendarIdentifier: nil, location: nil, notes: nil,
                                   meetingURL: nil, alarmMinutesBefore: nil) {
        case .failure(let error): XCTAssertEqual(error, .noWritableCalendar)
        case .success: XCTFail("with no writable calendar, create must fail, not pretend to save")
        }
    }

    func testCreateWithUnknownCalendarIdentifierFailsHonestly() {
        // An explicitly picked calendar that no longer
        // exists must fail with.unknownCalendar — it must never
        // silently save into the default calendar instead.
        let (_, service) = makeService()
        let now = Date()
        switch service.createEvent(title: "OK", start: now.addingTimeInterval(3600),
                                   end: now.addingTimeInterval(7200), isAllDay: false,
                                   calendarIdentifier: "gone-calendar-id", location: nil,
                                   notes: nil, meetingURL: nil, alarmMinutesBefore: nil) {
        case .failure(let error): XCTAssertEqual(error, .unknownCalendar)
        case .success: XCTFail("a picked calendar that matches nothing must fail, not fall back to the default")
        }
    }

    func testCreateSuccessUsesDefaultCalendarAndNormalisesAllDay() async throws {
        let (store, service) = makeService()
        // The happy path needs a real writable calendar on the host.
        // The fake never writes to it (its save only records the
        // event in memory), but the service's guard reads the real
        // calendar's writability — on a host with no calendar at all
        // this is a Mac/manual check, not a CI failure.
        guard let defaultCalendar = store.backing.defaultCalendarForNewEvents else {
            throw XCTSkip("no default calendar on this host — create-success is a Mac/manual check")
        }
        guard defaultCalendar.allowsContentModifications else {
            throw XCTSkip("default calendar is read-only on this host — create-success is a Mac/manual check")
        }
        store.defaultCalendar = defaultCalendar
        store.calendarsToReturn = [defaultCalendar]

        let start = Calendar.current.date(byAdding: .day, value: 1, to: Date())!
        let result = service.createEvent(title: "  Planning  ", start: start,
                                         end: start.addingTimeInterval(3600), isAllDay: true,
                                         calendarIdentifier: nil, location: "Room 4",
                                         notes: nil,
                                         meetingURL: URL(string: "https://meet.google.com/abc-defg-hij"),
                                         alarmMinutesBefore: 15)
        guard case .success(let created) = result else {
            return XCTFail("create must succeed with a writable default calendar, got \(result)")
        }
        XCTAssertEqual(created.title, "Planning", "the title is trimmed before saving")
        XCTAssertEqual(created.meetingLink?.provider, .googleMeet)
        XCTAssertEqual(created.alarmMinutesBefore, [15])
        let saved = try XCTUnwrap(store.savedEvents.first)
        XCTAssertTrue(saved.isAllDay)
        XCTAssertEqual(Calendar.current.startOfDay(for: saved.startDate), saved.startDate,
                       "an all-day event is normalised to start of day")
        XCTAssertEqual(saved.endDate.timeIntervalSince(saved.startDate), 86_400, accuracy: 3600,
                       "an all-day event ends the next day (accuracy: a DST change overnight shifts the day length)")
        await service.waitForPendingRefresh() // Refresh is async
        XCTAssertTrue(service.events.contains(where: { $0.id == created.id }),
                      "the created event appears in the agenda after the refresh")
    }

    // MARK: Delete

    func testDeleteRemovesOneOccurrenceAndReturnsFalseWhenGone() async {
        let backing = EKEventStore()
        let now = Date()
        let ek = makeEKEvent(store: backing, title: "Doomed",
                             start: now.addingTimeInterval(3600), end: now.addingTimeInterval(7200))
        let (store, service) = makeService(events: [ek])
        await service.waitForPendingRefresh() // Refresh is async
        guard let mapped = service.events.first else {
            return XCTFail("the stored event must appear in the agenda before it can be deleted")
        }
        XCTAssertTrue(service.delete(mapped), "deleting a listed event must succeed")
        await service.waitForPendingRefresh()
        XCTAssertTrue(service.events.isEmpty)
        XCTAssertEqual(store.removedEvents.count, 1)
        XCTAssertFalse(service.delete(mapped), "deleting the same event again must report it as gone, not succeed")
    }

    // Editing an existing event.
    func testUpdateEventEditsOccurrenceAndClearsFields() async {
        let backing = EKEventStore()
        let now = Date()
        let ek = makeEKEvent(store: backing, title: "Old title",
                             start: now.addingTimeInterval(3600), end: now.addingTimeInterval(7200),
                             location: "Room 1", notes: "old notes")
        let (store, service) = makeService(events: [ek])
        await service.waitForPendingRefresh()
        guard let mapped = service.events.first else {
            return XCTFail("the stored event must appear before it can be edited")
        }
        let newStart = now.addingTimeInterval(10_800)
        let result = service.updateEvent(
            mapped, title: "  New title  ", start: newStart,
            end: newStart.addingTimeInterval(1800), isAllDay: false,
            calendarIdentifier: mapped.calendarIdentifier,
            location: "", notes: nil, meetingURL: nil, alarmMinutesBefore: 15)
        guard case .success(let updated) = result else {
            return XCTFail("update must succeed, got \(result)")
        }
        XCTAssertEqual(updated.title, "New title", "the title is trimmed, like create")
        XCTAssertNil(updated.location, "empty location clears the stored one")
        XCTAssertNil(updated.notes, "nil notes clear the stored ones")
        XCTAssertEqual(updated.alarmMinutesBefore, [15])
        XCTAssertEqual(store.savedEvents.count, 1)

        // Editing an event that is gone fails honestly.
        let ghost = CalendarEvent(
            id: "ghost-1", eventIdentifier: "ghost", title: "Ghost",
            startDate: now.addingTimeInterval(3600), endDate: now.addingTimeInterval(7200),
            isAllDay: false, timeZone: .current, calendarTitle: "Work", calendarIdentifier: "cal-1")
        let gone = service.updateEvent(
            ghost, title: "Ghost", start: ghost.startDate, end: ghost.endDate,
            isAllDay: false, calendarIdentifier: nil, location: nil,
            notes: nil, meetingURL: nil, alarmMinutesBefore: nil)
        guard case .failure(let error) = gone else {
            return XCTFail("editing a missing event must fail, got \(gone)")
        }
        XCTAssertEqual(error, .eventNotFound)
    }

    func testDeleteOfUnknownEventReturnsFalse() {
        let (_, service) = makeService()
        let ghost = CalendarEvent(
            id: "ghost-1", eventIdentifier: "ghost", title: "Ghost",
            startDate: Date().addingTimeInterval(3600), endDate: Date().addingTimeInterval(7200),
            isAllDay: false, timeZone: .current, calendarTitle: "Work", calendarIdentifier: "cal-1")
        XCTAssertFalse(service.delete(ghost))
    }
}

/// Notification Centre tests. Storage is pointed at a
/// temp directory so tests never touch real user data — same pattern
/// as AutomationServiceTests.
final class NotificationServiceTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        Storage.testDirectory = dir
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        Storage.testDirectory = nil
        super.tearDown()
    }

    private func makeService() throws -> (Storage, NotificationService) {
        let storage = Storage()
        try storage.open()
        try storage.migrate()
        return (storage, NotificationService(storage: storage))
    }

    /// Asserts the post result is `.posted` and returns the row, so
    /// A dropped/failed post is a test failure, not a crash.
    private func mustPost(_ service: NotificationService, kind: AppNotification.Kind,
                          title: String, body: String = "", actionPanel: String? = nil) -> AppNotification {
        let result = service.post(kind: kind, title: title, body: body, actionPanel: actionPanel)
        guard case .posted(let note) = result else {
            XCTFail("post failed: \(result)")
            return AppNotification(kind: kind, title: "test failure placeholder")
        }
        return note
    }

    func testPostAndLoadRoundTripPersistsAcrossReload() throws {
        let (storage, service) = try makeService()
        let timer = mustPost(service, kind: .timer, title: "Focus done", body: "Take a break.", actionPanel: "timer")
        _ = mustPost(service, kind: .automation, title: "Recipe ran", body: "Morning routine finished.")
        _ = mustPost(service, kind: .system, title: "Welcome", body: "")
        XCTAssertEqual(service.notifications.count, 3)
        // Newest first: the last post is first in the list.
        XCTAssertEqual(service.notifications.first?.title, "Welcome")
        XCTAssertEqual(service.unreadCount, 3)
        XCTAssertEqual(service.count(for: .timer), 1)
        XCTAssertEqual(service.unreadCount(for: .timer), 1)

        let reloaded = NotificationService(storage: storage)
        XCTAssertEqual(reloaded.notifications.count, 3)
        XCTAssertEqual(reloaded.notifications.first?.title, "Welcome")
        XCTAssertEqual(reloaded.unreadCount, 3)
        // The timer row keeps its kind, body and action panel across
        // A reload — the tap target must survive a restart.
        let loadedTimer = reloaded.notifications.first { $0.id == timer.id }
        XCTAssertEqual(loadedTimer?.kind, .timer)
        XCTAssertEqual(loadedTimer?.body, "Take a break.")
        XCTAssertEqual(loadedTimer?.actionPanel, "timer")
        XCTAssertEqual(loadedTimer?.isRead, false)
    }

    // The automation executor writes kind "automation"
    // As a raw string. The centre must decode that string as
    // kind.automation — if it decoded as unknown, every automation
    // Notification would vanish into corruptCount. This test writes
    // the row with the exact SQL the old executor used, so the
    // contract is pinned at the storage boundary, not just in the
    // service's own post path.
    func testAutomationKindStringDecodesAsAutomation() throws {
        let (storage, _) = try makeService()
        try storage.execute(
            "INSERT INTO app_notifications (id, kind, title, body, created_at, is_read) VALUES (?, ?, ?, ?, ?, 0);",
            params: [.text(UUID().uuidString), .text("automation"), .text("Recipe says hi"),
                     .text(""), .real(Date().timeIntervalSince1970)])
        let service = NotificationService(storage: storage)
        XCTAssertEqual(service.corruptCount, 0, "kind \"automation\" must decode, not count as corrupt")
        XCTAssertEqual(service.notifications.count, 1)
        XCTAssertEqual(service.notifications.first?.kind, .automation)
        XCTAssertEqual(service.notifications.first?.kind.label, "Automation")
    }

    func testPostDropsWhenKindDisabled() throws {
        let (_, service) = try makeService()
        // Only timer is off: the provider is the Settings wiring in
        // miniature (AppState passes SettingsStore.notificationsEnabled).
        service.isEnabledProvider = { $0 != .timer }
        let dropped = service.post(kind: .timer, title: "Focus done", body: "")
        guard case .droppedDisabled = dropped else {
            return XCTFail("a disabled kind must drop, not post: \(dropped)")
        }
        _ = mustPost(service, kind: .automation, title: "Recipe ran")
        XCTAssertEqual(service.notifications.count, 1, "the dropped timer row must not be recorded")
        XCTAssertEqual(service.count(for: .timer), 0)
    }

    func testPostBlankTitleFails() throws {
        let (_, service) = try makeService()
        let result = service.post(kind: .timer, title: "   ", body: "no title")
        guard case .failed = result else {
            return XCTFail("a blank title must fail, not post: \(result)")
        }
        XCTAssertTrue(service.notifications.isEmpty)
        XCTAssertNotNil(service.saveError)
    }

    func testMarkReadAndMarkAllReadPersistAcrossReload() throws {
        let (storage, service) = try makeService()
        let first = mustPost(service, kind: .timer, title: "One")
        _ = mustPost(service, kind: .timer, title: "Two")
        XCTAssertTrue(service.markRead(first.id))
        XCTAssertEqual(service.unreadCount, 1)
        XCTAssertTrue(service.markAllRead())
        XCTAssertEqual(service.unreadCount, 0)
        XCTAssertTrue(service.markAllRead(), "marking all read twice is a no-op, not a failure")

        let reloaded = NotificationService(storage: storage)
        XCTAssertEqual(reloaded.unreadCount, 0)
        XCTAssertTrue(reloaded.notifications.allSatisfy { $0.isRead })
    }

    func testDeleteAndClearAll() throws {
        let (storage, service) = try makeService()
        let first = mustPost(service, kind: .timer, title: "One")
        _ = mustPost(service, kind: .automation, title: "Two")
        _ = mustPost(service, kind: .system, title: "Three")
        XCTAssertTrue(service.delete(first.id))
        XCTAssertEqual(service.notifications.count, 2)
        XCTAssertFalse(service.notifications.contains { $0.id == first.id })
        // Clearing read only keeps the unread rows.
        _ = service.markAllRead()
        _ = mustPost(service, kind: .timer, title: "Four")
        XCTAssertTrue(service.clearRead())
        XCTAssertEqual(service.notifications.count, 1)
        XCTAssertEqual(service.notifications.first?.title, "Four")
        XCTAssertTrue(service.clearAll())
        XCTAssertTrue(service.notifications.isEmpty)

        let reloaded = NotificationService(storage: storage)
        XCTAssertTrue(reloaded.notifications.isEmpty, "clear-all must persist, not resurrect on reload")
    }

    func testUnknownKindRowIsCountedNotLoadedAndKept() throws {
        let (storage, _) = try makeService()
        let ghostID = UUID().uuidString
        try storage.execute(
            "INSERT INTO app_notifications (id, kind, title, body, created_at, is_read) VALUES (?, ?, ?, ?, ?, 0);",
            params: [.text(ghostID), .text("futurekind"), .text("From a newer version"),
                     .text(""), .real(Date().timeIntervalSince1970)])
        let service = NotificationService(storage: storage)
        XCTAssertEqual(service.corruptCount, 1)
        XCTAssertTrue(service.notifications.isEmpty, "an unknown kind must not load as a wrong kind")
        // Never deleted silently: the row is still in SQLite for a
        // future version (or a human) to read.
        let rows = try storage.query("SELECT id FROM app_notifications WHERE id = ?;", params: [.text(ghostID)])
        XCTAssertEqual(rows.count, 1)
    }

    func testCapPrunesToNewest200() throws {
        let (storage, service) = try makeService()
        for i in 0..<205 {
            _ = mustPost(service, kind: .timer, title: "N \(i)")
        }
        XCTAssertEqual(service.notifications.count, 200)
        XCTAssertFalse(service.notifications.contains { $0.title == "N 0" },
                       "the oldest rows must be pruned, not kept past the cap")
        XCTAssertTrue(service.notifications.contains { $0.title == "N 204" })
        let rows = try storage.query("SELECT COUNT(*) AS n FROM app_notifications;", params: [])
        XCTAssertEqual(rows.first?["n"]?.asInt, 200, "the cap must be enforced in SQLite too, not just in memory")
    }

    func testRetentionDropsRowsOlderThan30DaysOnLoad() throws {
        let (storage, _) = try makeService()
        let oldID = UUID().uuidString
        let fortyDaysAgo = Date().addingTimeInterval(-40 * 24 * 3600)
        try storage.execute(
            "INSERT INTO app_notifications (id, kind, title, body, created_at, is_read) VALUES (?, ?, ?, ?, ?, 0);",
            params: [.text(oldID), .text("timer"), .text("Ancient"),
                     .text(""), .real(fortyDaysAgo.timeIntervalSince1970)])
        _ = mustPost(NotificationService(storage: storage), kind: .timer, title: "Fresh")
        // A fresh service load prunes the old row (and the fresh row
        // proves the load itself worked).
        let service = NotificationService(storage: storage)
        XCTAssertEqual(service.notifications.count, 1)
        XCTAssertEqual(service.notifications.first?.title, "Fresh")
        let rows = try storage.query("SELECT id FROM app_notifications WHERE id = ?;", params: [.text(oldID)])
        XCTAssertTrue(rows.isEmpty, "the 40-day-old row must be deleted from SQLite, not just hidden")
    }

    func testKindLabelsAndSymbols() {
        XCTAssertEqual(AppNotification.Kind.timer.label, "Timer")
        XCTAssertEqual(AppNotification.Kind.task.label, "Tasks")
        XCTAssertEqual(AppNotification.Kind.calendar.label, "Calendar")
        XCTAssertEqual(AppNotification.Kind.automation.label, "Automation")
        XCTAssertEqual(AppNotification.Kind.system.label, "System")
        XCTAssertEqual(AppNotification.Kind.timer.symbol, "timer")
        XCTAssertEqual(AppNotification.Kind.automation.symbol, "bolt")
        XCTAssertEqual(AppNotification.Kind.allCases.count, 5)
        // Only timer and automation have a v1 producer. The
        // Panel and Settings show only producer kinds; if a producer
        // is ever added for task / calendar / system, flip
        // hasProducer for that kind and this test must be updated
        // with it — a new producer must never arrive without its
        // chip and toggle reappearing.
        XCTAssertTrue(AppNotification.Kind.timer.hasProducer)
        XCTAssertTrue(AppNotification.Kind.automation.hasProducer)
        XCTAssertFalse(AppNotification.Kind.task.hasProducer)
        XCTAssertFalse(AppNotification.Kind.calendar.hasProducer)
        XCTAssertFalse(AppNotification.Kind.system.hasProducer)
    }

    // MarkRead used to return true for a row that
    // does not exist — the UPDATE succeeds with zero rows affected,
    // and Storage.execute returns Void. delete(_:) is deliberately
    // NOT asserted here: its doc only promises false on write
    // failure, which the code honours.
    func testMarkReadOfMissingRowReturnsFalse() throws {
        let (_, service) = try makeService()
        XCTAssertFalse(service.markRead(UUID()),
                       "markRead must return false when the row is missing")
        XCTAssertNil(service.saveError, "a missing row is a quiet false, not an error to show")
    }

    // A load failure used to clear the in-memory
    // list, so a just-posted row vanished from the screen in the
    // same interaction that reported it posted. Corrupt the table
    // between loads by dropping it, so the next load fails.
    func testLoadFailureKeepsLastKnownList() throws {
        let (storage, service) = try makeService()
        let note = mustPost(service, kind: .timer, title: "Keep me")
        XCTAssertEqual(service.notifications.count, 1)
        try storage.execute("DROP TABLE app_notifications;", params: [])
        service.reload()
        XCTAssertTrue(service.loadFailed)
        XCTAssertEqual(service.notifications.count, 1,
                       "the last-known list must survive a failed load")
        XCTAssertEqual(service.notifications.first?.id, note.id)
    }

    // A failed prune used to leave 201 rows in memory
    // and in SQLite until the next post. No failing-store injection
    // exists (class — Storage is final and services take the
    // concrete type), so the failure is produced with a SQLite
    // trigger that aborts every DELETE on the table: the prune
    // DELETE throws (sqlite3_step returns SQLITE_CONSTRAINT, and
    // storage.execute throws on anything but DONE/ROW) while the
    // COUNT and the SELECT still work.
    func testFailedPruneStillReloadsAndSurfacesError() throws {
        let (storage, service) = try makeService()
        try storage.execute(
            "CREATE TRIGGER block_notification_deletes BEFORE DELETE ON app_notifications BEGIN SELECT RAISE(ABORT, 'deletes blocked for test'); END;",
            params: [])
        for i in 0..<201 {
            _ = mustPost(service, kind: .timer, title: "N \(i)")
        }
        // The 201st post pruned nothing (the DELETE failed), but the
        // reload in the failure path still caps the in-memory list.
        XCTAssertEqual(service.notifications.count, 200,
                       "a failed prune must still cap the in-memory list via the reload")
        XCTAssertNotNil(service.saveError, "a failed prune must be visible, not silent")
        let rows = try storage.query("SELECT COUNT(*) AS n FROM app_notifications;", params: [])
        XCTAssertEqual(rows.first?["n"]?.asInt, 201,
                       "the DELETE really failed — SQLite still holds 201 rows")
    }
}

/// PermissionsService mapping tests (there were no tests for
/// PermissionsService at all, which is how shipped: the
/// notifications ternary reported "Denied" for a never-asked
/// permission). The mapping functions are pure, so they are tested
/// without the real notification centre / EventKit store; `recheck`
/// Itself is a thin call into them plus the system query.
final class PermissionsServiceTests: XCTestCase {
    func testNotificationsNotDeterminedMapsToNotAsked() {
        let service = PermissionsService()
        // The old ternary mapped this to.denied, so a Re-check
        // before the user was ever asked flipped "Not asked" to
        // "Denied" in the Privacy Centre and in Settings.
        XCTAssertEqual(service.notificationState(.notDetermined), .notAsked)
    }

    func testNotificationsAuthorizationMapping() {
        let service = PermissionsService()
        XCTAssertEqual(service.notificationState(.authorized), .granted)
        XCTAssertEqual(service.notificationState(.denied), .denied)
        // Provisional / ephemeral grants still deliver notifications
        // (provisional quietly, in the centre), so they count as
        // granted — denied is the only state where nothing arrives.
        XCTAssertEqual(service.notificationState(.provisional), .granted)
        XCTAssertEqual(service.notificationState(.ephemeral), .granted)
    }

    func testAllPermissionsStartNotAsked() {
        let service = PermissionsService()
        for permission in PermissionsService.Permission.allCases {
            XCTAssertEqual(service.states[permission], .notAsked,
                           "\(permission) must start as Not asked, never Denied")
        }
    }

    // Accessibility must read "Not asked"
    // Until an Accessibility-gated action was actually
    // attempted — the old recheck mapped every untrusted read
    // to "Denied", so a fresh install showed "Denied" before
    // the user was ever asked (recheckAll runs on every
    // become-active). Mirrors the Automation point-of-use rule
    // : re-check never invents a denial.
    func testAccessibilityStaysNotAskedUntilAttempted() {
        let suite = "com.notchdesk.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = PermissionsService(defaults: defaults)
        service.accessibilityTrusted = { false } // Ungranted, deterministically
        XCTAssertEqual(service.states[.accessibility], .notAsked)
        service.recheck(.accessibility)
        XCTAssertEqual(service.states[.accessibility], .notAsked,
                       "re-check must not invent a denial before anything was attempted")
        service.noteAccessibilityAttempted()
        service.recheck(.accessibility)
        XCTAssertEqual(service.states[.accessibility], .denied,
                       "after an attempt, an ungranted Accessibility reads Denied")
        // A grant always reads granted, attempted or not.
        service.accessibilityTrusted = { true }
        service.recheck(.accessibility)
        XCTAssertEqual(service.states[.accessibility], .granted)
    }
}

final class UpdateServiceTests: XCTestCase {
    // Fakes (the CalendarStore pattern):
    // A canned feed, never a live endpoint, and a backend that
    // records calls instead of running Sparkle.
    private final class FakeFeedFetcher: UpdateFeedFetcher {
        var result: Result<Data, Error> = .success(Data())
        var requestedURLs: [URL] = []
        func fetchFeed(from url: URL) async throws -> Data {
            requestedURLs.append(url)
            return try result.get()
        }
    }

    private final class FakeUpdateBackend: UpdateBackend {
        weak var delegate: UpdateBackendDelegate?
        var automaticallyChecksForUpdates = true
        var startAutomaticChecksCalled = false
        var checkForUpdatesCalled = false
        func startAutomaticChecks() { startAutomaticChecksCalled = true }
        func checkForUpdates() { checkForUpdatesCalled = true }
        func checkForUpdatesInBackground() {}
    }

    /// A configured service: a real (fake) feed URL and key, so
    /// isConfigured is true. The URL is example.com on purpose —
    /// the shipped placeholder URL would make it not-configured.
    private func configured() -> UpdateConfiguration {
        UpdateConfiguration(
            feedURL: URL(string: "https://example.com/appcast.xml"),
            publicEdKey: "test-public-key",
            appVersion: "1.0", appBuild: "1", systemVersion: "26.0")
    }

    private func service(config: UpdateConfiguration? = nil, fetcher: FakeFeedFetcher,
                         backend: FakeUpdateBackend? = nil,
                         defaults: UserDefaults) -> (UpdateService, SettingsStore) {
        let settings = SettingsStore(defaults: defaults)
        let service = UpdateService(settings: settings, config: config ?? configured(),
                                    backend: backend, fetcher: fetcher)
        return (service, settings)
    }

    /// The service publishes state via DispatchQueue.main.async
    /// when the check runs off the main thread, so an async test
    /// must drain the main queue before reading state — awaiting
    /// A MainActor hop runs after the earlier-enqueued publish.
    private func settle() async {
        await MainActor.run { }
    }

    private var feedWithUpdate: Data {
        Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <title>NotchDesk 1.1</title>
              <sparkle:releaseNotesLink xml:lang="en">https:// example.com/releases/1.1.en.html</sparkle:releaseNotesLink>
              <pubDate>Wed, 16 Dec 2026 10:00:00 +0000</pubDate>
              <enclosure url="https://example.com/NotchDesk-1.1.dmg" sparkle:version="2" sparkle:shortVersionString="1.1" sparkle:edSignature="abc123" length="12345678" type="application/octet-stream" sparkle:minimumSystemVersion="26.0" />
            </item>
            <item>
              <title>NotchDesk 1.2 unsigned</title>
              <pubDate>Thu, 17 Dec 2026 10:00:00 +0000</pubDate>
              <enclosure url="https://example.com/NotchDesk-1.2.dmg" sparkle:version="3" sparkle:shortVersionString="1.2" length="12345678" type="application/octet-stream" />
            </item>
          </channel>
        </rss>
        """.utf8)
    }

    private var feedUpToDate: Data {
        Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <title>NotchDesk 1.0</title>
              <pubDate>Tue, 01 Dec 2026 10:00:00 +0000</pubDate>
              <enclosure url="https://example.com/NotchDesk-1.0.dmg" sparkle:version="1" sparkle:shortVersionString="1.0" sparkle:edSignature="abc123" length="1234567" type="application/octet-stream" />
            </item>
          </channel>
        </rss>
        """.utf8)
    }

    func testUpdateConfigTripwireIsNotConfiguredInTestHost() {
        // The update-config tripwire: the shipped
        // info.plist has the placeholder feed URL and no EdDSA
        // key, so a build from this tree is never "configured".
        // If this ever flips true, a placeholder has become real
        // or a real key has been committed — and the test must
        // fail loudly rather than let updates silently go live.
        XCTAssertFalse(UpdateConfig.isConfigured)
        XCTAssertEqual(UpdateConfig.feedURL?.absoluteString, UpdateConfig.placeholderFeedURL)
        XCTAssertNil(UpdateConfig.publicEdKey)
    }

    func testUnconfiguredServiceReportsNotConfigured() async {
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        let (service, _) = self.service(
            config: UpdateConfiguration(feedURL: nil, publicEdKey: nil,
                                        appVersion: "1.0", appBuild: "1", systemVersion: "26.0"),
            fetcher: fetcher, defaults: defaults)
        XCTAssertEqual(service.state, .notConfigured)
        XCTAssertFalse(service.isConfigured)
        await service.checkForUpdates(manual: true)
        await settle()
        // A check on an unconfigured service never fetches.
        XCTAssertTrue(fetcher.requestedURLs.isEmpty)
        XCTAssertEqual(service.state, .notConfigured)
        // And Install on an unconfigured service explains itself
        // instead of doing nothing (a dead end).
        service.installAvailableUpdate()
        await settle()
        if case .failed(let message) = service.state {
            XCTAssertTrue(message.contains("isn’t linked"))
        } else {
            XCTFail("install without a backend must fail honestly, got \(service.state)")
        }
    }

    func testCheckFindsAvailableUpdateAndPersistsLastCheck() async {
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        fetcher.result = .success(feedWithUpdate)
        let (service, settings) = self.service(fetcher: fetcher, defaults: defaults)
        await service.checkForUpdates(manual: true)
        await settle()
        // 1.2 is newer but unsigned, so the decision is 1.1.
        if case .updateAvailable(let available, _) = service.state {
            XCTAssertEqual(available.version.raw, "1.1")
            XCTAssertEqual(available.build, "2")
            XCTAssertEqual(available.releaseNotesURL?.absoluteString,
                           "https://example.com/releases/1.1.en.html")
        } else {
            XCTFail("expected an available 1.1 update, got \(service.state)")
        }
        XCTAssertNotNil(service.lastCheckAt)
        // The service writes the last-check time straight through
        // to Settings (in-memory, immediate) — the store's
        // debounced auto-save then persists it. The auto-save
        // timing itself is covered by
        // testSettingsStoreAutoSavesWithoutExplicitSave; here the
        // explicit save makes the reload deterministic instead
        // of timing-dependent.
        XCTAssertEqual(settings.updateLastCheckAt, service.lastCheckAt)
        settings.save()
        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.updateLastCheckAt?.timeIntervalSince1970 ?? 0,
                       service.lastCheckAt?.timeIntervalSince1970 ?? 0, accuracy: 0.001)
    }

    func testCheckReportsUpToDate() async {
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        fetcher.result = .success(feedUpToDate)
        let (service, _) = self.service(fetcher: fetcher, defaults: defaults)
        await service.checkForUpdates(manual: true)
        await settle()
        if case .upToDate = service.state { /* expected */ }
        else { XCTFail("a feed with only 1.0 must report up to date, got \(service.state)") }
        XCTAssertNil(service.lastCheckError)
    }

    func testUnsignedOnlyFeedIsUpToDateNeverOffered() async {
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        // Only the unsigned 1.2 item: newer, but never installable.
        fetcher.result = .success(Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <title>NotchDesk 1.2 unsigned</title>
              <pubDate>Thu, 17 Dec 2026 10:00:00 +0000</pubDate>
              <enclosure url="https://example.com/NotchDesk-1.2.dmg" sparkle:version="3" sparkle:shortVersionString="1.2" length="12345678" type="application/octet-stream" />
            </item>
          </channel>
        </rss>
        """.utf8))
        let (service, _) = self.service(fetcher: fetcher, defaults: defaults)
        await service.checkForUpdates(manual: true)
        await settle()
        if case .upToDate = service.state { /* expected */ }
        else { XCTFail("an unsigned-only feed must report up to date, got \(service.state)") }
    }

    func testCheckReportsNewerVersionNeedsNewerMac() async {
        // A feed whose only newer item needs macOS 27 must
        // not say "up to date" — it says which version needs
        // which macOS. (The unsigned-only feed still says up to
        // date — see testUnsignedOnlyFeedIsUpToDateNeverOffered.)
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        fetcher.result = .success(Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <title>NotchDesk 1.2</title>
              <pubDate>Thu, 17 Dec 2026 10:00:00 +0000</pubDate>
              <enclosure url="https://example.com/NotchDesk-1.2.dmg" sparkle:version="3" sparkle:shortVersionString="1.2" sparkle:edSignature="abc123" length="12345678" type="application/octet-stream" sparkle:minimumSystemVersion="27.0" />
            </item>
          </channel>
        </rss>
        """.utf8))
        let (service, _) = self.service(fetcher: fetcher, defaults: defaults)
        await service.checkForUpdates(manual: true)
        await settle()
        if case .newerVersionNeedsNewerMac(let version, let minimum, _) = service.state {
            XCTAssertEqual(version.raw, "1.2")
            XCTAssertEqual(minimum.raw, "27.0")
        } else {
            XCTFail("a newer version needing a newer macOS must not read up to date, got \(service.state)")
        }
        XCTAssertTrue(service.stateText.contains("needs macOS 27.0"))
        XCTAssertNil(service.lastCheckError)
    }

    func testManualCheckFailureIsVisible() async {
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        fetcher.result = .failure(URLError(.notConnectedToInternet))
        let (service, _) = self.service(fetcher: fetcher, defaults: defaults)
        await service.checkForUpdates(manual: true)
        await settle()
        if case .failed = service.state { /* expected */ }
        else { XCTFail("a manual check failure must be visible, got \(service.state)") }
        XCTAssertNotNil(service.lastCheckError)
    }

    func testBackgroundCheckFailureLeavesStateAlone() async {
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        fetcher.result = .failure(URLError(.notConnectedToInternet))
        let (service, _) = self.service(fetcher: fetcher, defaults: defaults)
        XCTAssertEqual(service.state, .idle)
        await service.checkForUpdates(manual: false)
        await settle()
        // A background failure never flashes an error at a user
        // who did not ask for a check — but it is recorded.
        XCTAssertEqual(service.state, .idle)
        XCTAssertNotNil(service.lastCheckError)
    }

    func testEmptyFeedIsAVisibleFailure() async {
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        fetcher.result = .success(Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel></channel>
        </rss>
        """.utf8))
        let (service, _) = self.service(fetcher: fetcher, defaults: defaults)
        await service.checkForUpdates(manual: true)
        await settle()
        if case .failed(let message) = service.state {
            XCTAssertTrue(message.contains("feed is empty"))
        } else {
            XCTFail("an empty feed must fail visibly, never report up to date — got \(service.state)")
        }
    }

    func testAutoCheckOffSkipsBackgroundCheck() {
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        let backend = FakeUpdateBackend()
        let settings = SettingsStore(defaults: defaults)
        settings.updateCheckAutomatically = false
        let service = UpdateService(settings: settings, config: configured(),
                                    backend: backend, fetcher: fetcher)
        service.startAutomaticChecks()
        XCTAssertFalse(backend.startAutomaticChecksCalled,
                       "automatic checks off must start nothing")
        XCTAssertEqual(service.state, .idle)
    }

    func testAutoCheckOnStartsBackend() async {
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        let backend = FakeUpdateBackend()
        let (service, _) = self.service(fetcher: fetcher, backend: backend, defaults: defaults)
        service.startAutomaticChecks()
        // The backend start now hops to the MainActor (the
        // real backend is @MainActor), so the fake's flag is set
        // asynchronously — drain the main queue before asserting.
        await settle()
        XCTAssertTrue(backend.startAutomaticChecksCalled)
    }

    // The toggle race — turning auto-checks off after
    // startAutomaticChecks queued its MainActor attach task but
    // before the task runs must not attach/start Sparkle's
    // schedule. The queued task re-checks the setting.
    func testToggleOffBeforeQueuedAttachStartsNothing() async {
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        let backend = FakeUpdateBackend()
        let (service, settings) = self.service(fetcher: fetcher, backend: backend, defaults: defaults)
        service.startAutomaticChecks()
        settings.updateCheckAutomatically = false
        service.applyAutomaticChecksSetting()
        await settle()
        XCTAssertFalse(backend.startAutomaticChecksCalled,
                       "turning auto-checks off before the queued attach runs must not start Sparkle's schedule")
    }

    func testDismissReturnsToIdleAndNextCheckReoffers() async {
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        fetcher.result = .success(feedWithUpdate)
        let (service, _) = self.service(fetcher: fetcher, defaults: defaults)
        await service.checkForUpdates(manual: true)
        await settle()
        guard case .updateAvailable = service.state else {
            return XCTFail("expected an available update first, got \(service.state)")
        }
        service.dismissAvailableUpdate()
        await settle()
        XCTAssertEqual(service.state, .idle, "declining an update returns to idle, it does not install or hide the feed")
        await service.checkForUpdates(manual: true)
        await settle()
        if case .updateAvailable = service.state { /* re-offered */ }
        else { XCTFail("the next check must re-offer a still-newer version, got \(service.state)") }
    }

    func testInstallAsksBackendToShowSparkleWindow() async {
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        fetcher.result = .success(feedWithUpdate)
        let backend = FakeUpdateBackend()
        let (service, _) = self.service(fetcher: fetcher, backend: backend, defaults: defaults)
        await service.checkForUpdates(manual: true)
        await settle()
        service.installAvailableUpdate()
        XCTAssertTrue(backend.checkForUpdatesCalled,
                      "Install must ask the backend (Sparkle's window) — the service never installs itself")
    }

    func testBackendCallbackFindsUpdate() async {
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        let backend = FakeUpdateBackend()
        let (service, _) = self.service(fetcher: fetcher, backend: backend, defaults: defaults)
        backend.delegate?.backendDidFindUpdate(version: "1.1", build: "2", releaseNotesURL: nil)
        await settle()
        if case .updateAvailable(let available, _) = service.state {
            XCTAssertEqual(available.version.raw, "1.1")
            XCTAssertEqual(available.build, "2")
        } else {
            XCTFail("Sparkle's own find must reach the state, got \(service.state)")
        }
    }

    // Sparkle's own check can report a
    // prerelease — the service's own pre-check filters them
    // , but this delegate path published anything Sparkle
    // reported, offering a beta with no opt-in and no downgrade
    // path. A prerelease is ignored, and it must not erase a
    // real release offer already on screen.
    func testBackendPrereleaseIsIgnored() async {
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        let backend = FakeUpdateBackend()
        let (service, _) = self.service(fetcher: fetcher, backend: backend, defaults: defaults)
        backend.delegate?.backendDidFindUpdate(version: "1.3-beta", build: "5", releaseNotesURL: nil)
        await settle()
        if case .updateAvailable = service.state {
            XCTFail("a prerelease from Sparkle's own check must never be offered")
        }
        backend.delegate?.backendDidFindUpdate(version: "1.1", build: "2", releaseNotesURL: nil)
        await settle()
        guard case .updateAvailable(let available, _) = service.state else {
            return XCTFail("a real release must still be offered")
        }
        XCTAssertEqual(available.version.raw, "1.1")
        backend.delegate?.backendDidFindUpdate(version: "1.3-beta", build: "5", releaseNotesURL: nil)
        await settle()
        if case .updateAvailable(let stillAvailable, _) = service.state {
            XCTAssertEqual(stillAvailable.version.raw, "1.1",
                           "a prerelease must not erase the release already on offer")
        } else {
            XCTFail("a prerelease must leave the real release offer alone, got \(service.state)")
        }
    }

    func testBackendCallbackNotFoundReportsUpToDate() async {
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        let backend = FakeUpdateBackend()
        let (service, _) = self.service(fetcher: fetcher, backend: backend, defaults: defaults)
        backend.delegate?.backendDidNotFindUpdate()
        await settle()
        if case .upToDate = service.state { /* expected */ }
        else { XCTFail("Sparkle's own not-found must report up to date, got \(service.state)") }
    }

    func testBackendNotFoundTwiceStaysUpToDate() async {
        // / a no-update Sparkle check produces TWO
        // callbacks — updaterDidNotFindUpdate, then
        // updater:didAbortWithError: with SUNoUpdateError. The
        // backend maps the abort to a second not-found callback,
        // so the service sees not-found twice. The second must
        // not resurrect a failure: state stays.upToDate and
        // lastCheckError stays nil. (The backend mapping itself
        // lives in SparkleUpdateBackend, which the tests
        // never link.)
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        let backend = FakeUpdateBackend()
        let (service, _) = self.service(fetcher: fetcher, backend: backend, defaults: defaults)
        backend.delegate?.backendDidNotFindUpdate()
        await settle()
        backend.delegate?.backendDidNotFindUpdate()
        await settle()
        if case .upToDate = service.state { /* expected */ }
        else { XCTFail("a repeated not-found must stay up to date, got \(service.state)") }
        XCTAssertNil(service.lastCheckError,
                     "the no-update abort must never become a recorded failure")
    }

    func testBackendFindThenCancelAbortKeepsUpdateAvailable() async {
        // / a user who cancels an install produces a
        // SUInstallationCanceledError abort, which the backend
        // drops silently — no delegate call follows the find, so
        // the offered update must stay on offer with no failure
        // recorded. This pins the service side of that sequence:
        // A find with no further callback leaves.updateAvailable
        // and a nil lastCheckError.
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        let backend = FakeUpdateBackend()
        let (service, _) = self.service(fetcher: fetcher, backend: backend, defaults: defaults)
        backend.delegate?.backendDidFindUpdate(version: "1.1", build: "2", releaseNotesURL: nil)
        await settle()
        // No further callback: the cancel is dropped in the backend.
        if case .updateAvailable(let available, _) = service.state {
            XCTAssertEqual(available.version.raw, "1.1")
        } else {
            XCTFail("a find followed by a dropped cancel must stay update-available, got \(service.state)")
        }
        XCTAssertNil(service.lastCheckError,
                     "a cancelled install must never become a recorded failure")
    }

    func testBackendCallbackFailureIsVisible() async {
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        let backend = FakeUpdateBackend()
        let (service, _) = self.service(fetcher: fetcher, backend: backend, defaults: defaults)
        // The user tapped Install Update, so this failure is
        // theirs to see — installAvailableUpdate marks the check
        // manual before the backend answers.
        service.installAvailableUpdate()
        backend.delegate?.backendDidFail("The update server is unavailable.")
        await settle()
        if case .failed(let message) = service.state {
            XCTAssertEqual(message, "The update server is unavailable.")
        } else {
            XCTFail("a backend failure must be visible, got \(service.state)")
        }
    }

    func testAutomaticBackendFailureIsRecordedNotShown() async {
        let (suite, defaults) = f25Suite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fetcher = FakeFeedFetcher()
        let backend = FakeUpdateBackend()
        let (service, _) = self.service(fetcher: fetcher, backend: backend, defaults: defaults)
        // No manual check in flight: this is Sparkle's daily
        // check failing. The state must stay as it was and the
        // failure must only be recorded — never a pop-up for a
        // check the user did not ask for.
        XCTAssertEqual(service.state, .idle)
        backend.delegate?.backendDidFail("The update server is unavailable.")
        await settle()
        XCTAssertEqual(service.state, .idle)
        XCTAssertEqual(service.lastCheckError, "The update server is unavailable.")
    }
}

/// Cluster E: crash reporting, dead
/// Settings, play-from-nothing, automation
final class ClusterETests: XCTestCase {

    // Crash reports are opt-in. A fresh install is off,
    // and a legacy pre-consent `true` (written by save
    // when no UI ever asked) must NOT count as consent.
    func testCrashReportsDefaultOffAndLegacyTrueIsNotConsent() {
        let suite = "com.notchdesk.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(SettingsStore(defaults: defaults).crashReportsEnabled,
                       "fresh install: crash reports off until opted in")
        defaults.set(true, forKey: "notchdesk.crashReportsEnabled")
        XCTAssertFalse(SettingsStore(defaults: defaults).crashReportsEnabled,
                       "the legacy key was never consent — it must be ignored")
        // Reset cleans the legacy keys up.
        let store = SettingsStore(defaults: defaults)
        defaults.set(true, forKey: "notchdesk.analyticsEnabled")
        store.resetToDefaults()
        XCTAssertNil(defaults.object(forKey: "notchdesk.crashReportsEnabled"))
        XCTAssertNil(defaults.object(forKey: "notchdesk.analyticsEnabled"),
                     "the removed analytics flag leaves no dead value")
        XCTAssertFalse(store.crashReportsEnabled)
    }

    // The report text carries versions, the exception
    // name and code locations — and folds the home path so
    // A shared report does not carry the account name.
    // (Reason/userInfo are not parameters at all, so no
    // Clipboard/note content can be interpolated in.)
    func testCrashReportTextIsContentFree() {
        let text = CrashReporter.makeReport(
            date: Date(timeIntervalSince1970: 1_700_000_000),
            appVersion: "1.0 (1)", osVersion: "Version 26.0",
            exceptionName: "NSRangeException",
            symbols: ["0  NotchDesk  0x0000000100000000  main + 12",
                      "1  NotchDesk  /Users/someone/Library/x  f + 4"],
            homeDirectory: "/Users/someone")
        XCTAssertTrue(text.contains("NSRangeException"))
        XCTAssertTrue(text.contains("NotchDesk 1.0 (1)"))
        XCTAssertTrue(text.contains("never uploaded"))
        XCTAssertFalse(text.contains("/Users/someone"),
                       "home path must be folded to ~ before sharing")
        XCTAssertTrue(text.contains("~/Library/x"))
    }

    func testCrashSignalNames() {
        XCTAssertEqual(CrashReporter.signalName(SIGSEGV), "SIGSEGV")
        XCTAssertEqual(CrashReporter.signalName(SIGABRT), "SIGABRT")
        XCTAssertEqual(CrashReporter.signalName(99), "signal 99")
    }

    // Listing/deleting reports on disk. The empty
    // signal marker (pre-opened file) is not a crash; a
    // marker with a signal line is, named by its last line.
    func testCrashReporterListsAndDeletesReports() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let reporter = CrashReporter(directory: dir)
        XCTAssertFalse(reporter.isEnabled, "inert until opted in")
        reporter.refreshReports()
        XCTAssertTrue(reporter.reports.isEmpty)

        try "report".write(to: dir.appendingPathComponent("crash-2026-01-01-AAAA.txt"),
                           atomically: false, encoding: .utf8)
        try "".write(to: dir.appendingPathComponent(CrashReporter.markerFileName),
                     atomically: false, encoding: .utf8)
        reporter.refreshReports()
        XCTAssertEqual(reporter.reports.count, 1,
                       "an empty marker is not a crash")
        XCTAssertEqual(reporter.reports.first?.kind, "Crash (exception)")

        try "signal=06\nsignal=11\n".write(
            to: dir.appendingPathComponent(CrashReporter.markerFileName),
            atomically: false, encoding: .utf8)
        reporter.refreshReports()
        XCTAssertEqual(reporter.reports.count, 2)
        XCTAssertTrue(reporter.reports.contains { $0.kind == "Crash (SIGSEGV)" },
                      "the marker is named by its most recent signal")

        XCTAssertNil(reporter.deleteAllReports())
        XCTAssertTrue(reporter.reports.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent(CrashReporter.markerFileName).path))
    }

    // Which player Play-from-nothing starts.
    func testPreferredPlayerChoice() {
        // A running player wins over launching the other.
        XCTAssertEqual(MediaService.preferredPlayer(
            musicInstalled: true, spotifyInstalled: true,
            musicRunning: false, spotifyRunning: true), .spotify)
        XCTAssertEqual(MediaService.preferredPlayer(
            musicInstalled: true, spotifyInstalled: true,
            musicRunning: true, spotifyRunning: true), .music)
        // Neither running: Music first, then Spotify.
        XCTAssertEqual(MediaService.preferredPlayer(
            musicInstalled: true, spotifyInstalled: true,
            musicRunning: false, spotifyRunning: false), .music)
        XCTAssertEqual(MediaService.preferredPlayer(
            musicInstalled: false, spotifyInstalled: true,
            musicRunning: false, spotifyRunning: false), .spotify)
        // Neither installed: nil, and startPlayback says so.
        XCTAssertNil(MediaService.preferredPlayer(
            musicInstalled: false, spotifyInstalled: false,
            musicRunning: false, spotifyRunning: false))
    }

    // Skip with nothing current is an explained
    // refusal, never a silent return. (startPlayback itself
    // sends AppleScript — Mac proof, not a unit test.)
    func testSkipWithNothingPlayingExplains() {
        let media = MediaService()
        XCTAssertNil(media.current)
        media.next()
        XCTAssertEqual(media.lastError,
                       "Nothing is playing yet — press Play first, then skip.")
        media.previous()
        XCTAssertEqual(media.lastError,
                       "Nothing is playing yet — press Play first, then skip.")
    }

    // The Automation state follows point-of-use
    // outcomes, and Re-check never resets a proven state
    // back to "Not asked" or invents a denial.
    func testAutomationStateFollowsPointOfUse() {
        let service = PermissionsService()
        XCTAssertEqual(service.states[.automation], .notAsked)
        service.recheck(.automation)
        XCTAssertEqual(service.states[.automation], .notAsked,
                       "re-check cannot query macOS — it must not invent a state")
        service.noteAutomationOutcome(granted: true)
        XCTAssertEqual(service.states[.automation], .granted)
        service.recheck(.automation)
        XCTAssertEqual(service.states[.automation], .granted,
                       "re-check must not erase a proven grant")
        service.noteAutomationOutcome(granted: false)
        XCTAssertEqual(service.states[.automation], .denied,
                       "a later refusal (revoked in Settings) shows as denied")
    }
}
