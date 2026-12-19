import Carbon
import XCTest
@testable import WinnelPlatform

final class PasteTargetTests: XCTestCase {
    @MainActor func testFocusAwayAndBackCannotRestoreValidity() {
        let observation = TargetObservationState()
        var callbackCount = 0
        observation.onInvalidated = { callbackCount += 1 }
        XCTAssertFalse(observation.changed)
        observation.invalidate() // focus/caret moved away
        observation.invalidate() // focus/caret returned
        XCTAssertTrue(observation.changed)
        XCTAssertEqual(callbackCount, 1, "Invalidation callback must fire exactly once on first transition")
    }

    func testCompatibilityRequiresExactObservedVersionAndBuild() {
        let unobserved = PasteCompatibilityRule(bundleIdentifier: "synthetic.app", role: "AXTextArea")
        XCTAssertFalse(unobserved.matches(bundle: "synthetic.app", role: "AXTextArea", version: "1", build: "1"))
        let observed = PasteCompatibilityRule(bundleIdentifier: "synthetic.app", role: "AXTextArea", testedAppVersion: "1", testedAppBuild: "10")
        XCTAssertTrue(observed.matches(bundle: "synthetic.app", role: "AXTextArea", version: "1", build: "10"))
        XCTAssertFalse(observed.matches(bundle: "synthetic.app", role: "AXTextArea", version: "1", build: "11"))
        XCTAssertFalse(observed.matches(bundle: "synthetic.app", role: "AXTextField", version: "1", build: "10"))
    }

    func testKeyboardLayoutCommandVResolverRejectsEmptyOrTruncatedData() {
        XCTAssertNil(KeyboardLayoutCommandVResolver.resolveCommandVKeyCode(layoutData: Data(), keyboardType: UInt32(LMGetKbdType())))
        XCTAssertNil(KeyboardLayoutCommandVResolver.resolveCommandVKeyCode(layoutData: Data(repeating: 0, count: 8), keyboardType: UInt32(LMGetKbdType())))
    }

    func testKeyboardLayoutCommandVResolverMatchesUSAndDvorakCommandLayer() throws {
        func layoutData(for sourceID: String) -> Data? {
            let filter = [kTISPropertyInputSourceID as String: sourceID] as CFDictionary
            guard let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource],
                  let source = list.first,
                  let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
            return Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        }
        let kbdType = UInt32(LMGetKbdType())
        guard let usData = layoutData(for: "com.apple.keylayout.US") else {
            throw XCTSkip("TIS input source service unavailable in this sandbox")
        }
        XCTAssertEqual(KeyboardLayoutCommandVResolver.resolveCommandVKeyCode(layoutData: usData, keyboardType: kbdType), 9)
        if let dvorakData = layoutData(for: "com.apple.keylayout.Dvorak") {
            let keyCode = KeyboardLayoutCommandVResolver.resolveCommandVKeyCode(layoutData: dvorakData, keyboardType: kbdType)
            XCTAssertNotNil(keyCode)
            XCTAssertNotEqual(keyCode, 9, "Dvorak keycode 9 is '.', NOT 'v'; resolver must not hardcode US keycode 9")
        }
        if let dvorakQwertyData = layoutData(for: "com.apple.keylayout.DVORAK-QWERTYCMD") {
            XCTAssertEqual(KeyboardLayoutCommandVResolver.resolveCommandVKeyCode(layoutData: dvorakQwertyData, keyboardType: kbdType), 9, "Dvorak-Qwerty⌘ maps Command-layer 'v' to keycode 9")
        }
        if let frenchData = layoutData(for: "com.apple.keylayout.French") {
            XCTAssertEqual(KeyboardLayoutCommandVResolver.resolveCommandVKeyCode(layoutData: frenchData, keyboardType: kbdType), 9)
        }
    }
}
