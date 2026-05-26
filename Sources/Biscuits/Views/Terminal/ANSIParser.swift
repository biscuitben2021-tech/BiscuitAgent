import SwiftUI

// MARK: - ANSI Style Model

/// Describes the visual style of a text segment produced by ANSI SGR sequences.
struct ANSIStyle: Equatable {
    var foreground: ANSIColor = .default
    var background: ANSIColor = .default
    var bold: Bool = false
    var italic: Bool = false
    var underline: Bool = false
    var dim: Bool = false
    var strikethrough: Bool = false

    static let reset = ANSIStyle()
}

/// Represents an ANSI color — the standard 8/16 palette, 256-color index, or default.
enum ANSIColor: Equatable {
    case `default`
    case standard(UInt8)   // 0-7 standard, 8-15 bright
    case index256(UInt8)   // 0-255
    case rgb(UInt8, UInt8, UInt8)

    /// Convert to a SwiftUI Color for rendering.
    func swiftUIColor(isForeground: Bool) -> Color? {
        switch self {
        case .default:
            return nil
        case .standard(let code):
            return Self.standardColor(code)
        case .index256(let idx):
            return Self.color256(idx)
        case .rgb(let r, let g, let b):
            return Color(red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255)
        }
    }

    // Standard 8-color palette (SGR 30-37 / 40-47) and bright (90-97 / 100-107)
    private static func standardColor(_ code: UInt8) -> Color {
        switch code {
        case 0:  return Color(red: 0.0, green: 0.0, blue: 0.0)       // Black
        case 1:  return Color(red: 0.80, green: 0.13, blue: 0.13)    // Red
        case 2:  return Color(red: 0.13, green: 0.73, blue: 0.13)    // Green
        case 3:  return Color(red: 0.80, green: 0.73, blue: 0.13)    // Yellow
        case 4:  return Color(red: 0.20, green: 0.40, blue: 0.80)    // Blue
        case 5:  return Color(red: 0.73, green: 0.20, blue: 0.73)    // Magenta
        case 6:  return Color(red: 0.13, green: 0.73, blue: 0.73)    // Cyan
        case 7:  return Color(red: 0.80, green: 0.80, blue: 0.80)    // White
        // Bright variants
        case 8:  return Color(red: 0.40, green: 0.40, blue: 0.40)    // Bright black (gray)
        case 9:  return Color(red: 1.0, green: 0.33, blue: 0.33)     // Bright red
        case 10: return Color(red: 0.33, green: 1.0, blue: 0.33)     // Bright green
        case 11: return Color(red: 1.0, green: 1.0, blue: 0.33)      // Bright yellow
        case 12: return Color(red: 0.40, green: 0.60, blue: 1.0)     // Bright blue
        case 13: return Color(red: 1.0, green: 0.40, blue: 1.0)      // Bright magenta
        case 14: return Color(red: 0.40, green: 1.0, blue: 1.0)      // Bright cyan
        case 15: return Color(red: 1.0, green: 1.0, blue: 1.0)       // Bright white
        default: return Color.white
        }
    }

    /// 256-color palette: 0-15 = standard, 16-231 = 6x6x6 cube, 232-255 = grayscale
    private static func color256(_ idx: UInt8) -> Color {
        if idx < 16 {
            return standardColor(idx)
        } else if idx < 232 {
            let adjusted = Int(idx) - 16
            let r = adjusted / 36
            let g = (adjusted % 36) / 6
            let b = adjusted % 6
            return Color(
                red: r == 0 ? 0 : (Double(r) * 40 + 55) / 255,
                green: g == 0 ? 0 : (Double(g) * 40 + 55) / 255,
                blue: b == 0 ? 0 : (Double(b) * 40 + 55) / 255
            )
        } else {
            let gray = Double(Int(idx) - 232) * 10 + 8
            let v = gray / 255
            return Color(red: v, green: v, blue: v)
        }
    }
}

// MARK: - Parsed Segment

/// A segment of text with its associated ANSI style.
struct ANSISegment: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let style: ANSIStyle

    static func == (lhs: ANSISegment, rhs: ANSISegment) -> Bool {
        lhs.text == rhs.text && lhs.style == rhs.style
    }
}

