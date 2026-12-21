import Foundation

public enum LibraryError: Error, Equatable, Sendable {
    case captureTooLarge, captureKindFiltered, savedStorageFull, missingItem, missingStack, invalidOrder
    case invalidAnnotation, annotationConflict, missingSnippet, invalidSnippet, snippetLimitReached, manifestTooLarge
}
public struct IngestResult: Equatable, Sendable {
    public let itemID: UUID
    public let inserted: Bool
    public let removedIDs: Set<UUID>
}
public enum ExplicitBatchMember: Sendable {
    case newItem(ClipboardItem)
    case existingItem(UUID, requireRecent: Bool = false)
}
public struct BatchInsertResult: Equatable, Sendable {
    public let insertedItemIDs: [UUID]
    public let stackedItemIDs: [UUID]
    public let removedIDs: Set<UUID>

    public init(insertedItemIDs: [UUID], stackedItemIDs: [UUID], removedIDs: Set<UUID>) {
        self.insertedItemIDs = insertedItemIDs
        self.stackedItemIDs = stackedItemIDs
        self.removedIDs = removedIDs
    }
}
public struct LibraryState: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 4
    public var schemaVersion: Int
    public var items: [ClipboardItem]
    public var stacks: [SavedStack]
    public var settings: Settings
    // Optional fields preserve decoding of existing manifests without rewriting unchanged ciphertext.
    public var snippets: [SavedSnippet]?
    public var transformChains: [SavedTransformChain]?
    public var smartCollections: [SmartCollection]?
    // Latest actual user copy, including saved items. Viewing and app writes never update this.
    public var lastUserCopyID: UUID?
    public init(schemaVersion: Int = currentSchemaVersion, items: [ClipboardItem] = [], stacks: [SavedStack] = [], settings: Settings = .init(), snippets: [SavedSnippet]? = nil, transformChains: [SavedTransformChain]? = nil, smartCollections: [SmartCollection]? = nil, lastUserCopyID: UUID? = nil) {
        self.schemaVersion = schemaVersion
        self.items = items
        self.stacks = stacks
        self.settings = settings
        self.snippets = snippets
        self.transformChains = transformChains
        self.smartCollections = smartCollections
        self.lastUserCopyID = lastUserCopyID
    }
    public var effectiveSnippets: [SavedSnippet] { snippets ?? [] }
    public var effectiveTransformChains: [SavedTransformChain] { transformChains ?? [] }
    public var effectiveSmartCollections: [SmartCollection] { smartCollections ?? [] }
    public var hasWave2PersistentFields: Bool {
        settings.hasWave2Settings
            || transformChains != nil
            || smartCollections != nil
            || items.contains(where: { $0.ocrText != nil || $0.ocrStatus != nil })
    }
    public var hasWave3PersistentFields: Bool {
        settings.hasWave3Settings
    }
    public var allTags: [String] { Array(Set(items.flatMap(\.effectiveTags))).sorted() }
    public var allSnippetFolders: [String] { Array(Set(effectiveSnippets.compactMap(\.folder))).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending } }
    public var ocrMetadataBytes: Int {
        var total = 0
        for item in items {
            if let ocr = item.ocrText {
                let add = ocr.utf8.count + 16
                if total <= Int.max - add { total += add } else { return Int.max }
            }
        }
        return total
    }
    public var wave1MetadataBytes: Int {
        var total = 0
        func add(_ bytes: Int) {
            if total <= Int.max - bytes { total += bytes } else { total = Int.max }
        }
        for item in items {
            if let title = item.title { add(title.utf8.count + 16) }
            if let note = item.note { add(note.utf8.count + 16) }
            if let tags = item.tags, !tags.isEmpty {
                add(16 + tags.reduce(0) { $0 + $1.utf8.count + 4 })
            }
        }
        if let snippets {
            for snippet in snippets {
                add(snippet.title.utf8.count + snippet.body.utf8.count + (snippet.folder?.utf8.count ?? 0) + 128)
            }
        }
        if let transformChains {
            for chain in transformChains {
                add(chain.name.utf8.count + chain.stepIDs.reduce(0) { $0 + $1.utf8.count + 4 } + 64)
            }
        }
        if let smartCollections {
            for collection in smartCollections {
                add(collection.name.utf8.count + collection.query.utf8.count + 64)
            }
        }
        if let rules = settings.customIgnoreRules {
            for rule in rules {
                add(rule.name.utf8.count + rule.pattern.utf8.count + 48)
            }
        }
        if let autoRules = settings.autoStackRules {
            for rule in autoRules {
                add(
                    rule.name.utf8.count
                        + (rule.sourceBundleID?.utf8.count ?? 0)
                        + (rule.urlHostSuffix?.utf8.count ?? 0)
                        + (rule.textContains?.utf8.count ?? 0)
                        + rule.autoTags.reduce(0) { $0 + $1.utf8.count + 4 }
                        + 80
                )
            }
        }
        return total
    }
    public func hasValidWave1Metadata() -> Bool {
        guard items.allSatisfy({
            ClipboardAnnotationPolicy.isValidStoredTitle($0.title)
                && ClipboardAnnotationPolicy.isValidStoredNote($0.note)
                && ClipboardAnnotationPolicy.isValidStoredTags($0.tags)
                && ClipboardAnnotationPolicy.isValidStoredOCR(text: $0.ocrText, status: $0.ocrStatus)
                && ($0.copyCount ?? 1) >= 1 && ($0.copyCount ?? 1) < Int.max
                && ($0.occurrenceRevision ?? 0) >= 0 && ($0.occurrenceRevision ?? 0) < Int.max
                && $0.copiedAt.timeIntervalSinceReferenceDate.isFinite
        }) else {
            return false
        }
        guard (1...Settings.maxRecentLimit).contains(settings.recentLimit),
              settings.captureByteLimit >= 1,
              settings.storageByteLimit >= 1,
              (settings.pauseUntil?.timeIntervalSinceReferenceDate.isFinite ?? true) else {
            return false
        }
        if let snippets {
            guard snippets.count <= ClipboardAnnotationPolicy.maxSnippets,
                  Set(snippets.map(\.id)).count == snippets.count,
                  snippets.allSatisfy({
                      ClipboardAnnotationPolicy.isValidStoredSnippet($0)
                          && $0.createdAt.timeIntervalSinceReferenceDate.isFinite
                          && $0.updatedAt.timeIntervalSinceReferenceDate.isFinite
                  }) else {
                return false
            }
        }
        if let transformChains {
            guard transformChains.count <= ClipboardAnnotationPolicy.maxTransformChains,
                  Set(transformChains.map(\.id)).count == transformChains.count,
                  transformChains.allSatisfy({
                      !$0.name.isEmpty
                          && $0.name.utf8.count <= ClipboardAnnotationPolicy.maxTransformChainNameUTF8Bytes
                          && (1...ClipboardAnnotationPolicy.maxTransformChainSteps).contains($0.stepIDs.count)
                          && $0.stepIDs.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 64 })
                          && $0.createdAt.timeIntervalSinceReferenceDate.isFinite
                          && $0.updatedAt.timeIntervalSinceReferenceDate.isFinite
                  }) else {
                return false
            }
        }
        if let smartCollections {
            guard smartCollections.count <= ClipboardAnnotationPolicy.maxSmartCollections,
                  Set(smartCollections.map(\.id)).count == smartCollections.count,
                  smartCollections.allSatisfy({
                      !$0.name.isEmpty
                          && $0.name.utf8.count <= ClipboardAnnotationPolicy.maxSmartCollectionNameUTF8Bytes
                          && !$0.query.isEmpty
                          && $0.query.utf8.count <= ClipboardAnnotationPolicy.maxSmartCollectionQueryUTF8Bytes
                          && $0.createdAt.timeIntervalSinceReferenceDate.isFinite
                          && $0.updatedAt.timeIntervalSinceReferenceDate.isFinite
                  }) else {
                return false
            }
        }
        if let autoRules = settings.autoStackRules {
            guard autoRules.count <= AutoStackRule.maxRules,
                  Set(autoRules.map(\.id)).count == autoRules.count,
                  autoRules.allSatisfy({ $0.isValidStored }) else {
                return false
            }
        }
        return wave1MetadataBytes <= ClipboardAnnotationPolicy.maxAggregateMetadataUTF8Bytes
            && ocrMetadataBytes <= ClipboardAnnotationPolicy.maxAggregateOCRUTF8Bytes
    }

    /// Sanitizes Wave 2 optional settings, rules, chains, collections, and OCR consistency in memory
    /// during vault load so future point-release rules or minor inconsistencies never drop the user
    /// into `.unreadable` recovery. Unknown string preset IDs and future transform step IDs are
    /// preserved verbatim and skipped/disabled safely at runtime.
    public mutating func sanitizeWave2LoadState() {
        if let timeout = settings.vaultLockTimeoutMinutes,
           !Settings.allowedVaultLockTimeoutsMinutes.contains(timeout) {
            settings.vaultLockTimeoutMinutes = nil
        }
        if let presets = settings.enabledSecretIgnorePresets {
            var cleaned: [String] = []
            var seen = Set<String>()
            for raw in presets {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed.utf8.count <= 64, seen.insert(trimmed).inserted else { continue }
                cleaned.append(trimmed)
                if cleaned.count >= 64 { break }
            }
            settings.enabledSecretIgnorePresets = cleaned.isEmpty ? nil : cleaned
        }
        if let rules = settings.customIgnoreRules {
            var cleaned: [ContentIgnoreRule] = []
            var seen = Set<UUID>()
            for rule in rules where rule.isValidStored && seen.insert(rule.id).inserted {
                cleaned.append(rule)
                if cleaned.count >= ContentIgnoreRule.maxRules { break }
            }
            settings.customIgnoreRules = cleaned.isEmpty ? nil : cleaned
        }
        if let chains = transformChains {
            var cleaned: [SavedTransformChain] = []
            var seen = Set<UUID>()
            for chain in chains where seen.insert(chain.id).inserted
                && !chain.name.isEmpty
                && chain.name.utf8.count <= ClipboardAnnotationPolicy.maxTransformChainNameUTF8Bytes
                && (1...ClipboardAnnotationPolicy.maxTransformChainSteps).contains(chain.stepIDs.count)
                && chain.stepIDs.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 64 })
                && chain.createdAt.timeIntervalSinceReferenceDate.isFinite
                && chain.updatedAt.timeIntervalSinceReferenceDate.isFinite {
                cleaned.append(chain)
                if cleaned.count >= ClipboardAnnotationPolicy.maxTransformChains { break }
            }
            transformChains = cleaned.isEmpty ? nil : cleaned
        }
        if let collections = smartCollections {
            var cleaned: [SmartCollection] = []
            var seen = Set<UUID>()
            for col in collections where seen.insert(col.id).inserted
                && !col.name.isEmpty
                && col.name.utf8.count <= ClipboardAnnotationPolicy.maxSmartCollectionNameUTF8Bytes
                && !col.query.isEmpty
                && col.query.utf8.count <= ClipboardAnnotationPolicy.maxSmartCollectionQueryUTF8Bytes
                && col.createdAt.timeIntervalSinceReferenceDate.isFinite
                && col.updatedAt.timeIntervalSinceReferenceDate.isFinite {
                cleaned.append(col)
                if cleaned.count >= ClipboardAnnotationPolicy.maxSmartCollections { break }
            }
            smartCollections = cleaned.isEmpty ? nil : cleaned
        }
        for index in items.indices {
            if !ClipboardAnnotationPolicy.isValidStoredOCR(text: items[index].ocrText, status: items[index].ocrStatus) {
                if let normalized = ClipboardAnnotationPolicy.normalizeOCRText(items[index].ocrText), items[index].canRunOCR {
                    items[index].ocrText = normalized
                    items[index].ocrStatus = .completedWithText
                } else {
                    items[index].ocrText = nil
                    items[index].ocrStatus = nil
                }
            }
        }
        if ocrMetadataBytes > ClipboardAnnotationPolicy.maxAggregateOCRUTF8Bytes {
            _ = shedDisposableOCR(targetBytesToFree: ocrMetadataBytes - ClipboardAnnotationPolicy.maxAggregateOCRUTF8Bytes)
        }
    }

    /// Sanitizes Wave 3 optional Auto-Stack rules in memory during vault load so invalid or
    /// malformed rule entries never drop the user into `.unreadable` recovery.
    public mutating func sanitizeWave3LoadState() {
        if let rules = settings.autoStackRules {
            var cleaned: [AutoStackRule] = []
            var seen = Set<UUID>()
            for rule in rules where seen.insert(rule.id).inserted {
                guard let normalized = rule.normalized(), normalized.isValidStored else { continue }
                cleaned.append(normalized)
                if cleaned.count >= AutoStackRule.maxRules { break }
            }
            settings.autoStackRules = cleaned.isEmpty ? nil : cleaned
        }
    }

    /// Clears disposable persisted OCR text oldest-first so derived OCR never obstructs
    /// user edits, deletions, or history retention when approaching the manifest or vault ceiling.
    /// Considers ONLY items with actual stored `ocrText` (leaving zero-byte `.verifiedNoText` flags
    /// intact) and counts the real encoded UTF-8 + varint length bytes freed.
    @discardableResult
    public mutating func shedDisposableOCR(targetBytesToFree: Int) -> Int {
        guard targetBytesToFree > 0 else { return 0 }
        let candidateIndices = items.indices
            .filter { items[$0].ocrText != nil }
            .sorted { lhs, rhs in
                Self.isOlder((offset: lhs, element: items[lhs]), than: (offset: rhs, element: items[rhs]), lastUserCopyID: lastUserCopyID)
            }
        var freed = 0
        for idx in candidateIndices {
            guard let text = items[idx].ocrText else { continue }
            let utf8Len = text.utf8.count
            let varintOverhead = utf8Len < 128 ? 1 : (utf8Len < 16_384 ? 2 : 3)
            items[idx].ocrText = nil
            items[idx].ocrStatus = nil
            freed += utf8Len + varintOverhead
            if freed >= targetBytesToFree { break }
        }
        return freed
    }
    /// Common structural, numeric, finite-date, and metadata validation enforced on both load and save.
    public func isStructurallyValid(maxPayloadBytes: Int) -> Bool {
        let liveItemIDs = Set(items.map(\.id))
        guard items.count <= 100_000,
              liveItemIDs.count == items.count,
              stacks.count <= 10_000,
              Set(stacks.map(\.id)).count == stacks.count,
              items.allSatisfy({
                  $0.payloadByteCount >= 0
                      && $0.payloadByteCount <= maxPayloadBytes
                      && ($0.explicitURL?.utf8.count ?? 0) <= ClipboardItem.maxSearchTextUTF8Bytes
              }),
              stacks.allSatisfy({ stack in
                  Set(stack.memberships.map(\.itemID)).count == stack.memberships.count
                      && stack.memberships.allSatisfy { liveItemIDs.contains($0.itemID) }
              }),
              hasValidWave1Metadata() else {
            return false
        }
        return true
    }
    /// Upgrades an in-memory state to schema v2 before writing a binary manifest, compacting
    /// legacy v1 inline search excerpts above 2 KiB verbatim while marking them for RAM hydration.
    public mutating func prepareForV2Persistence() {
        schemaVersion = Self.currentSchemaVersion
        for index in items.indices {
            if items[index].searchText.utf8.count > ClipboardItem.maxSearchTextUTF8Bytes {
                let compacted = ClipboardItem.boundedUTF8(
                    items[index].searchText,
                    maxUTF8Bytes: ClipboardItem.maxSearchTextUTF8Bytes,
                    maxCharacters: ClipboardItem.maxSearchTextCharacters
                )
                items[index].searchText = compacted.text
                items[index].searchTextTruncated = true
            }
        }
    }
    public var savedIDs: Set<UUID> {
        var result = Set<UUID>()
        for item in items where item.isPinned { result.insert(item.id) }
        for stack in stacks {
            for member in stack.memberships { result.insert(member.itemID) }
        }
        return result
    }
    public func isSaved(_ id: UUID) -> Bool { items.contains { $0.id == id && $0.isPinned } || stacks.contains { $0.memberships.contains { $0.itemID == id } } }
    public var managedPayloadBytes: Int { items.reduce(0) { $0 + $1.payloadByteCount } }
    /// Deterministic newest-first recency ordering shared across `recentItems`,
    /// `LibraryIndexCache`, retention eviction, empty-query search, and deduplication.
    /// Precedence: newer `copiedAt`, optional `lastUserCopyID`, higher `effectiveOccurrenceRevision`,
    /// later array position (`offset`), and lexicographic UUID tie-break.
    public static func isMoreRecent(
        _ lhs: (offset: Int, element: ClipboardItem),
        than rhs: (offset: Int, element: ClipboardItem),
        lastUserCopyID: UUID? = nil
    ) -> Bool {
        if lhs.element.copiedAt != rhs.element.copiedAt { return lhs.element.copiedAt > rhs.element.copiedAt }
        if let lastUserCopyID {
            let lhsLatest = lhs.element.id == lastUserCopyID
            let rhsLatest = rhs.element.id == lastUserCopyID
            if lhsLatest != rhsLatest { return lhsLatest }
        }
        if lhs.element.effectiveOccurrenceRevision != rhs.element.effectiveOccurrenceRevision {
            return lhs.element.effectiveOccurrenceRevision > rhs.element.effectiveOccurrenceRevision
        }
        if lhs.offset != rhs.offset { return lhs.offset > rhs.offset }
        return lhs.element.id.uuidString < rhs.element.id.uuidString
    }
    /// Strict weak oldest-first ordering matching the exact inverse of `isMoreRecent`.
    public static func isOlder(
        _ lhs: (offset: Int, element: ClipboardItem),
        than rhs: (offset: Int, element: ClipboardItem),
        lastUserCopyID: UUID? = nil
    ) -> Bool {
        isMoreRecent(rhs, than: lhs, lastUserCopyID: lastUserCopyID)
    }
    public var recentItems: [ClipboardItem] {
        items.enumerated()
            .filter(\.element.isRecent)
            .sorted { Self.isMoreRecent($0, than: $1, lastUserCopyID: lastUserCopyID) }
            .map(\.element)
    }
    /// All ordinarily eligible items (saved or non-expired recent) ordered deterministically newest-first.
    public func ordinarilyEligibleItemsSorted(at now: Date? = nil, savedIDs cachedSavedIDs: Set<UUID>? = nil) -> [ClipboardItem] {
        let saved = cachedSavedIDs ?? self.savedIDs
        return items.enumerated()
            .filter { isOrdinarilyEligible($0.element, at: now, savedIDs: saved) }
            .sorted { Self.isMoreRecent($0, than: $1, lastUserCopyID: lastUserCopyID) }
            .map(\.element)
    }
    public func affectedStacks(for id: UUID) -> [SavedStack] { stacks.filter { $0.memberships.contains { $0.itemID == id } } }
    public func search(_ query: String) -> [ClipboardItem] {
        SearchEngine.search(query: query, items: items, stacks: stacks, lastUserCopyID: lastUserCopyID)
    }
    public func searchSnippets(_ query: String, folder: String? = nil) -> [SavedSnippet] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var matching = effectiveSnippets
        if let folder {
            matching = matching.filter { $0.folder == folder }
        }
        if !trimmed.isEmpty {
            matching = matching.filter {
                $0.title.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                    || $0.body.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                    || ($0.folder?.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) != nil)
            }
        }
        return matching.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            let order = $0.title.localizedCaseInsensitiveCompare($1.title)
            if order != .orderedSame { return order == .orderedAscending }
            return $0.id.uuidString < $1.id.uuidString
        }
    }
    public mutating func updateAnnotations(
        _ id: UUID,
        title: String? = nil,
        updateTitle: Bool = false,
        note: String?,
        tags: [String]?,
        expectedTitle: String? = nil,
        expectedNote: String? = nil,
        expectedTags: [String]? = nil,
        enforceBaseline: Bool = false
    ) throws {
        guard let index = items.firstIndex(where: { $0.id == id }) else { throw LibraryError.missingItem }
        if enforceBaseline {
            let titleMatches = !updateTitle || items[index].title == expectedTitle
            guard titleMatches && items[index].note == expectedNote && items[index].tags == expectedTags else {
                throw LibraryError.annotationConflict
            }
        }
        let normalizedTitle = updateTitle ? try ClipboardAnnotationPolicy.normalizeTitle(title) : items[index].title
        let normalizedNote = try ClipboardAnnotationPolicy.normalizeNote(note)
        let normalizedTags = try ClipboardAnnotationPolicy.normalizeTags(tags ?? [])
        var candidate = self
        candidate.items[index].title = normalizedTitle
        candidate.items[index].note = normalizedNote
        candidate.items[index].tags = normalizedTags
        if candidate.wave1MetadataBytes > wave1MetadataBytes,
           candidate.wave1MetadataBytes > ClipboardAnnotationPolicy.maxAggregateMetadataUTF8Bytes {
            throw LibraryError.manifestTooLarge
        }
        self = candidate
    }
    @discardableResult public mutating func createSnippet(id: UUID = UUID(), title: String, body: String, folder: String? = nil, now: Date) throws -> SavedSnippet {
        let existing = effectiveSnippets
        guard existing.count < ClipboardAnnotationPolicy.maxSnippets else { throw LibraryError.snippetLimitReached }
        guard !existing.contains(where: { $0.id == id }) else { throw LibraryError.invalidSnippet }
        let normalized = try ClipboardAnnotationPolicy.normalizeSnippet(title: title, body: body)
        let normalizedFolder = try ClipboardAnnotationPolicy.normalizeSnippetFolder(folder)
        let snippet = SavedSnippet(id: id, title: normalized.title, body: normalized.body, folder: normalizedFolder, createdAt: now, updatedAt: now)
        var candidate = self
        var next = existing
        next.append(snippet)
        candidate.snippets = next
        if candidate.wave1MetadataBytes > ClipboardAnnotationPolicy.maxAggregateMetadataUTF8Bytes {
            throw LibraryError.manifestTooLarge
        }
        self = candidate
        return snippet
    }
    @discardableResult public mutating func updateSnippet(
        _ id: UUID,
        title: String,
        body: String,
        folder: String? = nil,
        updateFolder: Bool = false,
        now: Date,
        expectedUpdatedAt: Date? = nil
    ) throws -> SavedSnippet {
        var next = effectiveSnippets
        guard let index = next.firstIndex(where: { $0.id == id }) else { throw LibraryError.missingSnippet }
        if let expectedUpdatedAt, next[index].updatedAt != expectedUpdatedAt {
            throw LibraryError.annotationConflict
        }
        let normalized = try ClipboardAnnotationPolicy.normalizeSnippet(title: title, body: body)
        let normalizedFolder = updateFolder ? try ClipboardAnnotationPolicy.normalizeSnippetFolder(folder) : next[index].folder
        next[index].title = normalized.title
        next[index].body = normalized.body
        next[index].folder = normalizedFolder
        next[index].updatedAt = now
        var candidate = self
        candidate.snippets = next
        if candidate.wave1MetadataBytes > wave1MetadataBytes,
           candidate.wave1MetadataBytes > ClipboardAnnotationPolicy.maxAggregateMetadataUTF8Bytes {
            throw LibraryError.manifestTooLarge
        }
        let updated = next[index]
        self = candidate
        return updated
    }
    public mutating func deleteSnippet(_ id: UUID, expectedUpdatedAt: Date? = nil) throws {
        var next = effectiveSnippets
        guard let index = next.firstIndex(where: { $0.id == id }) else { throw LibraryError.missingSnippet }
        if let expectedUpdatedAt, next[index].updatedAt != expectedUpdatedAt {
            throw LibraryError.annotationConflict
        }
        next.remove(at: index)
        snippets = next.isEmpty ? nil : next
    }

    @discardableResult public mutating func saveTransformChain(
        id: UUID = UUID(),
        name: String,
        stepIDs: [String],
        now: Date
    ) throws -> SavedTransformChain {
        let normalized = try ClipboardAnnotationPolicy.normalizeTransformChain(name: name, stepIDs: stepIDs)
        var next = effectiveTransformChains
        var candidate = self
        let chain: SavedTransformChain
        if let index = next.firstIndex(where: { $0.id == id }) {
            next[index].name = normalized.name
            next[index].stepIDs = normalized.stepIDs
            next[index].updatedAt = now
            chain = next[index]
        } else {
            guard next.count < ClipboardAnnotationPolicy.maxTransformChains else {
                throw LibraryError.invalidAnnotation
            }
            chain = SavedTransformChain(id: id, name: normalized.name, stepIDs: normalized.stepIDs, createdAt: now, updatedAt: now)
            next.append(chain)
        }
        candidate.transformChains = next
        if candidate.wave1MetadataBytes > wave1MetadataBytes,
           candidate.wave1MetadataBytes > ClipboardAnnotationPolicy.maxAggregateMetadataUTF8Bytes {
            throw LibraryError.manifestTooLarge
        }
        self = candidate
        return chain
    }

    public mutating func deleteTransformChain(_ id: UUID) {
        var next = effectiveTransformChains
        next.removeAll { $0.id == id }
        transformChains = next.isEmpty ? nil : next
    }

    @discardableResult public mutating func saveSmartCollection(
        id: UUID = UUID(),
        name: String,
        query: String,
        now: Date
    ) throws -> SmartCollection {
        let normalized = try ClipboardAnnotationPolicy.normalizeSmartCollection(name: name, query: query)
        var next = effectiveSmartCollections
        var candidate = self
        let collection: SmartCollection
        if let index = next.firstIndex(where: { $0.id == id }) {
            next[index].name = normalized.name
            next[index].query = normalized.query
            next[index].updatedAt = now
            collection = next[index]
        } else {
            guard next.count < ClipboardAnnotationPolicy.maxSmartCollections else {
                throw LibraryError.invalidAnnotation
            }
            collection = SmartCollection(id: id, name: normalized.name, query: normalized.query, createdAt: now, updatedAt: now)
            next.append(collection)
        }
        candidate.smartCollections = next
        if candidate.wave1MetadataBytes > wave1MetadataBytes,
           candidate.wave1MetadataBytes > ClipboardAnnotationPolicy.maxAggregateMetadataUTF8Bytes {
            throw LibraryError.manifestTooLarge
        }
        self = candidate
        return collection
    }

    public mutating func deleteSmartCollection(_ id: UUID) {
        var next = effectiveSmartCollections
        next.removeAll { $0.id == id }
        smartCollections = next.isEmpty ? nil : next
    }

    /// Updates durable OCR metadata for a live image item whose fingerprint still matches.
    /// Returns false without mutating if the item is missing, changed, ineligible, or exceeds the
    /// independent 4 MiB aggregate OCR budget.
    @discardableResult public mutating func setOCRResult(
        for id: UUID,
        expectedFingerprint: String,
        text: String?,
        status: OCRStatus
    ) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }),
              items[index].fingerprint == expectedFingerprint,
              items[index].canRunOCR else {
            return false
        }
        let normalized = ClipboardAnnotationPolicy.normalizeOCRText(text)
        let finalStatus: OCRStatus = (normalized != nil) ? .completedWithText : .verifiedNoText
        let finalText: String? = (finalStatus == .completedWithText) ? normalized : nil
        let previousBytes = items[index].ocrText.map { $0.utf8.count + 16 } ?? 0
        let nextBytes = finalText.map { $0.utf8.count + 16 } ?? 0
        let delta = nextBytes - previousBytes
        if delta > 0, ocrMetadataBytes + delta > ClipboardAnnotationPolicy.maxAggregateOCRUTF8Bytes {
            return false
        }
        if items[index].ocrText == finalText && items[index].ocrStatus == finalStatus {
            return false
        }
        items[index].ocrText = finalText
        items[index].ocrStatus = finalStatus
        return true
    }

    /// Dedicated non-capture insert for explicit app-created clips (OCR "Save Extracted Text as Clip",
    /// Drop Shelf saves, Automation writes). NEVER modifies `lastUserCopyID` and NEVER deduplicates
    /// against user copies.
    public mutating func insertExplicit(
        _ incoming: ClipboardItem,
        intoStackID: UUID? = nil,
        now: Date,
        sessionRetainedIDs: Set<UUID> = []
    ) throws -> IngestResult {
        guard incoming.payloadByteCount <= settings.captureByteLimit else { throw LibraryError.captureTooLarge }
        var candidate = self
        if let stackID = intoStackID {
            guard candidate.stacks.contains(where: { $0.id == stackID }) else { throw LibraryError.missingStack }
        }
        var removed = candidate.enforceRetention(now: now, sessionRetainedIDs: sessionRetainedIDs)
        let saved = candidate.savedIDs
        var totalBytes = candidate.managedPayloadBytes
        if totalBytes + incoming.payloadByteCount > settings.storageByteLimit {
            var evictedIDs = Set<UUID>()
            for (_, item) in candidate.items.enumerated().sorted(by: { Self.isOlder($0, than: $1, lastUserCopyID: candidate.lastUserCopyID) }) where totalBytes + incoming.payloadByteCount > settings.storageByteLimit {
                if !saved.contains(item.id) && !sessionRetainedIDs.contains(item.id) {
                    evictedIDs.insert(item.id)
                    totalBytes -= item.payloadByteCount
                }
            }
            if !evictedIDs.isEmpty {
                candidate.items.removeAll { evictedIDs.contains($0.id) }
                removed.formUnion(evictedIDs)
                if let last = candidate.lastUserCopyID, evictedIDs.contains(last) { candidate.lastUserCopyID = nil }
            }
        }
        guard totalBytes + incoming.payloadByteCount <= settings.storageByteLimit else { throw LibraryError.savedStorageFull }
        if candidate.items.count >= 100_000 {
            let excessCount = candidate.items.count - 99_999
            let victims = candidate.items.enumerated()
                .filter { !saved.contains($0.element.id) && !sessionRetainedIDs.contains($0.element.id) }
                .sorted { Self.isOlder($0, than: $1, lastUserCopyID: candidate.lastUserCopyID) }
                .prefix(excessCount)
                .map(\.element.id)
            guard victims.count == excessCount else { throw LibraryError.savedStorageFull }
            let victimSet = Set(victims)
            candidate.items.removeAll { victimSet.contains($0.id) }
            removed.formUnion(victimSet)
            if let last = candidate.lastUserCopyID, victimSet.contains(last) { candidate.lastUserCopyID = nil }
        }
        candidate.items.append(incoming)
        if let stackID = intoStackID, let stackIndex = candidate.stacks.firstIndex(where: { $0.id == stackID }) {
            if !candidate.stacks[stackIndex].memberships.contains(where: { $0.itemID == incoming.id }) {
                candidate.stacks[stackIndex].memberships.append(StackMembership(itemID: incoming.id))
            }
        }
        removed.formUnion(candidate.enforceRetention(now: now, sessionRetainedIDs: sessionRetainedIDs))
        // Verify the explicitly inserted item actually survived retention (e.g. recentLimit = 1
        // with equal timestamp against an existing user copy) before committing any removals.
        guard candidate.items.contains(where: { $0.id == incoming.id }) else {
            throw LibraryError.savedStorageFull
        }
        self = candidate
        return .init(itemID: incoming.id, inserted: true, removedIDs: removed)
    }

    /// Atomically inserts a batch of explicit items (and/or adds existing live items) into an
    /// optional existing Saved Stack, a newly created Saved Stack (`newStackName`), or recent
    /// history inside one mutation. NEVER updates `lastUserCopyID` and never mutates `self` on failure.
    public mutating func insertExplicitBatch(
        _ entries: [ExplicitBatchMember],
        intoStackID: UUID? = nil,
        newStackName: String? = nil,
        now: Date,
        sessionRetainedIDs: Set<UUID> = []
    ) throws -> BatchInsertResult {
        guard !entries.isEmpty else {
            return BatchInsertResult(insertedItemIDs: [], stackedItemIDs: [], removedIDs: [])
        }
        var candidate = self
        let targetStackID: UUID?
        if let rawName = newStackName?.trimmingCharacters(in: .whitespacesAndNewlines), !rawName.isEmpty {
            targetStackID = try candidate.createStack(name: rawName, itemIDs: [])
        } else if let stackID = intoStackID {
            guard candidate.stacks.contains(where: { $0.id == stackID }) else { throw LibraryError.missingStack }
            targetStackID = stackID
        } else {
            targetStackID = nil
        }
        var incomingItems: [ClipboardItem] = []
        var seenIncomingIDs = Set<UUID>()
        var existingMembers: [(id: UUID, requireRecent: Bool)] = []
        for entry in entries {
            switch entry {
            case .newItem(let item):
                guard item.payloadByteCount <= settings.captureByteLimit else { throw LibraryError.captureTooLarge }
                guard seenIncomingIDs.insert(item.id).inserted,
                      !candidate.items.contains(where: { $0.id == item.id }) else {
                    throw LibraryError.invalidAnnotation
                }
                incomingItems.append(item)
            case .existingItem(let id, let requireRecent):
                existingMembers.append((id: id, requireRecent: requireRecent))
            }
        }
        var removed = candidate.enforceRetention(now: now, sessionRetainedIDs: sessionRetainedIDs)
        // Re-verify existing live items (and recency when originally staged while recent) after
        // retention so expired items or recently expired pinned clips cannot be silently resurrected.
        for member in existingMembers {
            guard let live = candidate.items.first(where: { $0.id == member.id }) else { throw LibraryError.missingItem }
            if member.requireRecent && !live.isRecent { throw LibraryError.missingItem }
        }

        let liveLastUserCopyID: UUID? = candidate.lastUserCopyID.flatMap { lastID in
            candidate.items.contains(where: { $0.id == lastID }) ? lastID : nil
        }
        let liveLastUserCopyWasRecent: Bool = liveLastUserCopyID.flatMap { lastID in
            candidate.items.first(where: { $0.id == lastID })?.isRecent
        } ?? false

        var protectedExisting = Set(existingMembers.map(\.id))
        if let liveLastUserCopyID { protectedExisting.insert(liveLastUserCopyID) }
        let saved = candidate.savedIDs
        let addedBytes = incomingItems.reduce(0) { $0 + $1.payloadByteCount }
        var totalBytes = candidate.managedPayloadBytes
        if totalBytes + addedBytes > settings.storageByteLimit {
            var evictedIDs = Set<UUID>()
            for (_, item) in candidate.items.enumerated().sorted(by: { Self.isOlder($0, than: $1, lastUserCopyID: candidate.lastUserCopyID) }) where totalBytes + addedBytes > settings.storageByteLimit {
                if !saved.contains(item.id) && !sessionRetainedIDs.contains(item.id) && !protectedExisting.contains(item.id) {
                    evictedIDs.insert(item.id)
                    totalBytes -= item.payloadByteCount
                }
            }
            if !evictedIDs.isEmpty {
                candidate.items.removeAll { evictedIDs.contains($0.id) }
                removed.formUnion(evictedIDs)
                if let last = candidate.lastUserCopyID, evictedIDs.contains(last) { candidate.lastUserCopyID = nil }
            }
        }
        guard totalBytes + addedBytes <= settings.storageByteLimit else { throw LibraryError.savedStorageFull }

        if candidate.items.count + incomingItems.count > 100_000 {
            let excessCount = (candidate.items.count + incomingItems.count) - 100_000
            let victims = candidate.items.enumerated()
                .filter { !saved.contains($0.element.id) && !sessionRetainedIDs.contains($0.element.id) && !protectedExisting.contains($0.element.id) }
                .sorted { Self.isOlder($0, than: $1, lastUserCopyID: candidate.lastUserCopyID) }
                .prefix(excessCount)
                .map(\.element.id)
            guard victims.count == excessCount else { throw LibraryError.savedStorageFull }
            let victimSet = Set(victims)
            candidate.items.removeAll { victimSet.contains($0.id) }
            removed.formUnion(victimSet)
            if let last = candidate.lastUserCopyID, victimSet.contains(last) { candidate.lastUserCopyID = nil }
        }

        for item in incomingItems {
            candidate.items.append(item)
        }
        var stackedIDs: [UUID] = []
        if let stackID = targetStackID, let stackIndex = candidate.stacks.firstIndex(where: { $0.id == stackID }) {
            for entry in entries {
                let memberID: UUID
                switch entry {
                case .newItem(let item): memberID = item.id
                case .existingItem(let id, _): memberID = id
                }
                if !candidate.stacks[stackIndex].memberships.contains(where: { $0.itemID == memberID }) {
                    candidate.stacks[stackIndex].memberships.append(StackMembership(itemID: memberID))
                    stackedIDs.append(memberID)
                }
            }
        } else {
            // Save to History preserves every existing saved item's original `copiedAt` provenance.
            // Only an existing clip still within its retention window can be marked recent in place;
            // restoring an aged-out saved clip must be represented as a separate `.newItem` occurrence
            // (handled by `LibraryRepository.insertExplicitBatch`) so original copy timestamps and
            // unpin retention behavior are never rewritten.
            for member in existingMembers where !member.requireRecent {
                if let idx = candidate.items.firstIndex(where: { $0.id == member.id }) {
                    let agedOut = candidate.settings.retention.duration.map { now.timeIntervalSince(candidate.items[idx].copiedAt) >= $0 } ?? false
                    guard !agedOut else {
                        throw LibraryError.invalidAnnotation
                    }
                    candidate.items[idx].isRecent = true
                }
            }
        }
        let batchMemberIDs = protectedExisting.union(incomingItems.map(\.id))
        let batchProtectedIDs = sessionRetainedIDs.union(batchMemberIDs)
        removed.formUnion(
            candidate.enforceRetention(
                now: now,
                sessionRetainedIDs: batchProtectedIDs,
                prioritizedRecentIDs: targetStackID == nil ? batchMemberIDs : []
            )
        )
        let liveByID = Dictionary(uniqueKeysWithValues: candidate.items.map { ($0.id, $0) })
        for item in incomingItems {
            guard let live = liveByID[item.id] else { throw LibraryError.savedStorageFull }
            if targetStackID == nil && !live.isRecent { throw LibraryError.savedStorageFull }
        }
        for member in existingMembers {
            guard let live = liveByID[member.id] else { throw LibraryError.savedStorageFull }
            if targetStackID == nil && !live.isRecent { throw LibraryError.savedStorageFull }
        }
        if let expectedLast = liveLastUserCopyID {
            guard let liveLast = liveByID[expectedLast], candidate.lastUserCopyID == expectedLast else {
                throw LibraryError.savedStorageFull
            }
            if targetStackID == nil && liveLastUserCopyWasRecent && !liveLast.isRecent {
                throw LibraryError.savedStorageFull
            }
        }
        self = candidate
        return BatchInsertResult(
            insertedItemIDs: incomingItems.map(\.id),
            stackedItemIDs: stackedIDs,
            removedIDs: removed
        )
    }

    private static func applyAutoStack(_ match: AutoStackMatch?, to itemID: UUID, in candidate: inout LibraryState) {
        guard let match else { return }
        if let stackIndex = candidate.stacks.firstIndex(where: { $0.id == match.targetStackID }) {
            if !candidate.stacks[stackIndex].memberships.contains(where: { $0.itemID == itemID }) {
                candidate.stacks[stackIndex].memberships.append(StackMembership(itemID: itemID))
            }
        }
        guard !match.autoTags.isEmpty, let itemIndex = candidate.items.firstIndex(where: { $0.id == itemID }) else {
            return
        }
        var merged = candidate.items[itemIndex].effectiveTags
        var seen = Set(merged.map { $0.lowercased() })
        var currentMetaBytes = candidate.wave1MetadataBytes
        for tag in match.autoTags {
            guard merged.count < ClipboardAnnotationPolicy.maxTagsPerItem else { break }
            let lower = tag.lowercased()
            guard seen.insert(lower).inserted else { continue }
            let delta = (merged.isEmpty ? 16 : 0) + tag.utf8.count + 4
            // Skip auto-tags gracefully in O(1) if adding them would exceed the 4 MiB aggregate metadata cap.
            guard currentMetaBytes <= ClipboardAnnotationPolicy.maxAggregateMetadataUTF8Bytes - delta else {
                break
            }
            merged.append(tag)
            currentMetaBytes += delta
            candidate.items[itemIndex].tags = merged
        }
    }

    public mutating func ingest(
        _ incoming: ClipboardItem,
        now: Date,
        sessionRetainedIDs: Set<UUID> = [],
        autoStackMatch: AutoStackMatch? = nil
    ) throws -> IngestResult {
        guard incoming.payloadByteCount <= settings.captureByteLimit else { throw LibraryError.captureTooLarge }
        var candidate = self
        var removed = candidate.enforceRetention(now: now, sessionRetainedIDs: sessionRetainedIDs)
        // Ordinary deduplication modes are scoped strictly to live, unsaved recent entries so
        // RAM-only privacy is preserved (zero disk writes) and manually curated pins/stacks are
        // never mutated. Exception: when an active Smart Auto-Stack rule (gated in RAM-only mode
        // behind `allowAutoStackInRAMOnly`) routes this copy to a target stack that ALREADY
        // contains a live member with the same fingerprint, refresh that stacked member first so
        // repeated or alternating-source copies never accumulate permanent duplicate payloads.
        // If `occurrenceRevision` is near Int.max, fall through to inserting a fresh UUID so
        // occurrence identity can never overflow or wrap.
        let saved = candidate.savedIDs
        if let match = autoStackMatch,
           let targetStack = candidate.stacks.first(where: { $0.id == match.targetStackID }) {
            let targetMemberIDs = Set(targetStack.memberships.map(\.itemID))
            var bestAutoIndex: Int?
            for idx in candidate.items.indices {
                let existing = candidate.items[idx]
                guard targetMemberIDs.contains(existing.id),
                      existing.fingerprint == incoming.fingerprint,
                      existing.effectiveOccurrenceRevision < Int.max - 1 else { continue }
                if let currentBest = bestAutoIndex {
                    let bestItem = candidate.items[currentBest]
                    if Self.isMoreRecent((offset: idx, element: existing), than: (offset: currentBest, element: bestItem), lastUserCopyID: candidate.lastUserCopyID) {
                        bestAutoIndex = idx
                    }
                } else {
                    bestAutoIndex = idx
                }
            }
            if let index = bestAutoIndex {
                let matchedID = candidate.items[index].id
                candidate.items[index].copiedAt = incoming.copiedAt
                candidate.items[index].source = incoming.source
                candidate.items[index].isRecent = true
                if candidate.items[index].singleLineDirectPasteEligible == nil {
                    candidate.items[index].searchText = incoming.searchText
                    candidate.items[index].searchTextTruncated = incoming.searchTextTruncated
                    candidate.items[index].explicitURL = incoming.explicitURL
                    candidate.items[index].singleLineDirectPasteEligible = incoming.singleLineDirectPasteEligible
                    candidate.items[index].plainTextSingleLineDirectPasteEligible = incoming.plainTextSingleLineDirectPasteEligible
                    candidate.items[index].hasEmbeddedImage = incoming.hasEmbeddedImage
                    candidate.items[index].searchTextSynthesized = incoming.searchTextSynthesized
                } else {
                    if candidate.items[index].explicitURL == nil { candidate.items[index].explicitURL = incoming.explicitURL }
                    if candidate.items[index].hasEmbeddedImage == nil { candidate.items[index].hasEmbeddedImage = incoming.hasEmbeddedImage }
                    if candidate.items[index].searchTextSynthesized == nil { candidate.items[index].searchTextSynthesized = incoming.searchTextSynthesized }
                }
                let nextCount = candidate.items[index].effectiveCopyCount < Int.max - 1 ? candidate.items[index].effectiveCopyCount + 1 : Int.max - 1
                candidate.items[index].copyCount = nextCount
                candidate.items[index].occurrenceRevision = candidate.items[index].effectiveOccurrenceRevision + 1
                candidate.lastUserCopyID = matchedID
                Self.applyAutoStack(autoStackMatch, to: matchedID, in: &candidate)
                removed.formUnion(candidate.enforceRetention(now: now, sessionRetainedIDs: sessionRetainedIDs))
                self = candidate
                return .init(itemID: matchedID, inserted: false, removedIDs: removed)
            }
        }
        if let previousID = lastUserCopyID,
           !saved.contains(previousID),
           let index = candidate.items.firstIndex(where: { $0.id == previousID && $0.isRecent && $0.fingerprint == incoming.fingerprint }),
           candidate.items[index].effectiveOccurrenceRevision < Int.max - 1 {
            candidate.items[index].copiedAt = incoming.copiedAt
            candidate.items[index].source = incoming.source
            candidate.items[index].isRecent = true
            if candidate.items[index].singleLineDirectPasteEligible == nil {
                candidate.items[index].searchText = incoming.searchText
                candidate.items[index].searchTextTruncated = incoming.searchTextTruncated
                candidate.items[index].explicitURL = incoming.explicitURL
                candidate.items[index].singleLineDirectPasteEligible = incoming.singleLineDirectPasteEligible
                candidate.items[index].plainTextSingleLineDirectPasteEligible = incoming.plainTextSingleLineDirectPasteEligible
                candidate.items[index].hasEmbeddedImage = incoming.hasEmbeddedImage
                candidate.items[index].searchTextSynthesized = incoming.searchTextSynthesized
            } else {
                if candidate.items[index].explicitURL == nil { candidate.items[index].explicitURL = incoming.explicitURL }
                if candidate.items[index].hasEmbeddedImage == nil { candidate.items[index].hasEmbeddedImage = incoming.hasEmbeddedImage }
                if candidate.items[index].searchTextSynthesized == nil { candidate.items[index].searchTextSynthesized = incoming.searchTextSynthesized }
            }
            let nextCount = candidate.items[index].effectiveCopyCount < Int.max - 1 ? candidate.items[index].effectiveCopyCount + 1 : Int.max - 1
            candidate.items[index].copyCount = nextCount
            candidate.items[index].occurrenceRevision = candidate.items[index].effectiveOccurrenceRevision + 1
            candidate.lastUserCopyID = previousID
            Self.applyAutoStack(autoStackMatch, to: previousID, in: &candidate)
            removed.formUnion(candidate.enforceRetention(now: now, sessionRetainedIDs: sessionRetainedIDs))
            self = candidate
            return .init(itemID: previousID, inserted: false, removedIDs: removed)
        }
        if candidate.settings.effectiveDeduplicationMode == .moveExistingToTop {
            var bestIndex: Int?
            for idx in candidate.items.indices {
                let existing = candidate.items[idx]
                guard existing.isRecent, !saved.contains(existing.id), existing.fingerprint == incoming.fingerprint,
                      existing.effectiveOccurrenceRevision < Int.max - 1 else { continue }
                if let currentBest = bestIndex {
                    let bestItem = candidate.items[currentBest]
                    if Self.isMoreRecent((offset: idx, element: existing), than: (offset: currentBest, element: bestItem), lastUserCopyID: candidate.lastUserCopyID) {
                        bestIndex = idx
                    }
                } else {
                    bestIndex = idx
                }
            }
            if let index = bestIndex {
                let matchedID = candidate.items[index].id
                candidate.items[index].copiedAt = incoming.copiedAt
                candidate.items[index].source = incoming.source
                candidate.items[index].isRecent = true
                if candidate.items[index].singleLineDirectPasteEligible == nil {
                    candidate.items[index].searchText = incoming.searchText
                    candidate.items[index].searchTextTruncated = incoming.searchTextTruncated
                    candidate.items[index].explicitURL = incoming.explicitURL
                    candidate.items[index].singleLineDirectPasteEligible = incoming.singleLineDirectPasteEligible
                    candidate.items[index].plainTextSingleLineDirectPasteEligible = incoming.plainTextSingleLineDirectPasteEligible
                    candidate.items[index].hasEmbeddedImage = incoming.hasEmbeddedImage
                    candidate.items[index].searchTextSynthesized = incoming.searchTextSynthesized
                } else {
                    if candidate.items[index].explicitURL == nil { candidate.items[index].explicitURL = incoming.explicitURL }
                    if candidate.items[index].hasEmbeddedImage == nil { candidate.items[index].hasEmbeddedImage = incoming.hasEmbeddedImage }
                    if candidate.items[index].searchTextSynthesized == nil { candidate.items[index].searchTextSynthesized = incoming.searchTextSynthesized }
                }
                let nextCount = candidate.items[index].effectiveCopyCount < Int.max - 1 ? candidate.items[index].effectiveCopyCount + 1 : Int.max - 1
                candidate.items[index].copyCount = nextCount
                candidate.items[index].occurrenceRevision = candidate.items[index].effectiveOccurrenceRevision + 1
                candidate.lastUserCopyID = matchedID
                Self.applyAutoStack(autoStackMatch, to: matchedID, in: &candidate)
                removed.formUnion(candidate.enforceRetention(now: now, sessionRetainedIDs: sessionRetainedIDs))
                self = candidate
                return .init(itemID: matchedID, inserted: false, removedIDs: removed)
            }
        }
        // Make space before insertion; deliberate saved items and active queue snapshots are protected.
        var totalBytes = candidate.managedPayloadBytes
        if totalBytes + incoming.payloadByteCount > settings.storageByteLimit {
            var evictedIDs = Set<UUID>()
            for (_, item) in candidate.items.enumerated().sorted(by: { Self.isOlder($0, than: $1, lastUserCopyID: candidate.lastUserCopyID) }) where totalBytes + incoming.payloadByteCount > settings.storageByteLimit {
                if !saved.contains(item.id) && !sessionRetainedIDs.contains(item.id) {
                    evictedIDs.insert(item.id)
                    totalBytes -= item.payloadByteCount
                }
            }
            if !evictedIDs.isEmpty {
                candidate.items.removeAll { evictedIDs.contains($0.id) }
                removed.formUnion(evictedIDs)
                if let last = candidate.lastUserCopyID, evictedIDs.contains(last) { candidate.lastUserCopyID = nil }
            }
        }
        guard totalBytes + incoming.payloadByteCount <= settings.storageByteLimit else { throw LibraryError.savedStorageFull }
        if candidate.items.count >= 100_000 {
            let excessCount = candidate.items.count - 99_999
            let victims = candidate.items.enumerated()
                .filter { !saved.contains($0.element.id) && !sessionRetainedIDs.contains($0.element.id) }
                .sorted { Self.isOlder($0, than: $1, lastUserCopyID: candidate.lastUserCopyID) }
                .prefix(excessCount)
                .map(\.element.id)
            guard victims.count == excessCount else { throw LibraryError.savedStorageFull }
            let victimSet = Set(victims)
            candidate.items.removeAll { victimSet.contains($0.id) }
            removed.formUnion(victimSet)
            if let last = candidate.lastUserCopyID, victimSet.contains(last) { candidate.lastUserCopyID = nil }
        }
        candidate.items.append(incoming)
        candidate.lastUserCopyID = incoming.id
        Self.applyAutoStack(autoStackMatch, to: incoming.id, in: &candidate)
        removed.formUnion(candidate.enforceRetention(now: now, sessionRetainedIDs: sessionRetainedIDs))
        // Verify the explicitly inserted item actually survived retention (e.g. recentLimit = 1
        // with equal timestamp against an existing user copy) before committing any removals.
        guard candidate.items.contains(where: { $0.id == incoming.id }) else {
            throw LibraryError.savedStorageFull
        }
        self = candidate
        return .init(itemID: incoming.id, inserted: true, removedIDs: removed)
    }
    /// Returns true when `item` is eligible for ordinary library access (All/History views, search,
    /// automation `search clips`/`copy latest clip`, and Drop Shelf staging): either saved (pinned or
    /// in a stack) OR a recent clip that has not passed its retention deadline at `now` (when supplied).
    /// Unsaved clips with `isRecent == false` (retained solely for an active paste queue) are excluded.
    public func isOrdinarilyEligible(_ item: ClipboardItem, at now: Date? = nil, savedIDs cachedSavedIDs: Set<UUID>? = nil) -> Bool {
        let saved = cachedSavedIDs ?? self.savedIDs
        if saved.contains(item.id) { return true }
        guard item.isRecent else { return false }
        if let now, let duration = settings.retention.duration, now.timeIntervalSince(item.copiedAt) >= duration {
            return false
        }
        return true
    }

    @discardableResult public mutating func enforceRetention(now: Date, sessionRetainedIDs: Set<UUID> = [], endingSession: Bool = false, prioritizedRecentIDs: Set<UUID> = []) -> Set<UUID> {
        let saved = savedIDs
        for index in items.indices {
            let expired = settings.retention.duration.map { now.timeIntervalSince(items[index].copiedAt) >= $0 } ?? endingSession
            if expired { items[index].isRecent = false }
        }
        // Deterministic latest-occurrence ordering on equal timestamps: explicit batch members
        // (when provided) keep priority over unstaged older history, then newer timestamp,
        // latest user copy, higher occurrenceRevision, and later array position.
        let eligible = items.enumerated()
            .filter { $0.element.isRecent && !saved.contains($0.element.id) }
            .sorted { lhs, rhs in
                if !prioritizedRecentIDs.isEmpty {
                    let lhsPri = prioritizedRecentIDs.contains(lhs.element.id)
                    let rhsPri = prioritizedRecentIDs.contains(rhs.element.id)
                    if lhsPri != rhsPri { return lhsPri }
                }
                return Self.isMoreRecent(lhs, than: rhs, lastUserCopyID: lastUserCopyID)
            }
            .map(\.element)
        let excess = Set(eligible.dropFirst(max(0, settings.recentLimit)).map(\.id))
        for index in items.indices where excess.contains(items[index].id) { items[index].isRecent = false }
        var removed = Set(items.filter { !$0.isRecent && !saved.contains($0.id) && !sessionRetainedIDs.contains($0.id) }.map(\.id))
        items.removeAll { removed.contains($0.id) }
        var totalBytes = managedPayloadBytes
        if totalBytes > settings.storageByteLimit {
            var budgetEvicted = Set<UUID>()
            for (_, item) in items.enumerated().sorted(by: { Self.isOlder($0, than: $1, lastUserCopyID: lastUserCopyID) }) where totalBytes > settings.storageByteLimit {
                if !saved.contains(item.id) && !sessionRetainedIDs.contains(item.id) {
                    budgetEvicted.insert(item.id)
                    totalBytes -= item.payloadByteCount
                }
            }
            if !budgetEvicted.isEmpty {
                items.removeAll { budgetEvicted.contains($0.id) }
                removed.formUnion(budgetEvicted)
            }
        }
        if let last = lastUserCopyID, removed.contains(last) { lastUserCopyID = nil }
        return removed
    }
    @discardableResult public mutating func setPinned(_ id: UUID, _ pinned: Bool, now: Date, sessionRetainedIDs: Set<UUID> = []) throws -> Set<UUID> {
        guard let index = items.firstIndex(where: { $0.id == id }) else { throw LibraryError.missingItem }
        items[index].isPinned = pinned
        var removed = reconcileReleased(id, now: now, sessionRetainedIDs: sessionRetainedIDs)
        removed.formUnion(enforceRetention(now: now, sessionRetainedIDs: sessionRetainedIDs))
        return removed
    }
    @discardableResult public mutating func createStack(name: String, itemIDs: [UUID]) throws -> UUID {
        guard stacks.count < 10_000 else { throw LibraryError.invalidAnnotation }
        guard itemIDs.allSatisfy({ id in items.contains { $0.id == id } }) else { throw LibraryError.missingItem }
        guard Set(itemIDs).count == itemIDs.count else { throw LibraryError.invalidOrder }
        let stack = SavedStack(name: name, memberships: itemIDs.map { .init(itemID: $0) }); stacks.append(stack); return stack.id
    }
    public mutating func renameStack(_ id: UUID, name: String) throws { guard let index = stacks.firstIndex(where: { $0.id == id }) else { throw LibraryError.missingStack }; stacks[index].name = name }
    public mutating func reorderStack(_ id: UUID, itemIDs: [UUID]) throws {
        guard let index = stacks.firstIndex(where: { $0.id == id }) else { throw LibraryError.missingStack }
        let existing = stacks[index].memberships
        guard itemIDs.count == existing.count, Set(itemIDs) == Set(existing.map(\.itemID)), Set(itemIDs).count == itemIDs.count else { throw LibraryError.invalidOrder }
        stacks[index].memberships = itemIDs.map { id in existing.first { $0.itemID == id }! }
    }
    /// Resolves source and target membership positions against the stack's authoritative current
    /// order so a filtered or stale view cannot overwrite concurrent reorders. Returns false
    /// harmlessly when either item is no longer a member of the stack.
    @discardableResult public mutating func moveStackItem(_ id: UUID, itemID: UUID, toTargetID targetID: UUID) -> Bool {
        guard let stackIndex = stacks.firstIndex(where: { $0.id == id }) else { return false }
        guard itemID != targetID else { return false }
        var members = stacks[stackIndex].memberships
        guard let from = members.firstIndex(where: { $0.itemID == itemID }),
              let to = members.firstIndex(where: { $0.itemID == targetID }) else { return false }
        let moved = members.remove(at: from)
        members.insert(moved, at: to)
        stacks[stackIndex].memberships = members
        return true
    }
    /// Moves a stack member by a relative offset against the stack's authoritative current order.
    @discardableResult public mutating func moveStackItem(_ id: UUID, itemID: UUID, by offset: Int) -> Bool {
        guard let stackIndex = stacks.firstIndex(where: { $0.id == id }), offset != 0 else { return false }
        var members = stacks[stackIndex].memberships
        guard let from = members.firstIndex(where: { $0.itemID == itemID }) else { return false }
        let to = from + offset
        guard members.indices.contains(to) else { return false }
        members.swapAt(from, to)
        stacks[stackIndex].memberships = members
        return true
    }
    public mutating func setMemberships(_ id: UUID, memberships: [StackMembership], now: Date, sessionRetainedIDs: Set<UUID> = []) throws -> Set<UUID> {
        guard let index = stacks.firstIndex(where: { $0.id == id }) else { throw LibraryError.missingStack }
        guard Set(memberships.map(\.itemID)).count == memberships.count else { throw LibraryError.invalidOrder }
        guard memberships.allSatisfy({ member in items.contains { $0.id == member.itemID } }) else { throw LibraryError.missingItem }
        let oldIDs = Set(stacks[index].memberships.map(\.itemID)); stacks[index].memberships = memberships
        return reconcileReleased(oldIDs.subtracting(memberships.map(\.itemID)), now: now, sessionRetainedIDs: sessionRetainedIDs)
    }
    @discardableResult public mutating func deleteStack(_ id: UUID, now: Date, sessionRetainedIDs: Set<UUID> = []) -> Set<UUID> {
        let ids = affectedItemIDs(stack: id); stacks.removeAll { $0.id == id }
        if var rules = settings.autoStackRules {
            rules.removeAll { $0.targetStackID == id }
            settings.autoStackRules = rules.isEmpty ? nil : rules
        }
        return reconcileReleased(ids, now: now, sessionRetainedIDs: sessionRetainedIDs)
    }
    private func affectedItemIDs(stack id: UUID) -> [UUID] { stacks.first { $0.id == id }?.memberships.map(\.itemID) ?? [] }
    private mutating func reconcileReleased(_ id: UUID, now: Date, sessionRetainedIDs: Set<UUID> = []) -> Set<UUID> {
        reconcileReleased([id], now: now, sessionRetainedIDs: sessionRetainedIDs)
    }
    /// Restores recency for every released, non-saved item whose original copy timestamp is still
    /// within the configured retention window BEFORE enforcing retention once across the batch.
    private mutating func reconcileReleased<S: Sequence>(_ ids: S, now: Date, sessionRetainedIDs: Set<UUID> = []) -> Set<UUID> where S.Element == UUID {
        let released = Set(ids)
        guard !released.isEmpty else { return [] }
        let saved = savedIDs
        var touchedAny = false
        for index in items.indices {
            let itemID = items[index].id
            guard released.contains(itemID), !saved.contains(itemID) else { continue }
            let alive = settings.retention.duration.map { now.timeIntervalSince(items[index].copiedAt) < $0 } ?? true
            items[index].isRecent = alive
            if settings.retention == .ramOnly {
                // Keep unsaved RAM-only OCR strictly in the bounded session OCRCache (never in LibraryState).
                items[index].ocrText = nil
                items[index].ocrStatus = nil
            }
            touchedAny = true
        }
        guard touchedAny else { return [] }
        return enforceRetention(now: now, sessionRetainedIDs: sessionRetainedIDs)
    }
    @discardableResult public mutating func clearRecent(sessionRetainedIDs: Set<UUID> = []) -> Set<UUID> {
        let saved = savedIDs
        for index in items.indices { items[index].isRecent = false }
        let removed = Set(items.filter { !saved.contains($0.id) && !sessionRetainedIDs.contains($0.id) }.map(\.id))
        items.removeAll { removed.contains($0.id) }
        if let last = lastUserCopyID, removed.contains(last) { lastUserCopyID = nil }
        return removed
    }
    /// Clears recency only on items whose `(id, copiedAt, occurrenceRevision)` still matches the
    /// frozen confirmation snapshot (protecting pins, stacks, new copies, and same-second re-copies).
    @discardableResult public mutating func clearRecent(matching approvedOccurrences: Set<ItemOccurrence>, sessionRetainedIDs: Set<UUID> = []) -> Set<UUID> {
        guard !approvedOccurrences.isEmpty else { return [] }
        let saved = savedIDs
        var matchedIDs = Set<UUID>()
        for index in items.indices {
            if approvedOccurrences.contains(items[index].occurrenceToken) {
                items[index].isRecent = false
                matchedIDs.insert(items[index].id)
            }
        }
        let removed = Set(items.filter { matchedIDs.contains($0.id) && !$0.isRecent && !saved.contains($0.id) && !sessionRetainedIDs.contains($0.id) }.map(\.id))
        items.removeAll { removed.contains($0.id) }
        if let last = lastUserCopyID, removed.contains(last) { lastUserCopyID = nil }
        return removed
    }
    /// Clears recency only on items whose `(id, copiedAt)` still matches the frozen confirmation
    /// snapshot (protecting pins, stacks, new copies, and consecutive re-copies of the same UUID).
    @discardableResult public mutating func clearRecent(matching approvedItems: [UUID: Date], sessionRetainedIDs: Set<UUID> = []) -> Set<UUID> {
        guard !approvedItems.isEmpty else { return [] }
        let saved = savedIDs
        var matchedIDs = Set<UUID>()
        for index in items.indices {
            let item = items[index]
            if approvedItems[item.id] == item.copiedAt {
                items[index].isRecent = false
                matchedIDs.insert(item.id)
            }
        }
        let removed = Set(items.filter { matchedIDs.contains($0.id) && !$0.isRecent && !saved.contains($0.id) && !sessionRetainedIDs.contains($0.id) }.map(\.id))
        items.removeAll { removed.contains($0.id) }
        if let last = lastUserCopyID, removed.contains(last) { lastUserCopyID = nil }
        return removed
    }
    /// RAM-only history keeps unsaved payloads within the session memory budget, oldest first.
    @discardableResult public mutating func trimUnsavedRAM(budget: Int) -> Set<UUID> {
        let saved = savedIDs
        let unsavedEnumerated = items.enumerated().filter { !saved.contains($0.element.id) }
        var bytes = unsavedEnumerated.reduce(0) { $0 + $1.element.payloadByteCount }
        var removed = Set<UUID>()
        for (_, item) in unsavedEnumerated.sorted(by: { Self.isOlder($0, than: $1, lastUserCopyID: lastUserCopyID) }) where bytes > budget {
            bytes -= item.payloadByteCount; removed.insert(item.id)
        }
        deleteItems(removed)
        return removed
    }
    /// Bulk deletes every item in `ids` from items and stack memberships in one pass.
    public mutating func deleteItems(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        items.removeAll { ids.contains($0.id) }
        for index in stacks.indices { stacks[index].memberships.removeAll { ids.contains($0.itemID) } }
        if let last = lastUserCopyID, ids.contains(last) { lastUserCopyID = nil }
    }
    public mutating func deleteEverywhere(_ id: UUID) {
        deleteItems([id])
    }
    /// Deletes an item only if its `(id, copiedAt, occurrenceRevision)` still matches the exact
    /// occurrence approved by the caller (used by Copy & Delete to avoid removing a re-copied item).
    @discardableResult public mutating func deleteIfUnchanged(_ occurrence: ItemOccurrence) -> Bool {
        guard let item = items.first(where: { $0.id == occurrence.id }), item.occurrenceToken == occurrence else {
            return false
        }
        deleteEverywhere(occurrence.id)
        return true
    }
    @discardableResult public mutating func deleteAll() -> Set<UUID> {
        let ids = Set(items.map(\.id))
        items.removeAll()
        stacks.removeAll()
        snippets = nil
        transformChains = nil
        smartCollections = nil
        settings.customIgnoreRules = nil
        settings.autoStackRules = nil
        lastUserCopyID = nil
        return ids
    }
    public func persistentSnapshot() -> LibraryState {
        var snapshot = self
        if settings.retention == .ramOnly {
            let saved = savedIDs
            snapshot.items = items.filter { saved.contains($0.id) }
            for index in snapshot.items.indices { snapshot.items[index].isRecent = false }
            snapshot.lastUserCopyID = nil
        }
        return snapshot
    }
}
