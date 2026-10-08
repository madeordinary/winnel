import XCTest
import AppKit
@testable import WinnelApp

final class PalettePlacementTests: XCTestCase {
    func testPlacementUsesPointerDisplayVisibleFrameAndPrimaryFallback() throws {
        let displays: [PalettePlacement.Display] = [
            .init(frame: .init(x: 0, y: 0, width: 1440, height: 900), visibleFrame: .init(x: 70, y: 0, width: 1370, height: 875)),
            .init(frame: .init(x: -1920, y: 0, width: 1920, height: 1080), visibleFrame: .init(x: -1920, y: 50, width: 1920, height: 1000)),
            .init(frame: .init(x: 0, y: 900, width: 1440, height: 900), visibleFrame: .init(x: 0, y: 900, width: 1440, height: 860))
        ]
        let size = NSSize(width: 760, height: 620)
        for (point, index) in [(NSPoint(x: -1, y: 400), 1), (.init(x: 0, y: 400), 0), (.init(x: 100, y: 900), 2), (.init(x: 2000, y: 2000), 0)] {
            let frame = try XCTUnwrap(PalettePlacement.frame(size: size, pointer: point, displays: displays))
            XCTAssertEqual(frame.midX, displays[index].visibleFrame.midX)
            XCTAssertEqual(frame.midY, displays[index].visibleFrame.midY)
            XCTAssertTrue(displays[index].visibleFrame.contains(frame))
        }
    }
    func testTinyDisplayClampsWithoutChangingPreferredSizeAndNoScreensIsSafe() throws {
        let small = NSRect(x: -200, y: 30, width: 400, height: 300)
        let size = NSSize(width: 900, height: 700)
        XCTAssertEqual(PalettePlacement.frame(size: size, pointer: .zero, displays: [.init(frame: small, visibleFrame: small)]), small)
        XCTAssertEqual(size, NSSize(width: 900, height: 700))
        XCTAssertNil(PalettePlacement.frame(size: size, pointer: .zero, displays: []))
    }
    func testShiftReturnRoutingDoesNotCaptureOtherModifiersOrInputComposition() {
        XCTAssertTrue(PaletteKeyboard.copiesPlainText(keyCode: 36, modifiers: .shift, hasMarkedText: false))
        XCTAssertTrue(PaletteKeyboard.copiesPlainText(keyCode: 76, modifiers: [.shift, .numericPad], hasMarkedText: false))
        for modifiers: NSEvent.ModifierFlags in [[], .command, [.shift, .command], [.shift, .option]] {
            XCTAssertFalse(PaletteKeyboard.copiesPlainText(keyCode: 36, modifiers: modifiers, hasMarkedText: false))
        }
        XCTAssertFalse(PaletteKeyboard.copiesPlainText(keyCode: 36, modifiers: .shift, hasMarkedText: true))
    }
}
