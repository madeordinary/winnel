import Foundation

public enum TextTransformGroup: String, CaseIterable, Sendable {
    case caseAndWhitespace
    case lines
    case structuredAndWeb
}

public enum TextTransformError: Error, Equatable, Sendable {
    case inputTooLarge
    case outputTooLarge
    case invalidJSON
    case invalidURL
    case unsupportedTransformStep
}

/// Deterministic, non-destructive plain-text transforms applied on copy. Stored originals remain untouched.
/// JSON transforms validate strictly against RFC 8259 (objects/arrays only), preserve exact number tokens,
/// sort object keys deterministically, and enforce a checked UTF-8 output byte budget.
public enum TextTransform: String, CaseIterable, Sendable {
    case uppercase
    case lowercase
    case titleCase
    case trimWhitespace
    case singleLine
    case camelCase
    case snakeCase
    case kebabCase
    case sortLines
    case deduplicateLines
    case prettyJSON
    case minifyJSON
    case cleanURL
    case urlToMarkdownLink
    case stripMarkdown

    public static let maxInputUTF8Bytes = 4 * 1024 * 1024
    public static let maxOutputUTF8Bytes = 8 * 1024 * 1024

    public var group: TextTransformGroup {
        switch self {
        case .uppercase, .lowercase, .titleCase, .trimWhitespace, .singleLine, .camelCase, .snakeCase, .kebabCase:
            return .caseAndWhitespace
        case .sortLines, .deduplicateLines:
            return .lines
        case .prettyJSON, .minifyJSON, .cleanURL, .urlToMarkdownLink, .stripMarkdown:
            return .structuredAndWeb
        }
    }

    public static func transforms(in group: TextTransformGroup) -> [TextTransform] {
        allCases.filter { $0.group == group }
    }

    /// Convenience non-throwing wrapper for infallible transforms and existing callers.
    /// Production copy paths should call `applyStrict(_:explicitURL:isURLClip:)`.
    public func apply(_ text: String) -> String {
        (try? applyStrict(text)) ?? text
    }

    /// Applies the transform deterministically with input/output size and cancellation checks.
    /// When `isURLClip` is true, URL transforms require a valid `explicitURL` and never
    /// fall back to companion plain text.
    public func applyStrict(
        _ text: String,
        explicitURL: String? = nil,
        isURLClip: Bool = false,
        maxOutputUTF8Bytes: Int = TextTransform.maxOutputUTF8Bytes
    ) throws -> String {
        try Task.checkCancellation()
        guard text.utf8.count <= Self.maxInputUTF8Bytes,
              (explicitURL?.utf8.count ?? 0) <= Self.maxInputUTF8Bytes else {
            throw TextTransformError.inputTooLarge
        }

        let output: String
        switch self {
        case .uppercase:
            output = text.uppercased()
        case .lowercase:
            output = text.lowercased()
        case .titleCase:
            output = text.capitalized
        case .trimWhitespace:
            output = text.trimmingCharacters(in: .whitespacesAndNewlines)
        case .singleLine:
            output = Self.toSingleLine(text)
        case .camelCase:
            output = Self.toCamelCase(text)
        case .snakeCase:
            output = Self.toDelimitedCase(text, separator: "_")
        case .kebabCase:
            output = Self.toDelimitedCase(text, separator: "-")
        case .sortLines:
            output = try Self.transformLines(text) { lines in
                try Self.sortLineArray(lines)
            }
        case .deduplicateLines:
            output = try Self.transformLines(text) { lines in
                var seen = Set<String>()
                var unique: [String] = []
                unique.reserveCapacity(lines.count)
                for line in lines where seen.insert(line).inserted {
                    unique.append(line)
                }
                return unique
            }
        case .prettyJSON:
            output = try StrictJSONFormatter.format(text, pretty: true, maxOutputUTF8Bytes: maxOutputUTF8Bytes)
        case .minifyJSON:
            output = try StrictJSONFormatter.format(text, pretty: false, maxOutputUTF8Bytes: maxOutputUTF8Bytes)
        case .cleanURL:
            let candidate = try Self.resolveURLInput(text: text, explicitURL: explicitURL, isURLClip: isURLClip)
            output = try Self.cleanTrackingParameters(candidate)
        case .urlToMarkdownLink:
            let candidate = try Self.resolveURLInput(text: text, explicitURL: explicitURL, isURLClip: isURLClip)
            output = try Self.makeMarkdownLink(urlRaw: candidate, companionText: explicitURL != nil ? text : nil, maxOutputUTF8Bytes: maxOutputUTF8Bytes)
        case .stripMarkdown:
            output = try Self.stripMarkdownFormatting(text)
        }
        guard output.utf8.count <= maxOutputUTF8Bytes else {
            throw TextTransformError.outputTooLarge
        }
        return output
    }
}

public extension SavedTransformChain {
    /// Applies every transform step sequentially with strict input (4 MiB), output (8 MiB),
    /// and cancellation checks at every step. Passes `explicitURL` and `isURLClip` ONLY to step 1;
    /// subsequent steps operate strictly on the prior step's transformed output.
    func applyStrict(
        _ text: String,
        explicitURL: String? = nil,
        isURLClip: Bool = false,
        maxOutputUTF8Bytes: Int = TextTransform.maxOutputUTF8Bytes
    ) throws -> String {
        guard let steps = resolvedSteps, !steps.isEmpty else {
            throw TextTransformError.unsupportedTransformStep
        }
        var current = text
        for (index, step) in steps.enumerated() {
            try Task.checkCancellation()
            guard current.utf8.count <= TextTransform.maxInputUTF8Bytes else {
                throw TextTransformError.inputTooLarge
            }
            if index == 0 {
                current = try step.applyStrict(
                    current,
                    explicitURL: explicitURL,
                    isURLClip: isURLClip,
                    maxOutputUTF8Bytes: maxOutputUTF8Bytes
                )
            } else {
                current = try step.applyStrict(
                    current,
                    explicitURL: nil,
                    isURLClip: false,
                    maxOutputUTF8Bytes: maxOutputUTF8Bytes
                )
            }
        }
        return current
    }
}

