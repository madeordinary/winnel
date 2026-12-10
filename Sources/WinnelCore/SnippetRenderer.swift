import Foundation

public enum SnippetRenderError: Error, Equatable, Sendable {
    case outputTooLarge
    case clipboardUnavailable
    case clipboardBlockedByMarker
    case clipboardExcludedOrUnverified
    case clipboardPermissionDenied
    case clipboardPermissionRequired
    case clipboardChanged
}

public struct SnippetRenderContext: Sendable {
    public var now: Date
    public var timeZone: TimeZone
    public var locale: Locale
    public var clipboardPlainText: String?
    public var maxOutputUTF8Bytes: Int

    public init(
        now: Date = Date(),
        timeZone: TimeZone = .current,
        locale: Locale = .current,
        clipboardPlainText: String? = nil,
        maxOutputUTF8Bytes: Int = SnippetRenderer.defaultMaxOutputUTF8Bytes
    ) {
        self.now = now
        self.timeZone = timeZone
        self.locale = locale
        self.clipboardPlainText = clipboardPlainText
        self.maxOutputUTF8Bytes = maxOutputUTF8Bytes
    }
}

/// Deterministic, single-pass local template renderer for explicit-copy snippets.
/// Supports `{{date}}`, `{{time}}`, `{{datetime}}`, and `{{clipboard}}`.
/// Both placeholder detection and rendering share one linear-time tokenizer so clipboard access
/// decisions and rendering never disagree, substituted values are never re-scanned, and a checked
/// UTF-8 output byte budget is enforced before every append.
public enum SnippetRenderer {
    public static let defaultMaxOutputUTF8Bytes = 1 * 1024 * 1024
    public static let clipboardPlaceholder = "{{clipboard}}"

    public enum Token: Equatable, Sendable {
        case literal(String)
        case date
        case time
        case datetime
        case clipboard
    }

    /// Linear-time O(n) single-pass tokenizer shared by placeholder detection and rendering.
    public static func tokenize(_ template: String) throws -> [Token] {
        var tokens: [Token] = []
        var literalStart = template.startIndex
        var cursor = template.startIndex
        var steps = 0

        func flushLiteral(upTo end: String.Index) {
            if literalStart < end {
                tokens.append(.literal(String(template[literalStart..<end])))
            }
        }

        while cursor < template.endIndex {
            steps += 1
            if steps % 4096 == 0 { try Task.checkCancellation() }
            if template[cursor] == "{" {
                let tail = template[cursor...]
                if tail.hasPrefix("{{date}}") {
                    flushLiteral(upTo: cursor)
                    tokens.append(.date)
                    cursor = template.index(cursor, offsetBy: 8)
                    literalStart = cursor
                    continue
                } else if tail.hasPrefix("{{time}}") {
                    flushLiteral(upTo: cursor)
                    tokens.append(.time)
                    cursor = template.index(cursor, offsetBy: 8)
                    literalStart = cursor
                    continue
                } else if tail.hasPrefix("{{datetime}}") {
                    flushLiteral(upTo: cursor)
                    tokens.append(.datetime)
                    cursor = template.index(cursor, offsetBy: 12)
                    literalStart = cursor
                    continue
                } else if tail.hasPrefix("{{clipboard}}") {
                    flushLiteral(upTo: cursor)
                    tokens.append(.clipboard)
                    cursor = template.index(cursor, offsetBy: 13)
                    literalStart = cursor
                    continue
                }
            }
            cursor = template.index(after: cursor)
        }
        flushLiteral(upTo: template.endIndex)
        return tokens
    }

    /// Exact pre-check using the shared tokenizer so snippets that do not emit a `.clipboard`
    /// token never touch NSPasteboard.
    public static func containsClipboardPlaceholder(_ template: String) -> Bool {
        (try? tokenize(template).contains(.clipboard)) ?? false
    }

    public static func render(_ template: String, context: SnippetRenderContext) throws -> String {
        let tokens = try tokenize(template)
        return try render(tokens: tokens, context: context)
    }

    public static func render(tokens: [Token], context: SnippetRenderContext) throws -> String {
        let budget = max(0, context.maxOutputUTF8Bytes)
        var output = ""
        var usedBytes = 0

        func appendChecked(_ piece: String) throws {
            let pieceBytes = piece.utf8.count
            guard pieceBytes <= budget - usedBytes else {
                throw SnippetRenderError.outputTooLarge
            }
            output.append(piece)
            usedBytes += pieceBytes
        }

        var cachedDate: String?
        var cachedTime: String?
        var cachedDateTime: String?

        func formattedDate() -> String {
            if let cachedDate { return cachedDate }
            let formatter = DateFormatter()
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = context.timeZone
            formatter.dateFormat = "yyyy-MM-dd"
            let value = formatter.string(from: context.now)
            cachedDate = value
            return value
        }

        func formattedTime() -> String {
            if let cachedTime { return cachedTime }
            let formatter = DateFormatter()
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = context.timeZone
            formatter.dateFormat = "HH:mm"
            let value = formatter.string(from: context.now)
            cachedTime = value
            return value
        }

        func formattedDateTime() -> String {
            if let cachedDateTime { return cachedDateTime }
            let value = "\(formattedDate()) \(formattedTime())"
            cachedDateTime = value
            return value
        }

        for token in tokens {
            try Task.checkCancellation()
            switch token {
            case .literal(let piece):
                try appendChecked(piece)
            case .date:
                try appendChecked(formattedDate())
            case .time:
                try appendChecked(formattedTime())
            case .datetime:
                try appendChecked(formattedDateTime())
            case .clipboard:
                guard let clip = context.clipboardPlainText else {
                    throw SnippetRenderError.clipboardUnavailable
                }
                try appendChecked(clip)
            }
        }
        return output
    }
}
