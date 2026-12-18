import AppKit
import CoreGraphics

/// Synthetic ⌘V into the frontmost app. Needs Accessibility trust;
/// without it callers degrade to copy-then-⌘V and say so plainly.
enum PasteService {
    @discardableResult
    static func pasteIntoFrontmostApp() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        guard let source = CGEventSource(stateID: .hidSystemState),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
        else { return false }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }
}
