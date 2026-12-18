import AVFoundation
import Combine
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Model

struct StarviiAttachment: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var kind: String /* image|video|file */
    var fileName: String
    var mimeType: String
    var byteSize: Int64
    var relativePath: String
}

struct StarviiMessage: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var role: String /* user|model */
    var text: String
    var attachments: [StarviiAttachment]
    var createdAt: Date
    var state: String /* sent|streaming|stopped|error|interrupted */
    var errorMessage: String?
}

struct StarviiConversation: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var model: String
    var messages: [StarviiMessage]
}

struct StarviiPendingAttachment: Identifiable, Equatable {
    var id: UUID
    var kind: String
    var fileName: String
    var mimeType: String
    var byteSize: Int64
    var storedURL: URL
    var thumbnailData: Data?
}

/// Starvii AI chat (Gemini). Conversations persist as one JSON
/// file per chat under Application Support/NotchDesk/Starvii/
/// Chats/<uuid>.json (envelope {version, conversation}); attached
/// files are COPIED into Starvii/Attachments/<conversationUUID>/
/// so a chat survives the original being moved or deleted, and
/// deleting a chat deletes exactly its own folder.
///
/// Safety rules (same family as Clipboard/FileShelf):
/// - A corrupt chat JSON is quarantined (renamed .corrupt-<date>),
///   never silently emptied; other chats load normally and the
///   quarantined chat's attachment folder is kept, not swept.
/// - Attachment relative paths are validated component by
///   component before any file is read or deleted, so a tampered
///   chat file can never point outside the Starvii folder.
/// - Generation runs in a Task owned by the service, so it
///   survives the panel collapsing or switching tabs. A
///   generation counter discards completions from a chat that
///   was deleted/cleared mid-answer.
/// - The API key lives in the Keychain (KeychainStore) and is
///   never written to disk here; deleting all chat data keeps it.
/// - All @Published mutations happen on the main queue. Heavy
///   file work (copies, reads, image optimisation) runs off-main
///   and publishes back on main.
final class StarviiService: ObservableObject, @unchecked Sendable {

    /// Sorted updatedAt descending; messages are the full history.
    @Published private(set) var conversations: [StarviiConversation] = []
    @Published private(set) var currentID: UUID?
    /// Composer text lives here, not in the view, so a half-typed
    /// message survives tab switches (views are recreated).
    @Published var draft: String = ""
    @Published private(set) var pending: [StarviiPendingAttachment] = []
    @Published private(set) var isStreaming: Bool = false
    /// Live answer text for the streaming conversation. The
    /// streaming message in `conversations` is updated (and
    /// persisted) every ~2s; this is the smooth per-token copy.
    @Published private(set) var streamingText: String = ""
    /// e.g. "Uploading video… 40%", "Starvii is thinking…".
    @Published private(set) var statusText: String?
    /// Persistent load/save problem, still visible when the user
    /// first opens the tab after launch.
    @Published private(set) var loadError: String?
    @Published private(set) var hasKey: Bool = false
    /// Attachment/send problem the user must see (caps, no key…).
    /// Not auto-cleared: cap errors need reading. UI dismisses
    /// via clearAttachError().
    @Published private(set) var attachError: String?

    // Caps. Honest errors name the real limit; nothing is
    // silently truncated or dropped.
    private static let maxPending = 10
    private static let maxImageBytes: Int64 = 20 * 1024 * 1024
    private static let maxVideoBytes: Int64 = 200 * 1024 * 1024
    private static let maxFileBytes: Int64 = 50 * 1024 * 1024
    /// Gemini inline-data ceiling we stay under; larger payloads
    /// go through the Files API upload instead.
    private static let maxInlineBytes = 14 * 1024 * 1024
    private static let maxHistoryMessages = 40
    private static let maxTextFileChars = 200_000
    private static let systemInstruction =
        "You are Starvii, a helpful AI assistant inside NotchDesk on macOS. "
        + "Answer clearly and concisely, use markdown when it helps. "
        + "Analyse attached images, files and videos carefully."

    private let starviiDir: URL
    private var chatsDir: URL { starviiDir.appendingPathComponent("Chats", isDirectory: true) }
    private var attachmentsDir: URL { starviiDir.appendingPathComponent("Attachments", isDirectory: true) }
    /// When this service (session) started: orphan attachment
    /// folders older than this are swept on load; anything newer
    /// may belong to the live draft and is left alone.
    private let sessionStart = Date()
    private var loaded = false

    /// The not-yet-persisted conversation behind "New chat".
    /// Persisted (promoted into `conversations`) only once it
    /// has a message, so empty drafts never litter the list or
    /// the Chats folder. Pending attachments already copy into
    /// its folder so sending needs no file moves.
    private var draftConversation: StarviiConversation?
    /// Which conversation `pending` belongs to. Invariant:
    /// pending always belongs to the current conversation;
    /// switching chats clears it (with a note) rather than
    /// letting an attachment land in another chat's folder.
    private var pendingConversationID: UUID?
    /// Source paths of pending files, for duplicate detection.
    private var pendingSourcePaths: [UUID: String] = [:]
    /// Copies in flight; counts against the pending cap so a
    /// second drop can't overshoot while the first is copying.
    private var inFlightAttachCount = 0
    /// Bumped when pending is cleared / chats are wiped, so a
    /// copy that finishes afterwards is discarded (and its copy
    /// deleted) instead of resurrecting an attachment.
    private var attachGeneration = 0

    private let client = GeminiClient()
    private var generationTask: Task<Void, Never>?
    private var generationID = 0
    private var streamingConversationID: UUID?
    private var streamingMessageID: UUID?
    /// Token accumulator written by the client's @Sendable
    /// callback, read by the flush loop. Locked, never main-only.
    private let tokenBuffer = TokenBuffer()
    /// Files-API URIs per attachment, memory only (they expire
    /// after ~48h server-side; re-uploading next launch is fine,
    /// re-uploading every follow-up in one session is wasteful).
    private let uploadCache = UploadCache()
    /// Optimised inline JPEG per image attachment, so follow-up
    /// questions don't re-encode the same photo every send.
    private let optimisedImageCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 24
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    /// Downscaled thumbnails for message attachments, by id.
    private let thumbnailCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 100
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
    private var thumbnailLoading: Set<UUID> = []

    /// Serial queue for attachment copies: FIFO keeps pending in
    /// drop order, and a wipe enqueued later can't interleave.
    private let workQueue = DispatchQueue(label: "notchdesk.starvii",
                                          qos: .userInitiated)
    /// Concurrent queue for reads/encodes during turn building.
    private static let computeQueue = DispatchQueue(
        label: "notchdesk.starvii.compute", qos: .userInitiated,
        attributes: .concurrent)

    init() {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support")
        starviiDir = support.appendingPathComponent("NotchDesk/Starvii",
                                                    isDirectory: true)
        hasKey = KeychainStore.hasKey()
    }

    var current: StarviiConversation? {
        guard let currentID else { return nil }
        if let draftConversation, draftConversation.id == currentID {
            return draftConversation
        }
        return conversations.first { $0.id == currentID }
    }

