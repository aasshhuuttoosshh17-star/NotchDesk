import AppKit
import SwiftUI

/// The notch panel content.
/// Collapsed: a pill with clock + timer + music glyph. Expanded: the full
/// Panel with sidebar navigation and the active module.
/// Glass lives on the panel shell only; content uses standard
/// materials. Every icon-only button has a VoiceOver label.
struct NotchPanelView: View {
    @ObservedObject var appState: AppState
    /// Observed directly: the sidebar badge must update the
    /// moment a notification posts. (AppState forwards
    /// notifications since; direct observation stays
    /// correct and costs nothing.)
    @ObservedObject private var notifications: NotificationService
    /// Observed directly: the pill's timer and music
    /// glyphs read these services, and AppState deliberately
    /// does not forward them (1 Hz / polling) — without this
    /// the pill timer froze between unrelated publishes.
    @ObservedObject private var timer: TimerService
    @ObservedObject private var media: MediaService
    @State private var query = ""
    @State private var showOnboarding = false

    init(appState: AppState) {
        self.appState = appState
        _notifications = ObservedObject(wrappedValue: appState.notifications)
        _timer = ObservedObject(wrappedValue: appState.timer)
        _media = ObservedObject(wrappedValue: appState.media)
    }

    var body: some View {
        // GlassEffectContainer groups the shell glass (spec
        // ): nearby glass renders as one continuous surface instead
        // of stacked glass-on-glass.
        GlassEffectContainer(spacing: 0) {
            Group {
                if appState.panelVisible {
                    expandedPanel
                } else {
                    collapsedPill
                }
            }
        }
        // The token itself honours Reduce Motion now.
        .animation(DesignTokens.panelSpring, value: appState.panelVisible)
        .preferredColorScheme(appState.settings.theme.colorScheme)
        .onAppear {
            // First run shows the onboarding tour (the view
            // existed but was never presented anywhere).
            // Expand BEFORE presenting — the sheet used to
            // anchor on the collapsed 256×32 pill, hanging off a
            // sliver at the top of the screen. Deferred one
            // runloop turn: onAppear can fire while AppDelegate is
            // still wiring the shell (state.notchPanel is assigned
            // after the panel is created), and expandPanel needs
            // the real panel to set the expanded frame, not just
            // the panelVisible flag. By the next turn the shell
            // exists, the frame is 560×480, and the sheet anchors
            // on the expanded panel. Mac-verify: first launch
            // shows the expanded panel with the tour sheet
            // attached to it, centred, not clipped by the notch.
            if !appState.settings.onboardingCompleted {
                DispatchQueue.main.async {
                    appState.expandPanel()
                    showOnboarding = true
                }
            }
        }
        .sheet(isPresented: $showOnboarding) {
            // Completion is marked only by an explicit
            // finish/Skip/Try-it tap (onFinish), never by sheet
            // dismissal — an Esc-dismissed first run shows again
            // next launch instead of being silently consumed.
            OnboardingView(isPresented: $showOnboarding, appState: appState) {
                appState.settings.onboardingCompleted = true
                appState.settings.save()
            }
        }
        // The search command "Quit NotchDesk" asks first.
        .confirmationDialog("Quit NotchDesk?", isPresented: $appState.showQuitConfirm) {
            Button("Quit", role: .destructive) { NSApp.terminate(nil) }
        } message: {
            Text("Your notes, clipboard and settings are saved. You can reopen NotchDesk from the menu bar.")
        }
    }

    // MARK: - Collapsed pill

    /// the next wall-clock minute boundary, so the pill
    /// timelineView clock ticks exactly when the minute changes
    /// instead of drifting up to a minute behind real time
    /// (same helper as the dashboard clock).
    private var nextMinuteBoundary: Date {
        Calendar.current.nextDate(after: Date(), matching: DateComponents(second: 0),
                                  matchingPolicy: .nextTime) ?? Date()
    }

