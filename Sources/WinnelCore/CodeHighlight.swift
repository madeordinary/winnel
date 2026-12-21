import Foundation

public enum CodeLanguage: String, CaseIterable, Codable, Sendable {
    case swift
    case json
    case javascript
    case typescript
    case python
    case shell
    case sql
    case html
    case css
    case markdown
    case plain

    public var fenceTag: String {
        switch self {
        case .swift: return "swift"
        case .json: return "json"
        case .javascript: return "javascript"
        case .typescript: return "typescript"
        case .python: return "python"
        case .shell: return "bash"
        case .sql: return "sql"
        case .html: return "html"
        case .css: return "css"
        case .markdown: return "markdown"
        case .plain: return ""
        }
    }

    public var displayName: String {
        switch self {
        case .swift: return "Swift"
        case .json: return "JSON"
        case .javascript: return "JavaScript"
        case .typescript: return "TypeScript"
        case .python: return "Python"
        case .shell: return "Shell"
        case .sql: return "SQL"
        case .html: return "HTML / XML"
        case .css: return "CSS"
        case .markdown: return "Markdown"
        case .plain: return "Plain Text"
        }
    }

    /// Strict total-order tie-break rank (lower rank wins when scores tie), placing TypeScript
    /// immediately before JavaScript so 3+ way ties are deterministic regardless of Dictionary hash seed.
    public var tieBreakRank: Int {
        switch self {
        case .typescript: return 0
        case .javascript: return 1
        case .swift: return 2
        case .python: return 3
        case .sql: return 4
        case .shell: return 5
        case .json: return 6
        case .html: return 7
        case .css: return 8
        case .markdown: return 9
        case .plain: return 10
        }
    }
}

public enum CodeTokenKind: String, Equatable, Sendable {
    case plain
    case keyword
    case string
    case number
    case comment
    case typeName
    case property
    case punctuation
    case tag
    case attribute
}

public struct CodeToken: Equatable, Sendable {
    public let range: Range<String.Index>
    public let kind: CodeTokenKind

    public init(range: Range<String.Index>, kind: CodeTokenKind) {
        self.range = range
        self.kind = kind
    }
}

public struct CodeHighlightResult: Equatable, Sendable {
    public let language: CodeLanguage
    public let displayText: String
    public let tokens: [CodeToken]
    public let isTruncated: Bool
    public let isLikelyCode: Bool

    public init(
        language: CodeLanguage,
        displayText: String,
        tokens: [CodeToken],
        isTruncated: Bool,
        isLikelyCode: Bool
    ) {
        self.language = language
        self.displayText = displayText
        self.tokens = tokens
        self.isTruncated = isTruncated
        self.isLikelyCode = isLikelyCode
    }
}

/// Zero-WebKit, zero-regex, single-pass forward-only bounded lexical syntax highlighter.
///
/// Guarantees:
/// - Applies `DisplayTextSanitizer.boundedEscaped` BEFORE tokenizing so the 32 KiB limit holds
///   *after* bidi/zero-width control expansion.
/// - Strictly forward-only O(N) scanning with zero backtracking and a hard `maxTokens = 4_096` cap
///   (any remaining tail is emitted as a single `.plain` span).
/// - Adaptive Markdown code-block fencing scans the full untouched payload for the longest
///   contiguous backtick run so embedded triple backticks never break the fence.
public enum CodeHighlighter {
    public static let maxDisplayUTF8Bytes = 32_768
    public static let maxTokens = 4_096
    private static let detectionSampleBytes = 8_192

    /// Produces a Markdown fenced code block using the full text and an adaptive fence length
    /// strictly longer than any contiguous backtick run contained inside `fullText`.
    public static func markdownCodeBlock(for fullText: String, language override: CodeLanguage? = nil) -> String {
        let lang = override ?? detectLanguage(for: fullText)
        var maxRun = 0
        var currentRun = 0
        for byte in fullText.utf8 {
            if byte == 0x60 { // '`'
                currentRun += 1
                if currentRun > maxRun { maxRun = currentRun }
            } else if currentRun > 0 {
                currentRun = 0
            }
        }
        let fence = String(repeating: "`", count: max(3, maxRun + 1))
        let tag = lang.fenceTag
        let endsWithLineBreak = fullText.unicodeScalars.last == "\n" || fullText.unicodeScalars.last == "\r"
        let needsTrailingNewline = !fullText.isEmpty && !endsWithLineBreak
        if needsTrailingNewline {
            return "\(fence)\(tag)\n\(fullText)\n\(fence)"
        }
        return "\(fence)\(tag)\n\(fullText)\(fence)"
    }

