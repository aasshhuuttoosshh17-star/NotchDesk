import Foundation
import SQLite3

/// Storage layer. System SQLite3, zero external dependencies.
/// The protocol is the seam: SQLCipher can replace this implementation
/// without touching any service.
/// Files live in Application Support, never in Documents without asking.
/// Every migration backs up first. A failed migration never deletes data.
protocol StorageProtocol: AnyObject, Sendable {
    func open() throws
    func migrate() throws
    func execute(_ sql: String, params: [SQLiteValue]) throws
    func query(_ sql: String, params: [SQLiteValue]) throws -> [[String: SQLiteValue]]
    func backup(to url: URL) throws
}

enum SQLiteValue: Sendable {
    case null, integer(Int64), real(Double), text(String), blob(Data)
    var asText: String? { if case .text(let t) = self { return t }; return nil }
    var asInt: Int64? { if case .integer(let i) = self { return i }; return nil }
    var asData: Data? { if case .blob(let d) = self { return d }; return nil }
    /// A timestamp read back from a REAL column.
    /// SQLite's REAL column affinity converts a bound integer to a
    /// float on storage (verified against system SQLite: an integer
    /// bound into a REAL column reads back as SQLITE_FLOAT), so
    /// `.asInt` returns nil for every timestamp this app stores and
    /// A load guarded on it silently drops the row. Accept both
    /// forms: rows written as integers (legacy rows, or a future
    /// INTEGER column) still load. This is the shared helper F14
    /// introduced for snippets — promoted here so Notes, Clipboard,
    /// Tasks and Shelf read through the same code instead of each
    /// copying it. Every timestamp read must go through this; every
    /// timestamp write must be `.real`.
    var asTimeInterval: TimeInterval? {
        switch self {
        case .integer(let v): return TimeInterval(v)
        case .real(let v): return v
        default: return nil
        }
    }
}

enum StorageError: Error, LocalizedError {
    case cannotOpen(String), cannotPrepare(String), cannotStep(String), cannotBackup(String)
    var errorDescription: String? {
        switch self {
        case .cannotOpen(let m): return "Could not open the database: \(m)"
        case .cannotPrepare(let m): return "Could not prepare a query: \(m)"
        case .cannotStep(let m): return "Database write failed: \(m)"
        case .cannotBackup(let m): return "Backup failed: \(m)"
        }
    }
}
/// @unchecked Sendable: state is written on the main
/// queue; background callbacks hop there before
/// touching state (the discipline every service follows).

