import AppKit
import Combine
import ServiceManagement
import SwiftUI

/// NotchDesk: Spotify controls, a big clock, Starvii AI chat (Gemini,
/// bring your own key), a saved-text clipboard, battery, a file shelf
/// and detailed system stats in a dark panel hanging underneath the
/// camera notch.
/// Menu-bar / floating-panel app: no main window, no Dock icon.
@main
struct NotchDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var appState = AppState.shared

    var body: some Scene {
        // No standalone Settings window: Settings is a panel
        // tab, opened from the menu bar / hotkey. The scene
        // exists only because a SwiftUI App needs one; it
        // renders nothing and nothing invokes it (the app
        // menu is AppDelegate's, with no Settings item), so
        // there is no second, divergent Settings surface.
        Settings {
            EmptyView()
        }
    }
}

/// The panel's three states. Hover only ever reaches `.hover`
/// (time + Spotify + down-arrow); only the arrow, hotkey or menu
/// opens the full `.expanded` panel.
enum PanelState: Equatable {
    case collapsed
    case hover
    case expanded
}

enum PanelTab: String, CaseIterable {
    case home = "Home"
    case starvii = "Starvii"
    case clips = "Clipboard"
    case battery = "Battery"
    case shelf = "Shelf"
    case stats = "Stats"
    case settings = "Settings"
    var icon: String {
        switch self {
        case .home: return "house.fill"
        // The header shows the Starvii logo asset instead of
        // this symbol; the name stays as the fallback identity
        // anywhere a plain SF symbol is needed.
        case .starvii: return "star.fill"
        case .clips: return "doc.on.clipboard.fill"
        case .battery: return "battery.100percent"
        case .shelf: return "tray.full.fill"
        case .stats: return "gauge.with.dots.needle.67percent"
        case .settings: return "gearshape.fill"
        }
    }
}

final class AppState: ObservableObject, @unchecked Sendable {
    nonisolated(unsafe) static let shared = AppState()

    let settings = SettingsStore()
    let media = MediaService()
    let clips = SavedClipsService()
    let metrics = SystemMetricsService()
    let battery = BatteryService()
    let weather = WeatherService()
    let shelf = FileShelfService()
    let lyrics = LyricsService()
    /// Starvii chat state. Constructed eagerly like the other
    /// services, but chat history loads lazily on first visit
    /// to the tab (loadIfNeeded) so launch never pays for it.
    let starvii = StarviiService()
    let updates: UpdateService

    weak var notchPanel: NotchPanel?
    weak var menuBar: MenuBarShell?
    weak var hotkeyManager: HotkeyManager?

    @Published var panelState: PanelState = .collapsed
    var panelVisible: Bool { panelState == .expanded }
    /// Drives the GPU transform reveal (scale + opacity from the
    /// notch). The window itself jumps straight to its final frame;
    /// animating the NSWindow frame forced a full SwiftUI relayout
    /// and Liquid Glass blur recompute on every animation frame,
    /// which is what read as lag on hover/click.
    @Published var contentShown = false
    @Published var hoverPanelSize = CGSize(width: 500, height: 154)
    private var collapseWork: DispatchWorkItem?
    private(set) var isCollapsing = false
    /// True while a mouse press/drag that started outside the
    /// panel (dragging a file in) or on the Shelf (dragging a
    /// file out) is in progress. The panel must not collapse
    /// mid-drag; NotchPanel clears this once the mouse button
    /// is released and only then applies any outside-click
    /// collapse that the press would have caused.
    private(set) var dragPinned = false

    func pinForDrag() {
        // Never pin without the panel: its polling is what
        // guarantees the unpin when the mouse is released.
        guard let notchPanel else { return }
        dragPinned = true
        notchPanel.beginDragPinPolling()
    }

    func unpinDrag() {
        dragPinned = false
    }

