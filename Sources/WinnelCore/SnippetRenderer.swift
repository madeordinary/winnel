import Foundation

public enum SnippetRenderError: Error, Equatable, Sendable {
    case outputTooLarge
    case clipboardUnavailable
    case clipboardBlockedByMarker
    case clipboardExcludedOrUnverified
    case clipboardPermissionDenied
    case clipboardPermissionRequired
    case clipboardChanged
    case missingPromptValue(String)
}

public struct SnippetRenderContext: Sendable {
    public var now: Date
    public var timeZone: TimeZone
    public var locale: Locale
    public var clipboardPlainText: String?
    public var promptValues: [String: String]
    public var maxOutputUTF8Bytes: Int

    public init(
        now: Date = Date(),
        timeZone: TimeZone = .current,
        locale: Locale = .current,
        clipboardPlainText: String? = nil,
        promptValues: [String: String] = [:],
        maxOutputUTF8Bytes: Int = SnippetRenderer.defaultMaxOutputUTF8Bytes
    ) {
        self.now = now
        self.timeZone = timeZone
        self.locale = locale
        self.clipboardPlainText = clipboardPlainText
        self.promptValues = promptValues
        self.maxOutputUTF8Bytes = maxOutputUTF8Bytes
    }
}

/// Deterministic, single-pass local template renderer for explicit-copy snippets.
/// Supports `{{date}}`, `{{time}}`, `{{datetime}}`, `{{clipboard}}`, and `{{prompt:Name}}`.
/// Both placeholder detection and rendering share one linear-time tokenizer so clipboard access,
/// prompt extraction, and rendering never disagree, substituted values are never re-scanned, and a
/// checked UTF-8 output byte budget is enforced before every append.
public enum SnippetRenderer {
    public static let defaultMaxOutputUTF8Bytes = 1 * 1024 * 1024
    public static let clipboardPlaceholder = "{{clipboard}}"
    public static let maxPromptNameUTF8Bytes = 64
    public static let maxDistinctPrompts = 16

    public enum Token: Equatable, Sendable {
        case literal(String)
        case date
        case time
        case datetime
        case clipboard
        case prompt(String)
    }

    private static func parsePromptToken(in template: String, startingAt start: String.Index) -> (name: String, endIndex: String.Index)? {
        let prefix = "{{prompt:"
        guard template[start...].hasPrefix(prefix) else { return nil }
        let nameStart = template.index(start, offsetBy: prefix.count)
        var scan = nameStart
        var bytesSeen = 0
        while scan < template.endIndex {
            let ch = template[scan]
            if ch == "}" {
                let next = template.index(after: scan)
                guard next < template.endIndex, template[next] == "}" else { return nil }
                let rawName = String(template[nameStart..<scan]).trimmingCharacters(in: .whitespaces)
                guard !rawName.isEmpty,
                      rawName.utf8.count <= maxPromptNameUTF8Bytes,
                      !rawName.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
                    return nil
                }
                return (rawName, template.index(after: next))
            }
            if ch == "{" || ch.isNewline { return nil }
            bytesSeen += ch.utf8.count
            if bytesSeen > maxPromptNameUTF8Bytes + 16 { return nil }
            scan = template.index(after: scan)
        }
        return nil
    }

    /// Linear-time O(n) single-pass tokenizer shared by placeholder detection and rendering.
    public static func tokenize(_ template: String) throws -> [Token] {
        var tokens: [Token] = []
        var literalStart = template.startIndex
        var cursor = template.startIndex
        var steps = 0
        var distinctPrompts: Set<String> = []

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
                } else if let prompt = parsePromptToken(in: template, startingAt: cursor) {
                    if distinctPrompts.contains(prompt.name) || distinctPrompts.count < maxDistinctPrompts {
                        distinctPrompts.insert(prompt.name)
                        flushLiteral(upTo: cursor)
                        tokens.append(.prompt(prompt.name))
                        cursor = prompt.endIndex
                        literalStart = cursor
                        continue
                    }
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

    /// Ordered unique `{{prompt:Name}}` argument names extracted by the shared tokenizer.
    public static func promptNames(in template: String) -> [String] {
        guard let tokens = try? tokenize(template) else { return [] }
        return promptNames(in: tokens)
    }

    public static func promptNames(in tokens: [Token]) -> [String] {
        var seen: Set<String> = []
        var names: [String] = []
        for token in tokens {
            if case .prompt(let name) = token, seen.insert(name).inserted {
                names.append(name)
            }
        }
        return names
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
            case .prompt(let name):
                guard let value = context.promptValues[name] else {
                    throw SnippetRenderError.missingPromptValue(name)
                }
                try appendChecked(value)
            }
        }
        return output
    }
}
