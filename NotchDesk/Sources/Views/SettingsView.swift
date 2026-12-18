import AppKit
import NotchDeskCore
import SwiftUI
import UniformTypeIdentifiers

/// Detailed settings, organised by feature in tab order, as
/// the panel's Settings tab (scrolls inside the fixed height).
/// There is no standalone Settings window.
struct SettingsPanelView: View {
    // NOTE: media/updates/shelf are deliberately NOT observed here.
    // Observing MediaService re-rendered the whole Settings list on
    // every 1s Spotify poll (visible scroll jank); only the small
    // leaf rows observe volatile services now (see below).
    @ObservedObject var appState: AppState
    @ObservedObject var settings: SettingsStore
    @State private var confirmDeleteAll = false
    /// Delete-all failures, shown in their own alert: a
    /// deletion that partly failed must never read as done.
    @State private var deleteAllFailures: [String] = []
    @State private var confirmClearUnpinned = false
    @State private var clearUnpinnedCount = 0
    @State private var recording: HotkeyManager.Action?
    /// Modal pins held by this view's alerts, one token per
    /// presenter (see AppState.acquireModalPin). Released on
    /// dismissal and on disappear, so no alert can leave the
    /// panel pinned — or clear another presenter's pin.
    @State private var deleteAllPin: UUID?
    @State private var clearUnpinnedPin: UUID?
    /// Delete-all partly failed and its failure alert is
    /// about to present: the pin must survive the first
    /// alert's dismissal (its onChange fires before the
    /// failure list is set).
    @State private var deleteAllFailurePending = false
    @State private var recordingTimeout: DispatchWorkItem?
    /// The recorder's local key monitor, owned here so it can
    /// always be removed — on the recorded key, on starting a
    /// new recording, on disappear (tab switch), and on panel
    /// collapse. The old code kept it in a local variable
    /// captured by its own closure: switching tabs or
    /// collapsing mid-recording leaked it, and the next
    /// keypress anywhere in the app silently rebound a hotkey.
    @State private var keyMonitor: Any?
    @State private var hotkeyMessage: String?

    init(appState: AppState) {
        self.appState = appState
        self.settings = appState.settings
    }