    /// Deterministically detects the likely programming/markup language from a bounded prefix.
    /// Returns `.plain` for ordinary prose so normal notes aren't noisily syntax-colored.
    public static func detectLanguage(for rawText: String) -> CodeLanguage {
        let sample = utf8Prefix(rawText, maxBytes: detectionSampleBytes)
        let trimmed = sample.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .plain }

        // 1. JSON object or array
        if (trimmed.hasPrefix("{") && (trimmed.hasSuffix("}") || trimmed.contains("\":")))
            || (trimmed.hasPrefix("[") && (trimmed.hasSuffix("]") || trimmed.contains("\":"))) {
            if trimmed.utf8.count <= detectionSampleBytes,
               let data = trimmed.data(using: .utf8),
               (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil,
               trimmed.first == "{" || trimmed.first == "[" {
                return .json
            }
            if trimmed.contains("\":") && (trimmed.contains("{") || trimmed.contains("[")) {
                return .json
            }
        }

        // 2. HTML / XML
        if SafeHTMLPreview.looksLikeHTML(trimmed) {
            return .html
        }

        // 3. Shebang / Shell
        if trimmed.hasPrefix("#!/") || trimmed.hasPrefix("#! /") {
            let firstLine = trimmed.split(whereSeparator: \.isNewline).first.map(String.init)?.lowercased() ?? ""
            if firstLine.contains("python") { return .python }
            if firstLine.contains("node") || firstLine.contains("deno") || firstLine.contains("bun") { return .javascript }
            if firstLine.contains("swift") { return .swift }
            return .shell
        }

        let lines = trimmed.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).prefix(40)
        var scores: [CodeLanguage: Int] = [:]
        func bump(_ lang: CodeLanguage, _ points: Int) { scores[lang, default: 0] += points }

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            // Swift signals
            if line.hasPrefix("import Foundation") || line.hasPrefix("import SwiftUI") || line.hasPrefix("import AppKit") || line.hasPrefix("import UIKit") { bump(.swift, 5) }
            if line.contains("func ") && (line.contains("->") || line.contains("{")) { bump(.swift, 3) }
            if line.hasPrefix("struct ") || line.hasPrefix("public struct ") || line.hasPrefix("enum ") || line.hasPrefix("actor ") || line.hasPrefix("protocol ") || line.hasPrefix("guard let ") || line.hasPrefix("@MainActor") || line.hasPrefix("@Published") || line.hasPrefix("@State") { bump(.swift, 3) }
            if line.contains("if let ") || line.contains("guard ") { bump(.swift, 2) }

            // TypeScript / JavaScript signals
            if line.hasPrefix("interface ") || line.hasPrefix("export interface ") || line.hasPrefix("type ") && line.contains(" = ") { bump(.typescript, 4) }
            if line.contains(": string") || line.contains(": number") || line.contains(": boolean") || line.contains("readonly ") { bump(.typescript, 3) }
            if line.hasPrefix("const ") || line.hasPrefix("export const ") || line.hasPrefix("export function ") || line.hasPrefix("export default ") || line.hasPrefix("function ") || line.contains("=> {") || line.contains("console.log(") {
                bump(.javascript, 3)
                bump(.typescript, 2)
            }
            if line.hasPrefix("import ") && line.contains(" from ") {
                bump(.javascript, 3)
                bump(.typescript, 3)
            }

            // Python signals
            if line.hasPrefix("def ") && line.hasSuffix(":") { bump(.python, 4) }
            if line.hasPrefix("class ") && line.hasSuffix(":") { bump(.python, 3) }
            if (line.hasPrefix("from ") && line.contains(" import ")) || line.hasPrefix("elif ") || line.contains("self.") || line.contains("__init__") { bump(.python, 3) }
            if line.hasPrefix("if __name__") { bump(.python, 5) }

