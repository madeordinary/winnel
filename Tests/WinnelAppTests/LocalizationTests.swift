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
}
