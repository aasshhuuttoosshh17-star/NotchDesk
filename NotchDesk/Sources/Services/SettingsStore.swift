import Combine
import Foundation
import NotchDeskCore

/// One favourite app in the Home launcher. Bundle ID is the
/// identity (survives the app moving); path is the fallback for
/// apps LaunchServices can't resolve by ID, and name is cached
/// for display in Settings even if the app is later uninstalled.
struct LauncherApp: Codable, Equatable, Identifiable {
    var bundleID: String
    var path: String
    var name: String

    var id: String { bundleID.isEmpty ? path : bundleID }

    static let defaults: [LauncherApp] = [
        LauncherApp(bundleID: "com.apple.Terminal",
                    path: "/System/Applications/Utilities/Terminal.app",
                    name: "Terminal"),
        LauncherApp(bundleID: "com.apple.calculator",
                    path: "/System/Applications/Calculator.app",
                    name: "Calculator"),
    ]

    /// Home's time zone is 176pt wide; six logos is the most that
    /// fits without shrinking them into invisibility.
    static let maxCount = 6
}

/// All user settings, persisted in UserDefaults. Every property saves
/// itself on change; there is no separate "apply" step to forget.
final class SettingsStore: ObservableObject, @unchecked Sendable {
    private let defaults: UserDefaults
    private var loading = true

    /// The exact values the Settings pickers offer. Stored
    /// values snap to the nearest of these at load, on every
    /// set, and again on save, so a picker can never be left
    /// with a selection that matches no option.
    static let panelWidthOptions = [540, 560, 600]
    static let pollSecondOptions = [1, 2, 5]
    static let clipMaxOptions = [50, 200, 500]

