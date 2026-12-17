import AppKit
import SwiftUI

/// The floating notch panel.
///
/// There is no Dynamic Island framework on macOS, so the notch is
/// just a small always-on-top window: a borderless, non-activating
/// NSPanel at status-bar level that joins all Spaces and stays
/// visible over full-screen apps.
final class NotchPanel: NSPanel {
    private let appState: AppState
    private var hostingView: NSHostingView<NotchPanelView>?
    private var isExpanded = false
    /// Drag tracking: where the mouse was when the drag started, and where
    /// the panel was. A press without movement is a click (expand), a
    /// movement is a drag.
    private var dragStartMouse: NSPoint?
    private var dragStartOrigin: NSPoint?
    private var dragMoved = false
    /// Click-outside collapse: a global mouse
    /// monitor installed only while expanded. It sees clicks in
    /// OTHER apps (clicks on our own panel, sheets, save panels
    /// and menu-bar item are local and never reach it), so the
    /// panel collapses when the user clicks away.
    private var outsideClickMonitor: Any?
    private var outsideMouseDown: NSPoint?

    init(appState: AppState) {
        self.appState = appState
        super.init(
            contentRect: NSRect(origin: .zero, size: DesignTokens.pillSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        hasShadow = true
        backgroundColor = .clear
        isOpaque = false
        ignoresMouseEvents = false
        // Liquid Glass shell: the hosting view draws the glass; the panel
        // itself stays transparent (glass on the functional layer).
        let view = NotchPanelView(appState: appState)
        let hosting = NSHostingView(rootView: view)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        contentView = hosting
        hostingView = hosting
        positionCollapsed()
    }

    /// The screen the panel belongs on: the one under the mouse, falling
    /// back to the main screen (the old code always used
    /// NSScreen.main, which is wrong on external-display-only Macs and on
    /// multi-monitor setups where the user works on another screen).
    /// Used only while dragging (the panel follows the mouse) and as the
    /// fallback for a panel with no home yet.
    private func targetScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSPointInRect(mouse, $0.frame) } ?? NSScreen.main
    }

    /// The screen the panel belongs on — the one containing
    /// the saved pill position. The old code called targetScreen
    /// on every collapse/expand, so moving the mouse to another
    /// display teleported the pill there: the saved position was
    /// clamped to the mouse's screen. The pill's home is where the
    /// Pill is. The mouse's screen is only the fallback for a first
    /// launch (no saved position) or a disconnected display (the
    /// saved position is on no screen any more).
    private func homeScreen() -> NSScreen? {
        if let saved = appState.settings.notchPosition,
           let screen = NSScreen.screens.first(where: { NSPointInRect(saved, $0.frame) }) {
            return screen
        }
        return targetScreen()
    }

    /// Clamps a panel rect inside the given screen's visible frame so the
    /// Panel can never be dragged off-screen.
    private func clampedRect(_ rect: NSRect, on screen: NSScreen) -> NSRect {
        let visible = screen.visibleFrame
        var origin = rect.origin
        origin.x = min(max(origin.x, visible.minX), max(visible.minX, visible.maxX - rect.width))
        origin.y = min(max(origin.y, visible.minY), max(visible.minY, visible.maxY - rect.height))
        return NSRect(origin: origin, size: rect.size)
    }

    /// Centres the pill under the camera housing on the target screen —
    /// or restores the user's dragged position ("remembers
    /// position"). On a non-notch Mac the pill still centres at the top —
    /// first-class fallback, not an afterthought.
    func positionCollapsed() {
        guard let screen = homeScreen() else { return }
        let frame = screen.frame
        let size = DesignTokens.pillSize
        let origin: NSPoint
        if let saved = appState.settings.notchPosition {
            origin = saved
        } else {
            origin = NSPoint(x: frame.midX - size.width / 2, y: frame.maxY - size.height - 4)
        }
        setFrame(clampedRect(NSRect(origin: origin, size: size), on: screen), display: true)
    }

    func positionExpanded() {
        guard let screen = homeScreen() else { return }
        let frame = screen.frame
        // Small displays get the compact panel instead of a
        // 560×480 frame whose top is clamped off-screen. The size
        // is published first so the SwiftUI view sizes itself to
        // the same frame the window takes.
        let size = DesignTokens.panelSize(forVisibleFrame: screen.visibleFrame)
        appState.expandedPanelSize = size
        // Keep the panel centred on the pill's centre-x, so it expands
        // from where the user put the pill.
        let pillCentreX: NSPoint
        if let saved = appState.settings.notchPosition {
            pillCentreX = NSPoint(x: saved.x + DesignTokens.pillSize.width / 2, y: saved.y)
        } else {
            pillCentreX = NSPoint(x: frame.midX, y: 0)
        }
        let origin = NSPoint(x: pillCentreX.x - size.width / 2, y: frame.maxY - size.height - 8)
        setFrame(clampedRect(NSRect(origin: origin, size: size), on: screen), display: true)
    }

    func showCollapsed() {
        isExpanded = false
        removeOutsideClickMonitor()
        positionCollapsed()
        orderFrontRegardless()
    }

    func expand() {
        isExpanded = true
        positionExpanded()
        orderFrontRegardless()
        appState.panelVisible = true
        installOutsideClickMonitor()
    }

    func collapse() {
        isExpanded = false
        removeOutsideClickMonitor()
        positionCollapsed()
        appState.panelVisible = false
        // Focus returns to the previous app by itself: a non-activating
        // Panel never took focus, so there is nothing to restore. The old
        // code called NSApp.hide(nil) here, which hid the whole accessory
        // app — the menu-bar item/panel could disappear and the next
        // Hotkey might not fire while hidden. Removed.
    }

