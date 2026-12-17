import AppKit
import IOKit.pwr_mgt
import SwiftUI
import UniformTypeIdentifiers
import NotchDeskCore

/// Keep-awake control: a real NoIdleSleep power assertion via
/// IOKit — the sanctioned API. While on, the Mac will not idle-sleep.
/// The assertion is released when toggled off or when this object dies.
/// @unchecked Sendable: state is written on the main
/// queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class KeepAwakeController: ObservableObject, @unchecked Sendable {
    @Published private(set) var isKeepingAwake = false
    /// Why the last attempt failed, if it did — surfaced in the
    /// Music panel (a silent snap-back looks like a broken
    /// toggle). Cleared on success and on turning off.
    @Published private(set) var lastError: String?
    private var assertionID: IOPMAssertionID = 0

    func setKeepingAwake(_ on: Bool) {
        if on {
            guard assertionID == 0 else { return }
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypeNoIdleSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "NotchDesk — keep awake" as CFString, &id)
            if result == kIOReturnSuccess {
                assertionID = id
                isKeepingAwake = true
                lastError = nil
            } else {
                lastError = "Keep awake couldn't be turned on — macOS refused the power assertion."
            }
        } else {
            if assertionID != 0 { IOPMAssertionRelease(assertionID); assertionID = 0 }
            isKeepingAwake = false
            lastError = nil
        }
    }

    deinit { if assertionID != 0 { IOPMAssertionRelease(assertionID) } }
}

// MARK: - System Monitoring

struct MonitoringPanelView: View {
    @ObservedObject var appState: AppState
    /// Observed directly: AppState does not forward the metrics
    /// service's objectWillChange, so without this the numbers
    /// froze at whatever the first sample showed (class,
    /// found fixing).
    @ObservedObject var metrics: SystemMetricsService

    init(appState: AppState) {
        self.appState = appState
        self._metrics = ObservedObject(wrappedValue: appState.metrics)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader(title: "System")
            let m = metrics.metrics
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                metricRow(label: "CPU", value: m.cpuPercent.map { String(format: "%.0f%%", $0) })
                metricRow(label: "Memory", value: zip2(m.memoryUsedGB, m.memoryTotalGB).map { String(format: "%.1f / %.1f GB", $0, $1) })
                metricRow(label: "Battery", value: m.batteryPercent.map { "\(Int($0))%\((m.batteryCharging ?? false) ? " · charging" : "")" })
                metricRow(label: "Disk free", value: zip2(m.diskFreeGB, m.diskTotalGB).map { String(format: "%.0f / %.0f GB", $0, $1) })
                // Network was declared in Metrics but never
                // populated or shown — absent rather than n/a.
                metricRow(label: "Network ↓", value: m.networkDownKBps.map(Self.formatRate))
                metricRow(label: "Network ↑", value: m.networkUpKBps.map(Self.formatRate))
                metricRow(label: "GPU", value: m.gpuName)
            }
            .padding(.horizontal, 16)
            // MetricsRefreshSeconds existed with no UI.
            HStack {
                Text("Refresh every").foregroundStyle(.secondary)
                Picker("Refresh every", selection: Binding(
                    get: { appState.settings.metricsRefreshSeconds },
                    set: { seconds in
                        appState.settings.metricsRefreshSeconds = seconds
                        appState.settings.save()
                        appState.metrics.start(refreshSeconds: seconds)
                    })) {
                    Text("1s").tag(1)
                    Text("2s").tag(2)
                    Text("5s").tag(5)
                    Text("10s").tag(10)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 220)
            }
            .padding(.horizontal, 16)
            Text("Temperature and fan speed are not shown: Apple provides no sanctioned API for them, and NotchDesk never shows fake numbers.")
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 16)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { appState.metrics.start(refreshSeconds: appState.settings.metricsRefreshSeconds) }
        .onDisappear { appState.metrics.stop() }
    }

    private func zip2(_ a: Double?, _ b: Double?) -> (Double, Double)? {
        guard let a, let b else { return nil }
        return (a, b)
    }

    /// KB/s under 1 MB/s, MB/s above (same 1000-byte base the
    /// service computes in).
    static func formatRate(_ kbps: Double) -> String {
        if kbps >= 1000 {
            return String(format: "%.1f MB/s", kbps / 1000)
        }
        return String(format: "%.0f KB/s", kbps)
    }

    @ViewBuilder
    private func metricRow(label: String, value: String?) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value ?? "n/a").monospacedDigit()
        }
    }
}

// MARK: - Quick Settings + F10 Music Controls

struct MusicPanelView: View {
    @ObservedObject var appState: AppState
    /// Observed directly (class, found fixing):
    /// AppState does not forward the media service's
    /// objectWillChange, so track updates never re-rendered.
    @ObservedObject var media: MediaService
    // Keep Awake lives on AppState: this view used to own the
    // controller as a @StateObject, so leaving the Music panel destroyed
    // it and silently released the power assertion.

    init(appState: AppState) {
        self.appState = appState
        self._media = ObservedObject(wrappedValue: appState.media)
    }

