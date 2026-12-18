import AppKit
import SwiftUI

/// Dark design tokens. The whole app is dark; collapsed renders
/// nothing (invisible notch trigger), hover/expanded are dark-tinted
/// Liquid Glass (or solid black, per Settings).
enum DesignTokens {
    static let panelCornerRadius: CGFloat = 26
    static let cardCornerRadius: CGFloat = 16

    /// Collapsed: INVISIBLE. The panel is a transparent hover trigger
    /// exactly over the camera notch — nothing is rendered until the
    /// mouse arrives there. Fallback trigger size for screens
    /// without a notch (thin strip at the top centre).
    static let pillHeight: CGFloat = 6
    static let pillFallbackWidth: CGFloat = 190

    /// Hover peek, three zones: big time (left), artwork (middle),
    /// title/artist over transport buttons (right), seek bar below
    /// the music zones, down-arrow centred at the bottom.
    static let hoverHeight: CGFloat = 154
    static let hoverMaxWidth: CGFloat = 500

    /// Expanded panel: FIXED height for every tab — Home's height
    /// (header 49 + time/music row 150 + lyrics 70 + spacing and
    /// padding 36 = 305), which is both the minimum and the
    /// maximum. Shorter tabs flex/centre to fill it; longer tabs
    /// (Stats, Settings, long Clipboard/Shelf lists) scroll inside it.
    /// Tab switches never resize the window. Width comes from
    /// Settings but is clamped so an old wide setting cannot balloon it.
    static let panelHeight: CGFloat = 305
    /// Home's minimum content width is ~525pt (time zone 168 + divider
    /// and spacing 33 + artwork/buttons 288 + horizontal padding 36),
    /// so the panel must never be narrower than 540 or the time and
    /// tabs clip. Default 560; 600 is the widest option.
    static let panelMinWidth: CGFloat = 540
    static let panelMaxWidth: CGFloat = 600
    /// Header (tabs) height inside the expanded panel.
    static let expandedHeaderHeight: CGFloat = 49
    /// Height available to a tab's content under the header:
    /// 305 - 49 = 256.
    static var expandedContentHeight: CGFloat {
        panelHeight - expandedHeaderHeight
    }

    static func panelSize(width: Int, visibleFrame: NSRect) -> CGSize {
        // The 540 minimum is a layout floor, not a licence to
        // overflow a small display: on a screen narrower than
        // the chosen width the panel clamps to the visible
        // frame (content truncates/scrolls) instead of
        // hanging off both edges. Normal screens are
        // unaffected — 540/560/600 and the fixed 305 height
        // stand exactly as chosen.
        let chosen = min(max(CGFloat(width), panelMinWidth), panelMaxWidth)
        let w = min(chosen, max(280, visibleFrame.width - 8))
        // Fixed height; only a screen too short to show it shrinks it.
        let h = min(panelHeight, max(160, visibleFrame.height - 8))
        return CGSize(width: w, height: h)
    }

    // Text hierarchy on black/dark glass.
    static let primaryText = Color.white
    static let secondaryText = Color.white.opacity(0.65)
    static let tertiaryText = Color.white.opacity(0.48)
    // Solid (not translucent) card colours: alpha-blending a dozen
    // cards over the glass backdrop on every scroll frame was a
    // major scroll-lag cost. These match the old translucent
    // look over the near-black panel to the eye.
    static let cardFill = Color(red: 0.105, green: 0.105, blue: 0.115)
    static let cardBorder = Color(red: 0.23, green: 0.23, blue: 0.25)
    static let spotifyGreen = Color(red: 0.12, green: 0.84, blue: 0.38)

    nonisolated(unsafe) static var userReduceMotion = false
    static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || userReduceMotion
    }
    static var panelAnimation: Animation {
        reduceMotion ? .linear(duration: 0.01)
                     : .spring(response: 0.28, dampingFraction: 0.88)
    }
    /// Exit transform. Reduce Motion collapses it to a
    /// near-instant fade; the window-snap delay in
    /// AppState.collapsePanel shrinks to match.
    static var collapseAnimation: Animation {
        reduceMotion ? .linear(duration: 0.01)
                     : .easeOut(duration: 0.16)
    }
    static var collapseDelay: TimeInterval {
        reduceMotion ? 0.02 : 0.17
    }
    /// Small state-change animations (tab hover/selection,
    /// drop highlight, toast). All honour Reduce Motion the
    /// same way instead of each call site hardcoding a curve.
    static func microAnimation(duration: Double = 0.15) -> Animation {
        reduceMotion ? .linear(duration: 0.01)
                     : .easeInOut(duration: duration)
    }
}

/// Dark panel background: regular Liquid Glass tinted black over a dark
/// underlay (text-heavy panel — never Clear), or solid black.
struct PanelBackground: ViewModifier {
    var appearance: String
    var cornerRadius: CGFloat
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if appearance == "black" {
            content.background(shape.fill(Color.black))
                .overlay(shape.strokeBorder(DesignTokens.cardBorder, lineWidth: 1))
        } else {
            content
                .background(shape.fill(Color.black.opacity(0.72)))
                .glassEffect(.regular.tint(.black.opacity(0.45)), in: shape)
                .overlay(shape.strokeBorder(DesignTokens.cardBorder, lineWidth: 1))
        }
    }
}

extension View {
    func panelBackground(appearance: String, cornerRadius: CGFloat) -> some View {
        modifier(PanelBackground(appearance: appearance, cornerRadius: cornerRadius))
    }
    /// Card surface inside the panel (no glass-on-glass).
    func card() -> some View {
        background(RoundedRectangle(cornerRadius: DesignTokens.cardCornerRadius, style: .continuous)
            .fill(DesignTokens.cardFill))
            .overlay(RoundedRectangle(cornerRadius: DesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(DesignTokens.cardBorder, lineWidth: 1))
    }
}
