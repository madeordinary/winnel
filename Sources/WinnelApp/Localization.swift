import Foundation

/// Packaged apps use only their sealed Resources directory. SwiftPM's generated accessor
/// may fall back to an absolute build path; use it only for tests and command-line builds.
enum L10n {
    static func itemCount(_ count: Int) -> String { String(localized: "\(count) items", bundle: bundle) }
    static let bundle: Bundle = {
        if Bundle.main.bundleURL.pathExtension == "app" {
            if let url = Bundle.main.resourceURL?.appendingPathComponent("Winnel_WinnelApp.bundle"), let bundle = Bundle(url: url) { return bundle }
            return Bundle.main // English source literals remain usable if packaging is damaged.
        }
        return .module
    }()
    static func verifyPackagedResources() -> Bool {
        guard let resources = Bundle.main.resourceURL,
              bundle.bundleURL.standardizedFileURL.path.hasPrefix(resources.standardizedFileURL.path + "/"),
              bundle.localizedString(forKey: "winnel.localization.probe", value: "MISSING", table: nil) == "Winnel localization resources loaded",
              let url = bundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: "en"),
              let data = try? Data(contentsOf: url),
              let dictionary = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: String],
              dictionary.count > 100, itemCount(1) == "1 item" else { return false }
        return dictionary.keys.allSatisfy { bundle.localizedString(forKey: $0, value: "\0MISSING", table: nil) != "\0MISSING" }
    }
}
