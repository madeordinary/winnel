import Foundation

/// Bounded, RAM-only LRU cache for session-only on-device Vision OCR text (for example when a
/// RAM-only image is scanned or when manifest headroom declined durable OCR persistence).
/// Kept separate from `FullTextSearchIndex` so image OCR never evicts full-text payloads, tracks
/// session-attempted `(id, fingerprint)` entries to prevent infinite re-recognition loops after
/// LRU eviction, and wipes completely on lock, sleep, recovery, reset, delete, or shutdown.
@MainActor final class OCRCache {
    private struct Entry {
        let fingerprint: String
        let text: String
        let estimatedBytes: Int
        var lastUsedTick: UInt64
    }

    let maxEstimatedBytes: Int
    let maxEntries: Int

    private var entries: [UUID: Entry] = [:]
    private(set) var textByID: [UUID: String] = [:]
    /// Lightweight content-free `(id -> fingerprint)` attempt ledger retained for all live items
    /// (pruned on deletion/expiry/fingerprint change) so LRU eviction, lock, or sleep never triggers
    /// endless Vision re-OCR loops on RAM-only, over-budget, failed, or secret-matched images.
    private var sessionAttempted: [UUID: String] = [:]
    private(set) var totalEstimatedBytes = 0
    private(set) var revision: UInt64 = 0
    private var tick: UInt64 = 0

    init(
        maxEstimatedBytes: Int = 8 * 1024 * 1024,
        maxEntries: Int = 500
    ) {
        self.maxEstimatedBytes = maxEstimatedBytes
        self.maxEntries = maxEntries
    }

    func hasAttempted(id: UUID, fingerprint: String) -> Bool {
        sessionAttempted[id] == fingerprint
    }

    func markAttempted(id: UUID, fingerprint: String) {
        sessionAttempted[id] = fingerprint
    }

    func text(for id: UUID, fingerprint: String) -> String? {
        guard var entry = entries[id], entry.fingerprint == fingerprint else { return nil }
        tick &+= 1
        entry.lastUsedTick = tick
        entries[id] = entry
        return entry.text
    }

    @discardableResult
    func store(_ text: String?, for id: UUID, fingerprint: String) -> Bool {
        markAttempted(id: id, fingerprint: fingerprint)
        guard let text, !text.isEmpty else {
            return removeCachedText(id)
        }
        let estimated = max(text.utf8.count, text.utf16.count * 2) + 128
        guard estimated <= maxEstimatedBytes else {
            return removeCachedText(id)
        }
        if let previous = entries.removeValue(forKey: id) {
            totalEstimatedBytes = max(0, totalEstimatedBytes - previous.estimatedBytes)
            textByID.removeValue(forKey: id)
        }
        tick &+= 1
        entries[id] = Entry(fingerprint: fingerprint, text: text, estimatedBytes: estimated, lastUsedTick: tick)
        textByID[id] = text
        totalEstimatedBytes += estimated
        evictIfNeeded(protecting: id)
        revision &+= 1
        return true
    }

    /// Removes only the cached OCR text entry while preserving the session-attempt ledger
    /// so text-less or oversized images are not endlessly re-scanned during the same session.
    @discardableResult
    func removeCachedText(_ id: UUID) -> Bool {
        guard let removed = entries.removeValue(forKey: id) else { return false }
        totalEstimatedBytes = max(0, totalEstimatedBytes - removed.estimatedBytes)
        textByID.removeValue(forKey: id)
        revision &+= 1
        return true
    }

    func remove(_ id: UUID) {
        _ = removeCachedText(id)
        sessionAttempted.removeValue(forKey: id)
    }

    func prune(retaining liveFingerprints: [UUID: String]) {
        var changed = false
        let staleEntries = entries.keys.filter { liveFingerprints[$0] != entries[$0]?.fingerprint }
        for id in staleEntries {
            if let removed = entries.removeValue(forKey: id) {
                totalEstimatedBytes = max(0, totalEstimatedBytes - removed.estimatedBytes)
                textByID.removeValue(forKey: id)
                changed = true
            }
        }
        let staleAttempts = sessionAttempted.keys.filter { liveFingerprints[$0] != sessionAttempted[$0] }
        for id in staleAttempts {
            sessionAttempted.removeValue(forKey: id)
        }
        if changed { revision &+= 1 }
    }

    /// Clears all cached plaintext OCR entries from RAM (used on lock, sleep, recovery) while
    /// preserving the content-free UUID/fingerprint attempt ledger so waking does not re-scan images.
    func clearCachedTextOnly() {
        let hadEntries = !entries.isEmpty
        entries.removeAll(keepingCapacity: false)
        textByID.removeAll(keepingCapacity: false)
        totalEstimatedBytes = 0
        if hadEntries { revision &+= 1 }
    }

    func clearAll() {
        clearCachedTextOnly()
        sessionAttempted.removeAll(keepingCapacity: false)
    }

    private func evictIfNeeded(protecting protectedID: UUID) {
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
            textByID.removeValue(forKey: victimID)
        }
    }
}
