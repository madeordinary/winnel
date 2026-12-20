import AppKit
import CoreTransferable
import UniformTypeIdentifiers
import WinnelCore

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

/// Process-local opaque drag payload transferring a clip's UUID plus an in-memory per-launch
/// nonce and live access generation for internal stack filing/reordering, plus OPTIONAL pure
/// in-memory UTF-8 text/URL export for complete (non-truncated) text/URL clips. Revalidates the
/// active access generation at delivery time so a drag begun before Library Lock delivers empty
/// bytes if dropped after lock. Never writes plaintext temp files to disk and never exports images
/// or file references externally.
struct WinnelItemDragID: Codable, Hashable, Transferable, Sendable {
    static let processToken = UUID()
    static let dragContentType = UTType(exportedAs: "org.madeordinary.winnel.item-drag-id", conformingTo: .data)

    /// Thread-safe process-wide gate updated by `AppModel` whenever the library locks/unlocks,
    /// allowing `Transferable` export closures (which run off `@MainActor`) to fail closed.
    final class AccessGate: @unchecked Sendable {
        static let shared = AccessGate()
        private let lock = NSLock()
        private var currentGeneration: UInt64 = 1
        private var isUnlocked: Bool = true

        func update(unlocked: Bool, generation: UInt64) {
            lock.withLock {
                self.isUnlocked = unlocked
                self.currentGeneration = generation
            }
        }

        func isAuthorized(for generation: UInt64) -> Bool {
            lock.withLock {
                // `generation == 0` is used only by explicit unit-test fixtures that do not bind a session.
                if generation == 0 { return isUnlocked }
                return isUnlocked && currentGeneration == generation
            }
        }
    }

    let itemID: UUID
    let token: UUID
    let accessGeneration: UInt64
    let outboundUTF8: Data?
    let outboundURLData: Data?

    init(itemID: UUID, token: UUID = Self.processToken, accessGeneration: UInt64 = 0, outboundUTF8: Data? = nil, outboundURLData: Data? = nil) {
        self.itemID = itemID
        self.token = token
        self.accessGeneration = accessGeneration
        self.outboundUTF8 = outboundUTF8
        self.outboundURLData = outboundURLData
    }

    init(item: ClipboardItem, accessGeneration: UInt64 = 0, fullText: String? = nil, canonicalPlainText: String? = nil, explicitURL: String? = nil) {
        self.itemID = item.id
        self.token = Self.processToken
        self.accessGeneration = accessGeneration
        switch item.kind {
        case .text, .richText:
            // Prefer canonical `plainText` over synthesized multi-flavor `searchText` so clips carrying
            // distinct UTF-8 and `public.text` flavors never drag synthesized combined lines.
            let inlineSafe: String? = (!item.mayNeedFullPayloadSearch && item.searchTextSynthesized != true) ? item.searchText : nil
            if let complete = canonicalPlainText ?? inlineSafe, !complete.isEmpty {
                self.outboundUTF8 = Data(complete.utf8)
            } else {
                self.outboundUTF8 = nil
            }
            self.outboundURLData = nil
        case .url:
            // Export `.url` ONLY from authoritative `public.url` metadata (persisted on v2 items or
            // hydrated into FullTextSearchIndex). Validate raw strings before trimming spaces so
            // trailing/embedded control characters never slip through.
            let authoritativeURL: String? = {
                for raw in [explicitURL, item.explicitURL].compactMap({ $0 }) {
                    if let valid = LocalLinkInfo.validatedOpenURL(raw) {
                        return valid.absoluteString
                    }
                }
                return nil
            }()
            if let urlString = authoritativeURL {
                self.outboundUTF8 = Data(urlString.utf8)
                self.outboundURLData = Data(urlString.utf8)
            } else if let complete = canonicalPlainText ?? ((!item.mayNeedFullPayloadSearch && item.searchTextSynthesized != true) ? item.searchText : nil), !complete.isEmpty {
                self.outboundUTF8 = Data(complete.utf8)
                self.outboundURLData = nil
            } else {
                self.outboundUTF8 = nil
                self.outboundURLData = nil
            }
        case .image, .files:
            // Never export images or file references via outbound drag (zero temp files).
            self.outboundUTF8 = nil
            self.outboundURLData = nil
        }
    }

    var isValidLocalDrag: Bool { token == Self.processToken && AccessGate.shared.isAuthorized(for: accessGeneration) }

    func authorizedOutboundURLData() -> Data {
        guard AccessGate.shared.isAuthorized(for: accessGeneration), let data = outboundURLData else { return Data() }
        return data
    }

    func authorizedOutboundUTF8Data() -> Data {
        guard AccessGate.shared.isAuthorized(for: accessGeneration), let data = outboundUTF8 else { return Data() }
        return data
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: Self.dragContentType)
            .visibility(.ownProcess)
        DataRepresentation(exportedContentType: .url) { payload in
            payload.authorizedOutboundURLData()
        }
        .exportingCondition { $0.outboundURLData != nil && AccessGate.shared.isAuthorized(for: $0.accessGeneration) }
        DataRepresentation(exportedContentType: .utf8PlainText) { payload in
            payload.authorizedOutboundUTF8Data()
        }
        .exportingCondition { $0.outboundUTF8 != nil && AccessGate.shared.isAuthorized(for: $0.accessGeneration) }
    }
}
