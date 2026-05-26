import SwiftUI

/// The central design system enforcing the "Editorial Canvas" zero-AI aesthetic.
public struct DesignSystem {
    
    // MARK: - Colors (The Grounding)
    
    /// A unified base canvas matching standard native window background,
    /// ensuring no jarring blocks of different colors.
    public static let baseLightCanvas = Color(nsColor: .windowBackgroundColor)
    
    /// A slightly raised canvas for cards or elevated areas, mapping to native standard.
    public static let raisedCanvas = Color(nsColor: .controlBackgroundColor)
    
    /// The deep charcoal black has been removed to unify the layout.
    /// Instead, we use native separators.
    public static let separator = Color(nsColor: .separatorColor)
    
    /// Standard primary text color adapting to light/dark mode.
    public static let primaryText = Color.primary
    
    /// Standard secondary text color adapting to light/dark mode.
    public static let secondaryText = Color.secondary
    
    /// Sharp, elegant accent color for CTAs and highlights.
    public static let accentTerracotta = Color(hex: "#b85c37")

    // MARK: - Semantic Chat Chrome Tokens

    /// Main application and conversation surface.
    public static let paper = baseLightCanvas

    /// Elevated cards, bubbles, tool result panels, and compact controls.
    public static let raised = raisedCanvas

    /// Quiet inset surface used for banners, sidebar affordances, and pills.
    public static let ivory = raisedCanvas

    /// Primary readable foreground.
    public static let ink = primaryText

    /// Primary readable foreground on dense shell controls.
    public static let charcoal = primaryText

    /// Raised shell foreground/background helper kept for migrated call sites.
    public static let charcoalRaised = raisedCanvas

    /// Secondary readable foreground.
    public static let muted = secondaryText

    /// Separator strokes and hairlines.
    public static let hairline = separator

    /// Primary action and emphasis color.
    public static let accent = accentTerracotta

    /// Stronger action color for hover and active strokes.
    public static let accentHover = Color(hex: "#9f4d2e")

    /// Softer action color for subtle fills.
    public static let accentSoft = Color(hex: "#d08a69")

    /// User-authored chat bubble fill in the new lighter chrome language.
    public static let userBubble = accentTerracotta.opacity(0.10)

    /// Foreground used when an element sits on a filled accent surface.
    public static let onAccentText = Color.white

    // MARK: - Typography (The Typographic Clash)
    
    /// The Display Headlines (H1 & H2).
    /// Classical serif, Regular (400) weight, tight line-height (1.05), slight negative tracking.
    /// In SwiftUI, apply `.tracking(-0.5)` (or similar depending on size) on the Text.
    public static func displayHeadline(size: CGFloat) -> Font {
        .system(size: size, weight: .regular, design: .serif)
    }
    
    /// The Subheads & Body.
    /// Ultra-clean, Swiss-style geometric sans-serif (17px-19px).
    public static func body(size: CGFloat = 17) -> Font {
        .system(size: size, weight: .regular, design: .default)
    }
    
    /// The Spec Kickers.
    /// Uppercase, widely-spaced monospace font at 11px.
    /// Apply `.tracking(1.0)` or similar and `.uppercase` to the Text.
    public static func specKicker() -> Font {
        .system(size: 11, weight: .medium, design: .monospaced)
    }

    public static func serif(_ size: CGFloat) -> Font {
        displayHeadline(size: size)
    }

    public static func sans(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    public static func mono(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    // MARK: - Motion & Mechanics
    
    /// The Smooth Reveal.
    /// Dampened fade-and-rise entrance animation (0.25, 1, 0.5, 1 over 900ms).
    public static let smoothReveal = Animation.timingCurve(0.25, 1.0, 0.5, 1.0, duration: 0.9)
}
