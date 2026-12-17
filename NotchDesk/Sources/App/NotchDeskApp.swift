import AppKit
import Combine
import NotchDeskCore
import ServiceManagement
import SwiftUI

/// NotchDesk entry point.
/// The app is a menu-bar / floating-panel app: no main window, no Dock icon
/// by default (LSUIElement). The AppKit shell (NotchPanel + MenuBarShell)
/// Owns the window; SwiftUI owns the content.
@main
struct NotchDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var appState = AppState.shared

    var body: some Scene {
        // No WindowGroup: the notch panel is the UI. Settings is a window
        // opened on demand from the panel / menu bar.
        Settings {
            SettingsPanelView(appState: appState)
        }
    }
}

/// Shared app state, created once at launch.
/// Not MainActor-isolated: services dispatch UI updates to the main queue
/// themselves, so the state can be reached from the AppKit delegate and from
/// background service callbacks without Swift 6 isolation errors.
/// @unchecked Sendable for the same reason: the discipline is
/// that @Published writes happen on the main queue (services
/// hop there themselves; AppState's own background completions
/// hop via Task { @MainActor } / DispatchQueue.main).
final class AppState: ObservableObject, @unchecked Sendable {
    /// Single shared instance: the AppKit delegate and the SwiftUI scene
    /// must never hold two different states.
    /// Nonisolated(unsafe): a let singleton, initialised once by
    /// the runtime; AppState is deliberately reachable from the
    /// delegate and background service callbacks (see above), so
    /// @MainActor here would contradict the design.
    nonisolated(unsafe) static let shared = AppState()
    let settings = SettingsStore()
    let storage: Storage
    let clipboard: ClipboardService
    let notes: NotesService
    let tasks: TasksService
    let timer: TimerService
    let metrics: SystemMetricsService
    let media: MediaService
    let windows: WindowService
    let search: SearchService
    let shelf: FileShelfService
    let snippets: SnippetsService
    let workspaces: WorkspaceService
    let devMode: DevModeService
    let automation: AutomationService
    /// Calendar: opt-in EventKit calendar. Created last —
    /// it needs no storage and no other service, and it never asks
    /// for access in init (refresh only reads when already
    /// granted), so tests that construct an AppState never trigger
    /// A permission prompt.
    let calendar: CalendarService
    /// Notification Centre: the in-app history for timer
    /// alerts and automation results. Created from storage only, so
    /// it exists before the automation executor that posts to it.
    let notifications: NotificationService
    let permissions: PermissionsService
    /// Updates: Sparkle for the direct build. Created
    /// from Settings only — no storage, no other service, and it
    /// starts nothing in init (AppDelegate calls
    /// startAutomaticChecks at launch), so tests that
    /// construct an AppState never check for updates.
    let updates: UpdateService
    /// Keep Awake lives here, not in the Music panel view:
    /// The controller was a @StateObject in MusicPanelView, so leaving
    /// the panel destroyed it and silently released the power assertion.
    /// Owned by AppState, the assertion survives panel navigation.
    let keepAwake = KeepAwakeController()
    /// Output volume: the Quick Settings slider is a real
    /// coreAudio control, owned here for the same reason as Keep
    /// awake — the Music panel must not own the service that
    /// backs its own controls.
    let volume = VolumeService()
    /// Crash reporting: local-only, opt-in. Created
    /// inert — handlers install only when the Diagnostics
    /// toggle is on (applied in init + applySettingsToServices).
    let crashReporter = CrashReporter()

    /// The AppKit shell, set by AppDelegate after launch. Weak: the
    /// delegate owns the panel/menu bar/hotkeys; AppState only reaches
    /// them to drive expand/collapse from one place.
    weak var notchPanel: NotchPanel?
    weak var menuBar: MenuBarShell?
    weak var hotkeyManager: HotkeyManager? {
        didSet {
            // Registration failures (a shortcut another app
            // owns) republish as conflict lines for Settings and
            // onboarding. The delegate registers the defaults
            // before handing the manager over, so refresh once
            // here to pick up launch failures too.
            hotkeyManager?.onFailuresChanged = { [weak self] in
                self?.refreshHotkeyConflicts()
            }
            refreshHotkeyConflicts()
        }
    }

    /// Plain-words hotkey conflicts, empty when every
    /// Shortcut registered. Settings and onboarding show these
    /// with a one-click alternative — a hotkey that silently
    /// never fires is a glitch the user cannot diagnose.
    @Published private(set) var hotkeyConflictLines: [String] = []

    /// Workspaces whose restore shortcut failed to register
    /// , for the warning on the workspace row itself.
    @Published private(set) var failedWorkspaceShortcutIDs: Set<UUID> = []

