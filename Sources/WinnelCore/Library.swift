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
public struct LibraryState: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public var schemaVersion: Int
    public var items: [ClipboardItem]
    public var stacks: [SavedStack]
    public var settings: Settings
    // Optional field preserves decoding of existing v1 manifests without rewriting unchanged ciphertext.
    public var snippets: [SavedSnippet]?
    // Latest actual user copy, including saved items. Viewing and app writes never update this.
    public var lastUserCopyID: UUID?
    public init(schemaVersion: Int = currentSchemaVersion, items: [ClipboardItem] = [], stacks: [SavedStack] = [], settings: Settings = .init(), snippets: [SavedSnippet]? = nil, lastUserCopyID: UUID? = nil) { self.schemaVersion = schemaVersion; self.items = items; self.stacks = stacks; self.settings = settings; self.snippets = snippets; self.lastUserCopyID = lastUserCopyID }
    public var effectiveSnippets: [SavedSnippet] { snippets ?? [] }
    public var allTags: [String] { Array(Set(items.flatMap(\.effectiveTags))).sorted() }
    public var wave1MetadataBytes: Int {
        var total = 0
        for item in items {
            if let note = item.note { total += note.utf8.count + 16 }
            if let tags = item.tags, !tags.isEmpty {
                total += 16 + tags.reduce(0) { $0 + $1.utf8.count + 4 }
            }
        }
        if let snippets {
            for snippet in snippets {
                total += snippet.title.utf8.count + snippet.body.utf8.count + 128
            }
        }
        return total
    }
    public func hasValidWave1Metadata() -> Bool {
        guard items.allSatisfy({ ClipboardAnnotationPolicy.isValidStoredNote($0.note) && ClipboardAnnotationPolicy.isValidStoredTags($0.tags) }) else {
            return false
        }
        if let snippets {
            guard snippets.count <= ClipboardAnnotationPolicy.maxSnippets,
                  Set(snippets.map(\.id)).count == snippets.count,
                  snippets.allSatisfy({ ClipboardAnnotationPolicy.isValidStoredSnippet($0) }) else {
                return false
            }
        }
        return wave1MetadataBytes <= ClipboardAnnotationPolicy.maxAggregateMetadataUTF8Bytes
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
    public var recentItems: [ClipboardItem] { items.filter(\.isRecent).sorted { $0.copiedAt > $1.copiedAt } }
    public func affectedStacks(for id: UUID) -> [SavedStack] { stacks.filter { $0.memberships.contains { $0.itemID == id } } }
    public func search(_ query: String) -> [ClipboardItem] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return recentItems }
        if let exactTag = ClipboardAnnotationPolicy.exactTagQuery(from: query) {
            let tagMatches = items.filter { $0.effectiveTags.contains(exactTag) }.sorted { $0.copiedAt > $1.copiedAt }
            // Preserve exact #tag-only search for regular tags, while allowing literal HEX color queries
            // like `#FF5733` to match untagged color cards as well as any exact tag with that name.
            guard ColorLiteral(hexLiteral: query) != nil else { return tagMatches }
            let seen = Set(tagMatches.map(\.id))
            let colorMatches = items.filter {
                !seen.contains($0.id) && $0.searchText.localizedCaseInsensitiveContains(query)
            }.sorted { $0.copiedAt > $1.copiedAt }
            return tagMatches + colorMatches
        }
        let stackIDs = Set(stacks.filter { $0.name.localizedCaseInsensitiveContains(query) }.flatMap { $0.memberships.map(\.itemID) })
        return items.filter {
            stackIDs.contains($0.id)
                || $0.searchText.localizedCaseInsensitiveContains(query)
                || ($0.note ?? "").localizedCaseInsensitiveContains(query)
                || $0.effectiveTags.contains(where: { $0.localizedCaseInsensitiveContains(query) })
                || ($0.source.name ?? "").localizedCaseInsensitiveContains(query)
        }.sorted { $0.copiedAt > $1.copiedAt }
    }
    public func searchSnippets(_ query: String) -> [SavedSnippet] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching: [SavedSnippet]
        if trimmed.isEmpty {
            matching = effectiveSnippets
        } else {
            matching = effectiveSnippets.filter {
                $0.title.localizedCaseInsensitiveContains(trimmed) || $0.body.localizedCaseInsensitiveContains(trimmed)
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
        note: String?,
        tags: [String]?,
        expectedNote: String? = nil,
        expectedTags: [String]? = nil,
        enforceBaseline: Bool = false
    ) throws {
        guard let index = items.firstIndex(where: { $0.id == id }) else { throw LibraryError.missingItem }
        if enforceBaseline {
            guard items[index].note == expectedNote && items[index].tags == expectedTags else {
                throw LibraryError.annotationConflict
            }
        }
        let normalizedNote = try ClipboardAnnotationPolicy.normalizeNote(note)
        let normalizedTags = try ClipboardAnnotationPolicy.normalizeTags(tags ?? [])
        var candidate = self
        candidate.items[index].note = normalizedNote
        candidate.items[index].tags = normalizedTags
        if candidate.wave1MetadataBytes > wave1MetadataBytes,
           candidate.wave1MetadataBytes > ClipboardAnnotationPolicy.maxAggregateMetadataUTF8Bytes {
            throw LibraryError.manifestTooLarge
        }
        self = candidate
    }
    @discardableResult public mutating func createSnippet(id: UUID = UUID(), title: String, body: String, now: Date) throws -> SavedSnippet {
        let existing = effectiveSnippets
        guard existing.count < ClipboardAnnotationPolicy.maxSnippets else { throw LibraryError.snippetLimitReached }
        guard !existing.contains(where: { $0.id == id }) else { throw LibraryError.invalidSnippet }
        let normalized = try ClipboardAnnotationPolicy.normalizeSnippet(title: title, body: body)
        let snippet = SavedSnippet(id: id, title: normalized.title, body: normalized.body, createdAt: now, updatedAt: now)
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
        now: Date,
        expectedUpdatedAt: Date? = nil
    ) throws -> SavedSnippet {
        var next = effectiveSnippets
        guard let index = next.firstIndex(where: { $0.id == id }) else { throw LibraryError.missingSnippet }
        if let expectedUpdatedAt, next[index].updatedAt != expectedUpdatedAt {
            throw LibraryError.annotationConflict
        }
        let normalized = try ClipboardAnnotationPolicy.normalizeSnippet(title: title, body: body)
        next[index].title = normalized.title
        next[index].body = normalized.body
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
    public mutating func ingest(_ incoming: ClipboardItem, now: Date, sessionRetainedIDs: Set<UUID> = []) throws -> IngestResult {
        guard incoming.payloadByteCount <= settings.captureByteLimit else { throw LibraryError.captureTooLarge }
        var candidate = self
        var removed = candidate.enforceRetention(now: now, sessionRetainedIDs: sessionRetainedIDs)
        if let previousID = lastUserCopyID, let index = candidate.items.firstIndex(where: { $0.id == previousID && $0.fingerprint == incoming.fingerprint }) {
            candidate.items[index].copiedAt = incoming.copiedAt
            candidate.items[index].source = incoming.source
            candidate.items[index].isRecent = true
            removed.formUnion(candidate.enforceRetention(now: now, sessionRetainedIDs: sessionRetainedIDs))
            self = candidate
            return .init(itemID: previousID, inserted: false, removedIDs: removed)
        }
        // Make space before insertion; deliberate saved items and active queue snapshots are protected.
        let saved = candidate.savedIDs
        var totalBytes = candidate.managedPayloadBytes
        if totalBytes + incoming.payloadByteCount > settings.storageByteLimit {
            var evictedIDs = Set<UUID>()
            for item in candidate.items.sorted(by: { $0.copiedAt < $1.copiedAt }) where totalBytes + incoming.payloadByteCount > settings.storageByteLimit {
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
        candidate.items.append(incoming)
        candidate.lastUserCopyID = incoming.id
        removed.formUnion(candidate.enforceRetention(now: now, sessionRetainedIDs: sessionRetainedIDs))
        self = candidate
        return .init(itemID: incoming.id, inserted: true, removedIDs: removed)
    }
    @discardableResult public mutating func enforceRetention(now: Date, sessionRetainedIDs: Set<UUID> = [], endingSession: Bool = false) -> Set<UUID> {
        let saved = savedIDs
        for index in items.indices {
            let expired = settings.retention.duration.map { now.timeIntervalSince(items[index].copiedAt) >= $0 } ?? endingSession
            if expired { items[index].isRecent = false }
        }
        let eligible = items.filter { $0.isRecent && !saved.contains($0.id) }.sorted { $0.copiedAt > $1.copiedAt }
        let excess = Set(eligible.dropFirst(max(0, settings.recentLimit)).map(\.id))
        for index in items.indices where excess.contains(items[index].id) { items[index].isRecent = false }
        var removed = Set(items.filter { !$0.isRecent && !saved.contains($0.id) && !sessionRetainedIDs.contains($0.id) }.map(\.id))
        items.removeAll { removed.contains($0.id) }
        var totalBytes = managedPayloadBytes
        if totalBytes > settings.storageByteLimit {
            var budgetEvicted = Set<UUID>()
            for item in items.sorted(by: { $0.copiedAt < $1.copiedAt }) where totalBytes > settings.storageByteLimit {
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
        let unsaved = items.filter { !saved.contains($0.id) }
        var bytes = unsaved.reduce(0) { $0 + $1.payloadByteCount }
        var removed = Set<UUID>()
        for item in unsaved.sorted(by: { $0.copiedAt < $1.copiedAt }) where bytes > budget {
            deleteEverywhere(item.id); bytes -= item.payloadByteCount; removed.insert(item.id)
        }
        return removed
    }
    public mutating func deleteEverywhere(_ id: UUID) {
        items.removeAll { $0.id == id }; for index in stacks.indices { stacks[index].memberships.removeAll { $0.itemID == id } }; if lastUserCopyID == id { lastUserCopyID = nil }
    }
    @discardableResult public mutating func deleteAll() -> Set<UUID> { let ids = Set(items.map(\.id)); items.removeAll(); stacks.removeAll(); snippets = nil; lastUserCopyID = nil; return ids }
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
