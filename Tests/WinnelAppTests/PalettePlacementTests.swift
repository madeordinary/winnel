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
            let bounds = displays[index].visibleFrame
            XCTAssertEqual(frame.maxY, bounds.maxY - (bounds.height - frame.height) * PalettePlacement.topFraction, accuracy: 0.001)
            XCTAssertTrue(displays[index].visibleFrame.contains(frame))
        }
    }
    func testTinyDisplayClampsToItsVisibleFrameAndNoScreensIsSafe() throws {
        let small = NSRect(x: -200, y: 30, width: 400, height: 300)
        let size = NSSize(width: 900, height: 700)
        XCTAssertEqual(PalettePlacement.frame(size: size, pointer: .zero, displays: [.init(frame: small, visibleFrame: small)]), small)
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
    func testMovedPanelReopensWhereTheUserLeftItClampedToItsDisplay() throws {
        let main = PalettePlacement.Display(frame: .init(x: 0, y: 0, width: 1440, height: 900), visibleFrame: .init(x: 0, y: 0, width: 1440, height: 875), id: "main")
        let side = PalettePlacement.Display(frame: .init(x: 1440, y: 0, width: 1280, height: 800), visibleFrame: .init(x: 1440, y: 0, width: 1280, height: 775), id: "side")
        let size = NSSize(width: 720, height: 480)
        let moved = try XCTUnwrap(PalettePlacement.frame(size: size, pointer: .init(x: 10, y: 10), displays: [main, side], remembered: ["main": .init(x: 40, y: 60)]))
        XCTAssertEqual(moved.origin, NSPoint(x: 40, y: 60))
        let clamped = try XCTUnwrap(PalettePlacement.frame(size: size, pointer: .init(x: 10, y: 10), displays: [main, side], remembered: ["main": .init(x: 1400, y: 800)]))
        XCTAssertTrue(main.visibleFrame.contains(clamped))
        // Another display never inherits the remembered origin.
        let other = try XCTUnwrap(PalettePlacement.frame(size: size, pointer: .init(x: 1500, y: 10), displays: [main, side], remembered: ["main": .init(x: 40, y: 60)]))
        XCTAssertEqual(other.midX, side.visibleFrame.midX)
    }

    func testNearPointerPlacementClampsToDisplayAndIgnoresRememberedHighCenterOrigin() throws {
        let main = PalettePlacement.Display(frame: .init(x: 0, y: 0, width: 1440, height: 900), visibleFrame: .init(x: 0, y: 0, width: 1440, height: 875), id: "main")
        let size = NSSize(width: 780, height: 540)
        let frame = try XCTUnwrap(PalettePlacement.frame(size: size, pointer: .init(x: 1400, y: 860), displays: [main], remembered: ["main": .init(x: 10, y: 10)], mode: .nearPointer))
        XCTAssertTrue(main.visibleFrame.contains(frame))
        XCTAssertEqual(frame.maxX, main.visibleFrame.maxX)
        XCTAssertNotEqual(frame.origin, NSPoint(x: 10, y: 10))
    }

    func testQuickCopyIndexMapsCommandOneThroughNineAndYieldsToComposition() {
        XCTAssertEqual(PaletteKeyboard.quickCopyIndex(keyCode: 18, modifiers: .command, hasMarkedText: false), 0)
        XCTAssertEqual(PaletteKeyboard.quickCopyIndex(keyCode: 25, modifiers: .command, hasMarkedText: false), 8)
        XCTAssertNil(PaletteKeyboard.quickCopyIndex(keyCode: 18, modifiers: .command, hasMarkedText: true))
        XCTAssertNil(PaletteKeyboard.quickCopyIndex(keyCode: 18, modifiers: [.command, .shift], hasMarkedText: false))
        XCTAssertNil(PaletteKeyboard.quickCopyIndex(keyCode: 18, modifiers: [], hasMarkedText: false))
    }
}
