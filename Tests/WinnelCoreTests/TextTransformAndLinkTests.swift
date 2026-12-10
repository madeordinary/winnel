import XCTest
@testable import WinnelCore

final class TextTransformAndLinkTests: XCTestCase {
    func testTextTransformsAreDeterministicAndHandleUnicode() {
        XCTAssertEqual(TextTransform.uppercase.apply("hello café"), "HELLO CAFÉ")
        XCTAssertEqual(TextTransform.lowercase.apply("HELLO CAFÉ"), "hello café")
        XCTAssertEqual(TextTransform.titleCase.apply("hello world"), "Hello World")
        XCTAssertEqual(TextTransform.trimWhitespace.apply(" \n\t hello world \r\n "), "hello world")
        XCTAssertEqual(TextTransform.trimWhitespace.apply(""), "")
    }

    func testLocalLinkInfoParsesValidLinksAndRejectsUnsafeSchemes() throws {
        let web = try XCTUnwrap(LocalLinkInfo(rawString: "  https://www.github.com/madeordinary/winnel?tab=readme  "))
        XCTAssertEqual(web.displayHost, "github.com")
        XCTAssertEqual(web.displayPath, "/madeordinary/winnel?tab=readme")
        XCTAssertEqual(web.monogram, "G")
        XCTAssertFalse(web.isMailto)
        XCTAssertEqual(web.validatedURL?.absoluteString, "https://www.github.com/madeordinary/winnel?tab=readme")

        let mail = try XCTUnwrap(LocalLinkInfo(rawString: "mailto:hello@example.invalid"))
        XCTAssertTrue(mail.isMailto)
        XCTAssertEqual(mail.displayHost, "hello@example.invalid")
        XCTAssertNotNil(mail.validatedURL)

        for unsafe in ["", "not a url", "http://", "https:///no-host", "javascript:alert(1)", "file:///etc/passwd", "mailto:", "data:text/plain,hi"] {
            XCTAssertNil(LocalLinkInfo.validatedOpenURL(unsafe), "Must reject \(unsafe)")
        }
    }

    func testClipPayloadURLStringPrefersExplicitURLRepresentationAndKindFiltering() {
        let payload = ClipPayload(representations: [
            .init(type: "public.utf8-plain-text", data: Data("Example Link Title".utf8)),
            .init(type: "public.url", data: Data("https://example.invalid/canonical".utf8)),
            .init(type: "public.png", data: Data([0x89, 0x50]))
        ])
        XCTAssertEqual(payload.urlString, "https://example.invalid/canonical")
        XCTAssertEqual(payload.explicitURLString, "https://example.invalid/canonical")
        XCTAssertEqual(ClipKind.classify(representationTypes: payload.representations.map(\.type), hasFileReferences: false), .url)
        XCTAssertTrue(payload.containsAnyKind([.image]))
        XCTAssertTrue(payload.containsAnyKind([.url]))
        XCTAssertFalse(payload.containsAnyKind([.files]))

        // Malformed public.url must never fall back to companion plain text for explicit Open Link.
        let malformed = ClipPayload(representations: [
            .init(type: "public.url", data: Data([0xFF, 0xFE, 0xFD])),
            .init(type: "public.utf8-plain-text", data: Data("https://example.invalid/from-companion-text".utf8))
        ])
        XCTAssertNil(malformed.explicitURLString)
        XCTAssertEqual(malformed.urlString, "https://example.invalid/from-companion-text")
    }

    func testWave1CaseWhitespaceAndIdentifierTransforms() throws {
        XCTAssertEqual(try TextTransform.singleLine.applyStrict("  hello \n\t  world\r\n  again  "), "hello world again")
        XCTAssertEqual(try TextTransform.camelCase.applyStrict("  hello_world-test name "), "helloWorldTestName")
        XCTAssertEqual(try TextTransform.camelCase.applyStrict("parseHTMLDocument2"), "parseHtmlDocument2")
        XCTAssertEqual(try TextTransform.snakeCase.applyStrict("parseHTMLDocument v2Beta"), "parse_html_document_v2_beta")
        XCTAssertEqual(try TextTransform.kebabCase.applyStrict("My_API Endpoint/v1"), "my-api-endpoint-v1")
    }