final class Storage: StorageProtocol, @unchecked Sendable {
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "com.notchdesk.storage", qos: .userInitiated)

    /// Test override: when set, the database lives here instead of
    /// application Support, so unit tests never touch real user data.
    nonisolated(unsafe) static var testDirectory: URL?

    static var databaseURL: URL {
        if let testDirectory {
            try? FileManager.default.createDirectory(at: testDirectory, withIntermediateDirectories: true)
            return testDirectory.appendingPathComponent("notchdesk.sqlite")
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = base.appendingPathComponent("NotchDesk", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("notchdesk.sqlite")
    }

    static var backupDirectory: URL {
        let dir = databaseURL.deletingLastPathComponent().appendingPathComponent("Backups", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// True only while a database handle is open. The data-error
    /// state uses this to tell "never opened" apart from a
    /// healthy empty database.
    var isOpen: Bool { db != nil }

    func open() throws {
        // Re-opening (the data-error "Try again" path) must
        // not leak the previous handle or keep writing through a
        // handle opened against a file that has since moved.
        close()
        let url = Self.databaseURL
        let rc = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error (\(rc))"
            close()
            throw StorageError.cannotOpen(message)
        }
        do {
            try execute("PRAGMA journal_mode=WAL;", params: [])
            try execute("PRAGMA foreign_keys=ON;", params: [])
            // A corrupt file opens "fine" and then fails
            // per-query, silently, in every service. Check the
            // file itself on open and route any damage into the
            // one designed data-error state instead. A healthy
            // (including brand-new) database answers exactly "ok".
            let rows = try query("PRAGMA integrity_check;", params: [])
            let verdict = rows.first?["integrity_check"]?.asText ?? "no result"
            guard verdict == "ok" else {
                throw StorageError.cannotOpen("the database file failed its integrity check (\(verdict))")
            }
        } catch {
            close()
            throw error
        }
    }

    /// Closes the handle. Safe to call when already closed. The
    /// move-aside recovery path must close before moving
    /// the file, or the next open would race the old handle.
    func close() {
        if let db { sqlite3_close(db) }
        db = nil
    }

    /// Moves the database file (and its WAL sidecars, which hold
    /// uncheckpointed data) into Backups/ under a
    /// `damaged-` name, so the data-error state can offer a way
    /// back that never deletes anything (). The
    /// caller re-opens afterwards, which creates a fresh empty
    /// database; the moved file stays on disk for recovery.
    /// Returns where the main file went.
    @discardableResult
    func moveDatabaseAside() throws -> URL {
        close()
        let source = Self.databaseURL
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw StorageError.cannotOpen("there is no database file to move")
        }
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let base = "damaged-\(stamp)-\(UUID().uuidString.prefix(8))"
        let destination = Self.backupDirectory.appendingPathComponent("\(base).sqlite")
        do {
            try FileManager.default.moveItem(at: source, to: destination)
            for suffix in ["-wal", "-shm"] {
                let sidecar = URL(fileURLWithPath: source.path + suffix)
                if FileManager.default.fileExists(atPath: sidecar.path) {
                    try FileManager.default.moveItem(
                        at: sidecar,
                        to: URL(fileURLWithPath: destination.path + suffix))
                }
            }
        } catch {
            throw StorageError.cannotBackup("could not move the database aside: \(error.localizedDescription)")
        }
        return destination
    }

    /// Current schema version. Bump when a new vNStatements array is
    /// added, and gate its block on `version < N` like the v1/v2 blocks
    /// below (migrate also uses this to decide whether a backup is
    /// needed at all).
    static let latestVersion: Int64 = 6

    /// Versioned migrations. Each version runs inside a transaction, after
    /// A backup is written — but ONLY when a migration will actually run
    /// (the old code backed up the whole database on every
    /// launch, forever, with no pruning). A backup failure must never
    /// block migration: the old file is still intact, which is
    /// the actual safety property, so a failed backup is swallowed here
    /// and migration proceeds. The backup filename carries a
    /// sortable timestamp plus a UUID suffix, so a second
    /// migrate in the same second can no longer collide with
    /// the first backup and throw on a healthy database. If a migration
    /// fails, the old file is intact and the error surfaces as a data
    /// error state in the UI.
    /// Each statement is executed separately: sqlite3_prepare_v2
    /// prepares ONLY the first statement of a string and silently ignores
    /// the rest, so the old single-string migration created only the
    /// Clipboard table and never ran the notes/tasks/shelf/FTS statements
    /// or PRAGMA user_version=1.
    func migrate() throws {
        let current = (try query("PRAGMA user_version;", params: []).first?["user_version"]?.asInt) ?? 0
        if current < Self.latestVersion {
            do {
                try backup(to: Self.backupDirectory.appendingPathComponent(Self.preMigrationBackupName()))
                pruneBackups(keeping: 5)
            } catch {
                // Deliberately swallowed: a backup failure must
                // never turn a healthy database into a launch-time data
                // error. The pre-migration file is untouched.
            }
        }
        if current < 1 {
            try execute("BEGIN TRANSACTION;", params: [])
            do {
                for statement in Self.v1Statements {
                    try execute(statement, params: [])
                }
                try execute("COMMIT;", params: [])
            } catch {
                try? execute("ROLLBACK;", params: [])
                throw error
            }
        }
        // V2 automation recipes + runs, in-app
        // notifications, workspace last-used. Fresh installs get v1+v2 in
        // one migrate; existing v1 databases get only v2. Each statement
        // separately inside a transaction.
        let afterV1 = (try query("PRAGMA user_version;", params: []).first?["user_version"]?.asInt) ?? 0
        if afterV1 < 2 {
            try execute("BEGIN TRANSACTION;", params: [])
            do {
                for statement in Self.v2Statements {
                    try execute(statement, params: [])
                }
                try execute("COMMIT;", params: [])
            } catch {
                try? execute("ROLLBACK;", params: [])
                throw error
            }
        }
        // V3 snippets gain expansion trigger, folder,
        // updated/used timestamps and a use count. The v1 snippets table
        // is deliberately NOT edited (same pattern as v2's workspaces
        // last_used_at): fresh installs run v1 then v3 in one migrate,
        // and editing v1 would make the v3 ALTER fail on a column that
        // already exists. Existing rows get updated_at = created_at.
        let afterV2 = (try query("PRAGMA user_version;", params: []).first?["user_version"]?.asInt) ?? 0
        if afterV2 < 3 {
            try execute("BEGIN TRANSACTION;", params: [])
            do {
                for statement in Self.v3Statements {
                    try execute(statement, params: [])
                }
                try execute("COMMIT;", params: [])
            } catch {
                try? execute("ROLLBACK;", params: [])
                throw error
            }
        }
        // V4 workspaces gain the full Workspace Memory
        // fields — context note, git status summary, per-workspace
        // Shortcut, widget set, built-in flag, updated_at and the
        // captured window layout (JSON). Same pattern as v3: the v1
        // table is deliberately NOT edited, so these ALTERs run once,
        // inside the transaction, gated on user_version < 4.
        // Existing rows get updated_at = created_at and widgets '[]';
        // the service treats an empty widget list as "all widgets"
        // (see WorkspaceService.load), so the migration default is
        // safe. is_builtin defaults to 0: only the seeded rows are
        // built-in, and seeding happens in the service, not here.
        let afterV3 = (try query("PRAGMA user_version;", params: []).first?["user_version"]?.asInt) ?? 0
        if afterV3 < 4 {
            try execute("BEGIN TRANSACTION;", params: [])
            do {
                for statement in Self.v4Statements {
                    try execute(statement, params: [])
                }
                try execute("COMMIT;", params: [])
            } catch {
                try? execute("ROLLBACK;", params: [])
                throw error
            }
        }
        // V5 automation_runs gains the run source
        // (manual/automatic). The monthly cap promises manual runs
        // never count, but the cap query could not tell them apart
        // and counted every executed run. Same pattern as v3/v4:
        // The v2 table is not edited, the ALTER runs once inside
        // the transaction, gated on user_version < 5. Rows written
        // before v5 have no recorded source; they default to
        // 'automatic' — they were counted under the old query, so
        // the current month's count does not silently drop on
        // upgrade (the alternative would forgive genuine automatic
        // runs along with the manual ones).
        let afterV4 = (try query("PRAGMA user_version;", params: []).first?["user_version"]?.asInt) ?? 0
        if afterV4 < 5 {
            try execute("BEGIN TRANSACTION;", params: [])
            do {
                for statement in Self.v5Statements {
                    try execute(statement, params: [])
                }
                try execute("COMMIT;", params: [])
            } catch {
                try? execute("ROLLBACK;", params: [])
                throw error
            }
        }
        // V6 tasks gain trashed_at, so deleting a
        // task moves it to a 30-day restorable trash like notes and
        // Clipboard instead of hard-deleting it on one tap. Same
        // pattern as v3/v4/v5: the v1 table is not edited, the ALTER
        // runs once inside the transaction, gated on user_version
        // < 6. Pre-v6 rows have trashed_at NULL — live tasks, exactly
        // as before.
        let afterV5 = (try query("PRAGMA user_version;", params: []).first?["user_version"]?.asInt) ?? 0
        if afterV5 < 6 {
            try execute("BEGIN TRANSACTION;", params: [])
            do {
                for statement in Self.v6Statements {
                    try execute(statement, params: [])
                }
                try execute("COMMIT;", params: [])
            } catch {
                try? execute("ROLLBACK;", params: [])
                throw error
            }
        }
    }

    /// V1 schema, one statement per entry — never join these into a single
    /// string passed to one prepare call (see migrate).
    static let v1Statements: [String] = [
        """
        CREATE TABLE IF NOT EXISTS clipboard (
            id TEXT PRIMARY KEY, text TEXT, kind TEXT NOT NULL, created_at REAL NOT NULL,
            pinned INTEGER NOT NULL DEFAULT 0, source_app TEXT, image BLOB, file_urls TEXT NOT NULL DEFAULT '[]',
            trashed_at REAL
        );
        """,
        """
        CREATE TABLE IF NOT EXISTS notes (
            id TEXT PRIMARY KEY, body TEXT NOT NULL DEFAULT '', created_at REAL NOT NULL,
            updated_at REAL NOT NULL, pinned INTEGER NOT NULL DEFAULT 0, tags TEXT NOT NULL DEFAULT '[]',
            trashed_at REAL
        );
        """,
        """
        CREATE TABLE IF NOT EXISTS tasks (
            id TEXT PRIMARY KEY, title TEXT NOT NULL, notes TEXT, due_at REAL,
            is_completed INTEGER NOT NULL DEFAULT 0, completed_at REAL, created_at REAL NOT NULL,
            recurrence TEXT NOT NULL DEFAULT 'none', source_note_id TEXT
        );
        """,
        """
        CREATE TABLE IF NOT EXISTS focus_sessions (
            id TEXT PRIMARY KEY, started_at REAL NOT NULL, ended_at REAL, kind TEXT NOT NULL,
            completed INTEGER NOT NULL DEFAULT 0
        );
        """,
        """
        CREATE TABLE IF NOT EXISTS workspaces (
            id TEXT PRIMARY KEY, name TEXT NOT NULL, apps TEXT NOT NULL DEFAULT '[]',
            folders TEXT NOT NULL DEFAULT '[]', note_ids TEXT NOT NULL DEFAULT '[]',
            git_repo TEXT, git_branch TEXT, created_at REAL NOT NULL
        );
        """,
        """
        CREATE TABLE IF NOT EXISTS snippets (
            id TEXT PRIMARY KEY, title TEXT NOT NULL, body TEXT NOT NULL DEFAULT '',
            language TEXT, tags TEXT NOT NULL DEFAULT '[]', created_at REAL NOT NULL
        );
        """,
        """
        CREATE TABLE IF NOT EXISTS shelf (
            id TEXT PRIMARY KEY, url TEXT NOT NULL, name TEXT NOT NULL, size_bytes INTEGER NOT NULL DEFAULT 0,
            pinned INTEGER NOT NULL DEFAULT 0, added_at REAL NOT NULL, expires_at REAL
        );
        """,
        // Search_index is reserved/unused since:
        // Search reads the in-memory services, which are always
        // fresh; the FTS index was built once, never queried and
        // never kept current. The table stays so existing
        // databases need no migration to drop it; nothing writes
        // or reads it.
        """
        CREATE VIRTUAL TABLE IF NOT EXISTS search_index USING fts5(
            item_id UNINDEXED, kind UNINDEXED, title, body, tokenize='porter unicode61'
        );
        """,
        "CREATE INDEX IF NOT EXISTS idx_clipboard_created ON clipboard(created_at DESC);",
        "CREATE INDEX IF NOT EXISTS idx_notes_updated ON notes(updated_at DESC);",
        "PRAGMA user_version=1;",
    ]

    /// V2 schema . automation_recipes: trigger/action are JSON
    /// arrays encoded by AutomationService (see Models.swift); runs are
    /// the execution history. app_notifications: the in-app centre
    /// System notifications are never intercepted (BLOCKED), so
    /// this table is the only notification history. workspaces gains
    /// last_used_at so restore/switch can sort by recency.
    static let v2Statements: [String] = [
        """
        CREATE TABLE IF NOT EXISTS automation_recipes (
            id TEXT PRIMARY KEY, name TEXT NOT NULL, is_enabled INTEGER NOT NULL DEFAULT 1,
            triggers TEXT NOT NULL DEFAULT '[]', actions TEXT NOT NULL DEFAULT '[]',
            created_at REAL NOT NULL, last_run_at REAL, run_count INTEGER NOT NULL DEFAULT 0
        );
        """,
        """
        CREATE TABLE IF NOT EXISTS automation_runs (
            id TEXT PRIMARY KEY, recipe_id TEXT NOT NULL, started_at REAL NOT NULL,
            finished_at REAL, status TEXT NOT NULL DEFAULT 'running', detail TEXT,
            FOREIGN KEY(recipe_id) REFERENCES automation_recipes(id) ON DELETE CASCADE
        );
        """,
        """
        CREATE TABLE IF NOT EXISTS app_notifications (
            id TEXT PRIMARY KEY, kind TEXT NOT NULL, title TEXT NOT NULL, body TEXT NOT NULL DEFAULT '',
            created_at REAL NOT NULL, is_read INTEGER NOT NULL DEFAULT 0, action_panel TEXT
        );
        """,
        "ALTER TABLE workspaces ADD COLUMN last_used_at REAL;",
        "CREATE INDEX IF NOT EXISTS idx_notifications_created ON app_notifications(created_at DESC);",
        "CREATE INDEX IF NOT EXISTS idx_automation_runs_recipe ON automation_runs(recipe_id, started_at DESC);",
        "PRAGMA user_version=2;",
    ]

    /// V3 snippet trigger / folder / updated_at /
    /// last_used_at / use_count. See the migrate comment: the v1
    /// table is not edited, so these ALTERs must stay idempotent in
    /// the only way that matters — they run once, inside the
    /// transaction, gated on user_version < 3.
    static let v3Statements: [String] = [
        "ALTER TABLE snippets ADD COLUMN trigger TEXT;",
        "ALTER TABLE snippets ADD COLUMN folder TEXT;",
        "ALTER TABLE snippets ADD COLUMN updated_at REAL;",
        "ALTER TABLE snippets ADD COLUMN last_used_at REAL;",
        "ALTER TABLE snippets ADD COLUMN use_count INTEGER NOT NULL DEFAULT 0;",
        "UPDATE snippets SET updated_at = created_at WHERE updated_at IS NULL;",
        "PRAGMA user_version=3;",
    ]

    /// V4 workspace context note / git status /
    /// Shortcut / widgets / built-in flag / updated_at / window
    /// layout. See the migrate comment: the v1 table is not edited,
    /// so these ALTERs must stay idempotent in the only way that
    /// matters — they run once, inside the transaction, gated on
    /// user_version < 4.
    static let v4Statements: [String] = [
        "ALTER TABLE workspaces ADD COLUMN context_note TEXT;",
        "ALTER TABLE workspaces ADD COLUMN git_status TEXT;",
        "ALTER TABLE workspaces ADD COLUMN shortcut TEXT;",
        "ALTER TABLE workspaces ADD COLUMN widgets TEXT NOT NULL DEFAULT '[]';",
        "ALTER TABLE workspaces ADD COLUMN is_builtin INTEGER NOT NULL DEFAULT 0;",
        "ALTER TABLE workspaces ADD COLUMN updated_at REAL;",
        "ALTER TABLE workspaces ADD COLUMN window_layout TEXT NOT NULL DEFAULT '{}';",
        "UPDATE workspaces SET updated_at = created_at WHERE updated_at IS NULL;",
        "PRAGMA user_version=4;",
    ]

    /// V5 automation run source. See the migrate
    /// comment: the v2 table is not edited, so this ALTER runs once,
    /// inside the transaction, gated on user_version < 5.
    static let v5Statements: [String] = [
        "ALTER TABLE automation_runs ADD COLUMN source TEXT NOT NULL DEFAULT 'automatic' CHECK(source IN ('manual', 'automatic'));",
        "PRAGMA user_version=5;",
    ]

    /// V6 task trash. See the migrate comment:
    /// The v1 table is not edited, so this ALTER runs once, inside
    /// the transaction, gated on user_version < 6.
    static let v6Statements: [String] = [
        "ALTER TABLE tasks ADD COLUMN trashed_at REAL;",
        "PRAGMA user_version=6;",
    ]

    func execute(_ sql: String, params: [SQLiteValue]) throws {
        try queue.sync { try executeLocked(sql, params: params) }
    }

    /// SQLite's message for the current handle, safe when the
    /// handle is already closed (after a failed open every
    /// service load/write lands here, and it must be an error,
    /// never a crash on a nil handle).
    private var lastErrorMessage: String {
        db.map { String(cString: sqlite3_errmsg($0)) } ?? "the database is not open"
    }

    private func executeLocked(_ sql: String, params: [SQLiteValue]) throws {
        guard db != nil else { throw StorageError.cannotPrepare(lastErrorMessage) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw StorageError.cannotPrepare(lastErrorMessage)
        }
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, params)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw StorageError.cannotStep(lastErrorMessage)
        }
    }

    func query(_ sql: String, params: [SQLiteValue]) throws -> [[String: SQLiteValue]] {
        try queue.sync {
            guard db != nil else { throw StorageError.cannotPrepare(lastErrorMessage) }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw StorageError.cannotPrepare(lastErrorMessage)
            }
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, params)
            var rows: [[String: SQLiteValue]] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                var row: [String: SQLiteValue] = [:]
                let cols = sqlite3_column_count(stmt)
                for i in 0..<cols {
                    let name = String(cString: sqlite3_column_name(stmt, i))
                    switch sqlite3_column_type(stmt, i) {
                    case SQLITE_INTEGER: row[name] = .integer(sqlite3_column_int64(stmt, i))
                    case SQLITE_FLOAT: row[name] = .real(sqlite3_column_double(stmt, i))
                    case SQLITE_TEXT: row[name] = .text(String(cString: sqlite3_column_text(stmt, i)))
                    case SQLITE_BLOB:
                        let bytes = sqlite3_column_blob(stmt, i)
                        let count = Int(sqlite3_column_bytes(stmt, i))
                        row[name] = .blob(bytes.map { Data(bytes: $0, count: count) } ?? Data())
                    default: row[name] = .null
                    }
                }
                rows.append(row)
            }
            return rows
        }
    }

    private func bind(_ stmt: OpaquePointer?, _ params: [SQLiteValue]) throws {
        for (i, value) in params.enumerated() {
            let idx = Int32(i + 1)
            switch value {
            case .null: sqlite3_bind_null(stmt, idx)
            case .integer(let v): sqlite3_bind_int64(stmt, idx, v)
            case .real(let v): sqlite3_bind_double(stmt, idx, v)
            case .text(let v): sqlite3_bind_text(stmt, idx, v, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .blob(let d): _ = d.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32(d.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            }
        }
    }

    /// Pre-migration backup filename: sortable UTC
    /// timestamp first, short UUID second for same-instant
    /// uniqueness. The old name was a bare UUID, so neither
    /// name nor modification date could order backups (a
    /// copyItem backup inherits the source file's mtime).
    /// Lexicographic order is chronological order.
    static func preMigrationBackupName(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss.SSS'Z'"
        return "pre-migrate-\(formatter.string(from: now))-\(UUID().uuidString.prefix(8)).sqlite"
    }

    /// Keeps only the newest `keeping` pre-migration backups:
    /// Without this, every launch that migrated added a full database
    /// copy to Backups/ forever. Never throws — pruning is housekeeping,
    /// not part of the migration itself.
    /// Ordered by creation date, NOT modification date —
    /// the old copyItem backups carried the source database's
    /// mtime, so "newest 5" was arbitrary and could delete the
    /// backup just taken. Creation date is when the backup
    /// file came into existence (true for both the old copies
    /// and the backup-API files); the sortable timestamp in
    /// new filenames breaks ties and orders files whose
    /// creation date cannot be read.
    func pruneBackups(keeping: Int = 5) {
        let dir = Self.backupDirectory
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]) else { return }
        let backups = urls.filter {
            $0.lastPathComponent.hasPrefix("pre-migrate-") && $0.pathExtension == "sqlite"
        }
        let sorted = backups.sorted {
            let d0 = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let d1 = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            if d0 != d1 { return d0 > d1 }
            return $0.lastPathComponent > $1.lastPathComponent
        }
        for url in sorted.dropFirst(keeping) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Writes a consistent copy of the database to `url`
    /// . The old implementation was FileManager.copyItem
    /// of the.sqlite file while it was open in WAL mode:
    /// Committed transactions still living in the -wal sidecar
    /// were not copied, so the pre-migration backup could be
    /// stale — restoring it silently lost recent data. The
    /// SQLite online backup API copies through the open
    /// handle, WAL content included, and the destination is a
    /// standalone database needing no sidecars. Runs on the
    /// storage queue so no write can interleave. The
    /// destination must not already exist (the old copyItem
    /// contract); migrate generates a unique name.
    func backup(to url: URL) throws {
        try queue.sync {
            guard let db else {
                throw StorageError.cannotBackup("the database is not open")
            }
            guard !FileManager.default.fileExists(atPath: url.path) else {
                throw StorageError.cannotBackup("a backup already exists at \(url.lastPathComponent)")
            }
            var destination: OpaquePointer?
            guard sqlite3_open_v2(url.path, &destination,
                                  SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                                  nil) == SQLITE_OK, let destination else {
                let message = destination.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
                if let destination { sqlite3_close(destination) }
                try? FileManager.default.removeItem(at: url)
                throw StorageError.cannotBackup(message)
            }
            defer { sqlite3_close(destination) }
            guard let backup = sqlite3_backup_init(destination, "main", db, "main") else {
                let message = String(cString: sqlite3_errmsg(destination))
                try? FileManager.default.removeItem(at: url)
                throw StorageError.cannotBackup(message)
            }
            let stepResult = sqlite3_backup_step(backup, -1)
            let finishResult = sqlite3_backup_finish(backup)
            guard stepResult == SQLITE_DONE, finishResult == SQLITE_OK else {
                let message = String(cString: sqlite3_errmsg(destination))
                // Never leave a partial backup behind: it would
                // list as restorable and restore as corrupt.
                try? FileManager.default.removeItem(at: url)
                for suffix in ["-wal", "-shm", "-journal"] {
                    try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
                }
                throw StorageError.cannotBackup(message)
            }
        }
    }

    /// One backup file on disk: a pre-migration backup
    /// or a damaged database moved aside by the data-error
    /// recovery. The panel lists these for restore; the file
    /// name carries the kind, the date is the file's
    /// modification time. Sorted newest first by the caller.
    struct BackupFile: Sendable, Equatable {
        var url: URL
        var name: String
        var modifiedAt: Date
        var sizeBytes: Int64
    }

    /// Every restorable backup in Backups/: pre-migration
    /// copies and damaged databases moved aside. A file that
    /// cannot be stat-ed is skipped, never fatal — the list is
    /// informational, and a missing file must not hide the rest.
    static func listBackups() -> [BackupFile] {
        let dir = backupDirectory
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]) else { return [] }
        let files = urls.compactMap { url -> BackupFile? in
            guard url.pathExtension == "sqlite",
                  url.lastPathComponent.hasPrefix("pre-migrate-")
                    || url.lastPathComponent.hasPrefix("damaged-")
                    || url.lastPathComponent.hasPrefix("pre-restore-") else { return nil }
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return BackupFile(url: url, name: url.lastPathComponent,
                              modifiedAt: values?.contentModificationDate ?? .distantPast,
                              sizeBytes: Int64(values?.fileSize ?? 0))
        }
        return files.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// Restores a backup: the current database is moved
    /// aside first (never deleted — it becomes a `pre-restore-`
    /// File the user can restore back to), the backup is copied
    /// in, then opened and migrated. If the open or migration
    /// fails — e.g. the backup was copied in WAL mode without
    /// its -wal sidecar and is stale — the failed copy is
    /// removed and the moved-aside database is put back, so a
    /// bad restore can never destroy the current data. The
    /// caller must reload every service afterwards (AppState
    /// does, the same way retryStorage does). Throws the
    /// restore failure in plain words; the current database is
    /// intact either way.
    func restoreBackup(from backupURL: URL) throws {
        close()
        let current = Self.databaseURL
        var keptCurrent: URL?
        if FileManager.default.fileExists(atPath: current.path) {
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let kept = Self.backupDirectory.appendingPathComponent("pre-restore-\(stamp)-\(UUID().uuidString.prefix(8)).sqlite")
            do {
                try FileManager.default.moveItem(at: current, to: kept)
                for suffix in ["-wal", "-shm"] {
                    let sidecar = URL(fileURLWithPath: current.path + suffix)
                    if FileManager.default.fileExists(atPath: sidecar.path) {
                        try FileManager.default.moveItem(at: sidecar, to: URL(fileURLWithPath: kept.path + suffix))
                    }
                }
                keptCurrent = kept
            } catch {
                // Roll the set-aside back: a half-moved database
                // (main file in Backups/, sidecars left behind)
                // Would strand the app on a closed, missing
                // database with no error state. Put everything
                // back and re-open before reporting the failure.
                if FileManager.default.fileExists(atPath: kept.path),
                   !FileManager.default.fileExists(atPath: current.path) {
                    try? FileManager.default.moveItem(at: kept, to: current)
                    for suffix in ["-wal", "-shm"] {
                        let sidecar = URL(fileURLWithPath: kept.path + suffix)
                        if FileManager.default.fileExists(atPath: sidecar.path) {
                            try? FileManager.default.moveItem(at: sidecar, to: URL(fileURLWithPath: current.path + suffix))
                        }
                    }
                }
                try? open()
                throw StorageError.cannotBackup("could not set the current database aside: \(error.localizedDescription)")
            }
        }
        do {
            try FileManager.default.copyItem(at: backupURL, to: current)
            // Copy the backup's -wal/-shm sidecars alongside
            // the main file when present. A damaged-/pre-restore-
            // backup can carry live sidecars (moveDatabaseAside
            // moves them next to the main file, and the set-aside
            // above does the same for the current database), and
            // copying only the main file silently discards the
            // uncheckpointed transactions in its -wal — the
            // restored database is stale, the failure mode the
            // backup side was fixed for. A backup made by the
            // online backup API has no sidecars, so nothing extra
            // happens for it. A failure here rolls back with the
            // rest of this block (the kept database is put back).
            for suffix in ["-wal", "-shm"] {
                let sidecar = URL(fileURLWithPath: backupURL.path + suffix)
                if FileManager.default.fileExists(atPath: sidecar.path) {
                    try FileManager.default.copyItem(at: sidecar, to: URL(fileURLWithPath: current.path + suffix))
                }
            }
            try open()
            try migrate()
        } catch {
            // Roll back: remove the failed copy, put the kept
            // database back, and re-open it. If even that fails,
            // the kept file is still on disk and the error names it.
            close()
            try? FileManager.default.removeItem(at: current)
            for suffix in ["-wal", "-shm"] {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: current.path + suffix))
            }
            if let kept = keptCurrent {
                do {
                    try FileManager.default.moveItem(at: kept, to: current)
                    for suffix in ["-wal", "-shm"] {
                        let sidecar = URL(fileURLWithPath: kept.path + suffix)
                        if FileManager.default.fileExists(atPath: sidecar.path) {
                            try FileManager.default.moveItem(at: sidecar, to: URL(fileURLWithPath: current.path + suffix))
                        }
                    }
                    try open()
                    try migrate()
                } catch {
                    throw StorageError.cannotOpen("the backup could not be restored (\(error.localizedDescription)) and the previous database could not be put back — it is kept at \(kept.path)")
                }
            }
            throw error
        }
    }

    /// Deletes the database file and its WAL sidecars (
    /// delete-all-data). The handle is closed first. Never
    /// throws on a missing file — deleting data that is already
    /// gone is a success, not an error.
    func eraseDatabase() {
        close()
        let url = Self.databaseURL
        try? FileManager.default.removeItem(at: url)
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
        }
    }

    /// Deletes every file in Backups/ (delete-all-data
    /// must erase the backup copies too, or "delete all my
    /// data" leaves full copies of the data on disk). The
    /// directory itself is kept, so a later backup has
    /// somewhere to go.
    static func eraseBackups() {
        let dir = backupDirectory
        guard let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
    }

    deinit { if let db { sqlite3_close(db) } }
}
