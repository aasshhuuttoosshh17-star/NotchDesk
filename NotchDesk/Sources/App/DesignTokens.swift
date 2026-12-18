import AppKit
import SwiftUI

/// Dark design tokens. The whole app is dark: collapsed pill is solid
/// black so it reads as part of the camera notch; the expanded panel is
/// dark-tinted Liquid Glass (or solid black, per Settings).
enum DesignTokens {
    static let panelCornerRadius: CGFloat = 26
    static let pillCornerRadius: CGFloat = 18
    static let cardCornerRadius: CGFloat = 16

    /// Collapsed pill: exactly the notch's width (derived at runtime),
    /// hanging directly below it — a short extension of the notch,
    /// never a long bar. Fallback width for screens without a notch.
    static let pillHeight: CGFloat = 30
    static let pillFallbackWidth: CGFloat = 190

    /// Hover peek: time on the left, Spotify on the right, down-arrow
    /// below. Modestly wider than the notch, never screen-spanning.
    static let hoverHeight: CGFloat = 126
    static let hoverMaxWidth: CGFloat = 372

    /// Expanded panel: compact by design. Width comes from Settings
    /// but is clamped so an old wide setting cannot balloon it.
    static let panelHeight: CGFloat = 462
    static let panelHeightCompact: CGFloat = 420
    static let panelMaxWidth: CGFloat = 520

    static func panelSize(width: Int, visibleFrame: NSRect) -> CGSize {
        let w = min(CGFloat(width), panelMaxWidth, max(400, visibleFrame.width - 24))
        let h = visibleFrame.height >= panelHeight + 60 ? panelHeight : panelHeightCompact
        return CGSize(width: w, height: min(h, max(360, visibleFrame.height - 16)))
    }

    // Text hierarchy on black/dark glass.
    static let primaryText = Color.white
    static let secondaryText = Color.white.opacity(0.65)
    static let tertiaryText = Color.white.opacity(0.48)
    static let cardFill = Color.white.opacity(0.07)
    static let cardBorder = Color.white.opacity(0.12)
    static let spotifyGreen = Color(red: 0.12, green: 0.84, blue: 0.38)

    nonisolated(unsafe) static var userReduceMotion = false
    static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || userReduceMotion
    }
    static var panelAnimation: Animation {
        reduceMotion ? .linear(duration: 0.01)
                     : .spring(response: 0.32, dampingFraction: 0.86)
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