            // SQL signals
            let upper = line.uppercased()
            if upper.hasPrefix("SELECT ") || upper.hasPrefix("INSERT INTO ") || upper.hasPrefix("UPDATE ") && upper.contains(" SET ") || upper.hasPrefix("DELETE FROM ") || upper.hasPrefix("CREATE TABLE ") || upper.hasPrefix("ALTER TABLE ") || upper.hasPrefix("WITH ") && upper.contains(" AS (") {
                bump(.sql, 4)
            }
            if upper.contains(" FROM ") || upper.contains(" WHERE ") || upper.contains(" INNER JOIN ") || upper.contains(" LEFT JOIN ") || upper.contains(" GROUP BY ") || upper.contains(" ORDER BY ") {
                bump(.sql, 2)
            }

            // Shell signals
            if line.hasPrefix("export ") && line.contains("=") { bump(.shell, 3) }
            if line.hasPrefix("set -euo pipefail") || line.hasPrefix("set -e") { bump(.shell, 5) }
            if line.hasPrefix("curl ") || line.hasPrefix("git ") || line.hasPrefix("brew ") || line.hasPrefix("docker ") || line.hasPrefix("xcrun ") || line.hasPrefix("swift ") || line.hasPrefix("npm ") || line.hasPrefix("bash ") {
                if lines.count == 1 || line.contains(" | ") || line.contains(" && ") || line.contains(" --") || line.contains("$") {
                    bump(.shell, 3)
                }
            }
            if line.hasPrefix("if [ ") || line.hasPrefix("for ") && line.contains("; do") || line == "fi" || line == "done" { bump(.shell, 3) }

            // CSS signals
            if (line.hasPrefix(".") || line.hasPrefix("#") || line.hasPrefix("@media") || line.hasPrefix(":root")) && line.hasSuffix("{") { bump(.css, 3) }
            if line.contains("display:") || line.contains("background-color:") || line.contains("font-size:") || line.contains("border-radius:") || line.contains("flex-direction:") { bump(.css, 3) }

