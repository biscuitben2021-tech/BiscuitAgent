import SwiftUI

extension Color {
    /// Initialize from a hex color string. Supports:
    ///   - 3 digits (RGB)         e.g. "F0A" → "FF00AA"
    ///   - 6 digits (RRGGBB)
    ///   - 8 digits (RRGGBBAA)
    ///   - leading `#` optional, surrounding whitespace tolerated
    ///   - empty / invalid input gracefully falls back to opaque black so the
    ///     view tree never gets a malformed Color (which used to silently
    ///     produce `red = 0`-only because `scanHexInt64` would leave `rgb`
    ///     at zero and the bit-shifts would yield black anyway, but only if
    ///     the string was non-empty hex; an empty string was technically a
    ///     parse failure with undefined behaviour).
    init(hex: String) {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        let h = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "#"))

        // BUG FIX: reject empty / non-hex input gracefully instead of falling
        // through to a Scanner result of 0 (which silently renders as black).
        let hexCharset = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        guard !h.isEmpty,
              h.unicodeScalars.allSatisfy({ hexCharset.contains($0) }) else {
            self.init(.sRGB, red: 0, green: 0, blue: 0, opacity: 1)
            return
        }

        // BUG FIX: expand 3-digit shorthand to 6-digit form (e.g. "F0A" → "FF00AA").
        let normalized: String
        switch h.count {
        case 3:
            normalized = h.map { "\($0)\($0)" }.joined()
        case 6, 8:
            normalized = h
        default:
            // Unsupported length — fall back to opaque black.
            self.init(.sRGB, red: 0, green: 0, blue: 0, opacity: 1)
            return
        }

        var value: UInt64 = 0
        guard Scanner(string: normalized).scanHexInt64(&value) else {
            self.init(.sRGB, red: 0, green: 0, blue: 0, opacity: 1)
            return
        }

        let r, g, b, a: Double
        // BUG FIX: support 8-digit RRGGBBAA in addition to RRGGBB.
        if normalized.count == 8 {
            r = Double((value >> 24) & 0xFF) / 255.0
            g = Double((value >> 16) & 0xFF) / 255.0
            b = Double((value >> 8) & 0xFF) / 255.0
            a = Double(value & 0xFF) / 255.0
        } else {
            r = Double((value >> 16) & 0xFF) / 255.0
            g = Double((value >> 8) & 0xFF) / 255.0
            b = Double(value & 0xFF) / 255.0
            a = 1.0
        }
        self.init(.sRGB, red: r, green: g, blue: b, opacity: a)
    }
}
