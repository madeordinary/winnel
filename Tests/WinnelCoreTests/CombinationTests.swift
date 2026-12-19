import XCTest
@testable import WinnelCore
final class CombinationTests: XCTestCase {
    private func entry(_ text: String, kind: ClipKind = .text, url: String? = nil) -> CombinationEntry {
        .init(item: .init(copiedAt: Date(), kind: kind, textPreview: text, payloadByteCount: text.utf8.count, fingerprint: text), payload: .init(representations: [.init(type: "public.utf8-plain-text", data: Data(text.utf8))]), associatedURL: url)
    }
    func testCombinationEligibilityRequiresNonemptyTextOrLinkSelection() {
        XCTAssertFalse(Combination.canCombine([]))
        for kind in [ClipKind.text, .richText, .url] {
            XCTAssertTrue(Combination.canCombine([entry("example", kind: kind).item]))
        }
        XCTAssertTrue(Combination.canCombine([entry("text").item, entry("rich", kind: .richText).item, entry("link", kind: .url).item]))
        for kind in [ClipKind.image, .files] {
            let unsupported = entry("unsupported", kind: kind).item
            XCTAssertFalse(Combination.canCombine([unsupported]))
            XCTAssertFalse(Combination.canCombine([entry("text").item, unsupported]))
        }
    }
    func testExactOrderedPreviewAndJSONEscaping() throws {
        let entries = [entry("a\"b"), entry("line\nnext")]
        XCTAssertEqual(try Combination.preview(entries, format: .newline), "a\"b\nline\nnext")
        XCTAssertEqual(try Combination.preview(entries, format: .bullets), "- a\"b\n- line\n  next")
        let json = try Combination.preview(entries, format: .jsonArray)
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(json.utf8)), ["a\"b", "line\nnext"])
    }
    func testLinksRequireExplicitCitationAndEscapeLabels() throws {
        XCTAssertThrowsError(try Combination.preview([entry("excerpt")], format: .markdownLinks))
        XCTAssertEqual(try Combination.preview([entry("[title]", url: "https://example.com/a(b)")], format: .markdownLinks), "- [\\[title\\]](https://example.com/a%28b%29)")
        XCTAssertThrowsError(try Combination.preview([entry("run", url: "javascript:alert(1)")], format: .markdownLinks))
    }
    func testMixedSelectionFailsRatherThanDiscardingImage() {
        XCTAssertThrowsError(try Combination.preview([entry("text"), entry("image", kind: .image)], format: .newline)) { XCTAssertEqual($0 as? CombinationError, .unsupportedSelection) }
    }
    func testMarkdownLinksUsesExplicitURLForURLClipsAndRejectsMalformedURL() throws {
        let titledURL = CombinationEntry(
            item: .init(copiedAt: Date(), kind: .url, textPreview: "Winnel Docs", payloadByteCount: 32, fingerprint: "fp-url-title"),
            payload: .init(representations: [
                .init(type: "public.utf8-plain-text", data: Data("Winnel Docs".utf8)),
                .init(type: "public.url", data: Data("https://example.com/docs".utf8))
            ])
        )
        XCTAssertEqual(try Combination.preview([titledURL], format: .markdownLinks), "- [Winnel Docs](https://example.com/docs)")
        let paddedURL = CombinationEntry(
            item: .init(copiedAt: Date(), kind: .url, textPreview: "Padded", payloadByteCount: 32, fingerprint: "fp-url-pad"),
            payload: .init(representations: [
                .init(type: "public.utf8-plain-text", data: Data("Padded".utf8)),
                .init(type: "public.url", data: Data("  https://example.com/trimmed  ".utf8))
            ])
        )
        XCTAssertEqual(try Combination.preview([paddedURL], format: .markdownLinks), "- [Padded](https://example.com/trimmed)")
        XCTAssertThrowsError(try Combination.preview([entry("https://", kind: .url)], format: .markdownLinks)) {
            XCTAssertEqual($0 as? CombinationError, .missingLink)
        }
    }
}