    var body: some View {
        PanelScroll {
            // Lazy: ~11 sections of switches/pickers; only the
            // visible ones are built, so scrolling stays smooth
            // inside the fixed-height panel.
            LazyVStack(alignment: .leading, spacing: 14) {
                general
                panel
                clockWeather
                spotifyLyrics
                home
                starvii
                clipboard
                shelf
                stats
                hotkeys
                updatesSection
                privacy
                footer
            }
            .padding(16)
        }
        .preferredColorScheme(.dark)
        // Modal-pinned so clicks in the alert can't collapse
        // the panel underneath it.
        .alert("Delete all NotchDesk data?", isPresented: $confirmDeleteAll) {
            // Cancel is the safe default: Return and Esc both
            // cancel; deleting everything takes a deliberate
            // click.
            Button("Cancel", role: .cancel) {
                releaseDeleteAllPin()
            }
            .keyboardShortcut(.defaultAction)
            Button("Delete everything", role: .destructive) {
                let failures = appState.deleteAllData()
                if failures.isEmpty {
                    releaseDeleteAllPin()
                } else {
                    // Stay modal-pinned under the same token,
                    // and present the failure alert after this
                    // one has dismissed — setting it in the
                    // same turn can be dropped by SwiftUI. The
                    // pending flag is set synchronously so
                    // this alert's onChange cannot release
                    // the pin in the gap.
                    deleteAllFailurePending = true
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.35) {
                        deleteAllFailurePending = false
                        deleteAllFailures = failures
                    }
                }
            }
        } message: {
            Text("Saved clipboard text, shelf files, Starvii chats and attachments, cached weather, the remembered last song and settings on this Mac will be deleted, including quarantined and orphaned copies. Your Gemini API key stays in your Mac's Keychain — remove it in the Starvii section above if you want it gone too. This cannot be undone.")
        }
        .alert("Some data couldn't be deleted",
               isPresented: Binding(
                get: { !deleteAllFailures.isEmpty },
                set: { if !$0 {
                    deleteAllFailures = []
                    releaseDeleteAllPin()
                } })) {
            Button("OK", role: .cancel) {
                deleteAllFailures = []
                releaseDeleteAllPin()
            }
            .keyboardShortcut(.defaultAction)
        } message: {
            Text(deleteAllFailures.joined(separator: "\n")
                 + "\nEverything else was deleted. Try again, or remove the remaining files in Finder under Library/Application Support/NotchDesk.")
        }
        .alert("Clear unpinned saved text?",
               isPresented: $confirmClearUnpinned) {
            Button("Cancel", role: .cancel) {
                releaseClearUnpinnedPin()
            }
            .keyboardShortcut(.defaultAction)
            Button("Clear \(clearUnpinnedCount) text\(clearUnpinnedCount == 1 ? "" : "s")",
                   role: .destructive) {
                appState.clips.clearUnpinned()
                releaseClearUnpinnedPin()
            }
        } message: {
            Text("\(clearUnpinnedCount) unpinned text\(clearUnpinnedCount == 1 ? "" : "s") will be deleted. Pinned texts are kept. This can't be undone.")
        }
        .onChange(of: confirmDeleteAll) { _, presented in
            // Keep the pin while the failure alert is up or
            // about to present.
            if !presented, deleteAllFailures.isEmpty,
               !deleteAllFailurePending {
                releaseDeleteAllPin()
            }
        }
        .onChange(of: confirmClearUnpinned) { _, presented in
            if !presented { releaseClearUnpinnedPin() }
        }
        .onDisappear {
            stopRecording()
            // Never leave the panel pinned by an alert whose
            // view went away (tab switch, collapse, display
            // change) — including the delete-all alerts.
            releaseDeleteAllPin()
            releaseClearUnpinnedPin()
            confirmDeleteAll = false
            confirmClearUnpinned = false
            deleteAllFailures = []
            deleteAllFailurePending = false
        }
        // Recording ends if the app resigns active or the
        // panel loses key status (clicking another app, a
        // picker/alert taking over): a live recorder in the
        // background would swallow the next keypress anywhere
        // in the app and silently rebind a hotkey.
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didResignActiveNotification)) { _ in
            stopRecording()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSWindow.didResignKeyNotification)) { _ in
            stopRecording()
        }
        .onChange(of: appState.panelState) { _, newState in
            if newState != .expanded { stopRecording() }
        }
    }

    private func releaseDeleteAllPin() {
        appState.releaseModalPin(deleteAllPin)
        deleteAllPin = nil
    }

    private func releaseClearUnpinnedPin() {
        appState.releaseModalPin(clearUnpinnedPin)
        clearUnpinnedPin = nil
    }

    // MARK: Sections

    private var general: some View {
        section("General", icon: "gearshape.fill") {
            toggle("menubar.rectangle", "Show in menu bar", $settings.showInMenuBar)
            divider
            toggle("power", "Launch at login", $settings.launchAtLogin)
            if let message = appState.launchAtLoginMessage {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
            }
        }
    }

    private var panel: some View {
        section("Panel & hover", icon: "rectangle.topthird.inset.filled") {
            toggle("cursorarrow.motionlines", "Show time + Spotify when hovering the notch",
                   $settings.hoverExpand)
            divider
            toggle("cursorarrow.click", "Close when clicking outside",
                   $settings.collapseOnOutsideClick)
            divider
            toggle("macwindow.on.rectangle", "Show over full-screen apps",
                   $settings.showOverFullScreen)
            divider
            picker("arrow.left.and.right", "Panel width", selection: $settings.panelWidth,
                   options: [(540, "Compact · 540"), (560, "Regular · 560"), (600, "Wide · 600")])
            divider
            picker("circle.lefthalf.filled", "Panel style", selection: $settings.appearance,
                   options: [("glass", "Dark Liquid Glass"), ("black", "Solid black")])
            divider
            toggle("figure.walk.motion", "Reduce motion", $settings.reduceMotion)
            note("The whole app is dark. The collapsed notch is invisible so it blends with the camera notch.")
        }
    }

    private var clockWeather: some View {
        section("Clock & weather", icon: "clock.fill") {
            picker("clock", "Time format", selection: $settings.clockFormat,
                   options: [("auto", "Automatic (locale)"), ("12", "12-hour"), ("24", "24-hour")])
            divider
            toggle("calendar", "Show date", $settings.showDate)
            divider
            toggle("cloud.sun.fill", "Show weather on hover", $settings.showWeather)
            note("Weather uses your approximate location: coordinates rounded to about 1 km go to Open-Meteo for the forecast and to BigDataCloud for the city name. If location is denied, weather is simply unavailable — there is no IP-based fallback. Nothing is stored except the last reading.")
        }
    }

    private var spotifyLyrics: some View {
        section("Spotify & lyrics", icon: "music.note") {
            toggle("photo.fill", "Show album artwork", $settings.showArtwork)
            divider
            toggle("text.quote", "Show live lyrics on Home", $settings.showLyrics)
            divider
            toggle("music.note.list", "Keep last song visible", $settings.keepLastSong)
            divider
            picker("arrow.clockwise", "Refresh interval", selection: $settings.spotifyPollSeconds,
                   options: [(1, "Every second"), (2, "Every 2 seconds"), (5, "Every 5 seconds")])
            divider
            SpotifyPermissionRow(media: appState.media)
            note("NotchDesk controls Spotify locally with Apple Events. No Spotify account, no network, no Premium needed. Lyrics come from LRCLIB. The last song is remembered on this Mac so it stays on screen after Spotify quits; pressing play reopens Spotify.")
        }
    }

    private var home: some View {
        section("Home", icon: "house.fill") {
            toggle("square.grid.2x2.fill", "Show favourite apps below the date",
                   $settings.showLauncher)
            divider
            if settings.launcherApps.isEmpty {
                Text("No favourite apps yet.")
                    .foregroundStyle(DesignTokens.secondaryText)
            } else {
                ForEach(Array(settings.launcherApps.enumerated()), id: \.element.id) { index, app in
                    if index > 0 { divider }
                    HStack(spacing: 10) {
                        Image(nsImage: app.icon)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 28, height: 28)
                            .opacity(app.resolvedURL == nil ? 0.35 : 1)
                        Text(app.name)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if app.resolvedURL == nil {
                            Text("Not found")
                                .font(.system(size: 11))
                                .foregroundStyle(.orange)
                        }
                        Spacer()
                        Button {
                            moveLauncherApp(id: app.id, by: -1)
                        } label: {
                            Image(systemName: "chevron.up")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(DesignTokens.secondaryText)
                        .disabled(index == 0)
                        .help("Move up")
                        Button {
                            moveLauncherApp(id: app.id, by: 1)
                        } label: {
                            Image(systemName: "chevron.down")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(DesignTokens.secondaryText)
                        .disabled(index == settings.launcherApps.count - 1)
                        .help("Move down")
                        Button {
                            // Remove by identity, not by the
                            // captured index: if the list
                            // changed since this row rendered,
                            // remove(at:) could take a
                            // different app (or trap).
                            settings.launcherApps.removeAll {
                                $0.id == app.id
                            }
                        } label: {
                            Image(systemName: "minus.circle.fill")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.red.opacity(0.85))
                        .help("Remove \(app.name)")
                    }
                }
            }
            divider
            HStack(spacing: 10) {
                rowIcon("plus.app.fill")
                Button("Add app…") { addLauncherApps() }
                    .disabled(settings.launcherApps.count >= LauncherApp.maxCount)
                Spacer()
                Text("\(settings.launcherApps.count) of \(LauncherApp.maxCount)")
                    .foregroundStyle(DesignTokens.secondaryText)
            }
            note("Logos only on Home, in this order — click one to open the app. Up to \(LauncherApp.maxCount) favourites fit below the date.")
        }
    }

    private func moveLauncherApp(id: String, by offset: Int) {
        // Resolve the current index by identity at tap time,
        // then guard both indices before swapping.
        guard let index = settings.launcherApps
                .firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard settings.launcherApps.indices.contains(index),
              settings.launcherApps.indices.contains(target) else { return }
        settings.launcherApps.swapAt(index, target)
    }

    private func addLauncherApps() {
        let panel = NSOpenPanel()
        panel.title = "Choose favourite apps"
        panel.prompt = "Add"
        panel.message = "Pick up to \(LauncherApp.maxCount) apps to show below the date on Home."
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        // The notch panel can sit at pop-up-menu level; the picker
        // must come up above it, and clicks in the picker must
        // not collapse the panel underneath it.
        panel.level = NSWindow.Level(
            rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 1)
        NSApp.activate(ignoringOtherApps: true)
        let pin = appState.acquireModalPin()
        defer { appState.releaseModalPin(pin) }
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            guard settings.launcherApps.count < LauncherApp.maxCount else { break }
            let bundle = Bundle(url: url)
            let bundleID = bundle?.bundleIdentifier ?? ""
            let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? url.deletingPathExtension().lastPathComponent
            let app = LauncherApp(bundleID: bundleID, path: url.path, name: name)
            // No duplicates: same bundle ID, or same path for
            // bundle-less apps.
            guard !settings.launcherApps.contains(where: { $0.id == app.id })
            else { continue }
            settings.launcherApps.append(app)
        }
        if !settings.launcherApps.isEmpty {
            settings.showLauncher = true
        }
    }

    private var starvii: some View {
        // Tab order: Starvii sits between Home and Clipboard.
        // Everything volatile (key state, chat storage) lives
        // in the leaf row, which is the only part observing
        // StarviiService — the whole Settings list must not
        // re-render when a chat streams or saves.
        section("Starvii", icon: "sparkles", logoAsset: "StarviiLogo") {
            StarviiSettingsRow(appState: appState,
                               settings: settings,
                               starvii: appState.starvii)
        }
    }

    private var clipboard: some View {
        section("Clipboard", icon: "doc.on.clipboard.fill") {
            picker("cursorarrow.click.2", "Clicking saved text", selection: $settings.clipClickAction,
                   options: [("copy", "Copies it"), ("paste", "Pastes into previous app")])
            divider
            toggle("xmark.circle", "Close panel after copying", $settings.collapseAfterCopy)
            divider
            picker("tray.full.fill", "Keep at most", selection: $settings.clipMaxItems,
                   options: [(50, "50 texts"), (200, "200 texts"), (500, "500 texts")])
            divider
            HStack(spacing: 10) {
                rowIcon("internaldrive.fill")
                Text(appState.clips.storageDescription)
                    .foregroundStyle(DesignTokens.secondaryText)
                Spacer()
                Button("Clear unpinned") {
                    // Re-read at tap time (clips is not observed
                    // here, so the disabled state can be stale
                    // after a clear in this same visit).
                    clearUnpinnedCount = appState.clips.unpinnedCount
                    guard clearUnpinnedCount > 0 else { return }
                    if clearUnpinnedPin == nil {
                        clearUnpinnedPin = appState.acquireModalPin()
                    }
                    confirmClearUnpinned = true
                }
                .disabled(appState.clips.unpinnedCount == 0)
            }
            note("Text is saved only when you type or paste it into the Clipboard tab and press Save (\(settings.saveClipShortcut.description) opens the input). NotchDesk never watches your clipboard. Each text can be up to 1 MB. Lowering \u{201C}Keep at most\u{201D} deletes the oldest unpinned texts straight away; pinned texts are exempt and never count toward the limit. Saved texts are stored unencrypted on this Mac.")
        }
    }

    private var shelf: some View {
        section("Shelf", icon: "tray.fill") {
            ShelfStorageRow(appState: appState, shelf: appState.shelf)
            note("Files dropped on the Shelf are copied into NotchDesk, so they stay put even if the original moves. Drag them back out into any app. Shelf copies are stored unencrypted on this Mac.")
        }
    }

    private var stats: some View {
        section("Stats", icon: "chart.bar.fill") {
            picker("arrow.clockwise", "Refresh interval", selection: $settings.statsRefreshSeconds,
                   options: [(1, "Every second"), (2, "Every 2 seconds"), (5, "Every 5 seconds")])
            divider
            toggle("cpu.fill", "Show per-core CPU usage", $settings.showPerCore)
        }
    }

    private var hotkeys: some View {
        section("Hotkeys", icon: "command") {
            ForEach(Array(HotkeyManager.Action.allCases.enumerated()), id: \.element) { index, action in
                if index > 0 { divider }
                HStack(spacing: 10) {
                    rowIcon("keyboard.fill")
                    Text(action.title).foregroundStyle(.white)
                    Spacer()
                    Button(recording == action
                           ? "Press keys…"
                           : (appState.hotkeyManager?.shortcut(for: action).description ?? "")) {
                        if recording == action {
                            stopRecording()
                        } else {
                            recordNextKey(for: action)
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(recording == action ? DesignTokens.spotifyGreen : nil)
                }
            }
            if let hotkeyMessage {
                Text(hotkeyMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
            }
            ForEach(appState.hotkeyConflictLines, id: \.self) { line in
                Text(line)
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
            }
            note("Click a shortcut, then press the new keys. Esc cancels. Shortcuts need ⌘, ⌥ or ⌃.")
        }
    }

    private var updatesSection: some View {
        section("Updates", icon: "arrow.down.circle.fill") {
            // Toggle lives in the leaf row: it must disable
            // itself when updates are not configured, which
            // only the row observing UpdateService can know
            // without re-rendering the whole Settings list.
            UpdatesRow(updates: appState.updates, settings: settings)
        }
    }

    private var privacy: some View {
        section("Privacy & data", icon: "lock.fill") {
            note("No NotchDesk account, no analytics, no server of ours. Album artwork comes from Spotify's image CDN; weather from Open-Meteo with the city name from BigDataCloud (both get your approximate location, rounded to about 1 km); lyrics from LRCLIB — each request contains only what's needed. Starvii is the exception: the chats and attachments you send there go to Google Gemini, using your own API key — see the Starvii section for what that means on a free key. Everything else is stored only on this Mac, unencrypted — saved clipboard text, shelf copies and Starvii chats included — so anyone with access to your Mac account can read them.")
            HStack(spacing: 10) {
                Button("Reset settings") { appState.resetSettings() }
                Spacer()
                Button("Delete all data", role: .destructive) {
                if deleteAllPin == nil {
                    deleteAllPin = appState.acquireModalPin()
                }
                confirmDeleteAll = true
            }
            }
            divider
            HStack(spacing: 10) {
                rowIcon("power")
                Text("Quit NotchDesk").foregroundStyle(.white)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 3) {
            Text("NotchDesk \(appState.updates.appVersionDisplay)")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(DesignTokens.secondaryText)
            Text("Your Mac, one glance away.")
                .font(.system(size: 11))
                .foregroundStyle(DesignTokens.tertiaryText)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 2)
    }

    // MARK: Hotkey recording

    private func stopRecording() {
        recordingTimeout?.cancel()
        recordingTimeout = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if recording != nil {
            recording = nil
            // Global hotkeys were suspended for the capture;
            // every exit path (recorded key, Esc, timeout,
            // resign, disappear) lands here and re-arms them.
            appState.hotkeyManager?.resumeAfterRecording()
        }
    }

    private func recordNextKey(for action: HotkeyManager.Action) {
        // Starting a new recording removes the previous
        // monitor first — never two live recorders.
        stopRecording()
        hotkeyMessage = nil
        recording = action
        // Suspend every global hotkey while capturing, so
        // pressing a bound combination records it instead of
        // firing it. Resumed by stopRecording on all paths;
        // the rebind below therefore registers live.
        appState.hotkeyManager?.suspendForRecording()
        // A forgotten recorder must not sit armed forever:
        // 15 seconds without a keypress cancels it.
        let timeout = DispatchWorkItem {
            hotkeyMessage = "Recording timed out — click a shortcut to try again."
            stopRecording()
        }
        recordingTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 15,
                                      execute: timeout)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            stopRecording()
            if event.keyCode == 53 { return nil } // Esc cancels
            let flags = event.modifierFlags
            guard let key = HotkeyManager.keyName(
                forKeyCode: UInt32(event.keyCode),
                characters: event.charactersIgnoringModifiers) else {
                hotkeyMessage = "That key can't be used as a shortcut — try a letter, number or function key."
                return nil
            }
            let shortcut = HotkeyConflict.Shortcut(
                command: flags.contains(.command),
                option: flags.contains(.option),
                control: flags.contains(.control),
                shift: flags.contains(.shift),
                key: key)
            guard shortcut.hasRequiredModifier else {
                hotkeyMessage = "\(shortcut.description) needs ⌘, ⌥ or ⌃ — shortcuts without one would steal normal typing."
                return nil
            }
            // Rebind refusals (duplicate, reserved, Carbon
            // failure) surface through hotkeyConflictLines via
            // the manager's lastRebindError; a success clears
            // any earlier recorder message.
            if appState.hotkeyManager?.rebind(action: action, to: shortcut) == true {
                hotkeyMessage = nil
            }
            appState.refreshHotkeyConflicts()
            return nil
        }
    }

    // MARK: Pieces

    /// `logoAsset` swaps the SF-symbol header icon for a
    /// bundled image (Starvii's logo, matching its tab);
    /// `icon` remains the fallback for every other section.
    private func section<Content: View>(_ title: String, icon: String,
                                        logoAsset: String? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                if let logoAsset {
                    Image(logoAsset)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 14, height: 14)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(DesignTokens.spotifyGreen)
                }
                Text(title.uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(DesignTokens.tertiaryText)
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private var divider: some View {
        Rectangle()
            .fill(Color(red: 0.17, green: 0.17, blue: 0.18))
            .frame(height: 1)
    }

    private func rowIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 13))
            .foregroundStyle(DesignTokens.secondaryText)
            .frame(width: 20, alignment: .center)
    }

    private func toggle(_ icon: String, _ label: String, _ binding: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            rowIcon(icon)
            Toggle(label, isOn: binding)
                .toggleStyle(.switch)
                .tint(DesignTokens.spotifyGreen)
                .foregroundStyle(.white)
        }
    }

    private func picker<T: Hashable>(_ icon: String, _ label: String, selection: Binding<T>,
                                     options: [(T, String)]) -> some View {
        HStack(spacing: 10) {
            rowIcon(icon)
            Text(label).foregroundStyle(.white)
            Spacer()
            Picker(label, selection: selection) {
                ForEach(options, id: \.0) { option in
                    Text(option.1).tag(option.0)
                }
            }
            .labelsHidden()
            .frame(width: 210)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(DesignTokens.secondaryText)
    }
}

