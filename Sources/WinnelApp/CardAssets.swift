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

/// Compact bounded internal drag identifier transferred under `org.madeordinary.winnel.item-drag-id`.
/// Contains ONLY identity, occurrence, process token, and access generation (never multi-megabyte
/// outbound text or URL payloads), allowing receivers to bound bytes strictly before JSON decoding.
struct WinnelInternalDragToken: Codable, Equatable, Sendable {
    static let maxEncodedBytes = 2_048
    let itemID: UUID
    let occurrence: ItemOccurrence?
    let token: UUID
    let accessGeneration: UInt64

    var isValidLocalDrag: Bool {
        token == WinnelItemDragID.processToken
            && WinnelItemDragID.AccessGate.shared.isAuthorized(for: accessGeneration, itemID: itemID, occurrence: occurrence)
    }
}

/// Process-local drag payload with an in-memory per-launch nonce so external apps cannot forge
/// internal stack reorder drags, plus an access-generation-gated outbound text/URL representation
/// that fails closed if the library locks mid-drag. Never writes plaintext temp files to disk and
/// never exports images or file references externally.
struct WinnelItemDragID: Codable, Hashable, Transferable, Sendable {
    static let processToken = UUID()
    static let dragContentType = UTType(exportedAs: "org.madeordinary.winnel.item-drag-id", conformingTo: .data)

    /// Thread-safe process-wide gate updated by `AppModel` whenever the library locks, suspends,
    /// shuts down, or updates live items/retention, allowing `Transferable` export closures (which
    /// run off `@MainActor`) to fail closed on lock, suspension, deletion, mutation, or expiry.
    final class AccessGate: @unchecked Sendable {
        static let shared = AccessGate()
        private let lock = NSLock()
        private var currentGeneration: UInt64 = 1
        private var isUnlocked: Bool = true
        private var liveItemsByID: [UUID: (occurrence: ItemOccurrence, expiresAt: Date?)]? = nil
        private var nowProvider: @Sendable () -> Date = { Date() }

        func setNowProviderForTesting(_ provider: (@Sendable () -> Date)?) {
            lock.withLock {
                self.nowProvider = provider ?? { Date() }
            }
        }

        func update(unlocked: Bool, generation: UInt64) {
            lock.withLock {
                self.isUnlocked = unlocked
                self.currentGeneration = generation
                if !unlocked {
                    self.liveItemsByID = nil
                }
            }
        }

        func updateLiveItems(_ items: [UUID: (occurrence: ItemOccurrence, expiresAt: Date?)]) {
            lock.withLock {
                self.liveItemsByID = items
            }
        }

        static let deniedGenerationSentinel: UInt64 = .max

        func isAuthorized(for generation: UInt64) -> Bool {
            lock.withLock {
                guard generation != Self.deniedGenerationSentinel else { return false }
                // `generation == 0` is used only by explicit unit-test fixtures that do not bind a session.
                if generation == 0 { return isUnlocked }
                return isUnlocked && currentGeneration == generation
            }
        }

        func isAuthorized(for generation: UInt64, itemID: UUID, occurrence: ItemOccurrence?) -> Bool {
            lock.withLock {
                guard generation != Self.deniedGenerationSentinel else { return false }
                if generation == 0 { return isUnlocked }
                guard isUnlocked && currentGeneration == generation else { return false }
                guard let liveItemsByID else { return false }
                guard let entry = liveItemsByID[itemID] else { return false }
                if let occurrence, entry.occurrence != occurrence { return false }
                if let expiresAt = entry.expiresAt, nowProvider() >= expiresAt { return false }
                return true
            }
        }
    }

    let itemID: UUID
    let occurrence: ItemOccurrence?
    let token: UUID
    let accessGeneration: UInt64
    let outboundUTF8: Data?
    let outboundURLData: Data?

    init(itemID: UUID, occurrence: ItemOccurrence? = nil, token: UUID = Self.processToken, accessGeneration: UInt64 = 0, outboundUTF8: Data? = nil, outboundURLData: Data? = nil) {
        self.itemID = itemID
        self.occurrence = occurrence
        self.token = token
        self.accessGeneration = accessGeneration
        self.outboundUTF8 = outboundUTF8
        self.outboundURLData = outboundURLData
    }

    init(item: ClipboardItem, accessGeneration: UInt64 = 0, fullText: String? = nil, canonicalPlainText: String? = nil, explicitURL: String? = nil) {
        self.itemID = item.id
        self.occurrence = item.occurrenceToken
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

    var internalToken: WinnelInternalDragToken {
        WinnelInternalDragToken(itemID: itemID, occurrence: occurrence, token: token, accessGeneration: accessGeneration)
    }

    var isValidLocalDrag: Bool {
        token == Self.processToken && AccessGate.shared.isAuthorized(for: accessGeneration, itemID: itemID, occurrence: occurrence)
    }

    func authorizedOutboundURLData() -> Data {
        guard AccessGate.shared.isAuthorized(for: accessGeneration, itemID: itemID, occurrence: occurrence),
              let data = outboundURLData else { return Data() }
        return data
    }

    func authorizedOutboundUTF8Data() -> Data {
        guard AccessGate.shared.isAuthorized(for: accessGeneration, itemID: itemID, occurrence: occurrence),
              let data = outboundUTF8 else { return Data() }
        return data
    }

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(contentType: Self.dragContentType) { payload in
            try JSONEncoder().encode(payload.internalToken)
        } importing: { data in
            guard data.count <= WinnelInternalDragToken.maxEncodedBytes else {
                throw CocoaError(.fileReadTooLarge)
            }
            let decoded = try JSONDecoder().decode(WinnelInternalDragToken.self, from: data)
            return WinnelItemDragID(
                itemID: decoded.itemID,
                occurrence: decoded.occurrence,
                token: decoded.token,
                accessGeneration: decoded.accessGeneration
            )
        }
        .visibility(.ownProcess)
        DataRepresentation(exportedContentType: .url) { payload in
            payload.authorizedOutboundURLData()
        }
        .exportingCondition { $0.outboundURLData != nil && AccessGate.shared.isAuthorized(for: $0.accessGeneration, itemID: $0.itemID, occurrence: $0.occurrence) }
        DataRepresentation(exportedContentType: .utf8PlainText) { payload in
            payload.authorizedOutboundUTF8Data()
        }
        .exportingCondition { $0.outboundUTF8 != nil && AccessGate.shared.isAuthorized(for: $0.accessGeneration, itemID: $0.itemID, occurrence: $0.occurrence) }
    }
}
