import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// File shelf: drop screenshots, screen recordings and files here,
/// drag them out into other apps later. Files are COPIED into
/// ~/Library/Application Support/NotchDesk/Shelf/ so the shelf
/// survives the original being moved or deleted (a screenshot
/// dragged from the Desktop keeps working after Desktop cleanup).
/// Removing an item deletes NotchDesk's copy, never the original.
///
/// Safety rules:
/// - Stored names are validated as plain file names (no path
///   separators, no "..", never the metadata file) on load, add,
///   remove and clear, so a corrupt or tampered shelf.json can
///   never point a delete outside the Shelf folder.
/// - A corrupt shelf.json is quarantined (renamed
///   shelf.json.corrupt-<date>), never silently emptied and
///   overwritten; if it cannot even be moved aside, metadata
///   writes are refused rather than destroying it.
/// - Files found in the Shelf folder that the metadata does not
///   list are MOVED to an Orphaned-<date> subfolder and reported
///   in `loadError` — never deleted. (Stale ".partial-" copies
///   from an interrupted add are the one exception: they are
///   incomplete by construction and are deleted.)
/// - Clearing the shelf bumps a generation counter; an add or
///   thumbnail that was in flight across the clear is discarded
///   (and its copies deleted) instead of resurrecting items.
final class FileShelfService: ObservableObject, @unchecked Sendable {
    struct Item: Identifiable, Equatable, Codable {
        var id: UUID
        var storedName: String
        var displayName: String
        var sizeBytes: Int64
        var addedAt: Date
    }

    /// Real outcome of an add, delivered on the main queue after
    /// the copies finish — callers must not claim success before
    /// this arrives.
    struct AddResult: Equatable {
        var added = 0
        var failed = 0
        /// Copied, then discarded because the shelf was cleared
        /// while the add was in flight.
        var cancelled = 0
        /// False when files were copied but shelf.json could not
        /// be written (items exist for this session only).
        var metadataSaved = true
    }

    /// Completion handed across the copy queue. Boxed
    /// @unchecked Sendable (same pattern as the drop
    /// Collectors): it is only ever invoked on the main
    /// queue, or synchronously on the caller's (main)
    /// thread for an empty drop, so it never actually
    /// leaves the main region it was created in.
    private final class CompletionBox: @unchecked Sendable {
        let completion: ((AddResult) -> Void)?
        init(_ completion: ((AddResult) -> Void)?) {
            self.completion = completion
        }
        func call(_ result: AddResult) { completion?(result) }
    }

    @Published private(set) var items: [Item] = []
    /// Transient feedback; auto-clears after ~2s.
    @Published private(set) var lastMessage: String?
    /// Persistent load problem (quarantine, orphaned files, …),
    /// still visible when the user first opens the Shelf tab.
    @Published private(set) var loadError: String?
    /// Bumped whenever the thumbnail cache changes, so views
    /// re-render; the images themselves live in the capped cache.
    @Published private(set) var thumbnailVersion = 0

    private let folder: URL
    private var metadataURL: URL { folder.appendingPathComponent("shelf.json") }
    private let workQueue = DispatchQueue(label: "notchdesk.shelf",
                                          qos: .userInitiated)
    /// Capped thumbnail cache: at most 80 images / ~32 MB,
    /// evicted by NSCache under memory pressure too.
    private let thumbnailCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 80
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
    private var thumbnailLoading: Set<UUID> = []
    /// Thumbnails load lazily, only once the Shelf tab has
    /// appeared — not for every item at launch.
    private var thumbnailsActivated = false
    /// File-type icons cached by extension (per-path for .app
    /// bundles, whose icons differ file to file). Main-queue only.
    private var iconCache: [String: NSImage] = [:]
    /// See the generation rule above. Guarded by a lock because
    /// the copy loop checks it off the main queue so a clear can
    /// stop a long add early instead of copying everything first.
    private var generation = 0
    private let generationLock = NSLock()
    /// True when shelf.json was unreadable AND could not be
    /// quarantined: writing metadata would destroy it.
    private var persistenceBlocked = false
    private var messageGeneration = 0

