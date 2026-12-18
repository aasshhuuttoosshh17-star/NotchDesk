import AppKit
import NotchDeskCore
import SwiftUI
import UniformTypeIdentifiers

/// Detailed settings, organised by feature in tab order. Used both
/// as the panel's Settings tab (scrolls inside the fixed height)
/// and as the SwiftUI Settings scene window.
struct SettingsPanelView: View {
    // NOTE: media/updates/shelf are deliberately NOT observed here.
    // Observing MediaService re-rendered the whole Settings list on
    // every 1s Spotify poll (visible scroll jank); only the small
    // leaf rows observe volatile services now (see below).
    @ObservedObject var appState: AppState
    @ObservedObject var settings: SettingsStore
    @State private var confirmDeleteAll = false
    @State private var recording: HotkeyManager.Action?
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
        PanelScroll(height: appState.panelState == .expanded ? nil : 640) {
            // Lazy: ~11 sections of switches/pickers; only the
            // visible ones are built, so scrolling stays smooth
            // inside the fixed-height panel.
            LazyVStack(alignment: .leading, spacing: 14) {
                general
                panel
                clockWeather
                spotifyLyrics
                home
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
        .frame(width: appState.panelState == .expanded ? nil : 560)
        .preferredColorScheme(.dark)
        // Solid background only in the standalone Settings window;
        // in the panel the Liquid Glass background is already there
        // and a translucent layer over it costs compositing per
        // scroll frame.
        .background(appState.panelState == .expanded ? Color.clear : Color.black)
        // Modal-pinned so clicks in the alert can't collapse
        // the panel underneath it.
        .alert("Delete all NotchDesk data?", isPresented: $confirmDeleteAll) {
            Button("Delete everything", role: .destructive) {
                appState.deleteAllData()
                appState.modalPinned = false
            }
            Button("Cancel", role: .cancel) {
                appState.modalPinned = false
            }
        } message: {
            Text("Saved clipboard text, shelf files, cached weather and settings on this Mac will be deleted. This cannot be undone.")
        }
        .onChange(of: confirmDeleteAll) { _, presented in
            if !presented { appState.modalPinned = false }
        }
        .onDisappear { stopRecording() }
        .onChange(of: appState.panelState) { _, newState in
            if newState != .expanded { stopRecording() }
        }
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
            note("Weather uses your approximate location (Open-Meteo). If location is denied, it falls back to IP-based location. Nothing is stored except the last reading.")
        }
    }

    private var spotifyLyrics: some View {
        section("Spotify & lyrics", icon: "music.note") {
            toggle("photo.fill", "Show album artwork", $settings.showArtwork)
            divider
            toggle("text.quote", "Show live lyrics on Home", $settings.showLyrics)
            divider
            picker("arrow.clockwise", "Refresh interval", selection: $settings.spotifyPollSeconds,
                   options: [(1, "Every second"), (2, "Every 2 seconds"), (5, "Every 5 seconds")])
            divider
            SpotifyPermissionRow(media: appState.media)
            note("NotchDesk controls Spotify locally with Apple Events. No Spotify account, no network, no Premium needed. Lyrics come from LRCLIB.")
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
                            moveLauncherApp(from: index, by: -1)
                        } label: {
                            Image(systemName: "chevron.up")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(DesignTokens.secondaryText)
                        .disabled(index == 0)
                        .help("Move up")
                        Button {
                            moveLauncherApp(from: index, by: 1)
                        } label: {
                            Image(systemName: "chevron.down")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(DesignTokens.secondaryText)
                        .disabled(index == settings.launcherApps.count - 1)
                        .help("Move down")
                        Button {
                            settings.launcherApps.remove(at: index)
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

    private func moveLauncherApp(from index: Int, by offset: Int) {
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
        // The notch panel sits at status-bar level; the picker
        // must come up above it, and clicks in the picker must
        // not collapse the panel underneath it.
        panel.level = NSWindow.Level(
            rawValue: NSWindow.Level.statusBar.rawValue + 1)
        NSApp.activate(ignoringOtherApps: true)
        appState.modalPinned = true
        defer { appState.modalPinned = false }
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
                Button("Clear unpinned") { appState.clips.clearUnpinned() }
            }
            note("Text is saved only when you type or paste it into the Clipboard tab and press Save (\(settings.saveClipShortcut.description) opens the input). NotchDesk never watches your clipboard.")
        }
    }

    private var shelf: some View {
        section("Shelf", icon: "tray.fill") {
            ShelfStorageRow(appState: appState, shelf: appState.shelf)
            note("Files dropped on the Shelf are copied into NotchDesk, so they stay put even if the original moves. Drag them back out into any app.")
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
            note("Everything is stored only on this Mac. No account, no analytics, nothing uploaded. Album artwork comes from Spotify's image CDN; weather from Open-Meteo; lyrics from LRCLIB — each request contains only what's needed (approximate location, or song title/artist).")
            HStack(spacing: 10) {
                Button("Reset settings") { appState.resetSettings() }
                Spacer()
                Button("Delete all data", role: .destructive) {
                appState.modalPinned = true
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
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        recording = nil
    }

    private func recordNextKey(for action: HotkeyManager.Action) {
        // Starting a new recording removes the previous
        // monitor first — never two live recorders.
        stopRecording()
        hotkeyMessage = nil
        recording = action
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

    private func section<Content: View>(_ title: String, icon: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DesignTokens.spotifyGreen)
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

    var body: some View {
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
                appState.modalPinned = true
                confirmClear = true
            }
                .disabled(shelf.items.isEmpty)
        }
        // Modal-pinned so clicks in the alert can't collapse
        // the panel underneath it.
        .alert("Clear the Shelf?", isPresented: $confirmClear) {
            Button("Clear shelf", role: .destructive) {
                shelf.clearAll()
                appState.modalPinned = false
            }
            Button("Cancel", role: .cancel) {
                appState.modalPinned = false
            }
        } message: {
            Text("NotchDesk's copies will be deleted. Your original files are not touched.")
        }
        .onChange(of: confirmClear) { _, presented in
            if !presented { appState.modalPinned = false }
        }
        .onDisappear {
            if confirmClear { appState.modalPinned = false }
        }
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
