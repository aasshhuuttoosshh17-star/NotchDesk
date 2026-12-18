import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// File shelf tab: drop screenshots, screen recordings and files;
/// drag them back out into any app later.
struct ShelfView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var shelf: FileShelfService
    @State private var dropTargeted = false
    @State private var confirmClear = false
    /// Item awaiting delete confirmation — removing is never
    /// one click; the alert names the file first.
    @State private var deleting: FileShelfService.Item?

    init(appState: AppState) {
        self.appState = appState
        self.shelf = appState.shelf
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let loadError = shelf.loadError {
                Text(loadError)
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
            }
            if shelf.items.isEmpty {
                emptyState
            } else {
                PanelScroll {
                    LazyVStack(spacing: 8) {
                        ForEach(shelf.items) { item in
                            row(item)
                        }
                    }
                }
                HStack {
                    Text("\(shelf.items.count) item\(shelf.items.count == 1 ? "" : "s") · \(shelf.totalSizeText)")
                        .font(.system(size: 11))
                        .foregroundStyle(DesignTokens.tertiaryText)
                    Spacer()
                    // Same confirmation as Settings → Shelf;
                    // clearing deletes NotchDesk's copies.
                    Button("Clear shelf") {
                        appState.modalPinned = true
                        confirmClear = true
                    }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(DesignTokens.secondaryText)
                }
            }
            if let message = shelf.lastMessage {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(dropTargeted
                              ? DesignTokens.spotifyGreen
                              : Color.clear,
                              style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                .padding(6))
        .onDrop(of: [.fileURL, .image], isTargeted: $dropTargeted) { providers in
            handleDrop(providers)
        }
        // Thumbnails decode lazily when the Shelf first shows,
        // not for every item at launch.
        .onAppear { shelf.loadThumbnailsIfNeeded() }
        .onDisappear {
            if confirmClear || deleting != nil {
                appState.modalPinned = false
            }
        }
        .onChange(of: confirmClear) { _, presented in
            if !presented { appState.modalPinned = false }
        }
        // Modal-pinned so clicks in the alert can't collapse
        // the panel underneath it.
        .alert("Clear the Shelf?", isPresented: $confirmClear) {
            // Cancel is the safe default: Return and Esc both
            // cancel; clearing takes a deliberate click.
            // Failures surface in shelf.lastMessage below.
            Button("Cancel", role: .cancel) {
                appState.modalPinned = false
            }
            .keyboardShortcut(.defaultAction)
            Button("Clear shelf", role: .destructive) {
                shelf.clearAll()
                appState.modalPinned = false
            }
        } message: {
            Text("NotchDesk's copies will be deleted. Your original files are not touched.")
        }
        .alert(deleteTitle, isPresented: Binding(
            get: { deleting != nil },
            set: { if !$0 { deleting = nil; appState.modalPinned = false } })) {
            // Cancel is the safe default: Return and Esc both
            // cancel; deleting takes a deliberate click.
            Button("Cancel", role: .cancel) {
                deleting = nil
                appState.modalPinned = false
            }
            .keyboardShortcut(.defaultAction)
            Button("Delete", role: .destructive) {
                if let item = deleting { shelf.remove(item) }
                deleting = nil
                appState.modalPinned = false
            }
        } message: {
            Text("NotchDesk's copy will be deleted. Your original file is not touched.")
        }
    }

    /// "Delete <filename> from Shelf?" — filename middle-
    /// truncated so a long name can't blow up the alert.
    private var deleteTitle: String {
        guard let item = deleting else { return "Delete from Shelf?" }
        let name = item.displayName
        let shown = name.count > 60
            ? String(name.prefix(28)) + "\u{2026}" + String(name.suffix(28))
            : name
        return "Delete \u{201C}\(shown)\u{201D} from Shelf?"
    }

    /// Delete confirmation, modal-pinned like Clear shelf so
    /// clicks in the alert can't collapse the panel.
    private func presentDelete(_ item: FileShelfService.Item) {
        appState.modalPinned = true
        deleting = item
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray.and.arrow.down")
                .font(.system(size: 30))
                .foregroundStyle(DesignTokens.tertiaryText)
            Text("Drop files here")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
            Text("Screenshots, screen recordings, any file.\nDrag them back out whenever you need them.\nCopies are stored unencrypted on this Mac.")
                .font(.system(size: 12))
                .multilineTextAlignment(.center)
                .foregroundStyle(DesignTokens.secondaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 20)
    }

    private func row(_ item: FileShelfService.Item) -> some View {
        HStack(spacing: 12) {
            thumbnail(item)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(ByteCountFormatter.string(fromByteCount: max(0, item.sizeBytes), countStyle: .file)) · \(item.addedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.system(size: 11))
                    .foregroundStyle(DesignTokens.tertiaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button {
                presentDelete(item)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 13))
                    .foregroundStyle(DesignTokens.secondaryText)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove from shelf")
        }
        .padding(10)
        .card()
        .contentShape(Rectangle())
        .onDrag {
            // Pin the panel open for the whole drag session;
            // NotchPanel unpins when the mouse is released.
            appState.pinForDrag()
            return NSItemProvider(contentsOf: shelf.url(for: item))
                ?? NSItemProvider()
        }
        .onTapGesture(count: 2) { shelf.open(item) }
        .contextMenu {
            Button("Open") { shelf.open(item) }
            Button("Show in Finder") { shelf.reveal(item) }
            Divider()
            Button("Remove from Shelf", role: .destructive) {
                presentDelete(item)
            }
        }
        .help("Drag out to use · double-click to open")
    }

    @ViewBuilder
    private func thumbnail(_ item: FileShelfService.Item) -> some View {
        // Reading thumbnailVersion ties this row to cache
        // updates (the cache itself is not observable).
        let _ = shelf.thumbnailVersion
        if let image = shelf.thumbnail(for: item) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else {
            // Cached by extension in the service; no NSWorkspace
            // hit per row render.
            Image(nsImage: shelf.fileIcon(for: item))
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 44, height: 44)
        }
    }

    /// Load every provider first, then one combined add, so the
    /// summary message reflects the whole drop. Provider load
    /// failures (including image data that can't be read) are
    /// counted via `preFailed`, never silently dropped.
    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        let imageProviders = providers.filter {
            !$0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                && $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        }
        guard !fileProviders.isEmpty || !imageProviders.isEmpty else {
            return false
        }
        let shelf = self.shelf
        let group = DispatchGroup()
        // Completions land on arbitrary queues; collection is
        // main-queue-only, boxed so Swift 6 concurrency is happy.
        final class Collector: @unchecked Sendable {
            var urls: [URL] = []
            var images: [Data] = []
            var failures = 0
        }
        let collected = Collector()
        for provider in fileProviders {
            group.enter()
            provider.loadItem(
                forTypeIdentifier: UTType.fileURL.identifier,
                options: nil) { data, error in
                var url: URL?
                if error == nil {
                    if let data = data as? Data {
                        url = URL(dataRepresentation: data,
                                  relativeTo: nil)
                    } else if let direct = data as? URL {
                        url = direct
                    }
                }
                DispatchQueue.main.async {
                    if let url, url.isFileURL {
                        collected.urls.append(url)
                    } else {
                        collected.failures += 1
                    }
                    group.leave()
                }
            }
        }
        for provider in imageProviders {
            group.enter()
            provider.loadDataRepresentation(
                forTypeIdentifier: UTType.png.identifier) { data, error in
                DispatchQueue.main.async {
                    if error == nil, let data, !data.isEmpty {
                        collected.images.append(data)
                    } else {
                        collected.failures += 1
                    }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            // Folders and unreadable items count as failures in
            // the service summary, not as silent no-ops.
            shelf.add(fileURLs: collected.urls,
                      imageDatas: collected.images,
                      preFailed: collected.failures)
        }
        return true
    }
}