// MARK: - ANSI Parser

/// Pure-function parser that converts ANSI SGR escape codes into styled segments
/// suitable for SwiftUI rendering.
///
/// Supported sequences:
/// - SGR reset: `\e[0m`
/// - Bold, dim, italic, underline, strikethrough
/// - 8-color foreground (30-37) and background (40-47)
/// - Bright foreground (90-97) and background (100-107)
/// - 256-color: `\e[38;5;Nm` / `\e[48;5;Nm`
/// - 24-bit RGB: `\e[38;2;R;G;Bm` / `\e[48;2;R;G;Bm`
enum ANSIParser {
    /// The escape sequence pattern: ESC [ <params> m
    /// Matches CSI SGR sequences like \e[1;31m, \e[0m, \e[38;5;196m, etc.
    private static let sgrPattern = try! NSRegularExpression(
        pattern: #"\x1B\[([0-9;]*)m"#
    )

    /// Parse a raw string containing ANSI escape codes into styled segments.
    static func parse(_ input: String) -> [ANSISegment] {
        guard !input.isEmpty else { return [] }

        var segments: [ANSISegment] = []
        var currentStyle = ANSIStyle()
        let nsString = input as NSString
        let fullRange = NSRange(location: 0, length: nsString.length)

        var lastEnd = 0
        let matches = sgrPattern.matches(in: input, range: fullRange)
        let hadAnyMatch = !matches.isEmpty

        for match in matches {
            let matchRange = match.range

            // Text before this escape sequence
            if matchRange.location > lastEnd {
                let textRange = NSRange(location: lastEnd, length: matchRange.location - lastEnd)
                let text = nsString.substring(with: textRange)
                if !text.isEmpty {
                    segments.append(ANSISegment(text: text, style: currentStyle))
                }
            }

            // Parse the SGR parameters
            if match.numberOfRanges >= 2 {
                let paramsRange = match.range(at: 1)
                // BUG FIX: NSRegularExpression can report capture-group ranges with
                // `location == NSNotFound` when the group did not participate in the
                // match. `substring(with:)` on such a range crashes. Guard before
                // slicing.
                if paramsRange.location != NSNotFound, paramsRange.length >= 0,
                   paramsRange.location + paramsRange.length <= nsString.length {
                    let paramsStr = nsString.substring(with: paramsRange)
                    currentStyle = applySGR(paramsStr, to: currentStyle)
                }
            }

            lastEnd = matchRange.location + matchRange.length
        }

        // Remaining text after last escape sequence
        if lastEnd < nsString.length {
            let text = nsString.substring(from: lastEnd)
            if !text.isEmpty {
                segments.append(ANSISegment(text: text, style: currentStyle))
            }
        }

        // If no escape sequences found at all, return the raw text.
        // BUG FIX: previously this also fired when the input WAS entirely ANSI
        // escapes and produced no text segments — which rendered the raw escape
        // bytes as visible literal text. Only fall back to raw when we matched
        // zero escapes.
        if segments.isEmpty && !hadAnyMatch {
            segments.append(ANSISegment(text: input, style: .reset))
        }

        return segments
    }