    static func snapped(_ value: Int, to options: [Int]) -> Int {
        // Clamp first: abs() of a hand-edited Int.min traps.
        let value = min(max(value, -1_000_000), 1_000_000)
        return options.min(by: { abs($0 - value) < abs($1 - value) })
            ?? value
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func bool(_ key: String, _ fallback: Bool) -> Bool {
            defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
        }
        func int(_ key: String, _ fallback: Int) -> Int {
            defaults.object(forKey: key) == nil ? fallback : defaults.integer(forKey: key)
        }
        showInMenuBar = bool("nd.showInMenuBar", true)
        launchAtLogin = bool("nd.launchAtLogin", false)
        hoverExpand = bool("nd.hoverExpand", true)
        collapseOnOutsideClick = bool("nd.collapseOnOutsideClick", true)
        showOverFullScreen = bool("nd.showOverFullScreen", true)
        // Clamp AND snap every picker-backed numeric setting
        // at load: a hand-edited or corrupt defaults value
        // must not balloon the panel, spin a poll timer, or
        // unbound the clip store — and a value between picker
        // options (550, 3 seconds, 100 texts) left the picker
        // showing no selection at all. Widths below 540 clip
        // the Home layout; 600 is the widest option offered.
        panelWidth = Self.snapped(int("nd.panelWidth", 560),
                                  to: Self.panelWidthOptions)
        let storedAppearance = defaults.string(forKey: "nd.appearance") ?? "glass"
        appearance = ["glass", "black"].contains(storedAppearance)
            ? storedAppearance : "glass"
        reduceMotion = bool("nd.reduceMotion", false)
        let storedClockFormat = defaults.string(forKey: "nd.clockFormat") ?? "auto"
        clockFormat = ["auto", "12", "24"].contains(storedClockFormat)
            ? storedClockFormat : "auto"
        showDate = bool("nd.showDate", true)
        showArtwork = bool("nd.showArtwork", true)
        showWeather = bool("nd.showWeather", true)
        showLyrics = bool("nd.showLyrics", true)
        showLauncher = bool("nd.showLauncher", true)
        // Absent key = never customised, keep Terminal + Calculator.
        // A stored empty list is a deliberate choice and is respected.
        if let data = defaults.data(forKey: "nd.launcherApps"),
           let decoded = try? JSONDecoder().decode([LauncherApp].self, from: data) {
            // Dedupe by identity at load (first wins): a
            // hand-edited or doubly-written list with the same
            // app twice broke ForEach identity in Settings and
            // Home, and remove-by-index could take the wrong
            // row. The add path already refuses duplicates.
            var seen = Set<String>()
            launcherApps = Array(decoded
                .filter { seen.insert($0.id).inserted }
                .prefix(LauncherApp.maxCount))
        } else {
            launcherApps = LauncherApp.defaults
        }
        spotifyPollSeconds = Self.snapped(int("nd.spotifyPollSeconds", 1),
                                          to: Self.pollSecondOptions)
        keepLastSong = bool("nd.keepLastSong", true)
        let storedClipClickAction = defaults.string(forKey: "nd.clipClickAction") ?? "copy"
        clipClickAction = ["copy", "paste"].contains(storedClipClickAction)
            ? storedClipClickAction : "copy"
        clipMaxItems = Self.snapped(int("nd.clipMaxItems", 200),
                                    to: Self.clipMaxOptions)
        collapseAfterCopy = bool("nd.collapseAfterCopy", false)
        statsRefreshSeconds = Self.snapped(int("nd.statsRefreshSeconds", 1),
                                           to: Self.pollSecondOptions)
        showPerCore = bool("nd.showPerCore", true)
        // Validate against the known models: a hand-edited or
        // stale raw value (a model Google retired, an older
        // build's name) must fall back to the default rather
        // than send an unknown model ID on every chat. Only
        // the model choice lives here — the API key itself is
        // in the Keychain, never in UserDefaults.
        let storedStarviiModel = defaults.string(forKey: "nd.starviiModel")
            ?? GeminiModel.default.rawValue
        starviiModel = GeminiModel.allCases.map(\.rawValue)
            .contains(storedStarviiModel)
            ? storedStarviiModel : GeminiModel.default.rawValue
        starviiPrivacyAcknowledged = bool("nd.starviiPrivacyAcknowledged", false)
        updateCheckAutomatically = bool("nd.updateCheckAutomatically", true)
        updateLastCheckAt = defaults.object(forKey: "nd.updateLastCheckAt") as? Date
        // One-time shortcut migration: the old default, ⌥Space,
        // is also claimed by AI-assistant/launcher apps (Gemini,
        // ChatGPT, Raycast), so one press opened NotchDesk and
        // the other app together. Move a stored legacy toggle
        // binding to the new ⌃⌥⌘Space default exactly once; the
        // flag means a user who deliberately records a legacy
        // combination again afterwards keeps it.
        if !defaults.bool(forKey: "nd.toggleShortcutMovedToHyperSpace") {
            defaults.set(true,
                         forKey: "nd.toggleShortcutMovedToHyperSpace")
            let storedToggle = defaults.string(
                forKey: "nd.toggleShortcut")
            if HotkeyConflict.legacyNotchShortcuts
                .map(\.encoded).contains(storedToggle ?? "") {
                defaults.set(
                    HotkeyConflict.defaultNotchShortcut.encoded,
                    forKey: "nd.toggleShortcut")
            }
        }
        // Validate stored bindings at load, in order, against
        // each other: require ⌘/⌥/⌃, a known key, not
        // macOS-reserved, and no duplicate across actions. An
        // invalid stored value (hand-edited defaults, an older
        // build's bug) falls back to that action's default —
        // and if the default itself now collides with an
        // earlier custom binding, to the first suggested
        // alternative that passes, so two actions never end up
        // bound to the same keys.
        var claimed: [String: HotkeyConflict.Shortcut] = [:]
        func validated(_ key: String, title: String,
                       fallback: HotkeyConflict.Shortcut)
            -> HotkeyConflict.Shortcut {
            let stored = HotkeyConflict.Shortcut(
                encoded: defaults.string(forKey: key) ?? "")
            let chosen: HotkeyConflict.Shortcut
            if let stored,
               HotkeyConflict.check(stored, existing: claimed) == .ok {
                chosen = stored
            } else if HotkeyConflict.check(fallback, existing: claimed) == .ok {
                chosen = fallback
            } else {
                chosen = HotkeyConflict.suggestedAlternatives(
                    for: fallback, existing: claimed).first ?? fallback
            }
            claimed[title] = chosen
            return chosen
        }
        toggleShortcut = validated(
            "nd.toggleShortcut", title: "Open / close NotchDesk",
            fallback: HotkeyConflict.defaultNotchShortcut)
        saveClipShortcut = validated(
            "nd.saveClipShortcut", title: "Save new text (Clipboard)",
            fallback: HotkeyConflict.Shortcut(option: true, shift: true, key: "v"))
        playPauseShortcut = validated(
            "nd.playPauseShortcut", title: "Spotify play / pause",
            fallback: HotkeyConflict.Shortcut(option: true, key: "p"))
        loading = false
    }

