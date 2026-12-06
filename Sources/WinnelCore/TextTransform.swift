import Foundation

/// Deterministic, non-destructive plain-text transforms applied on copy. Stored originals remain untouched.
public enum TextTransform: String, CaseIterable, Sendable {
    case uppercase
    case lowercase
    case titleCase
    case trimWhitespace

    public func apply(_ text: String) -> String {
        switch self {
        case .uppercase:
            return text.uppercased()
        case .lowercase:
            return text.lowercased()
        case .titleCase:
            return text.capitalized
        case .trimWhitespace:
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
