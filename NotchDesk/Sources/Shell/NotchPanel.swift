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
        if let tracking { removeTrackingArea(tracking) }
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
    private(set) var isExpanded = false
    private var allowsKey = false
    private nonisolated(unsafe) var outsideClickMonitor: Any?
    private var hoverWork: DispatchWorkItem?
    private var openedByHover = false
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?

    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    init(appState: AppState) {
        self.appState = appState
        super.init(contentRect: NSRect(origin: .zero,
                                       size: CGSize(width: DesignTokens.pillMinWidth,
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
        acceptsMouseMovedEvents = true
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
    /// below it. On a screen without a notch, centred below the menu bar.
    func frame(for size: CGSize, on screen: NSScreen) -> NSRect {
        let geo = NotchGeometry.forScreen(screen)
        let centreX = geo.hasNotch ? geo.notchRect.midX : screen.frame.midX
        let topY = geo.hasNotch ? geo.notchRect.minY : screen.visibleFrame.maxY
        var origin = NSPoint(x: centreX - size.width / 2, y: topY - size.height)
        origin.x = min(max(origin.x, screen.frame.minX + 4),
                       max(screen.frame.minX + 4, screen.frame.maxX - size.width - 4))
        origin.y = max(origin.y, screen.visibleFrame.minY + 4)
        return NSRect(origin: origin, size: size)
    }

    private func pillSize(on screen: NSScreen) -> CGSize {
        let geo = NotchGeometry.forScreen(screen)
        let width = geo.hasNotch
            ? max(DesignTokens.pillMinWidth, geo.notchRect.width + 150)
            : DesignTokens.pillMinWidth
        return CGSize(width: width, height: DesignTokens.pillHeight)
    }

    func reposition() {
        guard let screen = targetScreen() else { orderOut(nil); return }
        let size = isExpanded
            ? DesignTokens.panelSize(width: appState.settings.panelWidth,
                                     visibleFrame: screen.visibleFrame)
            : pillSize(on: screen)
        if isExpanded { appState.expandedPanelSize = size }
        setFrame(frame(for: size, on: screen), display: true)
    }

    // MARK: - Expand / collapse

    func showCollapsed() {
        isExpanded = false
        openedByHover = false
        allowsKey = false
        hosting?.wantsKeyboard = false
        removeOutsideClickMonitor()
        reposition()
        orderFrontRegardless()
    }

    func expand(byHover: Bool = false) {
        guard let screen = targetScreen() else { return }
        openedByHover = byHover
        isExpanded = true
        let size = DesignTokens.panelSize(width: appState.settings.panelWidth,
                                          visibleFrame: screen.visibleFrame)
        appState.expandedPanelSize = size
        let target = frame(for: size, on: screen)
        if byHover {
            // Hover never steals keystrokes.
            orderFrontRegardless()
            animateFrame(to: target)
        } else {
            allowsKey = true
            hosting?.wantsKeyboard = true
            animateFrame(to: target)
            makeKeyAndOrderFront(nil)
        }
        appState.panelVisible = true
        installOutsideClickMonitor()
    }

    func collapse() {
        isExpanded = false
        openedByHover = false
        allowsKey = false
        hosting?.wantsKeyboard = false
        removeOutsideClickMonitor()
        if isKeyWindow { resignKey() }
        if let screen = targetScreen() {
            animateFrame(to: frame(for: pillSize(on: screen), on: screen))
        }
        appState.panelVisible = false
    }

    private func animateFrame(to target: NSRect) {
        if DesignTokens.reduceMotion {
            setFrame(target, display: true)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().setFrame(target, display: true)
        }
    }

    // MARK: - Hover

    private func hoverChanged(_ inside: Bool) {
        hoverWork?.cancel()
        if inside {
            guard !isExpanded, appState.settings.hoverExpand else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isExpanded,
                      self.frame.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation)
                else { return }
                self.appState.expandPanel(byHover: true)
            }
            hoverWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
        } else {
            guard isExpanded, openedByHover else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isExpanded, self.openedByHover,
                      !self.frame.insetBy(dx: -6, dy: -6).contains(NSEvent.mouseLocation)
                else { return }
                self.appState.collapsePanel()
            }
            hoverWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
        }
    }

    /// A click inside pins a hover-opened panel and gives it key status,
    /// so typing and buttons behave normally from then on.
    func pinFromClick() {
        guard isExpanded else { return }
        openedByHover = false
        if !allowsKey {
            allowsKey = true
            hosting?.wantsKeyboard = true
            makeKeyAndOrderFront(nil)
        }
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
        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            pinFromClick()
        }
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
