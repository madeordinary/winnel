import Foundation

public struct SafeHTMLPreviewResult: Equatable, Sendable {
    public let plainText: String
    public let sourceSnippet: String
    public let isHTML: Bool
    public let isTruncated: Bool
    /// True whenever the inert Safe Text view dropped comments, declarations, `<head>`,
    /// `<script>`/`<style>`, dropped container bodies, unterminated tags, or forbidden entities
    /// that still exist verbatim in the raw clip bytes.
    public let droppedHiddenContent: Bool

    public init(
        plainText: String,
        sourceSnippet: String,
        isHTML: Bool,
        isTruncated: Bool,
        droppedHiddenContent: Bool = false
    ) {
        self.plainText = plainText
        self.sourceSnippet = sourceSnippet
        self.isHTML = isHTML
        self.isTruncated = isTruncated
        self.droppedHiddenContent = droppedHiddenContent
    }
}

/// Zero-WebKit, zero-JavaScript, single-pass bounded HTML scrubber and inert preview renderer.
///
/// Guarantees:
/// - Never invokes WebKit, `NSAttributedString(html:)`, CSS evaluation, JavaScript, or network fetches.
/// - Drops active/container tag bodies (`script`, `style`, `noscript`, `template`, `iframe`, `object`,
///   `embed`, `svg`, `math`) and HTML comments completely.
/// - Decodes safe standard named and numeric HTML entities while strictly rejecting NUL (`0`),
///   non-whitespace C0/C1 control codes, surrogate/out-of-range code points, bidi override/isolate
///   controls, and zero-width spoofing scalars (`U+200B`, `U+FEFF`).
/// - Applies `DisplayTextSanitizer.boundedEscaped` so output never exceeds 32 KiB after expansion.
public enum SafeHTMLPreview {
    public static let maxInputUTF8Bytes = 131_072
    public static let maxOutputUTF8Bytes = 32_768

    private static let recognizedHTMLTags: Set<String> = [
        "html", "head", "body", "div", "span", "p", "a", "br", "hr",
        "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "li",
        "table", "thead", "tbody", "tr", "td", "th", "section", "article",
        "header", "footer", "main", "nav", "aside", "form", "input", "button",
        "img", "pre", "code", "blockquote", "strong", "em", "script", "style",
        "meta", "link", "title", "iframe", "svg", "template"
    ]

