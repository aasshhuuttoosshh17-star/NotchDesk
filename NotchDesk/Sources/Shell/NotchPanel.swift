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
    private var tracking: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { wantsKeyboard }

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
    /// Frame-animation bookkeeping: height reports that arrive while
    /// an animation is running are coalesced and applied once after
    /// it settles, instead of restarting the animation repeatedly
    /// (which read as lag/glitching during expansion).
    private var animatingUntil = Date.distantPast
    private var pendingHeightWork: DispatchWorkItem?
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

        // Content-fit: SwiftUI reports the expanded content height;
        // resize the window to match (top edge stays under the notch).
        // Reports during a running frame animation are coalesced and
        // applied once it settles — never restart mid-animation.
        appState.onExpandedHeightChange = { [weak self] height in
            guard let self, self.state == .expanded else { return }
            let delay = self.animatingUntil.timeIntervalSinceNow
            if delay > 0 {
                self.pendingHeightWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    self?.applyExpandedHeight(height)
                }
                self.pendingHeightWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.02,
                                              execute: work)
            } else {
                self.applyExpandedHeight(height)
            }
        }
        // Tab switch: animate straight to that tab's remembered (or
        // seeded) height in the same motion, instead of swapping
        // content at the old height and correcting afterwards.
        appState.onTabChange = { [weak self] in
            guard let self, self.state == .expanded,
                  let screen = self.targetScreen() else { return }
            let size = self.size(for: .expanded, on: screen)
            self.appState.expandedPanelSize = size
            self.animateFrame(to: self.frame(for: size, on: screen))
        }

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
                                          height: appState.expandedHeight,
                                          visibleFrame: screen.visibleFrame)
        }
    }

    func reposition() {
        guard let screen = targetScreen() else { orderOut(nil); return }
        let size = size(for: state, on: screen)
        if isExpanded { appState.expandedPanelSize = size }
        setFrame(frame(for: size, on: screen), display: true)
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
        appState.hoverPanelSize = size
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
                                          height: appState.expandedHeight,
                                          visibleFrame: screen.visibleFrame)
        appState.expandedPanelSize = size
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
        removeOutsideClickMonitor()
        if isKeyWindow { resignKey() }
        // Exit transform already played in SwiftUI; snap the window
        // back to the invisible notch trigger.
        if let screen = targetScreen() {
            setFrame(frame(for: pillSize(on: screen), on: screen), display: false)
        }
    }

    private func applyExpandedHeight(_ height: CGFloat) {
        guard state == .expanded, let screen = targetScreen() else { return }
        let size = DesignTokens.panelSize(
            width: appState.settings.panelWidth,
            height: height, visibleFrame: screen.visibleFrame)
        guard abs(size.height - frame.height) > 2 else {
            appState.expandedPanelSize = size
            return
        }
        appState.expandedPanelSize = size
        animateFrame(to: frame(for: size, on: screen))
    }

    /// Frame animation is now ONLY for tab-switch / content-fit
    /// height changes while already expanded (content is fixed at
    /// final size and top-anchored, so the window just reveals or
    /// clips it — no relayout). Appear/expand/collapse use the
    /// SwiftUI transform reveal instead. display:false avoids a
    /// synchronous redraw on every animation frame.
    private func animateFrame(to target: NSRect) {
        if DesignTokens.reduceMotion {
            animatingUntil = .distantPast
            setFrame(target, display: false)
            return
        }
        animatingUntil = Date().addingTimeInterval(0.22)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            context.allowsImplicitAnimation = true
            animator().setFrame(target, display: false)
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
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            guard let self, self.isExpanded else { return }
            if !self.frame.contains(NSEvent.mouseLocation) {
                self.appState.collapsePanel()
            }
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
