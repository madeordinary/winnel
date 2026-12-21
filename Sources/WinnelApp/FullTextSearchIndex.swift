import Foundation

/// Bounded, RAM-only LRU full-text search cache for items whose inline `searchText` excerpt
/// was truncated (e.g. > 2 KiB). Never writes plaintext to disk, accounts for Swift String
/// UTF-16 memory overhead to stay well under the 150 MiB idle RSS ceiling, prunes deleted/expired
/// IDs on every snapshot, and wipes completely on lock, recovery, reset, or shutdown.
@MainActor final class FullTextSearchIndex {
    private struct Entry {
        let text: String?
        let plainText: String?
        let explicitURL: String?
        let estimatedBytes: Int
        var lastUsedTick: UInt64
    }

    let maxEstimatedBytes: Int
    let maxEntries: Int
    let maxSingleEntryBytes: Int

    private var entries: [UUID: Entry] = [:]
    /// Copy-on-write mirror of non-nil cached text passed to `SearchEngine` in O(1).
    private(set) var searchableTextByID: [UUID: String] = [:]
    /// Copy-on-write mirror of canonical `plainText` for hydrated items (separate from combined search text).
    private(set) var plainTextByID: [UUID: String] = [:]
    /// Copy-on-write mirror of validated `public.url` values for hydrated legacy/long URL items.
    private(set) var explicitURLByID: [UUID: String] = [:]
    private(set) var totalEstimatedBytes = 0
    private(set) var generation: UInt64 = 0
    private var tick: UInt64 = 0

    init(
        maxEstimatedBytes: Int = 24 * 1024 * 1024,
        maxEntries: Int = 2_000,
        maxSingleEntryBytes: Int = 4 * 1024 * 1024
    ) {
        self.maxEstimatedBytes = maxEstimatedBytes
        self.maxEntries = maxEntries
        self.maxSingleEntryBytes = maxSingleEntryBytes
    }

    var cachedCount: Int { entries.count }

    func isCached(_ id: UUID) -> Bool {
        entries[id] != nil
    }

    func uncachedIDs(from candidateIDs: [UUID]) -> [UUID] {
        candidateIDs.filter { entries[$0] == nil }
    }

    func touch(_ id: UUID) {
        guard var existing = entries[id] else { return }
        tick &+= 1
        existing.lastUsedTick = tick
        entries[id] = existing
    }

    /// Estimates Swift String heap footprint including UTF-16/bridging overhead and dictionary slot cost.
    static func estimatedMemoryBytes(for text: String?, plainText: String? = nil, explicitURL: String? = nil) -> Int {
        let textBytes = text.map { max($0.utf8.count, $0.utf16.count * 2) + 128 } ?? 64
        let plainBytes = (plainText != nil && plainText != text) ? (max(plainText!.utf8.count, plainText!.utf16.count * 2) + 64) : 0
        let urlBytes = explicitURL.map { max($0.utf8.count, $0.utf16.count * 2) + 64 } ?? 0
        return textBytes + plainBytes + urlBytes
    }

    enum StoreOutcome: Equatable {
        case stored
        case storedWithEviction
        case tooLargeToPin
    }

    /// Stores hydrated searchable text ONLY if it fits within `maxSingleEntryBytes`, `maxEstimatedBytes`,
    /// and `maxEntries` WITHOUT evicting earlier entries cached during the same cold scan.
    /// Returns `true` if cached in RAM, `false` if left uncached (caller still preserves its `RankedMatch`).
    @discardableResult
    func storeIfRoom(_ text: String?, plainText: String? = nil, explicitURL: String? = nil, for id: UUID) -> Bool {
        let bytes = Self.estimatedMemoryBytes(for: text, plainText: plainText, explicitURL: explicitURL)
        guard bytes <= maxSingleEntryBytes, bytes <= maxEstimatedBytes else {
            return false
        }
        if entries[id] != nil {
            touch(id)
            return true
        }
        guard entries.count < maxEntries, totalEstimatedBytes + bytes <= maxEstimatedBytes else {
            return false
        }
        tick &+= 1
        entries[id] = Entry(text: text, plainText: plainText, explicitURL: explicitURL, estimatedBytes: bytes, lastUsedTick: tick)
        if let text, !text.isEmpty {
            searchableTextByID[id] = text
        }
        if let plainText, !plainText.isEmpty {
            plainTextByID[id] = plainText
        }
        if let explicitURL, !explicitURL.isEmpty {
            explicitURLByID[id] = explicitURL
        }
        totalEstimatedBytes += bytes
        return true
    }

