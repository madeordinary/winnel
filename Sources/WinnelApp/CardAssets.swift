import AppKit
import CoreTransferable
import UniformTypeIdentifiers

/// Local-only bounded cache for macOS application icons and file-type icons.
/// Uses bundle identifiers and filename extensions (UTType) only; never reads file contents or hits the network.
@MainActor final class LocalIconCache {
    static let shared = LocalIconCache()
    static let maxEntries = 128

    private var appIcons: [String: NSImage] = [:]
    private var appOrder: [String] = []
    private var fileIcons: [String: NSImage] = [:]
    private var fileOrder: [String] = []
    private lazy var genericAppIcon: NSImage = NSWorkspace.shared.icon(for: .applicationBundle)
    private lazy var genericFileIcon: NSImage = NSWorkspace.shared.icon(for: .data)

    func appIcon(bundleIdentifier: String?) -> NSImage? {
        guard let id = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return nil }
        if let cached = appIcons[id] { return cached }
        let icon: NSImage
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            icon = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            icon = genericAppIcon
        }
        store(icon, forKey: id, in: &appIcons, order: &appOrder)
        return icon
    }

    func fileIcon(displayName: String) -> NSImage {
        let ext = (displayName as NSString).pathExtension.lowercased()
        let key = ext.isEmpty ? "__generic__" : ext
        if let cached = fileIcons[key] { return cached }
        let icon: NSImage
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
            icon = NSWorkspace.shared.icon(for: type)
        } else {
            icon = genericFileIcon
        }
        store(icon, forKey: key, in: &fileIcons, order: &fileOrder)
        return icon
    }

    private func store(_ image: NSImage, forKey key: String, in table: inout [String: NSImage], order: inout [String]) {
        table[key] = image
        order.append(key)
        while order.count > Self.maxEntries {
            let evicted = order.removeFirst()
            table.removeValue(forKey: evicted)
        }
    }
}

/// Process-local opaque drag payload transferring only a clip's UUID plus an in-memory per-launch
/// nonce so external drops cannot forge or trigger Winnel stack mutations.
struct WinnelItemDragID: Codable, Hashable, Transferable, Sendable {
    static let processToken = UUID()
    static let dragContentType = UTType(exportedAs: "org.madeordinary.winnel.item-drag-id", conformingTo: .data)

    let itemID: UUID
    let token: UUID

    init(itemID: UUID, token: UUID = Self.processToken) {
        self.itemID = itemID
        self.token = token
    }

    var isValidLocalDrag: Bool { token == Self.processToken }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: Self.dragContentType)
            .visibility(.ownProcess)
    }
}
