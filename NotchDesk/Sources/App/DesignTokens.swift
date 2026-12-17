import AppKit
import SwiftUI

/// Liquid Glass design tokens. Single source of truth for the
/// visual language: panel/pill/card/control geometry, type sizes, motion
/// and the glass materials. Views read these for anything structural.
/// Note: an earlier version of this header claimed no view hard-codes a
/// material, colour, radius or duration anywhere — that was never true.
/// Small one-off highlight shapes hard-code their own radii at the call
/// site (4/8/14pt rounded-rectangle row highlights in Panels,
/// Panels2, Snippets, Workspaces, Automation, Calendar and
/// notifications); those are local highlight shapes, not panel
/// geometry, and they stay local. Selection highlights use
/// `Color.accentColor` directly (there is no accent token any more —
/// the `DesignTokens.accent` alias had no call sites and was deleted).
/// Reserved tokens with no call site yet are listed where they are
/// defined (hoverSpring, panelMaterial, contentMaterial,
/// clearDimmingOpacity) — they document a rule or a future use, and
/// their comments say so instead of pretending a view reads them.
/// The two-layer rule: glass on the functional layer only (panel
/// shell, toolbar, popovers). Content uses standard materials.
enum DesignTokens {

    // MARK: - Materials (macOS 26)
    /// Fallback material for surfaces where glass is intentionally not
    /// used. The panel shell itself uses real Liquid Glass
    /// (Glass.panel /.notchGlass); this token documents the
    /// material the system degrades glass to under Reduce Transparency /
    /// Increase Contrast. Regular, never Clear, because the panel floats
    /// over arbitrary desktops.
    @available(macOS 26, *)
    static var panelMaterial: Material { .regularMaterial }

    /// Content surfaces (lists, notes, search results): standard material,
    /// never glass-on-glass.
    static var contentMaterial: Material { .ultraThinMaterial }

    // MARK: - Shape
    static let panelCornerRadius: CGFloat = 28
    static let pillCornerRadius: CGFloat = 20
    static let cardCornerRadius: CGFloat = 16
    static let controlCornerRadius: CGFloat = 10

    /// Notch pill (collapsed) and expanded panel sizes.
    /// Pill widened 220 → 256 for the unread badge:
    /// Icon + clock + timer + bell/count + storage warning
    /// must fit together without clipping. The shell reads
    /// this size everywhere, so geometry stays consistent.
    static let pillSize = CGSize(width: 256, height: 32)
    static let panelSize = CGSize(width: 560, height: 480)
    static let panelSizeCompact = CGSize(width: 480, height: 420)

    /// The expanded panel size for a display. The full
    /// Panel needs its own height plus a little breathing room
    /// below the menu bar; a display that cannot fit it gets the
    /// compact size instead of a panel whose top is clamped
    /// off-screen. Pure, so the boundary is testable without a
    /// window server. A display shorter than even the compact
    /// Panel still overflows at the top — there is no smaller
    /// layout to fall back to.
    static func panelSize(forVisibleFrame frame: NSRect) -> CGSize {
        if frame.width >= panelSize.width + 16,
           frame.height >= panelSize.height + 16 {
            return panelSize
        }
        return panelSizeCompact
    }

    // MARK: - Typography (macOS, not iOS)
    static let bodySize: CGFloat = 13
    static let titleSize: CGFloat = 15
    static let captionSize: CGFloat = 11

    // MARK: - Controls (macOS sizing)
    static let controlSize: CGFloat = 28

    // MARK: - Motion
    /// Reduce Motion: fade/instant only. True when the system
    /// accessibility flag is on OR the user turned on Reduce
    /// motion in Settings (the setting used to be
    /// persisted but nothing read it; AppState sets
    /// userReduceMotion from Settings on launch and on every
    /// change).
    /// Written only from AppState (launch + settings change, both
    /// main-thread) and read only from SwiftUI view code, so the
    /// nonisolated(unsafe) is sound; @MainActor would force every
    /// animation token reader into an isolation hop.
    nonisolated(unsafe) static var userReduceMotion = false
    static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || userReduceMotion
    }

    static func motion(_ animation: Animation) -> Animation {
        reduceMotion ? .linear(duration: 0.01) : animation
    }

    /// Spring for panel expand/collapse. Brief, interruptible.
    /// Computed through motion at the definition site,
    /// so EVERY token honours Reduce Motion by construction —
    /// the old `static let` tokens bypassed the flag, only the
    /// one call site that remembered motion was covered, and
    /// hoverSpring was dead code that would have ignored the
    /// flag if ever used. Call sites use the token directly;
    /// wrapping it in motion again is harmless but needless.
    /// Honest scope: panel expand/collapse is currently the
    /// app's only animation, so it is the only motion Reduce
    /// motion has to tame today. hoverSpring has no call site
    /// yet (no hover states animate); it stays as the
    /// token for when they do, already flag-safe. Any future
    /// animation must come from a token defined here, never a
    /// raw Animation at the call site.
    static var panelSpring: Animation {
        motion(.spring(response: 0.35, dampingFraction: 0.82))
    }
    static var hoverSpring: Animation {
        motion(.spring(response: 0.18, dampingFraction: 0.9))
    }

    // MARK: - Contrast guard
    /// clear material over bright content needs a 35% dark dimming layer.
    /// Any view that uses Clear must wrap content in this dimming layer.
    /// Reserved: no view uses Clear yet, so this documents the
    /// rule rather than a value any view reads today.
    static let clearDimmingOpacity: Double = 0.35
}

/// Glass effect helpers — the real macOS 26 Liquid Glass API (
/// ;). The old implementation returned EmptyView and the
/// Panel used.regularMaterial, so "Liquid Glass throughout" was a stub.
/// Now: the panel shell gets `.glassEffect(.regular, …)` grouped in a
/// `GlassEffectContainer`, exactly as the HIG prescribes (regular glass on
/// the functional layer only, never glass-on-glass, never on content).
/// Note: contrast still needs a proper pass on a real Mac in
/// light/dark, tinted, Reduce Transparency and Increase Contrast
/// modes.
@available(macOS 26, *)
enum Glass {
    /// The panel shell effect: regular glass, grouped in a container.
    /// Apply via `.notchGlass(cornerRadius:)` (or `.modifier(Glass.panel(…))`).
    static func panel(cornerRadius: CGFloat) -> NotchGlassModifier {
        NotchGlassModifier(cornerRadius: cornerRadius)
    }
}

/// View modifier that applies the real macOS 26 glass effect to the
/// Panel shell. Kept separate from the `Glass` namespace so call sites
/// read as `view.notchGlass(cornerRadius:)`.
@available(macOS 26, *)
struct NotchGlassModifier: ViewModifier {
    var cornerRadius: CGFloat
    func body(content: Content) -> some View {
        content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius))
    }
}

@available(macOS 26, *)
extension View {
    /// Real Liquid Glass (regular) on the panel shell.
    func notchGlass(cornerRadius: CGFloat) -> some View {
        modifier(NotchGlassModifier(cornerRadius: cornerRadius))
    }
}