    /// True while a modal panel (an alert, a file picker) is
    /// up. Clicks in it are "outside" the notch panel, but
    /// collapsing underneath it would strand the user;
    /// collapse is refused until it closes.
    ///
    /// Pins are tokens, not one shared Bool: each presenter
    /// acquires its own and releases exactly that one, so a
    /// dismissal path that fires twice (alert button +
    /// onChange) cannot clear another presenter's pin, and
    /// onDisappear can release a presenter's pins without
    /// touching anyone else's. The Bool setter remains as a
    /// legacy latch for presenters not yet on tokens; either
    /// source pins the panel.
    private var modalPinTokens: Set<UUID> = []
    private var legacyModalPinned = false
    var modalPinned: Bool {
        get { legacyModalPinned || !modalPinTokens.isEmpty }
        set { legacyModalPinned = newValue }
    }

    @discardableResult
    func acquireModalPin() -> UUID {
        let token = UUID()
        modalPinTokens.insert(token)
        return token
    }

    /// Idempotent: releasing twice, or releasing nil, is a
    /// no-op — alert buttons and onChange both release.
    func releaseModalPin(_ token: UUID?) {
        guard let token else { return }
        modalPinTokens.remove(token)
    }

    /// Screen removal only: the presenting view may be gone
    /// with the display, so no pin may outlive it.
    func clearAllModalPins() {
        modalPinTokens.removeAll()
        legacyModalPinned = false
    }

    /// Set by an explicit close (Esc / toggle hotkey) while
    /// the cursor is parked in the hover trigger: the peek
    /// must not spring straight back open under the cursor.
    /// NotchPanel clears it once the cursor leaves the
    /// trigger, so the next approach hovers normally.
    var hoverSuppressedUntilCursorLeavesTrigger = false
    @Published var tab: PanelTab = .home {
        didSet { if oldValue != tab { tabChanged() } }
    }

    /// Services follow the visible tab: metrics sample only on
    /// Stats, lyrics only on Home, and the Spotify AppleScript
    /// poll runs at full rate only while music is on screen.
    /// Previously all three ran on every tab, hitching scrolling
    /// in Stats/Settings even with a 5s stats interval. Starvii
    /// history loads on first visit, and its key state is
    /// re-read each time the tab opens so a key added/removed
    /// in Settings is reflected without a relaunch.
    private func tabChanged() {
        guard panelState == .expanded else { return }
        if tab == .starvii {
            starvii.loadIfNeeded()
            starvii.refreshKeyState()
        }
        media.setPanelExpanded(true, musicVisible: tab == .home)
        if tab == .stats {
            metrics.start(refreshSeconds: settings.statsRefreshSeconds)
        } else {
            metrics.stop()
        }
        lyrics.setActive(tab == .home && settings.showLyrics)
    }
    /// Set by the save-text hotkey / menu item: the Clipboard tab
    /// consumes it (on appear, or immediately if already showing)
    /// and opens its "Save new text" input focused.
    @Published var clipboardEditorPending = false
    /// Brief "Saved to Shelf" confirmation shown over the expanded
    /// panel after a file is dropped on any tab other than Shelf
    /// or Starvii (Starvii attaches drops to the chat instead)
    /// (the drop saves without switching tabs, so this is the
    /// only feedback that it landed). Clears itself.
    @Published var shelfToast: String?
    /// Fixed expanded size: height is always DesignTokens.panelHeight
    /// (305) for every tab, so switching tabs never resizes.
    @Published var expandedPanelSize = CGSize(width: 560,
                                              height: DesignTokens.panelHeight)
    /// Expanded width from Settings, clamped to the range that fits
    /// the Home layout without clipping.
    var expandedWidth: CGFloat {
        min(max(CGFloat(settings.panelWidth), DesignTokens.panelMinWidth),
            DesignTokens.panelMaxWidth)
    }
    @Published var hotkeyConflictLines: [String] = []
    /// Launch-at-login status the Settings toggle alone cannot
    /// express: waiting for approval in System Settings, or a
    /// registration failure. Nil when the toggle simply matches
    /// SMAppService's status.
    @Published private(set) var launchAtLoginMessage: String?
    /// App that was frontmost before the panel took key status, so
    /// paste-a-clip can return focus to it.
    private(set) var previousApp: NSRunningApplication?

