import AppKit
import SwiftUI

/// Geometry of the camera notch on one screen, derived — never hardcoded.
struct NotchGeometry: Equatable {
    var notchRect: NSRect
    var menuBarHeight: CGFloat
    var hasNotch: Bool

    static func forScreen(_ screen: NSScreen) -> NotchGeometry {
        let safeTop = screen.safeAreaInsets.top
        let menuBand = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        if safeTop > 0,
           let left = screen.auxiliaryTopLeftArea,
           let right = screen.auxiliaryTopRightArea {
            let rect = NSRect(x: left.maxX,
                              y: screen.frame.maxY - safeTop,
                              width: max(0, right.minX - left.maxX),
                              height: safeTop)
            return NotchGeometry(notchRect: rect, menuBarHeight: menuBand, hasNotch: true)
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
    /// the Shelf if it wasn't already expanded.
    var onDragEntered: (() -> Void)?
    /// Drop landed while not on the expanded Shelf tab: the
    /// panel adds the files itself and returns true. Returning
    /// false lets SwiftUI's onDrop (expanded Shelf) handle it.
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
    private var hoverWork: DispatchWorkItem?
    /// A left press began outside the expanded panel. It might
    /// be a plain outside click (collapse on release) or the
    /// start of a file drag into the Shelf (must stay open) —
    /// indistinguishable at mouse-down, so the collapse decision
    /// is deferred until the button is released. Collapsing on
    /// mouse-down was why clicking to drag a screenshot/file
    /// closed the notch before the drag even started.
    private var outsidePressPending = false
    private var dragPollWork: DispatchWorkItem?
    /// Reveal bookkeeping: hover exits synthesised during the
    /// reveal transform are deferred until it settles.
    private var animatingUntil = Date.distantPast
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?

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
        isReleasedWhenClosed = false
        isMovable = false
        isMovableByWindowBackground = false
        ignoresMouseEvents = false
        // Entered/exited tracking only; mouseMoved events would
        // flood the main thread for no benefit.
        acceptsMouseMovedEvents = false
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        level = .statusBar // above menu bar (24); set last, never isFloatingPanel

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
        reposition()
    }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        removeOutsideClickMonitor()
    }

    // MARK: - Screen + geometry

