import AppKit
import SwiftUI

/// Clipboard: text the user deliberately typed or pasted in and
/// saved for reuse. Nothing is captured automatically — the
/// pasteboard is never read here; pasting into the input box is
/// the user's own deliberate act.
struct ClipsView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var clips: SavedClipsService
    @State private var renaming: SavedClipsService.Clip?
    @State private var renameText = ""
    @State private var copiedID: UUID?
    /// "Save new text" editor: the button and the input row swap
    /// in the same place at the top of the tab.
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var inputFocused: Bool

    init(appState: AppState) {
        self.appState = appState
        self.clips = appState.clips
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if editing {
                editorRow
            } else {
                saveNewTextButton
            }
            if let message = clips.lastMessage {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(DesignTokens.secondaryText)
            }
            if clips.clips.isEmpty {
                emptyState
            } else {
                // Fills the fixed panel height; long lists scroll.
                PanelScroll {
                    LazyVStack(spacing: 8) {
                        ForEach(clips.clips) { clip in
                            row(clip)
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { consumeEditorRequest() }
        .onChange(of: appState.clipboardEditorPending) { _, pending in
            if pending { consumeEditorRequest() }
        }
        .alert("Rename saved text", isPresented: Binding(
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


    // MARK: - Save new text

    private var saveNewTextButton: some View {
        HStack(spacing: 10) {
            Spacer()
            Button {
                startEditing()
            } label: {
                Label("Save new text", systemImage: "plus.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(DesignTokens.spotifyGreen.opacity(0.9)))
                    .foregroundStyle(.black)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            Spacer()
        }
        // Same footprint the editor row starts with, so swapping
        // button <-> input does not shift the list below.
        .frame(height: 34)
    }

    /// Input row in the button's place: type or paste (no length
    /// limit; the box grows to 4 lines, then scrolls inside, and
    /// the list below shrinks/scrolls within the fixed panel
    /// height), cancel, and Save at the rightmost end.
    /// Return inserts a newline (multiline text), ⌘Return saves,
    /// Esc cancels.
    private var editorRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Type or paste text…", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(.white)
                .lineLimit(1...4)
                .focused($inputFocused)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(minHeight: 34, alignment: .topLeading)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(DesignTokens.cardFill))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(inputFocused
                                  ? DesignTokens.spotifyGreen.opacity(0.6)
                                  : DesignTokens.cardBorder, lineWidth: 1))
                .onSubmit { saveDraft() }
            Button {
                cancelEditing()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(DesignTokens.secondaryText)
                    .frame(width: 28, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("Cancel (Esc)")
            Button {
                saveDraft()
            } label: {
                Text("Save")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 16)
                    .frame(height: 34)
                    .background(Capsule().fill(DesignTokens.spotifyGreen.opacity(0.9)))
                    .foregroundStyle(.black)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(trimmedDraft.isEmpty)
            .opacity(trimmedDraft.isEmpty ? 0.45 : 1)
            .keyboardShortcut(.return, modifiers: .command)
            .help("Save (⌘Return)")
        }
    }

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func startEditing() {
        withAnimation(DesignTokens.panelAnimation) { editing = true }
        // Focus after the row is in the hierarchy (and after the
        // panel has taken key status on the hotkey path).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            inputFocused = true
        }
    }

    private func saveDraft() {
        let text = trimmedDraft
        guard !text.isEmpty else { return }
        clips.add(text: text)
        draft = ""
        inputFocused = false
        withAnimation(DesignTokens.panelAnimation) { editing = false }
    }

    private func cancelEditing() {
        draft = ""
        inputFocused = false
        withAnimation(DesignTokens.panelAnimation) { editing = false }
    }

    /// Hotkey / menu asked for the editor: open it focused,
    /// whether the tab was already showing or just appeared.
    private func consumeEditorRequest() {
        guard appState.clipboardEditorPending else { return }
        appState.clipboardEditorPending = false
        startEditing()
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 30))
                .foregroundStyle(DesignTokens.tertiaryText)
            Text("No saved text yet")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
