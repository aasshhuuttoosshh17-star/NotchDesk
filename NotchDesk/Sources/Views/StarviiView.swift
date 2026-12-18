import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Starvii tab: AI chat (Gemini, user's own key) inside the
/// fixed expanded panel. Layout math for the 256pt content
/// height (DesignTokens.expandedContentHeight):
///   top padding 6 + header 28 + spacing 6 + divider 1
///   + spacing 6 + messages (flex) + spacing 6
///   + composer 38 (1 line; grows to ~3 lines, taking the
///     extra from messages) + bottom padding 8
/// = 99 fixed + ~157 messages. The attachment strip (44 +
/// spacing 6), status line (~16 + 6) and error banner
/// (~30 + 6) each shrink the message area, never the panel —
/// tab switches and chat growth never resize the window.
///
/// Only `starvii` and `settings` are observed: observing
/// AppState itself would re-render this view (and fight the
/// scroll position) on every panel-wide state change. The
/// unobserved `appState` reference is only for one-way
/// actions (jump to Settings, modal-pinning), the same
/// reason BatteryView observes just its service.
struct StarviiView: View {
    let appState: AppState
    @ObservedObject var starvii: StarviiService
    @ObservedObject var settings: SettingsStore

    @State private var dropTargeted = false
    @State private var showHistory = false
    /// Chat awaiting delete confirmation — deleting is never
    /// one click; the alert names the chat first.
    @State private var deleting: StarviiConversation?
    @State private var confirmClearAll = false
    @State private var showPrivacyWarning = false
    /// What the privacy warning is gating, so "I understand"
    /// runs exactly the action the user asked for.
    @State private var pendingPrivacyAction: PrivacyAction?
    /// loadError has no clear method in the service contract,
    /// so dismissal is local: remember the exact string the
    /// user dismissed; a different error still shows.
    @State private var dismissedLoadError: String?
    @State private var copiedID: UUID?
    /// True while the message list is at (or near) the bottom.
    /// Auto-scroll only follows new/streaming text then, so
    /// reading back through a long reply is never fought.
    @State private var isNearBottom = true
    /// Paste de-duplication: ⌘V can reach both the key handler
    /// and onPasteCommand; the same image inside a second is
    /// one paste, not two attachments. Boxed because the
    /// paste-command completion runs off the view (provider
    /// callbacks), where capturing the view itself would not
    /// be Sendable.
    @State private var pasteGate = PasteGate()
    @FocusState private var composerFocused: Bool

    private enum PrivacyAction { case send, retry }

    private static let bottomAnchorID = "starvii-bottom"

    init(appState: AppState) {
        self.appState = appState
        self.starvii = appState.starvii
        self.settings = appState.settings
    }

    private var messages: [StarviiMessage] {
        starvii.current?.messages ?? []
    }

    var body: some View {
        VStack(spacing: 6) {
            header
                .frame(height: 28)
            Divider().overlay(DesignTokens.cardBorder)
            banners
            // History stays readable/copyable without a key;
            // only the composer is disabled. The setup card
            // replaces the list only when there is no history
            // to read.
            if !starvii.hasKey && messages.isEmpty {
                setupCard
            } else if messages.isEmpty && !starvii.isStreamingCurrent {
                emptyState
            } else {
                messageList
            }
            if !starvii.hasKey && !messages.isEmpty {
                noKeyStrip
            }
            // Status belongs to the streaming chat only; it
            // must never leak into another chat's view.
            if starvii.isStreamingCurrent,
               let status = starvii.statusText, !status.isEmpty {
                statusLine(status)
            }
            if starvii.pendingBelongsToCurrent {
                attachmentStrip
            }
            composer
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if showHistory {
                historyOverlay
            }
        }
        .overlay {
            if dropTargeted {
                dropHighlight
            }
        }
        .animation(.easeInOut(duration: 0.15), value: dropTargeted)
        .onDrop(of: [.fileURL, .image], isTargeted: $dropTargeted) { providers in
            handleDrop(providers)
        }
        // Pasted images (screenshots, copied pictures) attach
        // instead of doing nothing in the text field. The ⌘V
        // key handler in the composer is the belt to this
        // braces: a focused TextField can swallow the paste
        // command before it reaches this view.
        .onPasteCommand(of: [.image]) { providers in
            let starvii = self.starvii
            guard starvii.hasKey else {
                starvii.noteAttachError(
                    "Add your Gemini API key in Settings before attaching files.")
                return
            }
            let pasteGate = self.pasteGate
            for provider in providers {
                Self.loadImageData(from: provider) { data in
                    if let data, pasteGate.shouldAttach(bytes: data.count) {
                        starvii.addImageData(data,
                                             suggestedName: "Pasted image.png")
                    } else if data == nil {
                        starvii.noteAttachError(
                            "That pasted image couldn't be read and wasn't attached.")
                    }
                }
            }
        }
        .onAppear {
            starvii.loadIfNeeded()
            // Returning from Settings after adding a key must
            // light the composer up without a relaunch; this
            // view is recreated on every tab switch.
            starvii.refreshKeyState()
            if starvii.hasKey {
                // Focus after the row is in the hierarchy (and
                // after the panel has taken key status).
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    composerFocused = true
                }
            }
        }
        .onDisappear {
            // Never leave the panel modal-pinned by an alert
            // whose view went away.
            if deleting != nil || confirmClearAll || showPrivacyWarning {
                appState.modalPinned = false
            }
        }
        .alert("Before your first chat", isPresented: $showPrivacyWarning) {
            Button("Cancel", role: .cancel) {
                pendingPrivacyAction = nil
                appState.modalPinned = false
            }
            .keyboardShortcut(.defaultAction)
            Button("I understand, send") {
                appState.modalPinned = false
                let action = pendingPrivacyAction
                pendingPrivacyAction = nil
                // Record acknowledgement only once a send
                // actually starts; a send that fails local
                // validation must warn again next time.
                let started: Bool
                switch action {
                case .send:
                    started = starvii.send(model: settings.starviiModel)
                case .retry:
                    started = starvii.retryLast(model: settings.starviiModel)
                case nil:
                    started = false
                }
                if started {
                    settings.starviiPrivacyAcknowledged = true
                }
            }
        } message: {
            Text("Your messages and any images, files or videos you attach — including file names and metadata — are sent to Google Gemini using your API key. Each follow-up resends the recent conversation history and its attachments. Large files are uploaded to Google and may remain there for up to ~48 hours. On the free tier, Google may use what you send to improve its products and people may review it, so don't send sensitive or personal material with a free key. Your chats are stored on this Mac.")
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
                if let chat = deleting { starvii.deleteConversation(chat.id) }
                deleting = nil
                appState.modalPinned = false
            }
        } message: {
            Text("This chat and its attachments will be deleted from this Mac, and Google's uploaded copies will be deleted where possible — any that can't be may remain at Google for up to ~48 hours. This can't be undone.")
        }
        .alert("Clear all chats?", isPresented: $confirmClearAll) {
            Button("Cancel", role: .cancel) {
                appState.modalPinned = false
            }
            .keyboardShortcut(.defaultAction)
            Button("Clear all chats", role: .destructive) {
                starvii.clearAllChats()
                appState.modalPinned = false
                showHistory = false
            }
        } message: {
            Text("Every Starvii chat and its attachments will be deleted from this Mac, and Google's uploaded copies will be deleted where possible — any that can't be may remain at Google for up to ~48 hours. This can't be undone.")
        }
        .onChange(of: confirmClearAll) { _, presented in
            if !presented { appState.modalPinned = false }
        }
        .onChange(of: showPrivacyWarning) { _, presented in
            if !presented { appState.modalPinned = false }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            iconButton("clock.arrow.circlepath",
                       label: "Chat history", help: "Chat history") {
                showHistory = true
            }
            Spacer(minLength: 0)
            Text(headerTitle)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            iconButton("square.and.pencil",
                       label: "New chat", help: "New chat") {
                starvii.newChat()
                showHistory = false
                if starvii.hasKey { composerFocused = true }
            }
        }
    }

    private var headerTitle: String {
        let title = starvii.current?.title
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? "Starvii" : title
    }

    private func iconButton(_ icon: String, label: String, help: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(DesignTokens.secondaryText)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(help)
    }

    // MARK: - Banners / status

    @ViewBuilder
    private var banners: some View {
        if let loadError = starvii.loadError,
           loadError != dismissedLoadError {
            banner(loadError) { dismissedLoadError = loadError }
        }
        if let attachError = starvii.attachError {
            banner(attachError) { starvii.clearAttachError() }
        }
    }

    private func banner(_ text: String,
                        dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.orange)
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.white)
                .lineLimit(2)
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(DesignTokens.secondaryText)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
            .help("Dismiss")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .card()
    }

    private func statusLine(_ text: String) -> some View {
        HStack(spacing: 7) {
            ProgressView()
                .controlSize(.small)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(DesignTokens.secondaryText)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .frame(height: 16)
    }

    // MARK: - No-key setup / empty chat

    /// Compact strip above the disabled composer when
    /// history exists but no usable key does. Locked/denied
    /// is worded differently from genuinely missing.
    private var noKeyStrip: some View {
        HStack(spacing: 8) {
            Image(systemName: "key.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
            Text(starvii.keyAvailability == .unavailable
                 ? "Your saved key couldn't be read — unlock your Mac, then reopen this tab. Your chats stay readable."
                 : "Add your Gemini API key in Settings to keep chatting. Your chats stay readable.")
                .font(.system(size: 11.5))
                .foregroundStyle(DesignTokens.secondaryText)
                .lineLimit(2)
            Spacer(minLength: 0)
            Button("Settings") { appState.tab = .settings }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(DesignTokens.spotifyGreen)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .card()
    }

    private var setupCard: some View {
        VStack(spacing: 7) {
            starLogo(size: 36)
            Text("Meet Starvii")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
            Text(starvii.keyAvailability == .unavailable
                 ? "Your saved Gemini key couldn't be read — your Mac's Keychain may be locked, or access was denied. Unlock your Mac, then reopen this tab."
                 : "Starvii chats with Google Gemini using your own free API key. Add one in Settings to start.")
                .font(.system(size: 12))
                .multilineTextAlignment(.center)
                .foregroundStyle(DesignTokens.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 14) {
                Button {
                    appState.tab = .settings
                } label: {
                    Text("Add API key in Settings")
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 14)
                        .frame(height: 30)
                        .background(Capsule()
                            .fill(DesignTokens.spotifyGreen.opacity(0.9)))
                        .foregroundStyle(.black)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                Link("Get a free key",
                     destination: URL(string: "https://aistudio.google.com/apikey")!)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(DesignTokens.spotifyGreen)
                    .help("Open Google AI Studio to create a free Gemini API key")
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            starLogo(size: 44)
            Text("Start chatting")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
            Text("Ask anything, or drop images, files and videos")
                .font(.system(size: 12))
                .foregroundStyle(DesignTokens.secondaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func starLogo(size: CGFloat) -> some View {
        Image("StarviiLogo")
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    // MARK: - Messages

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(messages) { message in
                        messageRow(message)
                            .id(message.id)
                    }
                    if showStreamingRow {
                        streamingRow
                    }
                    // Scroll target pinned past the last row so
                    // "bottom" means the true end, padding and
                    // all, not the last bubble's top edge.
                    Color.clear
                        .frame(height: 1)
                        .id(Self.bottomAnchorID)
                }
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            // Near-bottom tracking: the action only fires when
            // the Bool flips, so scrolling costs no re-renders.
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.visibleRect.maxY >= geometry.contentSize.height - 64
            } action: { _, nearBottom in
                isNearBottom = nearBottom
            }
            .onAppear {
                // Opening a chat lands on its latest message,
                // instantly — animating through a long history
                // on every tab switch would be seasickness.
                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            }
            .onChange(of: starvii.currentID) { _, _ in
                isNearBottom = true
                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            }
            .onChange(of: messages.count) { _, _ in
                // The user's own send always jumps to the
                // bottom (they just wrote it); a model reply
                // only follows if they were already there.
                if messages.last?.role == "user" || isNearBottom {
                    withAnimation(DesignTokens.panelAnimation) {
                        proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                    }
                }
            }
            .onChange(of: starvii.streamingText) { _, _ in
                // Token-by-token follow, unanimated: animating
                // every token queues up and lags behind. Only
                // in the chat the answer belongs to.
                if isNearBottom && starvii.isStreamingCurrent {
                    proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                }
            }
            .onChange(of: starvii.isStreaming) { _, streaming in
                if streaming && isNearBottom
                    && starvii.isStreamingCurrent {
                    proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The service may represent the in-flight reply either as
    /// `streamingText` alone or as a message with state
    /// "streaming"; only add a separate row in the first case,
    /// never two bubbles for one reply.
    private var showStreamingRow: Bool {
        guard starvii.isStreamingCurrent else { return false }
        if let last = messages.last,
           last.role == "model", last.state == "streaming" {
            return false
        }
        return true
    }

    private var streamingRow: some View {
        modelBubble {
            if starvii.streamingText.isEmpty {
                thinkingIndicator
            } else {
                MarkdownView(text: starvii.streamingText)
            }
        }
    }

    private var thinkingIndicator: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("Starvii is thinking\u{2026}")
                .font(.system(size: 12.5))
                .foregroundStyle(DesignTokens.secondaryText)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func messageRow(_ message: StarviiMessage) -> some View {
        if message.role == "user" {
            userRow(message)
        } else {
            modelRow(message)
        }
    }

    private func userRow(_ message: StarviiMessage) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Spacer(minLength: 40)
            VStack(alignment: .leading, spacing: 8) {
                if !message.attachments.isEmpty {
                    attachmentStack(message.attachments)
                }
                if !message.text.isEmpty {
                    Text(message.text)
                        .font(.system(size: 13))
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                stateFooter(message)
            }
            .frame(maxWidth: 380, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            // Green-tinted dark card: solid fill like card()
            // (translucent fills over glass cost scroll frames).
            .background(RoundedRectangle(cornerRadius: DesignTokens.cardCornerRadius,
                                         style: .continuous)
                .fill(Color(red: 0.06, green: 0.20, blue: 0.11)))
            .overlay(RoundedRectangle(cornerRadius: DesignTokens.cardCornerRadius,
                                      style: .continuous)
                .strokeBorder(DesignTokens.spotifyGreen.opacity(0.35),
                              lineWidth: 1))
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func modelRow(_ message: StarviiMessage) -> some View {
        modelBubble {
            VStack(alignment: .leading, spacing: 6) {
                if !message.attachments.isEmpty {
                    attachmentStack(message.attachments)
                }
                let text = displayText(message)
                if text.isEmpty {
                    if message.state == "streaming" {
                        thinkingIndicator
                    }
                } else {
                    MarkdownView(text: text)
                }
                HStack(spacing: 8) {
                    stateFooter(message)
                    Spacer(minLength: 0)
                    if !message.text.isEmpty {
                        copyButton(message)
                    }
                }
            }
        }
    }

    /// Left-aligned reply card with the star mini-avatar.
    private func modelBubble<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .top, spacing: 8) {
            starLogo(size: 18)
                .padding(.top, 2)
            content()
                .frame(maxWidth: 430, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .card()
            Spacer(minLength: 12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A streaming message whose text the service keeps in
    /// `streamingText` until it finishes still shows live.
    private func displayText(_ message: StarviiMessage) -> String {
        // Live text only in its own chat; another chat's
        // streaming placeholder shows its persisted partial.
        if message.state == "streaming", message.text.isEmpty,
           starvii.isStreamingCurrent {
            return starvii.streamingText
        }
        return message.text
    }

    /// Error / interrupted / stopped label, plus Retry when
    /// this is the last message and nothing is streaming —
    /// retrying an older failure would fork the conversation.
    @ViewBuilder
    private func stateFooter(_ message: StarviiMessage) -> some View {
        let failed = ["error", "interrupted", "stopped"].contains(message.state)
        if failed {
            HStack(spacing: 8) {
                Text(stateLabel(message))
                    .font(.system(size: 11.5))
                    .foregroundStyle(message.state == "stopped"
                                     ? DesignTokens.secondaryText
                                     : Color.orange)
                    .lineLimit(2)
                if message.id == messages.last?.id, !starvii.isStreaming {
                    Button {
                        attemptRetry()
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(DesignTokens.spotifyGreen)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Retry last message")
                    .help("Send the last message again")
                }
            }
        }
    }

    private func stateLabel(_ message: StarviiMessage) -> String {
        if let error = message.errorMessage, !error.isEmpty {
            return error
        }
        switch message.state {
        case "error": return "Something went wrong."
        case "interrupted": return "Reply interrupted."
        case "stopped": return "Stopped."
        default: return ""
        }
    }

    private func copyButton(_ message: StarviiMessage) -> some View {
        Button {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(message.text, forType: .string)
            copiedID = message.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                if copiedID == message.id { copiedID = nil }
            }
        } label: {
            Image(systemName: copiedID == message.id
                  ? "checkmark.circle.fill" : "doc.on.doc")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(copiedID == message.id
                                 ? DesignTokens.spotifyGreen
                                 : DesignTokens.tertiaryText)
                .frame(width: 24, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Copy reply")
        .help("Copy reply")
    }

    // MARK: - Message attachments

    private func attachmentStack(_ attachments: [StarviiAttachment]) -> some View {
        // Wrapping rows of thumbnails/chips; a plain stack of
        // rows keeps layout cheap inside the lazy list.
        VStack(alignment: .leading, spacing: 6) {
            ForEach(attachments) { attachment in
                attachmentView(attachment)
            }
        }
    }

    @ViewBuilder
    private func attachmentView(_ attachment: StarviiAttachment) -> some View {
        if !starvii.attachmentExists(attachment) {
            // Honest label instead of a forever-blank thumbnail.
            fileChip(name: "Missing: \(attachment.fileName)",
                     byteSize: attachment.byteSize)
                .opacity(0.65)
        } else if attachment.kind == "image" || attachment.kind == "video" {
            ZStack(alignment: .center) {
                AttachmentThumbnail(attachment: attachment, starvii: starvii)
                    .frame(width: 72, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: 10,
                                                style: .continuous))
                if attachment.kind == "video" {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.5), radius: 3)
                }
            }
            .accessibilityLabel(attachment.fileName)
            .help(attachment.fileName)
        } else {
            fileChip(name: attachment.fileName,
                     byteSize: attachment.byteSize)
        }
    }

    private func fileChip(name: String, byteSize: Int64) -> some View {
        HStack(spacing: 8) {
            Image(nsImage: fileIcon(forName: name))
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(sizeText(byteSize))
                    .font(.system(size: 10.5))
                    .foregroundStyle(DesignTokens.tertiaryText)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.black.opacity(0.25)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(DesignTokens.cardBorder, lineWidth: 1))
        .frame(maxWidth: 260, alignment: .leading)
        .help(name)
    }

    private func fileIcon(forName name: String) -> NSImage {
        let ext = (name as NSString).pathExtension
        let type = UTType(filenameExtension: ext) ?? .data
        return NSWorkspace.shared.icon(for: type)
    }

    private func sizeText(_ byteSize: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, byteSize),
                                  countStyle: .file)
    }

    // MARK: - Pending attachment strip

    private var attachmentStrip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(starvii.pending) { pending in
                    pendingChip(pending)
                }
            }
            .padding(.horizontal, 2)
        }
        .scrollIndicators(.hidden)
        .frame(height: 44)
    }

    private func pendingChip(_ pending: StarviiPendingAttachment) -> some View {
        HStack(spacing: 8) {
            pendingThumbnail(pending)
            VStack(alignment: .leading, spacing: 1) {
                Text(pending.fileName)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 130, alignment: .leading)
                Text(sizeText(pending.byteSize))
                    .font(.system(size: 10.5))
                    .foregroundStyle(DesignTokens.tertiaryText)
            }
            Button {
                starvii.removePending(pending.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(DesignTokens.secondaryText)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(pending.fileName)")
            .help("Remove attachment")
        }
        .padding(.horizontal, 8)
        .frame(height: 44)
        .card()
    }

    @ViewBuilder
    private func pendingThumbnail(_ pending: StarviiPendingAttachment) -> some View {
        if let data = pending.thumbnailData, let image = NSImage(data: data) {
            ZStack {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 7,
                                                style: .continuous))
                if pending.kind == "video" {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.5), radius: 2)
                }
            }
        } else {
            Image(nsImage: fileIcon(forName: pending.fileName))
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 32, height: 32)
        }
    }

    // MARK: - Composer

    private var draftIsBlank: Bool {
        !starvii.draft.contains(where: { !$0.isWhitespace })
    }

    private var canSend: Bool {
        starvii.hasKey && !starvii.isStreaming
            && (!draftIsBlank || starvii.pendingBelongsToCurrent)
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Button {
                pickAttachments()
            } label: {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(starvii.hasKey
                                     ? DesignTokens.spotifyGreen
                                     : DesignTokens.tertiaryText)
                    .frame(width: 30, height: 38)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!starvii.hasKey)
            .accessibilityLabel("Attach files")
            .help("Attach images, files or videos")

            TextField("Ask Starvii\u{2026}", text: $starvii.draft,
                      axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(.white)
                .lineLimit(1...3)
                .focused($composerFocused)
                .disabled(!starvii.hasKey)
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
                .frame(minHeight: 38, alignment: .topLeading)
                .background(RoundedRectangle(cornerRadius: 14,
                                             style: .continuous)
                    .fill(DesignTokens.cardFill))
                .overlay(RoundedRectangle(cornerRadius: 14,
                                          style: .continuous)
                    .strokeBorder(composerFocused
                                  ? DesignTokens.spotifyGreen.opacity(0.6)
                                  : DesignTokens.cardBorder, lineWidth: 1))
                // Return sends, Shift+Return is a newline,
                // ⌘Return sends too. onSubmit below is only a
                // fallback; attemptSend's canSend guard makes
                // a double-fire a no-op (draft already sent).
                .onKeyPress(keys: [.return]) { press in
                    // Shift/Option/Control+Return are newline
                    // (or someone else's shortcut), never send.
                    // Plain Return and ⌘Return send.
                    if press.modifiers.contains(.shift)
                        || press.modifiers.contains(.option)
                        || press.modifiers.contains(.control) {
                        return .ignored
                    }
                    attemptSend()
                    return .handled
                }
                // ⌘V with an image-only clipboard attaches the
                // image; with text on the clipboard the key is
                // ignored here so normal text paste proceeds.
                .onKeyPress(keys: [KeyEquivalent("v")]) { press in
                    guard press.modifiers.contains(.command),
                          starvii.hasKey else { return .ignored }
                    let pasteboard = NSPasteboard.general
                    guard pasteboard.string(forType: .string) == nil,
                          let data = pasteboard.data(forType: .png)
                            ?? pasteboard.data(forType: .tiff)
                    else { return .ignored }
                    attachPastedImage(data)
                    return .handled
                }
                .onSubmit { attemptSend() }

            if starvii.isStreamingCurrent {
                Button {
                    starvii.stop()
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.orange)
                        .frame(width: 30, height: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop reply")
                .help("Stop reply")
            } else {
                Button {
                    attemptSend()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(canSend
                                         ? DesignTokens.spotifyGreen
                                         : DesignTokens.tertiaryText)
                        .frame(width: 30, height: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityLabel("Send message")
                .help(canSend ? "Send (Return)"
                              : (!starvii.hasKey
                                 ? "Add a Gemini API key in Settings first"
                                 : starvii.isStreaming
                                     ? "Starvii is answering in another chat"
                                     : "Type a message or attach a file first"))
            }
        }
        .opacity(starvii.hasKey ? 1 : 0.55)
    }

    // MARK: - Sending

    private func attemptSend() {
        guard canSend else { return }
        if settings.starviiPrivacyAcknowledged {
            starvii.send(model: settings.starviiModel)
        } else {
            // First send ever: warn before anything leaves
            // the Mac, modal-pinned so a click in the alert
            // can't collapse the panel underneath it.
            pendingPrivacyAction = .send
            appState.modalPinned = true
            showPrivacyWarning = true
        }
    }

    private func attemptRetry() {
        guard !starvii.isStreaming else { return }
        guard starvii.hasKey else {
            starvii.noteAttachError(
                starvii.keyAvailability == .unavailable
                    ? "Your saved Gemini key couldn't be read — unlock your Mac and try again."
                    : "Add your Gemini API key in Settings to retry.")
            return
        }
        if settings.starviiPrivacyAcknowledged {
            starvii.retryLast(model: settings.starviiModel)
        } else {
            pendingPrivacyAction = .retry
            appState.modalPinned = true
            showPrivacyWarning = true
        }
    }

    /// File picker, modal-pinned like the Settings launcher
    /// picker: the notch panel sits at status-bar level, so
    /// the picker comes up above it and clicks in it must not
    /// collapse the panel underneath.
    private func pickAttachments() {
        let panel = NSOpenPanel()
        panel.title = "Attach to Starvii"
        panel.prompt = "Attach"
        panel.message = "Choose images, files or videos to send with your message."
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        panel.level = NSWindow.Level(
            rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 1)
        NSApp.activate(ignoringOtherApps: true)
        appState.modalPinned = true
        defer {
            appState.modalPinned = false
            composerFocused = true
        }
        guard panel.runModal() == .OK else { return }
        starvii.addAttachments(urls: panel.urls)
    }

    // MARK: - Drop / paste

    private var dropHighlight: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.black.opacity(0.55))
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(DesignTokens.spotifyGreen,
                              style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
            VStack(spacing: 8) {
                Image(systemName: "paperclip.circle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(DesignTokens.spotifyGreen)
                Text("Drop to attach")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .padding(6)
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    /// Load every provider first, then one combined add, so
    /// the service's error message reflects the whole drop.
    /// Folders are passed through — the service rejects them
    /// with a message rather than the drop silently eating
    /// them. Same boxed-collector pattern as the Shelf drop:
    /// completions land on arbitrary queues, collection is
    /// main-queue-only, boxed for Swift 6 concurrency.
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
        guard starvii.hasKey else {
            starvii.noteAttachError(
                "Add your Gemini API key in Settings before attaching files.")
            return false
        }
        let starvii = self.starvii
        let group = DispatchGroup()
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
                        url = URL(dataRepresentation: data, relativeTo: nil)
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
            Self.loadImageData(from: provider) { data in
                if let data {
                    collected.images.append(data)
                } else {
                    collected.failures += 1
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            if !collected.urls.isEmpty {
                starvii.addAttachments(urls: collected.urls)
            }
            for data in collected.images {
                starvii.addImageData(data, suggestedName: "Dropped image.png")
            }
            // A drop that partially failed must say so, not
            // silently attach fewer files than dropped.
            if collected.failures > 0 {
                starvii.noteAttachError(
                    "\(collected.failures) dropped item\(collected.failures == 1 ? "" : "s") couldn't be read and \(collected.failures == 1 ? "wasn't" : "weren't") attached.")
            }
        }
        return true
    }

    /// Image data from a provider, trying the types it
    /// actually vends (png first) instead of assuming png —
    /// some sources only offer jpeg/tiff. Completion is
    /// always called on the main queue, with nil on failure.
    private static func loadImageData(
        from provider: NSItemProvider,
        completion: @escaping @Sendable (Data?) -> Void) {
        let candidates = [UTType.png, .jpeg, .tiff, .heic, .gif, .webP]
            .filter { provider.hasItemConformingToTypeIdentifier($0.identifier) }
        guard let type = candidates.first else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        provider.loadDataRepresentation(
            forTypeIdentifier: type.identifier) { data, error in
            let result = (error == nil && !(data?.isEmpty ?? true)) ? data : nil
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func attachPastedImage(_ data: Data) {
        guard pasteGate.shouldAttach(bytes: data.count) else { return }
        starvii.addImageData(data, suggestedName: "Pasted image.png")
    }

    // MARK: - History overlay

    private var historyOverlay: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text("Chat history")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                iconButton("xmark", label: "Close chat history",
                           help: "Close") {
                    showHistory = false
                }
            }
            .frame(height: 28)
            Divider().overlay(DesignTokens.cardBorder)
            if starvii.conversations.isEmpty {
                VStack(spacing: 8) {
                    starLogo(size: 36)
                    Text("No chats yet")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("Your Starvii chats will appear here.")
                        .font(.system(size: 12))
                        .foregroundStyle(DesignTokens.secondaryText)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(historyGroups, id: \.title) { group in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(group.title)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(DesignTokens.secondaryText)
                                ForEach(group.chats) { chat in
                                    historyRow(chat)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                HStack {
                    Spacer()
                    Button("Clear all chats") {
                        appState.modalPinned = true
                        confirmClearAll = true
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.orange)
                    .help("Delete every Starvii chat from this Mac")
                }
                .frame(height: 20)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
        // Solid, near-black like the panel itself: history
        // fully covers the chat underneath, no see-through
        // text collisions.
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(Color(red: 0.07, green: 0.07, blue: 0.08)))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(DesignTokens.cardBorder, lineWidth: 1))
        .padding(4)
    }

    private struct HistoryGroup {
        let title: String
        let chats: [StarviiConversation]
    }

    /// Grouped by last activity, newest first within each
    /// group; empty groups are omitted entirely.
    private var historyGroups: [HistoryGroup] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
        let weekAgo = calendar.date(byAdding: .day, value: -7, to: today)!
        let sorted = starvii.conversations
            .sorted { $0.updatedAt > $1.updatedAt }
        let groups: [(String, [StarviiConversation])] = [
            ("Today", sorted.filter { $0.updatedAt >= today }),
            ("Yesterday", sorted.filter {
                $0.updatedAt >= yesterday && $0.updatedAt < today
            }),
            ("Previous 7 days", sorted.filter {
                $0.updatedAt >= weekAgo && $0.updatedAt < yesterday
            }),
            ("Older", sorted.filter { $0.updatedAt < weekAgo }),
        ]
        return groups
            .filter { !$0.1.isEmpty }
            .map { HistoryGroup(title: $0.0, chats: $0.1) }
    }

    private func historyRow(_ chat: StarviiConversation) -> some View {
        let isCurrent = chat.id == starvii.currentID
        return HStack(spacing: 10) {
            starLogo(size: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(chat.title.isEmpty ? "New chat" : chat.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(historyDetail(chat))
                    .font(.system(size: 11))
                    .foregroundStyle(DesignTokens.tertiaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if starvii.streamingConversationID == chat.id {
                ProgressView()
                    .controlSize(.small)
                    .help("Starvii is answering in this chat")
            } else if isCurrent {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(DesignTokens.spotifyGreen)
            }
            Button {
                appState.modalPinned = true
                deleting = chat
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12.5))
                    .foregroundStyle(DesignTokens.secondaryText)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Delete chat \(chat.title)")
            .help("Delete chat")
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: DesignTokens.cardCornerRadius,
                                     style: .continuous)
            .fill(DesignTokens.cardFill))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.cardCornerRadius,
                                  style: .continuous)
            .strokeBorder(isCurrent
                          ? DesignTokens.spotifyGreen.opacity(0.5)
                          : DesignTokens.cardBorder, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture {
            starvii.open(chat.id)
            showHistory = false
        }
        .accessibilityLabel(chat.title.isEmpty ? "New chat" : chat.title)
        .help("Open chat")
    }

    private func historyDetail(_ chat: StarviiConversation) -> String {
        let count = chat.messages.count
        let date = Calendar.current.isDateInToday(chat.updatedAt)
            ? chat.updatedAt.formatted(date: .omitted, time: .shortened)
            : chat.updatedAt.formatted(date: .abbreviated, time: .omitted)
        return "\(date) \u{00B7} \(count) message\(count == 1 ? "" : "s")"
    }

    private var deleteTitle: String {
        guard let chat = deleting else { return "Delete this chat?" }
        let title = chat.title.isEmpty ? "New chat" : chat.title
        let shown = title.count > 60
            ? String(title.prefix(57)) + "\u{2026}"
            : title
        return "Delete \u{201C}\(shown)\u{201D}?"
    }
}

/// Message thumbnail decoded once per attachment instead of
/// on every render pass (streaming re-renders the list per
/// token). Falls back to the file icon when the service has
/// no thumbnail (e.g. a video it couldn't snapshot).
private struct AttachmentThumbnail: View {
    let attachment: StarviiAttachment
    let starvii: StarviiService
    @State private var image: NSImage?

    var body: some View {
        // Peek the cache on every render: a video poster
        // generated after this row first appeared lands in
        // the cache and objectWillChange re-renders us, but
        // .task(id:) below will not re-run for the same id —
        // without the peek the poster would never show.
        let shown = image
            ?? starvii.cachedThumbnailData(for: attachment)
                .flatMap { NSImage(data: $0) }
        Group {
            if let shown {
                Image(nsImage: shown)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: attachment.kind == "video"
                      ? "video.fill" : "photo.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(DesignTokens.tertiaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black.opacity(0.25))
            }
        }
        .task(id: attachment.id) {
            if image == nil, let data = starvii.thumbnailData(for: attachment) {
                image = NSImage(data: data)
            }
        }
    }
}

/// One-paste-one-attachment gate shared by the ⌘V key handler
/// and onPasteCommand, which can both fire for a single
/// paste. Lock-guarded because provider completions arrive
/// off the main queue before hopping back.
private final class PasteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var lastAt: Date?
    private var lastBytes = -1

    func shouldAttach(bytes: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        if let lastAt, now.timeIntervalSince(lastAt) < 1,
           lastBytes == bytes {
            return false
        }
        lastAt = now
        lastBytes = bytes
        return true
    }
}