    /// The screen the panel lives on: the notched built-in display if
    /// there is one, else the built-in, else main/first. Never
    /// NSScreen.main alone (arbitrary for an accessory app).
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
            return NSRect(x: screen.frame.midX - size.width / 2,
                          y: screen.frame.maxY - size.height,
                          width: size.width, height: size.height)
        }
        let centreX = geo.hasNotch ? geo.notchRect.midX : screen.frame.midX
        let topY = geo.hasNotch ? geo.notchRect.minY : screen.visibleFrame.maxY
        var origin = NSPoint(x: centreX - size.width / 2, y: topY - size.height)
        origin.x = min(max(origin.x, screen.frame.minX + 4),
                       max(screen.frame.minX + 4, screen.frame.maxX - size.width - 4))
        origin.y = max(origin.y, screen.visibleFrame.minY + 4)
        return NSRect(origin: origin, size: size)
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
        return CGSize(width: width, height: DesignTokens.hoverHeight)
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

    func reposition() {
        guard let screen = targetScreen() else { orderOut(nil); return }
        let size = size(for: state, on: screen)
        if isExpanded, appState.expandedPanelSize != size {
            appState.expandedPanelSize = size
        }
        let target = frame(for: size, on: screen)
        // applySettings() calls this on any settings change;
        // resetting an unchanged frame forces a full relayout.
        if target != frame { setFrame(target, display: true) }
    }

    // MARK: - Expand / collapse

    func showCollapsed() {
        state = .collapsed
        allowsKey = false
        hosting?.wantsKeyboard = false
        removeOutsideClickMonitor()
        reposition()
        orderFrontRegardless()
    }

    /// Hover peek. Does not become key and does not install the
    /// outside-click monitor: moving the mouse away collapses it.
    /// Transport buttons and the seek bar work via first-mouse.
    func showHover() {
        guard state == .collapsed, let screen = targetScreen() else { return }
        state = .hover
        // Window jumps straight to final size; SwiftUI animates the
        // content reveal as a GPU transform. Animating the window
        // frame relayouts SwiftUI + recomputes the glass blur on
        // every frame — the hover lag.
        let size = hoverSize(on: screen)
        if appState.hoverPanelSize != size { appState.hoverPanelSize = size }
        animatingUntil = Date().addingTimeInterval(0.3)
        setFrame(frame(for: size, on: screen), display: false)
        orderFrontRegardless()
    }

    /// Full panel. Only the down-arrow, hotkey or menu gets here —
    /// hover alone never does.
    func expand() {
        guard let screen = targetScreen() else { return }
        state = .expanded
        allowsKey = true
        hosting?.wantsKeyboard = true
        let size = DesignTokens.panelSize(width: appState.settings.panelWidth,
                                          visibleFrame: screen.visibleFrame)
        if appState.expandedPanelSize != size { appState.expandedPanelSize = size }
        animatingUntil = Date().addingTimeInterval(0.3)
        setFrame(frame(for: size, on: screen), display: false)
        makeKeyAndOrderFront(nil)
        installOutsideClickMonitor()
    }

    /// Start of the exit animation: drop key status and the
    /// outside-click monitor immediately (paste-a-clip reactivates
    /// the previous app right away), while the window frame only
    /// snaps back to the notch once the transform finishes.
    func beginCollapse() {
        allowsKey = false
        hosting?.wantsKeyboard = false
        removeOutsideClickMonitor()
        if isKeyWindow { resignKey() }
    }

    func collapse() {
        state = .collapsed
        allowsKey = false
        hosting?.wantsKeyboard = false
        dragPollWork?.cancel()
        dragPollWork = nil
        outsidePressPending = false
        appState.unpinDrag()
        removeOutsideClickMonitor()
        if isKeyWindow { resignKey() }
        // Exit transform already played in SwiftUI; snap the window
        // back to the invisible notch trigger.
        if let screen = targetScreen() {
            setFrame(frame(for: pillSize(on: screen), on: screen), display: false)
        }
    }

    // MARK: - Hover

    private func hoverChanged(_ inside: Bool) {
        hoverWork?.cancel()
        if inside {
            // Re-entering mid-exit cancels the collapse.
            if appState.isCollapsing {
                appState.cancelCollapse()
                return
            }
            // Hover opens only the peek (time + Spotify + arrow).
            guard state == .collapsed, appState.settings.hoverExpand else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.state == .collapsed,
                      self.frame.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation)
                else { return }
                self.appState.showHover()
            }
            hoverWork = work
            // Near-instant: 0.12s read as lag. Exit grace (0.28s)
            // below still prevents flicker when crossing the notch.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: work)
        } else {
            // Leaving collapses the peek. The full panel stays until
            // outside-click / Esc / chevron, so typing isn't lost.
            guard state == .hover else { return }
            scheduleHoverExitCheck(after: 0.28)
        }
    }

    /// The region that counts as "still hovering" while the peek is
    /// open: the peek frame plus the notch band above it (the peek
    /// hangs below the notch, so a cursor parked in/at the notch —
    /// including pinned to the very top edge of the screen, where
    /// mouseLocation.y can equal the screen's maxY and NSRect
    /// containment excludes the max edge — is outside the window
    /// but must keep the peek open). Expanded a few points on
    /// every side, past the top of the screen, so edges and
    /// corners never fall outside.
    private func hoverZone() -> NSRect {
        var zone = frame
        if let screen = targetScreen() {
            let geo = NotchGeometry.forScreen(screen)
            if geo.hasNotch {
                zone = zone.union(geo.notchRect)
            } else {
                // No notch: include the menu-bar strip above the peek.
                zone = zone.union(NSRect(x: frame.minX,
                                         y: frame.maxY,
                                         width: frame.width,
                                         height: geo.menuBarHeight))
            }
        }
        return zone.insetBy(dx: -8, dy: -8)
    }

    /// Collapse the peek only once the mouse is truly outside the
    /// hover zone. If it is still inside when the grace expires
    /// (e.g. parked in the notch band, which generates no further
    /// tracking events), keep re-checking instead of either
    /// collapsing under the cursor or never collapsing when it
    /// later leaves from the notch band.
    private func scheduleHoverExitCheck(after delay: TimeInterval) {
        hoverWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.state == .hover,
                  !self.appState.isCollapsing else { return }
            // Ignore exits synthesised by the frame jump while the
            // reveal is still running; re-check once it settles.
            let revealRemaining = self.animatingUntil.timeIntervalSinceNow
            if revealRemaining > 0 {
                self.scheduleHoverExitCheck(after: revealRemaining + 0.05)
                return
            }
            if self.hoverZone().contains(NSEvent.mouseLocation) {
                self.scheduleHoverExitCheck(after: 0.25)
            } else {
                self.appState.collapsePanel()
            }
        }
        hoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - Click outside / Esc

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        guard appState.settings.collapseOnOutsideClick else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, self.isExpanded,
                  !self.frame.contains(NSEvent.mouseLocation) else { return }
            if event.type == .leftMouseDown {
                // Might be a drag into the Shelf, not a click:
                // pin open and decide on release (finishDragPin).
                self.outsidePressPending = true
                self.appState.pinForDrag()
            } else {
                self.appState.collapsePanel()
            }
        }
    }

    // MARK: - Drag pinning (Shelf)

    /// A file/image drag entered the panel. From collapsed or
    /// hover this opens the Shelf; the release that ends the
    /// drag then counts as an outside press if it lands outside
    /// (dropped elsewhere → collapse; dropped on the Shelf →
    /// stay open). Already expanded: just pin, so dragging out
    /// of the Shelf and back in never collapses mid-drag.
    private func dragEnteredPanel() {
        if state != .expanded {
            outsidePressPending = true
            appState.open(tab: .shelf)
        }
        appState.pinForDrag()
    }

    /// Drop outside the expanded Shelf tab (collapsed notch,
    /// hover peek, another tab): add the files and show the
    /// Shelf. On the expanded Shelf, return false so SwiftUI's
    /// onDrop handles it exactly as before.
    private func handlePanelDrop(_ sender: NSDraggingInfo) -> Bool {
        if state == .expanded, appState.tab == .shelf { return false }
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
        if handled { appState.open(tab: .shelf) }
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
            if NSEvent.pressedMouseButtons & 1 == 0 {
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
        if NSEvent.pressedMouseButtons & 1 != 0 {
            beginDragPinPolling()
            return
        }
        dragPollWork?.cancel()
        dragPollWork = nil
        let wasOutsidePress = outsidePressPending
        outsidePressPending = false
        appState.unpinDrag()
        if wasOutsidePress, isExpanded,
           !frame.contains(NSEvent.mouseLocation) {
            appState.collapsePanel()
        }
    }

    private func removeOutsideClickMonitor() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
    }

    override func sendEvent(_ event: NSEvent) {
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) {
        appState.collapsePanel()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            appState.collapsePanel()
        } else {
            super.keyDown(with: event)
        }
    }
}
