import AppKit
import SwiftUI

/// AppKit delegate: owns the shell objects SwiftUI cannot.
/// The notch panel + menu bar are created here, after launch, so a failure
/// in the shell never prevents the app from launching at all.
final class AppDelegate: NSObject, NSApplicationDelegate {
    var notchPanel: NotchPanel?
    var menuBar: MenuBarShell?
    var hotkeys: HotkeyManager?
    weak var appState: AppState?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory) // No Dock icon, no main window
        let state = AppState.shared
        self.appState = state
        // The AppState is the shared singleton (AppState.shared), so the
        // delegate and the SwiftUI scene always drive the same state.
        // No force-unwrap — the panel is created on the line
        // above, so pass the non-optional local instead of
        // unwrapping the property that was just assigned.
        let panel = NotchPanel(appState: state)
        notchPanel = panel
        menuBar = MenuBarShell(appState: state, notchPanel: panel)
        hotkeys = HotkeyManager(appState: state)
        hotkeys?.registerDefaults()
        // Workspace restore shortcuts: the three built-in
        // Workspaces ship with ⌥⇧1/2/3. Registered here, at launch,
        // because AppState.init runs before the hotkey manager exists;
        // later changes re-register via AppState's workspaces
        // subscription (registerWorkspaceHotkeys).
        hotkeys?.registerWorkspaceShortcuts(state.workspaces.workspaces) { [weak state] id in
            state?.restoreWorkspaceFromHotkey(id)
        }
        // Hand the shell to AppState so the single toggle (AppState.
        // TogglePanel/expandPanel/collapsePanel) drives state AND frame
        // together, and so Settings can rebind hotkeys and
        // show/hide the menu bar.
        state.notchPanel = notchPanel
        state.menuBar = menuBar
        state.hotkeyManager = hotkeys
        // Clipboard capture starts at launch used to
        // have no call site at all, so history stayed empty forever).
        // Start is idempotent, so a second call is harmless.
        // While the data-error state is up, capture and
        // Automation must not run — every save would silently
        // vanish and recipes would fire against empty state.
        // AppState.retryStorage starts both after recovery.
        if state.appStateStorageError == nil {
            state.clipboard.start()
            // Automation starts at launch: the time poll and the
            // app-launch observer. start is idempotent, and it is called
            // here — not in AppState.init — so tests that construct an
            // AppState never start the poll or fire recipes.
            state.automation.start()
            // Tasks that fell due while the app was not
            // running leave their centre rows now. (The system
            // notifications fired on time regardless.)
            state.tasks.checkDueTasks()
        }
        // Updates: automatic checks start after
        // launch, never on the launch path. When unconfigured or
        // when the user turned automatic checks off, this is a
        // no-op; otherwise the first pre-check runs 60 s later,
        // in the background, and Sparkle's daily schedule takes
        // over. An update never blocks launch and never touches
        // local data.
        state.updates.startAutomaticChecks()
        state.menuBar?.setVisible(state.settings.showInMenuBar)
        notchPanel?.showCollapsed()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Persist timer + clipboard state before exit (timer survives restart).
        appState?.timer.persist()
        appState?.clipboard.persist()
        // Settings auto-save is debounced 0.3 s — a change
        // made just before quit (including updateLastCheckAt and
        // dev-pinned-projects, the class) would be lost,
        // because no save runs on terminate. Save synchronously
        // here; it is the same write the debounce would have made.
        appState?.settings.save()
        // Flush a pending note draft. Typing then quitting
        // inside the 0.5 s autosave debounce would otherwise lose the
        // keystrokes —.onDisappear is not guaranteed to run before
        // termination, and the debounce task is cancelled on quit. A nil
        // closure (Notes panel never appeared) is a safe no-op.
        appState?.flushPendingNoteDraft?()
    }

    func applicationWillResignActive(_ notification: Notification) {
        // The same flush when the app loses focus (sleep,
        // lock, app switch). A quit is not the only way the process can
        // go away with a debounced save still pending, and flushing
        // early is harmless — the write is the same one the debounce
        // would have made, just sooner.
        appState?.flushPendingNoteDraft?()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // A calendar authorisation change made in System
        // Settings while the panel was open was not picked up
        // until manual Re-check — EKEventStoreChanged does not
        // reliably fire for authorisation changes. Returning
        // to the app (the moment after toggling the switch in
        // System Settings) re-reads the status: refresh
        // re-reads accessState synchronously and refetches
        // off-main, so this is cheap and safe.
        appState?.calendar.refresh()
        // The same return is when every other permission
        // changes — re-read them all, so the Privacy Centre
        // never says "Not asked" after a grant.
        appState?.permissions.recheckAll()
        // The ticker stops while the timer is idle or
        // paused, so it no longer re-checks the day every
        // second — refresh on becoming active instead, so
        // "sessions today" rolls over at midnight even when the
        // app sat idle overnight.
        appState?.timer.refreshSessionsDay()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        appState?.expandPanel()
        return true
    }
}