extension TextTransform {

    private static func toSingleLine(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var inWhitespace = false
        var started = false
        for char in text {
            if char.isWhitespace || char.isNewline {
                if started { inWhitespace = true }
            } else {
                if inWhitespace {
                    result.append(" ")
                    inWhitespace = false
                }
                result.append(char)
                started = true
            }
        }
        return result
    }

    private static func splitIdentifierWords(_ text: String) -> [String] {
        let chars = Array(text)
        var words: [String] = []
        var current: [Character] = []

        func flush() {
            if !current.isEmpty {
                words.append(String(current))
                current.removeAll(keepingCapacity: true)
            }
        }

        for index in chars.indices {
            let ch = chars[index]
            guard ch.isLetter || ch.isNumber else {
                flush()
                continue
            }
            if let prev = current.last {
                let next: Character? = (index + 1 < chars.count) ? chars[index + 1] : nil
                let lowerOrDigitToUpper = (prev.isLowercase || prev.isNumber) && ch.isUppercase
                let acronymToWord = prev.isUppercase && ch.isUppercase && (next?.isLowercase == true)
                if lowerOrDigitToUpper || acronymToWord {
                    flush()
                }
            }
            current.append(ch)
        }
        flush()
        return words
    }

    private static func toCamelCase(_ text: String) -> String {
        let words = splitIdentifierWords(text)
        guard !words.isEmpty else { return "" }
        return words.enumerated().map { index, word in
            let lower = word.lowercased()
            if index == 0 { return lower }
            guard let first = lower.first else { return lower }
            return String(first).uppercased() + lower.dropFirst()
        }.joined()
    }

    private static func toDelimitedCase(_ text: String, separator: String) -> String {
        splitIdentifierWords(text).map { $0.lowercased() }.joined(separator: separator)
    }

    /// Splits lines recognizing CRLF (`\r\n`), LF (`\n`), and CR (`\r`) boundaries independently.
    /// Uses `\r\n` as the output separator when every line break in the input was CRLF; otherwise `\n`.
    private static func splitLinesPreservingStyle(_ text: String) throws -> (lines: [String], separator: String, hasTrailingBreak: Bool) {
        guard !text.isEmpty else { return ([], "\n", false) }
        var lines: [String] = []
        var current = ""
        var sawCRLF = false
        var sawOtherBreak = false
        var endedWithBreak = false

        let scalars = text.unicodeScalars
        var i = scalars.startIndex
        var step = 0
        while i < scalars.endIndex {
            step += 1
            if step % 8192 == 0 { try Task.checkCancellation() }
            let scalar = scalars[i]
            if scalar == "\r" {
                let next = scalars.index(after: i)
                if next < scalars.endIndex && scalars[next] == "\n" {
                    sawCRLF = true
                    lines.append(current)
                    current.removeAll(keepingCapacity: true)
                    i = scalars.index(after: next)
                    endedWithBreak = (i == scalars.endIndex)
                    continue
                } else {
                    sawOtherBreak = true
                    lines.append(current)
                    current.removeAll(keepingCapacity: true)
                    i = next
                    endedWithBreak = (i == scalars.endIndex)
                    continue
                }
            } else if scalar == "\n" {
                sawOtherBreak = true
                lines.append(current)
                current.removeAll(keepingCapacity: true)
                i = scalars.index(after: i)
                endedWithBreak = (i == scalars.endIndex)
                continue
            } else {
                current.unicodeScalars.append(scalar)
                i = scalars.index(after: i)
                endedWithBreak = false
            }
        }
        if !endedWithBreak {
            lines.append(current)
        }
        let separator = (sawCRLF && !sawOtherBreak) ? "\r\n" : "\n"
        return (lines, separator, endedWithBreak)
    }

    private static func transformLines(_ text: String, operation: ([String]) throws -> [String]) throws -> String {
        guard !text.isEmpty else { return "" }
        let (lines, separator, hasTrailingBreak) = try splitLinesPreservingStyle(text)
        try Task.checkCancellation()
        let transformed = try operation(lines)
        try Task.checkCancellation()
        let joined = transformed.joined(separator: separator)
        return hasTrailingBreak ? joined + separator : joined
    }

    /// Internal helper exposing line sorting with an optional per-comparison hook for cancellation tests.
    static func sortLineArray(_ lines: [String], onCompare: (() -> Void)? = nil) throws -> [String] {
        let posix = Locale(identifier: "en_US_POSIX")
        var comparisons = 0
        return try lines.sorted { lhs, rhs in
            onCompare?()
            comparisons &+= 1
            if comparisons & 0x3FF == 0 { try Task.checkCancellation() }
            let ordered = lhs.compare(rhs, options: [.numeric, .caseInsensitive], range: nil, locale: posix)
            if ordered != .orderedSame { return ordered == .orderedAscending }
            return lhs < rhs
        }
    }

    private static let exactTrackingKeys: Set<String> = [
        "fbclid", "gclid", "gbraid", "wbraid", "msclkid", "twclid",
        "mc_cid", "mc_eid", "igshid", "_hsenc", "_hsmi", "ref_src", "si"
    ]
    private static let maxExactTrackingKeyUTF8Length = exactTrackingKeys.map(\.utf8.count).max() ?? 0

