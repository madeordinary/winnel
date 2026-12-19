import XCTest
import Foundation
@testable import WinnelApp

final class LocalizationTests: XCTestCase {
    func testEnglishCatalogLoadsActualResourcesAndPluralCounts() throws {
        XCTAssertEqual(L10n.bundle.localizedString(forKey: "winnel.localization.probe", value: "MISSING", table: nil), "Winnel localization resources loaded")
        XCTAssertEqual(L10n.itemCount(0), "0 items")
        XCTAssertEqual(L10n.itemCount(1), "1 item")
        XCTAssertEqual(L10n.itemCount(2), "2 items")
        let url = try XCTUnwrap(L10n.bundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: "en"))
        let data = try Data(contentsOf: url)
        let table = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
        XCTAssertGreaterThan(table.count, 100)
        for key in table.keys { XCTAssertNotEqual(L10n.bundle.localizedString(forKey: key, value: "\0MISSING", table: nil), "\0MISSING", key) }
    }
    func testLocalizedInterpolationKeepsUserTextAndTypedCounts() {
        let message = "100% %@ %lld café 🐈"
        XCTAssertEqual(String(localized: "Status: \(message)", bundle: L10n.bundle), "Status: " + message)
        for count in [0, 1, 2] {
            XCTAssertEqual(String(localized: "Saved stacks: \(count)", bundle: L10n.bundle), "Saved stacks: \(count)")
        }
    }
    func testStringsdictPluralRulesFormatSingularAndPluralCorrectly() {
        XCTAssertEqual(String(localized: "\(1) snippets", bundle: L10n.bundle), "1 snippet")
        XCTAssertEqual(String(localized: "\(2) snippets", bundle: L10n.bundle), "2 snippets")
        XCTAssertEqual(String(localized: "Pinned, \(1) items", bundle: L10n.bundle), "Pinned, 1 item")
        XCTAssertEqual(String(localized: "Pinned, \(3) items", bundle: L10n.bundle), "Pinned, 3 items")
        XCTAssertEqual(String(localized: "Queue complete: \(1) items copied", bundle: L10n.bundle), "Queue complete: 1 item copied")
        XCTAssertEqual(String(localized: "Queue complete: \(2) items copied", bundle: L10n.bundle), "Queue complete: 2 items copied")
        XCTAssertEqual(String(localized: "Queue complete: \(1) paste requests sent", bundle: L10n.bundle), "Queue complete: 1 paste request sent")
        XCTAssertEqual(String(localized: "Queue complete: \(2) paste requests sent", bundle: L10n.bundle), "Queue complete: 2 paste requests sent")
        XCTAssertEqual(String(localized: "All \(1) items copied. Back lets you copy one again.", bundle: L10n.bundle), "1 item copied. Back lets you copy it again.")
        XCTAssertEqual(String(localized: "All \(2) items copied. Back lets you copy one again.", bundle: L10n.bundle), "All 2 items copied. Back lets you copy one again.")
        XCTAssertEqual(String(localized: "Deleted \(1) items from all app locations.", bundle: L10n.bundle), "Deleted 1 item from all app locations.")
        XCTAssertEqual(String(localized: "Deleted \(2) items from all app locations.", bundle: L10n.bundle), "Deleted 2 items from all app locations.")
    }
}