    func refreshHotkeyConflicts() {
        guard let manager = hotkeyManager else {
            hotkeyConflictLines = []
            failedWorkspaceShortcutIDs = []
            return
        }
        failedWorkspaceShortcutIDs = manager.failedWorkspaceIDs
        var lines: [String] = []
        for action in HotkeyManager.Action.allCases where manager.failedActions.contains(action) {
            lines.append("\(manager.shortcut(for: action).description) (\(action.title)) could not be registered — another app may already use it.")
        }
        for name in manager.failedWorkspaceNames {
            lines.append("The \(name) workspace shortcut could not be registered — another app may already use it.")
        }
        hotkeyConflictLines = lines
    }

    /// One-click alternatives for a failed action shortcut
    /// , checked against the reserved list, the other
    /// actions and every workspace shortcut.
    func hotkeyAlternatives(for action: HotkeyManager.Action) -> [HotkeyConflict.Shortcut] {
        guard let manager = hotkeyManager else { return [] }
        var existing: [String: HotkeyConflict.Shortcut] = [:]
        for other in HotkeyManager.Action.allCases where other != action {
            existing[other.title] = manager.shortcut(for: other)
        }
        for workspace in workspaces.workspaces {
            if let shortcut = workspace.shortcut {
                existing["the \(workspace.name) workspace"] = shortcut
            }
        }
        return HotkeyConflict.suggestedAlternatives(for: manager.shortcut(for: action),
                                                    existing: existing)
    }

    private var cancellables = Set<AnyCancellable>()

    @Published var panelVisible = false
    @Published var showQuitConfirm = false
    /// The expanded panel's current size: full
    /// (560×480) on displays that fit it, compact (480×420) on
    /// small ones. Owned by AppState so the SwiftUI view and the
    /// NSPanel frame always agree — the window sets this before
    /// it resizes, and NotchPanelView sizes itself from it.
    @Published var expandedPanelSize = DesignTokens.panelSize
    @Published var activePanel: Panel = .dashboard
    /// The note to select when Notes next appears. Set by
    /// SearchService.perform(.openNote) and the other
    /// create-and-show paths; consumed (and cleared) by
    /// NotesPanelView via consumePendingNoteID. Nil in
    /// normal use.
    /// The ID used to never expire — set but unconsumed
    /// (the panel never switched, the note was trashed first),
    /// it reselected that note on a later, unrelated Notes
    /// visit. It is now stamped when set, ignored after
    /// `pendingNoteMaxAge`, and cleared when the panel
    /// collapses: every legitimate setter switches to Notes
    /// immediately, so a pending ID older than a few seconds
    /// or surviving a collapse is stale by definition.
    @Published var pendingNoteID: UUID? {
        didSet { pendingNoteSetAt = pendingNoteID == nil ? nil : Date() }
    }
    private(set) var pendingNoteSetAt: Date?
    static let pendingNoteMaxAge: TimeInterval = 10

    /// Takes the pending note ID if it is still fresh, clearing
    /// it either way. Returns nil when nothing is pending or
    /// the pending ID has expired.
    func consumePendingNoteID(now: Date = Date()) -> UUID? {
        guard let id = pendingNoteID else { return nil }
        let setAt = pendingNoteSetAt
        pendingNoteID = nil
        guard let setAt, now.timeIntervalSince(setAt) <= Self.pendingNoteMaxAge else {
            return nil
        }
        return id
    }

    /// The clipboard twin of pendingNoteID — the dashboard
    /// recent row for a clipboard item sets this and switches to
    /// the Clipboard panel, which scrolls to the item and
    /// highlights it. Same 10 s expiry as notes: a stale
    /// pending ID must never scroll on an unrelated visit.
    @Published var pendingClipboardItemID: UUID? {
        didSet { pendingClipboardItemSetAt = pendingClipboardItemID == nil ? nil : Date() }
    }
    private(set) var pendingClipboardItemSetAt: Date?

    /// Takes the pending clipboard item ID if still fresh,
    /// clearing it either way (pattern).
    func consumePendingClipboardItemID(now: Date = Date()) -> UUID? {
        guard let id = pendingClipboardItemID else { return nil }
        let setAt = pendingClipboardItemSetAt
        pendingClipboardItemID = nil
        guard let setAt, now.timeIntervalSince(setAt) <= Self.pendingNoteMaxAge else {
            return nil
        }
        return id
    }

    /// Clipboard action feedback shown in the Clipboard panel
    /// : paste denied / empty history from the hotkey, and
    /// Panel Paste results. Cleared when the panel disappears.
    @Published var clipboardActionMessage: String?

    /// Closure the Notes panel registers so AppKit lifecycle
    /// events can flush a pending note draft. The draft lives in
    /// NotesPanelView @State and the autosave is debounced 0.5 s, so
    /// typing then quitting inside the window would otherwise lose the
    /// keystrokes —.onDisappear is not guaranteed to run before
    /// termination. The view re-registers the closure on every draft /
    /// selection change so it always captures the current draft, and
    /// clears it in.onDisappear after flushing. Nil when the Notes
    /// Panel has never appeared, in which case the lifecycle flush is
    /// A no-op. Not @Published: no view observes it; AppDelegate calls
    /// it directly.
    var flushPendingNoteDraft: (() -> Void)?