    private static func isTrackingParameterKey(_ rawKey: Substring) -> Bool {
        let utf8 = rawKey.utf8
        guard !utf8.isEmpty else { return false }
        if !utf8.contains(0x25) { // Fast zero-allocation ASCII path when key has no `%` encoding.
            var iter = utf8.makeIterator()
            if utf8.count >= 4,
               let b0 = iter.next(), (b0 | 0x20) == 0x75, // u
               let b1 = iter.next(), (b1 | 0x20) == 0x74, // t
               let b2 = iter.next(), (b2 | 0x20) == 0x6D, // m
               let b3 = iter.next(), b3 == 0x5F {         // _
                return true
            }
            guard utf8.count >= 2 && utf8.count <= maxExactTrackingKeyUTF8Length else { return false }
            let lower = rawKey.lowercased()
            return exactTrackingKeys.contains(lower)
        }
        let rawString = String(rawKey)
        let decoded = rawString.removingPercentEncoding ?? rawString
        let lower = decoded.lowercased()
        return lower.hasPrefix("utm_") || exactTrackingKeys.contains(lower)
    }

    private static func resolveURLInput(text: String, explicitURL: String?, isURLClip: Bool) throws -> String {
        if isURLClip {
            guard let explicitURL else { throw TextTransformError.invalidURL }
            return explicitURL
        }
        return explicitURL ?? text
    }