    var storageDescription: String {
        var total: Int64 = 0
        for conversation in conversations {
            for message in conversation.messages {
                for attachment in message.attachments {
                    let (sum, overflow) = total.addingReportingOverflow(
                        max(0, attachment.byteSize))
                    total = overflow ? Int64.max : sum
                }
            }
        }
        for item in pending {
            let (sum, overflow) = total.addingReportingOverflow(
                max(0, item.byteSize))
            total = overflow ? Int64.max : sum
        }
        let chats = conversations.count
        return "\(chats) chat\(chats == 1 ? "" : "s") · "
            + ByteCountFormatter.string(fromByteCount: total,
                                        countStyle: .file)
    }

    func refreshKeyState() {
        hasKey = KeychainStore.hasKey()
    }

    func clearAttachError() {
        attachError = nil
    }

    // MARK: - Load

    /// First tab open loads chats from disk. Synchronous like the
    /// other services (chat JSON is text; even a large history
    /// parses in well under a frame budget at human scale), and
    /// idempotent so callers never need to track it.
    func loadIfNeeded() {
        refreshKeyState()
        guard !loaded else { return }
        loaded = true
        ensureDirectories()
        var loadedConversations: [StarviiConversation] = []
        var quarantinedIDs: Set<UUID> = []
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: chatsDir, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where entry.pathExtension == "json" {
            guard let id = UUID(uuidString: entry.deletingPathExtension()
                .lastPathComponent) else { continue }
            do {
                let data = try Data(contentsOf: entry)
                let envelope = try JSONDecoder().decode(
                    ChatEnvelope.self, from: data)
                var conversation = envelope.conversation
                // The file name is the identity; a mismatched id
                // inside would make delete/persist hit two files.
                conversation.id = id
                // A message still "streaming" on disk means the
                // app quit/crashed mid-answer: it is interrupted,
                // with whatever partial text was persisted.
                var cleaned = false
                for index in conversation.messages.indices
                where conversation.messages[index].state == "streaming" {
                    conversation.messages[index].state = "interrupted"
                    if conversation.messages[index].errorMessage == nil {
                        conversation.messages[index].errorMessage =
                            "Interrupted — NotchDesk quit while Starvii was answering."
                    }
                    cleaned = true
                }
                loadedConversations.append(conversation)
                if cleaned { persist(conversation, reporting: false) }
            } catch {
                // Never silently drop a chat: quarantine the file,
                // keep its attachments, load everything else.
                quarantinedIDs.insert(id)
                if let name = quarantine(entry) {
                    appendLoadError("One chat couldn't be read, so it was moved aside as \(name). Its attachments were kept and nothing was deleted.")
                } else {
                    appendLoadError("One chat couldn't be read and couldn't be moved aside; it was left untouched in the Starvii folder.")
                }
            }
        }
        conversations = Self.sorted(loadedConversations)
        if currentID == nil {
            currentID = conversations.first?.id
        }
        sweepOrphanAttachmentFolders(keeping: quarantinedIDs)
    }

    private func ensureDirectories() {
        for dir in [starviiDir, chatsDir, attachmentsDir] {
            do {
                try FileManager.default.createDirectory(
                    at: dir, withIntermediateDirectories: true)
            } catch {
                appendLoadError("The Starvii folder couldn't be created (\(error.localizedDescription)). Chats may not save.")
                return
            }
        }
    }

