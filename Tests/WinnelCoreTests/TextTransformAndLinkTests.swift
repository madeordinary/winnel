import XCTest
import WinnelCore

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
}