    private static func validateHTTPURL(_ raw: String) throws -> (trimmed: String, components: URLComponents) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            throw TextTransformError.invalidURL
        }
        return (trimmed, components)
    }

    /// Strips known tracking query parameters while preserving surviving query parameters'
    /// exact original percent-encoding, order, duplicates, empty values, `+`, and fragment.
    /// Returns the original validated URL unchanged when no tracking parameter was removed.
    private static func cleanTrackingParameters(_ raw: String) throws -> String {
        let (trimmed, _) = try validateHTTPURL(raw)
        let hashIndex = trimmed.firstIndex(of: "#")
        let preFragment = hashIndex.map { trimmed[..<$0] } ?? trimmed[...]
        let rawFragment = hashIndex.map { trimmed[$0...] } ?? trimmed[trimmed.endIndex...]

        guard let questionIndex = preFragment.firstIndex(of: "?") else {
            return trimmed
        }
        let base = preFragment[..<questionIndex]
        let queryStart = trimmed.index(after: questionIndex)
        let rawQuery = preFragment[queryStart...]
        if rawQuery.isEmpty {
            return trimmed
        }

        // Scan query segments incrementally without materializing [Substring] arrays.
        // Fast path: if no tracking parameter exists, return `trimmed` with zero extra buffer allocation.
        var removedAny = false
        var out = ""
        var wroteQuerySegment = false

        var segStart = rawQuery.startIndex
        let queryEnd = rawQuery.endIndex
        var segmentCount = 0
        while true {
            if segmentCount % 2048 == 0 { try Task.checkCancellation() }
            segmentCount += 1
            let ampIndex = rawQuery[segStart..<queryEnd].firstIndex(of: "&")
            let segEnd = ampIndex ?? queryEnd
            let segment = rawQuery[segStart..<segEnd]
            let key: Substring = if let eq = segment.firstIndex(of: "=") {
                segment[..<eq]
            } else {
                segment
            }
            if isTrackingParameterKey(key) {
                if !removedAny {
                    removedAny = true
                    out.reserveCapacity(min(trimmed.utf8.count, Self.maxOutputUTF8Bytes))
                    out.append(contentsOf: base)
                    if segStart > rawQuery.startIndex {
                        let prefixEnd = rawQuery.index(before: segStart)
                        out.append("?")
                        out.append(contentsOf: rawQuery[rawQuery.startIndex..<prefixEnd])
                        wroteQuerySegment = true
                    }
                }
            } else if removedAny {
                out.append(wroteQuerySegment ? "&" : "?")
                out.append(contentsOf: segment)
                wroteQuerySegment = true
            }
            guard let ampIndex else { break }
            segStart = rawQuery.index(after: ampIndex)
        }

        guard removedAny else { return trimmed }
        out.append(contentsOf: rawFragment)
        return out
    }

    private static func makeMarkdownLink(urlRaw: String, companionText: String?, maxOutputUTF8Bytes: Int) throws -> String {
        let (trimmedURL, components) = try validateHTTPURL(urlRaw)
        let host = components.host ?? trimmedURL
        let path = components.percentEncodedPath
        let fallbackLabel = (path.isEmpty || path == "/") ? host : host + path

        let rawLabel: String
        if let companionText {
            let cleanedTitle = toSingleLine(companionText)
            rawLabel = (!cleanedTitle.isEmpty && cleanedTitle != trimmedURL) ? cleanedTitle : fallbackLabel
        } else {
            rawLabel = fallbackLabel
        }

        let budget = max(0, maxOutputUTF8Bytes)
        var out = ""
        var used = 0
        func appendChecked(_ piece: String) throws {
            let add = piece.utf8.count
            guard add <= budget - used else { throw TextTransformError.outputTooLarge }
            out.append(piece)
            used += add
        }
        func appendCheckedChar(_ ch: Character) throws {
            let add = String(ch).utf8.count
            guard add <= budget - used else { throw TextTransformError.outputTooLarge }
            out.append(ch)
            used += add
        }

        try appendChecked("[")
        for ch in rawLabel {
            switch ch {
            case "\\": try appendChecked("\\\\")
            case "[": try appendChecked("\\[")
            case "]": try appendChecked("\\]")
            default: try appendCheckedChar(ch)
            }
        }
        try appendChecked("](")
        for ch in trimmedURL {
            switch ch {
            case "(": try appendChecked("%28")
            case ")": try appendChecked("%29")
            default: try appendCheckedChar(ch)
            }
        }
        try appendChecked(")")
        return out
    }

    // MARK: - Linear-Time Markdown Stripping

    private static func stripMarkdownFormatting(_ text: String) throws -> String {
        guard !text.isEmpty else { return "" }
        let (rawLines, separator, hasTrailingBreak) = try splitLinesPreservingStyle(text)

        var outputLines: [String] = []
        outputLines.reserveCapacity(rawLines.count)
        var activeFenceChar: Character? = nil
        var activeFenceLength = 0

        for (index, line) in rawLines.enumerated() {
            if index % 512 == 0 { try Task.checkCancellation() }
            if let fence = parseFenceLine(line) {
                if let currentChar = activeFenceChar {
                    if fence.char == currentChar && fence.count >= activeFenceLength && fence.isClosingOnly {
                        activeFenceChar = nil
                        activeFenceLength = 0
                        continue
                    }
                    outputLines.append(line)
                    continue
                } else {
                    activeFenceChar = fence.char
                    activeFenceLength = fence.count
                    continue
                }
            }
            if activeFenceChar != nil {
                outputLines.append(line)
                continue
            }
            if isHorizontalRule(line) {
                outputLines.append("")
                continue
            }
            let blockStripped = stripBlockPrefix(line)
            outputLines.append(try LinearInlineMarkdownStripper.strip(blockStripped))
        }

        let joined = outputLines.joined(separator: separator)
        return hasTrailingBreak ? joined + separator : joined
    }

    private static func parseFenceLine(_ line: String) -> (char: Character, count: Int, isClosingOnly: Bool)? {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let count = trimmed.prefix(while: { $0 == first }).count
        guard count >= 3 else { return nil }
        let rest = trimmed.dropFirst(count)
        let isClosingOnly = rest.allSatisfy { $0 == " " || $0 == "\t" }
        if first == "`", rest.contains("`") { return nil }
        return (first, count, isClosingOnly)
    }

    private static func isHorizontalRule(_ line: String) -> Bool {
        let stripped = line.filter { $0 != " " && $0 != "\t" }
        guard stripped.count >= 3, let first = stripped.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return stripped.allSatisfy { $0 == first }
    }

    private static func stripBlockPrefix(_ line: String) -> String {
        var working = Substring(line)
        while true {
            let trimmed = working.drop(while: { $0 == " " || $0 == "\t" })
            if trimmed.first == ">" {
                var after = trimmed.dropFirst()
                if after.first == " " || after.first == "\t" { after = after.dropFirst() }
                working = after
            } else {
                break
            }
        }
        let leadingTrimmed = working.drop(while: { $0 == " " || $0 == "\t" })
        let hashCount = leadingTrimmed.prefix(while: { $0 == "#" }).count
        if (1...6).contains(hashCount) {
            let afterHashes = leadingTrimmed.dropFirst(hashCount)
            if afterHashes.isEmpty { return "" }
            if afterHashes.first == " " || afterHashes.first == "\t" {
                var content = afterHashes.drop(while: { $0 == " " || $0 == "\t" })
                let trimmedEnd = content.reversed().drop(while: { $0 == " " || $0 == "\t" })
                let trailingHashes = trimmedEnd.prefix(while: { $0 == "#" })
                if !trailingHashes.isEmpty {
                    let beforeTrailingHashes = trimmedEnd.dropFirst(trailingHashes.count)
                    if beforeTrailingHashes.isEmpty || beforeTrailingHashes.first == " " || beforeTrailingHashes.first == "\t" {
                        content = Substring(beforeTrailingHashes.drop(while: { $0 == " " || $0 == "\t" }).reversed())
                    }
                }
                return String(content)
            }
        }
        if let first = leadingTrimmed.first, first == "-" || first == "*" || first == "+" {
            let rest = leadingTrimmed.dropFirst()
            if rest.first == " " || rest.first == "\t" {
                var itemText = rest.drop(while: { $0 == " " || $0 == "\t" })
                if itemText.hasPrefix("[ ] ") || itemText.hasPrefix("[x] ") || itemText.hasPrefix("[X] ") {
                    itemText = itemText.dropFirst(4)
                }
                return String(itemText)
            }
        }
        let digits = leadingTrimmed.prefix(while: { $0.isNumber })
        if !digits.isEmpty && digits.count <= 9 {
            let afterDigits = leadingTrimmed.dropFirst(digits.count)
            if let punct = afterDigits.first, punct == "." || punct == ")" {
                let afterPunct = afterDigits.dropFirst()
                if afterPunct.first == " " || afterPunct.first == "\t" {
                    return String(afterPunct.drop(while: { $0 == " " || $0 == "\t" }))
                }
            }
        }
        return String(working)
    }
}

/// Strictly linear-time O(n) inline Markdown stripper using precomputed code-span,
/// bracket/paren, and emphasis delimiter matches with periodic cancellation checks.
private enum LinearInlineMarkdownStripper {
    private static let escapablePunctuation: Set<Character> = Set("\\`*_{}[]()#+-.!~|>")

    private struct DelimiterRun {
        let start: Int
        var length: Int
        let char: Character
        let canOpen: Bool
        let canClose: Bool
    }