/// Leaf rows that observe volatile services, so their publishes
/// re-render only these rows, never the whole Settings list.
private struct SpotifyPermissionRow: View {
    @ObservedObject var media: MediaService

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(DesignTokens.secondaryText)
                    .frame(width: 20, alignment: .center)
                Text("Automation permission")
                    .foregroundStyle(.white)
                Spacer()
                Text(permissionText)
                    .foregroundStyle(DesignTokens.secondaryText)
            }
            if media.permission == .denied {
                Button("Open Automation Settings") { media.openAutomationSettings() }
            } else if media.permission == .notDetermined {
                Button("Allow control of Spotify") { media.requestPermission() }
            }
        }
        .onAppear { media.checkPermission() }
    }

    private var permissionText: String {
        switch media.permission {
        case .granted: return "Allowed"
        case .denied: return "Denied"
        case .notDetermined: return "Not asked yet"
        case .unknown: return media.spotifyRunning ? "Checking…" : "Spotify not running"
        }
    }
}

private struct ShelfStorageRow: View {
    // Not observed: only used to modal-pin the panel while the
    // confirmation alert is up.
    let appState: AppState
    @ObservedObject var shelf: FileShelfService
    @State private var confirmClear = false
    @State private var clearFailure: String?
    @State private var clearPin: UUID?

