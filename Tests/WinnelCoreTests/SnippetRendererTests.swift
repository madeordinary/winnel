import XCTest
import WinnelCore

final class SnippetRendererTests: XCTestCase {
    private let fixedDate = Date(timeIntervalSince1970: 1_765_320_600) // 2025-12-09 22:50:00 UTC

    func testContainsClipboardPlaceholderDetectsOnlyExactToken() {
        XCTAssertTrue(SnippetRenderer.containsClipboardPlaceholder("Prefix {{clipboard}} suffix"))
        XCTAssertTrue(SnippetRenderer.containsClipboardPlaceholder("{{foo {{clipboard}}"))
        XCTAssertTrue(SnippetRenderer.containsClipboardPlaceholder("{{{clipboard}}"))
        XCTAssertFalse(SnippetRenderer.containsClipboardPlaceholder("Daily note {{date}} {{time}} {{datetime}}"))
        XCTAssertFalse(SnippetRenderer.containsClipboardPlaceholder("{{CLIPBOARD}}"))
        XCTAssertFalse(SnippetRenderer.containsClipboardPlaceholder("{{ clipboard }}"))
        XCTAssertFalse(SnippetRenderer.containsClipboardPlaceholder("{{{clipboard}"))
    }

    func testTripleBracesAndNestedOpenDelimitersAgreeBetweenDetectionAndRender() throws {
        let context = SnippetRenderContext(
            now: fixedDate,
            timeZone: TimeZone(secondsFromGMT: 0)!,
            clipboardPlainText: "CLIP"
        )
        XCTAssertEqual(try SnippetRenderer.render("{{{clipboard}}", context: context), "{CLIP")
        XCTAssertEqual(try SnippetRenderer.render("{{{{date}}}}", context: context), "{{2025-12-09}}")
        XCTAssertEqual(try SnippetRenderer.render("{{{clipboard}", context: context), "{{{clipboard}")
    }

    func testSinglePassNonRecursiveExpansionAndSingleClockSnapshot() throws {
        let context = SnippetRenderContext(
            now: fixedDate,
            timeZone: TimeZone(secondsFromGMT: 0)!,
            locale: Locale(identifier: "en_US_POSIX"),
            clipboardPlainText: "Literal {{date}} and {{clipboard}} and {{time}}"
        )
        let template = "Date={{date}} | Time={{time}} | DT={{datetime}} | Clip={{clipboard}} | Again={{date}}"
        let rendered = try SnippetRenderer.render(template, context: context)
        XCTAssertEqual(
            rendered,
            "Date=2025-12-09 | Time=22:50 | DT=2025-12-09 22:50 | Clip=Literal {{date}} and {{clipboard}} and {{time}} | Again=2025-12-09"
        )
    }

    func testUnknownAndUnclosedPlaceholdersRemainLiteralAndNestedOpenStillExpands() throws {
        let context = SnippetRenderContext(
            now: fixedDate,
            timeZone: TimeZone(secondsFromGMT: 0)!,
            clipboardPlainText: "clip"
        )
        XCTAssertEqual(
            try SnippetRenderer.render("Keep {{unknown}} and {{unclosed", context: context),
            "Keep {{unknown}} and {{unclosed"
        )
        XCTAssertEqual(
            try SnippetRenderer.render("Prefix {{ {{date}} suffix", context: context),
            "Prefix {{ 2025-12-09 suffix"
        )
    }

    func testMissingClipboardThrowsWithoutModifyingOtherBehavior() {
        let context = SnippetRenderContext(
            now: fixedDate,
            timeZone: TimeZone(secondsFromGMT: 0)!,
            clipboardPlainText: nil
        )
        XCTAssertThrowsError(try SnippetRenderer.render("Hello {{clipboard}}", context: context)) { error in
            XCTAssertEqual(error as? SnippetRenderError, .clipboardUnavailable)
        }
        // Templates without {{clipboard}} succeed even with nil clipboardPlainText.
        XCTAssertEqual(
            try? SnippetRenderer.render("Hello {{date}}", context: context),
            "Hello 2025-12-09"
        )
    }

    func testRepeatedClipboardAmplificationStopsAtCheckedByteBudget() {
        let clip = String(repeating: "A", count: 1_024)
        let repeated = String(repeating: "{{clipboard}}", count: 200)
        let context = SnippetRenderContext(
            now: fixedDate,
            timeZone: TimeZone(secondsFromGMT: 0)!,
            clipboardPlainText: clip,
            maxOutputUTF8Bytes: 10_000
        )
        XCTAssertThrowsError(try SnippetRenderer.render(repeated, context: context)) { error in
            XCTAssertEqual(error as? SnippetRenderError, .outputTooLarge)
        }
        // Exact boundary succeeds.
        let exactContext = SnippetRenderContext(
            now: fixedDate,
            timeZone: TimeZone(secondsFromGMT: 0)!,
            clipboardPlainText: "12345",
            maxOutputUTF8Bytes: 10
        )
        XCTAssertEqual(try? SnippetRenderer.render("{{clipboard}}{{clipboard}}", context: exactContext), "1234512345")
        XCTAssertThrowsError(try SnippetRenderer.render("{{clipboard}}{{clipboard}}!", context: exactContext)) { error in
            XCTAssertEqual(error as? SnippetRenderError, .outputTooLarge)
        }
    }

    func testPromptArgumentsParseDeduplicateAndExpandSinglePassWithoutRecursion() throws {
        let template = "Hi {{prompt:Customer}}, ticket {{prompt:Ticket}} for {{prompt:Customer}} on {{date}}."
        XCTAssertFalse(SnippetRenderer.containsClipboardPlaceholder(template))
        XCTAssertEqual(SnippetRenderer.promptNames(in: template), ["Customer", "Ticket"])

        // Missing prompt value fails cleanly.
        XCTAssertThrowsError(try SnippetRenderer.render(
            template,
            context: SnippetRenderContext(now: fixedDate, timeZone: TimeZone(secondsFromGMT: 0)!, promptValues: ["Customer": "Ada"])
        )) { error in
            XCTAssertEqual(error as? SnippetRenderError, .missingPromptValue("Ticket"))
        }

        // Single-pass: prompt values containing {{clipboard}} or {{date}} stay literal and never recurse.
        let rendered = try SnippetRenderer.render(
            template,
            context: SnippetRenderContext(
                now: fixedDate,
                timeZone: TimeZone(secondsFromGMT: 0)!,
                clipboardPlainText: nil,
                promptValues: ["Customer": "Ada {{clipboard}}", "Ticket": "#42 {{date}}"]
            )
        )
        XCTAssertEqual(rendered, "Hi Ada {{clipboard}}, ticket #42 {{date}} for Ada {{clipboard}} on 2025-12-09.")

        // Malformed, empty, newline, or overlong (>64 bytes) prompt tokens stay literal.
        let longName = String(repeating: "x", count: SnippetRenderer.maxPromptNameUTF8Bytes + 1)
        let malformed = "{{prompt:}} {{prompt:bad\nname}} {{prompt:\(longName)}} {{prompt:ok}}"
        XCTAssertEqual(SnippetRenderer.promptNames(in: malformed), ["ok"])

        // Distinct prompts are bounded at maxDistinctPrompts (16).
        let twenty = (1...20).map { "{{prompt:Arg\($0)}}" }.joined(separator: " ")
        XCTAssertEqual(SnippetRenderer.promptNames(in: twenty).count, SnippetRenderer.maxDistinctPrompts)
    }
}
