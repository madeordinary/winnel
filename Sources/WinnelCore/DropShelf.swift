import Foundation

public enum DropShelfError: Error, Equatable, Sendable {
    case shelfFull
    case entryTooLarge
    case totalBudgetExceeded
    case emptyEntry
    case secretMatched
    case invalidLibraryReference
}

/// Source of an ephemeral RAM-only Drop Shelf entry.
/// - External drops retain their serialized `ClipPayload` strictly in RAM (zero temp files).
/// - Library-sourced drops store a revocable `(itemID, occurrence)` reference so deletion,
///   expiry, Clear Recent, Delete All Data, or Recovery immediately purges them from the shelf.
public enum DropShelfSource: Equatable, Sendable {
    case external(
        payload: ClipPayload,
        serializedByteCount: Int,
        kind: ClipKind,
        title: String,
        subtitle: String
    )
    case libraryItem(
        itemID: UUID,
        occurrence: ItemOccurrence,
        kind: ClipKind,
        title: String,
        subtitle: String,
        estimatedSerializedByteCount: Int,
        stagedWasRecent: Bool
    )
}

public struct DropShelfEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let addedAt: Date
    public let source: DropShelfSource

    public init(id: UUID = UUID(), addedAt: Date = Date(), source: DropShelfSource) {
        self.id = id
        self.addedAt = addedAt
        self.source = source
    }

    public var kind: ClipKind {
        switch source {
        case .external(_, _, let kind, _, _): return kind
        case .libraryItem(_, _, let kind, _, _, _, _): return kind
        }
    }

    public var title: String {
        switch source {
        case .external(_, _, _, let title, _): return title
        case .libraryItem(_, _, _, let title, _, _, _): return title
        }
    }

    public var subtitle: String {
        switch source {
        case .external(_, _, _, _, let subtitle): return subtitle
        case .libraryItem(_, _, _, _, let subtitle, _, _): return subtitle
        }
    }

    public var serializedByteCount: Int {
        switch source {
        case .external(_, let bytes, _, _, _): return bytes
        case .libraryItem(_, _, _, _, _, let bytes, _): return bytes
        }
    }

    public var libraryItemID: UUID? {
        if case .libraryItem(let itemID, _, _, _, _, _, _) = source { return itemID }
        return nil
    }

    public var libraryOccurrence: ItemOccurrence? {
        if case .libraryItem(_, let occurrence, _, _, _, _, _) = source { return occurrence }
        return nil
    }

    public var stagedLibraryWasRecent: Bool {
        if case .libraryItem(_, _, _, _, _, _, let wasRecent) = source { return wasRecent }
        return false
    }

    public var externalPayload: ClipPayload? {
        if case .external(let payload, _, _, _, _) = source { return payload }
        return nil
    }
}

/// Strictly ephemeral RAM-only Drop Shelf state with in-flight byte/count reservations.
///
/// Guarantees:
/// - Never writes plaintext or staging data to disk.
/// - Hard caps: `maxEntries = 32`, `maxTotalSerializedBytes = 64 MiB` (including active async
///   reservations), and per-entry `min(CapturePolicy.maxByteLimit, captureByteLimit)`.
/// - `clearAll()` wipes BOTH external and library-sourced entries plus active reservations on
///   quit, screen lock, sleep, fast user switch, and Library Lock (even when `vaultLockEnabled == false`).
public struct DropShelfState: Equatable, Sendable {
    public static let maxEntries = 32
    public static let maxTotalSerializedBytes = 64 * 1024 * 1024
    public static let maxSingleEntryBytes = 20 * 1024 * 1024

    private struct Reservation: Equatable, Sendable {
        let count: Int
        let bytes: Int
    }

    public private(set) var entries: [DropShelfEntry] = []
    private var reservations: [UUID: Reservation] = [:]

    public init() {}

    public var reservedInFlightCount: Int {
        reservations.values.reduce(0) { $0 + $1.count }
    }