    private func openSystemSettingsPane(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelHeader(title: "Music")
            if let track = media.current {
                HStack(alignment: .top, spacing: 12) {
                    // Artwork: the player's own cover when
                    // it exposes one; a plain placeholder tile
                    // otherwise — never a wrong cover.
                    Group {
                        if let artwork = media.artwork {
                            Image(nsImage: artwork)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            ZStack {
                                Color.secondary.opacity(0.15)
                                Image(systemName: "music.note")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(track.title).font(.headline).lineLimit(1)
                        Text(track.artist).foregroundStyle(.secondary).lineLimit(1)
                        if let album = track.album { Text(album).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    }
                }.padding(.horizontal, 16)
                // Progress: sampled position interpolated
                // once a second while playing; static when paused.
                if let duration = track.durationSeconds, duration > 0,
                   track.positionSeconds != nil {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let position = MediaService.interpolatedPosition(
                            position: track.positionSeconds, sampledAt: track.sampledAt,
                            isPlaying: track.isPlaying, duration: duration,
                            now: context.date) ?? 0
                        VStack(spacing: 2) {
                            ProgressView(value: position, total: duration)
                            HStack {
                                Text(Self.formatTime(position))
                                Spacer()
                                Text(Self.formatTime(duration))
                            }
                            .font(.caption2).monospacedDigit()
                            .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                HStack(spacing: 20) {
                    Button { media.previous() } label: { Image(systemName: "backward.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Previous track")
                    Button { media.togglePlayPause() } label: {
                        Image(systemName: track.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title2)
                    }.buttonStyle(.plain).accessibilityLabel(track.isPlaying ? "Pause" : "Play")
                    Button { media.next() } label: { Image(systemName: "forward.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Next track")
                }.padding(.horizontal, 16)
            } else {
                // Play works from nothing — it starts
                // Apple Music (or Spotify) and resumes its
                // last track. The old panel only told the user
                // to go start a player themselves, and the
                // service silently returned.
                VStack(spacing: 8) {
                    ContentUnavailableView("Nothing playing", systemImage: "music.note",
                                           description: Text("Press Play to start Apple Music or Spotify, or open one and pick something."))
                    Button {
                        media.startPlayback()
                    } label: {
                        Label(media.isStartingPlayback ? "Starting…" : "Play",
                              systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(media.isStartingPlayback)
                    .accessibilityLabel("Play")
                }
                .frame(maxWidth: .infinity)
            }
            // A failed command says why, here — never a
            // button that silently does nothing.
            if let mediaError = media.lastError {
                Label(mediaError, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.red)
                    .padding(.horizontal, 16)
            }
            Divider().padding(.horizontal, 16)
            Text("Quick Settings").font(.headline).padding(.horizontal, 16)
            // Quick Settings: real controls
            // where Apple allows them (keep-awake via a power
            // assertion, output volume via CoreAudio) and
            // labelled shortcuts into the exact System Settings
            // pane everywhere else, never a fake control. The old
            // version was three Labels with no buttons — text
            // pretending to be a feature.
            VStack(alignment: .leading, spacing: 8) {
                // Volume is a REAL control now — CoreAudio
                // exposes the default output device's volume as a
                // scalar, no permission needed (VolumeService).
                // Mute is the same device's mute property. The
                // slider is disabled until a device with a volume
                // property has been read, so it never shows a fake
                // 0% — and a failed set leaves the shown value
                // alone (the service keeps the last good value).
                HStack(spacing: 8) {
                    Button { appState.volume.setMuted(!appState.volume.isMuted) } label: {
                        Image(systemName: appState.volume.isMuted ? "speaker.slash.fill" : "speaker.wave.2")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(appState.volume.isMuted ? "Unmute output volume" : "Mute output volume")
                    .disabled(!appState.volume.isAvailable)
                    Slider(value: Binding(
                        get: { appState.volume.volume },
                        set: { appState.volume.setVolume($0) }
                    ), in: 0...1)
                    .accessibilityLabel("Output volume")
                    .disabled(!appState.volume.isAvailable)
                    // No fake "0%" while the device has no
                    // volume to report — the service starts at
                    // volume 0 / unavailable.
                    Text(appState.volume.isAvailable ? "\(Int(appState.volume.volume * 100))%" : "—")
                        .font(.caption).monospacedDigit()
                        .frame(width: 36, alignment: .trailing)
                }
                if let volumeError = appState.volume.lastError {
                    Text(volumeError).font(.caption).foregroundStyle(.red)
                }
                Button { openSystemSettingsPane("com.apple.preference.displays") } label: {
                    Label("Brightness — open Display settings", systemImage: "sun.max")
                }.buttonStyle(.plain)
                // The microphone row used to open the same
                // generic Sound pane as Volume. The `?input` anchor
                // is the Sound pane's own anchor name (System
                // Settings lists "input" among the Sound pane's
                // anchors), and the URL scheme accepts `?anchor`
                // For other panes — so this should land on the
                // input tab. The anchor form is undocumented, so if
                // A macOS version ignores it the Sound pane still
                // opens on its default tab: Mac check.
                Button { openSystemSettingsPane("com.apple.preference.sound?input") } label: {
                    Label("Microphone — open Sound input settings", systemImage: "mic")
                }.buttonStyle(.plain)
                Button { openSystemSettingsPane("com.apple.preference.bluetooth") } label: {
                    Label("Bluetooth — open Bluetooth settings", systemImage: "bluetooth")
                }.buttonStyle(.plain)
                Toggle(isOn: Binding(
                    get: { appState.keepAwake.isKeepingAwake },
                    set: { appState.keepAwake.setKeepingAwake($0) }
                )) {
                    Label("Keep awake — prevent idle sleep", systemImage: "moon.zzz")
                }
                if let keepError = appState.keepAwake.lastError {
                    Text(keepError).font(.caption).foregroundStyle(.red)
                }
                Text("Volume and Keep awake work directly. Brightness, microphone and Bluetooth open the matching System Settings pane — macOS does not let a menu-bar app control them directly, and NotchDesk never pretends otherwise.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { media.refresh(); appState.volume.refresh() }
    }

    static func formatTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Window Management

struct WindowsPanelView: View {
    @ObservedObject var appState: AppState
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelHeader(title: "Windows")
            if !appState.windows.accessibilityGranted {
                Label("Accessibility is off — window switching works at app level only. Turn it on in Privacy Centre to move and snap windows.", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .padding(.horizontal, 16)
            }
            HStack(spacing: 8) {
                ForEach(WindowService.Snap.allCases, id: \.self) { snap in
                    Button(snap.displayName) { appState.windows.snapFrontmost(to: snap) }
                        .buttonStyle(.bordered)
                        // Snap needs Accessibility — disabled
                        // and explained by the banner above, never
                        // enabled buttons that silently do nothing.
                        .disabled(!appState.windows.accessibilityGranted)
                }
            }.padding(.horizontal, 16)
            if appState.windows.windows.isEmpty {
                ContentUnavailableView("No windows", systemImage: "macwindow",
                                       description: Text("Open some apps and they will appear here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(appState.windows.windows) { win in
                    Button { appState.windows.focus(win) } label: {
                        HStack(spacing: 8) {
                            // App icon, not a window thumbnail —
                            // V1 has no ScreenCaptureKit previews
                            // (scope decision recorded).
                            if let icon = appIcon(for: win.appBundleID) {
                                Image(nsImage: icon).resizable().frame(width: 20, height: 20)
                            }
                            VStack(alignment: .leading) {
                                Text(win.title.isEmpty ? win.appName : win.title).lineLimit(1)
                                Text(win.appName).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }.buttonStyle(.plain)
                }.listStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { appState.windows.refresh() }
    }

    private func appIcon(for bundleID: String) -> NSImage? {
        guard !bundleID.isEmpty,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}

// MARK: - File Shelf

struct ShelfPanelView: View {
    @ObservedObject var appState: AppState
    @State private var dropError: String?
    /// Shown when Reveal finds the staged file gone.
    @State private var revealMessage: String?
    /// Clear shelf is destructive (rule 21) — it
    /// removes every staged reference at once.
    @State private var showClearShelfConfirm = false

    private func addFiles(_ urls: [URL]) {
        dropError = nil
        var rejected = 0
        for url in urls {
            let ok = appState.shelf.add(url: url, maxBytes: appState.settings.shelfMaxBytes,
                                        expiryDays: appState.settings.shelfExpiryDays)
            if !ok { rejected += 1 }
        }
        if rejected > 0 {
            // The service records the real reason per file in
            // `lastAddError` (folder / unreadable / too large /
            // couldn't save) — show it, never a blanket "too large".
            let reason = appState.shelf.lastAddError
                ?? "\(rejected) file(s) couldn’t be added."
            dropError = rejected > 1 ? "\(rejected) files rejected — \(reason)" : reason
        }
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "Add to shelf"
        if panel.runModal() == .OK {
            addFiles(panel.urls)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelHeader(title: "File Shelf")
            HStack {
                Button("Add files…") { pickFiles() }.buttonStyle(.bordered)
                if let error = dropError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }.padding(.horizontal, 16)
            ServiceErrorBanner(loadFailed: appState.shelf.loadFailed,
                               loadMessage: "Couldn’t load the shelf. Your files themselves are untouched.",
                               saveError: appState.shelf.saveError) { appState.shelf.reload() }
            // Rows that could not be read are counted, not
            // silently dropped — the row stays in the database
            // and the panel says how many are unreadable.
            if appState.shelf.droppedRows > 0 {
                Text("\(appState.shelf.droppedRows) staged \(appState.shelf.droppedRows == 1 ? "file" : "files") couldn’t be read and isn’t shown. The files themselves are untouched.")
                    .font(.caption).foregroundStyle(.orange)
                    .padding(.horizontal, 16)
            }
            if appState.shelf.files.isEmpty {
                ContentUnavailableView("Shelf is empty", systemImage: "tray",
                                       description: Text("Drag files here to stage them. They are referenced, not copied. Files expire after \(appState.settings.shelfExpiryDays) days unless pinned."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(appState.shelf.files) { file in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(file.name).lineLimit(1)
                            // "512000 KB" reads as a bug —
                            // human units (500 MB) like the Finder.
                            Text(ByteCountFormatter.string(fromByteCount: file.sizeBytes, countStyle: .file))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        // The pin control the empty-state
                        // copy promises ("unless pinned").
                        Button {
                            appState.shelf.setPinned(file, pinned: !file.pinned)
                        } label: {
                            Image(systemName: file.pinned ? "pin.fill" : "pin")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(file.pinned ? "Unpin \(file.name)" : "Pin \(file.name)")
                        Button("Reveal") {
                            if !appState.shelf.revealInFinder(file) {
                                revealMessage = "“\(file.name)” was moved or deleted — it is still listed here in case it comes back."
                            } else {
                                revealMessage = nil
                            }
                        }.buttonStyle(.bordered)
                        Button(role: .destructive) { appState.shelf.remove(file) } label: {
                            Image(systemName: "trash")
                        }.buttonStyle(.plain).accessibilityLabel("Remove from shelf")
                    }
                }.listStyle(.plain)
            }
            if let revealMessage {
                Text(revealMessage).font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            if !appState.shelf.files.isEmpty {
                Button("Clear shelf") { showClearShelfConfirm = true }
                    .buttonStyle(.bordered)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                    .confirmationDialog("Clear the shelf?", isPresented: $showClearShelfConfirm) {
                        Button("Clear shelf", role: .destructive) { appState.shelf.clear() }
                    } message: {
                        Text("All \(appState.shelf.files.count) staged files are removed from the shelf. The files themselves are not deleted.")
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Drag-and-drop (the old view had no.onDrop, no file
        // picker and no call site for FileShelfService.add, so a user
        // could not add a file to the shelf from the UI at all).
        .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
            var handled = false
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async { self.addFiles([url]) }
                }
                handled = true
            }
            return handled
        }
    }
}

// MARK: - Dev tools

/// One header row in the API builder. A struct with its own id so rows
/// can be added / removed without index bookkeeping in the view.
private struct ApiHeaderRow: Identifiable {
    let id = UUID()
    var key = ""
    var value = ""
}

/// Developer Mode: a dashboard (pinned projects, local Git
/// repos, read-only snippets) and the 9-mode toolkit — JSON, Base64,
/// URL, UUID, regex tester, JWT viewer, hash generator, text diff and
/// an API request builder.
/// Content surfaces use standard materials, never glass-on-glass
/// this panel is content, so no `.notchGlass` here; the
/// Glass lives on the panel shell only.
/// Every tool is real: buttons that cannot do anything yet are disabled
/// instead of pretending, failures show a plain error message, and
/// empty states use ContentUnavailableView. Nothing here fakes a result:
/// The API tool really sends the request and shows the real status code
/// or the real network error. All nine tools are included.
struct DevToolsPanelView: View {
    @ObservedObject var appState: AppState

    /// Observed directly, not through AppState, so the view
    /// refreshes when snippets or the repo scan change.
    @ObservedObject private var snippets: SnippetsService
    @ObservedObject private var devMode: DevModeService

    init(appState: AppState) {
        self.appState = appState
        _snippets = ObservedObject(wrappedValue: appState.snippets)
        _devMode = ObservedObject(wrappedValue: appState.devMode)
    }

    /// Dashboard (projects, repos, snippets) or the toolkit.
    private enum Section: String, CaseIterable {
        case dashboard = "Dashboard", tools = "Tools"
    }

    @State private var section: Section = .dashboard
    /// The reason a pin did not happen (duplicate, 50-pin
    /// cap) — shown under the Projects list instead of silence.
    @State private var pinMessage: String?

    // MARK: Shared input / output (JSON, Base64, URL, UUID, JWT, Hash)

    @State private var mode: Mode = .json
    @State private var input = ""
    @State private var output = ""
    @State private var errorMessage: String?

    // MARK: Regex

    @State private var regexPattern = ""
    @State private var regexTestText = ""
    @State private var regexMatches: [DevToolsExtended.RegexMatch] = []
    @State private var regexTruncated = false
    @State private var regexTested = false
    /// The match runs off the main thread — a
    /// pathological pattern must never freeze the panel.
    @State private var regexTesting = false

    // MARK: Hash

    @State private var hashAlgorithm: DevToolsExtended.HashAlgorithm = .sha256

    // MARK: Diff

    @State private var diffOld = ""
    @State private var diffNew = ""
    @State private var diffLines: [DevToolsExtended.DiffLine] = []
    @State private var diffComputed = false

    // MARK: API builder

    @State private var apiMethod: DevToolsExtended.HTTPMethod = .get
    @State private var apiURL = ""
    @State private var apiHeaders: [ApiHeaderRow] = [ApiHeaderRow()]
    @State private var apiBody = ""
    @State private var apiStatus: String?
    @State private var apiResponseBody = ""
    @State private var apiError: String?
    @State private var apiSending = false
    /// The in-flight send, so a new send (or Cancel)
    /// Cancels it instead of letting two requests race and the
    /// slower one overwrite the faster one's response.
    @State private var apiTask: Task<Void, Never>?
    /// Bumped on every send and every cancel — a task
    /// whose generation is stale must not touch the UI, so only
    /// the latest task ever clears apiSending or shows a result.
    @State private var apiGeneration = 0
    /// POST/PUT/DELETE can change server state — the
    /// user confirms before one is sent.
    @State private var showMutatingConfirm = false

    // MARK: Smart Detection

    // (fixed in): AppState now forwards the
    // Clipboard service's objectWillChange, so this view refreshes
    // when the clipboard changes without a local tick counter.

    enum Mode: String, CaseIterable {
        case json = "JSON", base64 = "B64", url = "URL", uuid = "UUID",
             regex = "Regex", jwt = "JWT", hash = "Hash", diff = "Diff", api = "API"

    }

    // MARK: Smart Detection helpers

    /// latest non-empty clipboard text, or nil when there is none.
    /// `clipboard.items` is newest-first (ClipboardService inserts at 0).
    private var latestClipboardText: String? {
        return appState.clipboard.items.compactMap(\.text)
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private var smartSuggestion: DevToolsExtended.SmartSuggestion? {
        guard let text = latestClipboardText else { return nil }
        return DevToolsExtended.suggestTool(for: text)
    }

    private func mode(for kind: DevToolsExtended.DetectedContent) -> Mode {
        switch kind {
        case .json: return .json
        case .base64: return .base64
        case .url: return .url
        case .jwt: return .jwt
        case .uuid: return .uuid
        }
    }

    /// Hide the banner once its suggestion has been applied, so it does
    /// not keep offering a tool the user is already in with that text.
    private var showSmartBanner: Bool {
        guard let suggestion = smartSuggestion, let text = latestClipboardText else { return false }
        let sameText = input.trimmingCharacters(in: .whitespacesAndNewlines)
            == text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !(sameText && mode == mode(for: suggestion.kind))
    }

    // MARK: Shared helpers

    private var inputIsEmpty: Bool {
        input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func clearResult() {
        output = ""
        errorMessage = nil
    }

    private func copyOutput() {
        guard !output.isEmpty else { return }
        copyText(output)
    }

    private func prettyJSONString(from object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.prettyPrinted, .sortedKeys]),
              let string = String(data: data, encoding: .utf8) else { return "\(object)" }
        return string
    }

    // MARK: Body

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                PanelHeader(title: "Dev Tools")
                Picker("Section", selection: $section) {
                    ForEach(Section.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                if section == .dashboard {
                    dashboardContent
                } else {
                    toolsContent
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: mode) { _, _ in
            // A stale result from the previous tool must never be shown
            // as if it belonged to the new one.
            output = ""
            errorMessage = nil
        }
    }

    // MARK: Tools section (the 9-mode toolkit)

    @ViewBuilder
    private var toolsContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showSmartBanner, let suggestion = smartSuggestion, let text = latestClipboardText {
                smartBanner(suggestion: suggestion, text: text)
            }
            Picker("Tool", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            switch mode {
            case .json, .base64, .url, .uuid, .jwt, .hash:
                sharedToolContent
            case .regex:
                regexContent
            case .diff:
                diffContent
            case .api:
                apiContent
            }
            Text("Everything here runs on your Mac; only the API tool sends network traffic, to the URL you enter.")
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
        }
    }

    // MARK: Dashboard (projects, repos, snippets)

    @ViewBuilder
    private var dashboardContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Smart Detection belongs on the landing too.
            if showSmartBanner, let suggestion = smartSuggestion, let text = latestClipboardText {
                smartBanner(suggestion: suggestion, text: text)
            }
            projectsSection
            reposSection
            snippetsSection
            Text("GitHub repos and local server monitoring are planned for a future release — they are not in this build, and nothing here is faked.")
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
        }
        .onAppear {
            // First visit only: the scan runs once per launch; later
            // visits show the cached list until Scan is pressed again.
            if devMode.repos.isEmpty && devMode.lastScannedAt == nil && !devMode.isScanning {
                devMode.scan()
            }
        }
    }

    @ViewBuilder
    private var projectsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Projects").font(.headline).padding(.horizontal, 16)
            if devMode.pinnedProjects.isEmpty {
                ContentUnavailableView("No projects pinned", systemImage: "folder",
                                       description: Text("Pin the folders you work in to open them from here."))
                    .frame(maxWidth: .infinity)
            } else {
                ForEach(devMode.pinnedProjects) { project in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(project.name).font(.callout)
                            Text(project.path).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                            if !project.exists {
                                Text("Folder not found — it may have moved or been deleted.")
                                    .font(.caption).foregroundStyle(.red)
                            }
                        }
                        Spacer()
                        Button("Reveal") { revealInFinder(path: project.path) }
                            .buttonStyle(.bordered)
                            .disabled(!project.exists)
                        Button {
                            devMode.removePinnedProject(path: project.path)
                        } label: {
                            Image(systemName: "xmark.circle")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(project.name) from projects")
                    }
                    .padding(.horizontal, 16)
                }
            }
            HStack {
                Button("Add project…") { addProject() }.buttonStyle(.bordered)
                Spacer()
            }
            .padding(.horizontal, 16)
            if let pinMessage {
                Text(pinMessage).font(.caption).foregroundStyle(.orange)
                    .padding(.horizontal, 16)
            }
        }
    }

    @ViewBuilder
    private var reposSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Local Git repos").font(.headline)
                Spacer()
                Button("Scan") { devMode.scan() }.buttonStyle(.bordered)
                    .disabled(devMode.isScanning)
            }
            .padding(.horizontal, 16)
            if devMode.isScanning {
                ProgressView("Scanning your developer folders…")
                    .font(.caption).padding(.horizontal, 16)
            } else if let scanError = devMode.scanError {
                Text(scanError).font(.caption).foregroundStyle(.red)
                    .padding(.horizontal, 16)
            } else if devMode.repos.isEmpty {
                ContentUnavailableView("No Git repos found", systemImage: "folder.badge.questionmark",
                                       description: Text("Scanned your developer folders. Pin a project folder above, or add a repo there and scan again."))
                    .frame(maxWidth: .infinity)
            } else {
                if let scanned = devMode.lastScannedAt {
                    Text("Found \(devMode.repos.count) repo\(devMode.repos.count == 1 ? "" : "s") — scanned \(scanned, style: .relative).")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                }
                // The scan stopped on its budget — say the
                // list is partial, or the user trusts a complete
                // list that is not.
                if devMode.scanPartial {
                    Text("Showing the first \(devMode.repos.count) repos found — the scan stopped early, so some folders were not checked. Pin a project folder above to add a repo directly.")
                        .font(.caption).foregroundStyle(.orange)
                        .padding(.horizontal, 16)
                }
                ForEach(devMode.repos) { repo in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(repo.name).font(.callout)
                            Text(repo.path).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                            // A repo deleted after the scan
                            // leaves a dead Reveal button otherwise.
                            if !FileManager.default.fileExists(atPath: repo.path) {
                                Text("Folder not found — it may have moved or been deleted.")
                                    .font(.caption).foregroundStyle(.red)
                            }
                        }
                        Spacer()
                        Button("Reveal") { revealInFinder(path: repo.path) }
                            .buttonStyle(.bordered)
                            .disabled(!FileManager.default.fileExists(atPath: repo.path))
                    }
                    .padding(.horizontal, 16)
                }
            }
            Text("Branch, status and recent commits are planned for a future release. This list is local folders only — no account, no network.")
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 16)
        }
    }

    @ViewBuilder
    private var snippetsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Snippets").font(.headline).padding(.horizontal, 16)
            if snippets.snippets.isEmpty {
                ContentUnavailableView("No snippets yet", systemImage: "doc.text",
                                       description: Text("Save code and text snippets to reuse them here."))
                    .frame(maxWidth: .infinity)
                Button("Manage snippets") { appState.activePanel = .snippets }
                    .buttonStyle(.bordered)
                    .padding(.horizontal, 16)
            } else {
                ForEach(snippets.snippets.prefix(10)) { snippet in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(snippet.title).font(.callout)
                                if let language = snippet.language {
                                    Text(language).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Text(snippet.body).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer()
                        Button("Copy") { copyText(snippet.body) }.buttonStyle(.bordered)
                    }
                    .padding(.horizontal, 16)
                }
                if snippets.snippets.count > 10 {
                    Text("Showing the 10 most recent of \(snippets.snippets.count) snippets.")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                }
                Button("Manage snippets") { appState.activePanel = .snippets }
                    .buttonStyle(.bordered)
                    .padding(.horizontal, 16)
            }
        }
    }

    // MARK: Dashboard helpers

    private func revealInFinder(path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    private func copyText(_ text: String) {
        // Never touch the pasteboard for a blank string (same
        // hole as the snippets panel Copy button: clearing the
        // Clipboard to copy nothing destroys what the user copied).
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Pin a project folder via the standard folder picker (same
    /// pattern as the File Shelf "Add files…" picker).
    private func addProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Pin project"
        panel.message = "Choose a project folder to pin in Dev Tools."
        if panel.runModal() == .OK, let url = panel.url {
            // A duplicate or over-cap pin now explains
            // itself instead of closing the picker in silence.
            pinMessage = devMode.addPinnedProject(path: url.path)
        }
    }

    // MARK: Smart Detection banner

    @ViewBuilder
    private func smartBanner(suggestion: DevToolsExtended.SmartSuggestion, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "wand.and.stars")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Clipboard \(suggestion.reason).")
                .font(.callout)
                .lineLimit(2)
            Spacer()
            Button("Open in \(suggestion.kind.toolName)") {
                input = text
                mode = mode(for: suggestion.kind)
                // From the Dashboard the tool lives in the
                // tools section — switching only the input/mode would
                // leave the user staring at the Dashboard while the
                // banner hides (same-text check).
                section = .tools
                clearResult()
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 16)
    }

    // MARK: JSON / Base64 / URL / UUID / JWT / Hash

    @ViewBuilder
    private var sharedToolContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: $input)
                .font(.system(size: DesignTokens.bodySize, design: .monospaced))
                .border(Color.secondary.opacity(0.3))
                .padding(.horizontal, 16)
                .frame(height: 100)
                .accessibilityLabel("Input")
            if mode == .hash {
                Picker("Algorithm", selection: $hashAlgorithm) {
                    ForEach(DevToolsExtended.HashAlgorithm.allCases, id: \.self) {
                        Text($0.rawValue).tag($0)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
            }
            HStack(spacing: 8) {
                switch mode {
                case .json:
                    Button("Pretty") { runJSON(pretty: true) }.buttonStyle(.borderedProminent)
                        .disabled(inputIsEmpty)
                    Button("Minify") { runJSON(pretty: false) }.buttonStyle(.bordered)
                        .disabled(inputIsEmpty)
                case .base64:
                    Button("Encode") {
                        clearResult()
                        output = DevTools.base64Encode(input)
                    }.buttonStyle(.borderedProminent).disabled(inputIsEmpty)
                    Button("Decode") { runBase64Decode() }.buttonStyle(.bordered)
                        .disabled(inputIsEmpty)
                case .url:
                    Button("Encode") {
                        clearResult()
                        output = DevTools.urlEncode(input)
                    }.buttonStyle(.borderedProminent).disabled(inputIsEmpty)
                    Button("Decode") { runURLDecode() }.buttonStyle(.bordered)
                        .disabled(inputIsEmpty)
                case .uuid:
                    Button("Generate") {
                        clearResult()
                        output = UUID().uuidString
                    }.buttonStyle(.borderedProminent)
                case .jwt:
                    Button("Decode") { runJWT() }.buttonStyle(.borderedProminent)
                        .disabled(inputIsEmpty)
                case .hash:
                    Button("Hash") {
                        clearResult()
                        output = DevToolsExtended.hash(input, algorithm: hashAlgorithm)
                    }.buttonStyle(.borderedProminent).disabled(inputIsEmpty)
                case .regex, .diff, .api:
                    EmptyView()
                }
                Spacer()
                Button("Copy output") { copyOutput() }.buttonStyle(.bordered)
                    .disabled(output.isEmpty)
            }
            .padding(.horizontal, 16)
            if mode == .jwt {
                Label("Unverified — signature NOT checked. Never trust a decoded JWT alone.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 16)
            }
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
                    .padding(.horizontal, 16)
            }
            if output.isEmpty {
                if errorMessage == nil {
                    Text("Output appears here.")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                }
                // With an error and no output, the error text above is
                // the whole story — no empty editor underneath it.
            } else {
                // Tool output is read-only — an editable
                // editor let the user alter the output and "Copy
                // output" then copied the altered text as if it
                // were the real tool result.
                ScrollView {
                    Text(output)
                        .font(.system(size: DesignTokens.bodySize, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .border(Color.secondary.opacity(0.3))
                .padding(.horizontal, 16)
                .frame(height: 100)
                .accessibilityLabel("Output")
            }
        }
    }

    private func runJSON(pretty: Bool) {
        clearResult()
        let result = pretty ? DevTools.prettyJSON(input) : DevTools.minifyJSON(input)
        switch result {
        case .success(let text): output = text
        case .failure(let error): errorMessage = "Invalid JSON: \(error.localizedDescription)"
        }
    }

    private func runBase64Decode() {
        clearResult()
        // Never silently encode on decode failure: a failed
        // decode is an error, shown as one.
        guard let decoded = DevTools.base64Decode(input) else {
            errorMessage = "Not valid Base64."
            return
        }
        output = decoded
    }

    private func runURLDecode() {
        clearResult()
        if input.contains("%"), input.removingPercentEncoding == nil {
            errorMessage = "Not valid percent-encoding."
            return
        }
        output = DevTools.urlDecode(input)
    }

    private func runJWT() {
        clearResult()
        let token = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let decoded = DevTools.decodeJWT(token),
              let header = decoded.header, let payload = decoded.payload else {
            // Never show a partial decode as if it were valid.
            errorMessage = "Not a valid JWT. A token needs three Base64URL parts (header.payload.signature) with JSON in the header and payload."
            return
        }
        output = "Header\n" + prettyJSONString(from: header)
            + "\n\nPayload\n" + prettyJSONString(from: payload)
    }

    // MARK: Regex tester

    @ViewBuilder
    private var regexContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Pattern, e.g. \\b\\w+@\\w+\\.\\w+\\b", text: $regexPattern)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: DesignTokens.bodySize, design: .monospaced))
                .padding(.horizontal, 16)
                .accessibilityLabel("Regex pattern")
            TextEditor(text: $regexTestText)
                .font(.system(size: DesignTokens.bodySize, design: .monospaced))
                .border(Color.secondary.opacity(0.3))
                .padding(.horizontal, 16)
                .frame(height: 100)
                .accessibilityLabel("Text to test")
            HStack {
                Button("Test") { runRegexTest() }.buttonStyle(.borderedProminent)
                    .disabled(regexPattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || regexTesting)
                if regexTesting {
                    ProgressView("Testing…").font(.caption)
                } else if regexTested && !regexMatches.isEmpty {
                    Text("\(regexMatches.count) match\(regexMatches.count == 1 ? "" : "es")\(regexTruncated ? " (showing first \(DevToolsExtended.maxRegexMatches))" : "")")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
                    .padding(.horizontal, 16)
            }
            if errorMessage != nil {
                // An invalid pattern is an error, not "not tested yet":
                // Showing the "Test a pattern" placeholder underneath
                // the error would be two contradictory verdicts.
                EmptyView()
            } else if !regexTested {
                ContentUnavailableView("Test a pattern", systemImage: "text.magnifyingglass",
                                       description: Text("Enter a pattern and text, then press Test."))
                    .frame(maxWidth: .infinity)
            } else if regexMatches.isEmpty {
                ContentUnavailableView("No matches", systemImage: "magnifyingglass",
                                       description: Text("The pattern did not match anything in the text."))
                    .frame(maxWidth: .infinity)
            } else {
                // Enumerated ids: matched text is not unique (pattern
                // "a" on "aaa" matches "a" three times), and duplicate
                // list ids are a glitch.
                List(Array(regexMatches.enumerated()), id: \.offset) { _, match in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(match.matchedText)
                            .font(.system(size: DesignTokens.bodySize, design: .monospaced))
                            .lineLimit(3)
                        if !match.groups.isEmpty {
                            Text("\(match.groups.count) group\(match.groups.count == 1 ? "" : "s"): " +
                                 match.groups.map { $0 ?? "—" }.joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
                .listStyle(.plain)
                .frame(height: 140)
            }
        }
    }

    private func runRegexTest() {
        // NSRegularExpression has no timeout, so a
        // catastrophic pattern (e.g. (a+)+$ on a long text)
        // Could hang the main thread forever. Run it on a
        // background task — the panel stays usable while it
        // runs, and the Core text cap bounds the input.
        // Residual, honestly: a pathological pattern can still
        // stall that one background worker until the app quits;
        // there is no safe way to kill a running regex.
        errorMessage = nil
        regexTested = true
        regexTesting = true
        let pattern = regexPattern
        let text = regexTestText
        Task.detached(priority: .userInitiated) {
            let result = DevToolsExtended.testRegex(pattern: pattern, in: text)
            await MainActor.run {
                regexTesting = false
                switch result {
                case .success(let outcome):
                    regexMatches = outcome.matches
                    regexTruncated = outcome.truncated
                case .failure(let error):
                    regexMatches = []
                    regexTruncated = false
                    // An invalid pattern is not "no matches": stay in the
                    // untested state so the error text is the only verdict.
                    regexTested = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    // MARK: Text diff

    @ViewBuilder
    private var diffContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Original").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $diffOld)
                        .font(.system(size: DesignTokens.bodySize, design: .monospaced))
                        .border(Color.secondary.opacity(0.3))
                        .frame(height: 100)
                        .accessibilityLabel("Original text")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Changed").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $diffNew)
                        .font(.system(size: DesignTokens.bodySize, design: .monospaced))
                        .border(Color.secondary.opacity(0.3))
                        .frame(height: 100)
                        .accessibilityLabel("Changed text")
                }
            }
            .padding(.horizontal, 16)
            HStack {
                Button("Compare") { runDiff() }.buttonStyle(.borderedProminent)
                    .disabled(diffOld.isEmpty && diffNew.isEmpty)
                if diffComputed && !diffHasDifferences {
                    Text("No differences — the texts are identical.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            if !diffComputed {
                ContentUnavailableView("Nothing to compare", systemImage: "doc.on.doc",
                                       description: Text("Paste text into both sides, then press Compare."))
                    .frame(maxWidth: .infinity)
            } else {
                // Enumerated ids: identical lines repeat (two blank
                // unchanged lines), and duplicate List ids are a glitch.
                List(Array(diffLines.enumerated()), id: \.offset) { _, line in
                    switch line {
                    case .unchanged(let text):
                        diffRow(prefix: " ", text: text, color: .secondary)
                    case .added(let text):
                        diffRow(prefix: "+", text: text, color: .green)
                    case .removed(let text):
                        diffRow(prefix: "−", text: text, color: .red)
                    }
                }
                .listStyle(.plain)
                .frame(height: 160)
            }
        }
    }

    @ViewBuilder
    private func diffRow(prefix: String, text: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(prefix).font(.system(size: DesignTokens.bodySize, design: .monospaced))
                .foregroundStyle(color).frame(width: 12, alignment: .center)
            Text(text.isEmpty ? "(empty line)" : text)
                .font(.system(size: DesignTokens.bodySize, design: .monospaced))
                .foregroundStyle(color)
                .lineLimit(3)
        }
        .accessibilityLabel("\(prefix == "+" ? "Added" : prefix == "−" ? "Removed" : "Unchanged"): \(text)")
    }

    private var diffHasDifferences: Bool {
        diffLines.contains { line in
            if case .unchanged = line { return false }
            return true
        }
    }

    private func runDiff() {
        diffLines = DevToolsExtended.diff(old: diffOld, new: diffNew)
        diffComputed = true
    }

    // MARK: API request builder

    /// live validation of the URL field. nil means valid (or empty, which
    /// is not an error until Send is pressed).
    private var apiValidationError: String? {
        guard !apiURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if case .failure(let error) = DevToolsExtended.buildApiRequest(
            method: apiMethod, urlString: apiURL,
            headers: apiHeaders.map { ($0.key, $0.value) }, body: apiBody) {
            return error.localizedDescription
        }
        return nil
    }

    @ViewBuilder
    private var apiContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Method", selection: $apiMethod) {
                ForEach(DevToolsExtended.HTTPMethod.allCases, id: \.self) {
                    Text($0.rawValue).tag($0)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            TextField("https://api.example.com/items", text: $apiURL)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: DesignTokens.bodySize, design: .monospaced))
                .padding(.horizontal, 16)
                .accessibilityLabel("Request URL")
                .autocorrectionDisabled()
            if let apiValidationError {
                Text(apiValidationError).font(.caption).foregroundStyle(.red)
                    .padding(.horizontal, 16)
            }
            Text("Headers").font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 16)
            ForEach($apiHeaders) { $row in
                HStack(spacing: 6) {
                    TextField("Key", text: $row.key)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: DesignTokens.bodySize, design: .monospaced))
                        .autocorrectionDisabled()
                        .accessibilityLabel("Header key")
                    TextField("Value", text: $row.value)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: DesignTokens.bodySize, design: .monospaced))
                        .autocorrectionDisabled()
                        .accessibilityLabel("Header value")
                    Button {
                        apiHeaders.removeAll { $0.id == row.id }
                        if apiHeaders.isEmpty { apiHeaders = [ApiHeaderRow()] }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove header row")
                    .disabled(apiHeaders.count == 1 && row.key.isEmpty && row.value.isEmpty)
                }
                .padding(.horizontal, 16)
            }
            HStack {
                Button("Add header") { apiHeaders.append(ApiHeaderRow()) }
                    .buttonStyle(.bordered)
                    .disabled(apiHeaders.count >= 20)
                Spacer()
            }
            .padding(.horizontal, 16)
            Text("Body").font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 16)
            TextEditor(text: $apiBody)
                .font(.system(size: DesignTokens.bodySize, design: .monospaced))
                .border(Color.secondary.opacity(0.3))
                .padding(.horizontal, 16)
                .frame(height: 80)
                .accessibilityLabel("Request body")
                .disabled(apiMethod == .get)
            if apiMethod == .get {
                Text("GET requests do not send a body.")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            HStack {
                Button("Send") {
                    // A mutating request can change server
                    // state — confirm it. GET sends immediately.
                    if apiMethod.isMutating {
                        showMutatingConfirm = true
                    } else {
                        sendApiRequest()
                    }
                }.buttonStyle(.borderedProminent)
                    .disabled(apiSending || apiValidationError != nil
                              || apiURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .confirmationDialog("Send \(apiMethod.rawValue) request?", isPresented: $showMutatingConfirm) {
                        Button("Send \(apiMethod.rawValue)", role: .destructive) { sendApiRequest() }
                    } message: {
                        Text("This sends a \(apiMethod.rawValue) request to \(apiURL.trimmingCharacters(in: .whitespacesAndNewlines)) and may change data on that server.")
                    }
                if apiSending {
                    ProgressView("Sending…").font(.caption)
                    // Cancel the in-flight request — the
                    // stale task's completion is ignored via the
                    // generation guard in sendApiRequest, so a
                    // cancelled request never shows a response.
                    Button("Cancel") {
                        apiTask?.cancel()
                        apiTask = nil
                        apiGeneration += 1
                        apiSending = false
                    }.buttonStyle(.bordered)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            if let apiError {
                Text(apiError).font(.caption).foregroundStyle(.red)
                    .padding(.horizontal, 16)
            }
            if let apiStatus {
                Text(apiStatus).font(.headline).padding(.horizontal, 16)
                if apiResponseBody.isEmpty {
                    Text("The response had an empty body.")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                } else {
                    // The response body is read-only, for the
                    // same reason as tool output — an editable
                    // editor would let altered text be copied as
                    // if it were the real server response.
                    ScrollView {
                        Text(apiResponseBody)
                            .font(.system(size: DesignTokens.bodySize, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .border(Color.secondary.opacity(0.3))
                    .padding(.horizontal, 16)
                    .frame(height: 120)
                    .accessibilityLabel("Response body")
                }
            } else if !apiSending && apiError == nil {
                ContentUnavailableView("No response yet", systemImage: "network",
                                       description: Text("Enter a URL and press Send. The request runs with a 30-second timeout."))
                    .frame(maxWidth: .infinity)
            }
        }
    }

    /// Sends the request with URLSession (30 s timeout, set by the Core
    /// builder). The real status code and body — or the real network
    /// error — are shown; a response is never invented.
    private func sendApiRequest() {
        apiError = nil
        apiStatus = nil
        apiResponseBody = ""
        guard case .success(let spec) = DevToolsExtended.buildApiRequest(
            method: apiMethod, urlString: apiURL,
            headers: apiHeaders.map { ($0.key, $0.value) }, body: apiBody) else {
            // Unreachable while Send is disabled on invalid input, but
            // never crash or send an unvalidated request if state drifts.
            apiError = "Enter a valid http(s) URL first."
            return
        }
        apiSending = true
        // A new send cancels the previous one, and the
        // generation guard below means only this task may clear
        // apiSending or show a result — a slower earlier request
        // can no longer overwrite a faster later one.
        apiTask?.cancel()
        apiGeneration += 1
        let generation = apiGeneration
        let task = Task {
            do {
                let (data, response) = try await URLSession.shared.data(for: spec.urlRequest())
                let statusCode = (response as? HTTPURLResponse)?.statusCode
                // A multi-megabyte (or binary) response used
                // to be loaded whole into a TextEditor — memory
                // pressure and a frozen panel. Show the first
                // 512 KB as text and say the rest is cut off.
                let maxShownBytes = 512 * 1024
                let shown = data.prefix(maxShownBytes)
                // The 512 KB cut can land mid-UTF-8-sequence,
                // and the old code then called the whole response
                // binary. A UTF-8 sequence is at most 4 bytes, so
                // the cut split at most one sequence — drop up to
                // 3 trailing bytes to find the last complete
                // boundary before giving up and calling it binary.
                var shownText: String?
                var shownData = Data(shown)
                for _ in 0...3 {
                    if let decoded = String(data: shownData, encoding: .utf8) { shownText = decoded; break }
                    shownData = Data(shownData.dropLast())
                }
                let bodyText = shownText
                    ?? "(Binary response — \(data.count) bytes, not shown as text.)"
                let truncatedNote = data.count > maxShownBytes
                    ? "\n\n(Response truncated — showing the first 512 KB of \(data.count) bytes.)"
                    : ""
                await MainActor.run {
                    guard generation == apiGeneration else { return }
                    apiStatus = statusCode.map { "HTTP \($0)" } ?? "Response received (no status code)"
                    apiResponseBody = bodyText + truncatedNote
                    apiSending = false
                }
            } catch {
                await MainActor.run {
                    guard generation == apiGeneration else { return }
                    // A cancelled request is not a failure — the
                    // user pressed Cancel or sent a new one.
                    apiSending = false
                    guard !(error is CancellationError) else { return }
                    apiError = "Request failed: \(error.localizedDescription)"
                }
            }
        }
        apiTask = task
    }
}

// MARK: - Customisation, F20 Shortcuts, F21 Privacy Centre, F22 Data

/// recorder state for one shortcut row. A class (not @State in the View):
/// The NSEvent monitor closure must mutate live state, and a struct View
/// captured by the closure would be a stale copy whose `message` never
/// reaches the screen.
/// @unchecked Sendable: state is written on the main
/// queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class HotkeyRecorder: ObservableObject, @unchecked Sendable {
    @Published var recording = false
    @Published var message: String?
    private var monitor: Any?

    func start(appState: AppState, action: HotkeyManager.Action) {
        message = nil
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            self.handleKeyDown(event, appState: appState, action: action)
            return nil // Swallow the keypress while recording
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
    }

    deinit { stop() }

    private func handleKeyDown(_ event: NSEvent, appState: AppState, action: HotkeyManager.Action) {
        guard let manager = appState.hotkeyManager else { stop(); return }
        // Esc cancels the rebind without changing anything.
        if event.keyCode == 53 { stop(); return }
        guard let key = HotkeyManager.keyName(forKeyCode: UInt32(event.keyCode),
                                              characters: event.charactersIgnoringModifiers) else {
            message = "That key can't be used as a hotkey. Try a letter, number, space, arrow or function key."
            return // Keep recording so the user can try another key
        }
        let flags = event.modifierFlags
        let proposed = HotkeyConflict.Shortcut(
            command: flags.contains(.command), option: flags.contains(.option),
            control: flags.contains(.control), shift: flags.contains(.shift), key: key)
        guard flags.contains(.command) || flags.contains(.option)
                || flags.contains(.control) || flags.contains(.shift) else {
            message = "A hotkey needs at least one modifier (⌘, ⌥, ⌃ or ⇧) — a bare key would steal normal typing."
            return
        }
        var existing: [String: HotkeyConflict.Shortcut] = [:]
        for other in HotkeyManager.Action.allCases where other != action {
            existing[other.title] = manager.shortcut(for: other)
        }
        // Workspace restore shortcuts count too — the
        // workspace editor already checks app actions, so the
        // recorder must check workspaces or the two editors can
        // create a collision neither one sees (the second
        // registration then fails in Carbon, silently before).
        for workspace in appState.workspaces.workspaces {
            if let shortcut = workspace.shortcut {
                existing["the \(workspace.name) workspace"] = shortcut
            }
        }
        switch HotkeyConflict.check(proposed, existing: existing) {
        case .ok:
            if manager.rebind(action: action, to: proposed) {
                stop()
            } else {
                // Rebind kept the old shortcut; say so.
                message = "That combination is already used by another app. Your current shortcut (\(manager.shortcut(for: action).description)) is unchanged — try another combination."
            }
        case .needsModifier:
            // Unreachable from this recorder (the guard
            // above rejects bare keys first), but check now
            // reports it, so the switch stays exhaustive and
            // honest if the guard ever changes.
            message = "A hotkey needs at least one modifier (⌘, ⌥, ⌃ or ⇧) — a bare key would steal normal typing."
        case .conflictsWithSystem(let owner):
            message = "That shortcut is reserved by macOS (\(owner)). Pick another."
        case .conflictsWithExisting(let other):
            message = "That shortcut is already used by \(other). Pick another."
        }
    }
}

/// One rebindable shortcut row. Tap Rebind, press the
/// new key combination; the recorder checks it against the macOS-reserved
/// list and the user's other shortcuts before saving. A conflicting or
/// unmappable key is rejected with a reason — the old shortcut stays.
struct HotkeyRecorderView: View {
    @ObservedObject var appState: AppState
    var action: HotkeyManager.Action
    @StateObject private var recorder = HotkeyRecorder()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(action.title)
                Spacer()
                if recorder.recording {
                    Text("Press a key combination…").foregroundStyle(.secondary)
                    Button("Cancel") { recorder.stop() }.buttonStyle(.bordered)
                } else {
                    Text(appState.hotkeyManager?.shortcut(for: action).description ?? "—")
                        .monospaced()
                    Button("Rebind") { recorder.start(appState: appState, action: action) }.buttonStyle(.bordered)
                        .disabled(appState.hotkeyManager == nil)
                }
            }
            if let message = recorder.message {
                Text(message).font(.caption).foregroundStyle(.red)
            }
        }
        .onDisappear { recorder.stop() }
    }
}

struct SettingsPanelView: View {
    @ObservedObject var appState: AppState
    /// Observed directly, not through AppState (open): the
    /// section's state text must update when the access state
    /// changes, and AppState does not forward objectWillChange.
    @ObservedObject private var calendar: CalendarService
    /// Observed directly, like calendar above: the Privacy
    /// Centre rows show each permission's state, and that state
    /// must update when Re-check runs.
    @ObservedObject private var permissions: PermissionsService
    /// Observed directly (open): the Updates section's state
    /// text must update the moment a check completes, and
    /// AppState does not forward objectWillChange.
    @ObservedObject private var updates: UpdateService
    /// Observed directly: the theme picker binds
    /// Settings, and preferredColorScheme below must re-apply
    /// the moment the theme changes — AppState does not
    /// forward the settings store's objectWillChange.
    @ObservedObject private var settings: SettingsStore
    /// Observed directly: the Diagnostics report list
    /// must update when reports are saved/deleted.
    @ObservedObject private var crashReporter: CrashReporter

    init(appState: AppState) {
        self.appState = appState
        _calendar = ObservedObject(wrappedValue: appState.calendar)
        _permissions = ObservedObject(wrappedValue: appState.permissions)
        _updates = ObservedObject(wrappedValue: appState.updates)
        _settings = ObservedObject(wrappedValue: appState.settings)
        _crashReporter = ObservedObject(wrappedValue: appState.crashReporter)
    }

    @State private var showResetConfirm = false
    @State private var showOnboarding = false
    @State private var newExcludedApp = ""
    /// Feedback for the exclusion entry — an invalid shape
    /// is an error (red, not added), a valid shape with no
    /// installed app is a warning (orange, added anyway: the app
    /// May be installed later, or the entry may be a deliberate
    /// prefix). Cleared on the next successful add.
    @State private var excludedAppMessage: String?
    @State private var excludedAppMessageIsWarning = false
    /// An export failure must be visible, never silent —
    /// the old code `return`ed on an encode failure and `try?`d
    /// the write, so a failed export looked done.
    @State private var exportMessage: String?
    /// Delete-all-data confirmation + result, and the
    /// backup list for restore. Backups are listed on appear
    /// and re-listed after a restore or a delete-all.
    @State private var showDeleteAllConfirm = false
    @State private var deleteAllMessage: String?
    @State private var backups: [Storage.BackupFile] = []
    @State private var restoreTarget: Storage.BackupFile?
    @State private var restoreMessage: String?
    /// Save/delete outcome for crash reports, shown in
    /// diagnostics — never silent.
    @State private var diagnosticsMessage: String?

    /// Whether any installed app has exactly this bundle
    /// ID. NSWorkspace answers from the installed-apps index —
    /// no enumeration, no disk scan. A prefix entry (com.example)
    /// Correctly answers false here; callers that care about
    /// prefixes say so in their own copy.
    private func isInstalledBundleID(_ id: String) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil
    }

    /// ShelfMaxBytes edited in whole MB (see the File
    /// Shelf section). A stored value that is not a whole
    /// number of MB displays rounded down and only changes
    /// when the stepper is actually used.
    private var shelfMaxMBBinding: Binding<Int> {
        Binding(
            get: { Int(appState.settings.shelfMaxBytes / (1024 * 1024)) },
            set: { appState.settings.shelfMaxBytes = Int64($0) * 1024 * 1024 })
    }

    /// Save a copy of one crash report where the user
    /// chooses — the share flow is theirs, by hand, because
    /// nothing is uploaded automatically.
    private func saveCrashReportCopy(_ report: CrashReporter.Report) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = report.url.lastPathComponent
        panel.prompt = "Save report"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: report.url, to: destination)
            diagnosticsMessage = "Report saved to \(destination.lastPathComponent). You can attach it to a support email if you choose."
        } catch {
            diagnosticsMessage = "Couldn’t save that report: \(error.localizedDescription)"
        }
    }

    private func refreshBackups() { backups = Storage.listBackups() }

    /// Clipboard retention: the user's setting, 1...365 days.
    /// History itself is unlimited in count; age pruning trashes
    /// (never hard-deletes) unpinned items older than this.
    private var clipboardRetentionRange: ClosedRange<Int> { 1...365 }
    private var clipboardRetentionBinding: Binding<Int> {
        Binding(
            get: { min(max(appState.settings.clipboardRetentionDays, 1), 365) },
            set: { appState.settings.clipboardRetentionDays = $0 })
    }

    var body: some View {
        List {
            Section("Appearance") {
                Picker("Theme", selection: $settings.theme) {
                    ForEach(SettingsStore.Theme.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                }
                // The setting was persisted but nothing read
                // it — DesignTokens.reduceMotion now honours it (via
                // AppState), so it finally does something.
                Toggle("Reduce motion", isOn: $settings.reduceMotion)
                Toggle("Launch at login", isOn: $settings.launchAtLogin)
                    .onChange(of: appState.settings.launchAtLogin) { _, _ in appState.applyLaunchAtLogin() }
                Toggle("Show in menu bar", isOn: $settings.showInMenuBar)
                    .onChange(of: appState.settings.showInMenuBar) { _, visible in
                        appState.menuBar?.setVisible(visible)
                    }
            }
            Section("Shortcuts") {
                // Editable key bindings with conflict detection (
                // the old Settings had no rebind UI at all).
                // A shortcut that failed to register (another
                // app owns it) is named here with a one-click
                // alternative — it used to fail silently and the
                // Hotkey simply never fired.
                ForEach(appState.hotkeyConflictLines, id: \.self) { line in
                    Label(line, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.red)
                }
                ForEach(HotkeyManager.Action.allCases, id: \.self) { action in
                    HotkeyRecorderView(appState: appState, action: action)
                    if appState.hotkeyManager?.failedActions.contains(action) == true,
                       let alternative = appState.hotkeyAlternatives(for: action).first {
                        Button("Use \(alternative.description) for \(action.title) instead") {
                            _ = appState.hotkeyManager?.rebind(action: action, to: alternative)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                Text("Conflict check is best-effort: macOS and other apps reserve more shortcuts than any list can hold.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Clipboard") {
                Toggle("Pause capture", isOn: $settings.clipboardCapturePaused)
                Stepper("Keep history: \(clipboardRetentionBinding.wrappedValue) days",
                        value: clipboardRetentionBinding, in: clipboardRetentionRange)
                Text("History is unlimited in count. Unpinned items older than this move to the trash, where they stay restorable for 30 days.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    TextField("Exclude app (bundle ID, e.g. com.example.app)", text: $newExcludedApp)
                        .textFieldStyle(.roundedBorder)
                    Button("Add") {
                        let id = newExcludedApp.trimmingCharacters(in: .whitespaces)
                        guard !id.isEmpty else { return }
                        // A mistyped bundle ID used to be
                        // accepted silently and then never exclude
                        // anything. An invalid shape is refused with
                        // the reason; a valid shape with no installed
                        // app is added with a warning — the app may
                        // be installed later, or the entry may be a
                        // deliberate prefix (com.example also
                        // excludes com.example.helper).
                        guard ClipboardService.isValidBundleID(id) else {
                            excludedAppMessage = "“\(id)” doesn't look like a bundle ID — it should look like com.example.app (letters, numbers, dots and hyphens, with at least one dot)."
                            excludedAppMessageIsWarning = false
                            return
                        }
                        guard !appState.settings.clipboardExcludedApps.contains(id) else {
                            excludedAppMessage = "“\(id)” is already excluded."
                            excludedAppMessageIsWarning = false
                            return
                        }
                        appState.settings.clipboardExcludedApps.append(id)
                        appState.settings.save()
                        newExcludedApp = ""
                        if isInstalledBundleID(id) {
                            excludedAppMessage = nil
                        } else {
                            excludedAppMessage = "Added — but no app with this bundle ID is installed on this Mac. If you mistyped it, it will never exclude anything; if you meant it as a prefix, ignore this."
                            excludedAppMessageIsWarning = true
                        }
                    }.buttonStyle(.bordered)
                    .disabled(newExcludedApp.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let message = excludedAppMessage {
                    Text(message).font(.caption)
                        .foregroundStyle(excludedAppMessageIsWarning ? .orange : .red)
                }
                ForEach(appState.settings.clipboardExcludedApps, id: \.self) { id in
                    HStack {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(id).font(.caption)
                            // Entries added before validation
                            // (or mistyped since) surface here. Only
                            // full-looking IDs warn: a two-part entry
                            // is commonly a deliberate prefix, and a
                            // prefix has no single app to match.
                            if id.split(separator: ".").count >= 3, !isInstalledBundleID(id) {
                                Text("No app with this bundle ID is installed on this Mac.")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                        }
                        Spacer()
                        Button(role: .destructive) {
                            appState.settings.clipboardExcludedApps.removeAll { $0 == id }
                            appState.settings.save()
                        } label: { Image(systemName: "trash") }
                        .buttonStyle(.plain).accessibilityLabel("Remove exclusion \(id)")
                    }
                }
                Text("Excluded apps are never captured. Password managers are always excluded.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Focus") {
                Stepper("Work: \(appState.settings.timerWorkMinutes) min",
                        value: $settings.timerWorkMinutes, in: 5...120)
                Stepper("Short break: \(appState.settings.timerShortBreakMinutes) min",
                        value: $settings.timerShortBreakMinutes, in: 1...30)
                // The third duration existed in Settings and
                // was wired to the timer, but had no control — the user
                // could never change it.
                Stepper("Long break: \(appState.settings.timerLongBreakMinutes) min",
                        value: $settings.timerLongBreakMinutes, in: 1...60)
                // Focus mode: collapse the panel to
                // the pill when a focus session starts. Never
                // re-opens on its own — the panel comes back when
                // the user asks for it.
                Toggle("Hide the panel while focusing", isOn: $settings.hidePanelDuringFocus)
            }
            Section("Search") {
                // Both flags were already wired to SearchService
                // via AppState but had no UI.
                Toggle("Include files in search", isOn: $settings.searchIncludeFiles)
                Toggle("Include clipboard in search", isOn: $settings.searchIncludeClipboard)
            }
            Section("File Shelf") {
                // The expiry setting was already wired to the
                // Shelf but had no UI. 0 = never expires.
                Stepper(appState.settings.shelfExpiryDays == 0
                        ? "Keep files: never expires"
                        : "Keep files: \(appState.settings.shelfExpiryDays) days",
                        value: $settings.shelfExpiryDays, in: 0...90)
                // ShelfMaxBytes was enforced in
                // fileShelfService.add but had no UI — a
                // limit the user could hit but never change.
                // Edited in whole MB; the stored value is
                // bytes, as add compares it.
                Stepper("Largest file: \(shelfMaxMBBinding.wrappedValue) MB",
                        value: shelfMaxMBBinding, in: 10...5120, step: 10)
                Text("Files larger than this are refused when dropped on the shelf. Files already on the shelf stay, whatever this is set to.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Calendar") {
                // Opt-in, not a toggle: there is no sanctioned way to
                // revoke calendar access from inside the app, so a
                // toggle would be a fake control.
                // The state is the truth, and each state offers the
                // one real action it has: Connect (asks once),
                // open System Settings (after a denial), Re-check.
                Text(calendarStateText).font(.callout)
                switch calendar.accessState {
                case .notAsked:
                    Button("Connect calendar") { calendar.requestAccess() }
                        .buttonStyle(.borderedProminent)
                case .denied, .writeOnly:
                    HStack {
                        Button("Open System Settings") {
                            appState.permissions.openSettings(for: .calendars)
                        }.buttonStyle(.bordered)
                        // Re-checking only CalendarService
                        // left Privacy Centre showing the old state
                        // for the same permission in the same
                        // window. Sync both, so "Connected" here
                        // and the Privacy Centre state agree.
                        Button("Re-check") {
                            calendar.refresh()
                            appState.permissions.recheck(.calendars)
                        }.buttonStyle(.bordered)
                    }
                case .granted:
                    HStack {
                        Button("Refresh events") { calendar.refresh() }.buttonStyle(.bordered)
                        // Setting activePanel alone does
                        // nothing visible from the Settings window —
                        // it only changes what the panel shows when
                        // it is already open. Expand the panel to
                        // the Calendar module, so the button visibly
                        // opens it (same pattern as the menu bar and
                        // hotkeys, which call expandPanel).
                        Button("Open Calendar") {
                            appState.activePanel = .calendar
                            appState.expandPanel()
                        }.buttonStyle(.bordered)
                    }
                }
                Text("Events are read from the Calendar app on this Mac. NotchDesk never edits your calendar without you asking, and access can be turned off in System Settings at any time.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Notifications") {
                // These toggles control the in-app centre only —
                // turning a kind off stops it being recorded here, and
                // nothing else. System banners/sounds are a macOS
                // permission, not a NotchDesk setting, so no toggle
                // here pretends to control them.
                // Quiet hours / snoozing / priority are P1
                // (Smart Notifications, v1.1–v1.2), not v1.
                if let state = permissions.states[.notifications] {
                    Text("System notifications: \(state.displayText).")
                        .font(.callout)
                }
                // Only kinds with a producer get a toggle.
                // Calendar and System have no producer in v1
                // (see Kind.hasProducer), so showing their toggles
                // let a user turn off something that could never
                // change anything observable. Their SettingsStore
                // toggles and the notificationsEnabled(for:) gate
                // stay, so a future producer only has to flip
                // kind.hasProducer to reappear here. Task joined
                // in (due tasks post centre rows).
                Toggle("Timer alerts", isOn: $settings.notifyTimerEnabled)
                Toggle("Task reminders", isOn: $settings.notifyTaskEnabled)
                Toggle("Automation results", isOn: $settings.notifyAutomationEnabled)
                Text("Only what NotchDesk itself posts appears in the centre — timer alerts, task reminders and automation results. Notifications from other apps never appear here, and turning a kind off only stops it being recorded; it does not change the macOS notification permission or stop the system reminder for a due task.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    // Pattern: setting activePanel alone does
                    // nothing visible from the Settings window, so
                    // expand the panel to the centre.
                    Button("Open Notifications") {
                        appState.activePanel = .notifications
                        appState.expandPanel()
                    }.buttonStyle(.bordered)
                    Button("Open System Settings") {
                        appState.permissions.openSettings(for: .notifications)
                    }.buttonStyle(.bordered)
                }
            }
            Section("Privacy Centre") {
                Text("Your clipboard, notes and tasks stay on this Mac — NotchDesk has no account, no sync and no server, so nothing you write or copy is uploaded. Crash reports are off unless you turn them on in Diagnostics below, stay on this Mac, and never contain clipboard or note content. NotchDesk collects no analytics. It is free and open source.")
                    .font(.caption)
                ForEach(PermissionsService.Permission.allCases) { permission in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(permission.title)
                            Text(permission.plainExplanation).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        // The state is shown in the user's
                        // words, so "Write-only — can create, can’t
                        // read" appears here instead of a "Granted"
                        // That contradicts the Calendar panel.
                        if let state = permissions.states[permission] {
                            Text(state.displayText).font(.caption).foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing).lineLimit(3)
                                .frame(maxWidth: 140, alignment: .trailing)
                        }
                        Button("Open Settings") { appState.permissions.openSettings(for: permission) }
                            .buttonStyle(.bordered)
                    }
                }
                Button("Re-check permissions") {
                    for permission in PermissionsService.Permission.allCases {
                        appState.permissions.recheck(permission)
                    }
                }.buttonStyle(.bordered)
                Button("Export all my data") { exportData() }.buttonStyle(.bordered)
                // The scope is stated where the button is —
                // the old button said "all my data" while writing
                // only notes, tasks, clipboard, snippets and five
                // Settings. The export now carries every section
                // (DataExport), except calendar events, which live
                // in the system Calendar app.
                Text("Exports notes (including trash), tasks, clipboard (including trash), snippets, workspaces, automation recipes and runs, shelf references, notification history, pinned projects, hotkeys and every setting as one JSON file. Calendar events live in the Calendar app, not in NotchDesk, so they are not included.")
                    .font(.caption).foregroundStyle(.secondary)
                if let exportMessage {
                    Text(exportMessage).font(.caption).foregroundStyle(.secondary)
                }
                // No search-index buttons. Search reads the
                // in-memory services directly; the old FTS index
                // was built once, never queried and never kept
                // fresh, so its rebuild/delete buttons were dead
                // controls. There is no derived index to manage.
                Button("Reset all settings", role: .destructive) { showResetConfirm = true }
                    .confirmationDialog("Reset all settings?", isPresented: $showResetConfirm) {
                        Button("Reset settings", role: .destructive) { appState.resetSettings() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        // Disclose exactly what resets and
                        // what does not.
                        Text("Shortcuts, theme, clipboard and timer preferences, notification toggles, pinned dev projects and the active workspace go back to their defaults, and the welcome tour shows again. Launch at login and automatic update checks turn back on; crash reports turn off. Your notes, clipboard history, tasks, snippets, workspaces and saved crash reports are not touched.")
                    }
                // Delete-all-data and backup restore
                // . Deleting is a separate, explicit action
                // from resetting settings — reset must
                // never become deletion by accident, so the two
                // buttons live apart and say different things.
                Button("Delete all my data…", role: .destructive) { showDeleteAllConfirm = true }
                    .confirmationDialog("Delete all your NotchDesk data on this Mac?",
                                        isPresented: $showDeleteAllConfirm) {
                        Button("Delete everything", role: .destructive) {
                            if let error = appState.deleteAllData() {
                                deleteAllMessage = error
                            } else {
                                deleteAllMessage = "All your NotchDesk data on this Mac was deleted. NotchDesk is back to a fresh install."
                            }
                            refreshBackups()
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This permanently deletes your notes, clipboard history (including trash), tasks, snippets, workspaces, automation recipes, shelf references, notification history, saved crash reports and backups on this Mac, and resets every setting. It cannot be undone. There is no account and no server copy — this really is everything.")
                    }
                if let deleteAllMessage {
                    Text(deleteAllMessage).font(.caption).foregroundStyle(.secondary)
                }
                if backups.isEmpty {
                    Text("No backups yet — NotchDesk keeps a backup before every database migration, and damaged databases moved aside by recovery.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Backups — restoring one replaces the current database (your current data is moved aside first, so a bad restore never destroys it). Settings and hotkeys are not in a backup and stay as they are.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(backups, id: \.url) { backup in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(backup.name).font(.caption)
                                Text("\(backup.modifiedAt.formatted(date: .abbreviated, time: .shortened)) · \(ByteCountFormatter.string(fromByteCount: backup.sizeBytes, countStyle: .file))")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Restore") { restoreTarget = backup }.buttonStyle(.bordered)
                        }
                    }
                    if let restoreMessage {
                        Text(restoreMessage).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .onAppear {
                // First open used to show "Not asked" for
                // permissions already granted — re-read when the
                // section appears, not only on the manual
                // re-check button (and on become-active, in
                // appDelegate, for grants made while away).
                appState.permissions.recheckAll()
            }
            Section("Diagnostics") {
                // Crash reporting, opt-in and local-only.
                // The copy must never claim a report is sent:
                // There is no upload, by design, until a
                // backend decision exists. no analytics
                // toggle — there is no analytics to toggle.
                Toggle("Save crash reports on this Mac", isOn: $settings.crashReportsEnabled)
                    .onChange(of: appState.settings.crashReportsEnabled) { _, enabled in
                        appState.crashReporter.setEnabled(enabled)
                        appState.settings.save()
                    }
                Text("Off unless you turn it on. If NotchDesk crashes while this is on, it saves a small report on this Mac: the time, app and macOS versions, the kind of crash, and where in the code it happened. It never contains your clipboard, notes, tasks, files or searches. Reports are NOT sent anywhere — there is no upload. You can read one, save a copy and share it with support yourself, or delete it. Turning this off stops new reports; ones already saved stay until you delete them. NotchDesk collects no analytics, so there is no analytics switch.")
                    .font(.caption).foregroundStyle(.secondary)
                if crashReporter.reports.isEmpty {
                    Text(appState.settings.crashReportsEnabled
                         ? "No crash reports saved. That’s the outcome everyone wants."
                         : "No crash reports saved.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(crashReporter.reports) { report in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(report.kind).font(.caption)
                                Text(report.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Save a copy…") { saveCrashReportCopy(report) }
                                .buttonStyle(.bordered)
                            Button(role: .destructive) {
                                diagnosticsMessage = appState.crashReporter.deleteReport(report)
                                    ?? "Report deleted."
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Delete crash report from \(report.date.formatted(date: .abbreviated, time: .shortened))")
                        }
                    }
                    Button("Delete all crash reports", role: .destructive) {
                        diagnosticsMessage = appState.crashReporter.deleteAllReports()
                            ?? "All crash reports deleted."
                    }.buttonStyle(.bordered)
                }
                if let diagnosticsMessage {
                    Text(diagnosticsMessage).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Updates") {
                // Sparkle updates. The version
                // and the state come from the service, never a
                // re-typed string, so the section can never claim
                // A version the app is not running. Every state
                // names what happened and what the user can do —
                // no raw errors, no dead ends ("update
                // failed"). The Install button asks Sparkle to
                // show its update window; this file never
                // downloads or installs anything itself.
                Text("NotchDesk \(updates.appVersionDisplay)")
                    .font(.headline)
                Text(updates.stateText)
                    .font(.callout).foregroundStyle(.secondary)
                // A background check that failed: the state
                // stays as it was (never an error pop-up for
                // A check the user did not ask for), but the
                // failure is shown here — never silent. In the
                // .failed state, stateText already carries it.
                if case .failed = updates.state {
                    EmptyView()
                } else if let error = updates.lastCheckError {
                    Text("Last check failed: \(error)").font(.caption).foregroundStyle(.orange)
                }
                if case .updateAvailable(let available, _) = updates.state {
                    HStack {
                        Button("Install Update") { updates.installAvailableUpdate() }
                            .buttonStyle(.borderedProminent)
                        if let notesURL = available.releaseNotesURL {
                            Button("What’s new") { _ = NSWorkspace.shared.open(notesURL) }
                                .buttonStyle(.bordered)
                        }
                        Button("Not now") { updates.dismissAvailableUpdate() }
                            .buttonStyle(.bordered)
                    }
                }
                // Pattern: date AND time — a date alone
                // cannot tell a user whether the check predates
                // the release they just heard about. The up-to-
                // date state already embeds the time in its text,
                // and so does the newer-version-needs-newer-mac
                // state — neither gets the line twice.
                if case .upToDate = updates.state { /* already shown */ }
                else if case .newerVersionNeedsNewerMac = updates.state { /* already shown */ }
                else if let lastCheckAt = updates.lastCheckAt {
                    Text("Last checked \(lastCheckAt.formatted(date: .abbreviated, time: .shortened)).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Check for updates automatically", isOn: $settings.updateCheckAutomatically)
                    .onChange(of: appState.settings.updateCheckAutomatically) { _, _ in
                        updates.applyAutomaticChecksSetting()
                    }
                    // Disabled — not hidden — when updates are
                    // not configured, matching the Check-button rule
                    // above ("a button that can never check is a dead
                    // end"). The preference is real and must survive
                    // to configuration, so it stays visible; it just
                    // cannot be flipped while there is nothing to
                    // check for.
                    .disabled(!updates.isConfigured)
                if updates.isConfigured {
                    Button("Check for Updates") { updates.checkNow() }
                        .buttonStyle(.bordered)
                        .disabled(updates.state == .checking)
                }
                // When unconfigured there is deliberately no
                // check button: a button that can never check is
                // A dead end, and the state text above already
                // says updates are not set up yet.
            }
            Section("About") {
                // The version comes from the service, never a
                // re-typed string — the Updates section above does
                // the same, and a hard-coded "1.0" here would still
                // say 1.0 after the first update to 1.1 while the
                // section above says 1.1.
                Text("NotchDesk \(updates.appVersionDisplay) — macOS 26 only. Your Mac, one glance away. Free and open source (MIT).")
                Button("Replay onboarding tour") { showOnboarding = true }
            }
        }
        .listStyle(.plain)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showOnboarding) {
            // Replaying the tour marks completion only on
            // an explicit Finish/Skip tap, never on dismissal —
            // dismissing a replay must not consume a first run
            // that was never seen.
            OnboardingView(isPresented: $showOnboarding, appState: appState) {
                appState.settings.onboardingCompleted = true
                appState.settings.save()
            }
        }
        // The theme applied to the notch panel only; the
        // Settings window ignored it. Every surface follows.
        .preferredColorScheme(settings.theme.colorScheme)
        .onAppear { refreshBackups() }
        .confirmationDialog("Restore this backup?", isPresented: Binding(
            get: { restoreTarget != nil },
            set: { if !$0 { restoreTarget = nil } })) {
                Button("Restore backup", role: .destructive) {
                    if let backup = restoreTarget {
                        if let error = appState.restoreBackup(backup) {
                            restoreMessage = "Couldn’t restore that backup: \(error) Your current data is untouched."
                        } else {
                            restoreMessage = "Restored “\(backup.name)”. Your previous database was moved aside into Backups, so you can restore back to it."
                        }
                        restoreTarget = nil
                        refreshBackups()
                    }
                }
                Button("Cancel", role: .cancel) { restoreTarget = nil }
            } message: {
                Text("“\(restoreTarget?.name ?? "")” replaces the current database — notes, clipboard, tasks, snippets, workspaces, automation and notifications all go back to how they were when the backup was made. Your current database is moved aside first, not deleted, so you can restore back to it. Settings and hotkeys are not in the backup and stay as they are.")
            }
    }

    /// Plain-language calendar state for the Calendar section:
    /// The state is the truth, so the text names the grant exactly
    /// instead of a generic "connected".
    private var calendarStateText: String {
        switch calendar.accessState {
        case .notAsked:
            return "Not connected — NotchDesk hasn’t asked for calendar access yet."
        case .granted:
            // When the fetch hit the cap, the count is a
            // floor — the agenda shows the earliest 200 only.
            if calendar.didHitCap {
                return "Connected — \(calendar.events.count)+ upcoming events in the next 7 days — showing the first \(CalendarService.fetchCap)."
            }
            return calendar.events.isEmpty
                ? "Connected — showing events from your calendars."
                : "Connected — \(calendar.events.count) upcoming event\(calendar.events.count == 1 ? "" : "s") in the next 7 days."
        case .writeOnly:
            return "Write-only access — NotchDesk can create events, but it can’t show them until you grant Full Access."
        case .denied:
            return "Calendar access is off — NotchDesk can’t read your calendar."
        }
    }

    /// Exports all NotchDesk data as one JSON bundle (
    /// /F22): DataExport carries every section — notes
    /// incl. trash, tasks, clipboard incl. trash, snippets,
    /// Workspaces, automation recipes + runs, shelf references,
    /// Notification history, pinned projects, hotkeys and every
    /// setting. An encode or write failure is shown under the
    /// button, never swallowed: the old code `return`ed on an
    /// encode failure and `try?`d the write, so a failed export
    /// looked done. Cancelling the save panel is not a failure
    /// and shows nothing. Export is explicit and local, and
    /// never uploaded.
    private func exportData() {
        let export: DataExport
        let data: Data
        do {
            export = DataExport.build(appState: appState)
            data = try export.encode()
        } catch {
            exportMessage = "Couldn’t prepare the export: \(error.localizedDescription)"
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "notchdesk-export.json"
        panel.allowedContentTypes = [UTType.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url)
            exportMessage = "Exported all your NotchDesk data to \(url.lastPathComponent)."
        } catch {
            exportMessage = "Couldn’t write the export: \(error.localizedDescription)"
        }
    }
}

/// Onboarding: ≤3 skippable screens, no account, no email.
/// The aha moment: copy something → hotkey → see it.
/// First-run tour: three skippable screens —
/// what NotchDesk is, your hotkey (with the conflict check and
/// one-click fix), and try-it. `onFinish` is called only by an
/// explicit Finish/Skip/Try-it tap; dismissing the sheet any
/// other way (Esc) does not mark onboarding complete, so a
/// first run that was dismissed unseen shows again next launch
/// instead of being silently consumed.
struct OnboardingView: View {
    @Binding var isPresented: Bool
    @ObservedObject var appState: AppState
    var onFinish: () -> Void
    @State private var step = 0

    private var notchShortcut: String {
        appState.hotkeyManager?.shortcut(for: .toggleNotch).description
            ?? appState.settings.notchShortcut.description
    }

    var body: some View {
        VStack(spacing: 16) {
            switch step {
            case 0: welcomeStep
            case 1: hotkeyStep
            default: tryItStep
            }
            HStack {
                Button("Skip tour") { finish() }.buttonStyle(.plain)
                Spacer()
                // Steps 2–3 can go back — a user who tapped
                // through used to have to dismiss and replay the
                // whole tour to re-read step 0/1.
                if step > 0 {
                    Button("Back") { step -= 1 }.buttonStyle(.bordered)
                }
                Text("\(step + 1) of 3").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if step < 2 {
                    Button("Continue") { step += 1 }.buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(32)
        .frame(width: 420)
    }

    private var welcomeStep: some View {
        VStack(spacing: 16) {
            Text("NotchDesk").font(.largeTitle).bold()
            Text("Your Mac, one glance away.").font(.headline)
            Text("Press \(notchShortcut) anywhere to open the notch. Copy something, press the hotkey, and it is right there — clipboard, notes, search, focus, all in one place.")
                .multilineTextAlignment(.center)
            Text("Free and open source. No account, no email, nothing uploaded. Permissions are asked only when you first use the feature that needs them.")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    /// The hotkey step: the live shortcut,
    /// and — if another app already owns a NotchDesk shortcut —
    /// the conflict named with a one-click alternative, instead
    /// of a hotkey that silently never fires.
    private var hotkeyStep: some View {
        VStack(spacing: 12) {
            Text("Your hotkey").font(.title2).bold()
            Text(notchShortcut).font(.system(size: 28, weight: .bold, design: .rounded)).monospaced()
            Text("Press it anywhere to open and close NotchDesk. You can change every shortcut later in Settings → Shortcuts.")
                .multilineTextAlignment(.center)
            if appState.hotkeyConflictLines.isEmpty {
                Label("No shortcut conflicts — every NotchDesk hotkey registered cleanly.",
                      systemImage: "checkmark.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else {
                ForEach(appState.hotkeyConflictLines, id: \.self) { line in
                    Label(line, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
                ForEach(HotkeyManager.Action.allCases, id: \.self) { action in
                    if appState.hotkeyManager?.failedActions.contains(action) == true,
                       let alternative = appState.hotkeyAlternatives(for: action).first {
                        Button("Use \(alternative.description) for \(action.title) instead") {
                            _ = appState.hotkeyManager?.rebind(action: action, to: alternative)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    private var tryItStep: some View {
        VStack(spacing: 16) {
            Text("Try it").font(.title2).bold()
            Text("Copy anything, press \(notchShortcut), and it is in Clipboard. Or start with a sample note:")
                .multilineTextAlignment(.center)
            Button("Try it with a sample note") {
                // The sample note must actually be shown —
                // selected in the Notes panel with the panel
                // expanded. The old code created it, switched the
                // (collapsed) panel and dismissed, so the aha
                // moment never appeared. The body names the live
                // Shortcut, not a hardcoded ⌥Space.
                let note = appState.notes.create(body: "# Welcome to NotchDesk\n\nPress \(notchShortcut) anywhere to open the notch.\n\n- Copy something and it appears in Clipboard\n- Type in Search to find apps, files and notes\n- Start a focus session from the Focus panel")
                appState.pendingNoteID = note.id
                appState.activePanel = .notes
                appState.expandPanel()
                finish()
            }.buttonStyle(.bordered)
            Button("Start using NotchDesk") { finish() }.buttonStyle(.borderedProminent)
        }
    }

    private func finish() {
        onFinish()
        isPresented = false
    }
}
