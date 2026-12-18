import AppKit
import Combine
import Foundation

/// Saved text (Clipboard tab) — manual-feed only.
///
/// Nothing is ever captured automatically and the pasteboard is
/// never read: an item exists only because the user typed or
/// pasted it into the "Save new text" box and pressed Save.
/// There is no polling and no background watching.
final class SavedClipsService: ObservableObject, @unchecked Sendable {
    struct Clip: Codable, Identifiable, Equatable, Sendable {
        var id: UUID
        var text: String
        var title: String
        var pinned: Bool
        var createdAt: Date
        var sourceApp: String

        /// Bounded-prefix rendering: a clip can be arbitrarily
        /// long (no length limit on save), so the row title must
        /// never split/scan the whole text on every render.
        var displayTitle: String {
            if !title.isEmpty { return String(title.prefix(200)) }
            let head = text.prefix(512).drop(while: { $0.isWhitespace })
            let firstLine = head.prefix(while: { $0 != "\n" && $0 != "\r" })
            let trimmed = String(firstLine)
                .trimmingCharacters(in: .whitespaces)
            return String(trimmed.prefix(200))
        }

        /// Bounded-prefix link check for the row icon only. A
        /// "link" longer than the examined prefix is treated as
        /// plain text rather than scanning the whole clip.
        var isLink: Bool {
            let head = text.prefix(8_192).drop(while: { $0.isWhitespace })
            let candidate = String(head)
            guard candidate.hasPrefix("http://")
                    || candidate.hasPrefix("https://") else { return false }
            // Truncated by the prefix bound: don't guess.
            guard head.count < 8_192 else { return false }
            return !candidate.contains(where: { $0.isWhitespace })
        }
    }

    /// Completion handed across the paste retry's main-queue
    /// hops. Boxed @unchecked Sendable (same pattern as the
    /// drop Collectors): the closure is only ever invoked on
    /// the main queue, or synchronously on the caller's
    /// (main) thread, so it never actually leaves the main
    /// region it was created in — Swift 6 region isolation
    /// just cannot see that through the retry loop.
    private final class CompletionBox: @unchecked Sendable {
        let completion: ((Bool) -> Void)?
        init(_ completion: ((Bool) -> Void)?) {
            self.completion = completion
        }
        func call(_ pasted: Bool) { completion?(pasted) }
    }

    enum SaveResult: Equatable {
        case saved, alreadySaved, empty
        /// Kept in memory, but writing to disk failed; the
        /// failure is in `lastMessage`, never masked as "Saved."
        case failed
    }

    @Published private(set) var clips: [Clip] = []
    /// Transient feedback; auto-clears after ~2s.
    @Published private(set) var lastMessage: String?
    /// Persistent load problem (e.g. quarantined corrupt file).
    /// Separate from `lastMessage` so it is still there when the
    /// user first opens the tab after launch.
    @Published private(set) var loadError: String?
    /// "Save new text" editor state lives here, not in the view,
    /// so a half-typed draft survives switching tabs (the view
    /// is recreated on every tab switch).
    @Published var editorDraft = ""
    @Published var editorOpen = false

    private let fileURL: URL
    /// Cached on load/persist so Settings never re-reads the
    /// whole clips file just to render its size.
    private var cachedStorageBytes: Int64 = 0
    /// True when the on-disk file could not be read AND could
    /// not be quarantined: persisting would overwrite data we
    /// failed to parse, so writes are refused until relaunch.
    private var persistenceBlocked = false
    private var messageGeneration = 0
    private var pasteGeneration = 0

    /// Clamped ≥ 1 wherever it is set (Settings, tests, future
    /// callers) and again where it is consumed in `trim()`.
    var maxItems = 200 {
        didSet { if maxItems < 1 { maxItems = 1 } }
    }

    init(directory: URL? = nil) {
        let base = directory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("NotchDesk", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        fileURL = base.appendingPathComponent("saved-clips.json")
        load()
    }

    /// Pinned first (in saved order), then newest first.
    var sorted: [Clip] {
        clips.filter(\.pinned) + clips.filter { !$0.pinned }
    }

    // MARK: - Messages

    private func setMessage(_ message: String?) {
        messageGeneration += 1
        lastMessage = message
        guard message != nil else { return }
        let generation = messageGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.messageGeneration == generation else { return }
            self.lastMessage = nil
        }
    }