    static func strip(_ line: String) throws -> String {
        guard !line.isEmpty else { return "" }
        let chars = Array(line)
        let n = chars.count
        var drop = Array(repeating: false, count: n)
        var inCodeSpan = Array(repeating: false, count: n)
        var escaped = Array(repeating: false, count: n)

        // Pass 1a: Precompute consecutive preceding backslashes and collect ALL raw backtick runs (O(n)).
        // Inside code spans backslashes are literal (e.g. `` `C:\` `` -> `C:\`), whereas outside a code
        // span an odd run of backslashes escapes the following backtick so it does not open a span.
        var precedingBackslashes = Array(repeating: 0, count: n)
        var backtickRuns: [(start: Int, length: Int)] = []
        var i = 0
        var runOfBackslashes = 0
        while i < n {
            if i % 2048 == 0 { try Task.checkCancellation() }
            precedingBackslashes[i] = runOfBackslashes
            if chars[i] == "\\" {
                runOfBackslashes += 1
                i += 1
            } else if chars[i] == "`" {
                runOfBackslashes = 0
                let start = i
                while i < n && chars[i] == "`" { i += 1 }
                backtickRuns.append((start, i - start))
            } else {
                runOfBackslashes = 0
                i += 1
            }
        }

        // Match code spans in O(n) using per-length position queues before applying ordinary escapes.
        var runsByLength: [Int: [Int]] = [:]
        for (idx, run) in backtickRuns.enumerated() {
            runsByLength[run.length, default: []].append(idx)
        }
        var lengthCursor: [Int: Int] = [:]
        var runIdx = 0
        while runIdx < backtickRuns.count {
            if runIdx % 1024 == 0 { try Task.checkCancellation() }
            let open = backtickRuns[runIdx]
            let leadingEscaped = precedingBackslashes[open.start] % 2 == 1
            let effectiveStart = leadingEscaped ? open.start + 1 : open.start
            let effectiveLen = leadingEscaped ? open.length - 1 : open.length
            guard effectiveLen > 0 else {
                runIdx += 1
                continue
            }
            let list = runsByLength[effectiveLen] ?? []
            var cursor = lengthCursor[effectiveLen] ?? 0
            while cursor < list.count && list[cursor] <= runIdx { cursor += 1 }
            lengthCursor[effectiveLen] = cursor
            if cursor < list.count {
                let closeRunIdx = list[cursor]
                lengthCursor[effectiveLen] = cursor + 1
                let close = backtickRuns[closeRunIdx]
                // Drop opening and closing backticks; keep inner span (including literal `\`) verbatim.
                for p in effectiveStart..<(effectiveStart + effectiveLen) { drop[p] = true; inCodeSpan[p] = true }
                for p in close.start..<(close.start + close.length) { drop[p] = true; inCodeSpan[p] = true }
                let innerStart = effectiveStart + effectiveLen
                let innerEnd = close.start
                for p in innerStart..<innerEnd { inCodeSpan[p] = true }
                // CommonMark single-space trim when surrounded by spaces with non-space inside.
                if innerEnd - innerStart >= 2 && chars[innerStart] == " " && chars[innerEnd - 1] == " " {
                    var hasNonSpace = false
                    for p in innerStart..<innerEnd where chars[p] != " " { hasNonSpace = true; break }
                    if hasNonSpace {
                        drop[innerStart] = true
                        drop[innerEnd - 1] = true
                    }
                }
                runIdx = closeRunIdx + 1
            } else {
                runIdx += 1
            }
        }

        // Pass 1b: Identify backslash escapes strictly OUTSIDE matched code spans (O(n)).
        i = 0
        while i < n {
            if i % 2048 == 0 { try Task.checkCancellation() }
            if inCodeSpan[i] {
                i += 1
                continue
            }
            if chars[i] == "\\", i + 1 < n, !inCodeSpan[i + 1], escapablePunctuation.contains(chars[i + 1]) {
                drop[i] = true
                escaped[i + 1] = true
                i += 2
                continue
            }
            i += 1
        }

        // Pass 2: Precompute balanced parentheses and brackets outside code spans & escapes (O(n)).
        var matchingCloseParen = Array(repeating: -1, count: n)
        var parenStack: [Int] = []
        var matchingCloseBracket = Array(repeating: -1, count: n)
        var bracketStack: [Int] = []
        for idx in 0..<n {
            if idx % 2048 == 0 { try Task.checkCancellation() }
            guard !inCodeSpan[idx], !escaped[idx], !drop[idx] else { continue }
            switch chars[idx] {
            case "(":
                parenStack.append(idx)
            case ")":
                if let open = parenStack.popLast() { matchingCloseParen[open] = idx }
            case "[":
                bracketStack.append(idx)
            case "]":
                if let open = bracketStack.popLast() { matchingCloseBracket[open] = idx }
            default:
                break
            }
        }

        // Resolve inline links `[label](url)` and images `![alt](url)` in a single strictly O(n) pass.
        // Destination ranges `[closeBracket...closeParen]` are recorded via a difference array so
        // overlapping/malformed nested ranges never cause quadratic re-marking.
        var dropDelta = Array(repeating: 0, count: n + 1)
        var activeDropDepth = 0
        var idx = 0
        while idx < n {
            if idx % 2048 == 0 { try Task.checkCancellation() }
            activeDropDepth += dropDelta[idx]
            if activeDropDepth > 0 {
                drop[idx] = true
                idx += 1
                continue
            }
            if !inCodeSpan[idx], !escaped[idx], !drop[idx], chars[idx] == "[" {
                let closeBracket = matchingCloseBracket[idx]
                if closeBracket > idx, closeBracket + 1 < n,
                   !inCodeSpan[closeBracket + 1], !escaped[closeBracket + 1], chars[closeBracket + 1] == "(" {
                    let closeParen = matchingCloseParen[closeBracket + 1]
                    if closeParen > closeBracket + 1 {
                        if idx > 0 && !inCodeSpan[idx - 1] && !escaped[idx - 1] && !drop[idx - 1] && chars[idx - 1] == "!" {
                            drop[idx - 1] = true
                        }
                        drop[idx] = true
                        dropDelta[closeBracket] += 1
                        dropDelta[closeParen + 1] -= 1
                        // Advance into the label so nested links/images like `[![alt](img)](url)` also strip cleanly.
                        idx += 1
                        continue
                    }
                }
            }
            idx += 1
        }

        // Pass 3: Match emphasis/strikethrough delimiters (`*`, `_`, `~`) in O(n) using a delimiter stack.
        var runs: [DelimiterRun] = []
        idx = 0
        while idx < n {
            if idx % 2048 == 0 { try Task.checkCancellation() }
            if !inCodeSpan[idx], !escaped[idx], !drop[idx],
               chars[idx] == "*" || chars[idx] == "_" || chars[idx] == "~" {
                let ch = chars[idx]
                let start = idx
                while idx < n && !inCodeSpan[idx] && !escaped[idx] && !drop[idx] && chars[idx] == ch {
                    idx += 1
                }
                let length = idx - start
                let prevChar: Character? = start > 0 ? chars[start - 1] : nil
                let nextChar: Character? = idx < n ? chars[idx] : nil
                let prevIsWord = prevChar.map { $0.isLetter || $0.isNumber } ?? false
                let nextIsWord = nextChar.map { $0.isLetter || $0.isNumber } ?? false
                let prevIsSpace = prevChar?.isWhitespace ?? true
                let nextIsSpace = nextChar?.isWhitespace ?? true
                let canOpen: Bool
                let canClose: Bool
                if ch == "~" {
                    canOpen = length == 2 && !nextIsSpace
                    canClose = length == 2 && !prevIsSpace
                } else if ch == "_" {
                    canOpen = !nextIsSpace && !prevIsWord
                    canClose = !prevIsSpace && !nextIsWord
                } else {
                    canOpen = !nextIsSpace
                    canClose = !prevIsSpace
                }
                if canOpen || canClose {
                    runs.append(.init(start: start, length: length, char: ch, canOpen: canOpen, canClose: canClose))
                }
                continue
            }
            idx += 1
        }

        // Match closing runs against the most recent compatible opener on per-char stacks (amortized O(n)).
        var openerStacks: [Character: [Int]] = ["*": [], "_": [], "~": []]
        for rIdx in runs.indices {
            if rIdx % 1024 == 0 { try Task.checkCancellation() }
            if runs[rIdx].canClose {
                let ch = runs[rIdx].char
                while runs[rIdx].length > 0, let openIdx = openerStacks[ch]?.last {
                    guard runs[openIdx].length > 0 else {
                        _ = openerStacks[ch]?.popLast()
                        continue
                    }
                    let use = (ch == "~") ? 2 : min(runs[openIdx].length, runs[rIdx].length, 2)
                    guard use > 0 else { break }
                    // Reject empty content between opener and closer.
                    let openDropStart = runs[openIdx].start + runs[openIdx].length - use
                    let closeDropStart = runs[rIdx].start
                    if closeDropStart <= openDropStart + use {
                        break
                    }
                    for p in openDropStart..<(openDropStart + use) { drop[p] = true }
                    for p in closeDropStart..<(closeDropStart + use) { drop[p] = true }
                    runs[openIdx].length -= use
                    runs[rIdx].length -= use
                    // Update closer start for any remaining characters in the run.
                    if runs[rIdx].length > 0 {
                        runs[rIdx] = DelimiterRun(
                            start: closeDropStart + use,
                            length: runs[rIdx].length,
                            char: ch,
                            canOpen: runs[rIdx].canOpen,
                            canClose: runs[rIdx].canClose
                        )
                    }
                    if runs[openIdx].length == 0 {
                        _ = openerStacks[ch]?.popLast()
                    }
                }
            }
            if runs[rIdx].canOpen && runs[rIdx].length > 0 {
                openerStacks[runs[rIdx].char, default: []].append(rIdx)
            }
        }

        // Pass 4: Emit surviving characters (O(n)).
        var out = ""
        out.reserveCapacity(n)
        for p in 0..<n {
            if p % 4096 == 0 { try Task.checkCancellation() }
            if !drop[p] { out.append(chars[p]) }
        }
        return out
    }
}