    /// Attachment folders with no chat file and older than this
    /// session are leftovers (draft attachments from a previous
    /// run, a chat deleted while copies were in flight): delete
    /// them. Quarantined chats keep theirs — their JSON is
    /// unreadable, not gone — and so does the live draft.
    private func sweepOrphanAttachmentFolders(keeping quarantined: Set<UUID>) {
        let known = Set(conversations.map(\.id)).union(quarantined)
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: attachmentsDir,
            includingPropertiesForKeys: [.contentModificationDateKey,
                                         .isDirectoryKey])) ?? []
        for entry in entries {
            guard let id = UUID(uuidString: entry.lastPathComponent),
                  !known.contains(id),
                  id != draftConversation?.id else { continue }
            let values = try? entry.resourceValues(
                forKeys: [.contentModificationDateKey, .isDirectoryKey])
            guard values?.isDirectory == true,
                  let modified = values?.contentModificationDate,
                  modified < sessionStart else { continue }
            try? FileManager.default.removeItem(at: entry)
        }
    }

    private static func sorted(
        _ list: [StarviiConversation]) -> [StarviiConversation] {
        list.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.createdAt > $1.createdAt
        }
    }

    private func appendLoadError(_ text: String) {
        loadError = loadError.map { "\($0) \(text)" } ?? text
    }

    /// Rename a corrupt file to `<name>.corrupt-<date>` next to
    /// the original (same pattern as Clipboard/Shelf). Returns
    /// the new file name, or nil.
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

    private struct ChatEnvelope: Codable {
        var version: Int
        var conversation: StarviiConversation
    }

    /// Atomic write of one chat. Synchronous on purpose (main
    /// queue): the caller must know the write landed before the
    /// UI implies the message is saved, and a quit right after
    /// sending must not lose it.
    @discardableResult
    private func persist(_ conversation: StarviiConversation,
                         reporting: Bool = true) -> Bool {
        ensureDirectories()
        do {
            let data = try JSONEncoder().encode(
                ChatEnvelope(version: 1, conversation: conversation))
            try data.write(to: chatFileURL(conversation.id),
                           options: .atomic)
            return true
        } catch {
            if reporting {
                appendLoadError("A chat couldn't be saved to disk (\(error.localizedDescription)). It is kept in the app for now and may not survive a restart.")
            }
            return false
        }
    }

    private func chatFileURL(_ id: UUID) -> URL {
        chatsDir.appendingPathComponent("\(id.uuidString).json")
    }

    // MARK: - Conversation management

    /// The current conversation, creating an in-memory draft if
    /// there is none (first attach/send after launch or a wipe).
    @discardableResult
    private func ensureCurrentConversation() -> StarviiConversation {
        if let current { return current }
        let now = Date()
        let draft = StarviiConversation(
            id: UUID(), title: "New chat", createdAt: now,
            updatedAt: now, model: "", messages: [])
        draftConversation = draft
        currentID = draft.id
        return draft
    }

    func newChat() {
        loadIfNeeded()
        // Already on a pristine draft: stay (a second draft would
        // orphan the first one's attachment folder for nothing).
        if let draftConversation, draftConversation.id == currentID,
           pending.isEmpty, inFlightAttachCount == 0,
           draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return
        }
        // Explicit action, so pending/draft clear silently.
        clearPending(deleteCopies: true)
        draft = ""
        attachError = nil
        draftConversation = nil
        currentID = nil
        ensureCurrentConversation()
    }

    func open(_ id: UUID) {
        loadIfNeeded()
        guard id != currentID else { return }
        guard conversations.contains(where: { $0.id == id })
                || draftConversation?.id == id else { return }
        if !pending.isEmpty || inFlightAttachCount > 0 {
            // Attachments belong to the chat they were added in;
            // carrying them across would file them under the
            // wrong conversation. Say so instead of vanishing.
            clearPending(deleteCopies: true)
            attachError = "Attachments were cleared because you switched chats."
        }
        // Draft text is kept: it is visible in the composer and
        // losing typed words on a chat switch is worse.
        currentID = id
    }

    func deleteConversation(_ id: UUID) {
        loadIfNeeded()
        if streamingConversationID == id {
            hardCancelGeneration()
        }
        if pendingConversationID == id {
            clearPending(deleteCopies: true)
        }
        if draftConversation?.id == id {
            draftConversation = nil
        }
        conversations.removeAll { $0.id == id }
        // Synchronous unlink: files disappear immediately and a
        // following attach/send can never race the deletion.
        try? FileManager.default.removeItem(at: chatFileURL(id))
        try? FileManager.default.removeItem(
            at: attachmentsDir.appendingPathComponent(id.uuidString,
                                                      isDirectory: true))
        uploadCache.removeAll()
        if currentID == id {
            currentID = conversations.first?.id
            if currentID == nil { ensureCurrentConversation() }
        }
    }

    func clearAllChats() {
        wipeAll(clearDraftText: false)
    }

    /// Chats, attachments and pending are deleted; the API key
    /// is deliberately KEPT (it lives in the Keychain and is
    /// removed only from Settings).
    func deleteAllData() {
        wipeAll(clearDraftText: true)
    }

    private func wipeAll(clearDraftText: Bool) {
        loadIfNeeded()
        hardCancelGeneration()
        attachGeneration += 1
        conversations = []
        draftConversation = nil
        currentID = nil
        pending = []
        pendingSourcePaths = [:]
        pendingConversationID = nil
        inFlightAttachCount = 0
        if clearDraftText { draft = "" }
        attachError = nil
        loadError = nil
        thumbnailCache.removeAllObjects()
        thumbnailLoading = []
        optimisedImageCache.removeAllObjects()
        uploadCache.removeAll()
        // Synchronous wipe of the whole Starvii contents, then
        // recreate empty: an async wipe could delete a chat the
        // user creates immediately afterwards. Unlinks are fast
        // even for large videos.
        try? FileManager.default.removeItem(at: chatsDir)
        try? FileManager.default.removeItem(at: attachmentsDir)
        ensureDirectories()
        ensureCurrentConversation()
    }

    /// App quit: a streaming answer is saved as interrupted with
    /// its partial text, never left "streaming" on disk.
    func persistNow() {
        guard loaded else { return }
        if isStreaming, let conversationID = streamingConversationID,
           let messageID = streamingMessageID {
            generationID += 1
            generationTask?.cancel()
            generationTask = nil
            updateMessage(conversationID: conversationID,
                          messageID: messageID) { message in
                message.text = tokenBuffer.snapshot()
                message.state = "interrupted"
                message.errorMessage =
                    "Interrupted — NotchDesk quit while Starvii was answering."
            }
            if let conversation = conversations.first(
                where: { $0.id == conversationID }) {
                persist(conversation, reporting: false)
            }
            resetStreamingState()
        } else if let current,
                  conversations.contains(where: { $0.id == current.id }) {
            persist(current, reporting: false)
        }
    }

    // MARK: - Attachments: validation and copying

    /// Validate synchronously (one stat per file, so errors are
    /// immediate and honest), copy off-main, publish on main in
    /// drop order.
    func addAttachments(urls: [URL]) {
        loadIfNeeded()
        guard !urls.isEmpty else { return }
        let conversation = ensureCurrentConversation()
        var errors: [String] = []
        var accepted: [(source: URL, pending: StarviiPendingAttachment,
                        scoped: Bool)] = []
        var seenPaths = Set(pendingSourcePaths.values)
        for url in urls {
            let name = url.lastPathComponent
            let path = url.standardizedFileURL.path
            if seenPaths.contains(path) {
                errors.append("“\(name)” is already attached.")
                continue
            }
            guard pending.count + inFlightAttachCount + accepted.count
                    < Self.maxPending else {
                errors.append("You can attach up to \(Self.maxPending) files at a time.")
                break
            }
            let values = try? url.resourceValues(
                forKeys: [.isDirectoryKey, .fileSizeKey])
            guard values?.isDirectory != true else {
                errors.append("“\(name)” is a folder — attach the files inside it instead.")
                continue
            }
            guard let size = values?.fileSize else {
                errors.append("“\(name)” couldn't be read.")
                continue
            }
            let kind = Self.kind(for: url)
            let cap = Self.cap(forKind: kind)
            guard Int64(size) <= cap else {
                errors.append("“\(name)” is \(Self.sizeText(Int64(size))) — \(kind == "image" ? "images" : kind == "video" ? "videos" : "files") can be up to \(Self.sizeText(cap)).")
                continue
            }
            seenPaths.insert(path)
            let id = UUID()
            let storedName = "\(id.uuidString)-\(Self.sanitizedFileName(name, fallback: "File"))"
            let destination = attachmentFolder(conversation.id)
                .appendingPathComponent(storedName)
            // Sandbox: hold the security scope until the copy
            // finishes off-main; balanced in the completion.
            let scoped = url.startAccessingSecurityScopedResource()
            accepted.append((url, StarviiPendingAttachment(
                id: id, kind: kind, fileName: name,
                mimeType: Self.mimeType(for: url),
                byteSize: Int64(size), storedURL: destination,
                thumbnailData: nil), scoped))
        }
        if !errors.isEmpty {
            attachError = errors.joined(separator: " ")
        }
        guard !accepted.isEmpty else { return }
        attachError = errors.isEmpty ? nil : attachError
        pendingConversationID = conversation.id
        inFlightAttachCount += accepted.count
        for item in accepted {
            pendingSourcePaths[item.pending.id] =
                item.source.standardizedFileURL.path
        }
        let generation = attachGeneration
        let folder = attachmentFolder(conversation.id)
        workQueue.async { [weak self] in
            try? FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true)
            for item in accepted {
                let partial = folder.appendingPathComponent(
                    ".partial-\(item.pending.id.uuidString)")
                var copied = false
                do {
                    // Copy to a partial name, then move into
                    // place: an interrupted copy never leaves a
                    // truncated file under the real name.
                    try FileManager.default.copyItem(
                        at: item.source, to: partial)
                    try FileManager.default.moveItem(
                        at: partial, to: item.pending.storedURL)
                    copied = true
                } catch {
                    try? FileManager.default.removeItem(at: partial)
                }
                if item.scoped {
                    item.source.stopAccessingSecurityScopedResource()
                }
                let pendingItem = item.pending
                let success = copied
                DispatchQueue.main.async {
                    guard let self else { return }
                    // Only this batch's completions may decrement
                    // the counter; a stale completion after a
                    // clear would otherwise eat a newer batch's
                    // reservation and overshoot the cap.
                    if generation == self.attachGeneration {
                        self.inFlightAttachCount = max(
                            0, self.inFlightAttachCount - 1)
                    }
                    guard generation == self.attachGeneration,
                          self.pendingConversationID == conversation.id
                    else {
                        // Cleared/switched mid-copy: delete the
                        // copy, never resurrect the attachment.
                        self.pendingSourcePaths[pendingItem.id] = nil
                        self.deleteCopyAndEmptyFolder(pendingItem.storedURL)
                        return
                    }
                    if success {
                        self.pending.append(pendingItem)
                        self.loadPendingThumbnail(pendingItem)
                    } else {
                        self.pendingSourcePaths[pendingItem.id] = nil
                        self.attachError =
                            "“\(pendingItem.fileName)” couldn't be copied in."
                    }
                }
            }
        }
    }

    /// Pasted/dropped image data (no source file). Type is
    /// sniffed from the bytes so the stored name and MIME are
    /// honest even when the suggested name has no extension.
    func addImageData(_ data: Data, suggestedName: String) {
        loadIfNeeded()
        guard !data.isEmpty else {
            attachError = "That image was empty."
            return
        }
        guard Int64(data.count) <= Self.maxImageBytes else {
            attachError = "That image is \(Self.sizeText(Int64(data.count))) — images can be up to \(Self.sizeText(Self.maxImageBytes))."
            return
        }
        guard pending.count + inFlightAttachCount < Self.maxPending else {
            attachError = "You can attach up to \(Self.maxPending) files at a time."
            return
        }
        let conversation = ensureCurrentConversation()
        let sniffed = Self.sniffImageType(data)
        var base = Self.sanitizedFileName(suggestedName, fallback: "Image")
        base = (base as NSString).deletingPathExtension
        if base.isEmpty { base = "Image" }
        let fileName = "\(base).\(sniffed.ext)"
        let id = UUID()
        let destination = attachmentFolder(conversation.id)
            .appendingPathComponent("\(id.uuidString)-\(fileName)")
        let item = StarviiPendingAttachment(
            id: id, kind: "image", fileName: fileName,
            mimeType: sniffed.mime, byteSize: Int64(data.count),
            storedURL: destination, thumbnailData: nil)
        attachError = nil
        pendingConversationID = conversation.id
        inFlightAttachCount += 1
        let generation = attachGeneration
        let folder = attachmentFolder(conversation.id)
        workQueue.async { [weak self] in
            try? FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true)
            let partial = folder.appendingPathComponent(
                ".partial-\(id.uuidString)")
            var written = false
            do {
                try data.write(to: partial)
                try FileManager.default.moveItem(at: partial,
                                                 to: destination)
                written = true
            } catch {
                try? FileManager.default.removeItem(at: partial)
            }
            let success = written
            DispatchQueue.main.async {
                guard let self else { return }
                if generation == self.attachGeneration {
                    self.inFlightAttachCount = max(
                        0, self.inFlightAttachCount - 1)
                }
                guard generation == self.attachGeneration,
                      self.pendingConversationID == conversation.id else {
                    self.deleteCopyAndEmptyFolder(destination)
                    return
                }
                if success {
                    self.pending.append(item)
                    self.loadPendingThumbnail(item)
                } else {
                    self.attachError = "That image couldn't be saved."
                }
            }
        }
    }

    func removePending(_ id: UUID) {
        guard let item = pending.first(where: { $0.id == id }) else { return }
        pending.removeAll { $0.id == id }
        pendingSourcePaths[id] = nil
        if pending.isEmpty { pendingConversationID = nil }
        // Removing deletes NotchDesk's copy, never the original.
        deleteCopyAndEmptyFolder(item.storedURL)
    }

    private func clearPending(deleteCopies: Bool) {
        attachGeneration += 1
        let copies = pending.map(\.storedURL)
        pending = []
        pendingSourcePaths = [:]
        pendingConversationID = nil
        inFlightAttachCount = 0
        if deleteCopies {
            for url in copies { deleteCopyAndEmptyFolder(url) }
        }
    }

    /// Delete a stored copy off-main; if its conversation folder
    /// is then empty (a discarded draft), remove that too so
    /// orphan folders don't accumulate within a session.
    private func deleteCopyAndEmptyFolder(_ url: URL) {
        workQueue.async {
            try? FileManager.default.removeItem(at: url)
            let folder = url.deletingLastPathComponent()
            let remaining = (try? FileManager.default
                .contentsOfDirectory(atPath: folder.path)) ?? []
            if remaining.isEmpty {
                try? FileManager.default.removeItem(at: folder)
            }
        }
    }

    private func attachmentFolder(_ conversationID: UUID) -> URL {
        attachmentsDir.appendingPathComponent(
            conversationID.uuidString, isDirectory: true)
    }

    /// Safe URL for an attachment: the real copy when the stored
    /// relative path validates, otherwise a nonexistent
    /// placeholder inside the Starvii folder — never outside it.
    func attachmentURL(_ a: StarviiAttachment) -> URL {
        validatedAttachmentURL(a)
            ?? starviiDir.appendingPathComponent(
                ".missing-\(a.id.uuidString)")
    }

    private func validatedAttachmentURL(_ a: StarviiAttachment) -> URL? {
        let parts = a.relativePath.split(separator: "/",
                                         omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "Attachments",
              UUID(uuidString: String(parts[1])) != nil,
              Self.isPlainStoredName(String(parts[2])) else { return nil }
        return starviiDir.appendingPathComponent(a.relativePath)
    }

    private static func isPlainStoredName(_ name: String) -> Bool {
        !name.isEmpty
            && name != "." && name != ".."
            && !name.hasPrefix(".partial-")
            && !name.contains("/")
            && !name.contains("\0")
            && (name as NSString).lastPathComponent == name
    }

    /// Make an arbitrary source name safe to store: last path
    /// component only, no separators or colons, never empty or a
    /// dot-name, short enough (with the UUID prefix) for the
    /// 255-byte file-name limit. Same rule as the Shelf.
    private static func sanitizedFileName(_ raw: String,
                                          fallback: String) -> String {
        var name = raw.split(separator: "/").last.map(String.init) ?? ""
        name = name.replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name == "." || name == ".." {
            name = fallback
        }
        if name.utf8.count > 180 {
            let ext = (name as NSString).pathExtension
            var base = (name as NSString).deletingPathExtension
            let suffix = ext.isEmpty ? "" : ".\(ext)"
            while !base.isEmpty,
                  base.utf8.count + suffix.utf8.count > 180 {
                base.removeLast()
            }
            name = base.isEmpty ? fallback : base + suffix
        }
        return name
    }

    private static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes),
                                  countStyle: .file)
    }

    private static func cap(forKind kind: String) -> Int64 {
        switch kind {
        case "image": return maxImageBytes
        case "video": return maxVideoBytes
        default: return maxFileBytes
        }
    }

    // MARK: - Kind and MIME detection

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "heif", "gif",
        "bmp", "tif", "tiff", "avif",
    ]
    private static let videoExtensions: Set<String> = [
        "mp4", "mov", "webm", "mkv", "avi", "m4v", "mpg", "mpeg",
    ]
    /// Extensions whose contents are sent as a text part (the
    /// model reads them far better as text than as a blob).
    private static let textExtensions: Set<String> = [
        "txt", "md", "markdown", "csv", "tsv", "json", "jsonl",
        "log", "swift", "py", "js", "ts", "jsx", "tsx", "java",
        "c", "h", "cpp", "hpp", "cs", "go", "rs", "rb", "php",
        "html", "htm", "css", "xml", "yml", "yaml", "toml",
        "ini", "sh", "zsh", "bash", "sql", "r", "kt", "scala",
        "pl", "lua", "text",
    ]

    private static func kind(for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        if let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .image) { return "image" }
            if type.conforms(to: .movie) || type.conforms(to: .video) {
                return "video"
            }
        }
        if imageExtensions.contains(ext) { return "image" }
        if videoExtensions.contains(ext) { return "video" }
        return "file"
    }

    /// Explicit map first (UTType has no MIME for some of these,
    /// e.g. .md/.mkv), then UTType's preferred MIME, then a
    /// neutral fallback the upload attempt can still try.
    private static func mimeType(for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        if let mime = mimeByExtension[ext] { return mime }
        if let mime = UTType(filenameExtension: ext)?.preferredMIMEType {
            return mime
        }
        return "application/octet-stream"
    }

    private static let mimeByExtension: [String: String] = [
        "png": "image/png", "jpg": "image/jpeg",
        "jpeg": "image/jpeg", "webp": "image/webp",
        "heic": "image/heic", "heif": "image/heif",
        "gif": "image/gif", "bmp": "image/bmp",
        "tif": "image/tiff", "tiff": "image/tiff",
        "avif": "image/avif",
        "mp4": "video/mp4", "mov": "video/quicktime",
        "webm": "video/webm", "mkv": "video/x-matroska",
        "avi": "video/x-msvideo", "m4v": "video/x-m4v",
        "mpg": "video/mpeg", "mpeg": "video/mpeg",
        "pdf": "application/pdf",
        "txt": "text/plain", "text": "text/plain",
        "md": "text/markdown", "markdown": "text/markdown",
        "csv": "text/csv", "tsv": "text/tab-separated-values",
        "json": "application/json", "jsonl": "application/json",
        "log": "text/plain", "xml": "application/xml",
        "html": "text/html", "htm": "text/html",
        "css": "text/css", "js": "text/javascript",
        "ts": "text/typescript", "swift": "text/x-swift",
        "py": "text/x-python", "java": "text/x-java",
        "c": "text/x-c", "h": "text/x-c", "cpp": "text/x-c++",
        "hpp": "text/x-c++", "cs": "text/x-csharp",
        "go": "text/x-go", "rs": "text/x-rust",
        "rb": "text/x-ruby", "php": "text/x-php",
        "sh": "text/x-shellscript", "zsh": "text/x-shellscript",
        "bash": "text/x-shellscript", "sql": "application/sql",
        "yml": "application/yaml", "yaml": "application/yaml",
        "toml": "application/toml",
        "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        "doc": "application/msword",
        "xls": "application/vnd.ms-excel",
        "ppt": "application/vnd.ms-powerpoint",
        "rtf": "application/rtf", "zip": "application/zip",
        "mp3": "audio/mpeg", "wav": "audio/wav",
        "m4a": "audio/mp4", "aac": "audio/aac",
        "ogg": "audio/ogg", "flac": "audio/flac",
    ]

    private static func isTextLike(_ attachment: StarviiAttachment) -> Bool {
        if attachment.mimeType.hasPrefix("text/")
            || attachment.mimeType == "application/json"
            || attachment.mimeType == "application/xml"
            || attachment.mimeType == "application/yaml"
            || attachment.mimeType == "application/toml" {
            return true
        }
        let ext = (attachment.fileName as NSString)
            .pathExtension.lowercased()
        return textExtensions.contains(ext)
    }

    /// Magic-byte sniff for pasted image data.
    private static func sniffImageType(
        _ data: Data) -> (ext: String, mime: String) {
        let head = [UInt8](data.prefix(12))
        func has(_ bytes: [UInt8], at offset: Int = 0) -> Bool {
            guard head.count >= offset + bytes.count else { return false }
            return Array(head[offset..<(offset + bytes.count)]) == bytes
        }
        if has([0x89, 0x50, 0x4E, 0x47]) { return ("png", "image/png") }
        if has([0xFF, 0xD8, 0xFF]) { return ("jpg", "image/jpeg") }
        if has([0x47, 0x49, 0x46]) { return ("gif", "image/gif") }
        if has([0x52, 0x49, 0x46, 0x46]) && has([0x57, 0x45, 0x42, 0x50], at: 8) {
            return ("webp", "image/webp")
        }
        if has([0x42, 0x4D]) { return ("bmp", "image/bmp") }
        if has([0x49, 0x49, 0x2A, 0x00]) || has([0x4D, 0x4D, 0x00, 0x2A]) {
            return ("tiff", "image/tiff")
        }
        // ISO-BMFF brand at bytes 8-11 (heic/heif/avif family).
        if head.count >= 12, has([0x66, 0x74, 0x79, 0x70], at: 4) {
            let brand = String(bytes: head[8..<12], encoding: .ascii) ?? ""
            if brand.hasPrefix("avif") { return ("avif", "image/avif") }
            if brand.hasPrefix("hei") || brand.hasPrefix("mif") {
                return ("heic", "image/heic")
            }
        }
        return ("png", "image/png")
    }

    // MARK: - Thumbnails

    /// Cached, downscaled thumbnail JPEG for a message
    /// attachment. Images decode synchronously on a cache miss
    /// (CGImageSource decodes the 160px thumbnail directly, a
    /// few ms, then it is cached); video posters are generated
    /// asynchronously and the view is nudged via objectWillChange
    /// when one lands. Files have no thumbnail.
    func thumbnailData(for a: StarviiAttachment) -> Data? {
        if let cached = thumbnailCache.object(
            forKey: a.id.uuidString as NSString) {
            return cached as Data
        }
        guard let url = validatedAttachmentURL(a) else { return nil }
        switch a.kind {
        case "image":
            guard let data = Self.imageThumbnailJPEG(at: url) else {
                return nil
            }
            thumbnailCache.setObject(data as NSData,
                                     forKey: a.id.uuidString as NSString,
                                     cost: data.count)
            return data
        case "video":
            loadVideoPoster(id: a.id, url: url) { [weak self] data in
                guard let self, let data else { return }
                self.thumbnailCache.setObject(
                    data as NSData,
                    forKey: a.id.uuidString as NSString,
                    cost: data.count)
                // No dedicated published version in the contract;
                // objectWillChange re-renders rows, which then
                // pick the poster up from the cache.
                self.objectWillChange.send()
            }
            return nil
        default:
            return nil
        }
    }

    private func loadPendingThumbnail(_ item: StarviiPendingAttachment) {
        switch item.kind {
        case "image":
            let url = item.storedURL
            workQueue.async { [weak self] in
                let data = Self.imageThumbnailJPEG(at: url)
                DispatchQueue.main.async {
                    guard let self, let data,
                          let index = self.pending.firstIndex(
                            where: { $0.id == item.id }) else { return }
                    self.pending[index].thumbnailData = data
                    // Pending id becomes the attachment id on
                    // send, so seed the message cache too.
                    self.thumbnailCache.setObject(
                        data as NSData,
                        forKey: item.id.uuidString as NSString,
                        cost: data.count)
                }
            }
        case "video":
            loadVideoPoster(id: item.id, url: item.storedURL) {
                [weak self] data in
                guard let self, let data,
                      let index = self.pending.firstIndex(
                        where: { $0.id == item.id }) else { return }
                self.pending[index].thumbnailData = data
                self.thumbnailCache.setObject(
                    data as NSData,
                    forKey: item.id.uuidString as NSString,
                    cost: data.count)
            }
        default:
            break
        }
    }

    /// Poster frame via AVFoundation. Completion is always
    /// delivered on the main queue; a failed poster (unsupported
    /// codec etc.) simply leaves the generic video icon.
    private func loadVideoPoster(id: UUID, url: URL,
                                 completion: @escaping @MainActor (Data?) -> Void) {
        guard !thumbnailLoading.contains(id) else { return }
        thumbnailLoading.insert(id)
        Task { [weak self] in
            let data = await Self.videoPosterJPEG(at: url)
            await MainActor.run {
                self?.thumbnailLoading.remove(id)
                completion(data)
            }
        }
    }

    private static func videoPosterJPEG(at url: URL) async -> Data? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 320)
        // Half a second in: frame zero is often black/fade-in.
        let time = CMTime(seconds: 0.5, preferredTimescale: 600)
        if let (image, _) = try? await generator.image(at: time) {
            return jpegData(from: image, quality: 0.8)
        }
        if let (image, _) = try? await generator.image(at: .zero) {
            return jpegData(from: image, quality: 0.8)
        }
        return nil
    }

    /// Downscaled (max 160px) JPEG via CGImageSource, which
    /// decodes the thumbnail directly instead of the full image.
    private static func imageThumbnailJPEG(at url: URL) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 160,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(
                source, 0, options as CFDictionary) else { return nil }
        return jpegData(from: image, quality: 0.8)
    }

    /// JPEG encode, flattening alpha onto white first (a
    /// transparent PNG screenshot would otherwise go black).
    private static func jpegData(from image: CGImage,
                                 quality: Double) -> Data? {
        var image = image
        let alpha = image.alphaInfo
        if alpha != .none && alpha != .noneSkipFirst
            && alpha != .noneSkipLast {
            let width = image.width
            let height = image.height
            guard width > 0, height > 0,
                  let context = CGContext(
                    data: nil, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return nil }
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1,
                                         alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width,
                                height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width,
                                           height: height))
            guard let flattened = context.makeImage() else { return nil }
            image = flattened
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData, UTType.jpeg.identifier as CFString,
            1, nil) else { return nil }
        CGImageDestinationAddImage(
            destination, image,
            [kCGImageDestinationLossyCompressionQuality: quality]
                as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    // MARK: - Send / stop / retry

    func send(model: String) {
        loadIfNeeded()
        guard !isStreaming else {
            if streamingConversationID != currentID {
                attachError = "Starvii is still answering in another chat — stop it there first."
            }
            return
        }
        guard let apiKey = KeychainStore.load(), !apiKey.isEmpty else {
            refreshKeyState()
            attachError = "Add your Gemini API key in Settings to chat with Starvii."
            return
        }
        guard inFlightAttachCount == 0 else {
            attachError = "Attachments are still copying in — send again in a moment."
            return
        }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !pending.isEmpty else { return }
        let conversation = ensureCurrentConversation()
        // Pending must belong to this conversation; if state ever
        // drifted, dropping it beats filing files under the
        // wrong chat.
        let attachments: [StarviiAttachment]
        if pendingConversationID == conversation.id {
            attachments = pending.map { item in
                StarviiAttachment(
                    id: item.id, kind: item.kind,
                    fileName: item.fileName, mimeType: item.mimeType,
                    byteSize: item.byteSize,
                    relativePath: "Attachments/\(conversation.id.uuidString)/\(item.storedURL.lastPathComponent)")
            }
        } else {
            attachments = []
        }
        let message = StarviiMessage(
            id: UUID(), role: "user", text: text,
            attachments: attachments, createdAt: Date(),
            state: "sent", errorMessage: nil)
        draft = ""
        pending = []
        pendingSourcePaths = [:]
        pendingConversationID = nil
        attachError = nil
        mutateConversation(conversation.id) { updated in
            updated.messages.append(message)
            updated.model = model
            updated.updatedAt = Date()
            if updated.messages.count == 1 {
                updated.title = Self.title(
                    fromText: text,
                    attachmentName: attachments.first?.fileName)
            }
        }
        startGeneration(conversationID: conversation.id,
                        model: model, apiKey: apiKey)
    }

    private static func title(fromText text: String,
                              attachmentName: String?) -> String {
        let oneLine = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if !oneLine.isEmpty {
            return String(oneLine.prefix(50))
        }
        return attachmentName ?? "New chat"
    }

    /// Stop the current answer. The partial text is kept as a
    /// "stopped" message; finalisation happens in the generation
    /// task so state transitions stay in one place.
    func stop() {
        guard isStreaming else { return }
        generationTask?.cancel()
    }

    /// Regenerate after an error/stop/interruption: drop the
    /// failed model message and answer the same user turn again.
    func retryLast(model: String) {
        loadIfNeeded()
        guard !isStreaming, let conversation = current,
              let last = conversation.messages.last,
              last.role == "model",
              ["error", "interrupted", "stopped"].contains(last.state),
              conversation.messages.dropLast().last?.role == "user"
        else { return }
        guard let apiKey = KeychainStore.load(), !apiKey.isEmpty else {
            refreshKeyState()
            attachError = "Add your Gemini API key in Settings to chat with Starvii."
            return
        }
        attachError = nil
        mutateConversation(conversation.id) { updated in
            updated.messages.removeLast()
            updated.model = model
            updated.updatedAt = Date()
        }
        startGeneration(conversationID: conversation.id,
                        model: model, apiKey: apiKey)
    }

    /// Apply a change to a conversation wherever it lives
    /// (draft or persisted list), promoting a draft into the
    /// list once it has a message, then persist + re-sort.
    private func mutateConversation(
        _ id: UUID, _ change: (inout StarviiConversation) -> Void) {
        if var draft = draftConversation, draft.id == id {
            change(&draft)
            if draft.messages.isEmpty {
                draftConversation = draft
            } else {
                draftConversation = nil
                conversations.append(draft)
                conversations = Self.sorted(conversations)
                persist(draft)
            }
            return
        }
        guard let index = conversations.firstIndex(
            where: { $0.id == id }) else { return }
        change(&conversations[index])
        let updated = conversations[index]
        conversations = Self.sorted(conversations)
        persist(updated)
    }

    private func updateMessage(
        conversationID: UUID, messageID: UUID,
        _ change: (inout StarviiMessage) -> Void) {
        guard let cIndex = conversations.firstIndex(
                where: { $0.id == conversationID }),
              let mIndex = conversations[cIndex].messages.firstIndex(
                where: { $0.id == messageID }) else { return }
        change(&conversations[cIndex].messages[mIndex])
    }

    // MARK: - Generation

    private func startGeneration(conversationID: UUID, model: String,
                                 apiKey: String) {
        let placeholder = StarviiMessage(
            id: UUID(), role: "model", text: "", attachments: [],
            createdAt: Date(), state: "streaming", errorMessage: nil)
        mutateConversation(conversationID) { updated in
            updated.messages.append(placeholder)
        }
        guard let conversation = conversations.first(
            where: { $0.id == conversationID }) else { return }
        // History snapshot excludes the placeholder itself.
        let history = conversation.messages.filter {
            $0.id != placeholder.id
        }
        generationID += 1
        let generation = generationID
        streamingConversationID = conversationID
        streamingMessageID = placeholder.id
        tokenBuffer.reset()
        streamingText = ""
        statusText = "Starvii is thinking…"
        isStreaming = true
        generationTask = Task { [weak self] in
            await self?.runGeneration(
                generation: generation,
                conversationID: conversationID,
                messageID: placeholder.id, model: model,
                apiKey: apiKey, history: history)
        }
    }

    /// Hard cancel for delete/clear/quit paths: bump the
    /// generation so the task's finalisation is discarded, and
    /// reset streaming state immediately (the conversation it
    /// belonged to is going away).
    private func hardCancelGeneration() {
        guard isStreaming else { return }
        generationID += 1
        generationTask?.cancel()
        generationTask = nil
        resetStreamingState()
    }

    private func resetStreamingState() {
        isStreaming = false
        streamingText = ""
        statusText = nil
        streamingConversationID = nil
        streamingMessageID = nil
        tokenBuffer.reset()
    }

    private func runGeneration(generation: Int, conversationID: UUID,
                               messageID: UUID, model: String,
                               apiKey: String,
                               history: [StarviiMessage]) async {
        // Flush loop: tokens land in the locked buffer from the
        // client's callback; publishing every ~60ms keeps the UI
        // smooth without a re-render per token. Partial text is
        // persisted every ~2s so a crash/quit keeps the answer
        // so far.
        let flushTask = Task { [weak self] in
            var lastFlushed = ""
            var lastPersist = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000)
                guard let self else { return }
                let snapshot = self.tokenBuffer.snapshot()
                let shouldPersist = !snapshot.isEmpty
                    && Date().timeIntervalSince(lastPersist) >= 2
                guard snapshot != lastFlushed || shouldPersist else {
                    continue
                }
                lastFlushed = snapshot
                if shouldPersist { lastPersist = Date() }
                let persistPartial = shouldPersist
                await MainActor.run {
                    guard generation == self.generationID,
                          self.isStreaming else { return }
                    if self.streamingText != snapshot {
                        self.streamingText = snapshot
                    }
                    if !snapshot.isEmpty, self.statusText != nil {
                        self.statusText = nil
                    }
                    if persistPartial {
                        self.updateMessage(
                            conversationID: conversationID,
                            messageID: messageID) { $0.text = snapshot }
                        if let conversation = self.conversations.first(
                            where: { $0.id == conversationID }) {
                            self.persist(conversation, reporting: false)
                        }
                    }
                }
            }
        }

        var result: GeminiStreamResult?
        var failure: Error?
        do {
            let turns = try await buildTurns(
                history: history, apiKey: apiKey,
                generation: generation)
            try Task.checkCancellation()
            result = try await client.streamChat(
                apiKey: apiKey, model: model,
                systemInstruction: Self.systemInstruction,
                turns: turns,
                onToken: { [tokenBuffer] token in
                    tokenBuffer.append(token)
                })
        } catch {
            failure = error
        }
        flushTask.cancel()
        let partial = tokenBuffer.snapshot()
        await MainActor.run {
            self.finalizeGeneration(
                generation: generation, conversationID: conversationID,
                messageID: messageID, result: result,
                failure: failure, partial: partial)
        }
    }

    /// Single place where a generation ends: message state,
    /// persistence and streaming flags all settle together on
    /// main, so the UI never sees a half-finished transition.
    private func finalizeGeneration(generation: Int,
                                    conversationID: UUID,
                                    messageID: UUID,
                                    result: GeminiStreamResult?,
                                    failure: Error?,
                                    partial: String) {
        // Stale: the chat was deleted/cleared mid-answer and
        // state was already reset by the hard cancel.
        guard generation == generationID else { return }
        generationTask = nil
        updateMessage(conversationID: conversationID,
                      messageID: messageID) { message in
            if let result {
                message.text = result.text.isEmpty ? partial : result.text
                message.state = "sent"
                if result.finishReason == "MAX_TOKENS" {
                    message.errorMessage =
                        "Answer was cut off (length limit)."
                } else if let reason = result.finishReason,
                          reason != "STOP" {
                    message.errorMessage =
                        "Answer stopped early (\(reason))."
                } else {
                    message.errorMessage = nil
                }
            } else if let failure {
                message.text = partial
                if failure is CancellationError
                    || (failure as? GeminiError) == .cancelled {
                    message.state = "stopped"
                    message.errorMessage = nil
                } else if let geminiError = failure as? GeminiError {
                    message.state = isInterrupted(geminiError)
                        ? "interrupted" : "error"
                    message.errorMessage = geminiError.userMessage
                } else {
                    message.state = "error"
                    message.errorMessage =
                        "Something went wrong (\(failure.localizedDescription))."
                }
            } else {
                // Unreachable by construction; never leave a
                // message stuck in "streaming".
                message.text = partial
                message.state = "error"
                message.errorMessage = "Something went wrong."
            }
        }
        if let index = conversations.firstIndex(
            where: { $0.id == conversationID }) {
            conversations[index].updatedAt = Date()
            let updated = conversations[index]
            conversations = Self.sorted(conversations)
            persist(updated)
        }
        resetStreamingState()
    }

    private func isInterrupted(_ error: GeminiError) -> Bool {
        if case .interrupted = error { return true }
        return false
    }

    /// Status updates from off-main work, generation-guarded so
    /// a stale upload can't overwrite a newer state.
    private func setStatus(_ text: String?, generation: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self, generation == self.generationID,
                  self.isStreaming else { return }
            self.statusText = text
        }
    }

    // MARK: - Turn building

    /// Build Gemini turns from history: last 40 messages, failed
    /// model messages excluded (their partial text would poison
    /// the context), consecutive same-role messages merged and a
    /// leading model turn dropped, because the API expects
    /// alternating user/model turns starting with the user.
    /// Trimming is silent — the chat on screen keeps everything.
    private func buildTurns(history: [StarviiMessage], apiKey: String,
                            generation: Int) async throws -> [GeminiTurn] {
        let usable = history.filter { message in
            if message.role == "model" {
                return message.state != "error"
                    && message.state != "streaming"
                    && !message.text.isEmpty
            }
            return !message.text.isEmpty || !message.attachments.isEmpty
        }
        let window = Array(usable.suffix(Self.maxHistoryMessages))
        var turns: [GeminiTurn] = []
        for message in window {
            try Task.checkCancellation()
            var parts: [GeminiPart] = []
            for attachment in message.attachments {
                parts.append(contentsOf: try await geminiParts(
                    for: attachment, apiKey: apiKey,
                    generation: generation))
            }
            if !message.text.isEmpty {
                parts.append(.text(message.text))
            }
            guard !parts.isEmpty else { continue }
            if var last = turns.last, last.role == message.role {
                last.parts.append(contentsOf: parts)
                turns[turns.count - 1] = last
            } else {
                turns.append(GeminiTurn(role: message.role, parts: parts))
            }
        }
        while turns.first?.role == "model" {
            turns.removeFirst()
        }
        return turns
    }

    /// One attachment → Gemini parts:
    /// - text-like file: contents as a text part (capped, with a
    ///   truncation note) — the model reads code/logs best as text
    /// - image: optimised inline JPEG (max 2048px, q0.85);
    ///   upload only if still over the inline ceiling
    /// - video: always Files API upload, with progress status
    /// - PDF / audio ≤14MB: inline; larger: upload
    /// - other binary: upload attempt (the API decides; its
    ///   error surfaces honestly if the type is unsupported)
    private func geminiParts(for attachment: StarviiAttachment,
                       apiKey: String,
                       generation: Int) async throws -> [GeminiPart] {
        guard let url = validatedAttachmentURL(attachment),
              FileManager.default.fileExists(atPath: url.path) else {
            // Honest placeholder instead of silently pretending
            // the attachment was never there.
            return [.text("[Attached file “\(attachment.fileName)” is no longer available.]")]
        }
        if attachment.kind == "file", Self.isTextLike(attachment) {
            let text = await Self.compute {
                Self.readTextFile(at: url, name: attachment.fileName)
            }
            return [.text(text)]
        }
        switch attachment.kind {
        case "image":
            if let data = await optimisedImageData(
                attachment: attachment, url: url),
               data.count <= Self.maxInlineBytes {
                return [.inlineData(mimeType: "image/jpeg", data: data)]
            }
            // Optimisation failed (exotic format) but the
            // original fits inline: send it as-is.
            if attachment.byteSize <= Int64(Self.maxInlineBytes),
               let data = await Self.compute({ try? Data(contentsOf: url) }) {
                return [.inlineData(mimeType: attachment.mimeType,
                                    data: data)]
            }
            let uri = try await uploadedURI(
                attachment: attachment, url: url, apiKey: apiKey,
                generation: generation)
            return [.fileData(mimeType: attachment.mimeType, uri: uri)]
        case "video":
            let uri = try await uploadedURI(
                attachment: attachment, url: url, apiKey: apiKey,
                generation: generation)
            return [.fileData(mimeType: attachment.mimeType, uri: uri)]
        default:
            let inlineable = attachment.mimeType == "application/pdf"
                || attachment.mimeType.hasPrefix("audio/")
            if inlineable,
               attachment.byteSize <= Int64(Self.maxInlineBytes),
               let data = await Self.compute({ try? Data(contentsOf: url) }) {
                return [.inlineData(mimeType: attachment.mimeType,
                                    data: data)]
            }
            let uri = try await uploadedURI(
                attachment: attachment, url: url, apiKey: apiKey,
                generation: generation)
            return [.fileData(mimeType: attachment.mimeType, uri: uri)]
        }
    }

    /// Files API upload with session caching: a video discussed
    /// over several follow-ups uploads once, not per question.
    private func uploadedURI(attachment: StarviiAttachment, url: URL,
                             apiKey: String,
                             generation: Int) async throws -> String {
        if let cached = uploadCache.uri(for: attachment.id) {
            return cached
        }
        setStatus("Uploading \(attachment.fileName)…",
                  generation: generation)
        let name = attachment.fileName
        let uri = try await client.uploadFile(
            apiKey: apiKey, fileURL: url,
            mimeType: attachment.mimeType, displayName: name,
            onProgress: { [weak self] fraction in
                let percent = Int((fraction * 100).rounded())
                self?.setStatus("Uploading \(name)… \(percent)%",
                                generation: generation)
            })
        uploadCache.store(uri, for: attachment.id)
        setStatus("Starvii is thinking…", generation: generation)
        return uri
    }

    /// Downscale to max 2048px JPEG q0.85 — full-resolution
    /// photos waste tokens and bandwidth with no quality gain
    /// for the model. Cached per attachment for follow-ups.
    private func optimisedImageData(attachment: StarviiAttachment,
                                    url: URL) async -> Data? {
        if let cached = optimisedImageCache.object(
            forKey: attachment.id.uuidString as NSString) {
            return cached as Data
        }
        let data = await Self.compute { () -> Data? in
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048,
            ]
            guard let source = CGImageSourceCreateWithURL(
                    url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(
                    source, 0, options as CFDictionary) else {
                return nil
            }
            return Self.jpegData(from: image, quality: 0.85)
        }
        if let data {
            optimisedImageCache.setObject(
                data as NSData,
                forKey: attachment.id.uuidString as NSString,
                cost: data.count)
        }
        return data
    }

    /// Read a text-like file capped at 200k characters. Reads a
    /// bounded byte prefix (4 bytes/char worst case) so a 50MB
    /// log never loads whole just to be truncated.
    private static func readTextFile(at url: URL, name: String) -> String {
        let byteCap = maxTextFileChars * 4 + 1024
        var data = Data()
        if let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            data = (try? handle.read(upToCount: byteCap)) ?? Data()
        }
        var text = String(decoding: data, as: UTF8.self)
        var truncated = false
        if text.count > maxTextFileChars {
            text = String(text.prefix(maxTextFileChars))
            truncated = true
        } else if data.count >= byteCap {
            truncated = true
        }
        var result = "[File: \(name)]\n\(text)"
        if truncated {
            result += "\n[File truncated at \(maxTextFileChars) characters.]"
        }
        return result
    }

    /// Run heavy synchronous work (reads, encodes) off the
    /// cooperative pool so streaming/cancellation stay responsive.
    private static func compute<T: Sendable>(
        _ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            computeQueue.async {
                continuation.resume(returning: work())
            }
        }
    }
}

// MARK: - Locked helpers

/// Token accumulator: written from the Gemini client's
/// @Sendable callback (any queue), read by the flush loop.
private final class TokenBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func append(_ token: String) {
        lock.lock()
        text += token
        lock.unlock()
    }

    func snapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        return text
    }

    func reset() {
        lock.lock()
        text = ""
        lock.unlock()
    }
}

/// Session cache of Files API URIs. Entries expire after 40h
/// (server-side lifetime is ~48h; re-uploading early beats
/// handing the API a dead URI mid-conversation).
private final class UploadCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [UUID: (uri: String, expires: Date)] = [:]

    func uri(for id: UUID) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[id] else { return nil }
        guard entry.expires > Date() else {
            entries[id] = nil
            return nil
        }
        return entry.uri
    }

    func store(_ uri: String, for id: UUID) {
        lock.lock()
        entries[id] = (uri, Date().addingTimeInterval(40 * 3600))
        lock.unlock()
    }

    func removeAll() {
        // Attachment ids are not grouped by conversation here;
        // clearing the whole session cache on any chat delete
        // is cheap (worst case one re-upload) and always safe.
        lock.lock()
        entries = [:]
        lock.unlock()
    }
}
