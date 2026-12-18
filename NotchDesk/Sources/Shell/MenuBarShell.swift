import AppKit
import SwiftUI

/// Menu-bar shell.
/// On a non-notch Mac, or when the user prefers it, the notch lives as a
/// Menu-bar pill. Same content, same hotkey, same state — the panel is the
/// view, the shell is just where it anchors.
/// @unchecked Sendable: state is written on the main
/// queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class MenuBarShell: NSObject, @unchecked Sendable {
    private let appState: AppState
    private var statusItem: NSStatusItem?

    init(appState: AppState) {
        self.appState = appState
        super.init()
        setupStatusItem()
        buildMenu()
    }

    /// Creates the menu-bar item. No button.action is set: when an
    /// NSStatusItem has a menu, clicking the button shows the menu and
    /// the action never fires (the old code set both, so the
    /// Menu-bar pill toggle was dead). The toggle lives in the menu
    /// ("Show / Hide NotchDesk" below).
    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // Template image: renders correctly in light/dark and with the
        // System accent (rule 26).
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "capsule", accessibilityDescription: "NotchDesk")
            button.toolTip = "NotchDesk — your Mac, one glance away"
        }
        statusItem = item
    }

    /// Shows or hides the menu-bar item (Settings → "Show in menu bar",
    /// the old toggle changed a Bool and did nothing).
    func setVisible(_ visible: Bool) {
        if visible {
            if statusItem == nil { setupStatusItem(); buildMenu() }
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    private func buildMenu() {
        let menu = NSMenu()
        let open = NSMenuItem(title: "Show / Hide NotchDesk", action: #selector(togglePanel), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        let save = NSMenuItem(title: "Save Current Clipboard", action: #selector(saveClip), keyEquivalent: "")
        save.target = self
        menu.addItem(save)
        let play = NSMenuItem(title: "Spotify Play / Pause", action: #selector(playPause), keyEquivalent: "")
        play.target = self
        menu.addItem(play)
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit NotchDesk", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        statusItem?.menu = menu
    }

    @objc private func togglePanel() { appState.togglePanel() }
    @objc private func saveClip() {
        appState.clips.saveCurrentClipboard()
        appState.open(tab: .clips)
    }
    @objc private func playPause() { appState.media.togglePlayPause() }
    @objc private func openSettings() {
        appState.open(tab: .settings)
    }
    @objc private func quit() { NSApp.terminate(nil) }
}
