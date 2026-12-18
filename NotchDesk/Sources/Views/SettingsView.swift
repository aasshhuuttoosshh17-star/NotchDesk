import AppKit
import NotchDeskCore
import SwiftUI

/// Detailed settings. Used both as the panel's Settings tab and as the
/// SwiftUI Settings scene window.
struct SettingsPanelView: View {
    // NOTE: media/updates are deliberately NOT observed here.
    // Observing MediaService re-rendered the whole Settings list on
    // every 1s Spotify poll (visible scroll jank); only the small
    // permission/updates rows observe them now (see below).
    @ObservedObject var appState: AppState
    @ObservedObject var settings: SettingsStore
    @State private var confirmDeleteAll = false
    @State private var recording: HotkeyManager.Action?

    init(appState: AppState) {
        self.appState = appState
        self.settings = appState.settings
    }

    var body: some View {
        // In the panel, fills the fixed height and scrolls inside
        // it; the standalone Settings window gets its own height.
        PanelScroll(height: appState.panelState == .expanded ? nil : 640) {
            VStack(alignment: .leading, spacing: 18) {
                general
                appearance
                clock
                spotify
                clips
                stats
                hotkeys
                updatesSection
                privacy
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
        .alert("Delete all NotchDesk data?", isPresented: $confirmDeleteAll) {
            Button("Delete everything", role: .destructive) { appState.deleteAllData() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saved clipboard text, shelf files and settings on this Mac will be deleted. This cannot be undone.")
        }
    }

    // MARK: Sections

    private var general: some View {
        section("General") {
            toggle("Show in menu bar", $settings.showInMenuBar)
            toggle("Launch at login", $settings.launchAtLogin)
            toggle("Show time + Spotify when hovering the notch", $settings.hoverExpand)
            toggle("Close when clicking outside", $settings.collapseOnOutsideClick)
            picker("Panel width", selection: $settings.panelWidth,
                   options: [(540, "Compact · 540"), (560, "Regular · 560"), (600, "Wide · 600")])
        }
    }

    private var appearance: some View {
        section("Appearance") {
            picker("Panel style", selection: $settings.appearance,
                   options: [("glass", "Dark Liquid Glass"), ("black", "Solid black")])
            toggle("Reduce motion", $settings.reduceMotion)
            note("The whole app is dark. The collapsed pill is solid black so it blends with the camera notch.")
        }
    }

    private var clock: some View {
        section("Clock") {
            picker("Time format", selection: $settings.clockFormat,
                   options: [("auto", "Automatic (locale)"), ("12", "12-hour"), ("24", "24-hour")])
            toggle("Show date", $settings.showDate)
            toggle("Show weather on hover", $settings.showWeather)
            note("Weather uses your approximate location (Open-Meteo). If location is denied, it falls back to IP-based location. Nothing is stored except the last reading.")
        }
    }

    private var spotify: some View {
        section("Spotify") {
            toggle("Show album artwork", $settings.showArtwork)
            toggle("Show live lyrics on Home", $settings.showLyrics)
            picker("Refresh interval", selection: $settings.spotifyPollSeconds,
                   options: [(1, "Every second"), (2, "Every 2 seconds"), (5, "Every 5 seconds")])
            SpotifyPermissionRow(media: appState.media)
            note("NotchDesk controls Spotify locally with Apple Events. No Spotify account, no network, no Premium needed.")
        }
    }

    private var clips: some View {
        section("Clipboard") {
            picker("Clicking saved text", selection: $settings.clipClickAction,
                   options: [("copy", "Copies it"), ("paste", "Pastes into previous app")])
            toggle("Close panel after copying", $settings.collapseAfterCopy)
            picker("Keep at most", selection: $settings.clipMaxItems,
                   options: [(50, "50 texts"), (200, "200 texts"), (500, "500 texts")])
            HStack {
                Text(appState.clips.storageDescription)
                    .foregroundStyle(DesignTokens.secondaryText)
                Spacer()
                Button("Clear unpinned") { appState.clips.clearUnpinned() }
            }
            note("Text is saved only when you type or paste it into the Clipboard tab and press Save (\(settings.saveClipShortcut.description) opens the input). NotchDesk never watches your clipboard.")
        }
    }

    private var stats: some View {
        section("System stats") {
            picker("Refresh interval", selection: $settings.statsRefreshSeconds,
                   options: [(1, "Every second"), (2, "Every 2 seconds"), (5, "Every 5 seconds")])
            toggle("Show per-core CPU", $settings.showPerCore)
        }
    }

    private var hotkeys: some View {
        section("Hotkeys") {
            ForEach(HotkeyManager.Action.allCases, id: \.self) { action in
                HStack {
                    Text(action.title).foregroundStyle(.white)
                    Spacer()
                    Button(recording == action
                           ? "Press keys…"
                           : (appState.hotkeyManager?.shortcut(for: action).description ?? "")) {
                        recording = action
                        recordNextKey(for: action)
                    }
                    .buttonStyle(.bordered)
                }
            }
            ForEach(appState.hotkeyConflictLines, id: \.self) { line in
                Text(line)
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
            }
        }
    }

    private var updatesSection: some View {
        section("Updates") {
            toggle("Check for updates automatically", $settings.updateCheckAutomatically)
            UpdatesRow(updates: appState.updates)
        }
    }

    private var privacy: some View {
        section("Privacy & data") {
            note("Everything is stored only on this Mac. No account, no analytics, nothing uploaded. Album artwork comes from Spotify's image CDN; weather from Open-Meteo; lyrics from LRCLIB — each request contains only what's needed (approximate location, or song title/artist).")
            HStack {
                Button("Reset settings") { settings.resetToDefaults(); appState.applySettings() }
                Spacer()
                Button("Delete all data", role: .destructive) { confirmDeleteAll = true }
            }
            Button("Quit NotchDesk") { NSApp.terminate(nil) }
        }
    }

    // MARK: Hotkey recording

    private func recordNextKey(for action: HotkeyManager.Action) {
        var monitor: Any?
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if let monitor { NSEvent.removeMonitor(monitor) }
            recording = nil
            if event.keyCode == 53 { return nil } // Esc cancels
            let flags = event.modifierFlags
            guard let key = HotkeyManager.keyName(
                forKeyCode: UInt32(event.keyCode),
                characters: event.charactersIgnoringModifiers) else { return nil }
            let shortcut = HotkeyConflict.Shortcut(
                command: flags.contains(.command),
                option: flags.contains(.option),
                control: flags.contains(.control),
                shift: flags.contains(.shift),
                key: key)
            guard shortcut.command || shortcut.option || shortcut.control else { return nil }
            if appState.hotkeyManager?.rebind(action: action, to: shortcut) == false {
                appState.refreshHotkeyConflicts()
            } else {
                appState.refreshHotkeyConflicts()
            }
            return nil
        }
    }

    // MARK: Pieces

    private func section<Content: View>(_ title: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(DesignTokens.tertiaryText)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func toggle(_ label: String, _ binding: Binding<Bool>) -> some View {
        Toggle(label, isOn: binding)
            .toggleStyle(.switch)
            .foregroundStyle(.white)
    }

    private func picker<T: Hashable>(_ label: String, selection: Binding<T>,
                                     options: [(T, String)]) -> some View {
        HStack {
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

/// Leaf rows that observe volatile services, so their 1s publishes
/// re-render only these rows, never the whole Settings list.
private struct SpotifyPermissionRow: View {
    @ObservedObject var media: MediaService

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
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

private struct UpdatesRow: View {
    @ObservedObject var updates: UpdateService

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Version \(updates.appVersionDisplay)")
                    .foregroundStyle(DesignTokens.secondaryText)
                Spacer()
                Button("Check now") { updates.checkNow() }
            }
            if let last = updates.lastCheckAt {
                Text("Last checked \(last.formatted(date: .abbreviated, time: .shortened)).")
                    .font(.system(size: 12))
                    .foregroundStyle(DesignTokens.secondaryText)
            }
            if let error = updates.lastCheckError {
                Text(error).font(.system(size: 12)).foregroundStyle(.orange)
            }
        }
    }
}