    init() {
        let storage = Storage()
        self.storage = storage
        // Storage MUST be open before any service is created: every
        // service loads from SQLite in its init. Creating the services
        // first (as the old code did) made every load fail on a nil db
        // handle, so notes/tasks/clipboard always started empty even
        // though the data was on disk. Found while fixing.
        do {
            try storage.open()
            try storage.migrate()
        } catch {
            // Storage failure must never crash launch. The panel
            // shows the designed data-error state (
            // ): what happened, where the data is, Try again /
            // reveal in Finder / Move aside and start fresh.
            // Clipboard capture and automation are NOT started
            // while this is set (AppDelegate checks), so nothing
            // is captured into a database that cannot save it.
            appStateStorageError = error
        }
        self.clipboard = ClipboardService(storage: storage)
        self.notes = NotesService(storage: storage)
        self.tasks = TasksService(storage: storage)
        // Settings durations go INTO init — restore runs
        // there, and an expired phase must advance with the
        // user's durations, not the defaults. (applyConfig
        // below re-applies the same values for the settings-
        // change path; it is no longer the first application.)
        self.timer = TimerService(config: FocusTimer.Config(
            workSeconds: settings.timerWorkMinutes * 60,
            shortBreakSeconds: settings.timerShortBreakMinutes * 60,
            longBreakSeconds: settings.timerLongBreakMinutes * 60),
            storage: storage) // Session history rows.
        self.metrics = SystemMetricsService()
        self.media = MediaService()
        self.windows = WindowService()
        self.search = SearchService(storage: storage)
        self.shelf = FileShelfService(storage: storage)
        self.snippets = SnippetsService(storage: storage)
        self.permissions = PermissionsService()
        // Notification Centre: created here, before the
        // Automation executor below posts to it. Its load reads
        // app_notifications (v2 table, already migrated) and prunes
        // rows older than 30 days; a storage failure leaves it
        // empty with loadFailed set, never a crash.
        self.notifications = NotificationService(storage: storage)
        // Workspace Memory: created after WindowService
        // (it captures window layouts) and SettingsStore (it keeps
        // the active workspace id). The service seeds the three
        // built-in workspaces on first load, in its init.
        self.workspaces = WorkspaceService(storage: storage, settings: settings, windows: windows)
        self.clipboard.setPaused(settings.clipboardCapturePaused)
        // The user's Reduce Motion choice (the setting was
        // persisted but nothing read it); re-applied on every settings
        // change by applySettingsToServices.
        DesignTokens.userReduceMotion = settings.reduceMotion
        // Timer durations come from Settings, not from hard-coded defaults
        // . Applied now and on every settings change below.
        self.timer.applyConfig(FocusTimer.Config(workSeconds: settings.timerWorkMinutes * 60,
                                                 shortBreakSeconds: settings.timerShortBreakMinutes * 60,
                                                 longBreakSeconds: settings.timerLongBreakMinutes * 60))
        self.search.includeFiles = settings.searchIncludeFiles
        self.search.includeClipboard = settings.searchIncludeClipboard
        // Dev Mode dashboard: pinned projects live in Settings,
        // so the service is created last, once `settings` is usable.
        self.devMode = DevModeService(settings: settings)
        // Workflow Automation: created after the services its
        // actions use (notes/tasks/timer/clipboard/workspaces). The
        // executor below is the only place actions touch those
        // services, so a recipe can never act through an unwired path.
        // Start is NOT called here: AppDelegate calls it at launch
        // (same pattern as clipboard.start), so tests that construct
        // an AppState never start the time poll or fire recipes.
        self.automation = AutomationService(storage: storage)
        // Calendar: no launch-time access request, no
        // event read — the panel and Settings ask the user first.
        self.calendar = CalendarService()
        // Updates are configured from Settings only. The service
        // creates the Sparkle backend only when configured (real
        // feed URL + EdDSA key); an unconfigured build gets no
        // backend, so nothing can check, download or install.
        self.updates = UpdateService(settings: settings)
        // Apply the crash-report opt-in at launch (off
        // unless the user turned it on) and list any reports
        // saved by a previous run for Settings → Diagnostics.
        crashReporter.setEnabled(settings.crashReportsEnabled)
        crashReporter.refreshReports()
        wireServices()
        syncLaunchAtLoginAtLaunch()
    }

