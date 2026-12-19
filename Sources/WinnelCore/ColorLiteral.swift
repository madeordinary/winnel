import Foundation

public enum ColorFormat: String, CaseIterable, Sendable {
    case hex, rgb, hsl, cmyk
}

/// A complete #RGB, #RRGGBB or #RRGGBBAA literal; never infers colors from prose.
public struct ColorLiteral: Equatable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double
    public let hasExplicitAlpha: Bool

    public init?(hexLiteral text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("#"), [4, 7, 9].contains(value.count) else { return nil }
        var digits = String(value.dropFirst())
        guard digits.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { return nil }
        if digits.count == 3 { digits = digits.map { String(repeating: String($0), count: 2) }.joined() }
        guard let number = UInt64(digits, radix: 16) else { return nil }
        let hasAlpha = digits.count == 8
        let shift = hasAlpha ? 8 : 0
        hasExplicitAlpha = hasAlpha
        red = Double((number >> (16 + shift)) & 255) / 255
        green = Double((number >> (8 + shift)) & 255) / 255
        blue = Double((number >> shift) & 255) / 255
        alpha = hasAlpha ? Double(number & 255) / 255 : 1
    }

    public var hexString: String {
        let r = Int((red * 255).rounded()), g = Int((green * 255).rounded()), b = Int((blue * 255).rounded())
        if hasExplicitAlpha {
            let a = Int((alpha * 255).rounded())
            return String(format: "#%02X%02X%02X%02X", r, g, b, a)
        }
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    public var rgbString: String {
        let r = Int((red * 255).rounded()), g = Int((green * 255).rounded()), b = Int((blue * 255).rounded())
        if hasExplicitAlpha {
            return String(format: "rgba(%d, %d, %d, %.2f)", locale: Self.posixLocale, r, g, b, alpha)
        }
        return "rgb(\(r), \(g), \(b))"
    }

    public var hslString: String {
        let maxC = max(red, max(green, blue)), minC = min(red, min(green, blue))
        let delta = maxC - minC
        let l = (maxC + minC) / 2
        let s: Double
        let h: Double
        if delta == 0 {
            s = 0; h = 0
        } else {
            s = delta / (1 - abs(2 * l - 1))
            var hue: Double
            if maxC == red { hue = ((green - blue) / delta).truncatingRemainder(dividingBy: 6) }
            else if maxC == green { hue = (blue - red) / delta + 2 }
            else { hue = (red - green) / delta + 4 }
            hue *= 60
            if hue < 0 { hue += 360 }
            h = hue
        }
        let hInt = Int(h.rounded()) % 360
        let sInt = Int((s * 100).rounded())
        let lInt = Int((l * 100).rounded())
        if hasExplicitAlpha {
            return String(format: "hsla(%d, %d%%, %d%%, %.2f)", locale: Self.posixLocale, hInt, sInt, lInt, alpha)
        }
        return "hsl(\(hInt), \(sInt)%, \(lInt)%)"
    }

    public var cmykString: String {
        let k = 1 - max(red, max(green, blue))
        if k >= 1 - 1e-9 { return "cmyk(0%, 0%, 0%, 100%)" }
        let c = (1 - red - k) / (1 - k)
        let m = (1 - green - k) / (1 - k)
        let y = (1 - blue - k) / (1 - k)
        return "cmyk(\(Int((c * 100).rounded()))%, \(Int((m * 100).rounded()))%, \(Int((y * 100).rounded()))%, \(Int((k * 100).rounded()))%)"
    }

    public func formatted(_ format: ColorFormat) -> String {
        switch format {
        case .hex: hexString
        case .rgb: rgbString
        case .hsl: hslString
        case .cmyk: cmykString
        }
    }

    /// Computes WCAG 2.1 contrast after alpha-compositing over the given sRGB surface color,
    /// returning true when dark foreground text has higher contrast than white foreground text.
    public func prefersDarkForeground(overRed bgR: Double = 0.118, green bgG: Double = 0.118, blue bgB: Double = 0.133) -> Bool {
        let r = red * alpha + bgR * (1 - alpha)
        let g = green * alpha + bgG * (1 - alpha)
        let b = blue * alpha + bgB * (1 - alpha)
        let lum = Self.relativeLuminance(r: r, g: g, b: b)
        let contrastWithWhite = (1.0 + 0.05) / (lum + 0.05)
        let darkLum = Self.relativeLuminance(r: 0.067, g: 0.067, b: 0.078)
        let contrastWithDark = (lum + 0.05) / (darkLum + 0.05)
        return contrastWithDark >= contrastWithWhite
    }

    private static func relativeLuminance(r: Double, g: Double, b: Double) -> Double {
        func linear(_ c: Double) -> Double {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }
}