    private var cancellables = Set<AnyCancellable>()
    private var applyScheduled = false
    /// Last collapseOnOutsideClick value the panel's monitor
    /// was installed for, so a change while expanded can
    /// reinstall/remove the monitor immediately.
    private var lastOutsideClickSetting: Bool?
    /// Last showWeather value applied, so applySettings only
    /// fetches on the off→on transition while visible — not
    /// on every unrelated settings change, and not right
    /// after delete-all cleared the weather cache.
    private var lastWeatherSetting: Bool?
    /// Set when applyLaunchAtLogin reverts the toggle after a
    /// failure: the re-apply that revert triggers must not
    /// clear the failure message it just set. Holds the
    /// reverted value, so a genuine new toggle to the other
    /// value is still applied instead of swallowed.
    private var preserveLaunchMessageForValue: Bool?

    init() {
        updates = UpdateService(settings: settings)
        clips.maxItems = settings.clipMaxItems
        DesignTokens.userReduceMotion = settings.reduceMotion

        // Live-apply, immediately. objectWillChange fires
        // before the new value lands, so the work is deferred
        // one runloop turn (coalesced — a reset sets ~25
        // properties) and then: republish so views that read
        // appState.settings.* (appearance, clock, date,
        // weather, artwork, lyrics, launcher) re-render without
        // a tab switch, and applySettings() for the service
        // side. The old 0.3s debounce made every toggle feel
        // laggy and left those views stale until some unrelated
        // publish happened by.
        settings.objectWillChange
            .sink { [weak self] _ in
                guard let self, !self.applyScheduled else { return }
                self.applyScheduled = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.applyScheduled = false
                    self.objectWillChange.send()
                    self.applySettings()
                }
            }
            .store(in: &cancellables)
        media.$track
            .sink { [weak self] track in self?.lyrics.trackChanged(track) }
            .store(in: &cancellables)
    }

    // MARK: - Panel

    private func revealContent() {
        // Next runloop turn, so SwiftUI first renders the content at
        // its scaled-down start state, then springs to full size.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isCollapsing else { return }
            withAnimation(DesignTokens.panelAnimation) {
                self.contentShown = true
            }
        }
    }

    /// Hover peek: time + weather + Spotify only. Never the full panel.
    func showHover() {
        guard panelState == .collapsed else { return }
        // No screen, no commit: NotchPanel.showHover() bails
        // when targetScreen() is nil, so committing .hover
        // here would desync AppState from the window (state
        // says peek open, nothing on screen, hover watchdog
        // never started to close it).
        guard let notchPanel, notchPanel.hasTargetScreen else { return }
        collapseWork?.cancel()
        isCollapsing = false
        contentShown = false
        panelState = .hover
        notchPanel.showHover()
        revealContent()
        media.setPanelExpanded(true, musicVisible: true)
        if settings.showWeather { weather.refreshIfStale() }
    }

    func expandPanel(makeKey: Bool = true) {
        // Same desync guard as showHover: if there is no
        // screen to expand onto, do not commit .expanded
        // (NotchPanel.expand() would bail and leave AppState
        // believing a panel is open that is not). Already
        // expanded is exempt — nothing new is committed.
        if panelState != .expanded {
            guard let notchPanel, notchPanel.hasTargetScreen else { return }
        }
        collapseWork?.cancel()
        isCollapsing = false
        hoverSuppressedUntilCursorLeavesTrigger = false
        if !panelVisible {
            // Never record ourselves: if a previous expand
            // activated the app (Settings key field, picker)
            // and it is still frontmost, paste-a-clip would
            // target NotchDesk itself. Keep the last real
            // previous app instead.
            let frontmost = NSWorkspace.shared.frontmostApplication
            if let frontmost,
               frontmost.processIdentifier
                   != ProcessInfo.processInfo.processIdentifier {
                previousApp = frontmost
            }
        }
        // Publish the final size BEFORE the view swaps to expanded,
        // so content is laid out once at its final size and never
        // reflows/clips during the reveal. Clamped to the
        // target screen's visible frame, matching the window
        // NotchPanel.expand actually sets — on a small display
        // the view must not be laid out larger than its window.
        let finalSize = notchPanel?.targetVisibleFrame.map {
            DesignTokens.panelSize(width: settings.panelWidth,
                                   visibleFrame: $0)
        } ?? CGSize(width: expandedWidth, height: DesignTokens.panelHeight)
        if expandedPanelSize != finalSize { expandedPanelSize = finalSize }
        let alreadyShown = panelState == .expanded && contentShown
        if !alreadyShown { contentShown = false }
        panelState = .expanded
        notchPanel?.expand(makeKey: makeKey)
        if !alreadyShown { revealContent() }
        // tabChanged is guarded on .expanded, so opening
        // straight onto Starvii (hotkey/menu) never ran it;
        // load/refresh here too — both are idempotent.
        if tab == .starvii {
            starvii.loadIfNeeded()
            starvii.refreshKeyState()
        }
        media.setPanelExpanded(true, musicVisible: tab == .home)
        if tab == .stats {
            metrics.start(refreshSeconds: settings.statsRefreshSeconds)
        } else {
            metrics.stop()
        }
        lyrics.setActive(tab == .home && settings.showLyrics)
        // No weather refresh on expand: weather lives in the
        // hover peek, and expanding (hotkey/menu/arrow) must
        // not trigger a location prompt with no weather UI
        // on screen to explain it. Hover refreshes it.
    }

    func collapsePanel(suppressHoverReopen: Bool = false) {
        guard panelState != .collapsed, !isCollapsing,
              !dragPinned, !modalPinned else { return }
        if suppressHoverReopen {
            hoverSuppressedUntilCursorLeavesTrigger = true
        }
        isCollapsing = true
        notchPanel?.beginCollapse()
        media.setPanelExpanded(false)
        metrics.stop()
        lyrics.setActive(false)
        // Activation residue: expanding is non-activating,
        // but the Settings key field and the file pickers
        // activate the app. If NotchDesk is still the active
        // app at collapse, hand focus back to the app the
        // user was in — otherwise their next keystrokes go
        // to an invisible accessory app. Paste-a-clip is
        // unaffected: it activates its target itself, so by
        // the time it collapses here the app is no longer
        // active and this is a no-op. An outside click is
        // likewise unaffected: the clicked app activates
        // before the release that collapses the panel.
        if NSApp.isActive, let previousApp, !previousApp.isTerminated,
           previousApp.processIdentifier
               != ProcessInfo.processInfo.processIdentifier {
            previousApp.activate()
        }
        withAnimation(DesignTokens.collapseAnimation) {
            contentShown = false
        }
        // Shrink the window back to the invisible notch trigger only
        // after the exit transform finishes.
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.isCollapsing = false
            self.panelState = .collapsed
            self.notchPanel?.collapse()
        }
        collapseWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + DesignTokens.collapseDelay, execute: work)
    }

    /// Mouse came back during the exit animation: cancel the
    /// collapse and spring the content back instead of getting
    /// stuck invisible under the cursor.
    func cancelCollapse() {
        guard isCollapsing,
              !hoverSuppressedUntilCursorLeavesTrigger else { return }
        // No screen to spring back onto: let the collapse
        // finish rather than committing contentShown over a
        // window that is not there.
        guard notchPanel?.hasTargetScreen == true else { return }
        collapseWork?.cancel()
        isCollapsing = false
        if panelVisible { notchPanel?.expand() }
        media.setPanelExpanded(true, musicVisible: panelState == .hover || tab == .home)
        if panelVisible {
            if tab == .stats {
                metrics.start(refreshSeconds: settings.statsRefreshSeconds)
            }
            lyrics.setActive(tab == .home && settings.showLyrics)
        }
        withAnimation(DesignTokens.panelAnimation) {
            contentShown = true
        }
    }

    func togglePanel() {
        // Toggle during the exit animation reopens instead
        // of being swallowed by the isCollapsing guard: an
        // expanded panel springs back, a closing hover peek
        // opens the full panel the toggle asked for.
        if isCollapsing {
            // An explicit toggle outranks the hover-reopen
            // suppression the close may have just set.
            hoverSuppressedUntilCursorLeavesTrigger = false
            if panelVisible { cancelCollapse() } else { expandPanel() }
            return
        }
        if panelVisible {
            collapsePanel(suppressHoverReopen: true)
        } else {
            expandPanel()
        }
    }

    func open(tab: PanelTab) {
        // A modal alert/picker owns its tab: switching away
        // underneath it would dismiss or strand it and leak
        // its pin. Re-opening the same tab is fine.
        if modalPinned, tab != self.tab { return }
        self.tab = tab
        expandPanel()
    }

    /// Drag-open variant: the Shelf opens without taking key
    /// status, so the app the user is dragging from keeps
    /// focus; a click in the panel takes key as usual.
    func openForDrag(tab: PanelTab) {
        if modalPinned, tab != self.tab { return }
        self.tab = tab
        expandPanel(makeKey: false)
    }

    /// Hotkey / menu entry to the Clipboard tab with the
    /// "Save new text" input already open and focused.
    func openClipboardEditor() {
        // A modal owns the panel; do not queue an editor
        // request that would fire unexpectedly after it.
        guard !modalPinned else { return }
        clipboardEditorPending = true
        open(tab: .clips)
    }

    /// The target display went away with no screen left to
    /// move to: collapse immediately and synchronously —
    /// no exit animation on a display that no longer
    /// exists — and drop every pin whose presenter may
    /// have gone with it. The panel reappears collapsed
    /// when a display returns (reposition on the screen
    /// parameters change).
    func collapseForScreenRemoval() {
        collapseWork?.cancel()
        collapseWork = nil
        isCollapsing = false
        dragPinned = false
        clearAllModalPins()
        hoverSuppressedUntilCursorLeavesTrigger = false
        contentShown = false
        panelState = .collapsed
        media.setPanelExpanded(false)
        metrics.stop()
        lyrics.setActive(false)
        notchPanel?.collapse()
    }

    // MARK: - Settings application

    func applySettings() {
        DesignTokens.userReduceMotion = settings.reduceMotion
        clips.maxItems = settings.clipMaxItems
        menuBar?.setVisible(settings.showInMenuBar)
        media.setPollSeconds(settings.spotifyPollSeconds)
        // Artwork / keep-last-song gates sync here, on every
        // settings change — not only when the now-playing
        // view happens to appear. Toggling keep-last-song
        // off in Settings forgets the remembered song (and
        // cancels a launch) immediately, even though Home
        // is not on screen.
        media.setShowArtwork(settings.showArtwork)
        media.setKeepLastSong(settings.keepLastSong)
        if panelVisible, tab == .stats {
            metrics.start(refreshSeconds: settings.statsRefreshSeconds)
        }
        // Weather/lyrics enablement applies now, not on the
        // next hover/tab switch — with one limit: weather
        // fetches only while the hover peek (where weather
        // is shown) is up. Toggling it on in expanded
        // Settings must not fire a location prompt over a
        // panel that shows no weather; the next hover
        // fetches. Lyrics start/stop with the toggle (Home
        // visibility still gates fetching).
        if settings.showWeather, lastWeatherSetting != true,
           panelState == .hover {
            weather.refreshIfStale()
        }
        lastWeatherSetting = settings.showWeather
        lyrics.setActive(panelVisible && tab == .home && settings.showLyrics)
        // Outside-click monitor: NotchPanel installs it on
        // expand from the setting at that moment, so toggling
        // it while expanded used to do nothing until the next
        // expand (off kept collapsing, on never started).
        // Re-running expand() reinstalls/removes the monitor
        // for the new value; contentShown is untouched, so
        // there is no reveal replay.
        if lastOutsideClickSetting != settings.collapseOnOutsideClick {
            let changed = lastOutsideClickSetting != nil
            lastOutsideClickSetting = settings.collapseOnOutsideClick
            if changed, !settings.collapseOnOutsideClick {
                // A press already deferred under the old
                // setting must not collapse on release now
                // that the user has switched the behaviour off.
                notchPanel?.clearOutsidePressPending()
            }
            if changed, panelVisible {
                // Reinstall/remove the monitor without
                // stealing key status the panel may not have
                // (drag-opened Shelf).
                notchPanel?.expand(
                    makeKey: notchPanel?.isKeyWindow ?? false)
            }
        }
        notchPanel?.reposition()
        applyLaunchAtLogin()
        updates.applyAutomaticChecksSetting()
    }

    /// Launch at login, reflecting SMAppService's real status
    /// — including requiresApproval — instead of swallowing
    /// failures and leaving the toggle claiming whatever the
    /// user last tapped. Called from applySettings, which
    /// AppDelegate runs at launch, so the setting is
    /// re-applied (and re-checked) every launch.
    private func applyLaunchAtLogin() {
        if let preserved = preserveLaunchMessageForValue {
            preserveLaunchMessageForValue = nil
            if preserved == settings.launchAtLogin { return }
        }
        let service = SMAppService.mainApp
        if settings.launchAtLogin {
            switch service.status {
            case .enabled:
                launchAtLoginMessage = nil
            case .requiresApproval:
                launchAtLoginMessage =
                    "Launch at login needs your approval in System Settings → General → Login Items."
            default:
                do {
                    try service.register()
                    launchAtLoginMessage = service.status == .requiresApproval
                        ? "Launch at login needs your approval in System Settings → General → Login Items."
                        : nil
                } catch {
                    // Shown, not swallowed — and the toggle is
                    // reverted so it reflects reality (unsigned/
                    // dev builds land here).
                    launchAtLoginMessage =
                        "Launch at login couldn't be turned on: \(error.localizedDescription)"
                    preserveLaunchMessageForValue = false
                    settings.launchAtLogin = false
                }
            }
        } else {
            switch service.status {
            case .enabled, .requiresApproval:
                do {
                    try service.unregister()
                    launchAtLoginMessage = nil
                } catch {
                    launchAtLoginMessage =
                        "Launch at login couldn't be turned off: \(error.localizedDescription)"
                    preserveLaunchMessageForValue = true
                    settings.launchAtLogin = true
                }
            default:
                launchAtLoginMessage = nil
            }
        }
    }

    func refreshHotkeyConflicts() {
        guard let manager = hotkeyManager else {
            hotkeyConflictLines = []
            return
        }
        var lines = HotkeyManager.Action.allCases
            .filter { manager.failedActions.contains($0) }
            .map { "\(manager.shortcut(for: $0).description) (\($0.title)) could not be registered — another app may already use it." }
        if let error = manager.lastRebindError {
            lines.append(error)
        }
        hotkeyConflictLines = lines
    }

    /// Settings → Reset settings. Complete: defaults, the
    /// update last-check (persisted and in-memory), live
    /// re-apply, and hotkeys re-registered from the reset
    /// bindings with conflicts refreshed — the old button
    /// reset the values but left the old hotkeys bound.
    func resetSettings() {
        settings.resetToDefaults()
        // A reset is not a weather toggle-on: don't fetch
        // until the next hover.
        lastWeatherSetting = settings.showWeather
        updates.resetLastCheck()
        applySettings()
        hotkeyManager?.registerDefaults()
        refreshHotkeyConflicts()
    }

    /// Delete every piece of NotchDesk data on this Mac,
    /// synchronously and verified, returning plain-language
    /// failures for Settings to show (empty = everything
    /// verified gone). Order matters:
    /// 1. Each service stops its own resurrection paths and
    ///    clears itself (clips cancel a pending paste and
    ///    clear the editor draft; the shelf drains its copy
    ///    queue; Starvii cancels generation and drains its
    ///    copy queue).
    /// 2. Settings reset + live re-apply, weather/lyrics/
    ///    URL-cache cleared, last song forgotten.
    /// 3. The whole Application Support/NotchDesk tree's
    ///    contents are swept — quarantined corrupt copies,
    ///    Shelf Orphaned-* folders, .partial-* leftovers,
    ///    Starvii leftovers, LastTrack, anything a service
    ///    forgot — and the sweep is verified by re-listing.
    /// 4. Services recreate their empty storage, and the
    ///    last-song/Starvii clears run once more so a write
    ///    queued before the sweep cannot resurrect files
    ///    after it.
    /// The Gemini API key deliberately stays in the Keychain
    /// — it is the user's credential, not app data, and
    /// Settings says so. It is removed only from the Starvii
    /// settings section.
    @discardableResult
    func deleteAllData() -> [String] {
        var failures: [String] = []
        failures += clips.deleteAll()
        failures += shelf.clearAll(includeQuarantined: true)
        starvii.deleteAllData()
        clipboardEditorPending = false
        shelfToast = nil
        settings.resetToDefaults()
        lastWeatherSetting = settings.showWeather
        updates.resetLastCheck()
        weather.clearAll()
        lyrics.clearCache()
        // Artwork/lyrics/weather responses cached by URLSession.
        URLCache.shared.removeAllCachedResponses()
        lyrics.setActive(false)
        applySettings()
        // After applySettings synced the reset keep-last-song/
        // artwork settings into the service: clearing before
        // it could let the sync re-remember the live track or
        // reload the just-deleted song.
        media.clearLastTrack()
        failures += Self.sweepApplicationSupportTree()
        failures += clips.restoreEmptyStorage()
        failures += shelf.restoreEmptyStorage()
        // Once more, after the sweep: a Starvii copy or a
        // last-track write queued before delete-all must not
        // recreate what the sweep just removed. Both clears
        // are idempotent and drain/bump their generations.
        starvii.deleteAllData()
        if let starviiError = starvii.loadError {
            failures.append(starviiError)
        }
        media.clearLastTrack()
        hotkeyManager?.registerDefaults()
        refreshHotkeyConflicts()
        // Dedupe while keeping order: the same failure can be
        // reported by a service and again by the sweep.
        var seen = Set<String>()
        return failures.filter { seen.insert($0).inserted }
    }

    /// Delete every entry inside Application
    /// Support/NotchDesk (the folder itself stays), then
    /// verify by re-listing. This is the backstop that
    /// catches quarantined/orphaned/partial copies no
    /// service's own clear knows about. Synchronous: the
    /// caller must know the result before Settings claims
    /// anything was deleted.
    private static func sweepApplicationSupportTree() -> [String] {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support",
                                        isDirectory: true)
        let root = support.appendingPathComponent("NotchDesk",
                                                  isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.path) else {
            return []
        }
        var failures: [String] = []
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)) ?? []
        for entry in entries {
            do {
                try FileManager.default.removeItem(at: entry)
            } catch {
                if FileManager.default.fileExists(atPath: entry.path) {
                    failures.append("\(entry.lastPathComponent) couldn't be deleted (\(error.localizedDescription)).")
                }
            }
        }
        let remaining = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)) ?? []
        if !remaining.isEmpty, failures.isEmpty {
            failures.append("Some NotchDesk data is still on disk after deletion (\(remaining.map(\.lastPathComponent).joined(separator: ", "))).")
        }
        return failures
    }
}
