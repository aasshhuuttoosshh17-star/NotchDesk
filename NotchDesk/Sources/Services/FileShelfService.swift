import AppKit
import Foundation
import UniformTypeIdentifiers

/// File shelf: drop screenshots, screen recordings and files here,
/// drag them out into other apps later. Files are COPIED into
/// ~/Library/Application Support/NotchDesk/Shelf/ so the shelf
/// survives the original being moved or deleted (a screenshot
/// dragged from the Desktop keeps working after Desktop cleanup).
/// Removing an item deletes NotchDesk's copy, never the original.
final class FileShelfService: ObservableObject, @unchecked Sendable {
    struct Item: Identifiable, Equatable, Codable {
        var id: UUID
        var storedName: String
        var displayName: String
        var sizeBytes: Int64
        var addedAt: Date
    }

    @Published private(set) var items: [Item] = []
    @Published private(set) var thumbnails: [UUID: NSImage] = [:]
    @Published private(set) var lastMessage: String?

    private let folder: URL
    private var metadataURL: URL { folder.appendingPathComponent("shelf.json") }
    private let workQueue = DispatchQueue(label: "notchdesk.shelf",
                                          qos: .userInitiated)

    init() {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support")
        folder = support.appendingPathComponent("NotchDesk/Shelf",
                                                isDirectory: true)
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        load()
    }

    func url(for item: Item) -> URL {
        folder.appendingPathComponent(item.storedName)
    }

    var totalSizeText: String {
        let total = items.reduce(Int64(0)) { $0 + $1.sizeBytes }
        return ByteCountFormatter.string(fromByteCount: total,
                                         countStyle: .file)
    }

    // MARK: - Add

    /// Copies dropped files in. Runs off the main thread; publishes
    /// back on main. Returns via `items`.
    func add(fileURLs: [URL]) {
        guard !fileURLs.isEmpty else { return }
        workQueue.async { [weak self] in
            guard let self else { return }
            var added: [Item] = []
            var failed = 0
            for source in fileURLs {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(
                    atPath: source.path, isDirectory: &isDirectory),
                    !isDirectory.boolValue else {
                    failed += 1
                    continue
                }
                let id = UUID()
                let storedName = "\(id.uuidString)-\(source.lastPathComponent)"
                let destination = self.folder
                    .appendingPathComponent(storedName)
                do {
                    try FileManager.default.copyItem(at: source,
                                                     to: destination)
                    let size = (try? FileManager.default.attributesOfItem(
                        atPath: destination.path)[.size] as? Int64) ?? 0
                    added.append(Item(id: id, storedName: storedName,
                                      displayName: source.lastPathComponent,
                                      sizeBytes: size, addedAt: Date()))
                } catch {
                    failed += 1
                }
            }
            DispatchQueue.main.async {
                self.items = added + self.items
                self.lastMessage = failed > 0
                    ? "\(failed) item\(failed == 1 ? "" : "s") couldn't be added."
                    : nil
                self.save()
                for item in added { self.loadThumbnail(for: item) }
            }
        }
    }

    /// Adds image data dropped directly (e.g. dragged from a browser).
    func add(imageData: Data, suggestedName: String) {
        workQueue.async { [weak self] in
            guard let self else { return }
            let id = UUID()
            let name = suggestedName.isEmpty ? "Image.png" : suggestedName
            let storedName = "\(id.uuidString)-\(name)"
            let destination = self.folder.appendingPathComponent(storedName)
            guard (try? imageData.write(to: destination)) != nil else { return }
            let item = Item(id: id, storedName: storedName,
                            displayName: name,
                            sizeBytes: Int64(imageData.count),
                            addedAt: Date())
            DispatchQueue.main.async {
                self.items = [item] + self.items
                self.lastMessage = nil
                self.save()
                self.loadThumbnail(for: item)
            }
        }
    }

    // MARK: - Remove / open

    func remove(_ item: Item) {
        items.removeAll { $0.id == item.id }
        thumbnails[item.id] = nil
        save()
        let url = url(for: item)
        workQueue.async { try? FileManager.default.removeItem(at: url) }
    }

    func clearAll() {
        let urls = items.map { url(for: $0) }
        items = []
        thumbnails = [:]
        save()
        workQueue.async {
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
    }

    func open(_ item: Item) {
        NSWorkspace.shared.open(url(for: item))
    }

    func reveal(_ item: Item) {
        NSWorkspace.shared.activateFileViewerSelecting([url(for: item)])
    }

    // MARK: - Persistence + thumbnails

    private func load() {
        guard let data = try? Data(contentsOf: metadataURL),
              let decoded = try? JSONDecoder().decode([Item].self, from: data)
        else { return }
        // Drop entries whose stored copy vanished.
        items = decoded.filter {
            FileManager.default.fileExists(atPath: url(for: $0).path)
        }
        for item in items { loadThumbnail(for: item) }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: metadataURL, options: .atomic)
        }
    }

    /// Image thumbnails decoded + downscaled off-main; other files
    /// get their system icon in the view.
    private func loadThumbnail(for item: Item) {
        let url = url(for: item)
        guard let type = UTType(filenameExtension: url.pathExtension),
              type.conforms(to: .image) else { return }
        workQueue.async { [weak self] in
            guard let full = NSImage(contentsOf: url) else { return }
            let maxSide: CGFloat = 160
            let scale = min(1, maxSide / max(full.size.width, full.size.height, 1))
            let size = NSSize(width: max(1, full.size.width * scale),
                              height: max(1, full.size.height * scale))
            let thumb = NSImage(size: size)
            thumb.lockFocus()
            full.draw(in: NSRect(origin: .zero, size: size))
            thumb.unlockFocus()
            DispatchQueue.main.async {
                self?.thumbnails[item.id] = thumb
            }
        }
    }
}
