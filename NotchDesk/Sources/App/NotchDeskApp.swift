import AppKit
import Combine
import ServiceManagement
import SwiftUI

/// NotchDesk: Spotify controls, a big clock, a saved-text clipboard and detailed
/// system stats in a dark panel hanging underneath the camera notch.
/// Menu-bar / floating-panel app: no main window, no Dock icon.
@main
struct NotchDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var appState = AppState.shared

    var body: some Scene {
        Settings {
            SettingsPanelView(appState: appState)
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
    case clips = "Clipboard"
    case battery = "Battery"
    case shelf = "Shelf"
    case stats = "Stats"
    case settings = "Settings"
    var icon: String {
        switch self {
        case .home: return "house.fill"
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

    /// True while a modal panel (the Settings app picker) is up.
    /// Clicks in it are "outside" the notch panel, but collapsing
    /// underneath the picker would strand the user; collapse is
    /// refused until the picker closes.
    var modalPinned = false
    @Published var tab: PanelTab = .home {
        didSet { if oldValue != tab { tabChanged() } }
    }

    /// Services follow the visible tab: metrics sample only on
    /// Stats, lyrics only on Home, and the Spotify AppleScript
    /// poll runs at full rate only while music is on screen.
    /// Previously all three ran on every tab, hitching scrolling
    /// in Stats/Settings even with a 5s stats interval.
    private func tabChanged() {
        guard panelState == .expanded else { return }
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
    /// (the drop saves without switching tabs, so this is the
    /// only feedback that it landed). Clears itself.
    @Published var shelfToast: String?
    private var shelfToastWork: DispatchWorkItem?

    func showShelfToast(count: Int) {
        shelfToastWork?.cancel()
        shelfToast = count == 1
            ? "Saved to Shelf"
            : "Saved \(count) files to Shelf"
        let work = DispatchWorkItem { [weak self] in
            self?.shelfToast = nil
            self?.shelfToastWork = nil
        }
        shelfToastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8,
                                      execute: work)
    }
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
    /// App that was frontmost before the panel took key status, so
    /// paste-a-clip can return focus to it.
    private(set) var previousApp: NSRunningApplication?

    private var cancellables = Set<AnyCancellable>()

    init() {
        updates = UpdateService(settings: settings)
        clips.maxItems = settings.clipMaxItems
        DesignTokens.userReduceMotion = settings.reduceMotion

        settings.objectWillChange
            .debounce(for: .seconds(0.3), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.applySettings() }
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
        collapseWork?.cancel()
        isCollapsing = false
        contentShown = false
        panelState = .hover
        notchPanel?.showHover()
        revealContent()
        media.setPanelExpanded(true, musicVisible: true)
        if settings.showWeather { weather.refreshIfStale() }
    }

    func expandPanel() {
        collapseWork?.cancel()
        isCollapsing = false
        if !panelVisible {
            previousApp = NSWorkspace.shared.frontmostApplication
        }
        // Publish the final size BEFORE the view swaps to expanded,
        // so content is laid out once at its final size and never
        // reflows/clips during the reveal.
        let finalSize = CGSize(width: expandedWidth, height: DesignTokens.panelHeight)
        if expandedPanelSize != finalSize { expandedPanelSize = finalSize }
        let alreadyShown = panelState == .expanded && contentShown
        if !alreadyShown { contentShown = false }
        panelState = .expanded
        notchPanel?.expand()
        if !alreadyShown { revealContent() }
        media.setPanelExpanded(true, musicVisible: tab == .home)
        if tab == .stats {
            metrics.start(refreshSeconds: settings.statsRefreshSeconds)
        } else {
            metrics.stop()
        }
        lyrics.setActive(tab == .home && settings.showLyrics)
        if settings.showWeather { weather.refreshIfStale() }
    }

    func collapsePanel() {
        guard panelState != .collapsed, !isCollapsing,
              !dragPinned, !modalPinned else { return }
        isCollapsing = true
        notchPanel?.beginCollapse()
        media.setPanelExpanded(false)
        metrics.stop()
        lyrics.setActive(false)
        withAnimation(.easeOut(duration: 0.16)) {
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.17, execute: work)
    }

    /// Mouse came back during the exit animation: cancel the
    /// collapse and spring the content back instead of getting
    /// stuck invisible under the cursor.
    func cancelCollapse() {
        guard isCollapsing else { return }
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
        if panelVisible { collapsePanel() } else { expandPanel() }
    }

    func open(tab: PanelTab) {
        self.tab = tab
        expandPanel()
    }

    /// Hotkey / menu entry to the Clipboard tab with the
    /// "Save new text" input already open and focused.
    func openClipboardEditor() {
        clipboardEditorPending = true
        open(tab: .clips)
    }

    // MARK: - Settings application

    func applySettings() {
        DesignTokens.userReduceMotion = settings.reduceMotion
        clips.maxItems = settings.clipMaxItems
        menuBar?.setVisible(settings.showInMenuBar)
        media.setPollSeconds(settings.spotifyPollSeconds)
        if panelVisible, tab == .stats {
            metrics.start(refreshSeconds: settings.statsRefreshSeconds)
        }
        notchPanel?.reposition()
        applyLaunchAtLogin()
        updates.applyAutomaticChecksSetting()
    }

    private func applyLaunchAtLogin() {
        do {
            if settings.launchAtLogin {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Unsigned/dev builds cannot register; the toggle stays as
            // the user set it and registration retries on next change.
        }
    }

    func refreshHotkeyConflicts() {
        guard let manager = hotkeyManager else {
            hotkeyConflictLines = []
            return
        }
        hotkeyConflictLines = HotkeyManager.Action.allCases
            .filter { manager.failedActions.contains($0) }
            .map { "\(manager.shortcut(for: $0).description) (\($0.title)) could not be registered — another app may already use it." }
    }

    func deleteAllData() {
        clips.deleteAll()
        shelf.clearAll()
        settings.resetToDefaults()
        applySettings()
        hotkeyManager?.registerDefaults()
    }
}