    private func releaseClearPin() {
        appState.releaseModalPin(clearPin)
        clearPin = nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 10) {
            Image(systemName: "internaldrive.fill")
                .font(.system(size: 13))
                .foregroundStyle(DesignTokens.secondaryText)
                .frame(width: 20, alignment: .center)
            Text(shelf.items.isEmpty
                 ? "Shelf is empty"
                 : "\(shelf.items.count) item\(shelf.items.count == 1 ? "" : "s") · \(shelf.totalSizeText)")
                .foregroundStyle(DesignTokens.secondaryText)
            Spacer()
            Button("Clear shelf") {
                if clearPin == nil {
                    clearPin = appState.acquireModalPin()
                }
                confirmClear = true
            }
                .disabled(shelf.items.isEmpty)
        }
        if let clearFailure {
            Text(clearFailure)
                .font(.system(size: 12))
                .foregroundStyle(.orange)
        }
        }
        // Modal-pinned so clicks in the alert can't collapse
        // the panel underneath it.
        .alert("Clear the Shelf?", isPresented: $confirmClear) {
            // Cancel is the safe default: Return and Esc both
            // cancel; clearing takes a deliberate click.
            Button("Cancel", role: .cancel) {
                releaseClearPin()
            }
            .keyboardShortcut(.defaultAction)
            Button("Clear shelf", role: .destructive) {
                let failures = shelf.clearAll()
                clearFailure = failures.first
                releaseClearPin()
            }
        } message: {
            Text("NotchDesk's copies will be deleted. Your original files are not touched.")
        }
        .onChange(of: confirmClear) { _, presented in
            if !presented { releaseClearPin() }
        }
        .onDisappear {
            releaseClearPin()
            confirmClear = false
        }
    }
}

