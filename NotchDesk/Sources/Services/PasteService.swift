import AppKit
import CoreGraphics

/// Auto-paste into the frontmost app.
///
/// The only sanctioned route is Accessibility: the app must be
/// trusted (AXIsProcessTrusted), then it synthesises ⌘V with
/// CGEvent. Without the grant, paste degrades to copy-then-⌘V —
/// the item goes on the pasteboard and the user presses ⌘V
/// themselves. The UI says so plainly rather than pretending
/// auto-paste worked.
enum PasteService {
    /// Pastes the current pasteboard content into the frontmost app.
    /// Returns true only if the synthetic ⌘V was actually sent.
    @discardableResult
    static func pasteIntoFrontmostApp() -> Bool {
        // Attempting this IS attempting an
        // accessibility-gated action — record it, so the Privacy
        // Centre may report "Denied" from here on instead of
        // "Not asked". This is the single funnel for auto-paste
        // (search, clipboard panel, snippets), so every gated
        // attempt flows through here. The flag is one namespaced
        // boolean in the standard defaults — the production
        // PermissionsService reads the same store.
        guard AXIsProcessTrusted() else {
            UserDefaults.standard.set(true, forKey: PermissionsService.accessibilityRequestedKey)
            return false
        }
        guard let source = CGEventSource(stateID: .hidSystemState) else { return false }
        // A nil event posts nothing, so report failure instead
        // of claiming the ⌘V was sent — the return value is the only
        // honesty signal expand has for auto-paste.
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true), // 9 = V
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else { return false }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }
    // Sequential paste (⌘1–9 in the Clipboard panel) goes
    // through ClipboardService.paste(_:) — one copy path for
    // text/image/file items. The old pasteItem(at:from:) here
    // duplicated that logic, had zero call sites, and its doc
    // comment claimed ⌘1–9 had shipped when nothing wired it.
}
