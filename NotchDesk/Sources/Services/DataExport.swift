import Foundation
import NotchDeskCore

/// The "Export all my data" bundle.
/// The old export (Panels2.exportData) wrote notes, tasks,
/// Clipboard, snippets and five settings, while the button
/// said "all my data" and the comment claimed it meant all
/// NotchDesk data. Workspaces, automation recipes, shelf
/// references, notification history, pinned projects, hotkeys,
/// trashed items and most settings were missing, and an encode
/// or write failure looked like success. This struct is the
/// whole export, built from AppState so a test can seed data
/// through the real services and assert every section is
/// present — the view only picks the file and reports the
/// result, it never assembles data.
/// What is deliberately NOT in here: calendar events (they
/// live in the system Calendar app, not in NotchDesk — the
/// Privacy Centre copy says so), clipboard images' raw bytes
/// beyond what ClipboardItem already carries (imageData is
/// base64 in the JSON, as before). There is no account and
/// no server copy — the export is everything, because
/// everything is local.
/// Shelf entries are references (paths), not file contents —
/// the shelf never copies files, so neither does the export.
struct DataExport: Codable {
    /// Schema of this bundle, so a future import can tell
    /// A v1 export from a later one. Bump when a section is
    /// added or a model changes shape. no import exists
    /// yet — this bundle is export-only, and nothing in the
    /// app may claim a bundle can be restored from it. Import
    /// is an open item, not a shipped feature.
    var formatVersion: Int
    var exportedAt: Date
    var notes: [Note]
    /// Trashed notes, still inside their 30 days —
    /// marked as trash here, not mixed into `notes`, so an
    /// import can restore them as trash instead of live notes.
    var trashedNotes: [Note]
    var tasks: [TaskItem]
    /// Note: the review said tasks have no trash — that
    /// was stale; tasks the same 30-day trash
    /// as notes/clipboard (schema v6). Trashed tasks
    /// belong in the export as trash, like trashed notes.
    var trashedTasks: [TaskItem]
    var clipboard: [ClipboardItem]
    /// Trashed clipboard items (over-cap/over-age items
    /// are trashed, never hard-deleted — they belong in the
    /// export as trash, not silently dropped).
    var trashedClipboard: [ClipboardItem]
    var snippets: [Snippet]
    var workspaces: [Workspace]
    var automationRecipes: [AutomationRecipe]
    var automationRuns: [AutomationRun]
    var shelfFiles: [ShelfFile]
    var notifications: [AppNotification]
    /// Completed focus sessions (the whole history, not
    /// just today's list) — the one section the export used to
    /// miss entirely.
    var focusSessions: [TimerService.FocusSession]
    /// Dev Mode pinned project folders (dashboard).
    var pinnedDevProjects: [String]
    /// All six global hotkeys, encoded ("option:space").
    var hotkeys: [String: String]
    /// Every persisted setting (SettingsStore.exportDictionary).
    var settings: [String: String]

    /// Builds the bundle from the live services. Reads only —
    /// it never writes, never mutates, and never touches the
    /// server. Trashed clipboard items are loaded first so a
    /// user who never opened the Clipboard panel still exports
    /// their trash (loadTrashed is a plain re-read).
    static func build(appState: AppState) -> DataExport {
        appState.clipboard.loadTrashed()
        appState.notes.loadTrashed()
        appState.tasks.loadTrashed()
        return DataExport(
            formatVersion: 2,
            exportedAt: Date(),
            notes: appState.notes.notes,
            trashedNotes: appState.notes.trashedNotes,
            tasks: appState.tasks.tasks,
            trashedTasks: appState.tasks.trashedTasks,
            clipboard: appState.clipboard.items,
            trashedClipboard: appState.clipboard.trashedItems,
            snippets: appState.snippets.snippets,
            workspaces: appState.workspaces.workspaces,
            automationRecipes: appState.automation.recipes,
            automationRuns: appState.automation.runs,
            shelfFiles: appState.shelf.files,
            notifications: appState.notifications.notifications,
            focusSessions: appState.timer.allSessions(),
            pinnedDevProjects: appState.settings.devPinnedProjects,
            hotkeys: [
                "notch": appState.settings.notchShortcut.encoded,
                "search": appState.settings.searchShortcut.encoded,
                "note": appState.settings.noteShortcut.encoded,
                "pastePrevious": appState.settings.pastePreviousShortcut.encoded,
                "snippets": appState.settings.snippetsShortcut.encoded,
                "calendar": appState.settings.calendarShortcut.encoded,
            ],
            settings: appState.settings.exportDictionary())
    }

    /// Encodes the bundle as sorted, pretty-printed JSON.
    /// Throws — the caller must surface the failure, never
    /// `try?` it away (the old code returned silently
    /// on an encode failure, so a failed export looked done).
    func encode() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}
