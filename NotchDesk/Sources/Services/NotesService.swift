import Combine
import Foundation
import NotchDeskCore

/// Notes manager. Autosave on every edit (debounced by the view),
/// trash + local backup for recovery, Markdown export/import.
/// @unchecked Sendable: state is written on the main
/// queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class NotesService: ObservableObject, @unchecked Sendable {
    @Published private(set) var notes: [Note] = []
    /// A failed load is NOT an empty notebook. The panel
    /// shows a load-error state with Retry, never "no notes".
    @Published private(set) var loadFailed = false
    /// The last save failure, in plain words, or nil. A
    /// save must never vanish silently; the panel banners this.
    /// A failed save also rolls the in-memory change back
    /// (see create/update/togglePin/trash/restore), so the list
    /// never shows data the disk does not have — or hides data
    /// it does. The returned note of a failed create is the
    /// one exception: it is handed back so the editor can stay
    /// open on the unsaved text, but it is not in `notes` —
    /// until a later update recovers it.
    @Published private(set) var saveError: String?
    private let storage: Storage

    init(storage: Storage) { self.storage = storage; load(); pruneTrash() }

    /// Re-reads from SQLite (panel Retry, and AppState's storage
    /// recovery after a data error).
    func reload() { load(); pruneTrash() }

    /// Every write goes through here: a failure is recorded
    /// in `saveError` for the panel banner, never swallowed. Returns
    /// false on failure: the caller rolls its in-memory
    /// change back, so memory never shows a write the disk refused.
    @discardableResult
    private func write(_ sql: String, params: [SQLiteValue]) -> Bool {
        do { try storage.execute(sql, params: params); saveError = nil; return true }
        catch { saveError = "Couldn’t save your notes: \(error.localizedDescription)"; return false }
    }

    private func load() {
        do {
            let rows = try storage.query(
                "SELECT id, body, created_at, updated_at, pinned, tags, trashed_at FROM notes WHERE trashed_at IS NULL ORDER BY pinned DESC, updated_at DESC;",
                params: [])
            notes = rows.compactMap { row in
                guard let idStr = row["id"]?.asText, let id = UUID(uuidString: idStr),
                      let body = row["body"]?.asText,
                      let created = row["created_at"]?.asTimeInterval, let updated = row["updated_at"]?.asTimeInterval else { return nil }
                let tags = (row["tags"]?.asText ?? "[]").data(using: .utf8)
                    .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
                return Note(id: id, body: body, createdAt: Date(timeIntervalSince1970: created),
                            updatedAt: Date(timeIntervalSince1970: updated),
                            pinned: (row["pinned"]?.asInt ?? 0) == 1, tags: tags)
            }
            loadFailed = false
        } catch { notes = []; loadFailed = true }
    }

    @discardableResult
    func create(body: String = "") -> Note {
        let note = Note(body: body, tags: NoteParsing.tags(of: body))
        // Persist first — a failed INSERT must not leave a
        // phantom note that vanishes on relaunch. The note is still
        // returned (not inserted into `notes`) so the editor can stay
        // open on the unsaved text; the panel banners saveError.
        // A later update on it recovers it — the upsert
        // inserts the row and the note joins `notes` — so the
        // editor's autosave is not silently dropped while the
        // database is writable again.
        guard save(note) else { return note }
        notes.insert(note, at: 0)
        return note
    }

    func update(_ note: Note, body: String) {
        // A note whose create failed is not in `notes` —
        // the old code no-op'd here, so every autosave of the
        // unsaved editor text was silently dropped while the
        // editor kept accepting typing. Try to save it now: the
        // upsert inserts the row, and on success the note joins
        // the list. If the save still fails, saveError is set and
        // the text stays in the editor for the next autosave to
        // retry — it is never silently dropped.
        guard let idx = notes.firstIndex(where: { $0.id == note.id }) else {
            var recovered = note
            recovered.body = body
            recovered.updatedAt = Date()
            recovered.tags = NoteParsing.tags(of: body)
            if save(recovered) {
                notes.insert(recovered, at: 0)
            }
            return
        }
        // An unchanged body is a no-op. The debounced
        // autosave in NotesPanelView fires on every programmatic draft
        // reset (note switch, onAppear) with the newly selected note's
        // own body; without this guard every switch rewrote the note
        // and bumped updatedAt, so the list (ordered by updated_at
        // DESC) reordered itself ~500 ms after the switch. Guarding
        // here, in the service, protects every caller — not just the
        // view's debounce — and the two synchronous flushes in the
        // view already check body!= draft before calling.
        guard notes[idx].body != body else { return }
        let previous = notes[idx]
        notes[idx].body = body
        notes[idx].updatedAt = Date()
        notes[idx].tags = NoteParsing.tags(of: body)
        // A failed write restores the exact pre-edit copy
        // (including its updatedAt), so memory matches the row
        // still on disk.
        if !save(notes[idx]) { notes[idx] = previous }
    }

    func togglePin(_ note: Note) {
        guard let idx = notes.firstIndex(where: { $0.id == note.id }) else { return }
        let previous = notes[idx]
        notes[idx].pinned.toggle()
        // A failed write restores the previous pin state.
        if !save(notes[idx]) { notes[idx] = previous }
    }

    func trash(_ note: Note) {
        // Write first — removing from memory before the UPDATE
        // succeeds hid the note even though the row was still on
        // disk, and it stayed invisible until a reload.
        guard write("UPDATE notes SET trashed_at = ? WHERE id = ?;",
                    params: [.real(Date().timeIntervalSince1970), .text(note.id.uuidString)]) else { return }
        notes.removeAll { $0.id == note.id }
        loadTrashed()
    }

    /// Trashed notes (30-day trash, mirror of the
    /// Clipboard trash). Loaded on demand so the Notes
    /// Panel can offer Restore; the trash itself is pruned by
    /// age in `pruneTrash`. Before this, delete set
    /// `trashed_at` but nothing ever read it back — a deleted
    /// note was unrecoverable from the UI though the row stayed.
    @Published private(set) var trashedNotes: [Note] = []

    func loadTrashed() {
        do {
            let rows = try storage.query(
                "SELECT id, body, created_at, updated_at, pinned, tags, trashed_at FROM notes WHERE trashed_at IS NOT NULL ORDER BY trashed_at DESC LIMIT 100;",
                params: [])
            trashedNotes = rows.compactMap { row in
                guard let idStr = row["id"]?.asText, let id = UUID(uuidString: idStr),
                      let body = row["body"]?.asText,
                      let created = row["created_at"]?.asTimeInterval, let updated = row["updated_at"]?.asTimeInterval,
                      let trashed = row["trashed_at"]?.asTimeInterval else { return nil }
                let tags = (row["tags"]?.asText ?? "[]").data(using: .utf8)
                    .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
                return Note(id: id, body: body, createdAt: Date(timeIntervalSince1970: created),
                            updatedAt: Date(timeIntervalSince1970: updated),
                            pinned: (row["pinned"]?.asInt ?? 0) == 1, tags: tags,
                            trashedAt: Date(timeIntervalSince1970: trashed))
            }
        } catch { trashedNotes = [] }
    }

    /// Restores a trashed note to the notebook (mirror of
    /// clipboardService.restore). The restored note keeps its
    /// original updated_at, so it does not jump to the top of
    /// the list as if it were just edited.
    func restore(_ note: Note) {
        // Write first — the note stays in trash when the
        // UPDATE fails, instead of appearing restored while the
        // row is still trashed on disk.
        guard write("UPDATE notes SET trashed_at = NULL WHERE id = ?;",
                    params: [.text(note.id.uuidString)]) else { return }
        trashedNotes.removeAll { $0.id == note.id }
        var restored = note
        restored.trashedAt = nil
        notes.insert(restored, at: 0)
        // Pinned first, then most recently updated — the load
        // order. (Not a tuple sort: Bool is not Comparable.)
        notes.sort {
            if $0.pinned != $1.pinned { return $0.pinned }
            return $0.updatedAt > $1.updatedAt
        }
    }

    /// Hard-deletes trashed notes older than 30 days (mirror of
    /// clipboardService.pruneTrash). Called on load so the trash
    /// cannot grow forever; a note inside its 30 days is never
    /// touched.'s rule applies here too: only rows already
    /// in trash past 30 days are deleted — nothing else.
    func pruneTrash() {
        let cutoff = Date().addingTimeInterval(-30 * 86_400).timeIntervalSince1970
        write("DELETE FROM notes WHERE trashed_at IS NOT NULL AND trashed_at < ?;",
              params: [.real(cutoff)])
        // LoadTrashed re-reads disk either way, so a failed
        // DELETE leaves the trash exactly as it is on disk instead
        // of hiding rows the delete never removed.
        loadTrashed()
    }

    /// Note -> task in one keystroke (spec differentiator 3).
    func taskTitle(from note: Note, selectedLine: String? = nil) -> String {
        NoteParsing.taskTitle(from: note.body, selectedLine: selectedLine)
    }

    func search(_ query: String) -> [Note] {
        guard !query.isEmpty else { return notes }
        let q = query.lowercased()
        // Tag matching used to be exact-only — searching
        // "work" never matched tag "workshop", and "#work"
        // Never matched "work". Tags now match by substring
        // (like snippets), with a leading "#" stripped from
        // the query first.
        let tagQuery = q.hasPrefix("#") ? String(q.dropFirst()) : q
        return notes.filter {
            $0.body.lowercased().contains(q) || $0.title.lowercased().contains(q)
                || $0.tags.contains { $0.lowercased().contains(tagQuery) }
        }
    }

    func exportMarkdown() -> String {
        notes.map { "# \($0.title)\n\n\($0.body)\n" }.joined(separator: "\n---\n\n")
    }

    /// Plain-text export: same notes, no Markdown
    /// heading markers — title line, blank line, body.
    func exportPlainText() -> String {
        notes.map { "\($0.title)\n\n\($0.body)\n" }.joined(separator: "\n---\n\n")
    }

    /// Imports notes from Markdown/plain text: the
    /// inverse of the exports above. The text is split on the
    /// `---` separator the exports write; a file without
    /// separators imports as one note. Empty chunks are
    /// skipped. Returns how many notes were created, so the
    /// Panel can say so — importing must never look done when
    /// nothing was imported. Chunks are created in reverse so
    /// the file's first note ends up on top of the list
    /// (create inserts at the top).
    @discardableResult
    func importNotes(from text: String) -> Int {
        let chunks = text.components(separatedBy: "\n---\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // Only chunks that actually saved count. create
        // rolls a failed save back (the note never enters `notes`),
        // so counting `chunks.count` would report notes that are
        // not on disk.
        var imported = 0
        for chunk in chunks.reversed() {
            let created = create(body: chunk)
            if notes.contains(where: { $0.id == created.id }) { imported += 1 }
        }
        return imported
    }

    /// Writes one note row (insert or upsert). Returns false on any
    /// failure and sets saveError; the caller rolls its in-memory
    /// change back (same contract as SnippetsService.save).
    @discardableResult
    private func save(_ note: Note) -> Bool {
        do {
            let tags = try JSONEncoder().encode(note.tags)
            try storage.execute("""
                INSERT INTO notes (id, body, created_at, updated_at, pinned, tags)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET body=excluded.body, updated_at=excluded.updated_at,
                pinned=excluded.pinned, tags=excluded.tags;
                """,
                params: [.text(note.id.uuidString), .text(note.body),
                         // Timestamps are written as.real — the
                         // columns are REAL, and a bound integer reads
                         // back as a float, so.asInt in load was nil
                         // and every note vanished on restart.
                         .real(note.createdAt.timeIntervalSince1970),
                         .real(note.updatedAt.timeIntervalSince1970),
                         .integer(note.pinned ? 1 : 0),
                         .text(String(data: tags, encoding: .utf8) ?? "[]")])
            saveError = nil
            return true
        } catch {
            // The failure is shown, never swallowed — and
            // the caller reconciles memory with disk.
            saveError = "Couldn’t save your notes: \(error.localizedDescription)"
            return false
        }
    }
}
