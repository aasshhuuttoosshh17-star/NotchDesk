import AppKit
import Combine
import Foundation
import NotchDeskCore

/// Workspace Memory store. The `workspaces` table already
/// exists in the v1 schema; v2 added `last_used_at`, v4 adds the
/// context note, git status, shortcut, widgets, built-in flag,
/// `updated_at` and window layout (Storage.v4Statements).
/// What this service owns: the three built-in workspaces (College /
/// programming / Personal, seeded on first load), unlimited custom
/// Workspaces, one-click restore (launch apps, open folders, set the
/// active workspace), per-workspace shortcuts, per-workspace dashboard
/// widgets, Git branch/status snapshots, and window-layout capture
/// and restore.
/// Honest limits, stated here and in the panel, not hidden:
/// - Restoring opens apps and folders; window positions are
/// restored when a layout was captured and Accessibility is
/// granted. Window positions need
/// accessibility / window-management APIs, and a layout captured
/// while Accessibility was denied is empty, not faked.
/// - Git branch/status is a snapshot from save time, read locally
/// with `git status --porcelain` (no network, no token). Full Git
/// integration (modified-files list, commits, GitHub) is P1
/// , not claimed here. Snapshot rule: a failed
/// or timed-out refresh keeps the last-known snapshot and marks
/// it stale in the stored summary; the snapshot is cleared only
/// when the linked path is provably no longer a repo (folder or
/// `.git` gone), when the repo is unlinked, or when the linked
/// path changes to a different folder.
/// - A failed persist never leaves a phantom workspace: save
/// reconciles memory with disk on failure (the class — here
/// fixed from the start, not left open), and create/update report
/// `.saveFailed` so the editor stays open with the reason instead
/// of dismissing as if the workspace saved.
/// @unchecked Sendable: @Published state is written on the
/// main queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class WorkspaceService: ObservableObject, @unchecked Sendable {
    @Published private(set) var workspaces: [Workspace] = []
    /// True when the last load from SQLite failed, so the panel can
    /// show a data error with a retry instead of an empty list that
    /// looks like "no workspaces yet" (no silent failures).
    @Published private(set) var loadFailed = false
    /// Last persist failure, if any. Cleared on the next successful
    /// save; the panel shows it as a banner. The in-memory copy is
    /// reconciled with disk on failure (see save).
    @Published private(set) var saveError: String?
    /// The workspace whose widgets the dashboard shows, if any.
    /// @Published: the dashboard observes this
    /// service, so the active workspace must be published here, not
    /// read from SettingsStore — views observing AppState alone would
    /// not redraw when it changes. SettingsStore stays the source of
    /// truth so it survives restarts.
    @Published private(set) var activeWorkspace: Workspace?
    /// The result of the last restore, for the panel to report what
    /// actually opened and what did not. Nil until the first restore.
    @Published private(set) var lastRestore: RestoreResult?

    /// The app's other shortcuts (notch/search/note/paste/snippets),
    /// for the workspace-shortcut conflict check. Wired by AppState.
    var appShortcutsProvider: (() -> [String: HotkeyConflict.Shortcut])?

    /// How long restore waits for freshly launched apps to show a
    /// focused window before applying the saved layout.
    /// Bounded: after the timeout, whatever has appeared is applied
    /// and the rest is reported as skipped — a window that never
    /// appeared is a real failure then, not a timing artefact.
    /// Tests set this small so the deferred path runs fast.
    var layoutWaitTimeout: TimeInterval = 10
    /// Test seam for the Accessibility check: production uses
    /// AXIsProcessTrusted; tests override it so the deferred path
    /// can be exercised on a host without Accessibility granted.
    var accessibilityTrusted: () -> Bool = { AXIsProcessTrusted() }
    /// Token of the layout apply currently pending, if any. A newer
    /// restore replaces it, so a stale completion never moves
    /// Windows or rewrites the banner for an old restore.
    private var pendingLayoutToken: UUID?

    enum WorkspaceSaveError: Error, LocalizedError, Equatable {
        case emptyName
        case duplicateName(String)
        case duplicateShortcut(String)
        case reservedShortcut(String, String)
        case conflictingShortcut(String, String)
        case shortcutNeedsModifier
        case builtInCannotBeDeleted
        case saveFailed(String)
        case notFound

        var errorDescription: String? {
            switch self {
            case .emptyName:
                return "A workspace needs a name."
            case .duplicateName(let name):
                return "A workspace called “\(name)” already exists. Pick a different name."
            case .duplicateShortcut(let shortcut):
                return "Another workspace already uses \(shortcut) to restore."
            case .reservedShortcut(let shortcut, let owner):
                return "\(shortcut) is reserved by macOS (\(owner)). Pick another."
            case .conflictingShortcut(let shortcut, let other):
                return "\(shortcut) is already used by \(other). Pick another."
            case .shortcutNeedsModifier:
                return "A workspace shortcut needs at least one modifier (⌘, ⌥, ⌃ or ⇧) — a bare key would steal normal typing."
            case .builtInCannotBeDeleted:
                return "Built-in workspaces can’t be deleted."
            case .saveFailed(let message):
                return "Couldn’t save the workspace: \(message)"
            case .notFound:
                return "That workspace no longer exists."
            }
        }
    }

    /// What one restore actually did. Every list is reported, never
    /// summarised away: a missing app is named, not hidden in a
    /// "some apps failed" count.
    struct RestoreResult: Sendable {
        /// The workspace this result belongs to: async
        /// amendments (a launch that reports failure late, the
        /// deferred layout apply) key on this id, never on the
        /// display name, which need not be unique.
        var workspaceID: UUID
        var workspaceName: String
        var openedApps: [String]
        /// Bundle IDs parallel to `openedApps`: two apps can
        /// share a display name, so a late launch failure removes
        /// its own entry by bundle ID, not the first name match.
        var openedAppBundleIDs: [String]
        var missingApps: [String]
        var failedApps: [String]
        var openedFolders: [String]
        var missingFolders: [String]
        /// Folders that exist but Finder refused to open —
        /// reported as "couldn't open", never as "no longer there".
        var failedFolders: [String]
        var layoutApplied: Int
        var layoutSkipped: Int
        /// Why window positions were not restored, if they were not
        /// attempted at all (nil when they were attempted, even if
        /// every window was skipped).
        var layoutNotAttempted: String?

        /// One plain sentence for the panel banner, e.g. "Opened 3
        /// apps and 2 folders. Window positions restored for 2 apps."
        var summary: String {
            var parts: [String] = []
            var opened: [String] = []
            if !openedApps.isEmpty { opened.append("\(openedApps.count) app\(openedApps.count == 1 ? "" : "s")") }
            if !openedFolders.isEmpty { opened.append("\(openedFolders.count) folder\(openedFolders.count == 1 ? "" : "s")") }
            if !opened.isEmpty { parts.append("Opened \(opened.joined(separator: " and ")).") }
            if !missingApps.isEmpty {
                parts.append("\(missingApps.count) app\(missingApps.count == 1 ? "" : "s") not found: \(missingApps.joined(separator: ", ")).")
            }
            if !failedApps.isEmpty {
                parts.append("Couldn’t open \(failedApps.count) app\(failedApps.count == 1 ? "" : "s"): \(failedApps.joined(separator: ", ")).")
            }
            if !missingFolders.isEmpty {
                parts.append("\(missingFolders.count) folder\(missingFolders.count == 1 ? "" : "s") no longer there: \(missingFolders.joined(separator: ", ")).")
            }
            if !failedFolders.isEmpty {
                parts.append("Couldn’t open \(failedFolders.count) folder\(failedFolders.count == 1 ? "" : "s"): \(failedFolders.joined(separator: ", ")).")
            }
            if layoutApplied > 0 {
                parts.append("Window positions restored for \(layoutApplied) app\(layoutApplied == 1 ? "" : "s").")
            }
            if layoutSkipped > 0 {
                parts.append("\(layoutSkipped) window\(layoutSkipped == 1 ? "" : "s") couldn’t be moved.")
            }
            if let layoutNotAttempted { parts.append(layoutNotAttempted) }
            if parts.isEmpty { return "“\(workspaceName)” has no apps or folders to open yet." }
            return parts.joined(separator: " ")
        }
    }

    /// The three built-in workspaces. Seeded on first
    /// load; never deleted. Their
    /// app/folder lists start empty — they are starting points the
    /// user fills in, not fake data pretending to know their setup.
    /// Default shortcuts ⌥⇧1/2/3: free of the macOS-reserved list and
    /// of the other NotchDesk defaults.
    static let builtInDefinitions: [(name: String, context: String, shortcut: HotkeyConflict.Shortcut)] = [
        ("College", "Classes, assignments and study.", HotkeyConflict.Shortcut(option: true, shift: true, key: "1")),
        ("Programming", "Code, repos and dev tools.", HotkeyConflict.Shortcut(option: true, shift: true, key: "2")),
        ("Personal", "Life admin, health and home.", HotkeyConflict.Shortcut(option: true, shift: true, key: "3")),
    ]

    private let storage: Storage
    private let settings: SettingsStore
    private let windows: WindowService

    init(storage: Storage, settings: SettingsStore, windows: WindowService) {
        self.storage = storage
        self.settings = settings
        self.windows = windows
        load()
        syncActiveFromSettings()
    }

    // MARK: - Load / reload

    private func load(seedIfEmpty: Bool = true) {
        do {
            let rows = try storage.query(
                """
                SELECT id, name, apps, folders, note_ids, git_repo, git_branch, created_at, last_used_at,
                    context_note, git_status, shortcut, widgets, is_builtin, updated_at, window_layout
                FROM workspaces ORDER BY is_builtin DESC, created_at ASC;
                """,
                params: [])
            workspaces = rows.compactMap { row in
                guard let idStr = row["id"]?.asText, let id = UUID(uuidString: idStr),
                      let name = row["name"]?.asText,
                      let created = row["created_at"]?.asTimeInterval else { return nil }
                // Widgets were deduped on load but
                // apps, folders and note IDs were not — a stored
                // list with repeats stayed a list with repeats in
                // memory until the next save. Dedupe all of them
                // here, the same way save canonicalises them.
                let apps = Self.deduped(decodeStrings(row["apps"]?.asText))
                let folders = Self.deduped(decodeStrings(row["folders"]?.asText))
                let noteIDs = Self.canonicalNoteIDs(decodeStrings(row["note_ids"]?.asText).compactMap(UUID.init(uuidString:)))
                // An empty widget list means "all widgets": pre-F15
                // rows were migrated with widgets '[]', and a user can
                // never save zero widgets (the editor keeps at least
                // one), so [] is never a real choice — it is the
                // migration default. Unknown widget ids (a widget
                // removed in a later version) are dropped, not kept.
                // Dedupe on load (first occurrence wins) — a
                // stored list with repeats is no longer a set, and
                // every later save would preserve the duplicates.
                let storedWidgets = Self.deduped(decodeStrings(row["widgets"]?.asText)
                    .filter { WorkspaceWidget(rawValue: $0) != nil })
                let widgetIDs = storedWidgets.isEmpty
                    ? WorkspaceWidget.all.map(\.rawValue) : storedWidgets
                // Updated_at is backfilled by the v4 migration, but a
                // row written before it (or by a failed migration) has
                // NULL: fall back to createdAt rather than dropping
                // the workspace.
                let updated = row["updated_at"]?.asTimeInterval.map { Date(timeIntervalSince1970: $0) }
                    ?? Date(timeIntervalSince1970: created)
                let lastUsed = row["last_used_at"]?.asTimeInterval.map { Date(timeIntervalSince1970: $0) }
                let layout = (row["window_layout"]?.asText ?? "{}").data(using: .utf8)
                    .flatMap { try? JSONDecoder().decode([String: WindowFrame].self, from: $0) } ?? [:]
                // A row with no linked repo must not carry a
                // git snapshot (rows written before unlink cleared
                // it) — drop it on load rather than exporting a
                // branch for a repo that is no longer linked.
                let repoPath = row["git_repo"]?.asText.flatMap {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
                }
                return Workspace(id: id, name: name, appBundleIDs: apps, folders: folders,
                                 noteIDs: noteIDs, gitRepoPath: repoPath,
                                 gitBranch: repoPath == nil ? nil : row["git_branch"]?.asText,
                                 createdAt: Date(timeIntervalSince1970: created), lastUsedAt: lastUsed,
                                 contextNote: row["context_note"]?.asText,
                                 gitStatus: repoPath == nil ? nil : row["git_status"]?.asText,
                                 shortcut: row["shortcut"]?.asText.flatMap(HotkeyConflict.Shortcut.init(encoded:)),
                                 widgetIDs: widgetIDs,
                                 isBuiltIn: (row["is_builtin"]?.asInt ?? 0) != 0,
                                 updatedAt: updated, windowLayout: layout)
            }
            sortWorkspaces()
            loadFailed = false
            if seedIfEmpty {
                seedMissingBuiltIns()
                // A partially-seeded built-in was appended
                // after the customs; sort again so it takes its
                // spec position now, not only after a relaunch.
                sortWorkspaces()
            }
        } catch {
            workspaces = []
            loadFailed = true
        }
    }

    /// Built-ins first in spec order (College / Programming /
    /// personal), then customs in creation order. The SQL ORDER BY
    /// only guarantees built-ins before customs; ties in
    /// created_at (seeded within one second) would otherwise leave
    /// the three in arbitrary order. Called after load and again
    /// after seeding.
    private func sortWorkspaces() {
        let builtInOrder = Self.builtInDefinitions.map(\.name)
        workspaces.sort {
            switch ($0.isBuiltIn, $1.isBuiltIn) {
            case (true, true):
                return (builtInOrder.firstIndex(of: $0.name) ?? Int.max)
                    < (builtInOrder.firstIndex(of: $1.name) ?? Int.max)
            case (true, false): return true
            case (false, true): return false
            case (false, false): return $0.createdAt < $1.createdAt
            }
        }
    }

    /// First-occurrence-wins dedupe, order preserved.
    private static func deduped(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    // Canonical stored orders: the editor passes Sets as
    // arrays, whose order is arbitrary. Apps and notes sort
    // deterministically; widgets follow WorkspaceWidget.all
    // order. Duplicates are dropped in all three.
    private static func canonicalAppIDs(_ appBundleIDs: [String]) -> [String] {
        deduped(appBundleIDs).sorted()
    }

    private static func canonicalNoteIDs(_ noteIDs: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        return noteIDs.filter { seen.insert($0).inserted }
            .sorted { $0.uuidString < $1.uuidString }
    }

    private static func canonicalWidgetIDs(_ widgetIDs: [String]) -> [String] {
        let valid = Set(widgetIDs.filter { WorkspaceWidget(rawValue: $0) != nil })
        return WorkspaceWidget.all.map(\.rawValue).filter { valid.contains($0) }
    }

    /// Re-reads from SQLite (panel Retry button after a load failure).
    func reload() {
        load()
        syncActiveFromSettings()
    }

    /// Clears the restore-result banner (panel Dismiss button).
    func clearLastRestore() { lastRestore = nil }

    /// Seeds any built-in workspace that is missing (first launch, or
    /// A partial seed after a failed write). Never duplicates: a
    /// built-in is seeded only when no built-in row with its name
    /// exists — and never past three built-ins in total. A
    /// built-in renamed onto another built-in's name (possible before
    /// duplicate-name rejection) already fills its slot by count,
    /// even though its old name looks "missing": seeding it would
    /// create a phantom fourth built-in. A dedicated stable-key
    /// column was considered instead and rejected: duplicate
    /// rejection makes the rename unreachable going forward, and the
    /// count guard covers databases renamed before this fix. Runs
    /// from load only, never from the save-failure reconcile path
    /// (which passes seedIfEmpty: false), so a failing database
    /// cannot loop seed → save-fail → reload → seed.
    private func seedMissingBuiltIns() {
        for definition in Self.builtInDefinitions {
            guard !workspaces.contains(where: { $0.isBuiltIn && $0.name == definition.name }) else { continue }
            guard workspaces.filter(\.isBuiltIn).count < Self.builtInDefinitions.count else { continue }
            // The built-in shortcut goes through the same
            // validation as a user-picked one. If a future macOS
            // reserves ⌥⇧1/2/3, or another workspace already holds
            // the combination, the built-in is seeded WITHOUT the
            // Shortcut and the reason is surfaced — seeding a
            // conflicting hotkey would fail registration silently
            // (the class). Note appShortcutsProvider is wired
            // by AppState after init, so at first-launch seed time
            // this covers the reserved list, the modifier rule and
            // workspace duplicates; registration-failure surfacing
            // covers a clash with an app shortcut.
            let shortcutProblem = shortcutError(definition.shortcut, excluding: nil)
            let workspace = Workspace(name: definition.name, contextNote: definition.context,
                                      shortcut: shortcutProblem == nil ? definition.shortcut : nil,
                                      isBuiltIn: true)
            workspaces.append(workspace)
            // A failed seed save leaves saveError set; the missing
            // built-in is seeded again on the next load, not here.
            let saved = save(workspace)
            if saved, let shortcutProblem {
                saveError = "The \(definition.name) workspace was added without its "
                    + "\(definition.shortcut.description) shortcut: "
                    + (shortcutProblem.errorDescription ?? "the shortcut is unavailable.")
                    + " Pick another in Edit."
            }
        }
    }

    /// The active workspace from Settings, or nil. A stored id that
    /// no longer exists (workspace deleted) is cleared, not kept as a
    /// dangling reference.
    /// Internal (not private) so AppState.resetSettings can
    /// re-sync after a settings reset nils the stored id (
    /// extends the service otherwise keeps a stale active
    /// workspace the dashboard still shows).
    func syncActiveFromSettings() {
        let previousID = activeWorkspace?.id
        if let id = settings.activeWorkspaceID,
           let found = workspaces.first(where: { $0.id == id }) {
            activeWorkspace = found
        } else {
            if settings.activeWorkspaceID != nil {
                settings.activeWorkspaceID = nil
                settings.save()
            }
            activeWorkspace = nil
        }
        // A reset that clears the active workspace is a
        // real switch to "none": fire the change handler like
        // setActive does, so workspaceSwitched consumers do not
        // keep acting on the stale workspace. In init the handler
        // is not wired yet, so this is a no-op there.
        if previousID != activeWorkspace?.id {
            onActiveWorkspaceChange?(activeWorkspace?.id)
        }
    }

    /// Keeps the published active-workspace copy in step after an
    /// edit or enrichment rewrote that workspace's row: without
    /// this the dashboard kept showing the pre-edit name/widgets
    /// (activeWorkspace is a value copy, not a reference).
    private func refreshActiveCopy() {
        guard let id = activeWorkspace?.id,
              let current = workspaces.first(where: { $0.id == id }) else { return }
        activeWorkspace = current
    }

    func workspace(withID id: UUID) -> Workspace? {
        workspaces.first { $0.id == id }
    }

    var customCount: Int { workspaces.filter { !$0.isBuiltIn }.count }

    // MARK: - Create / update / delete

    @discardableResult
    func create(name: String, appBundleIDs: [String] = [], folders: [String] = [],
                noteIDs: [UUID] = [], gitRepoPath: String? = nil, contextNote: String? = nil,
                shortcut: HotkeyConflict.Shortcut? = nil,
                widgetIDs: [String] = WorkspaceWidget.all.map(\.rawValue)) -> Result<Workspace, WorkspaceSaveError> {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return .failure(.emptyName) }
        // Names are unique (case-insensitive, across built-ins
        // and customs alike). Two rows with one name show as identical
        // rows in the panel, and the restore-failure handler amends by
        // name — so a duplicate name can amend the wrong result.
        if workspaces.contains(where: { $0.name.lowercased() == cleanName.lowercased() }) {
            return .failure(.duplicateName(cleanName))
        }
        if let error = shortcutError(shortcut, excluding: nil) { return .failure(error) }
        let cleanFolders = folders.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let cleanWidgets = Self.canonicalWidgetIDs(widgetIDs)
        let workspace = Workspace(name: cleanName, appBundleIDs: Self.canonicalAppIDs(appBundleIDs),
                                  folders: cleanFolders,
                                  noteIDs: Self.canonicalNoteIDs(noteIDs),
                                  gitRepoPath: gitRepoPath?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank,
                                  contextNote: contextNote?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank,
                                  shortcut: shortcut,
                                  widgetIDs: cleanWidgets.isEmpty ? WorkspaceWidget.all.map(\.rawValue) : cleanWidgets)
        workspaces.append(workspace)
        guard save(workspace) else {
            return .failure(.saveFailed(saveError ?? "Unknown database error."))
        }
        enrichAfterSave(workspace, previousApps: [], previousRepoPath: nil)
        return .success(workspace)
    }

    /// Edits a workspace. A call that changes nothing is a no-op: it
    /// must not rewrite the row or bump updatedAt (same rule as
    /// notesService.update / SnippetsService.update — the editor
    /// sheet's save fires on dismiss, and a no-op save reordering the
    /// list is a glitch). Built-ins can be edited (rename, apps,
    /// Shortcut) but never deleted.
    @discardableResult
    func update(_ workspace: Workspace, name: String, appBundleIDs: [String] = [],
                folders: [String] = [], noteIDs: [UUID] = [], gitRepoPath: String? = nil,
                contextNote: String? = nil, shortcut: HotkeyConflict.Shortcut? = nil,
                widgetIDs: [String] = WorkspaceWidget.all.map(\.rawValue)) -> Result<Workspace, WorkspaceSaveError> {
        guard let idx = workspaces.firstIndex(where: { $0.id == workspace.id }) else {
            return .failure(.notFound)
        }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return .failure(.emptyName) }
        // Same duplicate rule as create, excluding the workspace
        // being edited — renaming to its own name (even a case-only
        // change) is not a duplicate of itself.
        if workspaces.contains(where: { $0.id != workspace.id && $0.name.lowercased() == cleanName.lowercased() }) {
            return .failure(.duplicateName(cleanName))
        }
        if let error = shortcutError(shortcut, excluding: workspace.id) { return .failure(error) }
        let cleanFolders = folders.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let cleanWidgets = Self.canonicalWidgetIDs(widgetIDs)
        var updated = workspaces[idx]
        updated.name = cleanName
        updated.appBundleIDs = Self.canonicalAppIDs(appBundleIDs)
        updated.folders = cleanFolders
        updated.noteIDs = Self.canonicalNoteIDs(noteIDs)
        updated.gitRepoPath = gitRepoPath?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
        // The Git snapshot belongs to the previously linked
        // repo. Unlinking (path becomes nil) or linking a
        // different folder clears branch/status at once, instead
        // of storing/showing the old repo's snapshot until the
        // async refresh happens to replace it.
        if updated.gitRepoPath != workspaces[idx].gitRepoPath {
            updated.gitBranch = nil
            updated.gitStatus = nil
        }
        updated.contextNote = contextNote?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
        updated.shortcut = shortcut
        updated.widgetIDs = cleanWidgets.isEmpty ? WorkspaceWidget.all.map(\.rawValue) : cleanWidgets
        // A layout for apps that are no longer in the workspace is
        // stale: prune it now, before saving, so restore never tries
        // to move a window for an app the workspace no longer opens.
        updated.windowLayout = updated.windowLayout.filter { updated.appBundleIDs.contains($0.key) }
        // The editor holds apps/notes/widgets in Sets, so
        // the order it passes is arbitrary. Incoming lists are
        // canonicalised above, and the no-op check compares those
        // three as sets, so an unchanged edit can never bump
        // updatedAt or scramble the stored order just because a
        // set enumerated differently (or a legacy row is stored
        // in a non-canonical order).
        guard updated.name != workspaces[idx].name
                || Set(updated.appBundleIDs) != Set(workspaces[idx].appBundleIDs)
                || updated.folders != workspaces[idx].folders
                || Set(updated.noteIDs) != Set(workspaces[idx].noteIDs)
                || updated.gitRepoPath != workspaces[idx].gitRepoPath
                || updated.contextNote != workspaces[idx].contextNote
                || updated.shortcutEncoded != workspaces[idx].shortcutEncoded
                || Set(updated.widgetIDs) != Set(workspaces[idx].widgetIDs)
                || updated.windowLayout != workspaces[idx].windowLayout else {
            return .success(workspaces[idx]) // Unchanged: no rewrite, no updatedAt bump
        }
        let previousApps = workspaces[idx].appBundleIDs
        let previousRepoPath = workspaces[idx].gitRepoPath
        updated.updatedAt = Date()
        workspaces[idx] = updated
        guard save(updated) else {
            // Save reconciled memory with disk; keep the active
            // copy in step with whatever survived.
            refreshActiveCopy()
            return .failure(.saveFailed(saveError ?? "Unknown database error."))
        }
        refreshActiveCopy()
        enrichAfterSave(updated, previousApps: previousApps, previousRepoPath: previousRepoPath)
        return .success(updated)
    }

    /// Deletes a workspace. Built-ins are refused (the panel disables
    /// their Delete button; this is the backstop). Deleting the active
    /// workspace clears the active workspace. Returns false when the
    /// workspace is built-in or no longer exists.
    @discardableResult
    func delete(_ workspace: Workspace) -> Bool {
        guard let idx = workspaces.firstIndex(where: { $0.id == workspace.id }) else { return false }
        guard !workspaces[idx].isBuiltIn else { return false }
        let wasActive = activeWorkspace?.id == workspace.id
        // The SQL DELETE runs first — the old code cleared
        // the active selection before it, so a failed delete
        // left the user with no active workspace even though
        // the workspace was still on disk (load restored it
        // to the list but not to active).
        do {
            try storage.execute("DELETE FROM workspaces WHERE id = ?;", params: [.text(workspace.id.uuidString)])
        } catch {
            saveError = error.localizedDescription
            load(seedIfEmpty: false) // Reconcile memory with disk
            return false
        }
        workspaces.remove(at: idx)
        if wasActive { setActive(nil) }
        saveError = nil
        return true
    }

    /// Makes a workspace the active one (dashboard shows its
    /// widgets). Restore also calls this — activating without
    /// launching anything is the separate "Make active" action.
    /// Called when the active workspace changes (the
    /// workspaceSwitched trigger). Wired by AppState to
    /// AutomationService. Nil by default; called after the state is
    /// saved, so a handler reading the active workspace sees the new
    /// one, not the old one.
    var onActiveWorkspaceChange: ((UUID?) -> Void)?

    func setActive(_ workspace: Workspace?) {
        // Restoring / re-activating the already-active workspace
        // is not a switch — without this guard it fired a
        // workspaceSwitched event (and duplicate recipe actions) for a
        // switch that never happened. The guard requires BOTH the
        // published state and the persisted setting to already agree:
        // If Settings were reset externally the persisted id
        // May disagree with the published one, and the set must still
        // go through to re-sync them.
        guard activeWorkspace?.id != workspace?.id
                || settings.activeWorkspaceID != workspace?.id else { return }
        // Switching workspace (or deactivating) invalidates
        // A layout apply still pending from an earlier restore —
        // applying A's layout after the user moved to B would yank
        // Windows for a workspace that is no longer active.
        // Restore schedules its own apply after calling
        // setActive, so its token is set after this and is
        // unaffected. A no-op set (already active) returns above
        // and leaves a pending apply alone.
        pendingLayoutToken = nil
        settings.activeWorkspaceID = workspace?.id
        settings.save()
        activeWorkspace = workspace
        onActiveWorkspaceChange?(workspace?.id)
    }

    /// Validates a per-workspace shortcut, or returns nil when it is
    /// usable. Empty (nil) means "no shortcut" and is always valid.
    /// Checks, in order: at least one modifier (a bare key would steal
    /// typing), the macOS-reserved list, the app's other shortcuts,
    /// and other workspaces' shortcuts.
    /// - Parameter excluding: the workspace being edited, whose own
    /// Shortcut must not count as a duplicate of itself.
    func shortcutError(_ shortcut: HotkeyConflict.Shortcut?, excluding id: UUID?) -> WorkspaceSaveError? {
        guard let shortcut else { return nil }
        guard shortcut.command || shortcut.option || shortcut.control || shortcut.shift else {
            return .shortcutNeedsModifier
        }
        if let owner = HotkeyConflict.reserved.first(where: { $0.0 == shortcut })?.1 {
            return .reservedShortcut(shortcut.description, owner)
        }
        if let clash = appShortcutsProvider?().first(where: { $0.value == shortcut }) {
            return .conflictingShortcut(shortcut.description, clash.key)
        }
        if workspaces.contains(where: { $0.id != id && $0.shortcut == shortcut }) {
            // Workspace-vs-workspace clash is a duplicate: the
            // .duplicateShortcut message is workspace-specific
            // ("Another workspace already uses …")..conflictingShortcut
            // stays for clashes with the app's other shortcuts (above).
            return .duplicateShortcut(shortcut.description)
        }
        return nil
    }

    // MARK: - Restore

    /// restores a workspace in one click: launches its apps, opens
    /// its folders in Finder, makes it the active workspace, and —
    /// on Pro, when a layout was captured and Accessibility allows —
    /// puts each app's window back where it was. Never throws: every
    /// per-item outcome is reported in the returned result, and the
    /// Panel shows it. A failed lastUsedAt write does not fail the
    /// restore — the apps still launch; saveError carries the trace.
    /// The layout part is asynchronous: the launched apps do
    /// not exist yet when restore returns, so the layout is applied
    /// after a bounded wait and the counts land in `lastRestore`
    /// Then — the returned result's layout fields are the interim
    /// state ("still launching"), not the final counts.
    @discardableResult
    func restore(_ workspace: Workspace) -> RestoreResult {
        guard let idx = workspaces.firstIndex(where: { $0.id == workspace.id }) else {
            return RestoreResult(workspaceID: workspace.id, workspaceName: workspace.name,
                                 openedApps: [], openedAppBundleIDs: [], missingApps: [],
                                 failedApps: [], openedFolders: [], missingFolders: [],
                                 failedFolders: [],
                                 layoutApplied: 0, layoutSkipped: 0, layoutNotAttempted: nil)
        }
        // A newer restore supersedes any layout apply still pending
        // from an earlier one (its token no longer matches).
        pendingLayoutToken = nil
        var current = workspaces[idx]
        // The last-used update used to be written to memory
        // before save ran, and a failed save left the restore
        // launching from a stale in-memory copy the disk never
        // had. Commit the in-memory change only when the save
        // succeeds; on failure the stored copy stands (and the
        // failure is in saveError — the restore itself still
        // proceeds, since the apps and folders are unchanged by
        // this write).
        let previousLastUsed = current.lastUsedAt
        current.lastUsedAt = Date()
        if save(current) {
            workspaces[idx] = current
        } else {
            current.lastUsedAt = previousLastUsed
        }
        setActive(current)
        // Captured by the launch completion handlers below: `let`s,
        // so no mutable local is captured by an escaping closure.
        // The id, not the name, identifies this restore.
        let workspaceID = current.id

        var openedApps: [String] = []
        var openedAppBundleIDs: [String] = []
        var missingApps: [String] = []
        for bundleID in current.appBundleIDs {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                missingApps.append(Self.displayName(for: bundleID))
                continue
            }
            // The completion-handler variant: a launch that fails
            // (app moved, broken, permission) reports back, and the
            // app moves from "opened" to "failed" in the published
            // result — the panel's summary updates rather than
            // claiming an app opened when it did not. Launching an
            // already-running app brings it forward.
            let name = Self.displayName(for: bundleID)
            openedApps.append(name)
            openedAppBundleIDs.append(bundleID)
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
                guard let self, error != nil else { return }
                DispatchQueue.main.async {
                    // Only amend the result this launch belongs to,
                    // keyed on workspace id + bundle ID: the
                    // user may have restored another workspace
                    // before this launch reported back, workspace
                    // names need not be unique, and two apps can
                    // share a display name. Matching on names could
                    // amend the wrong result or remove the wrong
                    // app from it.
                    guard var last = self.lastRestore, last.workspaceID == workspaceID else { return }
                    guard let at = last.openedAppBundleIDs.firstIndex(of: bundleID) else { return }
                    last.openedAppBundleIDs.remove(at: at)
                    if at < last.openedApps.count { last.openedApps.remove(at: at) }
                    last.failedApps.append(name)
                    self.lastRestore = last
                }
            }
        }
        var openedFolders: [String] = []
        var missingFolders: [String] = []
        var failedFolders: [String] = []
        for folder in current.folders {
            let name = URL(fileURLWithPath: folder).lastPathComponent
            guard FileManager.default.fileExists(atPath: folder) else {
                missingFolders.append(name)
                continue
            }
            // Opening a folder URL opens it in Finder. A folder
            // that exists but refuses to open is a failure, not
            // "no longer there".
            if NSWorkspace.shared.open(URL(fileURLWithPath: folder)) {
                openedFolders.append(name)
            } else {
                failedFolders.append(name)
            }
        }

        var layoutApplied = 0
        var layoutSkipped = 0
        var layoutNotAttempted: String?
        if current.windowLayout.isEmpty {
            // Say exactly why, not just "no layout": the reason is
            // observable here (no apps / Accessibility denied /
            // nothing was captured at save time).
            if current.appBundleIDs.isEmpty {
                layoutNotAttempted = "This workspace has no apps, so there are no window positions to restore."
            } else if !accessibilityTrusted() {
                layoutNotAttempted = "Window positions need Accessibility — grant it in Privacy Centre and save the workspace again to capture them."
            } else {
                layoutNotAttempted = "No window layout was captured when this workspace was saved."
            }
        } else if !accessibilityTrusted() {
            // No point waiting for apps to launch when the layout
            // can never be applied: say why now, instead of
            // reporting "couldn't be moved" after a pointless wait.
            layoutNotAttempted = "Window positions need Accessibility — grant it in Privacy Centre and save the workspace again to capture them."
        } else {
            // The apps launched above do not exist yet —
            // openApplication returns immediately — so applying
            // the layout here would skip every window. Defer it:
            // ScheduleLayoutApply waits (bounded) for the
            // launched apps to show a focused window, applies
            // the layout, and updates lastRestore. Until then
            // the banner says the positions are still coming,
            // never "couldn't be moved" for apps that simply
            // had not launched yet.
            layoutNotAttempted = "Restoring window positions — your apps are still launching."
            scheduleLayoutApply(for: current)
        }

        let result = RestoreResult(workspaceID: current.id, workspaceName: current.name,
                                   openedApps: openedApps, openedAppBundleIDs: openedAppBundleIDs,
                                   missingApps: missingApps, failedApps: [],
                                   openedFolders: openedFolders, missingFolders: missingFolders,
                                   failedFolders: failedFolders,
                                   layoutApplied: layoutApplied, layoutSkipped: layoutSkipped,
                                   layoutNotAttempted: layoutNotAttempted)
        lastRestore = result
        return result
    }

    /// Applies a saved window layout after the apps launched by
    /// restore have had time to appear. The launch calls
    /// return immediately, so applying the layout synchronously
    /// always skipped every window for freshly launched apps.
    /// Polls off the main thread until every launched app with a
    /// saved frame has a focused window, or the bounded timeout
    /// expires, then applies whatever appeared and publishes the
    /// counts into `lastRestore`. The token guard runs on the main
    /// queue before anything is applied: a newer restore replaces
    /// the token, so a stale completion can never move windows for
    /// an old restore, and it can never rewrite a newer banner.
    /// Switching workspace also invalidates the pending
    /// apply (setActive clears the token), and the apply re-checks
    /// that the workspace is still active before moving anything.
    /// Accessibility is re-checked at apply time — if it was
    /// revoked since restore started, the reason is stated instead
    /// of "couldn't be moved" (the wording, for this path).
    private func scheduleLayoutApply(for workspace: Workspace) {
        let token = UUID()
        pendingLayoutToken = token
        let layout = workspace.windowLayout
        let workspaceID = workspace.id
        // Only apps this restore launched can appear: layout entries
        // for apps not in the workspace are skipped by applyLayout
        // without waiting for them.
        let waitFor = Set(layout.keys).intersection(workspace.appBundleIDs)
        let timeout = layoutWaitTimeout
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                guard let self else { return }
                if waitFor.allSatisfy({ self.windows.hasFocusedWindow(for: $0) }) { break }
                Thread.sleep(forTimeInterval: 0.25)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingLayoutToken == token else { return }
                self.pendingLayoutToken = nil
                // The workspace may have been deleted while the apps
                // were launching: a deleted workspace's layout must
                // never move windows after the fact, and its banner
                // must not stay on "still launching" forever.
                guard let current = self.workspaces.first(where: { $0.id == workspaceID }) else {
                    if self.lastRestore?.workspaceID == workspaceID { self.lastRestore = nil }
                    return
                }
                // Keyed on workspace id, not name.
                guard var last = self.lastRestore, last.workspaceID == workspaceID else { return }
                // The user may have switched workspace during
                // the wait without a newer restore — setActive clears
                // the token, but any path that changes the active
                // workspace must still be caught here. A layout is
                // never applied for a workspace that is no longer
                // active. (Manual window moves during the wait have
                // no detection — there is no AX move observer — so
                // A move the user made by hand in those seconds can
                // still be undone by the apply; the wait is bounded
                // and the apply only ever targets the active
                // workspace's saved layout.)
                guard self.activeWorkspace?.id == workspaceID else {
                    last.layoutApplied = 0
                    last.layoutSkipped = 0
                    last.layoutNotAttempted = "Window positions were not restored because you switched to another workspace while its apps were launching."
                    self.lastRestore = last
                    return
                }
                // The workspace was edited while its apps
                // launched — the captured layout no longer matches
                // its stored layout/app set, so applying it would
                // move windows for a setup the user already changed.
                guard current.windowLayout == layout else {
                    last.layoutApplied = 0
                    last.layoutSkipped = 0
                    last.layoutNotAttempted = "Window positions were not restored because the workspace changed while its apps were launching."
                    self.lastRestore = last
                    return
                }
                if !self.accessibilityTrusted() {
                    last.layoutApplied = 0
                    last.layoutSkipped = 0
                    last.layoutNotAttempted = "Window positions need Accessibility — grant it in Privacy Centre and save the workspace again to capture them."
                    self.lastRestore = last
                    return
                }
                let applied = self.windows.applyLayout(layout)
                last.layoutApplied = applied.applied
                last.layoutSkipped = applied.skipped
                last.layoutNotAttempted = nil
                self.lastRestore = last
            }
        }
    }

    // MARK: - Git info

    /// marker appended to a kept snapshot after a failed refresh
    /// , so the row states the snapshot is last-known rather
    /// than current. Appended at most once, so repeated failures
    /// never stack markers.
    static let gitStaleMarker = " · last known — refresh failed"

    /// Test seam for the Git read (same pattern as
    /// accessibilityTrusted): production reads the real repo;
    /// tests substitute a fixed result so the apply rules
    /// can be exercised without a real repository.
    var gitStatusReader: @Sendable (URL) -> GitStatus? = { GitStatusReader.read(at: $0) }

    /// Re-reads the Git branch/status for a workspace's repo on a
    /// background queue and updates the stored snapshot when it
    /// changed. Called after a save with a repo path, and by the
    /// editor's Refresh button. The result is re-validated at
    /// completion: if the linked path changed while the
    /// read ran, the stale result is dropped. A failed read keeps
    /// the last-known snapshot, marked stale; it clears
    /// only when the path is provably no longer a repo. Never
    /// bumps updatedAt: a refresh is not an edit.
    func refreshGitInfo(for workspace: Workspace) {
        guard let repoPath = workspace.gitRepoPath, !repoPath.isEmpty else { return }
        let reader = gitStatusReader
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let status = reader(URL(fileURLWithPath: repoPath))
            DispatchQueue.main.async {
                self?.applyGitRefresh(workspaceID: workspace.id, repoPath: repoPath, status: status)
            }
        }
    }

    /// Applies one completed Git read. Internal (not private) so
    /// tests can drive the staleness rules deterministically
    /// instead of racing the background queue. Returns true when
    /// the stored snapshot changed.
    @discardableResult
    func applyGitRefresh(workspaceID: UUID, repoPath: String, status: GitStatus?) -> Bool {
        guard let idx = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return false }
        // The repo path this read was for is no longer the
        // linked path (edited/unlinked meanwhile) — dropping the
        // result is the only correct move; writing it would put
        // the old repo's branch on the new folder.
        guard workspaces[idx].gitRepoPath == repoPath else { return false }

        let newBranch: String?
        let newStatus: String?
        if let status, status.statusKnown {
            newBranch = status.branch
            newStatus = status.summary
        } else if let status {
            // Branch read from.git/HEAD, but `git status` failed
            // or timed out: the branch is a fresh fact, the
            // counts are not. Same ref as the stored snapshot:
            // Keep the last-known counts, marked stale, rather
            // than erasing a correct "Clean" on a timeout. A
            // different ref cannot inherit the old counts.
            // A tag HEAD is a ref too — "On tag v1.0" keeps its
            // counts the same way a branch or detached HEAD does.
            // (FR22-B1: the first draft of this fix used `kept`
            // Before its `if let` bound it — a compile error
            // caught on re-read. `kept` is bound first here.)
            let kept = workspaces[idx].gitStatus
            let sameRef: Bool
            if let branch = status.branch {
                sameRef = branch == workspaces[idx].gitBranch
            } else if status.isDetached {
                sameRef = kept?.hasPrefix("Detached HEAD") ?? false
            } else if let tag = status.tag {
                sameRef = kept?.hasPrefix("On tag \(tag)") ?? false
            } else {
                sameRef = false
            }
            if let kept, sameRef {
                newBranch = status.branch
                newStatus = Self.markedStale(kept)
            } else {
                newBranch = status.branch
                newStatus = status.summary // Includes "status unknown"
            }
        } else if Self.isProvablyNotRepo(repoPath) {
            // Folder or.git is gone: the snapshot describes a
            // repo that no longer exists there — clear it.
            newBranch = nil
            newStatus = nil
        } else {
            // .git exists but HEAD could not be read (permissions,
            // corruption): transient/unknown, not proof the repo
            // is gone. Keep the last-known snapshot, marked stale.
            guard let kept = workspaces[idx].gitStatus else { return false }
            newBranch = workspaces[idx].gitBranch
            newStatus = Self.markedStale(kept)
        }
        guard workspaces[idx].gitBranch != newBranch
                || workspaces[idx].gitStatus != newStatus else { return false }
        workspaces[idx].gitBranch = newBranch
        workspaces[idx].gitStatus = newStatus
        let saved = save(workspaces[idx])
        refreshActiveCopy()
        return saved
    }

    private static func markedStale(_ summary: String) -> String {
        summary.hasSuffix(gitStaleMarker) ? summary : summary + gitStaleMarker
    }

    /// True only when the path cannot be a repo: the folder is
    /// gone, or it has no `.git` entry at all. A `.git` that
    /// exists but cannot be read is NOT proof.
    private static func isProvablyNotRepo(_ repoPath: String) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: repoPath) else { return true }
        return !fm.fileExists(atPath: (repoPath as NSString).appendingPathComponent(".git"))
    }

    // MARK: - Running apps (for the editor)

    /// Regular apps currently running, as (bundleID, display name)
    /// Sorted by name — the editor's "use running apps" list.
    func runningApps() -> [(bundleID: String, name: String)] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> (String, String)? in
                guard let bundleID = app.bundleIdentifier else { return nil }
                return (bundleID, app.localizedName ?? Self.displayName(for: bundleID))
            }
            .sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
    }

    /// Display name for a bundle ID: the app name when installed,
    /// the bundle ID itself when the app is not found (restore
    /// reports it as missing rather than showing a blank name).
    static func displayName(for bundleID: String) -> String {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return url.deletingPathExtension().lastPathComponent
        }
        return bundleID
    }

    // MARK: - Enrichment after save

    /// after a save, refresh the Git snapshot and capture the window
    /// layout on background queues — both are slow or permission-gated
    /// and must never block the editor's Save. Only runs when the
    /// inputs changed (new workspace, different apps or repo path):
    /// An unchanged edit must not re-capture a layout that is already
    /// stored, and a capture that finds nothing (Accessibility
    /// denied) must never erase a stored layout.
    private func enrichAfterSave(_ workspace: Workspace, previousApps: [String], previousRepoPath: String?) {
        if workspace.gitRepoPath != nil
            && (workspace.gitRepoPath != previousRepoPath || workspace.gitStatus == nil) {
            refreshGitInfo(for: workspace)
        }
        if !workspace.appBundleIDs.isEmpty && workspace.appBundleIDs != previousApps {
            captureLayoutAsync(for: workspace)
        }
    }

    /// Captures the frontmost window frame per app in the workspace
    /// and stores it for advanced restore. Runs off the main thread:
    /// Accessibility reads can stall on a hung app, and the editor's
    /// save must never wait for them. A capture that returns empty
    /// (Accessibility denied) leaves any stored layout untouched.
    private func captureLayoutAsync(for workspace: Workspace) {
        let bundleIDs = workspace.appBundleIDs
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let layout = self.windows.captureLayout(for: bundleIDs)
            DispatchQueue.main.async {
                self.applyCapturedLayout(workspaceID: workspace.id, bundleIDs: bundleIDs, layout: layout)
            }
        }
    }

    /// Applies one completed layout capture. Internal so tests
    /// can drive the staleness rule deterministically:
    /// If the workspace's app set changed while the capture ran,
    /// the captured layout describes the old set and is dropped,
    /// never written over the newer edit. An empty capture
    /// (Accessibility denied) leaves any stored layout untouched.
    @discardableResult
    func applyCapturedLayout(workspaceID: UUID, bundleIDs: [String],
                             layout: [String: WindowFrame]) -> Bool {
        guard let idx = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return false }
        guard Set(workspaces[idx].appBundleIDs) == Set(bundleIDs) else { return false }
        // Only frames for apps still in the workspace are stored.
        let pruned = layout.filter { workspaces[idx].appBundleIDs.contains($0.key) }
        guard !pruned.isEmpty, workspaces[idx].windowLayout != pruned else { return false }
        workspaces[idx].windowLayout = pruned
        let saved = save(workspaces[idx])
        refreshActiveCopy()
        return saved
    }

    // MARK: - Persistence

    /// upserts one workspace. Returns false on failure, after
    /// reconciling memory with disk: the in-memory change is dropped
    /// and re-read from SQLite, so a failed write never leaves a
    /// phantom workspace in the list (class, fixed here from the
    /// start). Callers that need to report the failure use the Bool
    /// (create/update return `.saveFailed`); restore ignores it (a
    /// failed lastUsedAt write must not fail the restore itself).
    @discardableResult
    private func save(_ workspace: Workspace) -> Bool {
        do {
            let apps = try JSONEncoder().encode(workspace.appBundleIDs)
            let folders = try JSONEncoder().encode(workspace.folders)
            let noteIDs = try JSONEncoder().encode(workspace.noteIDs.map(\.uuidString))
            let widgets = try JSONEncoder().encode(workspace.widgetIDs)
            let layout = try JSONEncoder().encode(workspace.windowLayout)
            try storage.execute("""
                INSERT INTO workspaces (id, name, apps, folders, note_ids, git_repo, git_branch, created_at, last_used_at,
                    context_note, git_status, shortcut, widgets, is_builtin, updated_at, window_layout)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET name=excluded.name, apps=excluded.apps, folders=excluded.folders,
                note_ids=excluded.note_ids, git_repo=excluded.git_repo, git_branch=excluded.git_branch,
                last_used_at=excluded.last_used_at, context_note=excluded.context_note,
                git_status=excluded.git_status, shortcut=excluded.shortcut, widgets=excluded.widgets,
                is_builtin=excluded.is_builtin, updated_at=excluded.updated_at,
                window_layout=excluded.window_layout;
                """,
                params: [.text(workspace.id.uuidString), .text(workspace.name),
                         .text(String(data: apps, encoding: .utf8) ?? "[]"),
                         .text(String(data: folders, encoding: .utf8) ?? "[]"),
                         .text(String(data: noteIDs, encoding: .utf8) ?? "[]"),
                         workspace.gitRepoPath.map(SQLiteValue.text) ?? .null,
                         workspace.gitBranch.map(SQLiteValue.text) ?? .null,
                         // Timestamps are written as.real and read
                         // through asTimeInterval: the columns
                         // are REAL, and a load guarded on.asInt
                         // would silently drop the row.
                         .real(workspace.createdAt.timeIntervalSince1970),
                         workspace.lastUsedAt.map { SQLiteValue.real($0.timeIntervalSince1970) } ?? .null,
                         workspace.contextNote.map(SQLiteValue.text) ?? .null,
                         workspace.gitStatus.map(SQLiteValue.text) ?? .null,
                         workspace.shortcutEncoded.map(SQLiteValue.text) ?? .null,
                         .text(String(data: widgets, encoding: .utf8) ?? "[]"),
                         .integer(workspace.isBuiltIn ? 1 : 0),
                         .real(workspace.updatedAt.timeIntervalSince1970),
                         .text(String(data: layout, encoding: .utf8) ?? "{}")])
            saveError = nil
            return true
        } catch {
            saveError = error.localizedDescription
            load(seedIfEmpty: false) // Reconcile: drop the unpersisted change
            return false
        }
    }

    private func decodeStrings(_ json: String?) -> [String] {
        guard let json, let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return decoded
    }
}
