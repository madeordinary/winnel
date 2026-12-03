import Foundation

/// Packaged apps use only their sealed Resources directory. Tests and command-line builds find the
/// resource bundle SwiftPM places beside the built products. SwiftPM's generated `Bundle.module` is
/// never referenced: it falls back to an absolute build path, which would be compiled into the binary.
enum L10n {
    private final class BundleFinder {}
    private static let resourceBundleName = "Winnel_WinnelApp.bundle"
    static func itemCount(_ count: Int) -> String { String(localized: "\(count) items", bundle: bundle) }
    static let bundle: Bundle = {
        if Bundle.main.bundleURL.pathExtension == "app" {
            if let url = Bundle.main.resourceURL?.appendingPathComponent(resourceBundleName), let bundle = Bundle(url: url) { return bundle }
            return Bundle.main // English source literals remain usable if packaging is damaged.
        }
        let code = Bundle(for: BundleFinder.self).bundleURL
        for directory in [Bundle.main.bundleURL, code, code.deletingLastPathComponent()] {
            if let bundle = Bundle(url: directory.appendingPathComponent(resourceBundleName)) { return bundle }
        }
        return Bundle.main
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