/// Strict RFC 8259 JSON parser and formatter for objects and arrays.
/// Rejects trailing commas, bare scalars, and malformed tokens; preserves exact number tokens
/// verbatim (no Double rounding); sorts object keys deterministically; and enforces a checked
/// UTF-8 output budget while emitting.
enum StrictJSONFormatter {
    // Bounded to stay safely inside macOS Swift Concurrency 512 KiB cooperative thread stacks.
    private static let maxDepth = 128

    private indirect enum Value {
        case object([(key: String, rawKey: String, value: Value)])
        case array([Value])
        case string(raw: String)
        case number(raw: String)
        case literal(String)
    }

    static func format(_ text: String, pretty: Bool, maxOutputUTF8Bytes: Int, onKeyCompare: (() -> Void)? = nil) throws -> String {
        let bytes = Array(text.utf8)
        var parser = Parser(bytes: bytes, onKeyCompare: onKeyCompare)
        let root = try parser.parseTopLevelContainer()
        var writer = CheckedWriter(budget: max(0, maxOutputUTF8Bytes))
        try writer.emit(root, pretty: pretty, depth: 0)
        return writer.output
    }

    private struct Parser {
        let bytes: [UInt8]
        let onKeyCompare: (() -> Void)?
        var index = 0
        var steps = 0

        init(bytes: [UInt8], onKeyCompare: (() -> Void)? = nil) {
            self.bytes = bytes
            self.onKeyCompare = onKeyCompare
        }

        mutating func parseTopLevelContainer() throws -> Value {
            skipWhitespace()
            guard index < bytes.count, bytes[index] == 0x7B || bytes[index] == 0x5B else {
                throw TextTransformError.invalidJSON
            }
            let value = try parseValue(depth: 0)
            skipWhitespace()
            guard index == bytes.count else { throw TextTransformError.invalidJSON }
            return value
        }

