import Combine
import Foundation
import SwiftUI
import NotchDeskCore

/// All user settings. UserDefaults-backed, with sane
/// defaults. Nothing here leaves the device.
/// Every @Published setting is persisted (the old store saved
/// only theme/clipboardPaused/launchAtLogin, and nothing ever called
/// save, so almost every setting reset on restart). Changes auto-save
/// (debounced 0.3 s) via an objectWillChange subscription, so views only
/// bind — they never have to remember to call save.
/// @unchecked Sendable: state is written on the main
/// queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class SettingsStore: ObservableObject, @unchecked Sendable {
    @Published var notchShortcut: HotkeyConflict.Shortcut = HotkeyConflict.defaultNotchShortcut
    @Published var searchShortcut: HotkeyConflict.Shortcut = HotkeyConflict.Shortcut(option: true, key: "s")
    @Published var noteShortcut: HotkeyConflict.Shortcut = HotkeyConflict.Shortcut(option: true, key: "n")
    @Published var pastePreviousShortcut: HotkeyConflict.Shortcut = HotkeyConflict.Shortcut(option: true, key: "p")
    /// Opens the Snippets panel.
    /// Default ⌥⇧S: free of the macOS-reserved list and of the other
    /// NotchDesk defaults (⌥Space / ⌥S / ⌥N / ⌥P). Rebindable in
    /// Settings like every other action.
    @Published var snippetsShortcut: HotkeyConflict.Shortcut = HotkeyConflict.Shortcut(option: true, shift: true, key: "s")
    /// Opens the Calendar panel (default Option-Shift-C).
    @Published var calendarShortcut: HotkeyConflict.Shortcut = HotkeyConflict.Shortcut(option: true, shift: true, key: "c")

    @Published var clipboardRetentionDays: Int = 30
    @Published var clipboardCapturePaused: Bool = false
    @Published var clipboardExcludedApps: [String] = []
    @Published var launchAtLogin: Bool = true
    /// Whether launchAtLogin was ever persisted: first run
    /// (no key) registers per the default; later launches sync
    /// the toggle from SMAppService instead of re-registering
    /// over a System Settings opt-out.
    private(set) var launchAtLoginPersisted = false
    @Published var showInMenuBar: Bool = true
    @Published var theme: Theme = .system
    @Published var reduceMotion: Bool = false
    @Published var timerWorkMinutes: Int = 25
    @Published var timerShortBreakMinutes: Int = 5
    @Published var timerLongBreakMinutes: Int = 15
    /// Focus mode — collapse the panel to the
    /// Pill when a focus session starts, so only the notch is
    /// visible while working. Off by default; the panel is
    /// never re-opened automatically when focus ends.
    @Published var hidePanelDuringFocus: Bool = false
    @Published var metricsRefreshSeconds: Int = 2
    @Published var shelfExpiryDays: Int = 7
    @Published var shelfMaxBytes: Int64 = 500 * 1024 * 1024
    @Published var searchIncludeFiles: Bool = true
    @Published var searchIncludeClipboard: Bool = true
    /// There is deliberately NO analytics
    /// setting — NotchDesk collects no analytics, and a toggle
    /// for a thing that does not exist is a dead control.
    /// If analytics ever ships it gets its own opt-in then.
    /// Crash reports: OFF by default, opt-in only (spec
    /// per-purpose unticked consent). When on, a
    /// privacy-safe report is saved on this Mac only; nothing
    /// is uploaded (see CrashReporter).
    @Published var crashReportsEnabled: Bool = false
    /// Dev Mode pinned project folders: paths the
    /// user chose in Dev Tools. Stored as plain paths; a folder that no
    /// longer exists shows as missing in the dashboard, never crashes.
    @Published var devPinnedProjects: [String] = []
    /// The active workspace: the workspace whose widgets
    /// the dashboard shows. Nil = no workspace active (the dashboard
    /// shows every widget). The service mirrors it in a @Published
    /// property (same pattern as DevModeService.pinnedProjects) so
    /// views observing the service redraw when it changes; the store
    /// stays the source of truth so it survives restarts.
    @Published var activeWorkspaceID: UUID?

    /// Notch pill position: the pill origin in screen
    /// coordinates, as last dragged by the user. Nil = centre under the
    /// camera housing on the screen with the mouse.
    @Published var notchPosition: CGPoint?
    /// First-run onboarding. False until the user
    /// finishes or skips the tour.
    @Published var onboardingCompleted: Bool = false
    /// Notification Centre: whether each kind is recorded
    /// in the in-app centre. Default true for every kind (a missing
    /// key reads as true, same pattern as searchIncludeFiles). These
    /// control the centre's history only — never the macOS system
    /// Notification permission, and never the timer's UN alert.
    @Published var notifyTimerEnabled: Bool = true
    @Published var notifyAutomationEnabled: Bool = true
    // NotifyCalendarEnabled / notifySystemEnabled were
    // removed — persisted and wired, but never shown in Settings
    // and never used (no producer posts.calendar or.system rows:
    // Decided the centre does not auto-post calendar rows,
    // and the system kind has no producer). Dead toggles that
    // could never be flipped. Their keys live on as legacy keys
    // in allOwned so a reset still cleans them.
    @Published var notifyTaskEnabled: Bool = true
    /// Updates: whether automatic update checks run.
    /// On by default; a missing key reads as true (the notify
    /// pattern), so a user upgrading from before gets
    /// checks. Turning it off stops both the service's
    /// background pre-check and Sparkle's daily schedule.
    @Published var updateCheckAutomatically: Bool = true
    /// Updates: when the last update check was
    /// attempted (any outcome), for the Settings "last checked"
    /// Line. Nil = never checked. Stored as seconds since 1970
    /// (the notchPosition two-Doubles pattern) — UserDefaults
    /// has no Date-typed setting in this store yet, and a Double
    /// survives a corrupted plist entry where a Date object
    /// would decode as nil anyway.
    @Published var updateLastCheckAt: Date?

    enum Theme: String, CaseIterable, Codable {
        case system, light, dark
        /// Nil = follow the system.
        var colorScheme: ColorScheme? {
            switch self { case .system: return nil; case .light: return .light; case .dark: return .dark }
        }
    }

    private let defaults: UserDefaults
    private var cancellables = Set<AnyCancellable>()

    /// `defaults` is injectable so tests can use a throwaway suite instead
    /// of the user's real preferences.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
        // Auto-save every change (debounced): no view has to call save.
        // ObjectWillChange fires BEFORE the change, so the debounced save
        // runs after the new value is in place.
        objectWillChange
            .debounce(for: .seconds(0.3), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.save() }
            .store(in: &cancellables)
    }

    // MARK: - Persistence

    private enum Key {
        static let theme = "notchdesk.theme"
        static let clipboardPaused = "notchdesk.clipboardPaused"
        static let launchAtLogin = "notchdesk.launchAtLogin"
        static let showInMenuBar = "notchdesk.showInMenuBar"
        static let clipboardRetentionDays = "notchdesk.clipboardRetentionDays"
        static let clipboardExcludedApps = "notchdesk.clipboardExcludedApps"
        static let reduceMotion = "notchdesk.reduceMotion"
        static let timerWorkMinutes = "notchdesk.timerWorkMinutes"
        static let timerShortBreakMinutes = "notchdesk.timerShortBreakMinutes"
        static let timerLongBreakMinutes = "notchdesk.timerLongBreakMinutes"
        static let hidePanelDuringFocus = "notchdesk.hidePanelDuringFocus"
        static let metricsRefreshSeconds = "notchdesk.metricsRefreshSeconds"
        static let shelfExpiryDays = "notchdesk.shelfExpiryDays"
        static let shelfMaxBytes = "notchdesk.shelfMaxBytes"
        static let searchIncludeFiles = "notchdesk.searchIncludeFiles"
        static let searchIncludeClipboard = "notchdesk.searchIncludeClipboard"
        // A NEW key, deliberately. The old
        // "notchdesk.crashReportsEnabled" defaulted to true and
        // save wrote it on any settings change, so a stored
        // true was never consent — no UI ever asked. Reading it
        // would treat every existing install as opted in. Only
        // A value under this key was set by the Diagnostics
        // toggle. The old key is cleaned up by reset (allOwned).
        static let crashReportsEnabled = "notchdesk.crashReports.optIn"
        static let notchPositionX = "notchdesk.notchPositionX"
        static let notchPositionY = "notchdesk.notchPositionY"
        static let onboardingCompleted = "notchdesk.onboardingCompleted"
        static let devPinnedProjects = "notchdesk.devPinnedProjects"
        static let activeWorkspaceID = "notchdesk.activeWorkspaceID"
        static let notifyTimerEnabled = "notchdesk.notify.timer"
        static let notifyAutomationEnabled = "notchdesk.notify.automation"
        static let notifyTaskEnabled = "notchdesk.notify.task"
        static let updateCheckAutomatically = "notchdesk.update.checkAutomatically"
        static let updateLastCheckAt = "notchdesk.update.lastCheckAt"
        static func shortcut(_ name: String) -> String { "notchdesk.shortcut.\(name)" }

        /// EVERY key this store owns. Reset removes exactly
        /// these — never a `notchdesk.` prefix sweep, which would
        /// also delete timer state and automation guards that
        /// other services store under the same prefix. If a
        /// setting is added above,
        /// its key MUST be added here (the persistence test
        /// covers the properties; this list is the reset scope).
        static let allOwned: [String] = [
            theme, clipboardPaused, launchAtLogin, showInMenuBar,
            clipboardRetentionDays, clipboardExcludedApps, reduceMotion,
            timerWorkMinutes, timerShortBreakMinutes, timerLongBreakMinutes,
            hidePanelDuringFocus,
            metricsRefreshSeconds, shelfExpiryDays, shelfMaxBytes,
            searchIncludeFiles, searchIncludeClipboard,
            crashReportsEnabled,
            // Legacy keys: the removed analytics flag
            // and the pre-consent crash flag. Reset removes them
            // so no dead value outlives the setting.
            "notchdesk.analyticsEnabled", "notchdesk.crashReportsEnabled",
            // The removed calendar/system notification
            // toggles — dead settings, kept here only so a reset
            // cleans the stale keys on installs that had them.
            "notchdesk.notify.calendar", "notchdesk.notify.system",
            notchPositionX, notchPositionY, onboardingCompleted,
            devPinnedProjects, activeWorkspaceID,
            notifyTimerEnabled, notifyAutomationEnabled,
            notifyTaskEnabled,
            // Legacy key: the removed billing-alert toggle.
            "notchdesk.notify.billing",
            updateCheckAutomatically, updateLastCheckAt,
            shortcut("notch"), shortcut("search"), shortcut("note"),
            shortcut("pastePrevious"), shortcut("snippets"), shortcut("calendar"),
        ]
    }

    private func load() {
        if let raw = defaults.string(forKey: Key.theme), let t = Theme(rawValue: raw) { theme = t }
        clipboardCapturePaused = defaults.bool(forKey: Key.clipboardPaused)
        if defaults.object(forKey: Key.launchAtLogin) == nil { launchAtLogin = true }
        else { launchAtLogin = defaults.bool(forKey: Key.launchAtLogin); launchAtLoginPersisted = true }
        if defaults.object(forKey: Key.showInMenuBar) == nil { showInMenuBar = true }
        else { showInMenuBar = defaults.bool(forKey: Key.showInMenuBar) }
        if defaults.object(forKey: Key.clipboardRetentionDays) != nil { clipboardRetentionDays = defaults.integer(forKey: Key.clipboardRetentionDays) }
        clipboardExcludedApps = defaults.stringArray(forKey: Key.clipboardExcludedApps) ?? []
        reduceMotion = defaults.bool(forKey: Key.reduceMotion)
        if defaults.object(forKey: Key.timerWorkMinutes) != nil { timerWorkMinutes = defaults.integer(forKey: Key.timerWorkMinutes) }
        if defaults.object(forKey: Key.timerShortBreakMinutes) != nil { timerShortBreakMinutes = defaults.integer(forKey: Key.timerShortBreakMinutes) }
        if defaults.object(forKey: Key.timerLongBreakMinutes) != nil { timerLongBreakMinutes = defaults.integer(forKey: Key.timerLongBreakMinutes) }
        hidePanelDuringFocus = defaults.bool(forKey: Key.hidePanelDuringFocus)
        if defaults.object(forKey: Key.metricsRefreshSeconds) != nil { metricsRefreshSeconds = defaults.integer(forKey: Key.metricsRefreshSeconds) }
        if defaults.object(forKey: Key.shelfExpiryDays) != nil { shelfExpiryDays = defaults.integer(forKey: Key.shelfExpiryDays) }
        if defaults.object(forKey: Key.shelfMaxBytes) != nil { shelfMaxBytes = Int64(defaults.integer(forKey: Key.shelfMaxBytes)) }
        if defaults.object(forKey: Key.searchIncludeFiles) == nil { searchIncludeFiles = true }
        else { searchIncludeFiles = defaults.bool(forKey: Key.searchIncludeFiles) }
        if defaults.object(forKey: Key.searchIncludeClipboard) == nil { searchIncludeClipboard = true }
        else { searchIncludeClipboard = defaults.bool(forKey: Key.searchIncludeClipboard) }
        // Missing key = never opted in = off.
        crashReportsEnabled = defaults.bool(forKey: Key.crashReportsEnabled)
        if let x = defaults.object(forKey: Key.notchPositionX) as? Double,
           let y = defaults.object(forKey: Key.notchPositionY) as? Double {
            notchPosition = CGPoint(x: x, y: y)
        }
        onboardingCompleted = defaults.bool(forKey: Key.onboardingCompleted)
        devPinnedProjects = defaults.stringArray(forKey: Key.devPinnedProjects) ?? []
        if let raw = defaults.string(forKey: Key.activeWorkspaceID) {
            activeWorkspaceID = UUID(uuidString: raw)
        }
        // Notification kinds: a missing key means enabled, so
        // A user upgrading from before gets every kind on.
        if defaults.object(forKey: Key.notifyTimerEnabled) != nil { notifyTimerEnabled = defaults.bool(forKey: Key.notifyTimerEnabled) }
        if defaults.object(forKey: Key.notifyAutomationEnabled) != nil { notifyAutomationEnabled = defaults.bool(forKey: Key.notifyAutomationEnabled) }
        if defaults.object(forKey: Key.notifyTaskEnabled) != nil { notifyTaskEnabled = defaults.bool(forKey: Key.notifyTaskEnabled) }
        // Updates: a missing key means automatic checks on.
        if defaults.object(forKey: Key.updateCheckAutomatically) != nil { updateCheckAutomatically = defaults.bool(forKey: Key.updateCheckAutomatically) }
        if let seconds = defaults.object(forKey: Key.updateLastCheckAt) as? Double {
            updateLastCheckAt = Date(timeIntervalSince1970: seconds)
        }
        notchShortcut = loadShortcut("notch", default: HotkeyConflict.defaultNotchShortcut)
        searchShortcut = loadShortcut("search", default: HotkeyConflict.Shortcut(option: true, key: "s"))
        noteShortcut = loadShortcut("note", default: HotkeyConflict.Shortcut(option: true, key: "n"))
        pastePreviousShortcut = loadShortcut("pastePrevious", default: HotkeyConflict.Shortcut(option: true, key: "p"))
        snippetsShortcut = loadShortcut("snippets", default: HotkeyConflict.Shortcut(option: true, shift: true, key: "s"))
        calendarShortcut = loadShortcut("calendar", default: HotkeyConflict.Shortcut(option: true, shift: true, key: "c"))
    }

    func save() {
        defaults.set(theme.rawValue, forKey: Key.theme)
        defaults.set(clipboardCapturePaused, forKey: Key.clipboardPaused)
        defaults.set(launchAtLogin, forKey: Key.launchAtLogin)
        launchAtLoginPersisted = true
        defaults.set(showInMenuBar, forKey: Key.showInMenuBar)
        defaults.set(clipboardRetentionDays, forKey: Key.clipboardRetentionDays)
        defaults.set(clipboardExcludedApps, forKey: Key.clipboardExcludedApps)
        defaults.set(reduceMotion, forKey: Key.reduceMotion)
        defaults.set(timerWorkMinutes, forKey: Key.timerWorkMinutes)
        defaults.set(timerShortBreakMinutes, forKey: Key.timerShortBreakMinutes)
        defaults.set(timerLongBreakMinutes, forKey: Key.timerLongBreakMinutes)
        defaults.set(hidePanelDuringFocus, forKey: Key.hidePanelDuringFocus)
        defaults.set(metricsRefreshSeconds, forKey: Key.metricsRefreshSeconds)
        defaults.set(shelfExpiryDays, forKey: Key.shelfExpiryDays)
        defaults.set(Int(shelfMaxBytes), forKey: Key.shelfMaxBytes)
        defaults.set(searchIncludeFiles, forKey: Key.searchIncludeFiles)
        defaults.set(searchIncludeClipboard, forKey: Key.searchIncludeClipboard)
        defaults.set(crashReportsEnabled, forKey: Key.crashReportsEnabled)
        if let pos = notchPosition {
            defaults.set(pos.x, forKey: Key.notchPositionX)
            defaults.set(pos.y, forKey: Key.notchPositionY)
        } else {
            defaults.removeObject(forKey: Key.notchPositionX)
            defaults.removeObject(forKey: Key.notchPositionY)
        }
        defaults.set(onboardingCompleted, forKey: Key.onboardingCompleted)
        defaults.set(devPinnedProjects, forKey: Key.devPinnedProjects)
        defaults.set(notifyTimerEnabled, forKey: Key.notifyTimerEnabled)
        defaults.set(notifyAutomationEnabled, forKey: Key.notifyAutomationEnabled)
        defaults.set(notifyTaskEnabled, forKey: Key.notifyTaskEnabled)
        defaults.set(updateCheckAutomatically, forKey: Key.updateCheckAutomatically)
        if let updateLastCheckAt {
            defaults.set(updateLastCheckAt.timeIntervalSince1970, forKey: Key.updateLastCheckAt)
        } else {
            defaults.removeObject(forKey: Key.updateLastCheckAt)
        }
        if let activeWorkspaceID {
            defaults.set(activeWorkspaceID.uuidString, forKey: Key.activeWorkspaceID)
        } else {
            defaults.removeObject(forKey: Key.activeWorkspaceID)
        }
        saveShortcut(notchShortcut, "notch")
        saveShortcut(searchShortcut, "search")
        saveShortcut(noteShortcut, "note")
        saveShortcut(pastePreviousShortcut, "pastePrevious")
        saveShortcut(snippetsShortcut, "snippets")
        saveShortcut(calendarShortcut, "calendar")
    }

    // Shortcuts are stored as "command+option+control+shift:key", e.g.
    // "option:space". The key part is the Shortcut.key string.
    private func saveShortcut(_ shortcut: HotkeyConflict.Shortcut, _ name: String) {
        var mods: [String] = []
        if shortcut.command { mods.append("command") }
        if shortcut.option { mods.append("option") }
        if shortcut.control { mods.append("control") }
        if shortcut.shift { mods.append("shift") }
        defaults.set("\(mods.joined(separator: "+")):\(shortcut.key)", forKey: Key.shortcut(name))
    }

    private func loadShortcut(_ name: String, default fallback: HotkeyConflict.Shortcut) -> HotkeyConflict.Shortcut {
        guard let raw = defaults.string(forKey: Key.shortcut(name)),
              let colon = raw.lastIndex(of: ":") else { return fallback }
        let mods = raw[..<colon].components(separatedBy: "+")
        let key = String(raw[raw.index(after: colon)...])
        guard !key.isEmpty else { return fallback }
        return HotkeyConflict.Shortcut(command: mods.contains("command"), option: mods.contains("option"),
                                       control: mods.contains("control"), shift: mods.contains("shift"), key: key)
    }

    /// Every persisted setting as strings: the data
    /// export must carry the user's whole configuration, not
    /// five hand-picked values — a backup that forgets the
    /// hotkeys, the excluded apps or the notification toggles
    /// is not "all my data". New settings MUST be added here
    /// as well as in save/load (the export test asserts the
    /// count, so a forgotten setting fails the test, not the
    /// user). Values are the stored forms (raw values, encoded
    /// shortcuts, comma-joined lists) so a future import can
    /// read them back without guessing.
    func exportDictionary() -> [String: String] {
        var out: [String: String] = [
            "theme": theme.rawValue,
            "clipboardRetentionDays": String(clipboardRetentionDays),
            "clipboardCapturePaused": String(clipboardCapturePaused),
            "clipboardExcludedApps": clipboardExcludedApps.joined(separator: ","),
            "launchAtLogin": String(launchAtLogin),
            "showInMenuBar": String(showInMenuBar),
            "reduceMotion": String(reduceMotion),
            "timerWorkMinutes": String(timerWorkMinutes),
            "timerShortBreakMinutes": String(timerShortBreakMinutes),
            "timerLongBreakMinutes": String(timerLongBreakMinutes),
            "hidePanelDuringFocus": String(hidePanelDuringFocus),
            "metricsRefreshSeconds": String(metricsRefreshSeconds),
            "shelfExpiryDays": String(shelfExpiryDays),
            "shelfMaxBytes": String(shelfMaxBytes),
            "searchIncludeFiles": String(searchIncludeFiles),
            "searchIncludeClipboard": String(searchIncludeClipboard),
            "crashReportsEnabled": String(crashReportsEnabled),
            "onboardingCompleted": String(onboardingCompleted),
            "devPinnedProjects": devPinnedProjects.joined(separator: ","),
            "updateCheckAutomatically": String(updateCheckAutomatically),
            "notifyTimerEnabled": String(notifyTimerEnabled),
            "notifyAutomationEnabled": String(notifyAutomationEnabled),
            "notifyTaskEnabled": String(notifyTaskEnabled),
        ]
        if let pos = notchPosition {
            out["notchPosition"] = "\(pos.x),\(pos.y)"
        }
        if let id = activeWorkspaceID {
            out["activeWorkspaceID"] = id.uuidString
        }
        if let last = updateLastCheckAt {
            out["updateLastCheckAt"] = String(last.timeIntervalSince1970)
        }
        out["shortcut.notch"] = notchShortcut.encoded
        out["shortcut.search"] = searchShortcut.encoded
        out["shortcut.note"] = noteShortcut.encoded
        out["shortcut.pastePrevious"] = pastePreviousShortcut.encoded
        out["shortcut.snippets"] = snippetsShortcut.encoded
        out["shortcut.calendar"] = calendarShortcut.encoded
        return out
    }

    /// Whether a notification kind is recorded in the in-app centre
    /// . Read by NotificationService via AppState's
    /// isEnabledProvider — the service never reads SettingsStore
    /// directly, so tests can inject the provider.
    func notificationsEnabled(for kind: AppNotification.Kind) -> Bool {
        switch kind {
        case .timer: return notifyTimerEnabled
        case .automation: return notifyAutomationEnabled
        case .task: return notifyTaskEnabled
        // .calendar and .system have no producer yet
        // (F18: the centre does not auto-post calendar rows; the
        // System kind has no producer) and no toggle — nothing
        // posts them, so this is false until a producer and a
        // toggle exist for the kind.
        case .calendar, .system: return false
        }
    }

    /// Resets ONLY this store's settings. It must never
    /// touch timer state or automation guards — those live
    /// under the same `notchdesk.` prefix but belong to other
    /// services. Live
    /// systems (hotkeys, menu bar, launch-at-login, updates,
    /// active workspace) are re-applied by
    /// `AppState.resetSettings`, the only caller the UI uses.
    func resetToDefaults() {
        for key in Key.allOwned {
            defaults.removeObject(forKey: key)
        }
        // Reset in-memory values to the same first-run defaults, then save.
        notchShortcut = HotkeyConflict.defaultNotchShortcut
        searchShortcut = HotkeyConflict.Shortcut(option: true, key: "s")
        noteShortcut = HotkeyConflict.Shortcut(option: true, key: "n")
        pastePreviousShortcut = HotkeyConflict.Shortcut(option: true, key: "p")
        snippetsShortcut = HotkeyConflict.Shortcut(option: true, shift: true, key: "s")
        calendarShortcut = HotkeyConflict.Shortcut(option: true, shift: true, key: "c")
        clipboardRetentionDays = 30
        clipboardCapturePaused = false
        clipboardExcludedApps = []
        launchAtLogin = true
        showInMenuBar = true
        theme = .system
        reduceMotion = false
        timerWorkMinutes = 25
        timerShortBreakMinutes = 5
        timerLongBreakMinutes = 15
        hidePanelDuringFocus = false
        metricsRefreshSeconds = 2
        shelfExpiryDays = 7
        shelfMaxBytes = 500 * 1024 * 1024
        searchIncludeFiles = true
        searchIncludeClipboard = true
        crashReportsEnabled = false
        notchPosition = nil
        onboardingCompleted = false
        devPinnedProjects = []
        activeWorkspaceID = nil
        notifyTimerEnabled = true
        notifyAutomationEnabled = true
        notifyTaskEnabled = true
        updateCheckAutomatically = true
        updateLastCheckAt = nil
        save()
        // Reset means first-run semantics — save above
        // wrote the launch-at-login key and marked it persisted,
        // but a reset must leave it absent, as on a first launch:
        // The next launch treats launch-at-login as the default,
        // not as a choice the user made.
        defaults.removeObject(forKey: Key.launchAtLogin)
        launchAtLoginPersisted = false
    }
}
