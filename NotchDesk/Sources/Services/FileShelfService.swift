import AppKit
import Combine
import Foundation
import NotchDeskCore

/// File Shelf. Drag-and-drop staging with size limits and expiry.
/// Files are referenced, not copied — the shelf never duplicates a user's
/// files without asking. Expiry cleanup runs on launch and when the shelf
/// is reloaded (panel Retry / storage recovery). There is no
/// background or periodic refresh — stays open until one exists.
/// (the old header claimed cleanup ran "on refresh" as if a
/// refresh loop existed; it never did.)
/// @unchecked Sendable: state is written on the main
/// queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class FileShelfService: ObservableObject, @unchecked Sendable {
    @Published private(set) var files: [ShelfFile] = []
    /// A failed load is NOT an empty shelf.
    @Published private(set) var loadFailed = false
    /// Rows that could not be read at load (bad UUID or
    /// timestamp). They stay in SQLite, invisible — counted
    /// here so the panel can say so instead of silently
    /// dropping them with no trace.
    @Published private(set) var droppedRows = 0
    /// The last save failure, in plain words, or nil.
    @Published private(set) var saveError: String?
    /// Why the last add was refused, in plain words, or
    /// nil after a successful add. The shelf view shows this —
    /// A folder, an unreadable file and an oversize file are
    /// different mistakes and must not all read as "too large".
    @Published private(set) var lastAddError: String?
    private let storage: Storage

    init(storage: Storage) { self.storage = storage; load(); pruneExpired() }

    /// Re-reads from SQLite (panel Retry / storage recovery).
    func reload() { load(); pruneExpired() }

    /// Every write goes through here: failures surface in
    /// `saveError`, never vanish.
    private func write(_ sql: String, params: [SQLiteValue]) {
        do { try storage.execute(sql, params: params); saveError = nil }
        catch { saveError = "Couldn’t save the shelf: \(error.localizedDescription)" }
    }

    private func load() {
        do {
            let rows = try storage.query(
                "SELECT id, url, name, size_bytes, pinned, added_at, expires_at FROM shelf ORDER BY pinned DESC, added_at DESC;",
                params: [])
            // Count the rows that fail to parse instead of
            // silently dropping them — a corrupt row stays in
            // SQLite, invisible forever, unless the count is
            // surfaced (the panel shows it; the row itself is
            // left alone, never deleted on a hunch).
            var dropped = 0
            files = rows.compactMap { row in
                guard let idStr = row["id"]?.asText, let id = UUID(uuidString: idStr),
                      let url = row["url"]?.asText, let name = row["name"]?.asText,
                      let size = row["size_bytes"]?.asInt, let added = row["added_at"]?.asTimeInterval else {
                    dropped += 1
                    return nil
                }
                let expires = row["expires_at"]?.asTimeInterval.map { Date(timeIntervalSince1970: $0) }
                return ShelfFile(id: id, url: url, name: name, sizeBytes: size,
                                 pinned: (row["pinned"]?.asInt ?? 0) == 1,
                                 addedAt: Date(timeIntervalSince1970: added), expiresAt: expires)
            }
            droppedRows = dropped
            loadFailed = false
        } catch { files = []; droppedRows = 0; loadFailed = true }
    }

    /// Adds a dropped file. Enforces the size limit from Settings and the
    /// expiry setting; refused files set `lastAddError` with the
    /// real reason (folders used to be accepted as files —
    /// A directory's attribute size is tiny, so it sailed under
    /// the limit — and a failed size read defaulted to 0, so
    /// unreadable/missing files were accepted at size 0).
    func add(url: URL, maxBytes: Int64, expiryDays: Int) -> Bool {
        let name = url.lastPathComponent
        guard let values = try? url.resourceValues(
                forKeys: [.isDirectoryKey, .isRegularFileKey, .isReadableKey, .fileSizeKey]) else {
            lastAddError = "“\(name)” could not be read, so it was not added to the shelf."
            return false
        }
        if values.isDirectory == true {
            lastAddError = "“\(name)” is a folder — the shelf holds files. Drop the files inside it instead."
            return false
        }
        guard values.isRegularFile == true, values.isReadable == true,
              let fileSize = values.fileSize else {
            lastAddError = "“\(name)” could not be read, so it was not added to the shelf."
            return false
        }
        let size = Int64(fileSize)
        guard size <= maxBytes else {
            // R15 note: integer MB division rendered a sub-1 MB
            // limit as "0 MB" — a formatted byte count instead.
            lastAddError = "“\(name)” is too large for the shelf limit (\(ByteCountFormatter.string(fromByteCount: maxBytes, countStyle: .file)))."
            return false
        }
        // The same file dropped twice used to create two
        // rows — the shelf references files, so a second row
        // for the same path is a duplicate, not a second file.
        if files.contains(where: { $0.url == url.path }) {
            lastAddError = "“\(name)” is already on the shelf."
            return false
        }
        lastAddError = nil
        let expires = expiryDays > 0 ? Calendar.current.date(byAdding: .day, value: expiryDays, to: Date()) : nil
        let file = ShelfFile(id: UUID(), url: url.path, name: url.lastPathComponent, sizeBytes: size,
                             pinned: false, addedAt: Date(), expiresAt: expires)
        files.insert(file, at: 0)
        write("INSERT INTO shelf (id, url, name, size_bytes, pinned, added_at, expires_at) VALUES (?, ?, ?, ?, ?, ?, ?);",
                             params: [.text(file.id.uuidString), .text(file.url), .text(file.name),
                                      .integer(file.sizeBytes), .integer(0),
                                      // Added_at / expires_at are REAL
                                      // write.real, or load reads them
                                      // back as floats and.asInt drops the
                                      // row on restart. size_bytes is
                                      // INTEGER, so it stays.integer.
                                      .real(file.addedAt.timeIntervalSince1970),
                                      file.expiresAt.map { SQLiteValue.real($0.timeIntervalSince1970) } ?? .null])
        // If the row did not persist, do not leave a phantom
        // item that vanishes on restart — report the failure.
        if saveError != nil {
            files.removeAll { $0.id == file.id }
            lastAddError = saveError
            return false
        }
        return true
    }

    /// A failed DELETE used to leave the file
    /// gone from the shelf while the row was still in the
    /// database — it reappeared on restart, and the user had
    /// already been told it was removed. Now the removal is
    /// rolled back on a save failure, exactly as add does.
    func remove(_ file: ShelfFile) {
        guard let index = files.firstIndex(where: { $0.id == file.id }) else { return }
        files.remove(at: index)
        write("DELETE FROM shelf WHERE id = ?;", params: [.text(file.id.uuidString)])
        if saveError != nil {
            files.insert(file, at: min(index, files.count))
        }
    }

    /// Pin/unpin — the empty-state copy promises files
    /// stay "unless pinned" and the model/sort already support
    /// it, but no control existed. Pinned files sort first and
    /// are exempt from expiry (pruneExpired skips them).
    /// A failed UPDATE rolls the pin state (and order)
    /// Back, as add rolls back a failed insert.
    func setPinned(_ file: ShelfFile, pinned: Bool) {
        guard let index = files.firstIndex(where: { $0.id == file.id }) else { return }
        let previous = files
        let updated = ShelfFile(id: file.id, url: file.url, name: file.name, sizeBytes: file.sizeBytes,
                                pinned: pinned, addedAt: file.addedAt, expiresAt: file.expiresAt)
        files[index] = updated
        // Keep the pinned-first ordering the load query gives
        // (explicit comparator — tuple sort with a Bool does
        // not compile).
        files.sort {
            if $0.pinned != $1.pinned { return $0.pinned && !$1.pinned }
            return $0.addedAt > $1.addedAt
        }
        write("UPDATE shelf SET pinned = ? WHERE id = ?;",
              params: [.integer(pinned ? 1 : 0), .text(file.id.uuidString)])
        if saveError != nil {
            files = previous
        }
    }

    /// A failed DELETE ALL used to empty the shelf in
    /// memory while every row stayed in the database — the
    /// files all reappeared on restart. Now the list is
    /// restored on a save failure, as add restores on one.
    func clear() {
        let previous = files
        files.removeAll()
        write("DELETE FROM shelf;", params: [])
        if saveError != nil {
            files = previous
        }
    }

    /// Reveal used to silently do nothing for a file
    /// that was moved or deleted after staging. Returns false
    /// so the view can say so — the row stays (the file may
    /// come back), the user is not left guessing.
    @discardableResult
    func revealInFinder(_ file: ShelfFile) -> Bool {
        guard FileManager.default.fileExists(atPath: file.url) else { return false }
        // Finder's result used to be discarded. The API
        // returns Void in this SDK, so the existence check above
        // is the honest signal available: true means the file
        // was there and Finder was asked to reveal it.
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.url)])
        return true
    }

    private func pruneExpired() {
        let now = Date()
        // Pinned files never expire — the empty-state
        // copy promises "unless pinned".
        let expired = files.filter { !$0.pinned && ($0.expiresAt.map { $0 < now } ?? false) }
        guard !expired.isEmpty else { return }
        for file in expired { remove(file) }
    }
}