    deinit { removeOutsideClickMonitor() }

    // MARK: - Click-outside collapse

    /// whether a mouse down/up pair outside the panel should
    /// collapse it. A plain click (down and up both outside,
    /// barely moved) collapses. A drag never does: dragging a
    /// file from Finder to the shelf starts with a mousedown
    /// outside, and collapsing then would make the drop
    /// impossible. A sheet attached to the panel (onboarding,
    /// task editor) also blocks collapse — the
    /// Panel must not shrink out from under its own sheet.
    /// Pure, so the rule is testable without a window server.
    static func shouldCollapseForOutsideClick(down: NSPoint, up: NSPoint,
                                              panelFrame: NSRect,
                                              hasAttachedSheet: Bool) -> Bool {
        guard !hasAttachedSheet else { return false }
        guard !panelFrame.contains(down), !panelFrame.contains(up) else { return false }
        let moved = hypot(up.x - down.x, up.y - down.y)
        return moved < 4
    }

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .leftMouseUp, .rightMouseUp]
        ) { [weak self] event in
            guard let self else { return }
            switch event.type {
            case .leftMouseDown, .rightMouseDown:
                self.outsideMouseDown = NSEvent.mouseLocation
            case .leftMouseUp, .rightMouseUp:
                guard let down = self.outsideMouseDown else { return }
                self.outsideMouseDown = nil
                if Self.shouldCollapseForOutsideClick(
                    down: down, up: NSEvent.mouseLocation,
                    panelFrame: self.frame,
                    hasAttachedSheet: self.attachedSheet != nil) {
                    self.appState.collapsePanel()
                }
            default:
                break
            }
        }
    }

    private func removeOutsideClickMonitor() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
        outsideMouseDown = nil
    }

    /// Persists the pill position. The expanded panel's origin
    /// is derived from the pill position, so only the pill origin is stored.
    private func savePosition() {
        appState.settings.notchPosition = frame.origin
        appState.settings.save()
    }

    // MARK: - Collapsed pill drag

    /// The collapsed pill's SwiftUI tap gesture consumes mouse
    /// events, so the window-level mouseDown/Dragged below never
    /// fire while collapsed. The pill view therefore forwards its
    /// DragGesture here. Translation is SwiftUI points (y down);
    /// window origin is y up.
    private var pillDragStartOrigin: NSPoint?

    func pillDragChanged(translation: CGSize) {
        if pillDragStartOrigin == nil { pillDragStartOrigin = frame.origin }
        guard let start = pillDragStartOrigin, let screen = targetScreen() else { return }
        let origin = NSPoint(x: start.x + translation.width,
                             y: start.y - translation.height)
        setFrame(clampedRect(NSRect(origin: origin, size: DesignTokens.pillSize),
                             on: screen), display: true)
    }

    func pillDragEnded() {
        pillDragStartOrigin = nil
        savePosition()
    }

    override func mouseDown(with event: NSEvent) {
        // Record for a possible drag. A plain click (no movement) expands
        // the collapsed pill; a drag moves the panel instead.
        dragStartMouse = NSEvent.mouseLocation
        dragStartOrigin = frame.origin
        dragMoved = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startMouse = dragStartMouse, let startOrigin = dragStartOrigin else { return }
        let current = NSEvent.mouseLocation
        let delta = NSPoint(x: current.x - startMouse.x, y: current.y - startMouse.y)
        if abs(delta.x) > 2 || abs(delta.y) > 2 { dragMoved = true }
        guard dragMoved, let screen = targetScreen() else { return }
        // While expanded the drag clamps to the size the
        // Panel actually has (compact on a small display), not the
        // full size — otherwise a compact panel would be clamped
        // as if it were 560 wide.
        let size = isExpanded ? appState.expandedPanelSize : DesignTokens.pillSize
        let origin = NSPoint(x: startOrigin.x + delta.x, y: startOrigin.y + delta.y)
        setFrame(clampedRect(NSRect(origin: origin, size: size), on: screen), display: true)
    }

    override func mouseUp(with event: NSEvent) {
        if dragMoved {
            // A drag sets the pill position: derive it from the current
            // frame (if expanded, convert back to the pill origin so the
            // Pill reappears where the panel was).
            if isExpanded {
                // Derive the pill origin from the dragged
                // frame's actual origin — the old code took y from
                // frame.maxY, which always put the pill at the top
                // edge of where the panel was, discarding how far
                // down the panel had been dragged. The pill now
                // reappears at the dragged frame's origin,
                // clamped to its home screen.
                let pillOrigin = NSPoint(
                    x: frame.midX - DesignTokens.pillSize.width / 2,
                    y: frame.origin.y)
                if let screen = homeScreen() {
                    appState.settings.notchPosition = clampedRect(
                        NSRect(origin: pillOrigin, size: DesignTokens.pillSize),
                        on: screen).origin
                } else {
                    appState.settings.notchPosition = pillOrigin
                }
            } else {
                savePosition()
            }
            appState.settings.save()
        } else if !isExpanded {
            // Through AppState, so the
            // due-task check runs on a pill click exactly as on
            // the hotkey.
            appState.expandPanel()
        }
        dragStartMouse = nil
        dragStartOrigin = nil
        dragMoved = false
    }

    override func cancelOperation(_ sender: Any?) {
        // Esc closes the panel, never quits the app (rule 20).
        appState.collapsePanel()
    }
}