        private mutating func skipWhitespace() {
            while index < bytes.count {
                let b = bytes[index]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    index += 1
                } else {
                    break
                }
            }
        }

        private mutating func tick() throws {
            steps += 1
            if steps % 2048 == 0 { try Task.checkCancellation() }
        }

        private mutating func parseValue(depth: Int) throws -> Value {
            try tick()
            guard depth <= maxDepth else { throw TextTransformError.invalidJSON }
            skipWhitespace()
            guard index < bytes.count else { throw TextTransformError.invalidJSON }
            switch bytes[index] {
            case 0x7B: return try parseObject(depth: depth + 1)
            case 0x5B: return try parseArray(depth: depth + 1)
            case 0x22:
                let (_, raw) = try parseString(decodeValue: false)
                return .string(raw: raw)
            case 0x74: // true
                try consumeLiteral([0x74, 0x72, 0x75, 0x65])
                return .literal("true")
            case 0x66: // false
                try consumeLiteral([0x66, 0x61, 0x6C, 0x73, 0x65])
                return .literal("false")
            case 0x6E: // null
                try consumeLiteral([0x6E, 0x75, 0x6C, 0x6C])
                return .literal("null")
            case 0x2D, 0x30...0x39:
                return .number(raw: try parseNumber())
            default:
                throw TextTransformError.invalidJSON
            }
        }

        private mutating func consumeLiteral(_ expected: [UInt8]) throws {
            guard index + expected.count <= bytes.count else { throw TextTransformError.invalidJSON }
            for (offset, byte) in expected.enumerated() where bytes[index + offset] != byte {
                throw TextTransformError.invalidJSON
            }
            index += expected.count
        }

        private mutating func parseObject(depth: Int) throws -> Value {
            index += 1 // '{'
            skipWhitespace()
            var members: [(key: String, rawKey: String, value: Value)] = []
            if index < bytes.count && bytes[index] == 0x7D {
                index += 1
                return .object(members)
            }
            while true {
                try tick()
                skipWhitespace()
                guard index < bytes.count && bytes[index] == 0x22 else { throw TextTransformError.invalidJSON }
                let (decodedKey, rawKey) = try parseString()
                skipWhitespace()
                guard index < bytes.count && bytes[index] == 0x3A else { throw TextTransformError.invalidJSON }
                index += 1 // ':'
                let val = try parseValue(depth: depth)
                members.append((decodedKey, rawKey, val))
                skipWhitespace()
                guard index < bytes.count else { throw TextTransformError.invalidJSON }
                if bytes[index] == 0x2C {
                    index += 1
                    continue
                } else if bytes[index] == 0x7D {
                    index += 1
                    break
                } else {
                    throw TextTransformError.invalidJSON
                }
            }
            // Stable lexicographical key sort (deterministic across locales), checking cancellation periodically.
            var comparisons = 0
            let sorted = try members.enumerated().sorted { lhs, rhs in
                onKeyCompare?()
                comparisons &+= 1
                if comparisons & 0x3FF == 0 { try Task.checkCancellation() }
                if lhs.element.key != rhs.element.key { return lhs.element.key < rhs.element.key }
                return lhs.offset < rhs.offset
            }.map(\.element)
            return .object(sorted)
        }

        private mutating func parseArray(depth: Int) throws -> Value {
            index += 1 // '['
            skipWhitespace()
            var elements: [Value] = []
            if index < bytes.count && bytes[index] == 0x5D {
                index += 1
                return .array(elements)
            }
            while true {
                try tick()
                let val = try parseValue(depth: depth)
                elements.append(val)
                skipWhitespace()
                guard index < bytes.count else { throw TextTransformError.invalidJSON }
                if bytes[index] == 0x2C {
                    index += 1
                    continue
                } else if bytes[index] == 0x5D {
                    index += 1
                    break
                } else {
                    throw TextTransformError.invalidJSON
                }
            }
            return .array(elements)
        }

        private mutating func parseString(decodeValue: Bool = true) throws -> (decoded: String, raw: String) {
            let start = index
            index += 1 // opening '"'
            var decoded = ""
            while index < bytes.count {
                try tick()
                let b = bytes[index]
                if b == 0x22 {
                    index += 1
                    guard let raw = String(bytes: bytes[start..<index], encoding: .utf8) else {
                        throw TextTransformError.invalidJSON
                    }
                    return (decoded, raw)
                }
                if b < 0x20 { throw TextTransformError.invalidJSON }
                if b == 0x5C { // '\'
                    index += 1
                    guard index < bytes.count else { throw TextTransformError.invalidJSON }
                    switch bytes[index] {
                    case 0x22: if decodeValue { decoded.append("\"") }; index += 1
                    case 0x5C: if decodeValue { decoded.append("\\") }; index += 1
                    case 0x2F: if decodeValue { decoded.append("/") }; index += 1
                    case 0x62: if decodeValue { decoded.append("\u{08}") }; index += 1
                    case 0x66: if decodeValue { decoded.append("\u{0C}") }; index += 1
                    case 0x6E: if decodeValue { decoded.append("\n") }; index += 1
                    case 0x72: if decodeValue { decoded.append("\r") }; index += 1
                    case 0x74: if decodeValue { decoded.append("\t") }; index += 1
                    case 0x75: // \uXXXX
                        index += 1
                        let firstUnit = try parseHex4()
                        if (0xD800...0xDBFF).contains(firstUnit) {
                            guard index + 2 <= bytes.count, bytes[index] == 0x5C, bytes[index + 1] == 0x75 else {
                                throw TextTransformError.invalidJSON
                            }
                            index += 2
                            let secondUnit = try parseHex4()
                            guard (0xDC00...0xDFFF).contains(secondUnit) else { throw TextTransformError.invalidJSON }
                            let scalarVal = 0x10000 + ((UInt32(firstUnit) - 0xD800) << 10) + (UInt32(secondUnit) - 0xDC00)
                            guard let scalar = UnicodeScalar(scalarVal) else { throw TextTransformError.invalidJSON }
                            if decodeValue { decoded.unicodeScalars.append(scalar) }
                        } else if (0xDC00...0xDFFF).contains(firstUnit) {
                            throw TextTransformError.invalidJSON
                        } else if let scalar = UnicodeScalar(firstUnit) {
                            if decodeValue { decoded.unicodeScalars.append(scalar) }
                        } else {
                            throw TextTransformError.invalidJSON
                        }
                    default:
                        throw TextTransformError.invalidJSON
                    }
                } else if b < 0x80 {
                    if decodeValue { decoded.unicodeScalars.append(UnicodeScalar(b)) }
                    index += 1
                } else {
                    // Multi-byte UTF-8 sequence.
                    let seqStart = index
                    let expectedLen: Int
                    if (b & 0xE0) == 0xC0 { expectedLen = 2 }
                    else if (b & 0xF0) == 0xE0 { expectedLen = 3 }
                    else if (b & 0xF8) == 0xF0 { expectedLen = 4 }
                    else { throw TextTransformError.invalidJSON }
                    guard index + expectedLen <= bytes.count else { throw TextTransformError.invalidJSON }
                    index += expectedLen
                    guard let piece = String(bytes: bytes[seqStart..<index], encoding: .utf8) else {
                        throw TextTransformError.invalidJSON
                    }
                    if decodeValue { decoded.append(piece) }
                }
            }
            throw TextTransformError.invalidJSON
        }