            // Markdown signals
            if line.hasPrefix("```") || line.hasPrefix("# ") || line.hasPrefix("## ") || line.hasPrefix("### ") { bump(.markdown, 2) }
            if line.contains("](") && line.contains("[") { bump(.markdown, 2) }
        }

        if let best = scores.max(by: { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            // Strict total-order tie-breaker (lower `tieBreakRank` wins, preferring TypeScript over JavaScript).
            return lhs.key.tieBreakRank > rhs.key.tieBreakRank
        }), best.value >= 3 {
            return best.key
        }
        return .plain
    }

    /// Sanitizes, bounds to `maxDisplayUTF8Bytes` *after* control expansion, detects language (unless overridden),
    /// and tokenizes in a single forward pass capped at `maxTokens`.
    public static func highlight(_ rawText: String, language override: CodeLanguage? = nil) -> CodeHighlightResult {
        let detected = override ?? detectLanguage(for: rawText)
        let bounded = DisplayTextSanitizer.boundedEscaped(rawText, maxUTF8Bytes: maxDisplayUTF8Bytes)
        let text = bounded.text
        let likelyCode = detected != .plain
        guard !text.isEmpty else {
            return CodeHighlightResult(language: detected, displayText: "", tokens: [], isTruncated: bounded.isTruncated, isLikelyCode: likelyCode)
        }
        guard detected != .plain else {
            return CodeHighlightResult(
                language: .plain,
                displayText: text,
                tokens: [CodeToken(range: text.startIndex..<text.endIndex, kind: .plain)],
                isTruncated: bounded.isTruncated,
                isLikelyCode: false
            )
        }

        let tokens: [CodeToken]
        switch detected {
        case .html:
            tokens = tokenizeHTML(text)
        case .markdown:
            tokens = tokenizeMarkdown(text)
        case .css:
            tokens = tokenizeCSS(text)
        default:
            tokens = tokenizeCode(text, language: detected)
        }
        return CodeHighlightResult(
            language: detected,
            displayText: text,
            tokens: tokens,
            isTruncated: bounded.isTruncated,
            isLikelyCode: true
        )
    }

    // MARK: - Single-Pass Forward-Only Tokenizers

    private static func appendToken(
        _ tokens: inout [CodeToken],
        range: Range<String.Index>,
        kind: CodeTokenKind,
        in text: String
    ) -> Bool {
        guard range.lowerBound < range.upperBound else { return true }
        if tokens.count >= maxTokens - 1 {
            // Merge the rest of the text into one final `.plain` span so total tokens never exceed `maxTokens`.
            let start = tokens.last?.range.upperBound ?? text.startIndex
            if start < text.endIndex {
                tokens.append(CodeToken(range: start..<text.endIndex, kind: .plain))
            }
            return false
        }
        if let last = tokens.last, last.kind == kind, last.range.upperBound == range.lowerBound {
            tokens[tokens.count - 1] = CodeToken(range: last.range.lowerBound..<range.upperBound, kind: kind)
        } else {
            tokens.append(CodeToken(range: range, kind: kind))
        }
        return true
    }

    private static func tokenizeCode(_ text: String, language: CodeLanguage) -> [CodeToken] {
        var tokens: [CodeToken] = []
        tokens.reserveCapacity(min(256, maxTokens))
        let keywords = keywordSet(for: language)
        let supportsHashComment = language == .python || language == .shell
        let supportsSlashComment = language == .swift || language == .javascript || language == .typescript
        let supportsDashComment = language == .sql
        let supportsBacktickString = language == .javascript || language == .typescript || language == .shell
        let supportsSingleQuoteString = language != .json

        var i = text.startIndex
        let end = text.endIndex

        while i < end {
            let ch = text[i]
            let next = text.index(after: i)

            // 1. Line comments
            if (supportsSlashComment && ch == "/" && next < end && text[next] == "/")
                || (supportsHashComment && ch == "#")
                || (supportsDashComment && ch == "-" && next < end && text[next] == "-") {
                var j = next
                while j < end && !text[j].isNewline { j = text.index(after: j) }
                guard appendToken(&tokens, range: i..<j, kind: .comment, in: text) else { break }
                i = j
                continue
            }

            // 2. Block comments /* ... */
            if (supportsSlashComment || language == .sql) && ch == "/" && next < end && text[next] == "*" {
                var j = text.index(after: next)
                while j < end {
                    if text[j] == "*" {
                        let afterStar = text.index(after: j)
                        if afterStar < end && text[afterStar] == "/" {
                            j = text.index(after: afterStar)
                            break
                        }
                    }
                    j = text.index(after: j)
                }
                guard appendToken(&tokens, range: i..<j, kind: .comment, in: text) else { break }
                i = j
                continue
            }

            // 3. Quoted strings
            if ch == "\"" || (supportsSingleQuoteString && ch == "'") || (supportsBacktickString && ch == "`") {
                let quote = ch
                var j = next
                var escaped = false
                while j < end {
                    let c = text[j]
                    j = text.index(after: j)
                    if escaped {
                        escaped = false
                    } else if c == "\\" {
                        escaped = true
                    } else if c == quote {
                        break
                    } else if c.isNewline && quote != "`" {
                        break
                    }
                }
                // JSON property key detection: string immediately followed by optional spaces and ':'
                var kind: CodeTokenKind = .string
                if language == .json {
                    var look = j
                    while look < end && (text[look] == " " || text[look] == "\t") {
                        look = text.index(after: look)
                    }
                    if look < end && text[look] == ":" {
                        kind = .property
                    }
                }
                guard appendToken(&tokens, range: i..<j, kind: kind, in: text) else { break }
                i = j
                continue
            }

            // 4. Numbers
            if isASCIIDigit(ch) {
                var j = next
                while j < end && (isASCIIDigit(text[j]) || text[j] == "." || text[j] == "_" || text[j] == "x" || text[j] == "X" || isASCIIHexLetter(text[j])) {
                    j = text.index(after: j)
                }
                guard appendToken(&tokens, range: i..<j, kind: .number, in: text) else { break }
                i = j
                continue
            }

            // 5. Identifiers / Keywords / Type names / Attributes (@...)
            if isIdentStart(ch) || (ch == "@" && (language == .swift || language == .python || language == .typescript)) || (ch == "$" && language == .shell) {
                var j = next
                while j < end && isIdentContinue(text[j]) {
                    j = text.index(after: j)
                }
                let word = String(text[i..<j])
                let kind: CodeTokenKind
                if ch == "@" {
                    kind = .attribute
                } else if ch == "$" {
                    kind = .property
                } else if language == .sql {
                    kind = keywords.contains(word.uppercased()) ? .keyword : .plain
                } else if keywords.contains(word) {
                    kind = .keyword
                } else if let firstScalar = word.unicodeScalars.first, firstScalar.value >= 0x41 && firstScalar.value <= 0x5A,
                          word.count > 1, language != .json {
                    kind = .typeName
                } else {
                    kind = .plain
                }
                guard appendToken(&tokens, range: i..<j, kind: kind, in: text) else { break }
                i = j
                continue
            }

            // 6. Plain / punctuation run
            var j = next
            while j < end {
                let c = text[j]
                if c == "\"" || c == "'" || c == "`" || c == "/" || c == "#" || c == "-" || c == "@" || c == "$" || isASCIIDigit(c) || isIdentStart(c) {
                    break
                }
                j = text.index(after: j)
            }
            guard appendToken(&tokens, range: i..<j, kind: .plain, in: text) else { break }
            i = j
        }
        return tokens
    }

    private static func tokenizeHTML(_ text: String) -> [CodeToken] {
        var tokens: [CodeToken] = []
        tokens.reserveCapacity(min(256, maxTokens))
        var i = text.startIndex
        let end = text.endIndex

        func leadingScalar(_ c: Character) -> Unicode.Scalar? { c.unicodeScalars.first }
        func advanceASCIIScalars(_ ascii: String, from start: String.Index) -> (index: String.Index, consumedCombiningSuffix: Bool)? {
            let scalars = text.unicodeScalars
            var sIdx = start
            for expected in ascii.unicodeScalars {
                guard sIdx < scalars.endIndex, scalars[sIdx] == expected else { return nil }
                sIdx = scalars.index(after: sIdx)
            }
            if sIdx < text.endIndex {
                let charRange = text.rangeOfComposedCharacterSequence(at: sIdx)
                if charRange.lowerBound < sIdx { return (charRange.upperBound, true) }
            }
            return (sIdx, false)
        }

        while i < end {
            if leadingScalar(text[i]) == "<" {
                // HTML comment <!-- ... --> (including HTML5 abrupt-closing empty comments <!--> and <!--->)
                // Shares scalar-level delimiter handling with `SafeHTMLPreview` so combining marks
                // attached to `<!--` or `>` cannot cause HTML source highlighting to diverge.
                if let openMatch = advanceASCIIScalars("<!--", from: i) {
                    let afterOpen = openMatch.index
                    var j: String.Index
                    if !openMatch.consumedCombiningSuffix && afterOpen < end && leadingScalar(text[afterOpen]) == ">" {
                        j = text.index(after: afterOpen)
                    } else if !openMatch.consumedCombiningSuffix,
                              let dashMatch = advanceASCIIScalars("-", from: afterOpen),
                              !dashMatch.consumedCombiningSuffix,
                              dashMatch.index < end && leadingScalar(text[dashMatch.index]) == ">" {
                        j = text.index(after: dashMatch.index)
                    } else {
                        j = afterOpen
                        while j < end {
                            if let closeMatch = advanceASCIIScalars("--", from: j),
                               !closeMatch.consumedCombiningSuffix,
                               closeMatch.index < end && leadingScalar(text[closeMatch.index]) == ">" {
                                j = text.index(after: closeMatch.index)
                                break
                            }
                            j = text.index(after: j)
                        }
                    }
                    guard appendToken(&tokens, range: i..<j, kind: .comment, in: text) else { break }
                    i = j
                    continue
                }
                // Tag start `<`, `</`, or `<!` — match SafeHTMLPreview's tag-name rules so ordinary
                // `<` comparisons (e.g. `1 < 2`, `x<y+1`) stay plain text rather than swallowing attributes.
                func isHTMLTagStartAlpha(_ ch: Character) -> Bool {
                    guard let sc = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
                    return (sc.value >= 0x41 && sc.value <= 0x5A) || (sc.value >= 0x61 && sc.value <= 0x7A)
                }
                func isHTMLTagNameChar(_ ch: Character) -> Bool {
                    guard let sc = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
                    let v = sc.value
                    return (v >= 0x41 && v <= 0x5A)
                        || (v >= 0x61 && v <= 0x7A)
                        || (v >= 0x30 && v <= 0x39)
                        || v == 0x2D || v == 0x5F || v == 0x3A
                }
                func isHTMLTagTerminator(_ ch: Character) -> Bool {
                    guard let sc = ch.unicodeScalars.first else { return false }
                    return sc == ">" || sc == "/"
                        || sc.value == 0x09 || sc.value == 0x0A || sc.value == 0x0C || sc.value == 0x0D || sc.value == 0x20
                }
                var j = text.index(after: i)
                var isDeclaration = false
                if j < end && text[j] == "!" {
                    isDeclaration = true
                    j = text.index(after: j)
                } else {
                    if j < end && text[j] == "/" {
                        j = text.index(after: j)
                    }
                    guard j < end && isHTMLTagStartAlpha(text[j]) else {
                        let next = text.index(after: i)
                        guard appendToken(&tokens, range: i..<next, kind: .plain, in: text) else { break }
                        i = next
                        continue
                    }
                }
                while j < end && isHTMLTagNameChar(text[j]) {
                    j = text.index(after: j)
                }
                if !isDeclaration && j < end && !isHTMLTagTerminator(text[j]) {
                    let next = text.index(after: i)
                    guard appendToken(&tokens, range: i..<next, kind: .plain, in: text) else { break }
                    i = next
                    continue
                }
                guard appendToken(&tokens, range: i..<j, kind: .tag, in: text) else { break }
                i = j
                // Inside tag attributes until `>` — quotes only start a string value right after
                // `=` (+ optional HTML5 ASCII whitespace) and may span multiple lines per HTML5,
                // keeping SafeHTMLPreview and source highlighting aligned on multiline attributes.
                var expectingAttrValue = false
                while i < end && leadingScalar(text[i]) != ">" {
                    let c = text[i]
                    let s = leadingScalar(c)
                    if expectingAttrValue && (s == "\"" || s == "'") {
                        expectingAttrValue = false
                        var q = text.index(after: i)
                        while q < end && leadingScalar(text[q]) != s { q = text.index(after: q) }
                        if q < end && leadingScalar(text[q]) == s { q = text.index(after: q) }
                        guard appendToken(&tokens, range: i..<q, kind: .string, in: text) else { return tokens }
                        i = q
                    } else if isIdentStart(c) {
                        expectingAttrValue = false
                        var a = text.index(after: i)
                        while a < end && (isIdentContinue(text[a]) || text[a] == "-" || text[a] == ":") { a = text.index(after: a) }
                        guard appendToken(&tokens, range: i..<a, kind: .attribute, in: text) else { return tokens }
                        i = a
                    } else {
                        if s == "=" {
                            expectingAttrValue = true
                        } else if let sv = s, (sv.value == 0x09 || sv.value == 0x0A || sv.value == 0x0C || sv.value == 0x0D || sv.value == 0x20) {
                            // Keep `expectingAttrValue` intact across HTML5 ASCII whitespace after `=`.
                        } else {
                            expectingAttrValue = false
                        }
                        let next = text.index(after: i)
                        guard appendToken(&tokens, range: i..<next, kind: .punctuation, in: text) else { return tokens }
                        i = next
                    }
                }
                if i < end && leadingScalar(text[i]) == ">" {
                    let next = text.index(after: i)
                    guard appendToken(&tokens, range: i..<next, kind: .tag, in: text) else { break }
                    i = next
                }
            } else {
                var j = text.index(after: i)
                while j < end && leadingScalar(text[j]) != "<" { j = text.index(after: j) }
                guard appendToken(&tokens, range: i..<j, kind: .plain, in: text) else { break }
                i = j
            }
        }
        return tokens
    }

    private static func tokenizeCSS(_ text: String) -> [CodeToken] {
        var tokens: [CodeToken] = []
        var i = text.startIndex
        let end = text.endIndex
        var inBlock = false

        while i < end {
            let c = text[i]
            let next = text.index(after: i)
            if c == "/" && next < end && text[next] == "*" {
                var j = text.index(after: next)
                while j < end {
                    if text[j] == "*" {
                        let after = text.index(after: j)
                        if after < end && text[after] == "/" { j = text.index(after: after); break }
                    }
                    j = text.index(after: j)
                }
                guard appendToken(&tokens, range: i..<j, kind: .comment, in: text) else { break }
                i = j
                continue
            }
            if c == "{" { inBlock = true; guard appendToken(&tokens, range: i..<next, kind: .punctuation, in: text) else { break }; i = next; continue }
            if c == "}" { inBlock = false; guard appendToken(&tokens, range: i..<next, kind: .punctuation, in: text) else { break }; i = next; continue }
            if c == "\"" || c == "'" {
                var j = next
                while j < end && text[j] != c && !text[j].isNewline { j = text.index(after: j) }
                if j < end && text[j] == c { j = text.index(after: j) }
                guard appendToken(&tokens, range: i..<j, kind: .string, in: text) else { break }
                i = j
                continue
            }
            if isASCIIDigit(c) {
                var j = next
                while j < end && (isASCIIDigit(text[j]) || text[j] == "." || isIdentStart(text[j]) || text[j] == "%") { j = text.index(after: j) }
                guard appendToken(&tokens, range: i..<j, kind: .number, in: text) else { break }
                i = j
                continue
            }
            if isIdentStart(c) || c == "-" || c == "@" || c == "." || c == "#" {
                var j = next
                while j < end && (isIdentContinue(text[j]) || text[j] == "-") { j = text.index(after: j) }
                let kind: CodeTokenKind
                if c == "@" { kind = .keyword }
                else if !inBlock { kind = .tag }
                else {
                    var look = j
                    while look < end && (text[look] == " " || text[look] == "\t") { look = text.index(after: look) }
                    kind = (look < end && text[look] == ":") ? .property : .plain
                }
                guard appendToken(&tokens, range: i..<j, kind: kind, in: text) else { break }
                i = j
                continue
            }
            guard appendToken(&tokens, range: i..<next, kind: .plain, in: text) else { break }
            i = next
        }
        return tokens
    }

    private static func tokenizeMarkdown(_ text: String) -> [CodeToken] {
        var tokens: [CodeToken] = []
        var i = text.startIndex
        let end = text.endIndex
        var openFenceLength: Int? = nil

        while i < end {
            var lineEnd = i
            while lineEnd < end && !text[lineEnd].isNewline { lineEnd = text.index(after: lineEnd) }
            let nextLine = lineEnd < end ? text.index(after: lineEnd) : end
            let line = text[i..<lineEnd]
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            var backtickCount = 0
            var afterTicks = trimmed.startIndex
            while afterTicks < trimmed.endIndex && trimmed[afterTicks] == "`" {
                backtickCount += 1
                afterTicks = trimmed.index(after: afterTicks)
            }
            if let openLen = openFenceLength {
                let trailingIsOnlyWhitespace = trimmed[afterTicks...].allSatisfy { $0 == " " || $0 == "\t" }
                if backtickCount >= openLen && trailingIsOnlyWhitespace {
                    openFenceLength = nil
                    guard appendToken(&tokens, range: i..<nextLine, kind: .comment, in: text) else { break }
                } else {
                    guard appendToken(&tokens, range: i..<nextLine, kind: .string, in: text) else { break }
                }
            } else if backtickCount >= 3 {
                openFenceLength = backtickCount
                guard appendToken(&tokens, range: i..<nextLine, kind: .comment, in: text) else { break }
            } else if trimmed.hasPrefix("#") {
                guard appendToken(&tokens, range: i..<nextLine, kind: .keyword, in: text) else { break }
            } else if trimmed.hasPrefix(">") {
                guard appendToken(&tokens, range: i..<nextLine, kind: .comment, in: text) else { break }
            } else {
                guard appendToken(&tokens, range: i..<nextLine, kind: .plain, in: text) else { break }
            }
            i = nextLine
        }
        return tokens
    }

    private static func keywordSet(for language: CodeLanguage) -> Set<String> {
        switch language {
        case .swift:
            return ["actor", "as", "async", "await", "break", "case", "catch", "class", "continue", "default", "defer", "do", "else", "enum", "extension", "false", "fileprivate", "for", "func", "guard", "if", "import", "in", "init", "inout", "internal", "is", "let", "mutating", "nil", "nonisolated", "open", "override", "private", "protocol", "public", "repeat", "rethrows", "return", "self", "Self", "some", "static", "struct", "super", "switch", "throw", "throws", "true", "try", "typealias", "var", "where", "while"]
        case .json:
            return ["true", "false", "null"]
        case .javascript, .typescript:
            return ["as", "async", "await", "boolean", "break", "case", "catch", "class", "const", "continue", "default", "delete", "do", "else", "enum", "export", "extends", "false", "finally", "for", "from", "function", "if", "implements", "import", "in", "instanceof", "interface", "keyof", "let", "new", "null", "number", "of", "private", "protected", "public", "readonly", "return", "static", "string", "super", "switch", "this", "throw", "true", "try", "type", "typeof", "undefined", "unknown", "var", "void", "while", "yield"]
        case .python:
            return ["and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else", "except", "False", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "None", "nonlocal", "not", "or", "pass", "raise", "return", "True", "try", "while", "with", "yield"]
        case .shell:
            return ["case", "do", "done", "elif", "else", "esac", "export", "fi", "for", "function", "if", "in", "local", "readonly", "return", "set", "shift", "then", "trap", "unset", "until", "while"]
        case .sql:
            return ["ADD", "ALL", "ALTER", "AND", "AS", "ASC", "BETWEEN", "BY", "CASE", "CREATE", "DELETE", "DESC", "DISTINCT", "DROP", "ELSE", "END", "EXISTS", "FALSE", "FROM", "FULL", "GROUP", "HAVING", "IN", "INDEX", "INNER", "INSERT", "INTO", "IS", "JOIN", "LEFT", "LIKE", "LIMIT", "NOT", "NULL", "OFFSET", "ON", "OR", "ORDER", "OUTER", "PRIMARY", "RIGHT", "SELECT", "SET", "TABLE", "THEN", "TRUE", "UNION", "UNIQUE", "UPDATE", "VALUES", "VIEW", "WHEN", "WHERE", "WITH"]
        case .html, .css, .markdown, .plain:
            return []
        }
    }

    private static func isASCIIDigit(_ c: Character) -> Bool {
        guard let scalar = c.unicodeScalars.first, c.unicodeScalars.count == 1 else { return false }
        return scalar.value >= 0x30 && scalar.value <= 0x39
    }

    private static func isASCIIHexLetter(_ c: Character) -> Bool {
        guard let scalar = c.unicodeScalars.first, c.unicodeScalars.count == 1 else { return false }
        return (scalar.value >= 0x41 && scalar.value <= 0x46) || (scalar.value >= 0x61 && scalar.value <= 0x66)
    }

    private static func isIdentStart(_ c: Character) -> Bool {
        guard let scalar = c.unicodeScalars.first, c.unicodeScalars.count == 1 else { return false }
        return (scalar.value >= 0x41 && scalar.value <= 0x5A)
            || (scalar.value >= 0x61 && scalar.value <= 0x7A)
            || scalar.value == 0x5F
    }

    private static func isIdentContinue(_ c: Character) -> Bool {
        isIdentStart(c) || isASCIIDigit(c)
    }

    private static func utf8Prefix(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var idx = text.startIndex
        var count = 0
        while idx < text.endIndex {
            let next = text.index(after: idx)
            let step = text[idx..<next].utf8.count
            if count + step > maxBytes { break }
            count += step
            idx = next
        }
        return String(text[..<idx])
    }
}