    /// Second half of init: every closure that captures `self`
    /// (settings/workspace sinks, the automation executor,
    /// event handlers). It MUST run after every stored property is
    /// assigned: Swift definite-initialization forbids
    /// capturing `self` before phase 1 completes, and the old init
    /// wired the workspace/clipboard/settings closures mid-init,
    /// before devMode/automation/calendar existed — the same class
    /// as, a likely app-target compile error no test could
    /// catch (tests never construct AppState on the app target's
    /// behalf). Nothing here can fire during init — the sinks are
    /// debounced, automation is not started until AppDelegate calls
    /// start, clipboard capture is not started here — so moving
    /// the wiring after creation changes no behaviour, only the
    /// order. Proof is CI compiling the app target on Xcode 26.
    private func wireServices() {
        // /panels observe AppState, and several read
        // service state through it (appState.clipboard.items,
        // AppState.keepAwake.isKeepingAwake, appState.windows.…,
        // AppState.settings.theme). Without forwarding, those
        // views never refreshed when the service changed — the
        // keep Awake toggle read a @Published on an object the
        // Music panel does not observe, and Dev Tools
        // worked around it with a tick counter. Forward every
        // low-frequency service so observing AppState is enough.
        // Deliberately NOT forwarded: timer (remaining publishes
        // every second), metrics (samples every 1–10 s) and media
        // (polls the player). Forwarding those would re-render
        // every AppState-observing view on every tick/sample.
        // Their readers observe them directly instead:
        // NotchPanelView (timer + media), DashboardView and
        // TimerPanelView (timer), MonitoringPanelView (metrics),
        // MusicPanelView (media). Any new view reading those
        // three through AppState must add a direct @ObservedObject
        // the same way — that is the rule this list encodes.
        for publisher in [settings.objectWillChange, clipboard.objectWillChange,
                          notes.objectWillChange, tasks.objectWillChange,
                          windows.objectWillChange, search.objectWillChange,
                          shelf.objectWillChange, snippets.objectWillChange,
                          workspaces.objectWillChange, devMode.objectWillChange,
                          automation.objectWillChange, calendar.objectWillChange,
                          notifications.objectWillChange, permissions.objectWillChange,
                          updates.objectWillChange, keepAwake.objectWillChange,
                          volume.objectWillChange] {
            publisher
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &cancellables)
        }
        // Which notification kinds the centre records, read
        // live from Settings so a toggle takes effect at once.
        notifications.isEnabledProvider = { [weak self] kind in
            self?.settings.notificationsEnabled(for: kind) ?? true
        }
        // The app's other shortcuts, for the per-workspace shortcut
        // conflict check (editor) — read live from Settings so a
        // rebind is reflected without restarting.
        workspaces.appShortcutsProvider = { [weak self] in
            guard let self else { return [:] }
            return [
                HotkeyManager.Action.toggleNotch.title: self.settings.notchShortcut,
                HotkeyManager.Action.quickSearch.title: self.settings.searchShortcut,
                HotkeyManager.Action.quickNote.title: self.settings.noteShortcut,
                HotkeyManager.Action.pastePrevious.title: self.settings.pastePreviousShortcut,
                HotkeyManager.Action.snippets.title: self.settings.snippetsShortcut,
                HotkeyManager.Action.calendar.title: self.settings.calendarShortcut,
            ]
        }
        // Re-register workspace restore hotkeys whenever the list
        // changes (new workspace, shortcut edited, workspace
        // deleted). Debounced, like the settings sink below:
        // ObjectWillChange fires BEFORE the change, so reading the
        // list inside a plain sink would see the old shortcuts.
        // At init time hotkeyManager is still nil (the delegate sets
        // it after launch); AppDelegate registers the initial set.
        workspaces.objectWillChange
            .debounce(for: .seconds(0.3), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.registerWorkspaceHotkeys() }
            .store(in: &cancellables)
        // Wire the user's per-app clipboard exclusions and the
        // Panel-open state used by the foreground-only poll.
        clipboard.excludedAppsProvider = { [weak self] in self?.settings.clipboardExcludedApps ?? [] }
        clipboard.isPanelOpenProvider = { [weak self] in self?.panelVisible ?? false }
        // Paste-previous denial/empty feedback opens the
        // Clipboard panel with the explanation — the hotkey has
        // no surface of its own, and silent failure looked like
        // A broken hotkey.
        clipboard.pasteFeedbackHandler = { [weak self] message in
            guard let self else { return }
            self.clipboardActionMessage = message
            self.activePanel = .clipboard
            self.expandPanel()
        }
        clipboard.retentionDaysProvider = { [weak self] in
            self?.settings.clipboardRetentionDays
        }
        // Propagate Settings changes to the services that read them
        // (timer durations, search inclusion, clipboard pause). Debounced
        // so a Stepper drag does not re-apply on every tick.
        settings.objectWillChange
            .debounce(for: .seconds(0.3), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.applySettingsToServices() }
            .store(in: &cancellables)
        automation.actionExecutor = { [weak self] action in
            guard let self else { return .failed("NotchDesk is shutting down.") }
            return self.executeAutomationAction(action)
        }
        // Event sources for the triggers (each service owns its
        // handler property; AppState only connects them here):
        // - focus start/end from the timer, workspace switch from the
        // workspace service, captured text from the clipboard. The
        // app-launch trigger is observed by AutomationService itself.
        timer.phaseChangeHandler = { [weak self] phase in
            guard let self else { return }
            self.automation.handle(event: phase == .work ? .focusStarted : .focusEnded)
            // Focus mode: when focus starts and the setting
            // is on, collapse the panel to the pill so only the
            // notch is visible while working. Never re-open on
            // focus end — the panel comes back when the user
            // asks for it.
            if phase == .work, self.settings.hidePanelDuringFocus {
                self.collapsePanel()
            }
        }
        // The same phase change that fires the system banner
        // also leaves a row in the in-app centre (kind timer,
        // opens the Focus panel on tap). advance posts the
        // completion row; skip posts its own honestly-worded
        // row — centre only, no banner for the user's
        // own tap.
        timer.centreAlertHandler = { [weak self] title, body in
            guard let self else { return }
            _ = self.notifications.post(kind: .timer, title: title, body: body, actionPanel: Panel.timer.rawValue)
        }
        // F6 a due task leaves one row in the centre
        // (kind task, opens the Tasks panel on tap). The system
        // Notification TasksService schedules is the timely
        // alert; this row is the history, posted by
        // checkDueTasks on launch and panel expand.
        tasks.centreAlertHandler = { [weak self] title, body in
            guard let self else { return }
            _ = self.notifications.post(kind: .task, title: title, body: body, actionPanel: Panel.tasks.rawValue)
        }
        workspaces.onActiveWorkspaceChange = { [weak self] id in
            guard let self, let id else { return }
            self.automation.handle(event: .workspaceSwitched(workspaceID: id))
        }
        clipboard.onCapture = { [weak self] text in
            self?.automation.handle(event: .clipboardCopied(text: text))
        }
        // The Automation grant is determined at point of
        // use — MediaService reports the first (and every)
        // Real Apple Event outcome, and Privacy Centre shows
        // that instead of "Not asked" forever.
        media.onAutomationOutcome = { [weak self] granted in
            self?.permissions.noteAutomationOutcome(granted: granted)
        }
    }

    /// Registers / unregisters launch-at-login via SMAppService (
    /// the old toggle changed a Bool and did nothing). Non-fatal: a
    /// failure leaves the toggle as set and the user can retry from Settings.
    /// Called on toggle change and settings reset — explicit user
    /// actions. Launch uses syncLaunchAtLoginAtLaunch instead
    /// .
    func applyLaunchAtLogin() {
        do {
            // Register/unregister throw when the service is already in
            // the requested state, so check status first.
            if settings.launchAtLogin {
                if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            } else if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Deliberately silent: login-item registration can fail in
            // sandboxed / unsigned dev builds; it must never break launch.
        }
    }

    /// What launch should do about launch-at-login. Pure,
    /// so the rule is testable without SMAppService.
    enum LaunchAtLoginSyncAction: Equatable {
        /// Register per the saved/default setting.
        case register
        /// Adopt the system state into the setting; register nothing.
        case setSetting(Bool)
        /// Leave everything alone.
        case none
    }

    static func launchAtLoginSyncAction(persisted: Bool, setting: Bool,
                                        status: SMAppService.Status) -> LaunchAtLoginSyncAction {
        // First run: no saved choice — default on, register once.
        guard persisted else { return .register }
        switch status {
        case .enabled:
            // On in System Settings (maybe enabled there directly):
            // The toggle must agree.
            return .setSetting(true)
        case .requiresApproval:
            // The user turned it OFF in System Settings → Login
            // items. Respect that — the old launch path silently
            // re-registered on every launch.
            return .setSetting(false)
        case .notRegistered:
            // Registration lost (app moved/reinstalled): restore
            // the saved intent. (A System Settings opt-out reads
            // .requiresApproval, not.notRegistered.)
            return setting ? .register : .setSetting(false)
        case .notFound:
            // Dev/unsigned build: SMAppService cannot see the app.
            return .none
        @unknown default:
            return .none
        }
    }

    /// Launch-time launch-at-login: sync from the system,
    /// never override a System Settings opt-out. Registration
    /// happens only on first run, on toggle change, on settings
    /// reset, or when the registration was lost.
    func syncLaunchAtLoginAtLaunch() {
        switch Self.launchAtLoginSyncAction(persisted: settings.launchAtLoginPersisted,
                                            setting: settings.launchAtLogin,
                                            status: SMAppService.mainApp.status) {
        case .register:
            applyLaunchAtLogin()
        case .setSetting(let value):
            settings.launchAtLogin = value
        case .none:
            break
        }
        settings.save()
    }

    /// "Reset all settings": resets the settings store,
    /// then re-applies every live system through the same paths
    /// the toggles use, so the running app matches the reset
    /// values at once — hotkey registrations, menu-bar
    /// visibility, launch-at-login, update checks, the active
    /// workspace, and the services applySettingsToServices
    /// covers. The store reset itself is scoped to settings keys
    /// only: timer and automation state are never touched.
    func resetSettings() {
        settings.resetToDefaults()
        hotkeyManager?.registerDefaults()
        menuBar?.setVisible(settings.showInMenuBar)
        applyLaunchAtLogin()
        updates.resetLastCheck()
        updates.applyAutomaticChecksSetting()
        workspaces.syncActiveFromSettings()
        applySettingsToServices()
    }

    /// Re-applies the current Settings to the services that depend on
    /// them. Called by the debounced settings-change sink in init only
    /// (no other call sites — the old comment claimed Settings UI calls
    /// after a rebind / menu-bar toggle; those paths act directly).
    func applySettingsToServices() {
        timer.applyConfig(FocusTimer.Config(workSeconds: settings.timerWorkMinutes * 60,
                                            shortBreakSeconds: settings.timerShortBreakMinutes * 60,
                                            longBreakSeconds: settings.timerLongBreakMinutes * 60))
        search.includeFiles = settings.searchIncludeFiles
        search.includeClipboard = settings.searchIncludeClipboard
        clipboard.setPaused(settings.clipboardCapturePaused)
        // The user's Reduce Motion choice overrides animations even when
        // the system flag is off (the setting was persisted
        // but nothing read it).
        DesignTokens.userReduceMotion = settings.reduceMotion
        // The crash-report opt-in takes effect as soon
        // as it changes (the Diagnostics toggle also applies
        // it immediately; this covers reset-to-defaults,
        // which turns it back off).
        crashReporter.setEnabled(settings.crashReportsEnabled)
    }

    /// (Re-)registers every workspace's restore shortcut with the
    /// Hotkey manager. Called by the debounced workspaces
    /// subscription in init, and once by AppDelegate at launch (the
    /// manager is still nil during init). A nil manager is a no-op:
    /// The delegate registers the initial set as soon as it exists.
    func registerWorkspaceHotkeys() {
        guard let manager = hotkeyManager else { return }
        manager.registerWorkspaceShortcuts(workspaces.workspaces) { [weak self] id in
            self?.restoreWorkspaceFromHotkey(id)
        }
    }

    /// Restores a workspace from its global shortcut: the
    /// Hotkey restores the workspace and opens the Workspaces panel so
    /// the restore result is visible. A shortcut for a workspace that
    /// no longer exists is ignored.
    func restoreWorkspaceFromHotkey(_ id: UUID) {
        guard let workspace = workspaces.workspaces.first(where: { $0.id == id }) else { return }
        _ = workspaces.restore(workspace)
        activePanel = .workspaces
        expandPanel()
    }

    /// Executes one automation action and reports what
    /// actually happened. This is the ONLY place recipe actions touch
    /// the other services — AutomationService never holds them
    /// directly, so a recipe can never act through an unwired path.
    /// Every branch returns an honest outcome: a missing app, a
    /// workspace that no longer exists, or an app that is not running
    /// is a failure with the reason, never a silent success.
    /// Runs one automation action and reports honestly what
    /// happened. Internal, not private: the executor
    /// branches (missing workspace/app, app not running, notify
    /// insert, paused-focus resume) are only reachable through
    /// this method, so tests call it directly on an AppState.
    func executeAutomationAction(_ action: AutomationRules.Action) -> AutomationRules.ActionOutcome {
        switch action {
        case .openWorkspace(let id):
            guard let workspace = workspaces.workspaces.first(where: { $0.id == id }) else {
                return .failed("Workspace no longer exists.")
            }
            let result = workspaces.restore(workspace)
            // A partial restore is a failure, not a success
            // with fine print — the run history showed green
            // while apps were missing. The summary names exactly
            // what did not open.
            if !result.missingApps.isEmpty || !result.failedApps.isEmpty || !result.missingFolders.isEmpty || !result.failedFolders.isEmpty {
                return .failed("Workspace “\(workspace.name)” only partly opened: \(result.summary)")
            }
            return .succeeded("Opened workspace “\(workspace.name)”.")
        case .startFocus:
            if timer.phase == .work {
                return .succeeded("Focus timer was already running — nothing to start.")
            }
            // Only a paused FOCUS session resumes. A
            // paused stopwatch is not focus — resume would
            // restart the stopwatch and the "resumed the focus
            // session" message would be a lie. It falls through
            // to startWork below, which ends the stopwatch.
            if timer.phase == .paused, let paused = timer.pausedPhase, paused != .stopwatch {
                timer.resume()
                return .succeeded("Resumed the paused focus session.")
            }
            timer.startWork()
            return .succeeded("Started a focus session.")
        case .createNote(let text):
            _ = notes.create(body: text)
            return .succeeded("Created a note.")
        case .createTask(let title):
            _ = tasks.create(title: title)
            return .succeeded("Created a task “\(title)”.")
        case .openApp(let bundleID):
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                return .failed("App “\(bundleID)” is not installed.")
            }
            // Opening is asynchronous — the executor cannot
            // claim "Opened" before macOS answers. The outcome
            // says what actually happened (asked), and a failure
            // lands in the Notification Centre when macOS
            // reports it, so it is never silently lost.
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
                guard let error else { return }
                DispatchQueue.main.async {
                    _ = self?.notifications.post(
                        kind: .automation, title: "Couldn’t open \(bundleID)",
                        body: error.localizedDescription,
                        actionPanel: Panel.automation.rawValue)
                }
            }
            return .succeeded("Asked macOS to open \(bundleID).")
        case .pauseClipboard:
            // Through Settings, so the Settings toggle, the
            // debounced settings sink and restart all agree. The
            // old code flipped the service only — the next
            // Settings change silently undid the recipe, and a
            // restart reapplied the Settings value.
            settings.clipboardCapturePaused = true
            settings.save()
            clipboard.setPaused(true)
            return .succeeded("Paused clipboard capture.")
        case .resumeClipboard:
            settings.clipboardCapturePaused = false
            settings.save()
            clipboard.setPaused(false)
            return .succeeded("Resumed clipboard capture.")
        case .notify(let title, let body):
            // Writes to the in-app centre through
            // NotificationService — the one write path, so the
            // centre's kind contract, cap and retention all apply.
            // This closes the service decodes the stored
            // kind string back through AppNotification.Kind, and
            // "automation" is Kind.automation's raw value, so the
            // row the executor wrote always surfaces as Automation.
            // A dropped post (kind off in Settings) is an honest
            // outcome, not a claimed success.
            switch notifications.post(kind: .automation, title: title, body: body,
                                      actionPanel: Panel.automation.rawValue) {
            case .posted:
                return .succeeded("Showed notification “\(title)”.")
            case .droppedDisabled:
                return .succeeded("Notification skipped — automation notifications are turned off in Settings.")
            case .failed(let message):
                return .failed(message)
            }
        case .clearClipboard:
            clipboard.clearAll()
            return .succeeded("Cleared unpinned clipboard items. Pinned items were kept.")
        case .quitApp(let bundleID):
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
                return .failed("“\(bundleID)” is not running.")
            }
            // Terminate only REQUESTS the quit (the app
            // May show a save dialog or refuse) — the outcome
            // says so instead of claiming "Quit".
            if app.terminate() {
                return .succeeded("Asked \(bundleID) to quit.")
            }
            return .failed("Couldn’t quit \(bundleID).")
        }
    }

    // MARK: - Panel control

    /// THE single toggle: state AND frame together. Hotkeys, the pill tap,
    /// esc and the menu bar all go through here — the old code toggled
    /// only the `panelVisible` Bool, leaving the NSPanel frame at pill
    /// size so expanded content was clipped to 220x32.
    func togglePanel() {
        // Through expand/collapsePanel so opening via hotkey or
        // Menu bar runs the same refresh + due-task check as
        // every other open path.
        if panelVisible { collapsePanel() } else { expandPanel() }
    }

    func expandPanel() {
        // A task that fell due since the last open leaves
        // its centre row now (the system notification was the
        // timely alert; this is the history).
        tasks.checkDueTasks()
        if let panel = notchPanel { panel.expand() }
        else { panelVisible = true }
    }

    func collapsePanel() {
        // A pending note selection does not survive a
        // collapse — reopening later must not reselect a note
        // from an earlier, abandoned navigation. the
        // same for a pending clipboard item.
        pendingNoteID = nil
        pendingClipboardItemID = nil
        if let panel = notchPanel { panel.collapse() }
        else { panelVisible = false }
    }

    /// Non-nil only if storage failed to open/migrate. While set,
    /// the panel shows the data-error state instead of empty
    /// panels — the app must never pretend the user is new.
    @Published var appStateStorageError: Error?

    /// Plain-words version for the data-error state.
    var storageErrorMessage: String? { appStateStorageError?.localizedDescription }

    /// Data-error recovery, step 1: try opening and
    /// migrating again (the disk may have freed up, the volume
    /// May have mounted). On success every service reloads from
    /// disk and capture/automation start; on failure the error
    /// state stays, with the new error shown. Returns success.
    @discardableResult
    func retryStorage() -> Bool {
        do {
            try storage.open()
            try storage.migrate()
        } catch {
            appStateStorageError = error
            return false
        }
        appStateStorageError = nil
        clipboard.reload()
        notes.reload()
        tasks.reload()
        shelf.reload()
        snippets.reload()
        workspaces.reload()
        automation.reload()
        notifications.reload()
        // Idempotent starts (AppDelegate skips them while the
        // data-error state is up, so recovery starts them here).
        clipboard.start()
        automation.start()
        return true
    }

    /// Data-error recovery, last resort: move the damaged
    /// database aside into Backups/ (never delete it — the data
    /// May still be recoverable) and start with a fresh one.
    /// Returns an error message to show, or nil on success.
    func moveDatabaseAsideAndRetry() -> String? {
        do {
            _ = try storage.moveDatabaseAside()
        } catch {
            return error.localizedDescription
        }
        return retryStorage() ? nil : (storageErrorMessage ?? "The new database could not be opened.")
    }

    /// Re-reads every data service from disk (used after a
    /// restore or a delete-all, the same way retryStorage does
    /// after a data-error recovery). Does not start capture or
    /// Automation — the caller does that, so a failed restore
    /// can restart them against the untouched database instead.
    private func reloadAllServices() {
        clipboard.reload()
        notes.reload()
        tasks.reload()
        shelf.reload()
        snippets.reload()
        workspaces.reload()
        automation.reload()
        notifications.reload()
    }

    /// Delete-all-my-data. Erases everything NotchDesk
    /// holds on this Mac: the database (notes, clipboard incl.
    /// Trash, tasks, snippets, workspaces, automation,
    /// notifications, shelf references), the
    /// pre-migration/damaged backups, every `notchdesk.*`
    /// UserDefaults key (settings, timer and automation state),
    /// and stops a running focus session. Then starts over with
    /// A fresh empty database, as on a first install. There is
    /// no account and no server copy — everything is local, so
    /// this really is everything. Returns nil on success, or a
    /// plain-words error (the data is already deleted by then —
    /// the error can only be about the fresh database not
    /// opening).
    func deleteAllData() -> String? {
        clipboard.stop()
        automation.stop()
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("notchdesk.") {
            defaults.removeObject(forKey: key)
        }
        // No pending note draft may survive: the flush closure
        // would re-create a note that was just erased if the
        // user quits inside the autosave debounce.
        pendingNoteID = nil
        pendingClipboardItemID = nil
        flushPendingNoteDraft = nil
        timer.resetForDataErasure()
        // Saved crash reports are local data too —
        // delete-all must not leave them behind. (Reset
        // below also turns capture back off.)
        crashReporter.deleteAllReports()
        storage.eraseDatabase()
        Storage.eraseBackups()
        // Fresh database, then the settings reset (which also
        // re-applies hotkeys, menu bar, launch-at-login, updates
        // and the active workspace through the toggle paths).
        do {
            try storage.open()
            try storage.migrate()
        } catch {
            appStateStorageError = error
            return "Your data was deleted, but the new empty database could not be opened: \(error.localizedDescription)"
        }
        appStateStorageError = nil
        reloadAllServices()
        clipboard.start()
        automation.start()
        resetSettings()
        return nil
    }

    /// Restores a backup from Backups/. The current
    /// database is moved aside first and put back if the restore
    /// fails (Storage.restoreBackup), so a bad backup can never
    /// destroy the current data. Settings and hotkeys are NOT
    /// in the backup — a backup holds the
    /// database only — so they stay exactly as they are, and
    /// the panel copy says so. Returns nil on success, or a
    /// plain-words error (the current data is intact then).
    @discardableResult
    func restoreBackup(_ backup: Storage.BackupFile) -> String? {
        clipboard.stop()
        automation.stop()
        do {
            try storage.restoreBackup(from: backup.url)
        } catch {
            // The current database is intact (the restore rolled
            // back); restart capture/automation against it.
            clipboard.start()
            automation.start()
            return error.localizedDescription
        }
        appStateStorageError = nil
        reloadAllServices()
        clipboard.start()
        automation.start()
        return nil
    }
}