    func testLineTransformsHandleCRLFAndTrailingNewlinesDeterministically() throws {
        XCTAssertEqual(try TextTransform.sortLines.applyStrict("b\na\nc"), "a\nb\nc")
        XCTAssertEqual(try TextTransform.sortLines.applyStrict("b\na\n"), "a\nb\n")
        XCTAssertEqual(try TextTransform.sortLines.applyStrict("b\r\na\r\n"), "a\r\nb\r\n")
        XCTAssertEqual(try TextTransform.sortLines.applyStrict("c\r\na\nb\r\n"), "a\nb\nc\n")
        XCTAssertEqual(try TextTransform.deduplicateLines.applyStrict("b\na\nb\nc\na"), "b\na\nc")
        XCTAssertEqual(try TextTransform.deduplicateLines.applyStrict("x\r\ny\r\nx\r\n"), "x\r\ny\r\n")
        XCTAssertEqual(try TextTransform.deduplicateLines.applyStrict("x\r\ny\nx\n"), "x\ny\n")
        XCTAssertEqual(try TextTransform.deduplicateLines.applyStrict(""), "")
    }

    func testJSONTransformsFormatObjectsAndArraysAndRejectScalarsAndInvalidJSON() throws {
        let pretty = try TextTransform.prettyJSON.applyStrict("{\"b\":1,\"a\":\"https://example.invalid/x\"}")
        XCTAssertEqual(pretty, "{\n  \"a\": \"https://example.invalid/x\",\n  \"b\": 1\n}")
        XCTAssertEqual(try TextTransform.minifyJSON.applyStrict(" [ 3 , { \"z\" : 1 , \"a\" : 2 } ] "), "[3,{\"a\":2,\"z\":1}]")

        // Exact 43-digit integer must remain untouched (no Double rounding).
        let hugeInt = "1234567890123456789012345678901234567890123"
        XCTAssertEqual(try TextTransform.prettyJSON.applyStrict("{\"id\":\(hugeInt)}"), "{\n  \"id\": \(hugeInt)\n}")
        XCTAssertEqual(try TextTransform.minifyJSON.applyStrict("{ \"id\" : \(hugeInt) }"), "{\"id\":\(hugeInt)}")

        // Strict RFC 8259: reject bare scalars, trailing commas, leading zeros, and malformed syntax.
        for invalid in ["", "null", "true", "42", "\"just a string\"", "{bad json}", "[1,]", "{\"a\":1,}", "[01]", "[NaN]"] {
            XCTAssertThrowsError(try TextTransform.prettyJSON.applyStrict(invalid), "Must reject \(invalid)") { error in
                XCTAssertEqual(error as? TextTransformError, .invalidJSON)
            }
            XCTAssertThrowsError(try TextTransform.minifyJSON.applyStrict(invalid), "Must reject \(invalid)") { error in
                XCTAssertEqual(error as? TextTransformError, .invalidJSON)
            }
        }

        // Checked output budget during pretty-print expansion.
        let nested = String(repeating: "[", count: 60) + "1" + String(repeating: "]", count: 60)
        XCTAssertThrowsError(try TextTransform.prettyJSON.applyStrict(nested, maxOutputUTF8Bytes: 256)) { error in
            XCTAssertEqual(error as? TextTransformError, .outputTooLarge)
        }
    }