        private mutating func parseHex4() throws -> UInt16 {
            guard index + 4 <= bytes.count else { throw TextTransformError.invalidJSON }
            var value: UInt16 = 0
            for _ in 0..<4 {
                let b = bytes[index]
                index += 1
                let digit: UInt16
                switch b {
                case 0x30...0x39: digit = UInt16(b - 0x30)
                case 0x41...0x46: digit = UInt16(b - 0x41 + 10)
                case 0x61...0x66: digit = UInt16(b - 0x61 + 10)
                default: throw TextTransformError.invalidJSON
                }
                value = (value << 4) | digit
            }
            return value
        }

        private mutating func parseNumber() throws -> String {
            let start = index
            if bytes[index] == 0x2D { // '-'
                index += 1
                guard index < bytes.count else { throw TextTransformError.invalidJSON }
            }
            if bytes[index] == 0x30 {
                index += 1
                if index < bytes.count && (0x30...0x39).contains(bytes[index]) {
                    throw TextTransformError.invalidJSON
                }
            } else if (0x31...0x39).contains(bytes[index]) {
                while index < bytes.count && (0x30...0x39).contains(bytes[index]) { index += 1 }
            } else {
                throw TextTransformError.invalidJSON
            }
            if index < bytes.count && bytes[index] == 0x2E { // '.'
                index += 1
                let fracStart = index
                while index < bytes.count && (0x30...0x39).contains(bytes[index]) { index += 1 }
                guard index > fracStart else { throw TextTransformError.invalidJSON }
            }
            if index < bytes.count && (bytes[index] == 0x65 || bytes[index] == 0x45) { // 'e' / 'E'
                index += 1
                if index < bytes.count && (bytes[index] == 0x2B || bytes[index] == 0x2D) { index += 1 }
                let expStart = index
                while index < bytes.count && (0x30...0x39).contains(bytes[index]) { index += 1 }
                guard index > expStart else { throw TextTransformError.invalidJSON }
            }
            return String(decoding: bytes[start..<index], as: UTF8.self)
        }
    }

    private struct CheckedWriter {
        let budget: Int
        var output = ""
        var usedBytes = 0
        var steps = 0

        mutating func append(_ s: String) throws {
            steps += 1
            if steps % 2048 == 0 { try Task.checkCancellation() }
            let add = s.utf8.count
            guard add <= budget - usedBytes else { throw TextTransformError.outputTooLarge }
            output.append(s)
            usedBytes += add
        }

        mutating func appendIndent(_ depth: Int) throws {
            let spaces = depth * 2
            guard spaces <= budget - usedBytes else { throw TextTransformError.outputTooLarge }
            if spaces > 0 {
                output.append(String(repeating: " ", count: spaces))
                usedBytes += spaces
            }
        }

        mutating func emit(_ value: Value, pretty: Bool, depth: Int) throws {
            switch value {
            case .string(let raw), .number(let raw), .literal(let raw):
                try append(raw)
            case .object(let members):
                if members.isEmpty {
                    try append("{}")
                    return
                }
                try append(pretty ? "{\n" : "{")
                for (idx, member) in members.enumerated() {
                    if pretty { try appendIndent(depth + 1) }
                    try append(member.rawKey)
                    try append(pretty ? ": " : ":")
                    try emit(member.value, pretty: pretty, depth: depth + 1)
                    if idx + 1 < members.count {
                        try append(pretty ? ",\n" : ",")
                    } else if pretty {
                        try append("\n")
                    }
                }
                if pretty { try appendIndent(depth) }
                try append("}")
            case .array(let elements):
                if elements.isEmpty {
                    try append("[]")
                    return
                }
                try append(pretty ? "[\n" : "[")
                for (idx, element) in elements.enumerated() {
                    if pretty { try appendIndent(depth + 1) }
                    try emit(element, pretty: pretty, depth: depth + 1)
                    if idx + 1 < elements.count {
                        try append(pretty ? ",\n" : ",")
                    } else if pretty {
                        try append("\n")
                    }
                }
                if pretty { try appendIndent(depth) }
                try append("]")
            }
        }
    }
}
