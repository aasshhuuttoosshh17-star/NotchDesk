import AppKit
import Combine
import Foundation
import NotchDeskCore

/// Snippets store. The snippets table already exists in the
/// V1 schema; v3 adds trigger / folder / updated_at / last_used_at /
/// use_count (Storage.v3Statements).
/// What this service owns: create / edit / delete, organisation into
/// folders, search across title/body/tags/trigger/folder,
/// trigger uniqueness, and expansion: copy the body to the pasteboard
/// and paste it into the frontmost app when Accessibility allows,
/// otherwise leave it copied and say so plainly (same honest fallback
/// as PasteService — never pretend auto-paste worked).
/// Snippets are unlimited and local-only — there is no sync
/// transport, and nothing here claims one.
/// @unchecked Sendable: state is written on the main
/// queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class SnippetsService: ObservableObject, @unchecked Sendable {
    @Published private(set) var snippets: [Snippet] = []
    /// True when the last load from SQLite failed, so the panel can
    /// show a data error with a retry instead of an empty list that
    /// looks like "no snippets yet" (no silent failures).
    @Published private(set) var loadFailed = false
    /// Last persist failure, if any. Cleared on the next successful
    /// save; the panel shows it as a banner. A failed write also
    /// rolls the in-memory change back, so the list never
    /// shows data the disk does not have — or hides data it does.
    @Published private(set) var saveError: String?

    enum SnippetSaveError: Error, LocalizedError, Equatable {
        case invalidTrigger
        case duplicateTrigger(String)
        case emptySnippet
        case notFound
        /// The write to SQLite failed: the in-memory change
        /// was rolled back, so the editor stays open with the user's
        /// text instead of dismissing onto a snippet that is not
        /// actually saved. Same shape as Workspace/Automation.
        case saveFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidTrigger:
                return "Triggers are 2–32 characters with no spaces, like ;sig."
            case .duplicateTrigger(let trigger):
                return "Another snippet already uses the trigger “\(trigger)”."
            case .emptySnippet:
                return "A snippet needs a title or some text."
            case .notFound:
                return "That snippet no longer exists."
            case .saveFailed(let message):
                return "Couldn’t save the snippet: \(message)"
            }
        }
    }

    enum ExpansionResult {
        /// Body pasted into the frontmost app (Accessibility granted).
        case pasted(Snippet)
        /// Body copied; Accessibility is not granted, so the user
        /// presses ⌘V themselves. The panel says so and links to Settings.
        case copied(Snippet)
        case notFound
        case emptyBody
    }

    private let storage: Storage

    init(storage: Storage) { self.storage = storage; load() }

    // MARK: - Load / reload

    private func load() {
        do {
            let rows = try storage.query(
                "SELECT id, title, body, language, tags, trigger, folder, created_at, updated_at, last_used_at, use_count FROM snippets ORDER BY created_at DESC;",
                params: [])
            snippets = rows.compactMap { row in
                guard let idStr = row["id"]?.asText, let id = UUID(uuidString: idStr),
                      let title = row["title"]?.asText, let body = row["body"]?.asText,
                      let created = row["created_at"]?.asTimeInterval else { return nil }
                let tags = (row["tags"]?.asText ?? "[]").data(using: .utf8)
                    .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
                // Updated_at is backfilled by the v3 migration, but a row
                // written before it (or by a failed migration) has NULL:
                // Fall back to createdAt rather than dropping the snippet.
                let updated = row["updated_at"]?.asTimeInterval.map { Date(timeIntervalSince1970: $0) } ?? Date(timeIntervalSince1970: created)
                let lastUsed = row["last_used_at"]?.asTimeInterval.map { Date(timeIntervalSince1970: $0) }
                return Snippet(id: id, title: title, body: body, language: row["language"]?.asText,
                               tags: tags, createdAt: Date(timeIntervalSince1970: created),
                               trigger: row["trigger"]?.asText, folder: row["folder"]?.asText,
                               updatedAt: updated, lastUsedAt: lastUsed,
                               useCount: Int(row["use_count"]?.asInt ?? 0))
            }
            loadFailed = false
        } catch {
            snippets = []
            loadFailed = true
        }
    }

    /// Re-reads from SQLite (panel Retry button after a load failure).
    func reload() { load() }

    // MARK: - Create / update / delete

    @discardableResult
    func create(title: String, body: String, language: String? = nil,
                tags: [String] = [], trigger: String? = nil,
                folder: String? = nil) -> Result<Snippet, SnippetSaveError> {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBody = body
        let cleanTags = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let cleanFolder = folder?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTrigger = trigger?.trimmingCharacters(in: .whitespacesAndNewlines)

        // A snippet with neither title nor body is nothing to keep.
        // A blank title with a body takes its title from the body's
        // first non-empty line (same pattern as NotesService).
        let finalTitle: String
        if !cleanTitle.isEmpty {
            finalTitle = cleanTitle
        } else if let firstLine = cleanBody.components(separatedBy: .newlines).first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            finalTitle = String(firstLine.trimmingCharacters(in: .whitespaces).prefix(60))
        } else {
            return .failure(.emptySnippet)
        }

        if let triggerError = triggerError(cleanTrigger, excluding: nil) {
            return .failure(triggerError)
        }

        let snippet = Snippet(id: UUID(), title: finalTitle, body: cleanBody,
                              language: language?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank,
                              tags: cleanTags, createdAt: Date(),
                              trigger: cleanTrigger?.nilIfBlank,
                              folder: cleanFolder?.nilIfBlank)
        snippets.insert(snippet, at: 0)
        guard save(snippet) else {
            // A failed write must not leave a phantom snippet
            // that vanishes on relaunch.
            snippets.removeAll { $0.id == snippet.id }
            return .failure(.saveFailed(saveError ?? "Unknown database error."))
        }
        return .success(snippet)
    }

    /// Edits a snippet. A call that changes nothing is a no-op: it
    /// must not rewrite the row or bump updatedAt (same rule as
    /// notesService.update, the editor sheet's save fires
    /// on dismiss, and a no-op save reordering the list is a glitch).
    @discardableResult
    func update(_ snippet: Snippet, title: String, body: String, language: String? = nil,
                tags: [String] = [], trigger: String? = nil,
                folder: String? = nil) -> Result<Snippet, SnippetSaveError> {
        guard let idx = snippets.firstIndex(where: { $0.id == snippet.id }) else {
            return .failure(.notFound) // Unknown id: nothing to edit
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTags = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let cleanFolder = folder?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
        let cleanTrigger = trigger?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
        let cleanLanguage = language?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank

        // An edit that empties both title and body is rejected rather
        // than saved as a blank row; delete is the way to remove one.
        if cleanTitle.isEmpty && body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure(.emptySnippet)
        }
        if let triggerError = triggerError(cleanTrigger, excluding: snippet.id) {
            return .failure(triggerError)
        }

        // Title falls back to the body's first line, as in create.
        let finalTitle: String
        if !cleanTitle.isEmpty {
            finalTitle = cleanTitle
        } else if let firstLine = body.components(separatedBy: .newlines).first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            finalTitle = String(firstLine.trimmingCharacters(in: .whitespaces).prefix(60))
        } else {
            finalTitle = snippets[idx].title
        }

        var updated = snippets[idx]
        updated.title = finalTitle
        updated.body = body
        updated.language = cleanLanguage
        updated.tags = cleanTags
        updated.trigger = cleanTrigger
        updated.folder = cleanFolder
        guard updated.title != snippets[idx].title || updated.body != snippets[idx].body
                || updated.language != snippets[idx].language || updated.tags != snippets[idx].tags
                || updated.trigger != snippets[idx].trigger || updated.folder != snippets[idx].folder else {
            return .success(snippets[idx]) // Unchanged: no rewrite, no updatedAt bump
        }
        let previous = snippets[idx]
        updated.updatedAt = Date()
        snippets[idx] = updated
        guard save(updated) else {
            // Restore the exact pre-edit copy (including its
            // updatedAt) so memory matches the row still on disk.
            snippets[idx] = previous
            return .failure(.saveFailed(saveError ?? "Unknown database error."))
        }
        return .success(updated)
    }

    /// Deletes a snippet. Returns false when it no longer exists
    /// or the SQL DELETE failed — in the failure case the snippet
    /// is put back at its original position, so the UI
    /// never hides a row that is still on disk and would
    /// resurrect on reload.
    @discardableResult
    func delete(_ snippet: Snippet) -> Bool {
        guard let idx = snippets.firstIndex(where: { $0.id == snippet.id }) else { return false }
        let removed = snippets.remove(at: idx)
        do {
            try storage.execute("DELETE FROM snippets WHERE id = ?;", params: [.text(snippet.id.uuidString)])
            saveError = nil
            return true
        } catch {
            saveError = error.localizedDescription
            snippets.insert(removed, at: min(idx, snippets.count))
            return false
        }
    }

    /// Validates a trigger, or returns nil when it is usable. Empty
    /// (nil / blank) means "no trigger" and is always valid.
    /// - Parameter excluding: the snippet being edited, whose own
    /// trigger must not count as a duplicate of itself.
    func triggerError(_ trigger: String?, excluding id: UUID?) -> SnippetSaveError? {
        guard let trigger, !trigger.isEmpty else { return nil }
        guard SnippetExpansion.isValidTrigger(trigger) else { return .invalidTrigger }
        let normalised = SnippetExpansion.normaliseTrigger(trigger)
        let clash = snippets.contains {
            $0.id != id && $0.trigger.map(SnippetExpansion.normaliseTrigger) == normalised
        }
        if clash { return .duplicateTrigger(trigger) }
        return nil
    }

    // MARK: - Organisation (folders)

    /// Folder names in use, A–Z case-insensitively. Unfiled snippets
    /// (folder == nil) are not a folder. Dedup is case-insensitive
    /// : "Work" and "work" are one folder in this list, not two
    /// near-identical entries — the first-seen casing is kept.
    var folders: [String] {
        var seen: [String] = []
        for folder in snippets.compactMap(\.folder) {
            if !seen.contains(where: { $0.lowercased() == folder.lowercased() }) {
                seen.append(folder)
            }
        }
        return seen.sorted { $0.lowercased() < $1.lowercased() }
    }

    /// The folder list dedupes case-insensitively, so
    /// filtering must too — a snippet stored under "work"
    /// Hid when the retained filter was "Work".
    func snippets(in folder: String?) -> [Snippet] {
        guard let folder else { return snippets.filter { $0.folder == nil } }
        return snippets.filter { $0.folder?.lowercased() == folder.lowercased() }
    }

    /// Renames a folder on every snippet in it. Returns false when
    /// the old folder does not exist, the new name is blank, or a
    /// folder with the new name already exists — compared
    /// case-insensitively, so renaming "Work" to "personal"
    /// While "Personal" exists is refused rather than splitting
    /// Snippets across two folders that differ only by case
    /// (merging two folders silently would surprise the user —
    /// rename to a free name). Also returns false when a row's
    /// write fails (memory is reloaded from disk, saveError
    /// carries the reason). Renaming is organisation, not an
    /// edit: updatedAt is untouched.
    @discardableResult
    func renameFolder(_ old: String, to new: String) -> Bool {
        let cleanNew = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanNew.isEmpty, cleanNew != old,
              snippets.contains(where: { $0.folder?.lowercased() == old.lowercased() }),
              !folders.contains(where: { $0.lowercased() == cleanNew.lowercased() }) else { return false }
        // Collect the ids first, then mutate: never rewrite the array
        // while iterating over it.
        let ids = snippets.filter { $0.folder?.lowercased() == old.lowercased() }.map(\.id)
        var firstSaveError: String?
        for id in ids {
            guard let idx = snippets.firstIndex(where: { $0.id == id }) else { continue }
            snippets[idx].folder = cleanNew
            // A later row's successful save clears saveError, so the
            // first failure's message is kept aside and restored.
            if !save(snippets[idx]), firstSaveError == nil { firstSaveError = saveError }
        }
        if let firstSaveError {
            // Some rows may have renamed on disk and some not;
            // only a reload states the truth for every row. The
            // saveError banner carries the reason (load does not
            // clear it).
            load()
            saveError = firstSaveError
            return false
        }
        return true
    }

    /// Deletes a folder without deleting its snippets: they become
    /// unfiled. Returns how many snippets were actually moved —
    /// on a write failure memory is reloaded from disk and
    /// the count reflects the rows that really moved, with
    /// saveError carrying the reason.
    @discardableResult
    func deleteFolder(_ folder: String) -> Int {
        // Collect the ids first, then mutate: never rewrite the array
        // while iterating over it. Case-insensitive, like
        // Snippets(in:) — a "work" snippet must move when the
        // folder is listed as "Work".
        let ids = snippets.filter { $0.folder?.lowercased() == folder.lowercased() }.map(\.id)
        var moved = 0
        var firstSaveError: String?
        for id in ids {
            guard let idx = snippets.firstIndex(where: { $0.id == id }) else { continue }
            snippets[idx].folder = nil
            if save(snippets[idx]) {
                moved += 1
            } else if firstSaveError == nil {
                // A later row's successful save clears saveError, so
                // the first failure's message is kept aside.
                firstSaveError = saveError
            }
        }
        if let firstSaveError {
            load()
            if !loadFailed {
                // Recount from disk truth: a row whose write failed
                // is still in the folder there.
                moved = ids.filter { id in
                    snippets.contains { $0.id == id && $0.folder == nil }
                }.count
            }
            saveError = firstSaveError
        }
        return moved
    }

    // MARK: - Search

    func search(_ query: String) -> [Snippet] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return snippets }
        let q = query.lowercased()
        return snippets.filter {
            $0.title.lowercased().contains(q) || $0.body.lowercased().contains(q)
                || $0.tags.contains { $0.lowercased().contains(q) }
                || ($0.trigger?.lowercased().contains(q) ?? false)
                || ($0.folder?.lowercased().contains(q) ?? false)
        }
    }

    // MARK: - Expansion

    /// all stored triggers, for the Core matcher.
    var triggers: [String] { snippets.compactMap(\.trigger) }

    /// Expands typed text (e.g. what the user typed into the panel's
    /// expander field): the Core matcher finds the trigger the text
    /// ends with, then the matching snippet is expanded.
    func expand(typedText: String) -> ExpansionResult {
        guard let trigger = SnippetExpansion.match(typedText: typedText, triggers: triggers),
              let snippet = snippets.first(where: { $0.trigger.map(SnippetExpansion.normaliseTrigger) == SnippetExpansion.normaliseTrigger(trigger) }) else {
            return .notFound
        }
        return expand(snippet)
    }

    /// Expands one snippet: body onto the pasteboard, use recorded,
    /// then a real paste into the frontmost app when Accessibility
    /// allows — otherwise `.copied`, and the panel tells the user to
    /// press ⌘V (and links to Accessibility Settings). The pasteboard
    /// is never touched for an empty or whitespace-only body: clearing
    /// the user's clipboard to paste nothing would destroy what they
    /// copied (a title + whitespace-only body is creatable
    /// through the normal editor, so `body.isEmpty` alone is not
    /// enough; the body must be blank after trimming).
    func expand(_ snippet: Snippet) -> ExpansionResult {
        guard !snippet.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .emptyBody }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(snippet.body, forType: .string)
        recordUse(snippet)
        return PasteService.pasteIntoFrontmostApp() ? .pasted(snippet) : .copied(snippet)
    }

    /// Bumps the usage counters for sorting by "Most used" and for
    /// showing the user what they actually reuse. Persists with the
    /// same upsert as an edit, but does not bump updatedAt — use is
    /// not an edit.
    private func recordUse(_ snippet: Snippet) {
        guard let idx = snippets.firstIndex(where: { $0.id == snippet.id }) else { return }
        let previous = snippets[idx]
        snippets[idx].useCount += 1
        snippets[idx].lastUsedAt = Date()
        if !save(snippets[idx]) {
            // The expansion itself already happened, but the
            // counters must not claim a use the disk never recorded.
            snippets[idx] = previous
        }
    }

    // MARK: - Persistence

    /// writes one snippet row (insert or upsert). Returns false on
    /// any failure and sets saveError; the caller rolls its
    /// in-memory change back (same contract as
    /// AutomationService.save).
    @discardableResult
    private func save(_ snippet: Snippet) -> Bool {
        do {
            let tags = try JSONEncoder().encode(snippet.tags)
            try storage.execute("""
                INSERT INTO snippets (id, title, body, language, tags, trigger, folder, created_at, updated_at, last_used_at, use_count)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET title=excluded.title, body=excluded.body,
                language=excluded.language, tags=excluded.tags, trigger=excluded.trigger,
                folder=excluded.folder, updated_at=excluded.updated_at,
                last_used_at=excluded.last_used_at, use_count=excluded.use_count;
                """,
                params: [.text(snippet.id.uuidString), .text(snippet.title), .text(snippet.body),
                         snippet.language.map(SQLiteValue.text) ?? .null,
                         .text(String(data: tags, encoding: .utf8) ?? "[]"),
                         snippet.trigger.map(SQLiteValue.text) ?? .null,
                         snippet.folder.map(SQLiteValue.text) ?? .null,
                         // Timestamps are written as.real: the columns
                         // are REAL, and SQLite converts a bound integer
                         // to REAL on storage anyway — writing.real
                         // states what is actually stored.
                         .real(snippet.createdAt.timeIntervalSince1970),
                         .real(snippet.updatedAt.timeIntervalSince1970),
                         snippet.lastUsedAt.map { SQLiteValue.real($0.timeIntervalSince1970) } ?? .null,
                         .integer(Int64(snippet.useCount))])
            saveError = nil
            return true
        } catch {
            // The panel surfaces saveError; the caller reconciles
            // memory with disk.
            saveError = error.localizedDescription
            return false
        }
    }
}

extension String {
    /// Blank strings become nil, so the database never stores a
    /// trigger/folder/language that is only whitespace. (On
    /// string, not Optional: `x?.trimmed.nilIfBlank` chains
    /// through the optional, so the member is looked up on the
    /// unwrapped String. Named nilIfBlank because Foundation
    /// now declares a package-level nilIfEmpty that shadows
    /// ours.)
    var nilIfBlank: String? {
        isEmpty ? nil : self
    }
}