/// Starvii settings: API key, model, chat history, privacy.
/// A leaf row observing StarviiService so key/chat publishes
/// re-render only this section, never the whole Settings list
/// (same reason as the other leaf rows — scroll smoothness).
/// The key itself is handled only through KeychainStore: it
/// lives in the Keychain (only its last four characters are
/// kept as a display hint), and the field is cleared the
/// moment it is saved (or the row goes away).
private struct StarviiSettingsRow: View {
    // Not observed: only used to modal-pin the panel while the
    // clear-history confirmation alert is up.
    let appState: AppState
    @ObservedObject var settings: SettingsStore
    @ObservedObject var starvii: StarviiService
    @State private var keyInput = ""
    @State private var showKey = false
    @FocusState private var keyFieldFocused: Bool
    @State private var replacingKey = false
    @State private var maskedKey: String?
    @State private var status: Status?
    @State private var confirmClearChats = false
    @State private var confirmRemoveKey = false
    @State private var clearChatsPin: UUID?
    @State private var removeKeyPin: UUID?
    @State private var savingKey = false
    /// Bumped on every save/remove so a slow validation of a
    /// key that has since been replaced or removed cannot
    /// overwrite the newer status with a stale verdict.
    @State private var validationGeneration = 0

    private enum Status {
        case checking
        case works
        case info(String)
        case error(String)

