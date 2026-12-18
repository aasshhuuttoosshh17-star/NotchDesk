import AppKit
import Combine
import Foundation

/// Saved clips — manual-feed only.
///
/// Nothing is ever captured automatically: the pasteboard is read once,
/// at the moment the user presses "Save current clipboard" or its
/// hotkey. There is no polling and no background watching.
final class SavedClipsService: ObservableObject, @unchecked Sendable {
    struct Clip: Codable, Identifiable, Equatable, Sendable {
        var id: UUID
        var text: String
        var title: String
        var pinned: Bool
        var createdAt: Date
        var sourceApp: String
        var displayTitle: String {
            if !title.isEmpty { return title }
            let first = text.split(separator: "\n").first.map(String.init) ?? text
            return first.trimmingCharacters(in: .whitespaces)
        }
        var isLink: Bool {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return (t.hasPrefix("http://") || t.hasPrefix("https://")) && !t.contains(" ")
        }
    }

    enum SaveResult: Equatable {
        case saved, alreadySaved, empty, concealed
    }

    @Published private(set) var clips: [Clip] = []
    @Published private(set) var lastMessage: String?

    private let fileURL: URL
    var maxItems = 200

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

    func search(_ query: String) -> [Clip] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return sorted }
        return sorted.filter {
            $0.text.lowercased().contains(q) || $0.title.lowercased().contains(q)
        }
    }

    // MARK: - Save (deliberate only)

    @discardableResult
    func saveCurrentClipboard() -> SaveResult {
        let pb = NSPasteboard.general
        let types = pb.types ?? []
        // Password managers mark concealed/transient content; never
        // store it, even when asked — the user copied a password, not
        // a snippet.
        let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        if types.contains(concealed) || types.contains(transient) {
            lastMessage = "That looks like a password or temporary item, so it wasn't saved."
            return .concealed
        }
        guard let text = pb.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            lastMessage = "Clipboard is empty — copy something first."
            return .empty
        }
        return add(text: text, sourceApp: NSWorkspace.shared.frontmostApplication?.localizedName ?? "")
    }

    @discardableResult
    func add(text: String, title: String = "", sourceApp: String = "") -> SaveResult {
        if let existing = clips.firstIndex(where: { $0.text == text }) {
            // Dedupe: move to top instead of creating a copy.
            var clip = clips.remove(at: existing)
            clip.createdAt = Date()
            clips.insert(clip, at: 0)
            persist()
            lastMessage = "Already saved — moved to the top."
            return .alreadySaved
        }
        let clip = Clip(id: UUID(), text: text, title: title, pinned: false,
                        createdAt: Date(), sourceApp: sourceApp)
        clips.insert(clip, at: 0)
        trim()
        persist()
        lastMessage = "Saved."
        return .saved
    }

    private func trim() {
        // Pinned clips are exempt; oldest unpinned go first. Manual
        // items are intentional, so the cap is generous and visible
        // in Settings.
        var unpinned = clips.filter { !$0.pinned }
        guard unpinned.count > maxItems else { return }
        let drop = Set(unpinned.suffix(unpinned.count - maxItems).map(\.id))
        clips.removeAll { drop.contains($0.id) }
        unpinned = []
    }

    // MARK: - Use

    func copy(_ clip: Clip) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(clip.text, forType: .string)
        lastMessage = "Copied."
    }

    /// Copy, collapse, reactivate the previous app and paste. Returns
    /// false when Accessibility isn't granted (item is still copied).
    @discardableResult
    func paste(_ clip: Clip, previousApp: NSRunningApplication?) -> Bool {
        copy(clip)
        guard AXIsProcessTrusted() else {
            lastMessage = "Copied. Allow Accessibility in System Settings to paste automatically."
            return false
        }
        previousApp?.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            _ = PasteService.pasteIntoFrontmostApp()
        }
        lastMessage = "Pasted."
        return true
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
        let bytes = (try? Data(contentsOf: fileURL).count) ?? 0
        return "\(clips.count) clips · \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))"
    }

    // MARK: - Persistence

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([Clip].self, from: data) else { return }
        clips = decoded
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(clips) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