    // General / panel
    @Published var showInMenuBar: Bool { didSet { save() } }
    @Published var launchAtLogin: Bool { didSet { save() } }
    @Published var hoverExpand: Bool { didSet { save() } }
    @Published var collapseOnOutsideClick: Bool { didSet { save() } }
    /// Panel joins every Space and floats over full-screen apps.
    @Published var showOverFullScreen: Bool { didSet { save() } }
    /// Expanded panel width in points (540 / 560 / 600).
    @Published var panelWidth: Int {
        didSet {
            panelWidth = Self.snapped(panelWidth,
                                      to: Self.panelWidthOptions)
            save()
        }
    }
    /// "glass" (dark Liquid Glass) or "black" (solid black).
    @Published var appearance: String {
        didSet {
            if !["glass", "black"].contains(appearance) {
                appearance = "glass"
            }
            save()
        }
    }
    @Published var reduceMotion: Bool { didSet { save() } }

    // Clock
    /// "auto" (locale), "12", or "24".
    @Published var clockFormat: String {
        didSet {
            if !["auto", "12", "24"].contains(clockFormat) {
                clockFormat = "auto"
            }
            save()
        }
    }
    @Published var showDate: Bool { didSet { save() } }

    // Home extras
    @Published var showWeather: Bool { didSet { save() } }
    @Published var showLyrics: Bool { didSet { save() } }
    @Published var showLauncher: Bool { didSet { save() } }
    @Published var launcherApps: [LauncherApp] {
        didSet {
            // Same dedupe + cap as load, on every set, so no
            // caller can put the list into a state Settings
            // and Home cannot render by identity.
            var seen = Set<String>()
            launcherApps = Array(launcherApps
                .filter { seen.insert($0.id).inserted }
                .prefix(LauncherApp.maxCount))
            save()
        }
    }

    // Spotify
    @Published var showArtwork: Bool { didSet { save() } }
    @Published var spotifyPollSeconds: Int {
        didSet {
            spotifyPollSeconds = Self.snapped(
                spotifyPollSeconds, to: Self.pollSecondOptions)
            save()
        }
    }
    /// Keep the last song on screen after Spotify quits.
    @Published var keepLastSong: Bool { didSet { save() } }

    // Saved clips
    /// "copy" or "paste".
    @Published var clipClickAction: String {
        didSet {
            if !["copy", "paste"].contains(clipClickAction) {
                clipClickAction = "copy"
            }
            save()
        }
    }
    @Published var clipMaxItems: Int {
        didSet {
            clipMaxItems = Self.snapped(clipMaxItems,
                                        to: Self.clipMaxOptions)
            save()
        }
    }
    @Published var collapseAfterCopy: Bool { didSet { save() } }

    // Stats
    @Published var statsRefreshSeconds: Int {
        didSet {
            statsRefreshSeconds = Self.snapped(
                statsRefreshSeconds, to: Self.pollSecondOptions)
            save()
        }
    }
    @Published var showPerCore: Bool { didSet { save() } }

    // Starvii (the API key is NOT here — Keychain only)
    /// Gemini model raw value; validated against GeminiModel
    /// at load, so it always names a known model.
    @Published var starviiModel: String {
        didSet {
            if !GeminiModel.allCases.map(\.rawValue)
                .contains(starviiModel) {
                starviiModel = GeminiModel.default.rawValue
            }
            save()
        }
    }
    /// True once the user has seen and accepted the Starvii
    /// privacy warning (chats go to Google; free-tier use).
    @Published var starviiPrivacyAcknowledged: Bool { didSet { save() } }

    // Updates (UpdateService reads/writes these)
    @Published var updateCheckAutomatically: Bool { didSet { save() } }
    var updateLastCheckAt: Date? { didSet { save() } }

    // Hotkeys
    @Published var toggleShortcut: HotkeyConflict.Shortcut { didSet { save() } }
    @Published var saveClipShortcut: HotkeyConflict.Shortcut { didSet { save() } }
    @Published var playPauseShortcut: HotkeyConflict.Shortcut { didSet { save() } }