    func testCleanURLPreservesExactEncodingDuplicatesEmptyValuesPlusAndFragment() throws {
        let dirty = "https://example.invalid/path?a=1&UTM_Source=x&a=2&empty=&flag&q=hello+world%2Ftest&fbclid=99&%75tm_medium=paid&si=abc#section-1"
        let cleaned = try TextTransform.cleanURL.applyStrict(dirty)
        XCTAssertEqual(cleaned, "https://example.invalid/path?a=1&a=2&empty=&flag&q=hello+world%2Ftest#section-1")

        // Already-clean URL with empty query `?` must remain untouched verbatim.
        XCTAssertEqual(
            try TextTransform.cleanURL.applyStrict("https://example.invalid/path?#section"),
            "https://example.invalid/path?#section"
        )

        // When all parameters are tracking parameters, omit `?` while keeping fragment verbatim.
        XCTAssertEqual(
            try TextTransform.cleanURL.applyStrict("https://example.invalid/app?twclid=123&gclid=456&ref_src=twsrc#hero"),
            "https://example.invalid/app#hero"
        )
        XCTAssertEqual(
            try TextTransform.cleanURL.applyStrict("https://example.invalid/clean"),
            "https://example.invalid/clean"
        )
        // Edge-case empty segments and separator-heavy queries stream incrementally without [Substring] blowup.
        XCTAssertEqual(
            try TextTransform.cleanURL.applyStrict("https://example.invalid/p?&utm_source=x&b=2#f"),
            "https://example.invalid/p?&b=2#f"
        )
        XCTAssertEqual(
            try TextTransform.cleanURL.applyStrict("https://example.invalid/p?utm_source=x&"),
            "https://example.invalid/p?"
        )
        let sepHeavy = "https://example.invalid/p?" + String(repeating: "&", count: 50_000) + "utm_source=x&keep=1#frag"
        XCTAssertEqual(
            try TextTransform.cleanURL.applyStrict(sepHeavy),
            "https://example.invalid/p?" + String(repeating: "&", count: 50_000) + "keep=1#frag"
        )

        // Prefers explicit URL for `.url` clips and never falls back to companion plain text when explicitURL is nil.
        XCTAssertEqual(
            try TextTransform.cleanURL.applyStrict("Friendly Title", explicitURL: "https://example.invalid/x?utm_campaign=z&k=1", isURLClip: true),
            "https://example.invalid/x?k=1"
        )
        XCTAssertThrowsError(
            try TextTransform.cleanURL.applyStrict("https://example.invalid/companion", explicitURL: nil, isURLClip: true)
        ) { error in
            XCTAssertEqual(error as? TextTransformError, .invalidURL)
        }

        for unsafe in ["", "not a url", "javascript:alert(1)?utm_source=x", "file:///etc/passwd?fbclid=1", "mailto:hi@example.invalid", "https://", "https://example.invalid/a b"] {
            XCTAssertThrowsError(try TextTransform.cleanURL.applyStrict(unsafe), "Must reject \(unsafe)") { error in
                XCTAssertEqual(error as? TextTransformError, .invalidURL)
            }
        }
    }

    func testURLToMarkdownLinkValidatesAndEscapesBracketsAndParentheses() throws {
        XCTAssertEqual(
            try TextTransform.urlToMarkdownLink.applyStrict("https://en.wikipedia.org/wiki/Swift_(language)"),
            "[en.wikipedia.org/wiki/Swift_(language)](https://en.wikipedia.org/wiki/Swift_%28language%29)"
        )
        XCTAssertEqual(
            try TextTransform.urlToMarkdownLink.applyStrict("Docs [v2] \\ Guide", explicitURL: "https://example.invalid/docs", isURLClip: true),
            "[Docs \\[v2\\] \\\\ Guide](https://example.invalid/docs)"
        )
        XCTAssertThrowsError(try TextTransform.urlToMarkdownLink.applyStrict("javascript:alert(1)")) { error in
            XCTAssertEqual(error as? TextTransformError, .invalidURL)
        }
    }

