import Combine
import Foundation
import NotchDeskCore

/// All user settings, persisted in UserDefaults. Every property saves
/// itself on change; there is no separate "apply" step to forget.
final class SettingsStore: ObservableObject, @unchecked Sendable {
    private let defaults: UserDefaults
    private var loading = true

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
        // Widths below 540 clip the Home layout; migrate old values.
        panelWidth = max(int("nd.panelWidth", 560), 540)
        appearance = defaults.string(forKey: "nd.appearance") ?? "glass"
        reduceMotion = bool("nd.reduceMotion", false)
        clockFormat = defaults.string(forKey: "nd.clockFormat") ?? "auto"
        showSeconds = bool("nd.showSeconds", false)
        showDate = bool("nd.showDate", true)
        showArtwork = bool("nd.showArtwork", true)
        showWeather = bool("nd.showWeather", true)
        showLyrics = bool("nd.showLyrics", true)
        showSpotifyInPill = bool("nd.showSpotifyInPill", true)
        spotifyPollSeconds = int("nd.spotifyPollSeconds", 1)
        clipClickAction = defaults.string(forKey: "nd.clipClickAction") ?? "copy"
        clipMaxItems = int("nd.clipMaxItems", 200)
        collapseAfterCopy = bool("nd.collapseAfterCopy", false)
        statsRefreshSeconds = int("nd.statsRefreshSeconds", 1)
        showPerCore = bool("nd.showPerCore", true)
        showStatsInPill = bool("nd.showStatsInPill", false)
        updateCheckAutomatically = bool("nd.updateCheckAutomatically", true)
        updateLastCheckAt = defaults.object(forKey: "nd.updateLastCheckAt") as? Date
        toggleShortcut = HotkeyConflict.Shortcut(encoded: defaults.string(forKey: "nd.toggleShortcut") ?? "")
            ?? HotkeyConflict.defaultNotchShortcut
        saveClipShortcut = HotkeyConflict.Shortcut(encoded: defaults.string(forKey: "nd.saveClipShortcut") ?? "")
            ?? HotkeyConflict.Shortcut(option: true, shift: true, key: "v")
        playPauseShortcut = HotkeyConflict.Shortcut(encoded: defaults.string(forKey: "nd.playPauseShortcut") ?? "")
            ?? HotkeyConflict.Shortcut(option: true, key: "p")
        loading = false
    }

    // General / panel
    @Published var showInMenuBar: Bool { didSet { save() } }
    @Published var launchAtLogin: Bool { didSet { save() } }
    @Published var hoverExpand: Bool { didSet { save() } }
    @Published var collapseOnOutsideClick: Bool { didSet { save() } }
    /// Expanded panel width in points (540 / 560 / 600).
    @Published var panelWidth: Int { didSet { save() } }
    /// "glass" (dark Liquid Glass) or "black" (solid black).
    @Published var appearance: String { didSet { save() } }
    @Published var reduceMotion: Bool { didSet { save() } }

    // Clock
    /// "auto" (locale), "12", or "24".
    @Published var clockFormat: String { didSet { save() } }
    @Published var showSeconds: Bool { didSet { save() } }
    @Published var showDate: Bool { didSet { save() } }

    // Home extras
    @Published var showWeather: Bool { didSet { save() } }
    @Published var showLyrics: Bool { didSet { save() } }

    // Spotify
    @Published var showArtwork: Bool { didSet { save() } }
    @Published var showSpotifyInPill: Bool { didSet { save() } }
    @Published var spotifyPollSeconds: Int { didSet { save() } }

    // Saved clips
    /// "copy" or "paste".
    @Published var clipClickAction: String { didSet { save() } }
    @Published var clipMaxItems: Int { didSet { save() } }
    @Published var collapseAfterCopy: Bool { didSet { save() } }

    // Stats
    @Published var statsRefreshSeconds: Int { didSet { save() } }
    @Published var showPerCore: Bool { didSet { save() } }
    @Published var showStatsInPill: Bool { didSet { save() } }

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
        d.set(panelWidth, forKey: "nd.panelWidth")
        d.set(appearance, forKey: "nd.appearance")
        d.set(reduceMotion, forKey: "nd.reduceMotion")
        d.set(clockFormat, forKey: "nd.clockFormat")
        d.set(showSeconds, forKey: "nd.showSeconds")
        d.set(showDate, forKey: "nd.showDate")
        d.set(showArtwork, forKey: "nd.showArtwork")
        d.set(showWeather, forKey: "nd.showWeather")
        d.set(showLyrics, forKey: "nd.showLyrics")
        d.set(showSpotifyInPill, forKey: "nd.showSpotifyInPill")
        d.set(spotifyPollSeconds, forKey: "nd.spotifyPollSeconds")
        d.set(clipClickAction, forKey: "nd.clipClickAction")
        d.set(clipMaxItems, forKey: "nd.clipMaxItems")
        d.set(collapseAfterCopy, forKey: "nd.collapseAfterCopy")
        d.set(statsRefreshSeconds, forKey: "nd.statsRefreshSeconds")
        d.set(showPerCore, forKey: "nd.showPerCore")
        d.set(showStatsInPill, forKey: "nd.showStatsInPill")
        d.set(updateCheckAutomatically, forKey: "nd.updateCheckAutomatically")
        d.set(updateLastCheckAt, forKey: "nd.updateLastCheckAt")
        d.set(toggleShortcut.encoded, forKey: "nd.toggleShortcut")
        d.set(saveClipShortcut.encoded, forKey: "nd.saveClipShortcut")
        d.set(playPauseShortcut.encoded, forKey: "nd.playPauseShortcut")
    }

    func resetToDefaults() {
        let fresh = SettingsStore(defaults: UserDefaults(suiteName: "nd.reset.\(UUID().uuidString)")!)
        showInMenuBar = fresh.showInMenuBar
        launchAtLogin = fresh.launchAtLogin
        hoverExpand = fresh.hoverExpand
        collapseOnOutsideClick = fresh.collapseOnOutsideClick
        panelWidth = fresh.panelWidth
        appearance = fresh.appearance
        reduceMotion = fresh.reduceMotion
        clockFormat = fresh.clockFormat
        showSeconds = fresh.showSeconds
        showDate = fresh.showDate
        showArtwork = fresh.showArtwork
        showWeather = fresh.showWeather
        showLyrics = fresh.showLyrics
        showSpotifyInPill = fresh.showSpotifyInPill
        spotifyPollSeconds = fresh.spotifyPollSeconds
        clipClickAction = fresh.clipClickAction
        clipMaxItems = fresh.clipMaxItems
        collapseAfterCopy = fresh.collapseAfterCopy
        statsRefreshSeconds = fresh.statsRefreshSeconds
        showPerCore = fresh.showPerCore
        showStatsInPill = fresh.showStatsInPill
        updateCheckAutomatically = fresh.updateCheckAutomatically
        toggleShortcut = fresh.toggleShortcut
        saveClipShortcut = fresh.saveClipShortcut
        playPauseShortcut = fresh.playPauseShortcut
        save()
    }
}