        var text: String {
            switch self {
            case .checking: return "Checking key…"
            case .works: return "Key works ✓"
            case .info(let message), .error(let message): return message
            }
        }

        var color: Color {
            switch self {
            case .checking, .info: return DesignTokens.secondaryText
            case .works: return .green
            case .error: return .orange
            }
        }
    }

    /// Keys contain no whitespace: strip it all, so a paste
    /// with a trailing newline or a line-wrap space still
    /// saves as the exact key.
    private var trimmedKey: String {
        keyInput.filter { !$0.isWhitespace }
    }

    /// Take keyboard focus properly: activate the app (the
    /// panel is non-activating, so without this the Edit
    /// menu's ⌘V never reaches the field) and focus after
    /// the field is in the hierarchy.
    private func focusKeyField() {
        NSApp.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            keyFieldFocused = true
        }
    }

    private func pasteKeyFromClipboard() {
        let pasted = NSPasteboard.general
            .string(forType: .string)?
            .filter { !$0.isWhitespace } ?? ""
        guard !pasted.isEmpty else {
            status = .error(
                "Nothing to paste — copy your key first, then press Paste from clipboard.")
            return
        }
        keyInput = pasted
        status = .info(
            "Pasted \(pasted.count) characters — press Save to store it.")
        focusKeyField()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if starvii.hasKey, !replacingKey {
                HStack(spacing: 10) {
                    rowIcon("key.fill")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Gemini API key")
                            .foregroundStyle(.white)
                        Text(maskedKey ?? "Saved in your Keychain")
                            .font(.system(size: 12))
                            .foregroundStyle(DesignTokens.secondaryText)
                    }
                    Spacer()
                    Button("Replace") {
                        status = nil
                        replacingKey = true
                        focusKeyField()
                    }
                    Button("Remove key", role: .destructive) {
                        if removeKeyPin == nil {
                            removeKeyPin = appState.acquireModalPin()
                        }
                        confirmRemoveKey = true
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        rowIcon("key.fill")
                        // Masked by default; the eye reveals it.
                        // Explicit focus + app activation on tap:
                        // this field lives in a non-activating
                        // panel, where a bare SecureField click
                        // never reliably took keyboard focus and
                        // ⌘V went nowhere (the Clipboard editor
                        // works because it focuses itself).
                        Group {
                            if showKey {
                                TextField("Paste your Gemini API key",
                                          text: $keyInput)
                            } else {
                                SecureField("Paste your Gemini API key",
                                            text: $keyInput)
                            }
                        }
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .focused($keyFieldFocused)
                        .onSubmit { saveKey() }
                        .onTapGesture { focusKeyField() }
                        .contextMenu {
                            Button("Paste") { pasteKeyFromClipboard() }
                        }
                        Button {
                            showKey.toggle()
                            focusKeyField()
                        } label: {
                            Image(systemName: showKey
                                  ? "eye.slash" : "eye")
                        }
                        .help(showKey ? "Hide key" : "Show key")
                        Button(savingKey ? "Checking…" : "Save") {
                            saveKey()
                        }
                        .disabled(trimmedKey.isEmpty || savingKey)
                        if replacingKey {
                            Button("Cancel") {
                                keyInput = ""
                                showKey = false
                                replacingKey = false
                            }
                        }
                    }
                    HStack(spacing: 10) {
                        // Bulletproof path: one click reads the
                        // clipboard (only on this explicit
                        // click), fills the field, and waits
                        // for Save — nothing is stored yet.
                        Button("Paste from clipboard") {
                            pasteKeyFromClipboard()
                        }
                        if !trimmedKey.isEmpty {
                            Text("•••• \(trimmedKey.count) characters — press Save")
                                .font(.system(size: 12))
                                .foregroundStyle(.green)
                        }
                        Spacer()
                    }
                    .padding(.leading, 30)
                }
            }
            if let status {
                Text(status.text)
                    .font(.system(size: 12))
                    .foregroundStyle(status.color)
            }
            if let keyURL = URL(string: "https://aistudio.google.com/apikey") {
                Link("Get a free key (Google AI Studio)", destination: keyURL)
                    .font(.system(size: 12))
            }
            divider
            HStack(spacing: 10) {
                rowIcon("sparkles")
                Text("Model").foregroundStyle(.white)
                Spacer()
                Picker("Model", selection: $settings.starviiModel) {
                    ForEach(GeminiModel.allCases) { model in
                        Text(model.label).tag(model.rawValue)
                    }
                }
                .labelsHidden()
                .frame(width: 210)
            }
            divider
            HStack(spacing: 10) {
                rowIcon("internaldrive.fill")
                Text(starvii.storageDescription)
                    .foregroundStyle(DesignTokens.secondaryText)
                Spacer()
                Button("Clear all chats") {
                    if clearChatsPin == nil {
                        clearChatsPin = appState.acquireModalPin()
                    }
                    confirmClearChats = true
                }
            }
            note("Chats and attachments you send in Starvii — including file names and metadata, resent with each follow-up — go to Google Gemini, using your API key. Large files are uploaded to Google and may remain there for up to ~48 hours. On a free key, Google may use what you send to improve its products and people may review it, so don't send anything sensitive on a free key. Your key is stored in your Mac's Keychain. Chats are stored unencrypted on this Mac.")
        }
        // Modal-pinned so clicks in the alert can't collapse
        // the panel underneath it.
        .alert("Clear all Starvii chats?", isPresented: $confirmClearChats) {
            // Cancel is the safe default: Return and Esc both
            // cancel; deleting takes a deliberate click.
            Button("Cancel", role: .cancel) {
                releaseClearChatsPin()
            }
            .keyboardShortcut(.defaultAction)
            Button("Delete", role: .destructive) {
                starvii.clearAllChats()
                releaseClearChatsPin()
            }
        } message: {
            Text("Every Starvii conversation and its attachments on this Mac will be deleted, and Google's uploaded copies will be deleted where possible — any that can't be may remain at Google for up to ~48 hours. Your Gemini API key stays in your Keychain. This cannot be undone.")
        }
        .alert("Remove Gemini API key?", isPresented: $confirmRemoveKey) {
            Button("Cancel", role: .cancel) {
                releaseRemoveKeyPin()
            }
            .keyboardShortcut(.defaultAction)
            Button("Remove key", role: .destructive) {
                removeKey()
                releaseRemoveKeyPin()
            }
        } message: {
            Text("Starvii will stop working until you add a key again. Your chats stay on this Mac and remain readable.")
        }
        .onChange(of: confirmClearChats) { _, presented in
            if !presented { releaseClearChatsPin() }
        }
        .onChange(of: confirmRemoveKey) { _, presented in
            if !presented { releaseRemoveKeyPin() }
        }
        .onAppear {
            // Settings may be opened before the Starvii tab
            // ever is: load history so the storage line is
            // honest, and re-read the key state in case it
            // changed outside this row.
            starvii.loadIfNeeded()
            starvii.refreshKeyState()
            refreshMaskedKey()
        }
        .onChange(of: starvii.hasKey) { _, _ in
            refreshMaskedKey()
        }
        .onDisappear {
            releaseClearChatsPin()
            releaseRemoveKeyPin()
            confirmClearChats = false
            confirmRemoveKey = false
            // A typed-but-unsaved key never lingers in the
            // field after leaving Settings.
            keyInput = ""
            showKey = false
        }
    }

    private func releaseClearChatsPin() {
        appState.releaseModalPin(clearChatsPin)
        clearChatsPin = nil
    }

    private func releaseRemoveKeyPin() {
        appState.releaseModalPin(removeKeyPin)
        removeKeyPin = nil
    }

    /// Cached in state rather than read in `body`: re-reading
    /// it on every render (each keystroke in the field
    /// re-renders this row) would be wasteful. The masked
    /// form is a stored hint, so this never reads the secret
    /// or prompts for the keychain password.
    private func refreshMaskedKey() {
        maskedKey = starvii.hasKey ? KeychainStore.maskedDescription() : nil
    }

    /// Validate BEFORE overwriting: a mistyped or revoked
    /// key must never replace a working one. Only a key
    /// Google accepts (or a model-not-found, which means the
    /// key authenticated but the chosen model isn't on it)
    /// is written to the Keychain. On any failure the old
    /// key — if any — is untouched and the field keeps the
    /// typed key for correction/retry.
    private func saveKey() {
        let key = trimmedKey
        guard !key.isEmpty, !savingKey else { return }
        guard KeychainStore.looksLikeKey(key) else {
            status = .error(
                KeychainStore.StoreError.implausibleKey.userMessage)
            return
        }
        savingKey = true
        validationGeneration += 1
        let generation = validationGeneration
        let model = settings.starviiModel
        let hadKey = starvii.hasKey
        status = .checking
        Task { @MainActor in
            var modelWarning: String?
            do {
                try await GeminiClient().validateKey(key, model: model)
            } catch let error as GeminiError
                where error == .modelNotFound {
                modelWarning = error.userMessage
            } catch let error as GeminiError {
                guard generation == validationGeneration else { return }
                savingKey = false
                status = .error(error.userMessage
                    + (hadKey
                       ? " Your previous key was kept."
                       : " Nothing was saved."))
                return
            } catch {
                guard generation == validationGeneration else { return }
                savingKey = false
                status = .error(
                    "The key couldn't be checked. "
                    + (hadKey
                       ? "Your previous key was kept."
                       : "Nothing was saved."))
                return
            }
            guard generation == validationGeneration else { return }
            savingKey = false
            do {
                try KeychainStore.save(key: key)
            } catch let error as KeychainStore.StoreError {
                status = .error(error.userMessage)
                return
            } catch {
                status = .error(
                    "Couldn't save the key to your Keychain. Unlock your Mac and try again.")
                return
            }
            // Saved: clear the field, drop uploaded-file URIs
            // from the old key's account, and re-warn about
            // privacy on the next send — a new key may be a
            // different Google account/tier.
            keyInput = ""
            showKey = false
            replacingKey = false
            settings.starviiPrivacyAcknowledged = false
            starvii.keyDidChange()
            refreshMaskedKey()
            status = modelWarning.map { .error($0) } ?? .works
        }
    }

    private func removeKey() {
        // Invalidate any in-flight validation first, so its
        // verdict can't resurrect a "Key works" status for a
        // key that no longer exists.
        validationGeneration += 1
        savingKey = false
        do {
            try KeychainStore.delete()
        } catch let error as KeychainStore.StoreError {
            status = .error(
                "The key couldn't be removed from your Keychain. "
                + error.userMessage)
            starvii.refreshKeyState()
            refreshMaskedKey()
            return
        } catch {
            status = .error(
                "The key couldn't be removed from your Keychain. Unlock your Mac and try again.")
            return
        }
        keyInput = ""
        replacingKey = false
        starvii.keyDidChange()
        refreshMaskedKey()
        status = .info("Key removed.")
    }

    private var divider: some View {
        Rectangle()
            .fill(Color(red: 0.17, green: 0.17, blue: 0.18))
            .frame(height: 1)
    }

    private func rowIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 13))
            .foregroundStyle(DesignTokens.secondaryText)
            .frame(width: 20, alignment: .center)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(DesignTokens.secondaryText)
    }
}