    /// Strip all ANSI escape sequences, returning plain text.
    static func stripANSI(_ input: String) -> String {
        // Remove all CSI sequences (not just SGR)
        let csiPattern = try! NSRegularExpression(pattern: #"\x1B\[[0-9;]*[A-Za-z]"#)
        let nsString = input as NSString
        return csiPattern.stringByReplacingMatches(
            in: input,
            range: NSRange(location: 0, length: nsString.length),
            withTemplate: ""
        )
    }

    /// Apply SGR parameter codes to the current style.
    private static func applySGR(_ params: String, to style: ANSIStyle) -> ANSIStyle {
        var s = style

        // Empty params (ESC[m) means reset
        if params.isEmpty {
            return .reset
        }

        // BUG FIX (MEDIUM): the previous parse path used
        // `compactMap { UInt8($0) }` which silently dropped any token whose
        // value didn't fit in 0..255 OR wasn't numeric. For inputs like
        // `\e[38;5;999m` the 999 was dropped and the parser was left with
        // a short [38, 5] array, so the 256-color escape silently failed.
        // Worse, on `\e[38;5;100;1m` (with a trailing 1) the drop SHIFTED
        // subsequent positions, causing `codes[i+2]` to read from the
        // wrong slot.
        //
        // Fix: parse each token as Int and validate per-position. The
        // moment we hit a non-numeric token, abandon the rest of the SGR
        // sequence rather than continue with a misaligned index.
        let rawCodes: [Int?] = params.split(separator: ";").map { Int($0) }
        var validated: [UInt8] = []
        validated.reserveCapacity(rawCodes.count)
        for code in rawCodes {
            guard let value = code, (0...255).contains(value) else {
                // Stop on the first invalid token. Returning what we've
                // accumulated so far is safe — the partial style change
                // is bounded by `i < codes.count` in the loop below.
                break
            }
            validated.append(UInt8(value))
        }
        let codes = validated
        var i = 0

        while i < codes.count {
            let code = codes[i]
            switch code {
            case 0:
                s = .reset
            case 1:
                s.bold = true
            case 2:
                s.dim = true
            case 3:
                s.italic = true
            case 4:
                s.underline = true
            case 9:
                s.strikethrough = true
            case 21:
                s.bold = false
            case 22:
                s.bold = false; s.dim = false
            case 23:
                s.italic = false
            case 24:
                s.underline = false
            case 29:
                s.strikethrough = false
            // Standard foreground (30-37)
            case 30...37:
                s.foreground = .standard(code - 30)
            // Standard background (40-47)
            case 40...47:
                s.background = .standard(code - 40)
            // Default foreground
            case 39:
                s.foreground = .default
            // Default background
            case 49:
                s.background = .default
            // Extended foreground color (38;5;N or 38;2;R;G;B)
            case 38:
                if i + 1 < codes.count {
                    if codes[i + 1] == 5 && i + 2 < codes.count {
                        s.foreground = .index256(codes[i + 2])
                        i += 2
                    } else if codes[i + 1] == 2 && i + 4 < codes.count {
                        s.foreground = .rgb(codes[i + 2], codes[i + 3], codes[i + 4])
                        i += 4
                    }
                }
            // Extended background color (48;5;N or 48;2;R;G;B)
            case 48:
                if i + 1 < codes.count {
                    if codes[i + 1] == 5 && i + 2 < codes.count {
                        s.background = .index256(codes[i + 2])
                        i += 2
                    } else if codes[i + 1] == 2 && i + 4 < codes.count {
                        s.background = .rgb(codes[i + 2], codes[i + 3], codes[i + 4])
                        i += 4
                    }
                }
            // Bright foreground (90-97)
            case 90...97:
                s.foreground = .standard(code - 90 + 8)
            // Bright background (100-107)
            case 100...107:
                s.background = .standard(code - 100 + 8)
            default:
                break
            }
            i += 1
        }

        return s
    }

    /// Render an array of ANSI segments into a single styled SwiftUI Text view.
    @ViewBuilder
    static func renderText(_ segments: [ANSISegment], defaultColor: Color = .white.opacity(0.9)) -> some View {
        if segments.isEmpty {
            Text("")
        } else {
            segments.reduce(Text("")) { result, segment in
                result + styledText(segment, defaultColor: defaultColor)
            }
        }
    }

    /// Convert a single segment into a styled SwiftUI Text.
    private static func styledText(_ segment: ANSISegment, defaultColor: Color) -> Text {
        var text = Text(segment.text)
        let style = segment.style

        // Foreground color
        let fg = style.foreground.swiftUIColor(isForeground: true) ?? defaultColor
        text = text.foregroundColor(style.dim ? fg.opacity(0.6) : fg)

        // Font weight
        if style.bold {
            text = text.bold()
        }

        // Italic
        if style.italic {
            text = text.italic()
        }

        // Underline
        if style.underline {
            text = text.underline()
        }

        // Strikethrough
        if style.strikethrough {
            text = text.strikethrough()
        }

        return text
    }
}
