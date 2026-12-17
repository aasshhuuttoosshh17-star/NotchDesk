import AppKit
import Combine
import Foundation
import NotchDeskCore

/// Window management.
///
/// Window-level switching needs Accessibility (AXUIElement). If
/// it's denied we degrade to an app-level list — tapping a row
/// still switches to the app.
/// - Snapping halves/thirds is AX position/size writes; it works
/// on most apps, fails on some (fullscreen, utility windows) —
/// those failures must be silent no-ops, never a crash or a
/// half-moved window. AX coordinates are top-left origin;
/// AppKit frames are bottom-left — axTargetRect converts
/// (the old code wrote AppKit Y as AX Y, so top/bottom
/// halves swapped and every snap was offset by the menu bar).
/// - No window thumbnails: ScreenCaptureKit would need Screen
/// Recording permission, and no capture code exists. Rows show
/// the app icon + window title.
/// @unchecked Sendable: state is written on the main
/// queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class WindowService: ObservableObject, @unchecked Sendable {
    struct WindowInfo: Identifiable, Sendable {
        var id: String
        var title: String
        var appName: String
        var appBundleID: String
        var isFrontmost: Bool
        /// For window-level focus: re-resolve the AX element at
        /// tap time (elements go stale; pid + index is the
        /// stable-enough handle a list row can carry).
        var pid: pid_t = 0
        var windowIndex: Int = 0
    }

    @Published private(set) var windows: [WindowInfo] = []
    @Published private(set) var accessibilityGranted: Bool = false

    func refresh() {
        accessibilityGranted = AXIsProcessTrusted()
        guard accessibilityGranted else {
            // Degraded: app-level list from NSWorkspace, no window control.
            windows = NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular }
                .map { WindowInfo(id: $0.bundleIdentifier ?? $0.localizedName ?? "?", title: $0.localizedName ?? "?",
                                  appName: $0.localizedName ?? "?", appBundleID: $0.bundleIdentifier ?? "",
                                  isFrontmost: $0.isActive, pid: $0.processIdentifier) }
            return
        }
        windows = listWindowsViaAX()
    }

    private func listWindowsViaAX() -> [WindowInfo] {
        var out: [WindowInfo] = []
        // Per-app windows via the running applications list.
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            let pid = app.processIdentifier
            let element = AXUIElementCreateApplication(pid)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success,
                  let axWindows = value as? [AXUIElement] else { continue }
            // The AX windows array is not guaranteed
            // frontmost-first — the frontmost window is the
            // app's kAXFocusedWindowAttribute, compared per
            // window (CFEqual on the underlying element).
            var focusedRef: CFTypeRef?
            let focused = (AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success)
                ? focusedRef.flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil } : nil
            for (i, win) in axWindows.enumerated() {
                var titleRef: CFTypeRef?
                let rawTitle = (AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success)
                    ? (titleRef as? String ?? "") : ""
                // An empty title rendered as a blank row —
                // fall back to the app name, so every row has a
                // label.
                let title = rawTitle.isEmpty ? (app.localizedName ?? "") : rawTitle
                out.append(WindowInfo(id: "\(app.bundleIdentifier ?? "?")-\(i)", title: title,
                                      appName: app.localizedName ?? "", appBundleID: app.bundleIdentifier ?? "",
                                      isFrontmost: focused.map { CFEqual($0, win) } ?? false,
                                      pid: pid, windowIndex: i))
            }
        }
        return out
    }

    /// Switches to a window. Without Accessibility this
    /// still activates the app — the banner promises app-level
    /// switching, and the old `guard accessibilityGranted`
    /// Made every row tap a silent no-op in exactly the state
    /// the banner describes. With Accessibility, the specific
    /// window is raised and focused after activation.
    func focus(_ window: WindowInfo) {
        // R15 note: activate's Bool used to be ignored — if
        // activation fails, the AX raise is still attempted on
        // A possibly background app. A failed activation now
        // stops here instead.
        guard let app = NSWorkspace.shared.runningApplications
                .first(where: { $0.bundleIdentifier == window.appBundleID }),
              app.activate() else { return }
        guard AXIsProcessTrusted(), window.pid != 0 else { return }
        let element = AXUIElementCreateApplication(window.pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success,
              let axWindows = value as? [AXUIElement],
              axWindows.indices.contains(window.windowIndex) else { return }
        let win = axWindows[window.windowIndex]
        AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(win, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }

    // MARK: - Window layout capture / restore

    /// captures the frontmost window's frame for each running app in
    /// `bundleIDs`, for a workspace's advanced restore. Needs
    /// accessibility: without it every app is skipped and the result
    /// is empty — the caller records that no layout was captured, it
    /// never claims a layout exists. A window that refuses to report
    /// its frame (fullscreen, utility window) is skipped silently,
    /// never failing the whole capture (same rule as snapFrontmost).
    func captureLayout(for bundleIDs: [String]) -> [String: WindowFrame] {
        guard AXIsProcessTrusted() else { return [:] }
        var layout: [String: WindowFrame] = [:]
        for bundleID in bundleIDs {
            guard let app = NSWorkspace.shared.runningApplications
                    .first(where: { $0.bundleIdentifier == bundleID }),
                  let frame = focusedWindowFrame(of: app) else { continue }
            layout[bundleID] = frame
        }
        return layout
    }

    /// Applies a captured layout: each app's frontmost window is
    /// moved and resized to its saved frame. Returns how many windows
    /// were moved and how many were skipped (app not running, window
    /// refused, Accessibility revoked since capture). A failure on
    /// one window never touches the others, and a half-moved window
    /// is not counted as applied: position and size must both be set
    /// (`moveWindow` restores the original frame when
    /// either write fails, so a counted "applied" window really
    /// moved and resized, and a skipped one is where it was).
    func applyLayout(_ layout: [String: WindowFrame]) -> (applied: Int, skipped: Int) {
        guard AXIsProcessTrusted() else { return (0, layout.count) }
        var applied = 0
        var skipped = 0
        for (bundleID, frame) in layout {
            guard let app = NSWorkspace.shared.runningApplications
                    .first(where: { $0.bundleIdentifier == bundleID }),
                  let win = focusedWindowElement(of: app) else {
                skipped += 1
                continue
            }
            if moveWindow(win, to: frame) { applied += 1 } else { skipped += 1 }
        }
        return (applied, skipped)
    }

    /// Moves + resizes one window to a frame, atomically as far as
    /// accessibility allows. The old code set position then
    /// size and counted each result independently — if the size
    /// write failed after the position write succeeded, the window
    /// had moved but not resized, contradicting the header promise
    /// of "never a half-moved window". Now: the original frame is
    /// read first; size is set before position (so a position
    /// failure leaves the window unmoved); and on any failure the
    /// original frame is restored best-effort. Returns true only
    /// when both writes succeeded. A window that refuses to report
    /// its frame is left alone — with nothing to restore to, a
    /// half-move could not be undone, so the move is a silent
    /// no-op (same rule as captureLayout).
    private func moveWindow(_ win: AXUIElement, to frame: WindowFrame) -> Bool {
        guard let original = self.frame(of: win) else { return false }
        var size = CGSize(width: frame.width, height: frame.height)
        var position = CGPoint(x: frame.x, y: frame.y)
        let sizeOK: Bool
        if let sizeValue = AXValueCreate(.cgSize, &size) {
            sizeOK = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeValue) == .success
        } else {
            sizeOK = false
        }
        let positionOK: Bool
        if sizeOK, let posValue = AXValueCreate(.cgPoint, &position) {
            positionOK = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posValue) == .success
        } else {
            positionOK = false
        }
        guard sizeOK && positionOK else {
            // Best-effort restore: the window goes back where it
            // was, so a failed move never leaves it half-moved.
            // The restore itself can fail (a window that refuses
            // writes refuses the restore too) — the result is
            // ignored; the move is still reported as failed.
            var origSize = CGSize(width: original.width, height: original.height)
            var origPosition = CGPoint(x: original.x, y: original.y)
            if let sizeValue = AXValueCreate(.cgSize, &origSize) {
                _ = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeValue)
            }
            if let posValue = AXValueCreate(.cgPoint, &origPosition) {
                _ = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posValue)
            }
            return false
        }
        return true
    }

    /// The frame of one AX window element, or nil when it refuses
    /// to report its position or size.
    private func frame(of win: AXUIElement) -> WindowFrame? {
        var posRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef) == .success,
              let posRef, CFGetTypeID(posRef) == AXValueGetTypeID() else { return nil }
        let posValue = posRef as! AXValue
        var point = CGPoint.zero
        guard AXValueGetValue(posValue, .cgPoint, &point) else { return nil }
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let sizeRef, CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        let sizeValue = sizeRef as! AXValue
        var size = CGSize.zero
        guard AXValueGetValue(sizeValue, .cgSize, &size) else { return nil }
        return WindowFrame(x: point.x, y: point.y, width: size.width, height: size.height)
    }

    /// Whether the app has a focused window right now: the
    /// restore wait uses this, not just "is running" — an app that
    /// has launched but has no focused window yet is not ready for
    /// applyLayout, which would skip it. False without Accessibility
    /// (there is no window to find), so the caller checks that
    /// first instead of waiting out the timeout for nothing.
    func hasFocusedWindow(for bundleID: String) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        guard let app = NSWorkspace.shared.runningApplications
                .first(where: { $0.bundleIdentifier == bundleID }) else { return false }
        return focusedWindowElement(of: app) != nil
    }

    /// The frontmost window's frame for one app, or nil when the app
    /// has no focused window or refuses to report its frame.
    /// (shares the single frame-read with moveWindow.)
    private func focusedWindowFrame(of app: NSRunningApplication) -> WindowFrame? {
        guard let win = focusedWindowElement(of: app) else { return nil }
        return frame(of: win)
    }

    /// The app's focused window element, or nil when there is none.
    private func focusedWindowElement(of app: NSRunningApplication) -> AXUIElement? {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() else { return nil }
        return winRef as! AXUIElement
    }

    enum Snap: String, CaseIterable {
        case leftHalf, rightHalf, topHalf, bottomHalf, leftThird, centreThird, rightThird, maximise
        /// Human labels (the old UI showed the raw enum names
        /// "leftHalf", "centreThird" to the user).
        var displayName: String {
            switch self {
            case .leftHalf: return "Left half"
            case .rightHalf: return "Right half"
            case .topHalf: return "Top half"
            case .bottomHalf: return "Bottom half"
            case .leftThird: return "Left third"
            case .centreThird: return "Centre third"
            case .rightThird: return "Right third"
            case .maximise: return "Maximise"
            }
        }
    }
    /// The AX target rect for a snap (snap test).
    /// `visibleFrame` is AppKit coordinates (bottom-left origin,
    /// the screen's usable area); the result is AX coordinates
    /// (top-left origin, flipped around the PRIMARY screen's
    /// height — the screen whose AppKit origin is 0,0). The old
    /// code wrote the AppKit rect straight into AX position, so
    /// top/bottom halves swapped, full-height snaps sat a menu
    /// bar too low, and multi-monitor Y was wrong. Pure, so the
    /// conversion is testable without a window server.
    static func axTargetRect(snap: Snap, visibleFrame frame: NSRect,
                             primaryScreenHeight: CGFloat) -> NSRect {
        let target: NSRect
        switch snap {
        case .leftHalf: target = NSRect(x: frame.minX, y: frame.minY, width: frame.width / 2, height: frame.height)
        case .rightHalf: target = NSRect(x: frame.midX, y: frame.minY, width: frame.width / 2, height: frame.height)
        case .topHalf: target = NSRect(x: frame.minX, y: frame.midY, width: frame.width, height: frame.height / 2)
        case .bottomHalf: target = NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height / 2)
        case .leftThird: target = NSRect(x: frame.minX, y: frame.minY, width: frame.width / 3, height: frame.height)
        case .centreThird: target = NSRect(x: frame.minX + frame.width / 3, y: frame.minY, width: frame.width / 3, height: frame.height)
        case .rightThird: target = NSRect(x: frame.maxX - frame.width / 3, y: frame.minY, width: frame.width / 3, height: frame.height)
        case .maximise: target = frame
        }
        return NSRect(x: target.origin.x,
                      y: primaryScreenHeight - target.origin.y - target.height,
                      width: target.width, height: target.height)
    }

    /// Converts an AX rect (top-left origin) to AppKit
    /// coordinates (bottom-left origin) — the inverse flip, for
    /// finding which screen a window is on.
    static func appKitRect(fromAX rect: NSRect, primaryScreenHeight: CGFloat) -> NSRect {
        NSRect(x: rect.origin.x,
               y: primaryScreenHeight - rect.origin.y - rect.height,
               width: rect.width, height: rect.height)
    }

    func snapFrontmost(to snap: Snap) {
        // Live check, not the cached banner state: a grant made
        // since the last refresh must work immediately.
        guard AXIsProcessTrusted(),
              let frontApp = NSWorkspace.shared.frontmostApplication else { return }
        let element = AXUIElementCreateApplication(frontApp.processIdentifier)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() else { return }
        let win = winRef as! AXUIElement
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        // Snap on the screen the window is actually on
        // (NSScreen.main is the screen with the key window/menu
        // bar, wrong on multi-monitor setups), falling back to
        // the main screen when the window's frame is unreadable.
        var screen = NSScreen.main
        if let frame = focusedWindowFrame(of: frontApp) {
            let axRect = NSRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
            let centre = NSPoint(x: axRect.midX,
                                 y: Self.appKitRect(fromAX: axRect, primaryScreenHeight: primaryHeight).midY)
            screen = NSScreen.screens.first { $0.frame.contains(centre) } ?? screen
        }
        guard let screen else { return }
        let target = Self.axTargetRect(snap: snap, visibleFrame: screen.visibleFrame,
                                       primaryScreenHeight: primaryHeight)
        // One atomic move — size then position, original
        // frame restored on failure. Failures are silent no-ops
        // by design (some windows refuse); the return is
        // ignored, as before.
        _ = moveWindow(win, to: WindowFrame(x: target.origin.x, y: target.origin.y,
                                            width: target.size.width, height: target.size.height))
    }
}