private struct UpdatesRow: View {
    @ObservedObject var updates: UpdateService
    @ObservedObject var settings: SettingsStore

    private var isChecking: Bool { updates.state == .checking }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 13))
                    .foregroundStyle(DesignTokens.secondaryText)
                    .frame(width: 20, alignment: .center)
                Toggle("Check for updates automatically",
                       isOn: $settings.updateCheckAutomatically)
                    .toggleStyle(.switch)
                    .tint(DesignTokens.spotifyGreen)
                    .foregroundStyle(.white)
                    .disabled(!updates.isConfigured)
            }
            if !updates.isConfigured {
                Text("Automatic checks are not set up yet.")
                    .font(.system(size: 12))
                    .foregroundStyle(DesignTokens.secondaryText)
            }
            Rectangle()
                .fill(Color(red: 0.17, green: 0.17, blue: 0.18))
                .frame(height: 1)
            HStack(spacing: 10) {
                Image(systemName: "info.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(DesignTokens.secondaryText)
                    .frame(width: 20, alignment: .center)
                Text("Version \(updates.appVersionDisplay)")
                    .foregroundStyle(DesignTokens.secondaryText)
                Spacer()
                Button(checkButtonTitle) { updates.checkNow() }
                    .disabled(!updates.isConfigured || isChecking)
            }
            // The service's own plain-language state — this
            // line was computed but never rendered, so Settings
            // showed a version and a button and nothing about
            // whether an update existed, a check had failed,
            // or updates were not set up at all.
            Text(updates.stateText)
                .font(.system(size: 12))
                .foregroundStyle(stateIsFailure
                                 ? Color.orange
                                 : DesignTokens.secondaryText)
            if case .updateAvailable(let available, _) = updates.state {
                HStack(spacing: 10) {
                    Button("Install update") {
                        updates.installAvailableUpdate()
                    }
                    Button("Not now") {
                        updates.dismissAvailableUpdate()
                    }
                    if let notes = available.releaseNotesURL {
                        Link("What's new", destination: notes)
                    }
                    Spacer()
                }
            }
            // Background-check failure record, when the state
            // itself is not already the failure (stateText
            // covers that case; showing both duplicated it).
            if let error = updates.lastCheckError, !stateIsFailure {
                Text("Last check failed: \(error)")
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
            }
        }
    }

    private var checkButtonTitle: String {
        if !updates.isConfigured { return "Not set up yet" }
        return isChecking ? "Checking…" : "Check now"
    }

    private var stateIsFailure: Bool {
        if case .failed = updates.state { return true }
        return false
    }
}