    /// Stores hydrated searchable text for `id` if it fits within `maxSingleEntryBytes`.
    /// Returns whether the entry was stored cleanly, stored after evicting an older LRU entry,
    /// or was too large to pin (caller may still evaluate it transiently).
    @discardableResult
    func store(_ text: String?, plainText: String? = nil, explicitURL: String? = nil, for id: UUID) -> StoreOutcome {
        let bytes = Self.estimatedMemoryBytes(for: text, plainText: plainText, explicitURL: explicitURL)
        guard bytes <= maxSingleEntryBytes, bytes <= maxEstimatedBytes else {
            return .tooLargeToPin
        }
        if let previous = entries.removeValue(forKey: id) {
            totalEstimatedBytes = max(0, totalEstimatedBytes - previous.estimatedBytes)
            searchableTextByID.removeValue(forKey: id)
            plainTextByID.removeValue(forKey: id)
            explicitURLByID.removeValue(forKey: id)
        }
        tick &+= 1
        entries[id] = Entry(text: text, plainText: plainText, explicitURL: explicitURL, estimatedBytes: bytes, lastUsedTick: tick)
        if let text, !text.isEmpty {
            searchableTextByID[id] = text
        }
        if let plainText, !plainText.isEmpty {
            plainTextByID[id] = plainText
        }
        if let explicitURL, !explicitURL.isEmpty {
            explicitURLByID[id] = explicitURL
        }
        totalEstimatedBytes += bytes
        let evicted = evictIfNeeded(protecting: id)
        return evicted ? .storedWithEviction : .stored
    }

    func remove(_ id: UUID) {
        if let removed = entries.removeValue(forKey: id) {
            totalEstimatedBytes = max(0, totalEstimatedBytes - removed.estimatedBytes)
        }
        searchableTextByID.removeValue(forKey: id)
        plainTextByID.removeValue(forKey: id)
        explicitURLByID.removeValue(forKey: id)
    }

    func prune(retaining liveIDs: Set<UUID>) {
        guard !entries.isEmpty else { return }
        let stale = entries.keys.filter { !liveIDs.contains($0) }
        guard !stale.isEmpty else { return }
        for id in stale {
            if let removed = entries.removeValue(forKey: id) {
                totalEstimatedBytes = max(0, totalEstimatedBytes - removed.estimatedBytes)
            }
            searchableTextByID.removeValue(forKey: id)
            plainTextByID.removeValue(forKey: id)
            explicitURLByID.removeValue(forKey: id)
        }
    }

    func clearAll() {
        generation &+= 1
        entries.removeAll(keepingCapacity: false)
        searchableTextByID.removeAll(keepingCapacity: false)
        plainTextByID.removeAll(keepingCapacity: false)
        explicitURLByID.removeAll(keepingCapacity: false)
        totalEstimatedBytes = 0
    }

    private func evictIfNeeded(protecting protectedID: UUID) -> Bool {
        var evictedAny = false
        while (totalEstimatedBytes > maxEstimatedBytes || entries.count > maxEntries), entries.count > 1 {
            var oldestID: UUID?
            var oldestTick = UInt64.max
            for (id, entry) in entries where id != protectedID {
                if entry.lastUsedTick < oldestTick {
                    oldestTick = entry.lastUsedTick
                    oldestID = id
                }
            }
            guard let victimID = oldestID, let removed = entries.removeValue(forKey: victimID) else { break }
            totalEstimatedBytes = max(0, totalEstimatedBytes - removed.estimatedBytes)
            searchableTextByID.removeValue(forKey: victimID)
            plainTextByID.removeValue(forKey: victimID)
            explicitURLByID.removeValue(forKey: victimID)
            evictedAny = true
        }
        return evictedAny
    }
}