    func save() {
        guard !loading else { return }
        let d = defaults
        d.set(showInMenuBar, forKey: "nd.showInMenuBar")
        d.set(launchAtLogin, forKey: "nd.launchAtLogin")
        d.set(hoverExpand, forKey: "nd.hoverExpand")
        d.set(collapseOnOutsideClick, forKey: "nd.collapseOnOutsideClick")
        d.set(showOverFullScreen, forKey: "nd.showOverFullScreen")
        d.set(Self.snapped(panelWidth, to: Self.panelWidthOptions),
              forKey: "nd.panelWidth")
        d.set(appearance, forKey: "nd.appearance")
        d.set(reduceMotion, forKey: "nd.reduceMotion")
        d.set(clockFormat, forKey: "nd.clockFormat")
        d.set(showDate, forKey: "nd.showDate")
        d.set(showArtwork, forKey: "nd.showArtwork")
        d.set(showWeather, forKey: "nd.showWeather")
        d.set(showLyrics, forKey: "nd.showLyrics")
        d.set(showLauncher, forKey: "nd.showLauncher")
        if let data = try? JSONEncoder().encode(launcherApps) {
            d.set(data, forKey: "nd.launcherApps")
        }
        d.set(Self.snapped(spotifyPollSeconds,
                           to: Self.pollSecondOptions),
              forKey: "nd.spotifyPollSeconds")
        d.set(keepLastSong, forKey: "nd.keepLastSong")
        d.set(clipClickAction, forKey: "nd.clipClickAction")
        d.set(Self.snapped(clipMaxItems, to: Self.clipMaxOptions),
              forKey: "nd.clipMaxItems")
        d.set(collapseAfterCopy, forKey: "nd.collapseAfterCopy")
        d.set(Self.snapped(statsRefreshSeconds,
                           to: Self.pollSecondOptions),
              forKey: "nd.statsRefreshSeconds")
        d.set(showPerCore, forKey: "nd.showPerCore")
        d.set(starviiModel, forKey: "nd.starviiModel")
        d.set(starviiPrivacyAcknowledged, forKey: "nd.starviiPrivacyAcknowledged")
        d.set(updateCheckAutomatically, forKey: "nd.updateCheckAutomatically")
        d.set(updateLastCheckAt, forKey: "nd.updateLastCheckAt")
        d.set(toggleShortcut.encoded, forKey: "nd.toggleShortcut")
        d.set(saveClipShortcut.encoded, forKey: "nd.saveClipShortcut")
        d.set(playPauseShortcut.encoded, forKey: "nd.playPauseShortcut")
    }

    func resetToDefaults() {
        // Literal defaults, matching init's fallbacks. The old
        // implementation built a throwaway SettingsStore on a
        // fresh UserDefaults suite and leaked that suite (a new
        // persistent domain on every reset, never removed).
        // `loading` suppresses the per-property save() so the
        // whole reset persists in one write at the end.
        loading = true
        showInMenuBar = true
        launchAtLogin = false
        hoverExpand = true
        collapseOnOutsideClick = true
        showOverFullScreen = true
        panelWidth = 560
        appearance = "glass"
        reduceMotion = false
        clockFormat = "auto"
        showDate = true
        showArtwork = true
        showWeather = true
        showLyrics = true
        showLauncher = true
        launcherApps = LauncherApp.defaults
        spotifyPollSeconds = 1
        keepLastSong = true
        clipClickAction = "copy"
        clipMaxItems = 200
        collapseAfterCopy = false
        statsRefreshSeconds = 1
        showPerCore = true
        starviiModel = GeminiModel.default.rawValue
        // Reset means defaults, so the privacy acknowledgement
        // goes back to false and the warning shows again next
        // time Starvii is opened. The API key is untouched —
        // it lives in the Keychain, not in settings.
        starviiPrivacyAcknowledged = false
        updateCheckAutomatically = true
        // The persisted last-check time is a setting too: a
        // reset that kept it left Settings showing a check the
        // reset claimed to clear.
        updateLastCheckAt = nil
        toggleShortcut = HotkeyConflict.defaultNotchShortcut
        saveClipShortcut = HotkeyConflict.Shortcut(option: true, shift: true, key: "v")
        playPauseShortcut = HotkeyConflict.Shortcut(option: true, key: "p")
        loading = false
        save()
    }
}