    public var reservedInFlightBytes: Int {
        reservations.values.reduce(0) { $0 + $1.bytes }
    }

    public var totalCommittedBytes: Int {
        entries.reduce(0) { total, entry in
            switch entry.source {
            case .external(_, let bytes, _, _, _): return total + bytes
            case .libraryItem: return total
            }
        }
    }

    public var totalAccountedBytes: Int {
        totalCommittedBytes + reservedInFlightBytes
    }

    public var totalAccountedCount: Int {
        entries.count + reservedInFlightCount
    }

    public var isEmpty: Bool { entries.isEmpty }

    public static func effectiveMaxEntryBytes(captureByteLimit: Int) -> Int {
        min(max(1, captureByteLimit), maxSingleEntryBytes)
    }

    /// Reserves count and byte budget before reading asynchronous drop payloads so concurrent drops
    /// cannot race past the 32-entry or 64 MiB RAM budget.
    @discardableResult
    public mutating func reserve(entryCount: Int, estimatedBytes: Int) throws -> UUID {
        guard entryCount > 0 else { throw DropShelfError.emptyEntry }
        let safeBytes = max(0, estimatedBytes)
        guard totalAccountedCount + entryCount <= Self.maxEntries else {
            throw DropShelfError.shelfFull
        }
        guard totalAccountedBytes + safeBytes <= Self.maxTotalSerializedBytes else {
            throw DropShelfError.totalBudgetExceeded
        }
        let token = UUID()
        reservations[token] = Reservation(count: entryCount, bytes: safeBytes)
        return token
    }

    public func hasReservation(_ token: UUID) -> Bool {
        reservations[token] != nil
    }

    /// Updates an active reservation's remaining slot count and in-flight byte allowance so
    /// concurrent async drops never exceed 32 entries or 64 MiB combined RAM.
    public mutating func updateReservation(_ token: UUID, entryCount: Int, bytes: Int) throws {
        guard let prior = reservations[token] else { throw DropShelfError.emptyEntry }
        let safeCount = max(0, entryCount)
        let safeBytes = max(0, bytes)
        let baseCount = totalAccountedCount - prior.count
        let baseBytes = totalAccountedBytes - prior.bytes
        guard baseCount + safeCount <= Self.maxEntries else { throw DropShelfError.shelfFull }
        guard baseBytes + safeBytes <= Self.maxTotalSerializedBytes else { throw DropShelfError.totalBudgetExceeded }
        reservations[token] = Reservation(count: safeCount, bytes: safeBytes)
    }

    /// Releases a reservation and returns `true` iff it was still active (not wiped by `clearAll()`).
    @discardableResult
    public mutating func consumeReservation(_ token: UUID) -> Bool {
        reservations.removeValue(forKey: token) != nil
    }

    public mutating func releaseReservation(_ token: UUID) {
        reservations.removeValue(forKey: token)
    }

    /// Clears all in-flight reservations without disturbing already committed shelf entries.
    public mutating func clearReservations() {
        reservations.removeAll()
    }

    public var remainingByteBudget: Int {
        max(0, Self.maxTotalSerializedBytes - totalAccountedBytes)
    }

    public var remainingEntrySlots: Int {
        max(0, Self.maxEntries - totalAccountedCount)
    }

