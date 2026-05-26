import SwiftUI
import AppKit

// MARK: - Dynamic color helper
//
// macOS dynamic colors: pick a value per `NSAppearance` so the same SwiftUI
// `Color` adapts when the user switches between Light and Dark mode (or when
// the system flips automatically at sunset). This bridges through `NSColor`
// because SwiftUI's `Color` initializer doesn't expose a dynamic-provider API
// on macOS. The wrapped `NSColor` re-evaluates the closure every time the
// `NSAppearance` of the rendering context changes, so views that read the
// color re-render with the right value with no extra plumbing in callsites.
extension Color {
    static func dynamic(light: Color, dark: Color) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
            case .darkAqua, .accessibilityHighContrastDarkAqua:
                return NSColor(dark)
            default:
                return NSColor(light)
            }
        })
    }
}

// MARK: - AnthropicTheme
//
// Semantic tokens used across the app. Every token below is a *dynamic* color
// that resolves to a Light-mode value or a Dark-mode value depending on the
// current `NSAppearance`. The contract:
//
//  • `paper` / `raised` / `ivory`         — background surfaces. Cream in
//    Light mode, near-black in Dark mode.
//  • `ink` / `charcoal`                   — primary text color. Black in
//    Light mode, near-white in Dark mode.
//  • `muted`                              — secondary/de-emphasized text.
//    Dark gray in Light mode, light gray in Dark mode.
//  • `hairline`                           — separator lines / strokes. Warm
//    beige in Light mode, subtle dark gray in Dark mode.
//  • `userBubble`                         — the user-message chat bubble
//    background. **Inverts contrast** between modes so user messages always
//    pop against the chat surface: dark warm gray in Light mode, light cream
//    in Dark mode. Text on top is `paper`-coloured which is *also* inverted
//    by definition, so a user-bubble row always has high contrast.
//  • `accent` / `accentHover` / `accentSoft` — brand orange. Stays the
//    same in both modes (slightly brighter in Dark to compensate for the
//    darker background); it reads well on both cream and near-black.
//
// If you add a new semantic token, give it a dynamic value here rather than
// hardcoding a hex in a view. The two-line pattern below is intentional —
// keep the Light value first and the Dark value second so it's easy to scan.
enum AnthropicTheme {
    // Background surfaces (paper = main chat surface, raised = bubbles/cards,
    // ivory = sidebar / sunken). Dark-mode picks use slightly different
    // shades so cards still feel raised against the chat surface.
    static let paper = Color.dynamic(
        light: Color(hex: "#F0EEE5"),
        dark: Color(hex: "#1A1A1A")
    )
    static let raised = Color.dynamic(
        light: Color(hex: "#F5F3EA"),
        dark: Color(hex: "#252523")
    )
    static let ivory = Color.dynamic(
        light: Color(hex: "#EBE7DA"),
        dark: Color(hex: "#1F1F1D")
    )

    // Primary text colors. The contract is "always readable on `paper`":
    // black-on-cream in Light, near-white-on-near-black in Dark. A pure
    // `#FFFFFF` reads as harsh, so the Dark value is a warm off-white that
    // matches the Light-mode cream palette in spirit.
    static let ink = Color.dynamic(
        light: Color(hex: "#181818"),
        dark: Color(hex: "#F2F0E7")
    )
    static let charcoal = Color.dynamic(
        light: Color(hex: "#181818"),
        dark: Color(hex: "#F2F0E7")
    )
    static let charcoalRaised = Color.dynamic(
        light: Color(hex: "#222220"),
        dark: Color(hex: "#2C2C2A")
    )

    // De-emphasized / secondary text — meta lines, timestamps, captions.
    // Lighter than ink, still readable on `paper`.
    static let muted = Color.dynamic(
        light: Color(hex: "#62615B"),
        dark: Color(hex: "#A8A69C")
    )

    // Brand accent — coral/orange. The Dark-mode value is nudged brighter so
    // it sits cleanly above the darker chat surface without fighting it.
    static let accent = Color.dynamic(
        light: Color(hex: "#CC785C"),
        dark: Color(hex: "#E08F73")
    )
    static let accentHover = Color.dynamic(
        light: Color(hex: "#B8623F"),
        dark: Color(hex: "#D27557")
    )
    static let accentSoft = Color.dynamic(
        light: Color(hex: "#D4A27F"),
        dark: Color(hex: "#C99A78")
    )

    // Hairline strokes / dividers. Warm beige in Light mode (sits gently on
    // cream), a subtle dark line in Dark mode (sits gently on near-black).
    static let hairline = Color.dynamic(
        light: Color(hex: "#BDA58C"),
        dark: Color(hex: "#3D3A35")
    )

    /// User-message bubble background. Intentionally **inverts** between
    /// modes so the bubble pops against the chat surface regardless of which
    /// mode the user is in:
    ///   • Light mode: dark warm gray (`#4A453F`) — text on top is `paper`
    ///     (cream), giving a high-contrast dark-on-light bubble look.
    ///   • Dark mode: light cream (`#E8E4D6`) — text on top is `paper`
    ///     which now resolves to near-black, giving the matching
    ///     high-contrast light-on-dark bubble look.
    /// The result is a "user voice" bubble that always reads as the inverse
    /// of the surrounding chat surface, in either mode.
    static let userBubble = Color.dynamic(
        light: Color(hex: "#4A453F"),
        dark: Color(hex: "#E8E4D6")
    )

    static func serif(_ size: CGFloat) -> Font {
        .system(size: size, weight: .regular, design: .serif)
    }

    static func sans(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    static func mono(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}
