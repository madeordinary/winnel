import Foundation

/// Shared display-text sanitizer for UI presentation (cards, lists, previews, syntax highlighting,
/// and inert HTML rendering). Escapes non-whitespace C0/C1 control characters, Unicode bidirectional
/// override/isolate controls, invisible format/spoofing scalars (`U+00AD`, `U+200B`, `U+2060–2064`,
/// `U+FEFF`, `U+FFF9–FFFB`), and Unicode tag characters (`U+E0000–E007F`) as visible `⟦U+XXXX⟧`
/// markers while deliberately preserving `\t`, `\n`, `\r`, `U+200C` (ZWNJ), and `U+200D` (ZWJ) so
/// ordinary whitespace, compound emoji, and Indic/Persian scripts render intact.
///
/// Original clipboard bytes in `ClipPayload` are never modified.
public enum DisplayTextSanitizer {
    /// Named bidi and zero-width spoofing scalars rendered as visible `⟦U+XXXX⟧` markers in UI surfaces.
    public static let escapedScalars: Set<UInt32> = [
        0x00AD, // SOFT HYPHEN
        0x034F, // COMBINING GRAPHEME JOINER
        0x061C, // ARABIC LETTER MARK
        0x115F, // HANGUL CHOSEONG FILLER
        0x1160, // HANGUL JUNGSEONG FILLER
        0x180E, // MONGOLIAN VOWEL SEPARATOR
        0x200B, // ZERO WIDTH SPACE
        0x200E, // LEFT-TO-RIGHT MARK
        0x200F, // RIGHT-TO-LEFT MARK
        0x202A, // LEFT-TO-RIGHT EMBEDDING
        0x202B, // RIGHT-TO-LEFT EMBEDDING
        0x202C, // POP DIRECTIONAL FORMATTING
        0x202D, // LEFT-TO-RIGHT OVERRIDE
        0x202E, // RIGHT-TO-LEFT OVERRIDE
        0x2060, // WORD JOINER
        0x2061, // FUNCTION APPLICATION
        0x2062, // INVISIBLE TIMES
        0x2063, // INVISIBLE SEPARATOR
        0x2064, // INVISIBLE PLUS
        0x2066, // LEFT-TO-RIGHT ISOLATE
        0x2067, // RIGHT-TO-LEFT ISOLATE
        0x2068, // FIRST STRONG ISOLATE
        0x2069, // POP DIRECTIONAL ISOLATE
        0x206A, // INHIBIT SYMMETRIC SWAPPING
        0x206B, // ACTIVATE SYMMETRIC SWAPPING
        0x206C, // INHIBIT ARABIC FORM SHAPING
        0x206D, // ACTIVATE ARABIC FORM SHAPING
        0x206E, // NATIONAL DIGIT SHAPES
        0x206F, // NOMINAL DIGIT SHAPES
        0x3164, // HANGUL FILLER
        0xFEFF, // ZERO WIDTH NO-BREAK SPACE / BOM
        0xFFA0, // HALFWIDTH HANGUL FILLER
        0xFFF9, // INTERLINEAR ANNOTATION ANCHOR
        0xFFFA, // INTERLINEAR ANNOTATION SEPARATOR
        0xFFFB, // INTERLINEAR ANNOTATION TERMINATOR
    ]

    /// Returns true for every invisible/control scalar that must be escaped as `⟦U+XXXX⟧` in UI
    /// presentation: C0/C1 controls (except `\t`, `\n`, `\r`), soft hyphen, invisible format/bidi
    /// controls, interlinear annotations, Unicode tag block characters (`U+E0000...U+E007F`), and
    /// Variation Selectors Supplement (`U+E0100...U+E01EF`).
    @inline(__always)
    public static func shouldEscape(_ value: UInt32) -> Bool {
        if value < 0x20 {
            return value != 0x09 && value != 0x0A && value != 0x0D
        }
        if value < 0x7F { return false }
        if value <= 0x9F { return true }
        if value >= 0xE0000 && value <= 0xE007F { return true }
        if value >= 0xE0100 && value <= 0xE01EF { return true }
        return escapedScalars.contains(value)
    }

    /// Escapes invisible control, bidi, zero-width, and tag scalars in `text` without allocating
    /// per character when ordinary text contains none of them.
    public static func escapeControls(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { shouldEscape($0.value) }) else {
            return text
        }
        var result = String()
        result.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            if shouldEscape(scalar.value) {
                let hex = String(scalar.value, radix: 16, uppercase: true)
                let padded = hex.count < 4 ? String(repeating: "0", count: 4 - hex.count) + hex : hex
                result += "⟦U+\(padded)⟧"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    /// Escapes control scalars and enforces `maxUTF8Bytes` *after* expansion so an adversarial string
    /// full of invisible/bidi markers can never exceed the UI budget.
    public static func boundedEscaped(_ text: String, maxUTF8Bytes: Int) -> (text: String, isTruncated: Bool) {
        guard maxUTF8Bytes > 0 else { return ("", !text.isEmpty) }
        // Fast path: ordinary text with no escaped scalars and within budget.
        if text.utf8.count <= maxUTF8Bytes && !text.unicodeScalars.contains(where: { shouldEscape($0.value) }) {
            return (text, false)
        }
        var result = String()
        result.reserveCapacity(min(text.utf8.count, maxUTF8Bytes))
        var utf8Count = 0
        var truncated = false
        for scalar in text.unicodeScalars {
            let chunk: String
            if shouldEscape(scalar.value) {
                let hex = String(scalar.value, radix: 16, uppercase: true)
                let padded = hex.count < 4 ? String(repeating: "0", count: 4 - hex.count) + hex : hex
                chunk = "⟦U+\(padded)⟧"
            } else {
                chunk = String(scalar)
            }
            let chunkBytes = chunk.utf8.count
            if utf8Count + chunkBytes > maxUTF8Bytes {
                truncated = true
                break
            }
            result.append(chunk)
            utf8Count += chunkBytes
        }
        return (result, truncated)
    }
}