    @discardableResult
    public mutating func appendExternal(
        payload: ClipPayload,
        serializedByteCount: Int,
        captureByteLimit: Int,
        title: String? = nil,
        subtitle: String? = nil,
        reservationToken: UUID? = nil,
        now: Date = Date()
    ) throws -> DropShelfEntry {
        guard !payload.representations.isEmpty || !payload.fileReferences.isEmpty else {
            throw DropShelfError.emptyEntry
        }
        let maxEntry = Self.effectiveMaxEntryBytes(captureByteLimit: captureByteLimit)
        guard serializedByteCount > 0, serializedByteCount <= maxEntry else {
            throw DropShelfError.entryTooLarge
        }

        let priorReservation = reservationToken.flatMap { reservations[$0] }
        let baseCount = totalAccountedCount - (priorReservation?.count ?? 0)
        let baseBytes = totalAccountedBytes - (priorReservation?.bytes ?? 0)
        guard baseCount + 1 <= Self.maxEntries else {
            throw DropShelfError.shelfFull
        }
        guard baseBytes + serializedByteCount <= Self.maxTotalSerializedBytes else {
            throw DropShelfError.totalBudgetExceeded
        }

        let kind = ClipKind.classify(
            representationTypes: payload.representations.map(\.type),
            hasFileReferences: !payload.fileReferences.isEmpty
        )
        let derivedTitle: String
        if let title, !title.isEmpty {
            derivedTitle = Self.sanitizeTitle(title)
        } else if kind == .files {
            derivedTitle = Self.sanitizeTitle(payload.fileReferences.first?.displayName ?? "File")
        } else if kind == .image {
            derivedTitle = "Image"
        } else {
            derivedTitle = Self.boundedTitle(from: payload)
        }
        let derivedSubtitle = subtitle ?? (kind == .files ? "\(payload.fileReferences.count) file reference(s)" : "")

        let entry = DropShelfEntry(
            addedAt: now,
            source: .external(
                payload: payload,
                serializedByteCount: serializedByteCount,
                kind: kind,
                title: derivedTitle.isEmpty ? kind.rawValue.capitalized : derivedTitle,
                subtitle: derivedSubtitle
            )
        )
        if let token = reservationToken {
            reservations.removeValue(forKey: token)
        }
        entries.append(entry)
        return entry
    }

    private static func libraryDisplayTitle(for item: ClipboardItem) -> String {
        let rawDisplayTitle: String
        if let title = item.title, !title.isEmpty {
            rawDisplayTitle = title
        } else if !item.textPreview.isEmpty {
            rawDisplayTitle = item.textPreview
        } else {
            rawDisplayTitle = item.kind.rawValue.capitalized
        }
        let sanitizedTitle = Self.sanitizeTitle(rawDisplayTitle)
        return sanitizedTitle.isEmpty ? item.kind.rawValue.capitalized : sanitizedTitle
    }

    @discardableResult
    public mutating func appendLibraryReference(
        item: ClipboardItem,
        reservationToken: UUID? = nil,
        now: Date = Date()
    ) throws -> DropShelfEntry {
        // Avoid duplicating an identical live occurrence already staged on the shelf.
        if let existing = entries.first(where: { $0.libraryOccurrence == item.occurrenceToken }) {
            if let token = reservationToken { reservations.removeValue(forKey: token) }
            return existing
        }
        let priorReservation = reservationToken.flatMap { reservations[$0] }
        let baseCount = totalAccountedCount - (priorReservation?.count ?? 0)
        guard baseCount + 1 <= Self.maxEntries else {
            throw DropShelfError.shelfFull
        }

        let displayTitle = Self.libraryDisplayTitle(for: item)
        let entry = DropShelfEntry(
            addedAt: now,
            source: .libraryItem(
                itemID: item.id,
                occurrence: item.occurrenceToken,
                kind: item.kind,
                title: displayTitle,
                subtitle: Self.sanitizeTitle(item.source.name ?? ""),
                estimatedSerializedByteCount: item.payloadByteCount,
                stagedWasRecent: item.isRecent
            )
        )
        if let token = reservationToken {
            reservations.removeValue(forKey: token)
        }
        entries.append(entry)
        return entry
    }

    public mutating func remove(id: UUID) {
        entries.removeAll { $0.id == id }
    }