enum Panel: String, CaseIterable, Identifiable {
    case dashboard, search, clipboard, notes, tasks, timer, monitoring, music, windows, shelf, snippets, workspaces, automation, calendar, notifications, devtools, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .dashboard: return "Dashboard"
        case .search: return "Search"
        case .clipboard: return "Clipboard"
        case .notes: return "Notes"
        case .tasks: return "Tasks"
        case .timer: return "Focus"
        case .monitoring: return "System"
        case .music: return "Music"
        case .windows: return "Windows"
        case .shelf: return "File Shelf"
        case .snippets: return "Snippets"
        case .workspaces: return "Workspaces"
        case .automation: return "Automation"
        case .calendar: return "Calendar"
        case .notifications: return "Notifications"
        case .devtools: return "Dev Tools"
        case .settings: return "Settings"
        }
    }
    var symbol: String {
        switch self {
        case .dashboard: return "house"
        case .search: return "magnifyingglass"
        case .clipboard: return "doc.on.clipboard"
        case .notes: return "note.text"
        case .tasks: return "checklist"
        case .timer: return "timer"
        case .monitoring: return "gauge.with.dots.needle.33percent"
        case .music: return "music.note"
        case .windows: return "macwindow.on.rectangle"
        case .shelf: return "tray"
        case .snippets: return "text.quote"
        case .workspaces: return "square.grid.2x2"
        case .automation: return "bolt"
        case .calendar: return "calendar"
        case .notifications: return "bell"
        case .devtools: return "hammer"
        case .settings: return "gearshape"
        }
    }
}