    init() {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support")
        folder = support.appendingPathComponent("NotchDesk/Shelf",
                                                isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true)
        } catch {
            appendLoadError("The Shelf folder couldn't be created (\(error.localizedDescription)).")
        }
        load()
    }

    // MARK: - Names and URLs (path-traversal guard)

    /// A stored name must be one plain file name inside the
    /// Shelf folder: no separators, no "." / "..", never the
    /// metadata file or an in-flight partial copy.
    static func isPlainStoredName(_ name: String) -> Bool {
        !name.isEmpty
            && name != "." && name != ".."
            && name != "shelf.json"
            && !name.hasPrefix(".partial-")
            && !name.contains("/")
            && !name.contains("\0")
            && (name as NSString).lastPathComponent == name
    }

    /// Make an arbitrary suggested/source name safe to store:
    /// last path component only, no separators or colons, never
    /// empty or a dot-name, and short enough (with the UUID
    /// prefix) to stay under the 255-byte file-name limit.
    static func sanitizedFileName(_ raw: String, fallback: String) -> String {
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

    /// The stored copy's URL, or nil when the stored name is
    /// not a plain file name (callers must then touch no file).
    private func validatedURL(for item: Item) -> URL? {
        guard Self.isPlainStoredName(item.storedName) else { return nil }
        return folder.appendingPathComponent(item.storedName)
    }

    /// Safe URL for views (drag-out, icons): the real copy when
    /// the name is valid, otherwise a nonexistent placeholder
    /// inside the Shelf folder — never a path outside it.
    func url(for item: Item) -> URL {
        validatedURL(for: item)
            ?? folder.appendingPathComponent(".missing-\(item.id.uuidString)")
    }

    var totalSizeText: String {
        // Overflow-safe, negative sizes (corrupt metadata) count
        // as zero instead of trapping or going negative.
        var total: Int64 = 0
        for item in items {
            let (sum, overflow) = total.addingReportingOverflow(
                max(0, item.sizeBytes))
            total = overflow ? Int64.max : sum
        }
        return ByteCountFormatter.string(fromByteCount: total,
                                         countStyle: .file)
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

    private func appendLoadError(_ text: String) {
        loadError = loadError.map { "\($0) \(text)" } ?? text
    }

    private func currentGeneration() -> Int {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generation
    }

    private func bumpGeneration() {
        generationLock.lock()
        generation += 1
        generationLock.unlock()
    }

    // MARK: - Add

    /// Copies dropped files in. Completion (main queue) reports
    /// the real added/failed counts after the copies finish.
    func add(fileURLs: [URL],
             completion: ((AddResult) -> Void)? = nil) {
        add(fileURLs: fileURLs, images: [], preFailed: 0,
            completion: completion)
    }

    /// Adds image data dropped directly (e.g. dragged from a
    /// browser). Failures are reported, never silent.
    func add(imageData: Data, suggestedName: String,
             completion: ((AddResult) -> Void)? = nil) {
        add(fileURLs: [], images: [(imageData, suggestedName)],
            preFailed: 0, completion: completion)
    }

    /// Combined drop: files plus raw image data in one batch,
    /// one metadata write, one honest summary. `preFailed`
    /// counts items the caller already knows failed to load
    /// (e.g. a drop provider error) so the summary and the
    /// completion include them.
    func add(fileURLs: [URL], imageDatas: [Data], preFailed: Int = 0,
             completion: ((AddResult) -> Void)? = nil) {
        add(fileURLs: fileURLs,
            images: imageDatas.map { ($0, "Image.png") },
            preFailed: preFailed, completion: completion)
    }

    private func add(fileURLs: [URL], images: [(Data, String)],
                     preFailed: Int,
                     completion: ((AddResult) -> Void)?) {
        let completion = CompletionBox(completion)
        guard !fileURLs.isEmpty || !images.isEmpty || preFailed > 0 else {
            completion.call(AddResult())
            return
        }
        let startGeneration = currentGeneration()
        let folder = self.folder
        workQueue.async { [weak self] in
            guard let self else { return }
            var added: [Item] = []
            var failed = 0
            var spaceFailures = 0
            var folderFailures = 0
            // Free-space sanity: refuse copies that cannot fit
            // instead of filling the disk and failing halfway.
            // Unknown capacity → proceed; copy errors still
            // surface honestly below.
            let available = Self.availableCapacity(at: folder)
            var planned: Int64 = 0
            func reserve(_ bytes: Int64) -> Bool {
                guard let available else { return true }
                let (need, overflow) = planned.addingReportingOverflow(
                    max(0, bytes))
                guard !overflow, need <= available else { return false }
                planned = need
                return true
            }
            func release(_ bytes: Int64) {
                planned = max(0, planned - max(0, bytes))
            }

            for source in fileURLs {
                // Cleared while copying: stop early; whatever
                // was already copied is discarded on completion.
                if self.currentGeneration() != startGeneration { break }
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(
                    atPath: source.path, isDirectory: &isDirectory)
                else {
                    failed += 1
                    continue
                }
                // Folders are refused with their own reason in
                // the summary, not folded into a generic
                // "couldn't be added" the user can't act on.
                guard !isDirectory.boolValue else {
                    failed += 1
                    folderFailures += 1
                    continue
                }
                // Reserve by allocated size, not logical size:
                // a sparse/compressed source can occupy more
                // blocks than its byte count suggests, and the
                // copy pays the allocated cost.
                let sourceSize = Self.allocatedSize(at: source)
                    ?? Self.fileSize(at: source) ?? 0
                guard reserve(sourceSize) else {
                    failed += 1
                    spaceFailures += 1
                    continue
                }
                let id = UUID()
                let displayName = Self.sanitizedFileName(
                    source.lastPathComponent, fallback: "File")
                let storedName = "\(id.uuidString)-\(displayName)"
                guard Self.isPlainStoredName(storedName) else {
                    release(sourceSize)
                    failed += 1
                    continue
                }
                let destination = folder.appendingPathComponent(storedName)
                let partial = folder.appendingPathComponent(
                    ".partial-\(id.uuidString)")
                do {
                    // Copy to a partial name, then move into
                    // place: a failed/interrupted copy never
                    // leaves a truncated file under the real name.
                    try FileManager.default.copyItem(at: source, to: partial)
                    try FileManager.default.moveItem(at: partial,
                                                     to: destination)
                    added.append(Item(
                        id: id, storedName: storedName,
                        displayName: displayName,
                        sizeBytes: Self.fileSize(at: destination)
                            ?? sourceSize,
                        addedAt: Date()))
                } catch {
                    try? FileManager.default.removeItem(at: partial)
                    try? FileManager.default.removeItem(at: destination)
                    release(sourceSize)
                    failed += 1
                }
            }

            for (data, suggestedName) in images {
                if self.currentGeneration() != startGeneration { break }
                guard !data.isEmpty else {
                    failed += 1
                    continue
                }
                guard reserve(Int64(data.count)) else {
                    failed += 1
                    spaceFailures += 1
                    continue
                }
                let id = UUID()
                // The data is PNG (callers convert); force the
                // extension and sanitise the rest of the name so
                // "../../evil" becomes plain "evil.png".
                var base = Self.sanitizedFileName(suggestedName,
                                                  fallback: "Image.png")
                base = (base as NSString).deletingPathExtension
                if base.isEmpty { base = "Image" }
                let displayName = Self.sanitizedFileName(
                    "\(base).png", fallback: "Image.png")
                let storedName = "\(id.uuidString)-\(displayName)"
                guard Self.isPlainStoredName(storedName) else {
                    release(Int64(data.count))
                    failed += 1
                    continue
                }
                let destination = folder.appendingPathComponent(storedName)
                let partial = folder.appendingPathComponent(
                    ".partial-\(id.uuidString)")
                do {
                    try data.write(to: partial)
                    try FileManager.default.moveItem(at: partial,
                                                     to: destination)
                    added.append(Item(
                        id: id, storedName: storedName,
                        displayName: displayName,
                        sizeBytes: Int64(data.count),
                        addedAt: Date()))
                } catch {
                    try? FileManager.default.removeItem(at: partial)
                    try? FileManager.default.removeItem(at: destination)
                    release(Int64(data.count))
                    failed += 1
                }
            }

            let addedItems = added
            let failedCount = failed + preFailed
            let spaceCount = spaceFailures
            let folderCount = folderFailures
            DispatchQueue.main.async {
                var result = AddResult(added: 0, failed: failedCount,
                                       cancelled: 0,
                                       metadataSaved: true)
                guard self.currentGeneration() == startGeneration else {
                    // Cleared mid-add: delete the copies, never
                    // resurrect the items.
                    result.cancelled = addedItems.count
                    let urls = addedItems.compactMap {
                        self.validatedURL(for: $0)
                    }
                    self.workQueue.async {
                        for url in urls {
                            try? FileManager.default.removeItem(at: url)
                        }
                    }
                    if result.cancelled > 0 {
                        self.setMessage(
                            "Shelf was cleared while adding — \(result.cancelled) item\(result.cancelled == 1 ? "" : "s") weren't saved.")
                    } else if failedCount > 0 {
                        self.setMessage(Self.failureMessage(
                            added: 0, failed: failedCount,
                            spaceFailures: spaceCount,
                            folderFailures: folderCount))
                    }
                    completion.call(result)
                    return
                }
                if !addedItems.isEmpty {
                    self.items = addedItems + self.items
                    result.metadataSaved = self.save(reporting: false)
                }
                result.added = addedItems.count
                if !result.metadataSaved {
                    self.setMessage(
                        "Added \(result.added) item\(result.added == 1 ? "" : "s"), but the shelf list couldn't be saved — they may not survive a restart.")
                } else if failedCount > 0 {
                    self.setMessage(Self.failureMessage(
                        added: result.added, failed: failedCount,
                        spaceFailures: spaceCount,
                        folderFailures: folderCount))
                } else {
                    self.setMessage(nil)
                }
                completion.call(result)
                if self.thumbnailsActivated {
                    for item in addedItems { self.loadThumbnail(for: item) }
                }
            }
        }
    }

    private static func failureMessage(added: Int, failed: Int,
                                       spaceFailures: Int,
                                       folderFailures: Int = 0) -> String {
        var text = added > 0
            ? "Added \(added) · \(failed) couldn't be added."
            : "\(failed) item\(failed == 1 ? "" : "s") couldn't be added."
        if folderFailures > 0 {
            text += " Folders can't be added to the Shelf — add the files inside instead."
        }
        if spaceFailures > 0 {
            text += " Not enough free space."
        }
        return text
    }

    private static func fileSize(at url: URL) -> Int64? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value
    }

    /// On-disk allocated size (blocks actually occupied),
    /// falling back to logical size. Used only for the
    /// free-space reservation; the row still shows logical
    /// size, which is what the user recognises.
    private static func allocatedSize(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [
            .totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
        if let total = values?.totalFileAllocatedSize {
            return Int64(total)
        }
        if let allocated = values?.fileAllocatedSize {
            return Int64(allocated)
        }
        return nil
    }

    private static func availableCapacity(at folder: URL) -> Int64? {
        // Non-purgeable capacity: volumeAvailableCapacity
        // excludes space that is only free if macOS purges
        // caches/snapshots, unlike
        // volumeAvailableCapacityForImportantUsage, which
        // counts purgeable space the copy may not actually
        // get. Refusing a copy that would only fit by purging
        // is the honest side to err on.
        if let values = try? folder.resourceValues(
            forKeys: [.volumeAvailableCapacityKey]),
           let capacity = values.volumeAvailableCapacity {
            return Int64(capacity)
        }
        let attrs = try? FileManager.default.attributesOfFileSystem(
            forPath: folder.path)
        return (attrs?[.systemFreeSize] as? NSNumber)?.int64Value
    }

    // MARK: - Remove / open

    func remove(_ item: Item) {
        let wasPresent = items.contains { $0.id == item.id }
        items.removeAll { $0.id == item.id }
        thumbnailCache.removeObject(forKey: item.id.uuidString as NSString)
        thumbnailLoading.remove(item.id)
        thumbnailVersion += 1
        let saved = save()
        guard let url = validatedURL(for: item) else {
            if wasPresent, saved {
                setMessage("Removed — its stored name was invalid, so no file was deleted.")
            }
            return
        }
        workQueue.async { [weak self] in
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                // The copy is now unlisted; the next launch's
                // orphan sweep moves it aside. Say so.
                if FileManager.default.fileExists(atPath: url.path) {
                    DispatchQueue.main.async {
                        self?.setMessage("Removed from the Shelf, but its copy couldn't be deleted — it will be moved to an Orphaned folder next launch.")
                    }
                }
            }
        }
    }

    /// Clear the Shelf, synchronously and verified. The copy
    /// queue is drained first (after bumping the generation,
    /// so an in-flight add stops at its next file and its
    /// completion discards rather than resurrects), then the
    /// copies are deleted on this thread and the result
    /// checked — the old version deleted on the work queue
    /// and reported failures whenever they happened to land,
    /// so "cleared" was claimed before anything was gone.
    /// Returns plain-language failures; empty means verified.
    ///
    /// `includeQuarantined` is the delete-all-data path: it
    /// also deletes the Orphaned-* folders, quarantined
    /// shelf.json.corrupt-* copies and stale .partial-*
    /// files, i.e. every entry in the Shelf folder. A plain
    /// Clear shelf leaves those alone — orphaned files were
    /// promised "nothing was deleted" when they were moved
    /// aside, and only delete-everything may break that.
    @discardableResult
    func clearAll(includeQuarantined: Bool = false) -> [String] {
        bumpGeneration()
        // Drain: queued copies/removals/thumbnails finish (or
        // bail on the generation bump) before anything is
        // deleted, so nothing lands afterwards and resurrects
        // a cleared item. Completions hop to main async, and
        // clearAll runs on main, so this cannot deadlock.
        workQueue.sync {}
        let urls = items.compactMap { validatedURL(for: $0) }
        let hadInvalid = urls.count != items.count
        items = []
        thumbnailCache.removeAllObjects()
        thumbnailLoading = []
        thumbnailVersion += 1
        var failures: [String] = []
        var targets = urls
        if includeQuarantined {
            let entries = (try? FileManager.default
                .contentsOfDirectory(at: folder,
                                     includingPropertiesForKeys: nil))
                ?? []
            // Every entry: listed copies, Orphaned-* folders,
            // shelf.json + its quarantined copies, .partial-*
            // leftovers, .DS_Store. Metadata is rewritten
            // empty below.
            targets = entries
        }
        for url in targets {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                if FileManager.default.fileExists(atPath: url.path) {
                    failures.append("Shelf file \(url.lastPathComponent) couldn't be deleted (\(error.localizedDescription)).")
                }
            }
        }
        if includeQuarantined {
            // Verified empty, not assumed.
            let remaining = (try? FileManager.default
                .contentsOfDirectory(at: folder,
                                     includingPropertiesForKeys: nil))
                ?? []
            if !remaining.isEmpty, failures.isEmpty {
                failures.append("Some Shelf files are still on disk after deletion.")
            }
            if failures.isEmpty {
                // The unreadable shelf.json the persistence
                // block was protecting is gone at the user's
                // explicit request; saving may resume and the
                // stale load warning goes with it.
                persistenceBlocked = false
                loadError = nil
            }
        }
        // Recreate + write the empty list. On the plain path
        // a metadata failure is reported here instead of
        // leaving cleared items to resurrect on restart.
        let saved = save(reporting: false)
        if !saved {
            failures.append(persistenceBlocked
                ? "The shelf list couldn't be saved — the unreadable shelf.json was left untouched, so cleared items may reappear after a restart."
                : "The empty shelf list couldn't be saved — cleared items may reappear after a restart.")
        }
        if let first = failures.first {
            setMessage(first)
        } else if hadInvalid, !includeQuarantined {
            setMessage("Shelf cleared — entries with invalid stored names were dropped without touching any file.")
        }
        return failures
    }

    /// After the AppState delete-all sweep removes the whole
    /// NotchDesk folder, recreate the Shelf folder and its
    /// empty list so the next drop does not fail into a
    /// missing directory.
    @discardableResult
    func restoreEmptyStorage() -> [String] {
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true)
        } catch {
            return ["The Shelf folder couldn't be recreated (\(error.localizedDescription)); adding files may fail until NotchDesk is restarted."]
        }
        return save(reporting: false)
            ? []
            : ["The empty shelf list couldn't be written after deletion."]
    }

    func open(_ item: Item) {
        guard let url = validatedURL(for: item) else {
            setMessage("That shelf entry has an invalid stored name, so it can't be opened.")
            return
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            setMessage("That shelf file is missing.")
            return
        }
        NSWorkspace.shared.open(url)
    }

    func reveal(_ item: Item) {
        guard let url = validatedURL(for: item) else {
            setMessage("That shelf entry has an invalid stored name, so it can't be shown.")
            return
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            setMessage("That shelf file is missing.")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Thumbnails + icons

    func thumbnail(for item: Item) -> NSImage? {
        thumbnailCache.object(forKey: item.id.uuidString as NSString)
    }

    /// Called when the Shelf tab appears: thumbnails are decoded
    /// then, not for every item at launch.
    func loadThumbnailsIfNeeded() {
        thumbnailsActivated = true
        for item in items { loadThumbnail(for: item) }
    }

    /// System file icon, cached by extension so scrolling the
    /// shelf doesn't hit NSWorkspace for every row render.
    func fileIcon(for item: Item) -> NSImage {
        let url = url(for: item)
        let ext = url.pathExtension.lowercased()
        // .app bundles (and extensionless files) have per-file
        // icons; everything else shares one icon per extension.
        let key = (ext.isEmpty || ext == "app") ? url.path : ext
        if let cached = iconCache[key] { return cached }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        if iconCache.count >= 100 { iconCache.removeAll() }
        iconCache[key] = icon
        return icon
    }

    /// Image thumbnails via CGImageSource (decodes a downscaled
    /// thumbnail directly instead of the full image), off-main,
    /// into the capped cache. Discarded if the item was removed
    /// or the shelf cleared while decoding.
    private func loadThumbnail(for item: Item) {
        guard thumbnail(for: item) == nil,
              !thumbnailLoading.contains(item.id),
              let url = validatedURL(for: item),
              let type = UTType(filenameExtension: url.pathExtension),
              type.conforms(to: .image) else { return }
        thumbnailLoading.insert(item.id)
        let startGeneration = currentGeneration()
        workQueue.async { [weak self] in
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 160,
            ]
            var thumb: NSImage?
            var cost = 0
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let cgImage = CGImageSourceCreateThumbnailAtIndex(
                   source, 0, options as CFDictionary) {
                thumb = NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width,
                                 height: cgImage.height))
                cost = cgImage.width * cgImage.height * 4
            }
            let image = thumb
            let imageCost = cost
            DispatchQueue.main.async {
                guard let self else { return }
                self.thumbnailLoading.remove(item.id)
                guard let image,
                      self.currentGeneration() == startGeneration,
                      self.items.contains(where: { $0.id == item.id })
                else { return }
                self.thumbnailCache.setObject(
                    image, forKey: item.id.uuidString as NSString,
                    cost: imageCost)
                self.thumbnailVersion += 1
            }
        }
    }

    // MARK: - Persistence

    private func load() {
        guard FileManager.default.fileExists(atPath: metadataURL.path) else {
            items = []
            sweepOrphans()
            return
        }
        do {
            let data = try Data(contentsOf: metadataURL)
            let decoded = try JSONDecoder().decode([Item].self, from: data)
            var seenIDs = Set<UUID>()
            var seenNames = Set<String>()
            var cleaned: [Item] = []
            var invalid = 0
            for var item in decoded {
                // Path-traversal guard + dedupe by ID and by
                // stored name (two entries sharing one copy
                // would delete each other's file on remove).
                guard Self.isPlainStoredName(item.storedName) else {
                    invalid += 1
                    continue
                }
                guard seenIDs.insert(item.id).inserted,
                      seenNames.insert(item.storedName).inserted
                else { continue }
                let url = folder.appendingPathComponent(item.storedName)
                // Drop entries whose stored copy vanished; refresh
                // the size from disk (metadata sizes can be stale
                // or corrupt, e.g. negative).
                guard let size = Self.fileSize(at: url) else { continue }
                item.sizeBytes = max(0, size)
                item.displayName = Self.sanitizedFileName(
                    item.displayName, fallback: "File")
                cleaned.append(item)
            }
            items = cleaned
            if invalid > 0 {
                appendLoadError("\(invalid) shelf entr\(invalid == 1 ? "y" : "ies") had invalid stored names and \(invalid == 1 ? "was" : "were") dropped; no files were touched for them.")
            }
            if cleaned.count != decoded.count, !save(reporting: false) {
                appendLoadError("The cleaned shelf list couldn't be written back.")
            }
            sweepOrphans()
        } catch {
            // Never silently start empty and overwrite the bad
            // metadata on the next save: quarantine it first.
            // The shelf copies themselves are left exactly where
            // they are this launch (no orphan sweep), so nothing
            // moves while the user reads the message; a later
            // launch sweeps any still-unlisted copies into an
            // Orphaned folder.
            items = []
            if let quarantined = quarantine(metadataURL) {
                appendLoadError("The shelf list couldn't be read, so it was moved aside as \(quarantined) and a fresh list started. Your shelf files were left untouched in the Shelf folder.")
            } else {
                persistenceBlocked = true
                appendLoadError("The shelf list couldn't be read and couldn't be moved aside, so saving the list is paused to avoid overwriting it. Your shelf files were left untouched.")
            }
        }
    }

    /// Move regular files in the Shelf folder that the metadata
    /// does not list into Orphaned-<date>/ and report it. Never
    /// deletes user files; the only deletions are stale
    /// ".partial-" copies from interrupted adds. Directories
    /// (including previous Orphaned folders) are left alone.
    private func sweepOrphans() {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey])
        else { return }
        let listed = Set(items.map(\.storedName))
        var orphans: [URL] = []
        for entry in entries {
            let name = entry.lastPathComponent
            if name == "shelf.json"
                || name.hasPrefix("shelf.json.corrupt-")
                || name == ".DS_Store"
                || listed.contains(name) {
                continue
            }
            let isDirectory = (try? entry.resourceValues(
                forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDirectory { continue }
            if name.hasPrefix(".partial-") {
                try? FileManager.default.removeItem(at: entry)
                continue
            }
            orphans.append(entry)
        }
        guard !orphans.isEmpty else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let orphanFolderName = "Orphaned-\(formatter.string(from: Date()))"
        let orphanFolder = folder.appendingPathComponent(
            orphanFolderName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: orphanFolder, withIntermediateDirectories: true)
        } catch {
            appendLoadError("\(orphans.count) unlisted file\(orphans.count == 1 ? "" : "s") in the Shelf folder couldn't be moved aside (\(error.localizedDescription)); they were left where they are.")
            return
        }
        var moved = 0
        var failed = 0
        for orphan in orphans {
            var destination = orphanFolder.appendingPathComponent(
                orphan.lastPathComponent)
            if FileManager.default.fileExists(atPath: destination.path) {
                destination = orphanFolder.appendingPathComponent(
                    "\(UUID().uuidString.prefix(8))-\(orphan.lastPathComponent)")
            }
            do {
                try FileManager.default.moveItem(at: orphan, to: destination)
                moved += 1
            } catch {
                failed += 1
            }
        }
        if moved > 0 {
            appendLoadError("\(moved) file\(moved == 1 ? "" : "s") in the Shelf folder \(moved == 1 ? "wasn't" : "weren't") in the shelf list, so \(moved == 1 ? "it was" : "they were") moved to \(orphanFolderName) — nothing was deleted.")
        }
        if failed > 0 {
            appendLoadError("\(failed) unlisted file\(failed == 1 ? "" : "s") couldn't be moved aside and \(failed == 1 ? "was" : "were") left in the Shelf folder.")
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

    /// Write shelf.json; failures surface in `lastMessage`
    /// (unless the caller is folding them into its own summary).
    @discardableResult
    private func save(reporting: Bool = true) -> Bool {
        if persistenceBlocked {
            if reporting {
                setMessage("Couldn't save the shelf list — the unreadable shelf.json was left untouched.")
            }
            return false
        }
        do {
            let data = try JSONEncoder().encode(items)
            try data.write(to: metadataURL, options: .atomic)
            return true
        } catch {
            if reporting {
                setMessage("Couldn't save the shelf list (\(error.localizedDescription)).")
            }
            return false
        }
    }
}
