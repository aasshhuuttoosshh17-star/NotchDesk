import AppKit
import SwiftUI

enum ClipTab: String, CaseIterable {
    case save = "Save current clipboard"
    case type = "Type or paste a new clip"
}

/// Saved clips: only what the user deliberately saved. Nothing is
/// captured automatically.
struct ClipsView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var clips: SavedClipsService
    @State private var tab: ClipTab = .save
    @State private var newText = ""
    @State private var renaming: SavedClipsService.Clip?
    @State private var renameText = ""
    @State private var copiedID: UUID?

    init(appState: AppState) {
        self.appState = appState
        self.clips = appState.clips
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 0) {
                ForEach(ClipTab.allCases, id: \.self) { item in
                    Button {
                        tab = item
                    } label: {
                        Text(item.rawValue)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(tab == item
                                                       ? Color.white.opacity(0.18)
                                                       : Color.clear))
                            .foregroundStyle(tab == item ? .white : DesignTokens.secondaryText)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(Capsule().fill(Color.white.opacity(0.07)))
            if tab == .save {
                HStack(spacing: 10) {
                    Button {
                        clips.saveCurrentClipboard()
                    } label: {
                        Label("Save current clipboard", systemImage: "plus.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(DesignTokens.spotifyGreen.opacity(0.9)))
                            .foregroundStyle(.black)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    Text(appState.settings.saveClipShortcut.description)
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(DesignTokens.tertiaryText)
                    Spacer()
                    Text(clips.storageDescription)
                        .font(.system(size: 11))
                        .foregroundStyle(DesignTokens.tertiaryText)
                }
            } else {
                HStack(spacing: 8) {
                    TextField("Type or paste a new clip…", text: $newText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addTyped)
                    Button("Add", action: addTyped)
                        .disabled(newText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            if let message = clips.lastMessage {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(DesignTokens.secondaryText)
            }
            if clips.clips.isEmpty {
                emptyState
            } else {
                // Height fits the clips, capped: beyond the cap the
                // list scrolls and the panel never grows taller.
                FittingScroll(maxHeight: 252) {
                    LazyVStack(spacing: 8) {
                        ForEach(clips.clips) { clip in
                            row(clip)
                        }
                    }
                }
            }
            Text("Nothing is saved automatically. A clip is saved only when you press Save or \(appState.settings.saveClipShortcut.description). Click a clip to \(appState.settings.clipClickAction == "paste" ? "paste it" : "copy it").")
                .font(.system(size: 11))
                .foregroundStyle(DesignTokens.tertiaryText)
        }
        .padding(16)
        .alert("Rename clip", isPresented: Binding(
            get: { renaming != nil },
            set: { if !$0 { renaming = nil } })) {
            TextField("Title", text: $renameText)
            Button("Save") {
                if let clip = renaming { clips.rename(clip, title: renameText) }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }

    private func addTyped() {
        let text = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        clips.add(text: text)
        newText = ""
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 30))
                .foregroundStyle(DesignTokens.tertiaryText)
            Text("No saved clips yet")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
            Text("Copy something, then press “Save current clipboard”.\nNothing is saved automatically.")
                .font(.system(size: 12))
                .multilineTextAlignment(.center)
                .foregroundStyle(DesignTokens.secondaryText)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
    }

    private func row(_ clip: SavedClipsService.Clip) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: clip.pinned ? "pin.fill" : (clip.isLink ? "link" : "text.alignleft"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(clip.pinned ? .orange : DesignTokens.tertiaryText)
                .frame(width: 18)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(clip.displayTitle)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Text(detail(clip))
                    .font(.system(size: 11))
                    .foregroundStyle(DesignTokens.tertiaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if copiedID == clip.id {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(DesignTokens.spotifyGreen)
            }
            rowButton(clip.pinned ? "pin.slash" : "pin", help: clip.pinned ? "Unpin" : "Pin") {
                clips.togglePin(clip)
            }
            rowButton("pencil", help: "Rename") {
                renameText = clip.title
                renaming = clip
            }
            rowButton("trash", help: "Delete") { clips.delete(clip) }
        }
        .padding(11)
        .card()
        .contentShape(Rectangle())
        .onTapGesture { use(clip) }
        .contextMenu {
            Button("Copy") { clips.copy(clip); flash(clip) }
            Button("Paste into previous app") {
                clips.paste(clip, previousApp: appState.previousApp)
                appState.collapsePanel()
            }
            Button(clip.pinned ? "Unpin" : "Pin") { clips.togglePin(clip) }
            Button("Rename") { renameText = clip.title; renaming = clip }
            Divider()
            Button("Delete", role: .destructive) { clips.delete(clip) }
        }
    }

    private func detail(_ clip: SavedClipsService.Clip) -> String {
        var parts: [String] = []
        if !clip.sourceApp.isEmpty { parts.append(clip.sourceApp) }
        parts.append(clip.createdAt.formatted(date: .abbreviated, time: .shortened))
        return parts.joined(separator: " · ")
    }

    private func use(_ clip: SavedClipsService.Clip) {
        if appState.settings.clipClickAction == "paste" {
            clips.paste(clip, previousApp: appState.previousApp)
            appState.collapsePanel()
        } else {
            clips.copy(clip)
            flash(clip)
            if appState.settings.collapseAfterCopy {
                appState.collapsePanel()
            }
        }
    }

    private func flash(_ clip: SavedClipsService.Clip) {
        copiedID = clip.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if copiedID == clip.id { copiedID = nil }
        }
    }

    private func rowButton(_ icon: String, help: String,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DesignTokens.secondaryText)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