    // MARK: - Save (deliberate only)

    @discardableResult
    func add(text: String, title: String = "", sourceApp: String = "") -> SaveResult {
        // No length limit; only surrounding whitespace is trimmed,
        // so dedupe and display compare the real content.
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .empty }
        if let existing = clips.firstIndex(where: { $0.text == text }) {
            // Dedupe: move to top instead of creating a copy.
            var clip = clips.remove(at: existing)
            clip.createdAt = Date()
            clips.insert(clip, at: 0)
            guard persist() else { return .failed }
            setMessage("Already saved — moved to the top.")
            return .alreadySaved
        }
        let clip = Clip(id: UUID(), text: text, title: title, pinned: false,
                        createdAt: Date(), sourceApp: sourceApp)
        clips.insert(clip, at: 0)
        trim()
        guard persist() else { return .failed }
        setMessage("Saved.")
        return .saved
    }

    private func trim() {
        // Pinned clips are exempt; oldest unpinned go first. Manual
        // items are intentional, so the cap is generous and visible
        // in Settings.
        let cap = max(1, maxItems)
        let unpinned = clips.filter { !$0.pinned }
        guard unpinned.count > cap else { return }
        let drop = Set(unpinned.suffix(unpinned.count - cap).map(\.id))
        clips.removeAll { drop.contains($0.id) }
    }

    // MARK: - Use

    @discardableResult
    func copy(_ clip: Clip) -> Bool {
        let pb = NSPasteboard.general
        pb.clearContents()
        guard pb.setString(clip.text, forType: .string) else {
            setMessage("Couldn't copy — the clipboard refused the text.")
            return false
        }
        setMessage("Copied.")
        return true
    }

    /// Copy, then paste into the previous app ONLY after it is
    /// verified frontmost: the target must exist, must not be
    /// NotchDesk itself, must not have quit, and must actually
    /// become the frontmost application (bounded retry, ~1s)
    /// before the synthetic ⌘V is posted. If any of that fails,
    /// the text is copied only and the message says so — the
    /// panel stays open (the caller collapses only when the
    /// completion reports true), so the failure is never hidden
    /// and "Pasted" is never claimed before it happens.
    /// Returns true when a paste attempt was started.
    @discardableResult
    func paste(_ clip: Clip, previousApp: NSRunningApplication?,
               completion: ((Bool) -> Void)? = nil) -> Bool {
        let completion = CompletionBox(completion)
        pasteGeneration += 1
        let generation = pasteGeneration
        guard copy(clip) else {
            completion.call(false)
            return false
        }
        guard AXIsProcessTrusted() else {
            setMessage("Copied. Allow Accessibility in System Settings to paste automatically.")
            completion.call(false)
            return false
        }
        guard let target = previousApp, !target.isTerminated else {
            setMessage("Copied — no previous app to paste into. Press ⌘V where you need it.")
            completion.call(false)
            return false
        }
        guard target.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              target.bundleIdentifier != Bundle.main.bundleIdentifier else {
            setMessage("Copied — the previous app was NotchDesk itself. Press ⌘V where you need it.")
            completion.call(false)
            return false
        }
        let name = target.localizedName ?? "the previous app"
        setMessage("Copied — switching to \(name)…")
        // activate()'s Bool alone is not proof (it can report
        // failure for an app that is already frontmost, and
        // success before focus actually lands); the retry loop
        // verifies frontmost identity before posting ⌘V, and
        // re-activates periodically while waiting.
        _ = target.activate()
        attemptPaste(target: target, name: name, generation: generation,
                     attempt: 0, completion: completion)
        return true
    }

    private func attemptPaste(target: NSRunningApplication, name: String,
                              generation: Int, attempt: Int,
                              completion: CompletionBox) {
        // A newer paste/copy superseded this one: never post a
        // stale ⌘V (the pasteboard now holds something else).
        guard generation == pasteGeneration else {
            completion.call(false)
            return
        }
        if target.isTerminated {
            setMessage("Copied — \(name) quit before the paste. Press ⌘V where you need it.")
            completion.call(false)
            return
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier
            == target.processIdentifier {
            // PasteService re-checks frontmost + trust at post time.
            if PasteService.paste(into: target) {
                setMessage("Pasted into \(name).")
                completion.call(true)
            } else {
                setMessage("Copied — couldn't paste into \(name). Press ⌘V there.")
                completion.call(false)
            }
            return
        }
        guard attempt < 20 else { // ~1s of 50ms retries
            setMessage("Copied — couldn't switch to \(name). Press ⌘V there.")
            completion.call(false)
            return
        }
        if attempt > 0, attempt % 5 == 0 {
            _ = target.activate()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.attemptPaste(target: target, name: name,
                               generation: generation,
                               attempt: attempt + 1,
                               completion: completion)
        }
    }

    func delete(_ clip: Clip) {
        clips.removeAll { $0.id == clip.id }
        persist()
    }

    func togglePin(_ clip: Clip) {
        guard let i = clips.firstIndex(where: { $0.id == clip.id }) else { return }
        clips[i].pinned.toggle()
        persist()
    }

    func rename(_ clip: Clip, title: String) {
        guard let i = clips.firstIndex(where: { $0.id == clip.id }) else { return }
        clips[i].title = title.trimmingCharacters(in: .whitespaces)
        persist()
    }

    func clearUnpinned() {
        clips.removeAll { !$0.pinned }
        persist()
    }

    func deleteAll() {
        clips = []
        persist()
    }

    var storageDescription: String {
        "\(clips.count) saved · \(ByteCountFormatter.string(fromByteCount: max(0, cachedStorageBytes), countStyle: .file))"
    }

    // MARK: - Persistence

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoded = try JSONDecoder().decode([Clip].self, from: data)
            cachedStorageBytes = Int64(data.count)
            // Dedupe IDs (keep first): duplicate IDs break list
            // identity and delete/pin would hit several clips.
            var seen = Set<UUID>()
            clips = decoded.filter { seen.insert($0.id).inserted }
            if clips.count != decoded.count, !persist(reporting: false) {
                loadError = "Saved text had duplicate entries and the cleaned list couldn't be written back."
            }
        } catch {
            // Never silently start empty and overwrite the bad
            // file on the next save: quarantine it first, and if
            // even that fails, refuse to persist at all.
            clips = []
            if let quarantined = quarantine(fileURL) {
                loadError = "Your saved text file couldn't be read, so it was moved aside as \(quarantined) and a fresh list started. Nothing was deleted."
            } else {
                persistenceBlocked = true
                loadError = "Your saved text file couldn't be read and couldn't be moved aside, so saving is paused to avoid overwriting it."
            }
        }
    }

    /// Rename a corrupt file to `<name>.corrupt-<date>` next to
    /// the original. Returns the new file name, or nil.
    private func quarantine(_ url: URL) -> String? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        var name = "\(url.lastPathComponent).corrupt-\(formatter.string(from: Date()))"
        var destination = url.deletingLastPathComponent()
            .appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: destination.path) {
            name += "-\(UUID().uuidString.prefix(8))"
            destination = url.deletingLastPathComponent()
                .appendingPathComponent(name)
        }
        do {
            try FileManager.default.moveItem(at: url, to: destination)
            return name
        } catch {
            return nil
        }
    }

    /// Synchronous on purpose: the caller must know the write
    /// landed before saying "Saved.", and a quit immediately
    /// after saving must not lose the clip. Failures surface in
    /// `lastMessage` instead of being swallowed.
    @discardableResult
    private func persist(reporting: Bool = true) -> Bool {
        if persistenceBlocked {
            if reporting {
                setMessage("Couldn't save — the unreadable saved-text file was left untouched.")
            }
            return false
        }
        do {
            let data = try JSONEncoder().encode(clips)
            try data.write(to: fileURL, options: .atomic)
            cachedStorageBytes = Int64(data.count)
            return true
        } catch {
            if reporting {
                setMessage("Couldn't save to disk (\(error.localizedDescription)). Kept in the app for now — it may not survive a restart.")
            }
            return false
        }
    }
}
