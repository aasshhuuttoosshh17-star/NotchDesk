import AppKit
import SwiftUI

/// Geometry of the camera notch on one screen, derived — never hardcoded.
struct NotchGeometry: Equatable {
    var notchRect: NSRect
    var menuBarHeight: CGFloat
    var hasNotch: Bool

    /// Last real notch seen per screen frame. In full screen
    /// macOS reports safeAreaInsets.top == 0 and nil auxiliary
    /// areas (the menu bar is gone), which used to make the
    /// geometry "no notch": trigger and peek then fell back to
    /// a generic top strip instead of the hardware notch the
    /// user is actually hovering. The notch does not move when
    /// an app goes full screen, so reuse the cached rect.
    /// Main-thread only (all panel geometry work is).
    /// Keyed by display ID + frame: two displays can share
    /// a frame (mirroring, identical externals) and one
    /// display can change frame (resolution switch) — a
    /// frame-only key could hand one display's notch to
    /// another. Entries for displays/frames that no longer
    /// exist are pruned on every lookup.
    private nonisolated(unsafe) static var cachedNotch: [String: NSRect] = [:]

    private static func cacheKey(for screen: NSScreen) -> String {
        let id = (screen.deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
            .uint32Value ?? 0
        return "\(id)|\(screen.frame)"
    }

    static func forScreen(_ screen: NSScreen) -> NotchGeometry {
        let safeTop = screen.safeAreaInsets.top
        let menuBand = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        let liveKeys = Set(NSScreen.screens.map { cacheKey(for: $0) })
        cachedNotch = cachedNotch.filter { liveKeys.contains($0.key) }
        let key = cacheKey(for: screen)
        if safeTop > 0,
           let left = screen.auxiliaryTopLeftArea,
           let right = screen.auxiliaryTopRightArea {
            let rect = NSRect(x: left.maxX,
                              y: screen.frame.maxY - safeTop,
                              width: max(0, right.minX - left.maxX),
                              height: safeTop)
            cachedNotch[key] = rect
            return NotchGeometry(notchRect: rect, menuBarHeight: menuBand, hasNotch: true)
        }
        if let cached = cachedNotch[key] {
            return NotchGeometry(notchRect: cached,
                                 menuBarHeight: cached.height,
                                 hasNotch: true)
        }
        return NotchGeometry(notchRect: .zero, menuBarHeight: menuBand, hasNotch: false)
    }
}

/// Hosting view that takes the first click. In a non-activating panel of
/// an accessory app every click is a "first mouse" click; without this,
/// buttons appear to ignore clicks.
final class NotchHostingView<Content: View>: NSHostingView<Content> {
    var wantsKeyboard = false
    var onHoverChange: ((Bool) -> Void)?
    /// A file/image drag entered the panel (collapsed notch,
    /// hover peek or expanded): pin the panel open, and open
    /// the Shelf if it wasn't already expanded. Expanded on any
    /// tab, the drag just pins — SwiftUI's whole-panel onDrop
    /// shows the highlight and saves to the Shelf in place.
    var onDragEntered: (() -> Void)?
    /// Drop landed while not expanded: the panel adds the files
    /// itself and returns true. Returning false (always, while
    /// expanded) lets SwiftUI's onDrop handle it — ShelfView's
    /// on the Shelf tab, ExpandedView's drop-to-Shelf (no tab
    /// switch, toast confirmation) on every other tab.
    var onDragDrop: ((NSDraggingInfo) -> Bool)?
    var onDragEnded: (() -> Void)?
    private var tracking: NSTrackingArea?