    func testStripMarkdownHandlesCodeSpansEscapesIntrawordUnderscoresAndFences() throws {
        let input = """
        # Heading ##
        > **Bold** and *italic* and ~~strike~~
        - [x] Read [Winnel](https://example.invalid/a_(b)) and `my_code_var`
        foo_bar_baz and \\*escaped\\* and unmatched *star
        ```swift
        let x_y = **not_bold**
        ```
        """
        let expected = """
        Heading
        Bold and italic and strike
        Read Winnel and my_code_var
        foo_bar_baz and *escaped* and unmatched *star
        let x_y = **not_bold**
        """
        XCTAssertEqual(try TextTransform.stripMarkdown.applyStrict(input), expected)
        XCTAssertEqual(try TextTransform.stripMarkdown.applyStrict("Line 1\r\n**Line 2**\r\n"), "Line 1\r\nLine 2\r\n")
        XCTAssertEqual(try TextTransform.stripMarkdown.applyStrict("Line 1\r\n**Line 2**\nLine 3"), "Line 1\nLine 2\nLine 3")
        XCTAssertEqual(try TextTransform.stripMarkdown.applyStrict("[![build](badge.svg)](https://ci.example.invalid)"), "build")
        XCTAssertEqual(try TextTransform.stripMarkdown.applyStrict("Status: [![CI **pass**](badge.svg)](https://ci.example.invalid/run_(1))"), "Status: CI pass")
        // Trailing backslashes inside code spans are literal; escaped backticks outside code spans stay literal.
        XCTAssertEqual(try TextTransform.stripMarkdown.applyStrict("Use `C:\\` here"), "Use C:\\ here")
        XCTAssertEqual(try TextTransform.stripMarkdown.applyStrict("Path `C:\\\\` and \\\\`code`"), "Path C:\\\\ and \\code")
        XCTAssertEqual(try TextTransform.stripMarkdown.applyStrict("Use \\`not code\\` and \\*escaped\\*"), "Use `not code` and *escaped*")

        // Pathological unmatched delimiters AND overlapping nested link destinations must stay strictly O(n).
        let pathological = String(repeating: "[", count: 20_000) + String(repeating: "*", count: 20_000) + String(repeating: "`", count: 10_000)
        let started = Date()
        let stripped = try TextTransform.stripMarkdown.applyStrict(pathological)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.0)
        XCTAssertEqual(stripped, pathological)

