import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    var notchPanel: NotchPanel?
    var menuBar: MenuBarShell?
    var hotkeys: HotkeyManager?
    /// This process is a second copy and is quitting in
    /// favour of the running one: it must not persist
    /// settings/chat state over the real instance's.
    private var isDuplicateInstance = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single instance. LaunchServices normally prevents
        // a second copy, but `open -n`, a copied bundle or a
        // dev build beside the installed one bypasses that —
        // and two copies would fight over the notch, the
        // global hotkeys and the same data files. The older
        // process wins (lower PID, so two simultaneous
        // launches cannot both quit); the newer activates it
        // and exits before creating a panel or registering
        // any hotkey.
        if let bundleID = Bundle.main.bundleIdentifier {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let existing = NSRunningApplication
                .runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != ownPID
                    && $0.processIdentifier < ownPID }
                .sorted { $0.processIdentifier < $1.processIdentifier }
                .first
            if let existing {
                isDuplicateInstance = true
                existing.activate()
                NSApp.terminate(nil)
                return
            }
        }
        NSApp.setActivationPolicy(.accessory)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        installEditMenu()

        let state = AppState.shared
        let panel = NotchPanel(appState: state)
        notchPanel = panel
        menuBar = MenuBarShell(appState: state)
        hotkeys = HotkeyManager(appState: state)
        state.notchPanel = panel
        state.menuBar = menuBar
        state.hotkeyManager = hotkeys
        hotkeys?.onFailuresChanged = { [weak state] in
            state?.refreshHotkeyConflicts()
        }
        hotkeys?.registerDefaults()
        state.refreshHotkeyConflicts()

        state.media.start(pollSeconds: state.settings.spotifyPollSeconds)
        // Stats sampling starts only when the panel expands (see
        // AppState.expandPanel) and stops on collapse — no background
        // sampling while the app sits invisible in the notch.
        state.updates.startAutomaticChecks()
        menuBar?.setVisible(state.settings.showInMenuBar)
        // Re-apply settings at launch: launch-at-login is
        // re-registered/re-checked against SMAppService's real
        // status (incl. requiresApproval), and every other
        // service-side setting is pushed to its owner once,
        // instead of only taking effect on the first change.
        state.applySettings()
        panel.showCollapsed()
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !isDuplicateInstance else { return }
        // Flush any unsaved Starvii chat state first, so a quit
        // mid-conversation never loses the last exchange; then
        // persist settings as before.
        AppState.shared.starvii.persistNow()
        AppState.shared.settings.save()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !isDuplicateInstance else { return false }
        AppState.shared.expandPanel()
        return true
    }

    /// A hidden Edit menu so ⌘A/C/V/X/Z work in the panel's text fields
    /// even though the app has no visible menu bar of its own.
    private func installEditMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "Quit NotchDesk",
                                   action: #selector(NSApplication.terminate(_:)),
                                   keyEquivalent: "q"))
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        editMenu.addItem(NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"))
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = editMenu
        NSApp.mainMenu = mainMenu
    }
}
