import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// File shelf tab: drop screenshots, screen recordings and files;
/// drag them back out into any app later.
struct ShelfView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var shelf: FileShelfService
    @State private var dropTargeted = false

    init(appState: AppState) {
        self.appState = appState
        self.shelf = appState.shelf
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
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
                    Button("Clear shelf") { shelf.clearAll() }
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
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray.and.arrow.down")
                .font(.system(size: 30))
                .foregroundStyle(DesignTokens.tertiaryText)
            Text("Drop files here")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
            Text("Screenshots, screen recordings, any file.\nDrag them back out whenever you need them.")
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
                Text("\(ByteCountFormatter.string(fromByteCount: item.sizeBytes, countStyle: .file)) · \(item.addedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.system(size: 11))
                    .foregroundStyle(DesignTokens.tertiaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button {
                shelf.remove(item)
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
                shelf.remove(item)
            }
        }
        .help("Drag out to use · double-click to open")
    }

    @ViewBuilder
    private func thumbnail(_ item: FileShelfService.Item) -> some View {
        if let image = shelf.thumbnails[item.id] {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else {
            Image(nsImage: NSWorkspace.shared.icon(
                forFile: shelf.url(for: item).path))
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 44, height: 44)
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(
                UTType.fileURL.identifier) {
                handled = true
                provider.loadItem(
                    forTypeIdentifier: UTType.fileURL.identifier,
                    options: nil) { data, _ in
                    var url: URL?
                    if let data = data as? Data {
                        url = URL(dataRepresentation: data,
                                  relativeTo: nil)
                    } else if let direct = data as? URL {
                        url = direct
                    }
                    if let url {
                        DispatchQueue.main.async {
                            shelf.add(fileURLs: [url])
                        }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(
                UTType.image.identifier) {
                handled = true
                provider.loadDataRepresentation(
                    forTypeIdentifier: UTType.png.identifier) { data, _ in
                    if let data {
                        DispatchQueue.main.async {
                            shelf.add(imageData: data,
                                      suggestedName: "Image.png")
                        }
                    }
                }
            }
        }
        return handled
    }
}
