import XCTest
import WinnelCore

final class ColorLiteralTests: XCTestCase {
    func testShortAndSixDigitLiteralsHaveIdenticalSRGBChannels() throws {
        let short = try XCTUnwrap(ColorLiteral(hexLiteral: "#aB3"))
        XCTAssertEqual(short, ColorLiteral(hexLiteral: "#AAbb33"))
        XCTAssertEqual(short.red, 170.0 / 255)
        XCTAssertEqual(short.green, 187.0 / 255)
        XCTAssertEqual(short.blue, 51.0 / 255)
        XCTAssertEqual(short.alpha, 1)
        XCTAssertEqual(ColorLiteral(hexLiteral: "#000")?.red, 0)
        XCTAssertEqual(ColorLiteral(hexLiteral: "#ffffff")?.blue, 1)
    }

    func testEightDigitsUseTrailingAlphaAndOnlySurroundingWhitespaceIsTrimmed() throws {
        let color = try XCTUnwrap(ColorLiteral(hexLiteral: " \n\t#12Ab3480\r\n"))
        XCTAssertEqual(color.red, 18.0 / 255)
        XCTAssertEqual(color.green, 171.0 / 255)
        XCTAssertEqual(color.blue, 52.0 / 255)
        XCTAssertEqual(color.alpha, 128.0 / 255)
        XCTAssertEqual(ColorLiteral(hexLiteral: "#12345600")?.alpha, 0)
        XCTAssertEqual(ColorLiteral(hexLiteral: "#123456FF")?.alpha, 1)
    }

    func testRejectsIncompleteInvalidAndInferredColors() {
        for text in ["", "#", "#12", "#1234", "#12345", "#1234567", "#123456789", "#GG0000", "123456", "0x123456", "red", "rgb(1, 2, 3)", "Use #123456", "#123456 and #abcdef", "#12 3456", "#１２３", "#123456\u{202E}"] {
            XCTAssertNil(ColorLiteral(hexLiteral: text), "Must not recognize \(text.debugDescription)")
        }
    }

    func testFormatsHexRgbHslCmykAndCompositedContrast() throws {
        let lilac = try XCTUnwrap(ColorLiteral(hexLiteral: "#c19afa"))
        XCTAssertEqual(lilac.hexString, "#C19AFA")
        XCTAssertEqual(lilac.rgbString, "rgb(193, 154, 250)")
        XCTAssertEqual(lilac.hslString, "hsl(264, 91%, 79%)")
        XCTAssertEqual(lilac.cmykString, "cmyk(23%, 38%, 0%, 2%)")
        XCTAssertTrue(lilac.prefersDarkForeground())

        let gray = try XCTUnwrap(ColorLiteral(hexLiteral: "#AAAAAA"))
        XCTAssertTrue(gray.prefersDarkForeground(), "WCAG contrast against #AAAAAA must pick dark text")

        let navy = try XCTUnwrap(ColorLiteral(hexLiteral: "#2A28AB"))
        XCTAssertFalse(navy.prefersDarkForeground())

        // Semi-transparent white over a dark card stays dark after compositing, so white text wins.
        let faintWhite = try XCTUnwrap(ColorLiteral(hexLiteral: "#FFFFFF20"))
        XCTAssertTrue(faintWhite.hasExplicitAlpha)
        XCTAssertEqual(faintWhite.hexString, "#FFFFFF20")
        XCTAssertFalse(faintWhite.prefersDarkForeground(overRed: 0.118, green: 0.118, blue: 0.133))
        XCTAssertTrue(faintWhite.prefersDarkForeground(overRed: 1.0, green: 1.0, blue: 1.0))
        XCTAssertEqual(faintWhite.rgbString, "rgba(255, 255, 255, 0.13)")
        XCTAssertEqual(faintWhite.hslString, "hsla(0, 0%, 100%, 0.13)")
    }
}