        let overlappingNested = String(repeating: "[", count: 20_000) + String(repeating: "](", count: 20_000) + String(repeating: ")", count: 20_000)
        let nestedStarted = Date()
        let nestedStripped = try TextTransform.stripMarkdown.applyStrict(overlappingNested)
        XCTAssertLessThan(Date().timeIntervalSince(nestedStarted), 2.0)
        XCTAssertEqual(nestedStripped, "")
    }

    func testTransformRejectsOversizedInputAndOutputAndLinearTagPrefix() throws {
        let oversized = String(repeating: "a", count: TextTransform.maxInputUTF8Bytes + 1)
        XCTAssertThrowsError(try TextTransform.uppercase.applyStrict(oversized)) { error in
            XCTAssertEqual(error as? TextTransformError, .inputTooLarge)
        }

        // Universal maxOutputUTF8Bytes enforcement across non-JSON transforms.
        XCTAssertThrowsError(try TextTransform.uppercase.applyStrict("abcdef", maxOutputUTF8Bytes: 4)) { error in
            XCTAssertEqual(error as? TextTransformError, .outputTooLarge)
        }
        let expandingURL = "https://example.invalid/" + String(repeating: "(", count: 60)
        XCTAssertThrowsError(try TextTransform.urlToMarkdownLink.applyStrict(expandingURL, maxOutputUTF8Bytes: 180)) { error in
            XCTAssertEqual(error as? TextTransformError, .outputTooLarge)
        }
        // Production 8 MiB output cap enforced even when input is below the 4 MiB input cap.
        let bigExpandingURL = "https://example.invalid/" + String(repeating: "(", count: 2_500_000)
        XCTAssertThrowsError(try TextTransform.urlToMarkdownLink.applyStrict(bigExpandingURL)) { error in
            XCTAssertEqual(error as? TextTransformError, .outputTooLarge)
        }

        // Leading '#' prefix stripping and incremental tag-input parsing fail fast without unbounded allocation.
        let started = Date()
        XCTAssertEqual(ClipboardAnnotationPolicy.normalizeTag(String(repeating: "#", count: 100_000) + "work"), "work")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
        XCTAssertEqual(try ClipboardAnnotationPolicy.parseTagInput("#release notes, #work #swift"), ["release-notes", "work", "swift"])
        XCTAssertThrowsError(try ClipboardAnnotationPolicy.parseTagInput("#work #swift oops")) { error in
            XCTAssertEqual(error as? LibraryError, .invalidAnnotation)
        }

        let hugeCommaTags = (0..<200_000).map { "t\($0)" }.joined(separator: ",")
        let commaStart = Date()
        XCTAssertThrowsError(try ClipboardAnnotationPolicy.parseTagInput(hugeCommaTags)) { error in
            XCTAssertEqual(error as? LibraryError, .invalidAnnotation)
        }
        XCTAssertLessThan(Date().timeIntervalSince(commaStart), 0.5)

        let hugeHashTags = (0..<200_000).map { "#h\($0)" }.joined(separator: " ")
        let hashStart = Date()
        XCTAssertThrowsError(try ClipboardAnnotationPolicy.parseTagInput(hugeHashTags)) { error in
            XCTAssertEqual(error as? LibraryError, .invalidAnnotation)
        }
        XCTAssertLessThan(Date().timeIntervalSince(hashStart), 0.5)

        let hugeSingleTag = String(repeating: "x", count: 500_000)
        let singleStart = Date()
        XCTAssertThrowsError(try ClipboardAnnotationPolicy.parseTagInput(hugeSingleTag)) { error in
            XCTAssertEqual(error as? LibraryError, .invalidAnnotation)
        }
        XCTAssertLessThan(Date().timeIntervalSince(singleStart), 0.5)
    }

    func testSortLinesAndJSONKeySortHonorTaskCancellationMidComparator() async {
        final class ComparisonGate: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            private var onCancel: (@Sendable () -> Void)?
            var comparisons: Int { lock.withLock { count } }
            func setCancel(_ action: @escaping @Sendable () -> Void) { lock.withLock { onCancel = action } }
            func step() {
                let trigger: (@Sendable () -> Void)? = lock.withLock {
                    count += 1
                    return count == 500 ? onCancel : nil
                }
                trigger?()
            }
        }

        // 1. Sort Lines stops inside comparator at the 1,024-comparison boundary, far below the ~100k full sort.
        let lines = (0..<10_000).map { String(format: "line-%05d", 10_000 - $0) }
        let lineGate = ComparisonGate()
        let (lineStream, lineStart) = AsyncStream<Void>.makeStream()
        let lineTask = Task.detached { () throws -> [String] in
            for await _ in lineStream { break }
            return try TextTransform.sortLineArray(lines) { lineGate.step() }
        }
        lineGate.setCancel { lineTask.cancel() }
        lineStart.finish()
        do {
            _ = try await lineTask.value
            XCTFail("Cancelled sortLines task must throw CancellationError")
        } catch is CancellationError {
            XCTAssertGreaterThanOrEqual(lineGate.comparisons, 1_024, "Comparator must have run past comparison 500 to hit cancellation check")
            XCTAssertLessThan(lineGate.comparisons, 3_000, "Comparator must abort promptly instead of completing the full sort")
        } catch {
            XCTFail("Unexpected error from cancelled sortLines: \(error)")
        }

        // 2. StrictJSONFormatter object key sorting also stops early inside its comparator on cancellation.
        let jsonEntries = (0..<5_000).map { String(format: "\"k%05d\":%d", 5_000 - $0, $0) }.joined(separator: ",")
        let largeObjectJSON = "{\(jsonEntries)}"
        let jsonGate = ComparisonGate()
        let (jsonStream, jsonStart) = AsyncStream<Void>.makeStream()
        let jsonTask = Task.detached { () throws -> String in
            for await _ in jsonStream { break }
            return try StrictJSONFormatter.format(largeObjectJSON, pretty: true, maxOutputUTF8Bytes: TextTransform.maxOutputUTF8Bytes) {
                jsonGate.step()
            }
        }
        jsonGate.setCancel { jsonTask.cancel() }
        jsonStart.finish()
        do {
            _ = try await jsonTask.value
            XCTFail("Cancelled JSON key sort must throw CancellationError")
        } catch is CancellationError {
            XCTAssertGreaterThanOrEqual(jsonGate.comparisons, 1_024)
            XCTAssertLessThan(jsonGate.comparisons, 3_000)
        } catch {
            XCTFail("Unexpected error from cancelled JSON key sort: \(error)")
        }
    }
}