    private static let rawTextDroppedTags: Set<String> = ["script", "style"]
    private static let nestedDroppedContainerTags: Set<String> = [
        "noscript", "template", "iframe", "object", "applet", "svg", "math"
    ]
    private static let foreignSelfClosingTags: Set<String> = ["svg", "math"]
    private static let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr"
    ]

    private static let blockBreakTags: Set<String> = [
        "p", "div", "section", "article", "header", "footer", "main", "nav", "aside",
        "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "tr", "blockquote", "pre",
        "table", "hr", "br"
    ]

    /// Conservative HTML detector that recognizes genuine HTML markup (including standard tags,
    /// quoted attributes containing `<`, and paired/self-closing custom or qualified elements such
    /// as `<user-card>` or `<svg:rect>`) while avoiding false positives on code generics
    /// (`Array<String>`) or arithmetic comparisons (`a < b && c > d`).
    public static func looksLikeHTML(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4, trimmed.contains("<"), trimmed.contains(">") else { return false }
        let lowerPrefix = trimmed.prefix(512).lowercased()
        if lowerPrefix.hasPrefix("<!doctype html") || lowerPrefix.hasPrefix("<html") { return true }

        // Scan up to 8 KiB using quote-aware tag boundaries (so `<a title="1 < 2">link</a>`
        // is detected cleanly) and accept recognized HTML tags OR paired/self-closing custom/qualified
        // elements (`-` / `:`).
        let sample = boundedUTF8Prefix(trimmed, maxBytes: 8_192)
        var i = sample.startIndex
        let end = sample.endIndex
        var recognizedOpen = 0
        var recognizedClose = 0
        var recognizedSelfOrAttr = 0
        var identifierGluedBareOpenNames = Set<String>()
        var recognizedCloseNames = Set<String>()
        var customOpenNames = Set<String>()
        var customCloseNames = Set<String>()

        func isCustomOrQualifiedElementName(_ name: String) -> Bool {
            guard name.contains("-") || name.contains(":") else { return false }
            guard let first = name.first, let last = name.last else { return false }
            return isASCIIAlpha(first) && last != "-" && last != ":"
        }

        func isASCIIIdentChar(_ ch: Character) -> Bool {
            guard let scalar = ch.unicodeScalars.last, ch.unicodeScalars.count == 1 else { return false }
            let v = scalar.value
            return (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) || v == 0x5F
        }

        while i < end {
            guard leadingScalar(sample[i]) == "<" else { i = sample.index(after: i); continue }
            let precededByIdent = i > sample.startIndex && isASCIIIdentChar(sample[sample.index(before: i)])
            var j = sample.index(after: i)
            guard j < end else { break }
            let isClose = sample[j] == "/"
            if isClose { j = sample.index(after: j) }
            guard j < end && isASCIIAlpha(sample[j]) else {
                i = sample.index(after: i)
                continue
            }
            let nameStart = j
            while j < end && isASCIITagChar(sample[j]) { j = sample.index(after: j) }
            guard j > nameStart else { i = sample.index(after: i); continue }
            let name = sample[nameStart..<j].lowercased()
            let isRecognized = recognizedHTMLTags.contains(name)
            let isCustom = !isRecognized && isCustomOrQualifiedElementName(name)
            guard isRecognized || isCustom else { i = j; continue }
            // Tag name must be followed by whitespace, `/`, or `>` (tested by leading Unicode scalar
            // so combining marks attached to a delimiter still match HTML5 code-point rules).
            guard j < end && isTagNameTerminator(sample[j]) else {
                i = j
                continue
            }
            // Quote-aware scan to matching `>`, permitting `<` inside quoted attribute values.
            var k = j
            var quote: Unicode.Scalar? = nil
            var expectingAttrValue = false
            var inUnquotedAttrValue = false
            var standaloneSlashBeforeClose = false
            var hasAttrOrSelfClose = false
            var closedAt: String.Index? = nil
            while k < end {
                let c = sample[k]
                let s = leadingScalar(c)
                if let q = quote {
                    if s == q {
                        quote = nil
                        expectingAttrValue = false
                        inUnquotedAttrValue = false
                        standaloneSlashBeforeClose = false
                    }
                } else {
                    if expectingAttrValue && (s == "\"" || s == "'") {
                        quote = s
                        expectingAttrValue = false
                        inUnquotedAttrValue = false
                        standaloneSlashBeforeClose = false
                    } else if s == ">" {
                        closedAt = k
                        break
                    } else if s == "<" {
                        break
                    } else if s == "=" {
                        expectingAttrValue = true
                        inUnquotedAttrValue = false
                        standaloneSlashBeforeClose = false
                        hasAttrOrSelfClose = true
                    } else if let sc = s, isHTMLASCIIWhitespace(sc) {
                        inUnquotedAttrValue = false
                        standaloneSlashBeforeClose = false
                    } else if s == "/" && !expectingAttrValue && !inUnquotedAttrValue {
                        standaloneSlashBeforeClose = true
                        hasAttrOrSelfClose = true
                    } else {
                        if expectingAttrValue {
                            expectingAttrValue = false
                            inUnquotedAttrValue = true
                        }
                        standaloneSlashBeforeClose = false
                    }
                }
                k = sample.index(after: k)
            }
            if let closedAt {
                if isRecognized {
                    if isClose {
                        recognizedClose += 1
                        recognizedCloseNames.insert(name)
                        if identifierGluedBareOpenNames.contains(name) {
                            return true
                        }
                    } else {
                        // Discount bare `<A>` / `<P>` / `<T>` immediately glued onto an identifier
                        // (such as `func f<A>(_ xs: Array<A>)` or `Box<P>`) unless paired with a
                        // matching closing tag, while still recognizing HTML tags with attributes,
                        // void `<br>`/`<hr>`, or ordinary standalone `<p>`/`<div>` openings.
                        let isLikelyGenericTypeArg = precededByIdent && !hasAttrOrSelfClose && name != "br" && name != "hr"
                        if isLikelyGenericTypeArg {
                            identifierGluedBareOpenNames.insert(name)
                            if recognizedCloseNames.contains(name) {
                                return true
                            }
                        } else {
                            recognizedOpen += 1
                            if hasAttrOrSelfClose || name == "br" || name == "hr" {
                                recognizedSelfOrAttr += 1
                            }
                        }
                    }
                } else if isCustom {
                    if isClose {
                        customCloseNames.insert(name)
                    } else {
                        customOpenNames.insert(name)
                        if standaloneSlashBeforeClose && hasAttrOrSelfClose {
                            return true
                        }
                    }
                    if customOpenNames.contains(name) && customCloseNames.contains(name) {
                        return true
                    }
                }
                i = sample.index(after: closedAt)
            } else {
                i = j
            }
            if (recognizedOpen >= 1 && recognizedClose >= 1) || recognizedOpen >= 2 || recognizedSelfOrAttr >= 2 {
                return true
            }
        }
        return false
    }

    /// Scrubs HTML into safe, inert structured plain text + a bounded sanitized source snippet.
    public static func render(_ rawHTML: String) -> SafeHTMLPreviewResult {
        let isHTML = looksLikeHTML(rawHTML)
        let inputTruncated = rawHTML.utf8.count > maxInputUTF8Bytes
        let boundedInput = inputTruncated ? boundedUTF8Prefix(rawHTML, maxBytes: maxInputUTF8Bytes) : rawHTML
        let sourceResult = DisplayTextSanitizer.boundedEscaped(boundedInput, maxUTF8Bytes: maxOutputUTF8Bytes)

        guard isHTML else {
            return SafeHTMLPreviewResult(
                plainText: sourceResult.text,
                sourceSnippet: sourceResult.text,
                isHTML: false,
                isTruncated: inputTruncated || sourceResult.isTruncated,
                droppedHiddenContent: false
            )
        }

        var output = String()
        output.reserveCapacity(min(boundedInput.utf8.count, maxOutputUTF8Bytes))
        var i = boundedInput.startIndex
        let end = boundedInput.endIndex
        var skippedNestedStack: [String] = []
        var skippedTagCounts: [String: Int] = [:]
        var skippingHead = false
        var droppedHiddenContent = false
        var lastWasSpace = true
        var consecutiveNewlines = 2

        func appendNewline(maxAllowed: Int = 2) {
            if output.isEmpty { return }
            if consecutiveNewlines < maxAllowed {
                output.append("\n")
                consecutiveNewlines += 1
                lastWasSpace = true
            }
        }

        func appendTextScalar(_ scalar: Unicode.Scalar) {
            if scalar == "\n" || scalar == "\r" || scalar == " " || scalar == "\t" {
                if !lastWasSpace && !output.isEmpty {
                    output.append(" ")
                    lastWasSpace = true
                }
            } else {
                output.unicodeScalars.append(scalar)
                lastWasSpace = false
                consecutiveNewlines = 0
            }
        }

        /// Shared quote-aware tag-boundary scanner honoring HTML5 attribute syntax:
        /// - Quotes only begin an attribute value right after `=` (+ optional HTML5 ASCII whitespace).
        /// - Distinguishes a standalone self-closing `/` before `>` from a `/` inside an unquoted
        ///   attribute value (e.g. `<svg data-id=x/>` is NOT self-closing in HTML5).
        func scanTagBoundary(from start: String.Index) -> (endIndex: String.Index, hasStandaloneTrailingSlash: Bool, sawHiddenDelimiter: Bool) {
            var k = start
            var quote: Unicode.Scalar? = nil
            var expectingAttrValue = false
            var inUnquotedAttrValue = false
            var standaloneSlashBeforeClose = false
            var sawHidden = false
            while k < end {
                let c = boundedInput[k]
                let firstScalar = leadingScalar(c)
                if let q = quote {
                    if firstScalar == q {
                        quote = nil
                        expectingAttrValue = false
                        inUnquotedAttrValue = false
                        standaloneSlashBeforeClose = false
                        if c.unicodeScalars.count > 1 { sawHidden = true }
                    } else if firstScalar == ">" {
                        sawHidden = true
                    }
                } else {
                    if expectingAttrValue && (firstScalar == "\"" || firstScalar == "'") {
                        quote = firstScalar
                        expectingAttrValue = false
                        inUnquotedAttrValue = false
                        standaloneSlashBeforeClose = false
                        if c.unicodeScalars.count > 1 { sawHidden = true }
                    } else if firstScalar == ">" {
                        if c.unicodeScalars.count > 1 { sawHidden = true }
                        return (boundedInput.index(after: k), standaloneSlashBeforeClose, sawHidden)
                    } else if firstScalar == "=" {
                        expectingAttrValue = true
                        inUnquotedAttrValue = false
                        standaloneSlashBeforeClose = false
                    } else if let s = firstScalar, isHTMLASCIIWhitespace(s) {
                        // Keep `expectingAttrValue` intact across ASCII whitespace after `=`,
                        // while ending any unquoted attribute value.
                        inUnquotedAttrValue = false
                        standaloneSlashBeforeClose = false
                    } else if firstScalar == "/" && !expectingAttrValue && !inUnquotedAttrValue {
                        standaloneSlashBeforeClose = true
                    } else {
                        if expectingAttrValue {
                            expectingAttrValue = false
                            inUnquotedAttrValue = true
                        }
                        standaloneSlashBeforeClose = false
                    }
                }
                k = boundedInput.index(after: k)
            }
            return (end, false, true)
        }

        /// HTML5 raw-text scanner for `<script>` / `<style>`: ignores quotes and arbitrary `<`
        /// expressions inside JS/CSS, terminating strictly at the matching case-insensitive `</tagName`
        /// and using the shared quote-aware tag-boundary scanner for any end-tag attributes.
        func scanPastRawTextEndTag(_ tagName: String, from start: String.Index) -> String.Index {
            let needle = "</" + tagName
            var cursor = start
            while cursor < end {
                if leadingScalar(boundedInput[cursor]) == "<" {
                    let afterNeedle = boundedInput.index(cursor, offsetBy: needle.count, limitedBy: end)
                    if let afterNeedle, boundedInput[cursor..<afterNeedle].lowercased() == needle {
                        if afterNeedle == end || isTagNameTerminator(boundedInput[afterNeedle]) {
                            return scanTagBoundary(from: afterNeedle).endIndex
                        }
                    }
                }
                cursor = boundedInput.index(after: cursor)
            }
            return end
        }

        while i < end && output.utf8.count <= maxOutputUTF8Bytes + 256 {
            let ch = boundedInput[i]

            if leadingScalar(ch) == "<" {
                // HTML comment <!-- ... --> (including HTML5 abrupt-closing empty comments <!--> and <!--->)
                // Matched at the Unicode scalar level so combining marks after `<!--` or `-->` still follow HTML5.
                if let openMatch = advanceMatchingASCIIScalars("<!--", in: boundedInput, from: i) {
                    droppedHiddenContent = true
                    let afterOpen = openMatch.index
                    if !openMatch.consumedCombiningSuffix && afterOpen < end && leadingScalar(boundedInput[afterOpen]) == ">" {
                        i = boundedInput.index(after: afterOpen)
                    } else if !openMatch.consumedCombiningSuffix,
                              let dashMatch = advanceMatchingASCIIScalars("-", in: boundedInput, from: afterOpen),
                              !dashMatch.consumedCombiningSuffix,
                              dashMatch.index < end && leadingScalar(boundedInput[dashMatch.index]) == ">" {
                        i = boundedInput.index(after: dashMatch.index)
                    } else {
                        var j = afterOpen
                        while j < end {
                            if let closeMatch = advanceMatchingASCIIScalars("--", in: boundedInput, from: j),
                               !closeMatch.consumedCombiningSuffix,
                               closeMatch.index < end && leadingScalar(boundedInput[closeMatch.index]) == ">" {
                                j = boundedInput.index(after: closeMatch.index)
                                break
                            }
                            j = boundedInput.index(after: j)
                        }
                        i = j
                    }
                    continue
                }

                // Parse tag header `<[/]name ... >`; literal `<` comparisons (e.g. `a < b`) must
                // remain visible text unless followed by a valid HTML tag name start (ASCII alpha).
                var j = boundedInput.index(after: i)
                var isClose = false
                if j < end && boundedInput[j] == "/" {
                    isClose = true
                    j = boundedInput.index(after: j)
                } else if j < end && boundedInput[j] == "!" {
                    // DOCTYPE / declaration: skip to matching `>`
                    droppedHiddenContent = true
                    while j < end && leadingScalar(boundedInput[j]) != ">" { j = boundedInput.index(after: j) }
                    i = j < end ? boundedInput.index(after: j) : end
                    continue
                }
                let nameStart = j
                guard j < end, isASCIIAlpha(boundedInput[j]) else {
                    if !skippingHead && skippedNestedStack.isEmpty {
                        appendTextScalar("<")
                    }
                    i = boundedInput.index(after: i)
                    continue
                }
                while j < end && isASCIITagChar(boundedInput[j]) { j = boundedInput.index(after: j) }
                if j < end, !isTagNameTerminator(boundedInput[j]) {
                    if !skippingHead && skippedNestedStack.isEmpty {
                        appendTextScalar("<")
                    }
                    i = boundedInput.index(after: i)
                    continue
                }
                let tagName = boundedInput[nameStart..<j].lowercased()

                let boundary = scanTagBoundary(from: j)
                let tagEnd = boundary.endIndex
                if boundary.sawHiddenDelimiter {
                    droppedHiddenContent = true
                }
                let hasTrailingSlash = boundary.hasStandaloneTrailingSlash
                // Per HTML5, only void elements and foreign-content roots (`svg`, `math`) can
                // self-close; `<iframe/>`, `<template/>`, `<head/>`, `<script/>`, etc. never self-close.
                let isSelfClosing = voidElements.contains(tagName)
                    || (hasTrailingSlash && foreignSelfClosingTags.contains(tagName))

                // Raw-text elements (`<script>`, `<style>`) ignore self-closing `/` per HTML5 and
                // always scan strictly for their matching `</script>` / `</style>` end tag.
                if !isClose && rawTextDroppedTags.contains(tagName) {
                    droppedHiddenContent = true
                    i = scanPastRawTextEndTag(tagName, from: tagEnd)
                    continue
                }

                // Handle `<head>` with HTML5 implicit-close recovery when `<body>` opens without `</head>`.
                if skippingHead {
                    droppedHiddenContent = true
                    if isClose && tagName == "head" {
                        skippingHead = false
                        i = tagEnd
                        continue
                    }
                    if !isClose && tagName == "body" {
                        skippingHead = false
                        i = tagEnd
                        continue
                    }
                    i = tagEnd
                    continue
                }

                // Track nested dropped containers in amortized O(1) per tag via `skippedTagCounts`
                // so malformed mismatched closing tags can never trigger quadratic stack scans.
                if !skippedNestedStack.isEmpty {
                    droppedHiddenContent = true
                    if !isClose && !isSelfClosing && nestedDroppedContainerTags.contains(tagName) {
                        skippedNestedStack.append(tagName)
                        skippedTagCounts[tagName, default: 0] += 1
                    } else if isClose, (skippedTagCounts[tagName] ?? 0) > 0 {
                        while let popped = skippedNestedStack.popLast() {
                            let nextCount = (skippedTagCounts[popped] ?? 1) - 1
                            if nextCount <= 0 {
                                skippedTagCounts.removeValue(forKey: popped)
                            } else {
                                skippedTagCounts[popped] = nextCount
                            }
                            if popped == tagName { break }
                        }
                    }
                    i = tagEnd
                    continue
                }

                if !isClose && tagName == "head" && !isSelfClosing {
                    droppedHiddenContent = true
                    skippingHead = true
                    i = tagEnd
                    continue
                }

                if !isClose && nestedDroppedContainerTags.contains(tagName) {
                    droppedHiddenContent = true
                    if !isSelfClosing {
                        skippedNestedStack.append(tagName)
                        skippedTagCounts[tagName, default: 0] += 1
                    }
                    i = tagEnd
                    continue
                }

                if tagName == "li" && !isClose {
                    appendNewline(maxAllowed: 1)
                    output.append("• ")
                    lastWasSpace = true
                    consecutiveNewlines = 0
                } else if tagName == "hr" && !isClose {
                    appendNewline(maxAllowed: 1)
                    output.append("───")
                    consecutiveNewlines = 0
                    appendNewline(maxAllowed: 1)
                } else if tagName == "td" || tagName == "th" {
                    if !isClose && !lastWasSpace && !output.isEmpty {
                        output.append(" · ")
                        lastWasSpace = true
                    }
                } else if blockBreakTags.contains(tagName) {
                    appendNewline(maxAllowed: (tagName == "br" || tagName == "tr") ? 1 : 2)
                }

                i = tagEnd
                continue
            }

            if skippingHead || !skippedNestedStack.isEmpty {
                droppedHiddenContent = true
                i = boundedInput.index(after: i)
                continue
            }

            if ch == "&" {
                if let (decoded, afterEntity) = decodeEntity(in: boundedInput, from: i) {
                    if let scalar = decoded {
                        appendTextScalar(scalar)
                    } else {
                        droppedHiddenContent = true
                    }
                    i = afterEntity
                    continue
                }
            }

            for scalar in String(ch).unicodeScalars {
                appendTextScalar(scalar)
            }
            i = boundedInput.index(after: i)
        }

        let trimmedPlain = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let boundedPlain = DisplayTextSanitizer.boundedEscaped(trimmedPlain, maxUTF8Bytes: maxOutputUTF8Bytes)
        return SafeHTMLPreviewResult(
            plainText: boundedPlain.text,
            sourceSnippet: sourceResult.text,
            isHTML: true,
            isTruncated: inputTruncated || boundedPlain.isTruncated || sourceResult.isTruncated,
            droppedHiddenContent: droppedHiddenContent
        )
    }

    /// Decodes a single HTML entity starting at `&`. Returns `(nil, afterSemi)` when a valid numeric
    /// entity encodes a forbidden/dangerous scalar (NUL, control, surrogate, bidi, or zero-width spoof)
    /// so it is stripped instead of passing through literally or as an invisible control!
    private static func decodeEntity(in text: String, from start: String.Index) -> (Unicode.Scalar?, String.Index)? {
        let afterAmp = text.index(after: start)
        guard afterAmp < text.endIndex else { return nil }
        var semi = afterAmp
        var steps = 0
        while semi < text.endIndex && steps < 12 {
            if text[semi] == ";" { break }
            if text[semi] == " " || text[semi] == "\n" || text[semi] == "<" || text[semi] == "&" { return nil }
            semi = text.index(after: semi)
            steps += 1
        }
        guard semi < text.endIndex, text[semi] == ";" else { return nil }
        let body = text[afterAmp..<semi]
        let nextIndex = text.index(after: semi)
        guard !body.isEmpty else { return nil }

        if body.hasPrefix("#") {
            let digits = body.dropFirst()
            let parsedValue: UInt32?
            if digits.hasPrefix("x") || digits.hasPrefix("X") {
                let hex = digits.dropFirst()
                guard !hex.isEmpty, hex.unicodeScalars.allSatisfy({
                    ($0.value >= 0x30 && $0.value <= 0x39)
                        || ($0.value >= 0x41 && $0.value <= 0x46)
                        || ($0.value >= 0x61 && $0.value <= 0x66)
                }) else { return (nil, nextIndex) }
                parsedValue = UInt32(hex, radix: 16)
            } else {
                guard !digits.isEmpty, digits.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }) else {
                    return (nil, nextIndex)
                }
                parsedValue = UInt32(digits, radix: 10)
            }
            guard let codePoint = parsedValue else { return (nil, nextIndex) }
            // Strictly reject NUL, surrogates, out-of-range, all Unicode noncharacters
            // (`U+FDD0..U+FDEF` and `U+xFFFE..U+xFFFF`), C0/C1 controls (except \t/\n/\r),
            // bidi overrides/isolates, invisible/format spoofing scalars, and tag/variation selectors.
            if codePoint == 0
                || codePoint > 0x10FFFF
                || (codePoint >= 0xD800 && codePoint <= 0xDFFF)
                || (codePoint >= 0xFDD0 && codePoint <= 0xFDEF)
                || (codePoint & 0xFFFF) >= 0xFFFE
                || DisplayTextSanitizer.shouldEscape(codePoint) {
                return (nil, nextIndex)
            }
            return (Unicode.Scalar(codePoint), nextIndex)
        }

        switch body.lowercased() {
        case "amp": return ("&", nextIndex)
        case "lt": return ("<", nextIndex)
        case "gt": return (">", nextIndex)
        case "quot": return ("\"", nextIndex)
        case "apos": return ("'", nextIndex)
        case "nbsp": return (" ", nextIndex)
        case "mdash": return ("—", nextIndex)
        case "ndash": return ("–", nextIndex)
        case "hellip": return ("…", nextIndex)
        case "copy": return ("©", nextIndex)
        case "reg": return ("®", nextIndex)
        case "trade": return ("™", nextIndex)
        case "bull": return ("•", nextIndex)
        case "middot": return ("·", nextIndex)
        default: return nil
        }
    }

    private static func leadingScalar(_ c: Character) -> Unicode.Scalar? {
        c.unicodeScalars.first
    }

    /// HTML5 ASCII whitespace strictly (`U+0009` TAB, `U+000A` LF, `U+000C` FF, `U+000D` CR, `U+0020` SPACE).
    /// Excludes Unicode whitespace such as `U+00A0` (NBSP) so `</script\u{00A0}>` cannot end raw text early.
    private static func isHTMLASCIIWhitespace(_ s: Unicode.Scalar) -> Bool {
        s.value == 0x09 || s.value == 0x0A || s.value == 0x0C || s.value == 0x0D || s.value == 0x20
    }

    private static func isTagNameTerminator(_ c: Character) -> Bool {
        guard let scalar = c.unicodeScalars.first else { return false }
        return scalar == ">" || scalar == "/" || isHTMLASCIIWhitespace(scalar)
    }

    /// Matches an ASCII prefix by Unicode scalars at `start` (handling combining marks attached to
    /// the last scalar, e.g. `<!--\u{0301}`), returning the next `Character`-aligned index and
    /// whether a trailing combining mark was consumed (so `<!--\u{0301}>` does not abruptly close).
    private static func advanceMatchingASCIIScalars(_ ascii: String, in text: String, from start: String.Index) -> (index: String.Index, consumedCombiningSuffix: Bool)? {
        let scalars = text.unicodeScalars
        var sIdx = start
        for expected in ascii.unicodeScalars {
            guard sIdx < scalars.endIndex, scalars[sIdx] == expected else { return nil }
            sIdx = scalars.index(after: sIdx)
        }
        if sIdx < text.endIndex {
            let charRange = text.rangeOfComposedCharacterSequence(at: sIdx)
            if charRange.lowerBound < sIdx {
                return (charRange.upperBound, true)
            }
        }
        return (sIdx, false)
    }

    private static func isASCIIAlpha(_ c: Character) -> Bool {
        guard let scalar = c.unicodeScalars.first, c.unicodeScalars.count == 1 else { return false }
        let v = scalar.value
        return (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
    }

    /// ASCII tag-name continuation characters aligned with `CodeHighlighter.tokenizeHTML`:
    /// ASCII alphanumerics plus `-` (HTML5 custom elements like `<user-card>`), `_`, and `:` (namespaced SVG/XML).
    private static func isASCIITagChar(_ c: Character) -> Bool {
        guard let scalar = c.unicodeScalars.first, c.unicodeScalars.count == 1 else { return false }
        let v = scalar.value
        return (v >= 0x41 && v <= 0x5A)
            || (v >= 0x61 && v <= 0x7A)
            || (v >= 0x30 && v <= 0x39)
            || v == 0x2D // '-'
            || v == 0x5F // '_'
            || v == 0x3A // ':'
    }

    private static func boundedUTF8Prefix(_ text: String, maxBytes: Int) -> String {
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