    public mutating func move(fromID: UUID, toID: UUID) {
        guard fromID != toID,
              let fromIdx = entries.firstIndex(where: { $0.id == fromID }),
              let toIdx = entries.firstIndex(where: { $0.id == toID }) else { return }
        let moved = entries.remove(at: fromIdx)
        entries.insert(moved, at: toIdx)
    }

    /// Removes any library-sourced shelf entry whose `(itemID, occurrence)` is no longer live,
    /// whose recency was revoked (Clear Recent / expiry on a pinned/stacked item staged while recent),
    /// or which is no longer ordinarily eligible (e.g., an unpinned expired queue-only retained clip),
    /// and refreshes sanitized display metadata for surviving library-backed entries so annotation
    /// renames/clears never leave obsolete titles visible or read by VoiceOver.
    @discardableResult
    public mutating func purgeLibraryItems(
        liveItemsByID: [UUID: ClipboardItem],
        isEligible: (ClipboardItem) -> Bool = { _ in true }
    ) -> Int {
        var removed = 0
        var updated: [DropShelfEntry] = []
        updated.reserveCapacity(entries.count)
        for entry in entries {
            guard case let .libraryItem(itemID, occurrence, _, _, _, _, stagedWasRecent) = entry.source else {
                updated.append(entry)
                continue
            }
            guard let live = liveItemsByID[itemID],
                  live.occurrenceToken == occurrence,
                  isEligible(live),
                  !(stagedWasRecent && !live.isRecent) else {
                removed += 1
                continue
            }
            let refreshedSource: DropShelfSource = .libraryItem(
                itemID: live.id,
                occurrence: live.occurrenceToken,
                kind: live.kind,
                title: Self.libraryDisplayTitle(for: live),
                subtitle: Self.sanitizeTitle(live.source.name ?? ""),
                estimatedSerializedByteCount: live.payloadByteCount,
                stagedWasRecent: stagedWasRecent
            )
            if refreshedSource != entry.source {
                updated.append(DropShelfEntry(id: entry.id, addedAt: entry.addedAt, source: refreshedSource))
            } else {
                updated.append(entry)
            }
        }
        if updated != entries {
            entries = updated
        }
        return removed
    }

    /// Removes any library-sourced shelf entry whose `(itemID, occurrence)` is no longer live in
    /// the authoritative library snapshot.
    @discardableResult
    public mutating func purgeLibraryItems(notMatching liveOccurrences: [UUID: ItemOccurrence]) -> Int {
        let before = entries.count
        entries.removeAll { entry in
            guard let itemID = entry.libraryItemID, let occurrence = entry.libraryOccurrence else {
                return false
            }
            return liveOccurrences[itemID] != occurrence
        }
        return before - entries.count
    }

    /// Applies a uniform UTF-8 byte + character bound and bidi/zero-width sanitization to every
    /// shelf title (including preferred provider-derived file names and URL hosts).
    public static func sanitizeTitle(_ raw: String) -> String {
        let bounded = DisplayTextSanitizer.boundedEscaped(raw.trimmingCharacters(in: .whitespacesAndNewlines), maxUTF8Bytes: 256).text
        return String(bounded.prefix(120))
    }

    /// Extracts a bounded display title from at most the first 512 UTF-8 bytes of a payload so
    /// staging large external text never allocates or trims multi-megabyte strings on `@MainActor`.
    public static func boundedTitle(from payload: ClipPayload) -> String {
        for type in ["public.utf8-plain-text", "public.text", "public.url"] {
            if let data = payload.representations.first(where: { $0.type == type })?.data, !data.isEmpty {
                let prefixData = data.prefix(512)
                let decoded = String(decoding: prefixData, as: UTF8.self)
                let sanitized = sanitizeTitle(decoded)
                if !sanitized.isEmpty {
                    return sanitized
                }
            }
        }
        return ""
    }

    /// Wipes ALL entries (external AND library-sourced) and drops all in-flight reservations.
    public mutating func clearAll() {
        entries.removeAll()
        reservations.removeAll()
    }
}