    private var collapsedPill: some View {
        HStack(spacing: 8) {
            Image(systemName: "capsule")
                .accessibilityLabel("NotchDesk")
            // The pill clock used to render Date once and
            // never update — with no timer running, nothing
            // playing and no notifications, the glanceable clock
            // froze until something else ticked. TimelineView
            // redraws every minute, aligned to the wall-clock
            // minute boundary (same pattern as the dashboard
            // clock).
            TimelineView(.periodic(from: nextMinuteBoundary, by: 60)) { context in
                Text(context.date, style: .time)
                    .font(.system(size: DesignTokens.bodySize, weight: .medium, design: .rounded))
                    .monospacedDigit()
            }
            if timer.phase != .idle {
                // The stopwatch counts up — the pill shows
                // its elapsed time, not a 00:00 remaining time,
                // and the VoiceOver label says "elapsed".
                let isStopwatch = timer.phase == .stopwatch || timer.pausedPhase == .stopwatch
                let shown = isStopwatch ? timer.stopwatchElapsed : timer.remaining
                Label(formatRemaining(shown), systemImage: "timer")
                    .font(.system(size: DesignTokens.bodySize, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .accessibilityLabel("Focus timer, \(formatRemaining(shown)) \(isStopwatch ? "elapsed" : "remaining")")
            }
            if let track = media.current, track.isPlaying {
                Image(systemName: "music.note")
                    .accessibilityLabel("Now playing")
            }
            // Unread notifications were invisible while
            // collapsed — the badge existed only in the sidebar
            // of the expanded panel. Bell + count, capped at 9+
            // (the pill is glanceable; the exact count is in
            // the panel).
            if notifications.unreadCount > 0 {
                HStack(spacing: 3) {
                    Image(systemName: "bell.fill")
                    Text(notifications.unreadCount > 9 ? "9+" : "\(notifications.unreadCount)")
                        .font(.system(size: DesignTokens.captionSize, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }
                .accessibilityLabel("\(notifications.unreadCount) unread notification\(notifications.unreadCount == 1 ? "" : "s")")
            }
            // The collapsed pill must not look healthy while
            // the database cannot open.
            if appState.appStateStorageError != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel("Your NotchDesk data could not be opened. Open the panel for recovery options.")
            }
        }
        .padding(.horizontal, 12)
        .frame(width: DesignTokens.pillSize.width, height: DesignTokens.pillSize.height)
        .notchGlass(cornerRadius: DesignTokens.pillCornerRadius)
        .onTapGesture { appState.expandPanel() }
        // Drag the pill to move it. The tap gesture above
        // consumes mouse events, so the NSPanel's own drag
        // handling never sees a collapsed-pill drag; forward the
        // SwiftUI drag to the panel instead. minimumDistance
        // keeps a plain click a click (expand).
        .simultaneousGesture(
            DragGesture(minimumDistance: 4)
                .onChanged { value in
                    appState.notchPanel?.pillDragChanged(translation: value.translation)
                }
                .onEnded { _ in
                    appState.notchPanel?.pillDragEnded()
                }
        )
    }

    // MARK: - Expanded panel

    private var expandedPanel: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            content
        }
        // Sized from AppState, not the DesignTokens
        // constant — the NSPanel publishes the compact size on
        // small displays, and the view must match the window or
        // it clips (or floats in a too-small window).
        .frame(width: appState.expandedPanelSize.width, height: appState.expandedPanelSize.height)
        .notchGlass(cornerRadius: DesignTokens.panelCornerRadius)
        .onExitCommand { appState.collapsePanel() } // Esc closes, never quits
    }

    private var sidebar: some View {
        VStack(spacing: 2) {
            ForEach([Panel.dashboard, .search, .clipboard, .notes, .tasks, .timer,
                     .monitoring, .music, .windows, .shelf, .snippets, .workspaces, .automation, .calendar, .notifications, .devtools]) { panel in
                Button {
                    appState.activePanel = panel
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Label(panel.title, systemImage: panel.symbol)
                            .labelStyle(.iconOnly)
                            .frame(width: DesignTokens.controlSize, height: DesignTokens.controlSize)
                            .background(appState.activePanel == panel ? Color.accentColor.opacity(0.2) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: DesignTokens.controlCornerRadius))
                        // The unread badge lives on the bell
                        // only — every other panel has no count to
                        // show, and a badge on the wrong icon would
                        // be a lie. Capped at 99 so a large count
                        // never overflows the 28pt button.
                        if panel == .notifications && notifications.unreadCount > 0 {
                            Text(notifications.unreadCount > 99 ? "99+" : "\(notifications.unreadCount)")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .frame(minHeight: 14)
                                .background(Color.red, in: Capsule())
                                .offset(x: 4, y: -4)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(panel == .notifications && notifications.unreadCount > 0
                                    ? "Notifications, \(notifications.unreadCount) unread" : panel.title)
                .help(panel.title)
            }
            Spacer()
            Button {
                appState.activePanel = .settings
            } label: {
                Label("Settings", systemImage: "gearshape")
                    .labelStyle(.iconOnly)
                    .frame(width: DesignTokens.controlSize, height: DesignTokens.controlSize)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Settings")
        }
        .padding(8)
    }

    @ViewBuilder
    private var content: some View {
        // While storage cannot open, every data panel is
        // replaced by the data-error state — never empty panels
        // pretending the user is new, never typing into a void.
        // Settings stays reachable (export, support info).
        if appState.appStateStorageError != nil && appState.activePanel != .settings {
            DataErrorView(appState: appState)
        } else {
            panelContent
        }
    }

    @ViewBuilder
    private var panelContent: some View {
        switch appState.activePanel {
        case .dashboard: DashboardView(appState: appState)
        case .search: SearchPanelView(appState: appState, query: $query)
        case .clipboard: ClipboardPanelView(appState: appState)
        case .notes: NotesPanelView(appState: appState)
        case .tasks: TasksPanelView(appState: appState)
        case .timer: TimerPanelView(appState: appState)
        case .monitoring: MonitoringPanelView(appState: appState)
        case .music: MusicPanelView(appState: appState)
        case .windows: WindowsPanelView(appState: appState)
        case .shelf: ShelfPanelView(appState: appState)
        case .snippets: SnippetsPanelView(appState: appState)
        case .workspaces: WorkspacesPanelView(appState: appState)
        case .automation: AutomationPanelView(appState: appState)
        case .calendar: CalendarPanelView(appState: appState)
        case .notifications: NotificationsPanelView(appState: appState)
        case .devtools: DevToolsPanelView(appState: appState)
        case .settings: SettingsPanelView(appState: appState)
        }
    }

    private func formatRemaining(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Per-panel load/save error banner: a failed load is not
/// an empty list, and a failed save is never silent. `retry`
/// Re-reads from disk; save errors clear on the next good write.
struct ServiceErrorBanner: View {
    let loadFailed: Bool
    let loadMessage: String
    let saveError: String?
    let retry: () -> Void

    var body: some View {
        if loadFailed {
            HStack(spacing: 8) {
                Label(loadMessage, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                Spacer()
                Button("Try again", action: retry).buttonStyle(.bordered)
            }
            .padding(.horizontal, 16)
        } else if let saveError {
            Label(saveError, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.red)
                .padding(.horizontal, 16)
        }
    }
}

/// The data-error state (): shown instead of every
/// data panel while the database cannot open or migrate. Copy,
/// action and a way back — no dead end, and nothing here deletes
/// data: "move aside" keeps the damaged file in Backups/.
/// Content surface: standard materials only, glass stays on the
/// Panel shell.
struct DataErrorView: View {
    @ObservedObject var appState: AppState
    @State private var showMoveAsideConfirm = false
    @State private var recoveryError: String?

    var body: some View {
        VStack(spacing: 12) {
            ContentUnavailableView(
                "Your NotchDesk data couldn’t be opened",
                systemImage: "exclamationmark.triangle",
                description: Text("Your notes, clipboard history and other data are still on this Mac — NotchDesk just can’t read the database right now, so capture is paused and nothing new is being saved. Freeing up disk space and trying again fixes most cases."))
            if let message = appState.storageErrorMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.center)
            }
            Text("Database: \(Storage.databaseURL.path)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(2)
            HStack(spacing: 8) {
                Button("Try again") {
                    recoveryError = appState.retryStorage() ? nil
                        : "Still couldn’t open the database. Your data has not been touched."
                }
                .buttonStyle(.borderedProminent)
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([Storage.databaseURL])
                }
                .buttonStyle(.bordered)
                Button("Move aside and start fresh…") { showMoveAsideConfirm = true }
                    .buttonStyle(.bordered)
            }
            if let recoveryError {
                Text(recoveryError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .confirmationDialog("Move the damaged database aside?",
                            isPresented: $showMoveAsideConfirm) {
            Button("Move aside and start fresh", role: .destructive) {
                recoveryError = appState.moveDatabaseAsideAndRetry()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The current database file is moved into the Backups folder next to it — it is not deleted, and support may still be able to recover your data from it. NotchDesk then starts with a new, empty database, so your panels will look empty until the old file is restored.")
        }
    }
}
