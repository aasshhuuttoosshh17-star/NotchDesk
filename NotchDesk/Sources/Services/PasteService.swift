import AppKit
import CoreGraphics

/// Synthetic ⌘V. Needs Accessibility trust; without it callers
/// degrade to copy-then-⌘V and say so plainly.
enum PasteService {
    /// Post ⌘V only if `target` is verified to be the frontmost
    /// application right now and is not NotchDesk itself. This
    /// is the last-moment re-check behind the caller's
    /// activate-and-wait loop: a ⌘V must never land in whatever
    /// app happens to be frontmost instead.
    @discardableResult
    static func paste(into target: NSRunningApplication) -> Bool {
        guard !target.isTerminated,
              target.processIdentifier
                != ProcessInfo.processInfo.processIdentifier,
              NSWorkspace.shared.frontmostApplication?.processIdentifier
                == target.processIdentifier
        else { return false }
        return pasteIntoFrontmostApp()
    }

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