    /// Types the notch itself accepts, in every panel state, so
    /// dragging a screenshot/file onto the collapsed notch or
    /// hover peek opens the Shelf instead of doing nothing.
    static var dragTypes: [NSPasteboard.PasteboardType] {
        [.fileURL, .png, .tiff]
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { wantsKeyboard }

    // SwiftUI registers/unregisters its own drop types as the
    // Shelf's onDrop appears and disappears; always keep the
    // notch's own types registered alongside them.
    override func registerForDraggedTypes(
        _ newTypes: [NSPasteboard.PasteboardType]) {
        super.registerForDraggedTypes(
            Array(Set(newTypes + Self.dragTypes)))
    }

    override func unregisterDraggedTypes() {
        super.registerForDraggedTypes(Self.dragTypes)
    }

    override func draggingEntered(
        _ sender: NSDraggingInfo) -> NSDragOperation {
        onDragEntered?()
        let operation = super.draggingEntered(sender)
        return operation.isEmpty ? .copy : operation
    }

    override func draggingUpdated(
        _ sender: NSDraggingInfo) -> NSDragOperation {
        let operation = super.draggingUpdated(sender)
        return operation.isEmpty ? .copy : operation
    }

    override func performDragOperation(
        _ sender: NSDraggingInfo) -> Bool {
        if let onDragDrop, onDragDrop(sender) { return true }
        return super.performDragOperation(sender)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        super.draggingEnded(sender)
        onDragEnded?()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // Add once. With .inVisibleRect the area follows the view's
        // bounds automatically, so tearing it down and re-adding it
        // on every layout pass (SwiftUI content updates ~1/s) only
        // makes AppKit synthesise fresh mouseExited/mouseEntered
        // pairs — with the cursor parked at the top of the screen
        // that re-armed the exit-collapse over and over and the
        // peek flickered open/closed.
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { onHoverChange?(true) }
    override func mouseExited(with event: NSEvent) { onHoverChange?(false) }
}

/// The floating panel, hanging directly underneath the camera notch.
///
/// Click reliability, by construction:
/// - borderless non-activating panel, level above the menu bar (set last;
///   isFloatingPanel would reset it), ignoresMouseEvents permanently false
/// - gated key status: canBecomeKey only while expanded, so text fields
///   work without stealing focus while collapsed
/// - hosting view accepts first mouse, sizingOptions empty, pinned to the
///   content view: window frame == visible panel == hit area
/// - no drag-to-move and no window-background dragging to swallow presses
/// - constrainFrameRect override so AppKit never evicts it below the
///   menu bar on wake / display change
final class NotchPanel: NSPanel {
    private let appState: AppState
    private var hosting: NotchHostingView<NotchPanelView>?
    private(set) var state: PanelState = .collapsed
    var isExpanded: Bool { state == .expanded }
    private var allowsKey = false
    private nonisolated(unsafe) var outsideClickMonitor: Any?
    private nonisolated(unsafe) var mouseMovedMonitor: Any?
    private nonisolated(unsafe) var localMouseMovedMonitor: Any?
    /// Hover is position-derived, never event-trusting: entered/
    /// exited events, mouse-moved events and a watchdog tick all
    /// funnel into evaluateHover(), which decides from where the
    /// cursor actually is. Separate work items for the open
    /// intent and the watchdog — sharing one meant a spurious
    /// entered (synthesised on layout/frame jumps) cancelled a
    /// pending exit check and the peek stuck open, and a spurious
    /// exited cancelled the open intent and the peek never opened
    /// under a stationary cursor.
    private var intentWork: DispatchWorkItem?
    private var watchdogWork: DispatchWorkItem?
    /// Cached hover geometry (see refreshZones): the trigger that
    /// opens the peek and the zone that keeps it open. The trigger
    /// is strictly inside the zone (hysteresis), so boundary
    /// jitter cannot toggle the peek.
    private var triggerZone: NSRect = .zero
    private var hoverZoneRect: NSRect = .zero
    /// A left press began outside the expanded panel. It might
    /// be a plain outside click (collapse on release) or the
    /// start of a file drag into the Shelf (must stay open) —
    /// indistinguishable at mouse-down, so the collapse decision
    /// is deferred until the button is released. Collapsing on
    /// mouse-down was why clicking to drag a screenshot/file
    /// closed the notch before the drag even started.
    private var outsidePressPending = false
    /// Which mouse button the deferred press / drag pin is
    /// waiting on (pressedMouseButtons bitmask: 1 left,
    /// 2 right, 4+ other). Right/other outside presses are
    /// deferred exactly like left ones; polling only the
    /// left button would decide them at mouse-down.
    private var dragButtonMask = 1
    /// This drag opened the panel (it was collapsed/hover):
    /// on drop the panel stays open but must not hold key
    /// status or app activation it never needed.
    private var dragOpenedPanel = false
    private var dragPollWork: DispatchWorkItem?
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?
    private nonisolated(unsafe) var spaceObserver: NSObjectProtocol?
    private nonisolated(unsafe) var appObserver: NSObjectProtocol?
    private var reassertWork: DispatchWorkItem?

    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    init(appState: AppState) {
        self.appState = appState
        super.init(contentRect: NSRect(origin: .zero,
                                       size: CGSize(width: DesignTokens.pillFallbackWidth,
                                                    height: DesignTokens.pillHeight)),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        appearance = NSAppearance(named: .darkAqua)
        hidesOnDeactivate = false
        canHide = false
        isReleasedWhenClosed = false
        isMovable = false
        isMovableByWindowBackground = false
        ignoresMouseEvents = false
        // Mouse-moved only while collapsed, where the local
        // monitor below needs it for the extended trigger;
        // hover/expanded turn it off (watchdog/tracking
        // cover those, and moved events would flood).
        acceptsMouseMovedEvents = true
        becomesKeyOnlyIfNeeded = true
        animationBehavior = .none
        applyLayering()

        let hosting = NotchHostingView(rootView: NotchPanelView(appState: appState))
        hosting.sizingOptions = []
        hosting.translatesAutoresizingMaskIntoConstraints = false
        hosting.onHoverChange = { [weak self] inside in self?.hoverChanged(inside) }
        hosting.onDragEntered = { [weak self] in self?.dragEnteredPanel() }
        hosting.onDragDrop = { [weak self] sender in
            self?.handlePanelDrop(sender) ?? false
        }
        hosting.onDragEnded = { [weak self] in self?.finishDragPin() }
        hosting.registerForDraggedTypes(NotchHostingView<NotchPanelView>.dragTypes)
        if let contentView {
            contentView.addSubview(hosting)
            NSLayoutConstraint.activate([
                hosting.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                hosting.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                hosting.topAnchor.constraint(equalTo: contentView.topAnchor),
                hosting.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            ])
        }
        self.hosting = hosting

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in
            self?.reposition()
        }
        // A full-screen app gets its own Space, and switching
        // Spaces/apps can leave an auxiliary panel ordered
        // behind the incoming window even with
        // .fullScreenAuxiliary set. Re-assert position and
        // ordering after the switch (never key status: the
        // full-screen app keeps focus until the user actually
        // clicks/types in the panel, exactly as on the desktop).
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        spaceObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            self?.reassertOverFullScreen()
        }
        appObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main) { [weak self] _ in
            self?.reassertOverFullScreen()
        }
        // The collapsed trigger window is exactly the notch, so a
        // cursor stopping just below the notch (or sliding along
        // the menu bar into the trigger zone) generates no entered
        // event. A global mouse-moved monitor covers that approach;
        // it is event-driven (no idle polling), early-outs unless
        // the cursor is near the top band or the peek is open, and
        // only ever calls the position check. Moves over our own
        // window don't reach a global monitor — tracking entered/
        // exited plus the watchdog cover those.
        mouseMovedMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: .mouseMoved) { [weak self] _ in
            guard let self, self.state != .expanded else { return }
            if self.state == .collapsed,
               NSEvent.mouseLocation.y < self.triggerZone.minY - 4 {
                return
            }
            self.evaluateHover()
        }
        // The global monitor never sees moves over our own
        // window, and the trigger extends below the notch
        // where the collapsed window does not reach — with
        // the app active (Settings key field, picker) those
        // moves are delivered locally instead. Same guard,
        // same position check; the event is always passed on.
        localMouseMovedMonitor = NSEvent.addLocalMonitorForEvents(
            matching: .mouseMoved) { [weak self] event in
            guard let self, self.state != .expanded else { return event }
            if self.state == .collapsed,
               NSEvent.mouseLocation.y < self.triggerZone.minY - 4 {
                return event
            }
            self.evaluateHover()
            return event
        }
        reposition()
    }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
        }
        if let appObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appObserver)
        }
        if let mouseMovedMonitor { NSEvent.removeMonitor(mouseMovedMonitor) }
        if let localMouseMovedMonitor {
            NSEvent.removeMonitor(localMouseMovedMonitor)
        }
        removeOutsideClickMonitor()
    }

    // MARK: - Screen + geometry

    /// The screen the panel lives on: the notched built-in display if
    /// there is one, else the built-in, else main/first. Never
    /// NSScreen.main alone (arbitrary for an accessory app).
    /// Sendable check for nonisolated callers (AppState): NSScreen
    /// itself must not cross out of the main actor.
    var hasTargetScreen: Bool { targetScreen() != nil }

    /// Visible frame of the target screen, for AppState's
    /// small-display size clamp (NSScreen stays main-side).
    var targetVisibleFrame: NSRect? { targetScreen()?.visibleFrame }

    func targetScreen() -> NSScreen? {
        let screens = NSScreen.screens
        if let notched = screens.first(where: { $0.safeAreaInsets.top > 0 }) {
            return notched
        }
        if let builtin = screens.first(where: { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return false }
            return CGDisplayIsBuiltin(CGDirectDisplayID(id.uint32Value)) != 0
        }) { return builtin }
        return NSScreen.main ?? screens.first
    }

    /// Frame for a given size, centred on the notch and hanging directly
    /// below it. Collapsed is the exception: the invisible trigger sits
    /// exactly over the notch itself. On a screen without a notch,
    /// centred below the menu bar (trigger: thin strip at the very top).
    func frame(for size: CGSize, on screen: NSScreen) -> NSRect {
        let geo = NotchGeometry.forScreen(screen)
        if state == .collapsed {
            if geo.hasNotch { return geo.notchRect }
            let width = min(size.width, max(1, screen.frame.width - 8))
            return NSRect(x: screen.frame.midX - width / 2,
                          y: screen.frame.maxY - size.height,
                          width: width, height: size.height)
        }
        return hangingFrame(size: size, on: screen)
    }

    /// Frame for a panel hanging below the notch (or below the
    /// menu bar without one), independent of current state — the
    /// hover zone needs the peek's frame while still collapsed.
    private func hangingFrame(size: CGSize, on screen: NSScreen) -> NSRect {
        let geo = NotchGeometry.forScreen(screen)
        // Never larger than the screen it hangs on, whatever
        // size was asked for (small-display clamp; normal
        // displays are untouched).
        let clamped = CGSize(
            width: min(size.width, max(1, screen.frame.width - 8)),
            height: min(size.height,
                        max(1, screen.visibleFrame.height - 8)))
        let centreX = geo.hasNotch ? geo.notchRect.midX : screen.frame.midX
        let topY = geo.hasNotch ? geo.notchRect.minY : screen.visibleFrame.maxY
        var origin = NSPoint(x: centreX - clamped.width / 2,
                             y: topY - clamped.height)
        origin.x = min(max(origin.x, screen.frame.minX + 4),
                       max(screen.frame.minX + 4,
                           screen.frame.maxX - clamped.width - 4))
        origin.y = max(origin.y, screen.visibleFrame.minY + 4)
        return NSRect(origin: origin, size: clamped)
    }

    /// Recompute the cached hover geometry for the current screen.
    /// Trigger: the notch, widened slightly and extended 12pt
    /// below it, so a cursor stopping just under the notch opens
    /// the peek too. Zone: peek frame plus the notch band above
    /// it (the peek hangs below the notch; a cursor parked in the
    /// notch, including pinned to the very top edge where
    /// mouseLocation.y can equal the screen's maxY and NSRect
    /// containment excludes the max edge, must keep the peek
    /// open) — top extended past the screen edge, sides/bottom
    /// only 2pt so leaving closes instantly. Trigger ⊂ zone is
    /// the anti-flicker hysteresis; no grace timer needed.
    private func refreshZones() {
        guard let screen = targetScreen() else {
            triggerZone = .zero
            hoverZoneRect = .zero
            return
        }
        let geo = NotchGeometry.forScreen(screen)
        let top = screen.frame.maxY + 8
        let peek = hangingFrame(size: hoverSize(on: screen), on: screen)
        let band: NSRect
        if geo.hasNotch {
            let notch = geo.notchRect
            triggerZone = NSRect(x: notch.minX - 6,
                                 y: notch.minY - 12,
                                 width: notch.width + 12,
                                 height: top - (notch.minY - 12))
            band = notch
        } else {
            let width = DesignTokens.pillFallbackWidth
            triggerZone = NSRect(x: screen.frame.midX - width / 2 - 6,
                                 y: screen.visibleFrame.maxY - 12,
                                 width: width + 12,
                                 height: top - (screen.visibleFrame.maxY - 12))
            band = NSRect(x: peek.minX, y: peek.maxY,
                          width: peek.width, height: geo.menuBarHeight)
        }
        let union = peek.union(band)
        hoverZoneRect = NSRect(x: union.minX - 2,
                               y: union.minY - 2,
                               width: union.width + 4,
                               height: top - (union.minY - 2))
    }

    /// Collapsed: invisible trigger exactly over the notch (nothing
    /// rendered). Fallback: thin strip at the top centre.
    private func pillSize(on screen: NSScreen) -> CGSize {
        let geo = NotchGeometry.forScreen(screen)
        if geo.hasNotch { return geo.notchRect.size }
        return CGSize(width: DesignTokens.pillFallbackWidth,
                      height: DesignTokens.pillHeight)
    }

    /// Hover peek: modestly wider than the notch (time left, Spotify
    /// right), capped so it never sprawls across the menu bar.
    private func hoverSize(on screen: NSScreen) -> CGSize {
        let geo = NotchGeometry.forScreen(screen)
        let width = geo.hasNotch
            ? min(max(geo.notchRect.width + 300, 460), DesignTokens.hoverMaxWidth)
            : DesignTokens.hoverMaxWidth
        return CGSize(
            width: min(width, max(280, screen.frame.width - 8)),
            height: min(DesignTokens.hoverHeight,
                        max(120, screen.visibleFrame.height - 8)))
    }

    private func size(for state: PanelState, on screen: NSScreen) -> CGSize {
        switch state {
        case .collapsed: return pillSize(on: screen)
        case .hover: return hoverSize(on: screen)
        case .expanded:
            return DesignTokens.panelSize(width: appState.settings.panelWidth,
                                          visibleFrame: screen.visibleFrame)
        }
    }

    /// Window layering for "always above". Collection
    /// behaviour (.canJoinAllSpaces + .fullScreenAuxiliary)
    /// puts the panel on every Space, including a full-screen
    /// app's — but that alone was not enough in practice:
    /// browser HTML5 full screen (Chrome) puts its content
    /// window above the status-bar level, so a .statusBar
    /// panel ordered in correctly yet stayed covered —
    /// hovering the notch over full-screen CodeTantra showed
    /// nothing. With the toggle on, the panel therefore sits
    /// at the true screen-saver level (CG 1000 — note
    /// NSWindow.Level.screenSaver is only 101, the same as
    /// .popUpMenu, which Chrome full screen still covered);
    /// the file pickers are raised one above it, and SwiftUI
    /// alerts are sheets attached to this window, so nothing
    /// of ours is buried. System alerts from other apps can
    /// sit below the panel while it is expanded — the panel
    /// is small and collapses on outside click, so it never
    /// blocks one for long. Off: .statusBar on its own Space,
    /// full-screen apps cover it like a normal window.
    /// Normal window layering only — the panel is an ordinary
    /// visible window in screenshots and screen sharing.
    func applyLayering() {
        let overFullScreen = appState.settings.showOverFullScreen
        let behaviour: NSWindow.CollectionBehavior = overFullScreen
            ? [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            : [.stationary, .ignoresCycle]
        if collectionBehavior != behaviour {
            collectionBehavior = behaviour
        }
        // Shipping notch panels keep isFloatingPanel = true
        // (auxiliary-panel treatment) and set level AFTER it,
        // because setting it resets level to .floating. We
        // previously pinned it false, which may have cost the
        // panel its full-screen auxiliary placement entirely.
        if !isFloatingPanel { isFloatingPanel = true }
        let targetLevel: NSWindow.Level = overFullScreen
            ? NSWindow.Level(rawValue: Int(
                CGWindowLevelForKey(.screenSaverWindow)))
            : .statusBar
        if level != targetLevel { level = targetLevel }
        if overFullScreen, isVisible {
            orderFrontRegardless()
        }
    }

    /// After a Space switch or another app activating (which
    /// includes an app entering full screen), put the panel
    /// back on top of its level without stealing key focus.
    /// The delayed second pass survives the Space-switch
    /// animation, which can re-order windows after the
    /// notification fires.
    private func reassertOverFullScreen() {
        guard appState.settings.showOverFullScreen else { return }
        reposition()
        orderFrontRegardless()
        reassertWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.appState.settings.showOverFullScreen else { return }
            self.reposition()
            self.orderFrontRegardless()
        }
        reassertWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4,
                                      execute: work)
    }

    func reposition() {
        // applySettings() funnels through here, so the
        // full-screen toggle applies live.
        applyLayering()
        guard let screen = targetScreen() else {
            // No display left: an expanded/hover panel has
            // nowhere to be. Collapse synchronously (state,
            // services, pins) instead of leaving AppState
            // believing a panel is open on a gone screen.
            orderOut(nil)
            if state != .collapsed {
                appState.collapseForScreenRemoval()
            }
            return
        }
        // A display change can drop key status mid-typing.
        // Restore it only when the user was actually typing
        // (text field first responder) or a modal sheet is
        // up — never steal focus from another app just
        // because a monitor was plugged in while the panel
        // happened to be open.
        let restoreKey = isExpanded && !isKeyWindow
            && (firstResponder is NSText || attachedSheet != nil)
        let size = size(for: state, on: screen)
        if isExpanded, appState.expandedPanelSize != size {
            appState.expandedPanelSize = size
        }
        let target = frame(for: size, on: screen)
        // applySettings() calls this on any settings change;
        // resetting an unchanged frame forces a full relayout.
        if target != frame { setFrame(target, display: true) }
        // An open peek/panel must survive entering full screen:
        // if the Space switch ordered it out, bring it back.
        // The collapsed trigger likewise: after a display
        // removal/return it was ordered out, and an ordered-out
        // trigger receives no hover or clicks at all.
        if state != .collapsed || !isVisible { orderFrontRegardless() }
        if restoreKey { makeKeyAndOrderFront(nil) }
        refreshZones()
        // Screen/settings changed under a stationary cursor: no
        // entered/exited event will fire, so re-derive hover from
        // the cursor's actual position (also closes the peek if
        // hover was just switched off in Settings).
        evaluateHover()
    }

    // MARK: - Expand / collapse

    func showCollapsed() {
        state = .collapsed
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        allowsKey = false
        hosting?.wantsKeyboard = false
        stopHoverWatchdog()
        removeOutsideClickMonitor()
        reposition() // also evaluates hover for a parked cursor
        orderFrontRegardless()
    }

    /// Hover peek. Does not become key and does not install the
    /// outside-click monitor: moving the mouse away collapses it.
    /// Transport buttons and the seek bar work via first-mouse.
    func showHover() {
        guard state == .collapsed, let screen = targetScreen() else { return }
        state = .hover
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = false
        // Window jumps straight to final size; SwiftUI animates the
        // content reveal as a GPU transform. Animating the window
        // frame relayouts SwiftUI + recomputes the glass blur on
        // every frame — the hover lag.
        let size = hoverSize(on: screen)
        if appState.hoverPanelSize != size { appState.hoverPanelSize = size }
        setFrame(frame(for: size, on: screen), display: false)
        applyLayering()
        orderFrontRegardless()
        refreshZones()
        startHoverWatchdog()
    }

    /// Full panel. Only the down-arrow, hotkey or menu gets here —
    /// hover alone never does. `makeKey` is false only for a
    /// drag-opened Shelf: it opens without taking key status
    /// from the app being dragged from (a later click in a
    /// text field still takes key via needsPanelToBecomeKey).
    func expand(makeKey: Bool = true) {
        guard let screen = targetScreen() else { return }
        state = .expanded
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = false
        allowsKey = true
        hosting?.wantsKeyboard = true
        let size = DesignTokens.panelSize(width: appState.settings.panelWidth,
                                          visibleFrame: screen.visibleFrame)
        if appState.expandedPanelSize != size { appState.expandedPanelSize = size }
        // Expanded is outside hover's jurisdiction entirely.
        intentWork?.cancel()
        intentWork = nil
        stopHoverWatchdog()
        setFrame(frame(for: size, on: screen), display: false)
        applyLayering()
        orderFrontRegardless()
        if makeKey { makeKeyAndOrderFront(nil) }
        installOutsideClickMonitor()
        refreshZones()
    }

    /// Start of the exit animation: drop key status and the
    /// outside-click monitor immediately (paste-a-clip reactivates
    /// the previous app right away), while the window frame only
    /// snaps back to the notch once the transform finishes.
    func beginCollapse() {
        allowsKey = false
        hosting?.wantsKeyboard = false
        // The exit transform must not eat clicks meant for
        // the app underneath (or re-trigger hover) while it
        // plays; collapse() restores events for the trigger.
        ignoresMouseEvents = true
        removeOutsideClickMonitor()
        if isKeyWindow { resignKey() }
    }

    func collapse() {
        state = .collapsed
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        allowsKey = false
        hosting?.wantsKeyboard = false
        dragPollWork?.cancel()
        dragPollWork = nil
        outsidePressPending = false
        dragButtonMask = 1
        dragOpenedPanel = false
        appState.unpinDrag()
        removeOutsideClickMonitor()
        if isKeyWindow { resignKey() }
        stopHoverWatchdog()
        // Exit transform already played in SwiftUI; snap the window
        // back to the invisible notch trigger.
        if let screen = targetScreen() {
            setFrame(frame(for: pillSize(on: screen), on: screen), display: false)
        } else {
            orderOut(nil)
        }
        refreshZones()
        // The frame just jumped under a possibly stationary
        // cursor, which synthesises no entered event: if the
        // cursor is at the notch (fast return during the exit
        // animation), the peek reopens deterministically
        // instead of staying shut until the cursor leaves and
        // re-enters — unless the close was explicit (Esc /
        // toggle), which suppresses reopening until the
        // cursor leaves the trigger.
        evaluateHover()
    }

    // MARK: - Hover

    /// Tracking entered/exited is only a hint to re-check: the
    /// cursor's actual position is the truth. AppKit synthesises
    /// entered/exited pairs on layout passes and frame jumps, and
    /// just as often synthesises nothing when the frame jumps
    /// under a stationary cursor — trusting the events is what
    /// made the peek sometimes not open and sometimes not close.
    private func hoverChanged(_ inside: Bool) {
        evaluateHover()
    }

    /// The single hover decision point. Called from tracking
    /// entered/exited, the global mouse-moved monitor, the
    /// watchdog tick while the peek is open, and every state/
    /// screen/settings transition. Idempotent: calling it extra
    /// times changes nothing.
    ///
    /// - collapsed + cursor in trigger zone: open after a 0.04s
    ///   intent (a fast swipe through the notch doesn't flash the
    ///   peek), re-verified against the position at fire time.
    /// - hover + cursor outside hover zone: close immediately
    ///   (the 0.16s exit transform is the smoothness; no grace
    ///   timer — the zone already includes the notch band and
    ///   extends past the top screen edge, so parking at the top
    ///   can never flicker).
    /// - expanded: hover has no jurisdiction.
    func evaluateHover() {
        if triggerZone == .zero { refreshZones() }
        let mouse = NSEvent.mouseLocation
        switch state {
        case .expanded:
            return
        case .collapsed:
            // Explicit close (Esc/hotkey) with the cursor
            // parked in the trigger: stay shut until the
            // cursor leaves, then hover works again.
            if appState.hoverSuppressedUntilCursorLeavesTrigger {
                if !triggerZone.contains(mouse) {
                    appState.hoverSuppressedUntilCursorLeavesTrigger = false
                }
                intentWork?.cancel()
                intentWork = nil
                return
            }
            guard appState.settings.hoverExpand,
                  triggerZone.contains(mouse) else {
                intentWork?.cancel()
                intentWork = nil
                return
            }
            guard intentWork == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.intentWork = nil
                guard self.state == .collapsed,
                      self.appState.settings.hoverExpand,
                      !self.appState.hoverSuppressedUntilCursorLeavesTrigger,
                      self.triggerZone.contains(NSEvent.mouseLocation)
                else { return }
                // HTML5 full screen may fire no Space/activate
                // notification, so re-assert layering + ordering
                // at the moment of opening, not only on switches.
                self.applyLayering()
                self.appState.showHover()
            }
            intentWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04,
                                          execute: work)
        case .hover:
            if appState.isCollapsing {
                // Cursor came back during the exit animation:
                // spring the peek back instead of finishing the
                // collapse under it. (Collapse completion also
                // re-evaluates, so even a missed return reopens.)
                if hoverZoneRect.contains(mouse) {
                    appState.cancelCollapse()
                }
                return
            }
            // A mouse button is down in the peek (seek drag,
            // transport press): never collapse mid-gesture,
            // even if the drag leaves the zone. The watchdog
            // re-evaluates on release and closes then if the
            // cursor is still outside.
            if NSEvent.pressedMouseButtons != 0 { return }
            if !appState.settings.hoverExpand
                || !hoverZoneRect.contains(mouse) {
                // collapsePanel() itself refuses while drag-pinned;
                // the watchdog keeps re-evaluating, so the peek
                // closes the moment the pin releases instead of
                // sticking open.
                appState.collapsePanel()
            }
        }
    }

    /// While the peek is open, re-derive hover from the cursor
    /// position every 80ms. This is the guarantee behind "closes
    /// when dragged away": even if the exited event is missed
    /// entirely (frame jump, Space switch, cursor teleport), the
    /// peek closes within one tick of the cursor leaving the
    /// zone. Runs only in .hover — zero polling while collapsed
    /// or expanded.
    private func startHoverWatchdog() {
        stopHoverWatchdog()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.state == .hover else { return }
            self.evaluateHover()
            if self.state == .hover {
                self.startHoverWatchdog()
            }
        }
        watchdogWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08,
                                      execute: work)
    }

    private func stopHoverWatchdog() {
        watchdogWork?.cancel()
        watchdogWork = nil
    }

    // MARK: - Click outside / Esc

    /// The outside-click setting was switched off: a press
    /// already deferred must not collapse on release. The
    /// drag pin itself stays until release, so a drag into
    /// the Shelf still cannot collapse mid-drag.
    func clearOutsidePressPending() {
        outsidePressPending = false
    }

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        guard appState.settings.collapseOnOutsideClick else {
            clearOutsidePressPending()
            return
        }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, self.isExpanded,
                  !self.frame.contains(NSEvent.mouseLocation) else { return }
            // Every button defers to release, not just left:
            // a right/other press may be a drag or a context
            // menu, and collapsing at mouse-down yanked the
            // panel away before either could happen. The pin
            // polling waits on the actual button pressed.
            self.dragButtonMask = event.type == .leftMouseDown
                ? 1
                : (1 << max(1, event.buttonNumber))
            self.outsidePressPending = true
            self.appState.pinForDrag()
        }
    }

    // MARK: - Drag pinning (Shelf)

    /// A file/image drag entered the panel. From collapsed or
    /// hover this opens the Shelf; the release that ends the
    /// drag then counts as an outside press if it lands outside
    /// (dropped elsewhere → collapse; dropped on the Shelf →
    /// stay open). Already expanded (any tab): just pin, so the
    /// panel never collapses mid-drag — SwiftUI shows the
    /// drop-to-Shelf highlight and handles the drop in place,
    /// and dragging out of the Shelf and back in is safe too.
    private func dragEnteredPanel() {
        dragButtonMask = 1
        if state != .expanded {
            outsidePressPending = true
            dragOpenedPanel = true
            // Non-key: the drag source app keeps focus.
            appState.openForDrag(tab: .shelf)
        }
        appState.pinForDrag()
    }

    /// Drop while expanded (any tab): return false so SwiftUI's
    /// onDrop handles it — ShelfView's on the Shelf tab exactly
    /// as before, ExpandedView's on every other tab (highlight,
    /// save to Shelf, stay on the tab, toast). This AppKit path
    /// is only the collapsed/hover fallback: dragEnteredPanel
    /// already opens the Shelf for those, so it runs only if a
    /// drop somehow lands before the expansion does.
    private func handlePanelDrop(_ sender: NSDraggingInfo) -> Bool {
        if state == .expanded { return false }
        let pasteboard = sender.draggingPasteboard
        var handled = false
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self],
                                           options: nil) as? [URL])?
            .filter(\.isFileURL) ?? []
        if !urls.isEmpty {
            appState.shelf.add(fileURLs: urls)
            handled = true
        } else if let png = Self.pngData(from: pasteboard) {
            appState.shelf.add(imageData: png, suggestedName: "Image.png")
            handled = true
        }
        if handled {
            dragOpenedPanel = true
            appState.openForDrag(tab: .shelf)
        }
        return handled
    }

    private static func pngData(from pasteboard: NSPasteboard) -> Data? {
        if let png = pasteboard.data(forType: .png) { return png }
        guard let tiff = pasteboard.data(forType: .tiff),
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    /// While pinned, poll the mouse buttons: a drag session
    /// consumes the mouse-up, so monitors alone can't be
    /// trusted to see the release (drop on the panel, drop in
    /// another app, Esc-cancelled drag). Polling runs only
    /// while pinned and stops the moment the button is up.
    func beginDragPinPolling() {
        dragPollWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.appState.dragPinned else { return }
            if NSEvent.pressedMouseButtons & self.dragButtonMask == 0 {
                self.finishDragPin()
            } else {
                self.beginDragPinPolling()
            }
        }
        dragPollWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05,
                                      execute: work)
    }

    /// Mouse released (or drag ended on the panel): unpin, and
    /// apply the deferred outside-click collapse only if the
    /// press started outside and the release also landed
    /// outside. A drop on the panel, or a drag out of the
    /// Shelf into another app, leaves the panel open.
    private func finishDragPin() {
        // draggingEnded can fire while the button is still down
        // (drag left the panel and continues elsewhere): that
        // must not unpin or collapse mid-drag. Keep polling
        // until the release actually happens.
        if NSEvent.pressedMouseButtons & dragButtonMask != 0 {
            beginDragPinPolling()
            return
        }
        dragPollWork?.cancel()
        dragPollWork = nil
        let wasOutsidePress = outsidePressPending
        outsidePressPending = false
        dragButtonMask = 1
        let openedByDrag = dragOpenedPanel
        dragOpenedPanel = false
        appState.unpinDrag()
        if wasOutsidePress, isExpanded,
           !frame.contains(NSEvent.mouseLocation) {
            appState.collapsePanel()
        } else if openedByDrag, isExpanded {
            // Dropped on the panel: it stays open, but a
            // drag-opened Shelf holds no key status and no
            // app activation — hand focus back if we took
            // it, so typing continues in the source app.
            if isKeyWindow { resignKey() }
            if NSApp.isActive,
               let previous = appState.previousApp,
               !previous.isTerminated {
                previous.activate()
            }
        }
    }

    private func removeOutsideClickMonitor() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
    }

    override func cancelOperation(_ sender: Any?) {
        appState.collapsePanel(suppressHoverReopen: true)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            appState.collapsePanel(suppressHoverReopen: true)
        } else {
            super.keyDown(with: event)
        }
    }

    /// Editing shortcuts, panel-locally. The panel is key
    /// without the app being active, so the Edit menu's
    /// key equivalents never fire and ⌘X/C/V/A/Z in the
    /// Starvii composer / Clipboard input / Settings key
    /// field went nowhere (or to the frontmost app).
    /// Activating the app on every expand would fix the
    /// menu but steal focus on every hover-open and break
    /// paste-a-clip's previous-app flow, so instead the
    /// panel routes the five editing commands straight to
    /// the field editor when one is first responder.
    /// Anything else falls through untouched — including
    /// ⌘V with an image-only clipboard, which Starvii's
    /// own key handler turns into an attachment.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isExpanded,
              let editor = firstResponder as? NSText else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command),
              !flags.contains(.option),
              !flags.contains(.control),
              let key = event.charactersIgnoringModifiers?.lowercased(),
              key.count == 1 else {
            return super.performKeyEquivalent(with: event)
        }
        let selector: Selector?
        switch (key, flags.contains(.shift)) {
        case ("x", false): selector = #selector(NSText.cut(_:))
        case ("c", false): selector = #selector(NSText.copy(_:))
        case ("v", false):
            // Image-only paste is Starvii's attach path, not
            // a text paste: let it reach the view.
            selector = NSPasteboard.general.string(forType: .string) == nil
                ? nil
                : #selector(NSText.paste(_:))
        case ("a", false): selector = #selector(NSText.selectAll(_:))
        case ("z", false): selector = Selector(("undo:"))
        case ("z", true): selector = Selector(("redo:"))
        default: selector = nil
        }
        guard let selector else {
            return super.performKeyEquivalent(with: event)
        }
        // tryToPerform walks the responder chain from the
        // field editor, which is how undo:/redo: (owned by
        // the undo manager, not NSText) resolve.
        return editor.tryToPerform(selector, with: nil)
    }
}
