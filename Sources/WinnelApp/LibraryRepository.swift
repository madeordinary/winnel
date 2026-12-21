import Foundation
import WinnelCore
import WinnelPlatform
import WinnelStorage

struct RepositorySnapshot: Sendable {
    var state: LibraryState
    var usage: Int
    var warning: Bool = false
    /// True when THIS snapshot's commit failed vault-directory `fsync` after `renameat`
    /// (surfaces `.cleanupFailed` recovery).
    var manifestDurabilityUnconfirmed: Bool = false
    /// True whenever the repository still has an unsynchronized manifest rename pending from
    /// this or an earlier commit (preserved across no-op returns and RAM-only fast paths).
    var manifestDirSyncPending: Bool = false
    /// True ONLY when this snapshot positively synchronized the vault directory on disk (via
    /// `vault.commit`, `vault.syncManifestDirectory`, or `vault.reset`) — NEVER true on RAM-only
    /// fast paths or no-op returns.
    var manifestDirSyncedOnCommit: Bool = false
    var revision: Int = 0
}
/// Capacity eviction or compaction is its own committed transaction. If the subsequent
/// operation fails (or Stage-1 cleanup fails before Stage 2 runs), callers must adopt
/// `snapshot` before reporting `cause` (preserving `incompleteOperation` wording).
struct RepositoryTransitionError: Error, Sendable {
    let snapshot: RepositorySnapshot
    let cause: any Error
    let incompleteOperation: Bool

    init(snapshot: RepositorySnapshot, cause: any Error, incompleteOperation: Bool = false) {
        self.snapshot = snapshot
        self.cause = cause
        self.incompleteOperation = incompleteOperation
    }
}
actor FixtureVaultKeys: VaultKeyProvider {
    private let bytes = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
    func key(createIfMissing: Bool) -> Data? { bytes }
}
/// Result of an atomic Copy & Pin transaction inside the repository FIFO.
struct PinAndLoadResult: Sendable {
    var snapshot: RepositorySnapshot
    var payload: ClipPayload
}
/// Batch entry for coalesced on-device OCR persistence commits.
struct OCRBatchUpdate: Sendable {
    let itemID: UUID
    let fingerprint: String
    let occurrence: ItemOccurrence?
    let text: String?
    let status: OCRStatus
    init(itemID: UUID, fingerprint: String, occurrence: ItemOccurrence? = nil, text: String?, status: OCRStatus) {
        self.itemID = itemID
        self.fingerprint = fingerprint
        self.occurrence = occurrence
        self.text = text
        self.status = status
    }
}
struct OCRBatchResult: Sendable {
    let snapshot: RepositorySnapshot
    let persistedIDs: Set<UUID>
    let sessionOnlyIDs: Set<UUID>
}
/// Input entry for atomic Drop Shelf / Inbound Stack Drop batch insertion.
enum ExplicitBatchInput: Sendable {
    case external(payload: ClipPayload, source: SourceApplication)
    case libraryOccurrence(ItemOccurrence, requireRecent: Bool = false)
}
/// A write was refused because this repository has not validated the library it would replace.
struct RepositoryWriteRefused: Error, Equatable {}
/// FIFO transaction ownership extends across vault awaits; actor isolation alone would not suffice.
actor LibraryRepository {
    /// Saving replaces the whole manifest and garbage-collects every payload it omits, so only a
    /// validated load, a verified-empty vault or an explicit reset may authorize writes.
    private enum WriteAuthorization { case unknown, granted, revoked }
    private var writeAuthorization = WriteAuthorization.unknown
    /// Set when a committed manifest's garbage collection failed; the next load retries it.
    private var cleanupPending = false
    /// Set when a manifest rename succeeded in memory/VFS but vault-directory `fsync` failed.
    private var manifestDirSyncPending = false
    /// Revision-bound immutable lookup tables reused inside FIFO so multi-item authorization
    /// never reconstructs O(N) dictionaries per item read.
    private var lookupCacheRevision = -1
    private var cachedSavedIDs: Set<UUID> = []
    private var cachedItemsByID: [UUID: ClipboardItem] = [:]
    private var cachedStackIDs: Set<UUID> = []
    private func invalidateLookupCache() {
        lookupCacheRevision = -1
        cachedSavedIDs.removeAll(keepingCapacity: false)
        cachedItemsByID.removeAll(keepingCapacity: false)
        cachedStackIDs.removeAll(keepingCapacity: false)
    }
    private func advanceRevision() {
        revision += 1
        invalidateLookupCache()
    }
    private func makeSnapshot(
        state snapshotState: LibraryState? = nil,
        usage: Int,
        warning: Bool = false,
        manifestDurabilityUnconfirmed: Bool = false,
        manifestDirSyncedOnCommit: Bool = false
    ) -> RepositorySnapshot {
        RepositorySnapshot(
            state: snapshotState ?? state,
            usage: usage,
            warning: warning,
            manifestDurabilityUnconfirmed: manifestDurabilityUnconfirmed,
            manifestDirSyncPending: manifestDirSyncPending,
            manifestDirSyncedOnCommit: manifestDirSyncedOnCommit,
            revision: revision
        )
    }
    var lookupCacheCountForTesting: Int { cachedItemsByID.count }
    private func currentLookupCache() -> (savedIDs: Set<UUID>, itemsByID: [UUID: ClipboardItem], stackIDs: Set<UUID>) {
        if lookupCacheRevision != revision {
            cachedSavedIDs = state.savedIDs
            cachedItemsByID = Dictionary(uniqueKeysWithValues: state.items.map { ($0.id, $0) })
            cachedStackIDs = Set(state.stacks.map(\.id))
            lookupCacheRevision = revision
        }
        return (cachedSavedIDs, cachedItemsByID, cachedStackIDs)
    }
    /// Live payload UUIDs whose read failure triggered recovery; Retry must re-verify them.
    private var failedPayloadIDs: Set<UUID> = []
    /// A read or commit that shows the library can't be read (not a busy vault or a full one)
    /// revokes writes until a later load validates the library again.
    private func noteFailure(_ error: Error, payloadID: UUID? = nil) {
        if error is KeychainVaultError || error is DecodingError || error is ManifestCodecError {
            writeAuthorization = .revoked
            if let payloadID { failedPayloadIDs.insert(payloadID) }
            return
        }
        guard let vaultError = error as? VaultError else { return }
        if payloadID != nil && vaultError == .sizeLimit {
            writeAuthorization = .revoked
            failedPayloadIDs.insert(payloadID!)
            return
        }
        guard ![.busy, .sizeLimit, .storageLimit, .manifestDirectorySyncFailed, .garbageCollectionFailed].contains(vaultError) else { return }
        writeAuthorization = .revoked
        if let payloadID { failedPayloadIDs.insert(payloadID) }
    }
    nonisolated let directory: URL
    private let vault: EncryptedVault
    private let vaultLimits: VaultLimits
    private var state = LibraryState()
    private var memoryPayloads: [UUID: ClipPayload] = [:]
    private var revision = 0
    private var hasLoaded = false
    private let beforeMutation: (@Sendable () async -> Void)?
    private let beforePayloadRead: (@Sendable (UUID) async -> Void)?
    private let clock: @Sendable () -> Date
    var memoryPayloadIDs: Set<UUID> { Set(memoryPayloads.keys) }
    var queuedTransactionCount: Int { waiters.count }
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    static let ramBudget = 64 * 1024 * 1024
    init(directory: URL, provider: any VaultKeyProvider, vaultLimits: VaultLimits = .init(), vaultFailureInjector: (@Sendable (VaultCommitStage) throws -> Void)? = nil, beforePayloadRead: (@Sendable (UUID) async -> Void)? = nil, beforeMutation: (@Sendable () async -> Void)? = nil, clock: @escaping @Sendable () -> Date = { Date() }) throws { self.directory = directory; vault = try EncryptedVault(directory: directory, keyProvider: provider, limits: vaultLimits, failureInjector: vaultFailureInjector); self.vaultLimits = vaultLimits; self.beforePayloadRead = beforePayloadRead; self.beforeMutation = beforeMutation; self.clock = clock }
    private func acquire() async {
        if !locked { locked = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func release() { if waiters.isEmpty { locked = false } else { waiters.removeFirst().resume() } }
    func clearCachedKey() async { await vault.clearCachedKey() }
    /// Explicitly confirms vault-directory durability for an earlier unsynchronized manifest rename.
    func syncManifestDirectory() async throws {
        await acquire(); defer { release() }
        try await vault.syncManifestDirectory()
        manifestDirSyncPending = false
    }
    /// Confirms vault-directory durability under FIFO ownership without throwing, returning the
    /// synchronized repository revision once `fsync(fd)` succeeds on the vault directory, or `nil`
    /// if directory synchronization failed.
    func confirmManifestDirectorySynced() async -> Int? {
        await acquire(); defer { release() }
        do {
            try await vault.syncManifestDirectory()
            manifestDirSyncPending = false
            return revision
        } catch {
            manifestDirSyncPending = true
            return nil
        }
    }
    /// Discards volatile unsaved RAM-only session items and in-memory payloads ONLY once quit has
    /// been confirmed (never before a user can choose Cancel Quit). Does not rewrite disk because
    /// `persistentSnapshot()` already excludes unsaved RAM-only clips.
    func discardVolatileSessionItemsForConfirmedQuit(now: Date) async -> RepositorySnapshot {
        await acquire(); defer { release() }
        _ = state.enforceRetention(now: now, sessionRetainedIDs: [], endingSession: true)
        memoryPayloads.removeAll()
        advanceRevision()
        let usage = (try? await vault.usageBytes()) ?? 0
        return makeSnapshot(usage: usage)
    }
    private func payloadUnlocked(_ id: UUID, allowInteractiveKey: Bool = false) async throws -> ClipPayload {
        if let payload = memoryPayloads[id] { return payload }
        do {
            return try JSONDecoder().decode(ClipPayload.self, from: await vault.readPayload(id: id, allowInteractiveKey: allowInteractiveKey))
        } catch {
            noteFailure(error, payloadID: id)
            throw error
        }
    }
    func payload(_ id: UUID) async throws -> ClipPayload {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        await beforePayloadRead?(id)
        try Task.checkCancellation()
        let payload: ClipPayload
        do { payload = try await payloadUnlocked(id) } catch { noteFailure(error, payloadID: id); throw error }
        try Task.checkCancellation()
        return payload
    }
    /// Reads a payload only if the target item (and, for multi-item/stack operations, the entire
    /// required item set and stack) is still live in the authoritative manifest inside the FIFO.
    /// A retention eviction or delete returns nil instead of revoking writes; a missing payload for
    /// a LIVE item still fails closed and triggers recovery.
    func payloadIfLive(
        _ id: UUID,
        requiringOccurrence expectedOccurrence: ItemOccurrence? = nil,
        requiringLive requiredIDs: Set<UUID>? = nil,
        requiringOccurrences requiredOccurrences: [UUID: ItemOccurrence]? = nil,
        requiringStack stackID: UUID? = nil,
        requireOrdinarilyEligible: Bool = false,
        isStillAuthorized: @Sendable () async -> Bool = { true }
    ) async throws -> ClipPayload? {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        guard await isStillAuthorized() else { throw CancellationError() }
        func isAuthorizedLive() -> Bool {
            let now = clock()
            let cache = currentLookupCache()
            let saved = cache.savedIDs
            let itemsByID = cache.itemsByID
            guard let target = itemsByID[id] else { return false }
            if let expectedOccurrence, target.occurrenceToken != expectedOccurrence { return false }
            if requireOrdinarilyEligible, !state.isOrdinarilyEligible(target, at: now, savedIDs: saved) {
                return false
            }
            if let requiredOccurrences {
                for (reqID, reqOcc) in requiredOccurrences {
                    guard let reqItem = itemsByID[reqID], reqItem.occurrenceToken == reqOcc else { return false }
                    if requireOrdinarilyEligible, !state.isOrdinarilyEligible(reqItem, at: now, savedIDs: saved) {
                        return false
                    }
                }
            }
            if let requiredIDs {
                for reqID in requiredIDs where requiredOccurrences?[reqID] == nil {
                    guard let reqItem = itemsByID[reqID] else { return false }
                    if requireOrdinarilyEligible, !state.isOrdinarilyEligible(reqItem, at: now, savedIDs: saved) {
                        return false
                    }
                }
            }
            if let stackID, !cache.stackIDs.contains(stackID) { return false }
            return true
        }
        guard isAuthorizedLive() else { return nil }
        if let beforePayloadRead {
            await beforePayloadRead(id)
            try Task.checkCancellation()
            guard await isStillAuthorized() else { throw CancellationError() }
            guard isAuthorizedLive() else { return nil }
        }
        let payload: ClipPayload
        do { payload = try await payloadUnlocked(id) } catch { noteFailure(error, payloadID: id); throw error }
        try Task.checkCancellation()
        guard await isStillAuthorized() else { throw CancellationError() }
        guard isAuthorizedLive() else { return nil }
        return payload
    }
    enum CopyAndDeletePayloadResult {
        case authorized(ClipPayload)
        case missing
        case stale
        case becameSaved
        case savedReferencesChanged
    }
    /// Atomically verifies inside the repository FIFO that the item is live, matches its exact
    /// occurrence token, and matches either unsaved status or the reviewed saved-deletion approval
    /// BEFORE reading the payload for Copy & Delete (preventing clipboard writes on stale approvals).
    func payloadForCopyAndDelete(
        _ id: UUID,
        occurrence: ItemOccurrence,
        savedApproval: (wasPinned: Bool, affectedStackIDs: Set<UUID>)?
    ) async throws -> CopyAndDeletePayloadResult {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        func evaluateAuthorization() -> CopyAndDeletePayloadResult? {
            guard let live = state.items.first(where: { $0.id == id }) else { return .missing }
            guard live.occurrenceToken == occurrence else { return .stale }
            guard state.isOrdinarilyEligible(live, at: clock()) else { return .missing }
            if let approval = savedApproval {
                let liveStacks = Set(state.affectedStacks(for: id).map(\.id))
                guard live.isPinned == approval.wasPinned, liveStacks == approval.affectedStackIDs else {
                    return .savedReferencesChanged
                }
            } else if state.isSaved(id) {
                return .becameSaved
            }
            return nil
        }
        if let rejection = evaluateAuthorization() { return rejection }
        await beforePayloadRead?(id)
        try Task.checkCancellation()
        if let rejection = evaluateAuthorization() { return rejection }
        let payload: ClipPayload
        do { payload = try await payloadUnlocked(id) } catch { noteFailure(error, payloadID: id); throw error }
        try Task.checkCancellation()
        if let rejection = evaluateAuthorization() { return rejection }
        return .authorized(payload)
    }
    /// Verifies inside FIFO that a saved snippet still matches the caller's expected snapshot
    /// (and, when `requiringUniqueExactTitle` is supplied, remains uniquely named) before execution.
    func snippetMatchesInFIFO(
        _ expected: SavedSnippet,
        requiringUniqueExactTitle exactTitle: String? = nil,
        isStillAuthorized: @Sendable () async -> Bool = { true }
    ) async -> Bool {
        await acquire(); defer { release() }
        guard writeAuthorization == .granted, await isStillAuthorized(), !Task.isCancelled else { return false }
        if let exactTitle {
            let exactMatches = state.effectiveSnippets.filter { $0.title == exactTitle }
            guard exactMatches.count == 1, exactMatches[0] == expected else { return false }
            return true
        }
        return state.effectiveSnippets.first(where: { $0.id == expected.id }) == expected
    }
    /// Reads searchable plain text and authoritative URL metadata for a single live, ordinarily
    /// eligible item inside the repository FIFO, then immediately releases the FIFO so coalescing
    /// background search hydration never starves captures or copies.
    /// Returns `nil` harmlessly when the item expired, changed occurrence, or was deleted; fails closed on vault corruption.
    func payloadTextForSearch(
        _ id: UUID,
        expectedOccurrence: ItemOccurrence? = nil
    ) async throws -> (text: String?, plainText: String?, explicitURL: String?, revision: Int)? {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        func eligibleLiveItem() -> ClipboardItem? {
            let cache = currentLookupCache()
            guard let item = cache.itemsByID[id],
                  expectedOccurrence == nil || item.occurrenceToken == expectedOccurrence,
                  state.isOrdinarilyEligible(item, at: clock(), savedIDs: cache.savedIDs) else {
                return nil
            }
            return item
        }
        guard let initial = eligibleLiveItem() else { return nil }
        let expectedOcc = expectedOccurrence ?? initial.occurrenceToken
        let readRevision = revision
        await beforePayloadRead?(id)
        try Task.checkCancellation()
        guard revision == readRevision,
              let beforeRead = eligibleLiveItem(),
              beforeRead.occurrenceToken == expectedOcc else { return nil }
        let payload: ClipPayload
        do { payload = try await payloadUnlocked(id) } catch { noteFailure(error, payloadID: id); throw error }
        try Task.checkCancellation()
        guard revision == readRevision,
              let afterRead = eligibleLiveItem(),
              afterRead.occurrenceToken == expectedOcc else { return nil }
        let validatedFullURL: String? = payload.explicitURLString.flatMap { raw in
            guard LocalLinkInfo.validatedOpenURL(raw) != nil else { return nil }
            let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " "))
            return trimmed.isEmpty ? nil : trimmed
        }
        return (payload.searchableText, payload.plainText, validatedFullURL, readRevision)
    }
    /// Non-blocking, zero-rewrite in-memory backfill for legacy `.url` items lacking v2 metadata.
    /// Reads each legacy URL payload in its own brief FIFO transaction (so foreground captures never
    /// stall or drop), then revalidates exact occurrences and applies the derived metadata strictly
    /// in memory — untouched v1 vaults keep byte-identical ciphertext on disk until the next ordinary
    /// persistent save naturally commits the enriched metadata.
    func backfillLegacyURLMetadataIfNeeded(
        isStillAuthorized: @Sendable () async -> Bool = { true }
    ) async throws -> RepositorySnapshot? {
        let candidates: [(id: UUID, occurrence: ItemOccurrence)]
        do {
            await acquire(); defer { release() }
            guard writeAuthorization == .granted, await isStillAuthorized(), !Task.isCancelled else { return nil }
            candidates = state.items
                .filter { $0.kind == .url && $0.singleLineDirectPasteEligible == nil }
                .map { ($0.id, $0.occurrenceToken) }
        }
        guard !candidates.isEmpty else { return nil }

        struct BackfillMetadata {
            let id: UUID
            let occurrence: ItemOccurrence
            let searchText: String
            let searchTextTruncated: Bool?
            let explicitURL: String?
            let singleLineEligible: Bool
            let plainSingleLineEligible: Bool
            let hasEmbeddedImage: Bool
            let searchTextSynthesized: Bool
        }
        var updates: [BackfillMetadata] = []
        updates.reserveCapacity(candidates.count)
        // Maintain a revision-bound ID->index map across per-item FIFO reads so large legacy
        // backfills stay strictly O(N) rather than quadratic.
        var cachedIndexRevision = -1
        var indexByID: [UUID: Int] = [:]

        for candidate in candidates {
            guard await isStillAuthorized(), !Task.isCancelled else { return nil }
            let payload: ClipPayload?
            do {
                await acquire(); defer { release() }
                guard writeAuthorization == .granted, await isStillAuthorized(), !Task.isCancelled else { return nil }
                if cachedIndexRevision != revision {
                    indexByID = Dictionary(uniqueKeysWithValues: state.items.enumerated().map { ($1.id, $0) })
                    cachedIndexRevision = revision
                }
                guard let liveIdx = indexByID[candidate.id],
                      state.items.indices.contains(liveIdx),
                      state.items[liveIdx].id == candidate.id,
                      state.items[liveIdx].occurrenceToken == candidate.occurrence,
                      state.items[liveIdx].kind == .url,
                      state.items[liveIdx].singleLineDirectPasteEligible == nil else {
                    continue
                }
                do { payload = try await payloadUnlocked(candidate.id) } catch { noteFailure(error, payloadID: candidate.id); throw error }
            }
            guard let payload else { continue }
            let text = payload.searchableText ?? ""
            let bounded = ClipboardItem.boundedUTF8(text, maxUTF8Bytes: ClipboardItem.maxSearchTextUTF8Bytes, maxCharacters: ClipboardItem.maxSearchTextCharacters)
            updates.append(BackfillMetadata(
                id: candidate.id,
                occurrence: candidate.occurrence,
                searchText: bounded.text,
                searchTextTruncated: bounded.truncated ? true : nil,
                explicitURL: ClipboardItem.normalizedStoredExplicitURL(payload.explicitURLString),
                singleLineEligible: PastePolicy.isSingleLineTextPayload(payload),
                plainSingleLineEligible: payload.isPlainTextByDefaultSingleLineEligible(kind: .url),
                hasEmbeddedImage: payload.hasEmbeddedImage,
                searchTextSynthesized: payload.hasSynthesizedSearchText
            ))
        }
        guard !updates.isEmpty else { return nil }

        await acquire(); defer { release() }
        guard writeAuthorization == .granted, await isStillAuthorized(), !Task.isCancelled else { return nil }
        // Budget string-field expansion (`searchText` + `explicitURL`) against BOTH the 32 MiB
        // manifest ceiling AND remaining total vault storage/staging headroom so backfilling
        // thousands of legacy URLs near the 2 GiB vault cap can never block subsequent deletions.
        let existingManifestBytes = (try? ManifestCodec.encode(state.persistentSnapshot()).count) ?? 0
        let manifestTargetBudget = max(0, (vaultLimits.manifestBytes * 3) / 4)
        let manifestHeadroom = max(0, manifestTargetBudget - existingManifestBytes)
        let currentVaultUsage = (try? await vault.usageBytes()) ?? vaultLimits.totalBytes
        // Recheck authorization across the `vault.usageBytes()` suspension point before mutating state.
        guard writeAuthorization == .granted, await isStillAuthorized(), !Task.isCancelled else { return nil }
        // Atomic commit stages the new manifest beside the existing vault files and may upgrade
        // legacy v2 UInt16 flags to v3 UInt32 flags (+2 bytes/item).
        let stagingReserve = existingManifestBytes + (state.items.count * 2) + 65_536
        let storageHeadroom = max(0, (vaultLimits.totalBytes - currentVaultUsage - stagingReserve) / 2)
        var remainingStringHeadroom = min(manifestHeadroom, storageHeadroom)
        let updatesByID = Dictionary(uniqueKeysWithValues: updates.map { ($0.id, $0) })
        var changed = false
        for index in state.items.indices {
            let id = state.items[index].id
            guard let update = updatesByID[id],
                  state.items[index].occurrenceToken == update.occurrence,
                  state.items[index].kind == .url,
                  state.items[index].singleLineDirectPasteEligible == nil else {
                continue
            }
            let addedSearchBytes = max(0, update.searchText.utf8.count - state.items[index].searchText.utf8.count)
            let addedURLBytes = update.explicitURL.map { $0.utf8.count + 4 } ?? 0
            let totalAdded = addedSearchBytes + addedURLBytes
            if totalAdded <= remainingStringHeadroom {
                state.items[index].searchText = update.searchText
                state.items[index].searchTextTruncated = update.searchTextTruncated
                state.items[index].explicitURL = update.explicitURL
                remainingStringHeadroom -= totalAdded
            } else {
                // Keep existing compact `searchText` and mark truncated so RAM FullTextSearchIndex
                // hydrates it on demand without pushing the manifest toward the 32 MiB cap.
                state.items[index].searchTextTruncated = true
            }
            state.items[index].singleLineDirectPasteEligible = update.singleLineEligible
            state.items[index].plainTextSingleLineDirectPasteEligible = update.plainSingleLineEligible
            state.items[index].hasEmbeddedImage = update.hasEmbeddedImage
            state.items[index].searchTextSynthesized = update.searchTextSynthesized
            changed = true
        }
        guard changed else { return nil }
        advanceRevision()
        return makeSnapshot(usage: (try? await vault.usageBytes()) ?? 0)
    }
    func load(now: Date, allowInteractiveKey: Bool = false) async throws -> RepositorySnapshot {
        await acquire(); defer { release() }
        let previousState = state
        let previousMemory = memoryPayloads
        do {
            guard let manifest = try await vault.loadManifest(allowInteractiveKey: allowInteractiveKey) else {
                hasLoaded = true; writeAuthorization = .granted; failedPayloadIDs.removeAll()
                return makeSnapshot(usage: 0)
            }
            var loaded: LibraryState
            do {
                loaded = try ManifestCodec.decode(manifest)
            } catch ManifestCodecError.unsupportedVersion {
                throw VaultError.unsupportedVersion
            } catch {
                throw VaultError.corruptData
            }
            // Sanitize stored `explicitURL` hints and Wave 2 optional rules/collections/OCR state
            // in memory before structural validation so tightened rules in point releases never
            // drop the user into `.unreadable` recovery.
            for index in loaded.items.indices {
                loaded.items[index].explicitURL = ClipboardItem.normalizedStoredExplicitURL(loaded.items[index].explicitURL)
            }
            loaded.sanitizeWave2LoadState()
            loaded.sanitizeWave3LoadState()
            guard loaded.isStructurallyValid(maxPayloadBytes: max(vaultLimits.payloadBytes, CapturePolicy.maxByteLimit)) else {
                throw VaultError.corruptData
            }
            let diskState = loaded
            // Reopening after a recoverable failure is not a new session. Keep RAM-only
            // entries whose payloads still exist in this process; a new repository has none.
            if hasLoaded, previousState.settings.retention == .ramOnly, loaded.settings.retention == .ramOnly {
                let diskIDs = Set(loaded.items.map(\.id))
                let previousSaved = previousState.savedIDs
                loaded.items += previousState.items.filter { !previousSaved.contains($0.id) && previousMemory[$0.id] != nil && !diskIDs.contains($0.id) }
                if let id = previousState.lastUserCopyID, loaded.items.contains(where: { $0.id == id }) { loaded.lastUserCopyID = id }
            }
            loaded.enforceRetention(now: now, endingSession: !hasLoaded && loaded.settings.retention == .ramOnly)
            // Re-verify any persisted live payloads whose earlier read/decode failure triggered recovery
            // before declaring the library reopened.
            let persistedIDs = Set(loaded.persistentSnapshot().items.map(\.id))
            for failedID in failedPayloadIDs where persistedIDs.contains(failedID) {
                _ = try await payloadUnlocked(failedID, allowInteractiveKey: allowInteractiveKey)
            }
            failedPayloadIDs.removeAll()
            // If an earlier manifest rename succeeded without directory fsync confirmation,
            // explicitly re-sync the vault directory before declaring cleanup resolved.
            let hadPendingDirSync = manifestDirSyncPending
            var dirSyncStillFailed = false
            var didSyncManifestDir = false
            if manifestDirSyncPending {
                do {
                    try await vault.syncManifestDirectory()
                    manifestDirSyncPending = false
                    didSyncManifestDir = true
                } catch {
                    dirSyncStillFailed = true
                }
            }
            // Remove leftover stage files / unreferenced sealed payloads ONLY after vault-directory
            // synchronization is confirmed (even on a fresh repository instance after crash/relaunch),
            // so payloads referenced by an earlier durable manifest are never unlinked before its
            // replacement is durably synced on disk.
            let diskReferencedIDs = Set(diskState.persistentSnapshot().items.map(\.id))
            var orphanCleanupFailed = false
            if !dirSyncStillFailed {
                if try await vault.hasOrphanArtifacts(retaining: diskReferencedIDs) {
                    if !hadPendingDirSync {
                        do {
                            try await vault.syncManifestDirectory()
                            manifestDirSyncPending = false
                            didSyncManifestDir = true
                        } catch {
                            dirSyncStillFailed = true
                            manifestDirSyncPending = true
                        }
                    }
                    if !dirSyncStillFailed {
                        do {
                            try await vault.removeOrphanArtifacts(retaining: diskReferencedIDs)
                            cleanupPending = false
                        } catch {
                            orphanCleanupFailed = true
                        }
                    }
                } else if hadPendingDirSync {
                    cleanupPending = false
                }
            }
            state = diskState
            let snapshot: RepositorySnapshot
            if loaded.persistentSnapshot() != diskState.persistentSnapshot() || cleanupPending {
                do {
                    snapshot = try await save(loaded, additions: [:], allowInteractiveKey: allowInteractiveKey)
                } catch let capacityError where (capacityError as? VaultError) == .storageLimit || (capacityError as? LibraryError) == .manifestTooLarge {
                    // The disk manifest is authentic and readable; adopt `diskState` (never empty
                    // `previousState`) and surface a transition error so the user can open Settings
                    // or Saved Stacks and delete items to free space.
                    let diskLiveIDs = Set(diskState.items.map(\.id))
                    state = diskState
                    memoryPayloads = memoryPayloads.filter { diskLiveIDs.contains($0.key) }
                    hasLoaded = true
                    writeAuthorization = .granted
                    advanceRevision()
                    let usage = (try? await vault.usageBytes()) ?? 0
                    let authoritative = makeSnapshot(
                        state: diskState,
                        usage: usage,
                        warning: false,
                        manifestDurabilityUnconfirmed: dirSyncStillFailed,
                        manifestDirSyncedOnCommit: didSyncManifestDir && !dirSyncStillFailed
                    )
                    throw RepositoryTransitionError(snapshot: authoritative, cause: capacityError)
                }
            } else {
                state = loaded
                let liveIDs = Set(loaded.items.map(\.id)); memoryPayloads = memoryPayloads.filter { liveIDs.contains($0.key) }
                advanceRevision()
                snapshot = makeSnapshot(
                    state: loaded,
                    usage: try await vault.usageBytes(),
                    warning: orphanCleanupFailed || dirSyncStillFailed,
                    manifestDurabilityUnconfirmed: dirSyncStillFailed,
                    manifestDirSyncedOnCommit: didSyncManifestDir && !dirSyncStillFailed
                )
            }
            hasLoaded = true; writeAuthorization = .granted
            return snapshot
        } catch let transition as RepositoryTransitionError {
            throw transition
        } catch {
            state = previousState; memoryPayloads = previousMemory
            invalidateLookupCache()
            writeAuthorization = .revoked
            throw error
        }
    }
    /// Runs inside the FIFO transaction, before any candidate state is built.
    private func authorizeWrite() async throws {
        switch writeAuthorization {
        case .granted: return
        case .revoked: throw RepositoryWriteRefused()
        case .unknown:
            // Used before any load: only an empty vault may be written.
            guard try await vault.loadManifest() == nil else { throw RepositoryWriteRefused() }
            writeAuthorization = .granted
        }
    }
    var isWritable: Bool { writeAuthorization == .granted }
    /// Encodes `candidate.persistentSnapshot()` within `maxBytes`, evaluating eligible smaller
    /// legacy framing (`WNLM\x04` / `WNLM\x03`) BEFORE shedding oldest-first disposable persisted OCR
    /// so near-full v4/v3 vaults never discard OCR unnecessarily due solely to v5 framing overhead.
    private func encodeManifestFitting(_ candidate: inout LibraryState, maxBytes: Int) throws -> Data {
        candidate.prepareForV2Persistence()
        var persisted = candidate.persistentSnapshot()
        var data = try ManifestCodec.encode(persisted)

        func trySmallerEligibleFraming(on snap: LibraryState, currentData: Data, state: inout LibraryState) throws -> Data {
            var best = currentData
            if best.count > maxBytes && !snap.hasWave3PersistentFields {
                var v4Snap = snap
                v4Snap.schemaVersion = 3
                let v4Data = try ManifestCodec.encode(v4Snap, formatVersion: ManifestCodec.binaryFormatVersionV4)
                if v4Data.count < best.count {
                    state.schemaVersion = 3
                    best = v4Data
                }
            }
            if best.count > maxBytes && !snap.hasWave2PersistentFields && !snap.hasWave3PersistentFields {
                var v3Snap = snap
                v3Snap.schemaVersion = 2
                let v3Data = try ManifestCodec.encode(v3Snap, formatVersion: ManifestCodec.binaryFormatVersionV3)
                if v3Data.count < best.count {
                    state.schemaVersion = 2
                    best = v3Data
                }
            }
            return best
        }

        data = try trySmallerEligibleFraming(on: persisted, currentData: data, state: &candidate)
        while data.count > maxBytes {
            guard candidate.persistentSnapshot().ocrMetadataBytes > 0 else { break }
            let overflow = data.count - maxBytes
            let freed = candidate.shedDisposableOCR(targetBytesToFree: max(1, overflow))
            guard freed > 0 else { break }
            candidate.prepareForV2Persistence()
            persisted = candidate.persistentSnapshot()
            data = try ManifestCodec.encode(persisted)
            data = try trySmallerEligibleFraming(on: persisted, currentData: data, state: &candidate)
        }
        return data
    }

    /// Evaluates `EncryptedVault.commit`'s exact staging and retained-capacity equations for a
    /// candidate persistent snapshot and encoded manifest size.
    private func commitFitsDisk(
        persisted: LibraryState,
        manifestRaw: Int,
        addedPayloadDiskBytesByID: [UUID: Int],
        diskAccounting: (totalBytes: Int, manifestBytes: Int, payloadSizes: [UUID: Int])
    ) -> Bool {
        let overhead = EncryptedVault.sealOverhead
        let manifestSealed = manifestRaw + overhead
        let totalAdded = addedPayloadDiskBytesByID.values.reduce(0, +)
        guard manifestRaw <= vaultLimits.manifestBytes,
              manifestSealed <= vaultLimits.totalBytes,
              totalAdded <= vaultLimits.totalBytes - manifestSealed,
              diskAccounting.totalBytes <= vaultLimits.totalBytes - (manifestSealed + totalAdded) else {
            return false
        }
        let retainedBytes = persisted.items.reduce(0) { total, item in
            total + (addedPayloadDiskBytesByID[item.id] ?? diskAccounting.payloadSizes[item.id] ?? 0)
        }
        return retainedBytes <= vaultLimits.totalBytes - (2 * manifestSealed)
    }

    /// Evaluates eligible smaller framing (`WNLM\x04` / `WNLM\x03`) first before iteratively shedding
    /// minimal oldest-first disposable persisted OCR until `candidate` fits both physical
    /// disk equations or no further disposable OCR remains.
    private func fitManifestForPhysicalCapacity(
        _ candidate: inout LibraryState,
        addedPayloadDiskBytesByID: [UUID: Int],
        diskAccounting: (totalBytes: Int, manifestBytes: Int, payloadSizes: [UUID: Int])
    ) throws -> (fits: Bool, manifest: Data) {
        var probe = candidate
        probe.prepareForV2Persistence()
        var persisted = probe.persistentSnapshot()
        var data = try ManifestCodec.encode(persisted)
        let overhead = EncryptedVault.sealOverhead
        let totalAdded = addedPayloadDiskBytesByID.values.reduce(0, +)

        func encodeBestEligible(for currentProbe: inout LibraryState) throws -> (persisted: LibraryState, data: Data, fits: Bool) {
            currentProbe.prepareForV2Persistence()
            var snap = currentProbe.persistentSnapshot()
            var bestData = try ManifestCodec.encode(snap)
            var fits = commitFitsDisk(persisted: snap, manifestRaw: bestData.count, addedPayloadDiskBytesByID: addedPayloadDiskBytesByID, diskAccounting: diskAccounting)
            if !fits && !snap.hasWave3PersistentFields {
                var v4Snap = snap
                v4Snap.schemaVersion = 3
                let v4Data = try ManifestCodec.encode(v4Snap, formatVersion: ManifestCodec.binaryFormatVersionV4)
                if v4Data.count < bestData.count {
                    currentProbe.schemaVersion = 3
                    snap = v4Snap
                    bestData = v4Data
                    fits = commitFitsDisk(persisted: snap, manifestRaw: bestData.count, addedPayloadDiskBytesByID: addedPayloadDiskBytesByID, diskAccounting: diskAccounting)
                }
            }
            if !fits && !snap.hasWave2PersistentFields && !snap.hasWave3PersistentFields {
                var v3Snap = snap
                v3Snap.schemaVersion = 2
                let v3Data = try ManifestCodec.encode(v3Snap, formatVersion: ManifestCodec.binaryFormatVersionV3)
                if v3Data.count < bestData.count {
                    currentProbe.schemaVersion = 2
                    snap = v3Snap
                    bestData = v3Data
                    fits = commitFitsDisk(persisted: snap, manifestRaw: bestData.count, addedPayloadDiskBytesByID: addedPayloadDiskBytesByID, diskAccounting: diskAccounting)
                }
            }
            return (snap, bestData, fits)
        }

        var attempt = try encodeBestEligible(for: &probe)
        persisted = attempt.persisted
        data = attempt.data
        var fits = attempt.fits

        while !fits {
            guard persisted.ocrMetadataBytes > 0 else { break }
            let manifestSealed = data.count + overhead
            let manifestDeficit = max(0, data.count - vaultLimits.manifestBytes)
            let stagingDeficit = max(0, diskAccounting.totalBytes + manifestSealed + totalAdded - vaultLimits.totalBytes)
            let retainedBytes = persisted.items.reduce(0) { total, item in
                total + (addedPayloadDiskBytesByID[item.id] ?? diskAccounting.payloadSizes[item.id] ?? 0)
            }
            let retainedExcess = max(0, retainedBytes + (2 * manifestSealed) - vaultLimits.totalBytes)
            let retainedDeficit = (retainedExcess + 1) / 2
            let needed = max(1, max(manifestDeficit, max(stagingDeficit, retainedDeficit)))
            let freed = probe.shedDisposableOCR(targetBytesToFree: needed)
            guard freed > 0 else { break }
            attempt = try encodeBestEligible(for: &probe)
            persisted = attempt.persisted
            data = attempt.data
            fits = attempt.fits
        }

        candidate = probe
        return (fits, data)
    }

    /// Plans a minimal two-stage commit (Stage 1: intermediate state `step1Base` with zero new
    /// payloads; Stage 2: final state `step2Base` with `addedPayloadDiskBytesByID` and `freedVictimBytes`
    /// reclaimed after Stage 1). Sheds ONLY the exact shortfall of disposable persisted OCR required
    /// for each stage to fit and evaluates `WNLM\x05` first with eligible `WNLM\x04`/`WNLM\x03` fallbacks per stage.
    private func planTwoStageCommit(
        step1Base: LibraryState,
        step2Base: LibraryState,
        freedVictimBytes: Int,
        addedPayloadDiskBytesByID: [UUID: Int],
        diskAccounting: (totalBytes: Int, manifestBytes: Int, payloadSizes: [UUID: Int])
    ) throws -> (fits: Bool, step1State: LibraryState, step1Manifest: Data, step2State: LibraryState, step2Manifest: Data) {
        let overhead = EncryptedVault.sealOverhead
        let totalAdded = addedPayloadDiskBytesByID.values.reduce(0, +)

        var step1 = step1Base
        var step1Fit = try fitManifestForPhysicalCapacity(
            &step1,
            addedPayloadDiskBytesByID: [:],
            diskAccounting: diskAccounting
        )
        guard step1Fit.fits else {
            var s2 = step2Base
            s2.prepareForV2Persistence()
            return (false, step1, step1Fit.manifest, s2, Data())
        }

        // Compute post-Stage-1 disk usage and test Stage 2 with minimal OCR shedding first.
        func evaluateStage2(withStep1Manifest s1Manifest: Data) throws -> (fits: Bool, step2: LibraryState, manifest: Data, postStep1Disk: Int) {
            let s1Sealed = s1Manifest.count + overhead
            let postDisk = max(0, diskAccounting.totalBytes - diskAccounting.manifestBytes - freedVictimBytes) + s1Sealed
            let postAccounting = (totalBytes: postDisk, manifestBytes: s1Sealed, payloadSizes: diskAccounting.payloadSizes)
            var s2 = step2Base
            let s2Fit = try fitManifestForPhysicalCapacity(
                &s2,
                addedPayloadDiskBytesByID: addedPayloadDiskBytesByID,
                diskAccounting: postAccounting
            )
            return (s2Fit.fits, s2, s2Fit.manifest, postDisk)
        }

        var stage2 = try evaluateStage2(withStep1Manifest: step1Fit.manifest)
        if stage2.fits {
            return (true, step1, step1Fit.manifest, stage2.step2, stage2.manifest)
        }

        // Stage 2 still overflowed staging even after shedding its own OCR; incrementally shed
        // additional disposable OCR from Stage 1's manifest ONLY by the remaining staging deficit
        // (and try eligible v3 on Stage 1 if needed) so newer OCR is preserved whenever possible.
        while !stage2.fits {
            let s2Sealed = stage2.manifest.count + overhead
            let stagingDeficit = stage2.postStep1Disk + s2Sealed + totalAdded - vaultLimits.totalBytes
            guard stagingDeficit > 0 else { break }
            if step1.persistentSnapshot().ocrMetadataBytes > 0 {
                let freed = step1.shedDisposableOCR(targetBytesToFree: max(1, stagingDeficit))
                guard freed > 0 else { break }
                step1Fit = try fitManifestForPhysicalCapacity(
                    &step1,
                    addedPayloadDiskBytesByID: [:],
                    diskAccounting: diskAccounting
                )
                guard step1Fit.fits else { break }
                stage2 = try evaluateStage2(withStep1Manifest: step1Fit.manifest)
            } else {
                break
            }
        }

        // Last resort for Stage 1 when Stage 2 still misses by a few framing bytes: try eligible v4/v3 on Stage 1.
        let persistedStep1 = step1.persistentSnapshot()
        if !stage2.fits && step1.schemaVersion > 3 && !persistedStep1.hasWave3PersistentFields {
            var v4Step1 = step1
            var v4Snap = persistedStep1
            v4Snap.schemaVersion = 3
            let v4Data = try ManifestCodec.encode(v4Snap, formatVersion: ManifestCodec.binaryFormatVersionV4)
            if v4Data.count < step1Fit.manifest.count,
               commitFitsDisk(persisted: v4Snap, manifestRaw: v4Data.count, addedPayloadDiskBytesByID: [:], diskAccounting: diskAccounting) {
                v4Step1.schemaVersion = 3
                let retryStage2 = try evaluateStage2(withStep1Manifest: v4Data)
                if retryStage2.fits {
                    return (true, v4Step1, v4Data, retryStage2.step2, retryStage2.manifest)
                }
            }
        }
        if !stage2.fits && step1.schemaVersion > 2 && !persistedStep1.hasWave2PersistentFields && !persistedStep1.hasWave3PersistentFields {
            var v3Step1 = step1
            var v3Snap = persistedStep1
            v3Snap.schemaVersion = 2
            let v3Data = try ManifestCodec.encode(v3Snap, formatVersion: ManifestCodec.binaryFormatVersionV3)
            if v3Data.count < step1Fit.manifest.count,
               commitFitsDisk(persisted: v3Snap, manifestRaw: v3Data.count, addedPayloadDiskBytesByID: [:], diskAccounting: diskAccounting) {
                v3Step1.schemaVersion = 2
                let retryStage2 = try evaluateStage2(withStep1Manifest: v3Data)
                if retryStage2.fits {
                    return (true, v3Step1, v3Data, retryStage2.step2, retryStage2.manifest)
                }
            }
        }

        return (stage2.fits, step1, step1Fit.manifest, stage2.step2, stage2.manifest)
    }

    private func save(
        _ candidate: LibraryState,
        additions: [UUID: ClipPayload],
        preencodedPayloads: [UUID: Data] = [:],
        preencodedManifest: Data? = nil,
        allowInteractiveKey: Bool = false,
        allowStorageLimitFallback: Bool = true,
        isStillAuthorized: @Sendable () async -> Bool = { true }
    ) async throws -> RepositorySnapshot {
        var candidate = candidate
        if candidate.settings.retention == .ramOnly {
            candidate.trimUnsavedRAM(budget: Self.ramBudget)
            // Enforce RAM-only OCR isolation: unsaved items in RAM-only mode never carry durable OCR.
            let savedNow = candidate.savedIDs
            for idx in candidate.items.indices where !savedNow.contains(candidate.items[idx].id) {
                candidate.items[idx].ocrText = nil
                candidate.items[idx].ocrStatus = nil
            }
        }
        // Single irreversible schema upgrade rule: ordinary persistent commits write schemaVersion 4
        // (`WNLM\x05`), while callers that already selected a shrinking `WNLM\x04` / `WNLM\x03` fallback
        // preserve their matching `schemaVersion` (3 or 2).
        if preencodedManifest == nil {
            candidate.prepareForV2Persistence()
        }
        let priorPersisted = state.persistentSnapshot()
        let persisted = candidate.persistentSnapshot()
        // Check aggregate metadata ceiling BEFORE structural validation so an oversized user edit
        // returns `LibraryError.manifestTooLarge` locally instead of misclassifying as `.corruptData`.
        if persisted.wave1MetadataBytes > priorPersisted.wave1MetadataBytes,
           persisted.wave1MetadataBytes > ClipboardAnnotationPolicy.maxAggregateMetadataUTF8Bytes {
            throw LibraryError.manifestTooLarge
        }
        guard persisted.isStructurallyValid(maxPayloadBytes: max(vaultLimits.payloadBytes, CapturePolicy.maxByteLimit)) else {
            throw VaultError.corruptData
        }
        let priorIDs = Set(priorPersisted.items.map(\.id))
        var newPayloads: [UUID: Data] = [:]
        for item in persisted.items where !priorIDs.contains(item.id) {
            if let preencoded = preencodedPayloads[item.id] {
                newPayloads[item.id] = preencoded
            } else {
                let payload: ClipPayload
                if let incoming = additions[item.id] { payload = incoming }
                else { payload = try await payloadUnlocked(item.id) }
                newPayloads[item.id] = try JSONEncoder().encode(payload)
            }
        }
        var nextMemory = memoryPayloads
        let persistentIDs = Set(persisted.items.map(\.id))
        // Release of a final saved reference must move bytes into RAM before GC can unlink them.
        for item in candidate.items where priorIDs.contains(item.id) && !persistentIDs.contains(item.id) {
            nextMemory[item.id] = try await payloadUnlocked(item.id)
        }
        var manifestData: Data
        if let preencodedManifest {
            #if DEBUG
            let format: UInt8
            switch persisted.schemaVersion {
            case 2: format = ManifestCodec.binaryFormatVersionV3
            case 3: format = ManifestCodec.binaryFormatVersionV4
            default: format = ManifestCodec.binaryFormatVersion
            }
            let expected = try ManifestCodec.encode(persisted, formatVersion: format)
            assert(preencodedManifest == expected, "Pre-encoded manifest diverged from persisted snapshot")
            #endif
            manifestData = preencodedManifest
        } else {
            manifestData = try encodeManifestFitting(&candidate, maxBytes: vaultLimits.manifestBytes)
        }
        let finalPersisted = candidate.persistentSnapshot()
        if finalPersisted.wave1MetadataBytes > priorPersisted.wave1MetadataBytes,
           finalPersisted.wave1MetadataBytes > ClipboardAnnotationPolicy.maxAggregateMetadataUTF8Bytes {
            throw LibraryError.manifestTooLarge
        }
        guard manifestData.count <= vaultLimits.manifestBytes else {
            throw LibraryError.manifestTooLarge
        }
        var warning = false
        var manifestDurabilityUnconfirmed = false
        var committedUsage: Int?
        do {
            committedUsage = try await vault.commit(
                manifest: manifestData,
                newPayloads: newPayloads,
                retaining: Set(finalPersisted.items.map(\.id)),
                allowInteractiveKey: allowInteractiveKey,
                isStillAuthorized: isStillAuthorized
            )
        } catch VaultError.storageLimit where allowStorageLimitFallback {
            // Near-full physical vault rescue: shed minimal disposable persisted OCR oldest-first
            // (and eligible `WNLM\x03` framing) BEFORE failing user edits, promotions, or explicit
            // inserts. When existing on-disk OCR bloats staging, preflight a minimal zero-victim
            // two-step OCR-shed commit before touching disk.
            let diskAccounting: (totalBytes: Int, manifestBytes: Int, payloadSizes: [UUID: Int])
            do {
                diskAccounting = try await vault.payloadFileSizes()
            } catch {
                noteFailure(error)
                throw error
            }
            let overhead = EncryptedVault.sealOverhead
            var addedDiskBytesByID: [UUID: Int] = [:]
            for (id, data) in newPayloads where diskAccounting.payloadSizes[id] == nil {
                addedDiskBytesByID[id] = data.count + overhead
            }

            func runTwoStageOCRShed() async throws {
                let persistedCur = state.persistentSnapshot()
                guard !newPayloads.isEmpty && (persistedCur.ocrMetadataBytes > 0 || !persistedCur.hasWave3PersistentFields) else {
                    noteFailure(VaultError.storageLimit)
                    throw VaultError.storageLimit
                }
                let plan = try planTwoStageCommit(
                    step1Base: state,
                    step2Base: candidate,
                    freedVictimBytes: 0,
                    addedPayloadDiskBytesByID: addedDiskBytesByID,
                    diskAccounting: diskAccounting
                )
                guard plan.fits else {
                    noteFailure(VaultError.storageLimit)
                    throw VaultError.storageLimit
                }
                var step1Warning = false
                var step1DurabilityUnconfirmed = false
                var step1Usage: Int?
                do {
                    step1Usage = try await vault.commit(
                        manifest: plan.step1Manifest,
                        newPayloads: [:],
                        retaining: Set(plan.step1State.persistentSnapshot().items.map(\.id)),
                        allowInteractiveKey: allowInteractiveKey,
                        isStillAuthorized: isStillAuthorized
                    )
                } catch VaultError.manifestDirectorySyncFailed {
                    step1Warning = true
                    step1DurabilityUnconfirmed = true
                } catch VaultError.garbageCollectionFailed {
                    step1Warning = true
                } catch {
                    noteFailure(error)
                    throw error
                }
                state = plan.step1State
                cleanupPending = step1Warning
                manifestDirSyncPending = step1DurabilityUnconfirmed
                hasLoaded = true
                advanceRevision()
                let resolvedStep1Usage: Int
                if let step1Usage { resolvedStep1Usage = step1Usage } else { resolvedStep1Usage = (try? await vault.usageBytes()) ?? 0 }
                let step1Snap = makeSnapshot(
                    usage: resolvedStep1Usage,
                    warning: step1Warning,
                    manifestDurabilityUnconfirmed: step1DurabilityUnconfirmed,
                    manifestDirSyncedOnCommit: !step1DurabilityUnconfirmed
                )
                // Never claim the intended Step 2 edit/insertion succeeded when Step 1 GC/sync failed!
                if step1Warning {
                    throw RepositoryTransitionError(
                        snapshot: step1Snap,
                        cause: step1DurabilityUnconfirmed ? VaultError.manifestDirectorySyncFailed : VaultError.garbageCollectionFailed,
                        incompleteOperation: true
                    )
                }
                do {
                    committedUsage = try await vault.commit(
                        manifest: plan.step2Manifest,
                        newPayloads: newPayloads,
                        retaining: Set(plan.step2State.persistentSnapshot().items.map(\.id)),
                        allowInteractiveKey: allowInteractiveKey,
                        isStillAuthorized: isStillAuthorized
                    )
                    candidate = plan.step2State
                } catch VaultError.manifestDirectorySyncFailed {
                    candidate = plan.step2State
                    warning = true
                    manifestDurabilityUnconfirmed = true
                } catch VaultError.garbageCollectionFailed {
                    candidate = plan.step2State
                    warning = true
                } catch {
                    noteFailure(error)
                    throw RepositoryTransitionError(snapshot: step1Snap, cause: error, incompleteOperation: true)
                }
            }

            var oneStepCandidate = candidate
            let oneStep = try fitManifestForPhysicalCapacity(
                &oneStepCandidate,
                addedPayloadDiskBytesByID: addedDiskBytesByID,
                diskAccounting: diskAccounting
            )
            if oneStep.fits {
                do {
                    committedUsage = try await vault.commit(
                        manifest: oneStep.manifest,
                        newPayloads: newPayloads,
                        retaining: Set(oneStepCandidate.persistentSnapshot().items.map(\.id)),
                        allowInteractiveKey: allowInteractiveKey,
                        isStillAuthorized: isStillAuthorized
                    )
                    candidate = oneStepCandidate
                } catch VaultError.manifestDirectorySyncFailed {
                    candidate = oneStepCandidate
                    warning = true
                    manifestDurabilityUnconfirmed = true
                } catch VaultError.garbageCollectionFailed {
                    candidate = oneStepCandidate
                    warning = true
                } catch VaultError.storageLimit {
                    try await runTwoStageOCRShed()
                } catch {
                    noteFailure(error)
                    throw error
                }
            } else {
                try await runTwoStageOCRShed()
            }
        } catch let transition as RepositoryTransitionError {
            throw transition
        } catch VaultError.manifestDirectorySyncFailed {
            warning = true
            manifestDurabilityUnconfirmed = true
        } catch VaultError.garbageCollectionFailed { warning = true }
        catch {
            noteFailure(error)
            throw error
        }
        cleanupPending = warning
        manifestDirSyncPending = manifestDurabilityUnconfirmed
        let committedPersisted = candidate.persistentSnapshot()
        let committedPersistentIDs = Set(committedPersisted.items.map(\.id))
        // Publish only once the manifest commit succeeded (including an explicit GC/sync warning).
        for (id, payload) in additions where !committedPersistentIDs.contains(id) { nextMemory[id] = payload }
        let memoryIDs = Set(candidate.items.filter { !committedPersistentIDs.contains($0.id) }.map(\.id))
        nextMemory = nextMemory.filter { memoryIDs.contains($0.key) }
        state = candidate; memoryPayloads = nextMemory; hasLoaded = true; advanceRevision()
        let usage: Int
        if let committedUsage { usage = committedUsage }
        else { usage = (try? await vault.usageBytes()) ?? 0 }
        return makeSnapshot(
            usage: usage,
            warning: warning,
            manifestDurabilityUnconfirmed: manifestDurabilityUnconfirmed,
            manifestDirSyncedOnCommit: !manifestDurabilityUnconfirmed
        )
    }
    func mutate(
        isStillAuthorized: @Sendable () async -> Bool = { true },
        isCommitAuthorized: (@Sendable (_ previous: LibraryState, _ candidate: LibraryState) async -> Bool)? = nil,
        _ change: @Sendable (inout LibraryState) throws -> Void
    ) async throws -> RepositorySnapshot {
        await acquire(); defer { release() }
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        await beforeMutation?()
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        let prior = state
        var candidate = state; try change(&candidate)
        if candidate == state { return makeSnapshot(usage: try await vault.usageBytes()) }
        let proposed = candidate
        // If this mutation promotes any previously-unsaved item into saved storage (pin or stack),
        // enforce its original unsaved retention deadline synchronously right before atomic manifest
        // rename so an item that expires during save can never be promoted permanently.
        let priorSaved = prior.savedIDs
        let proposedSaved = proposed.savedIDs
        let newlyPromotedIDs = proposedSaved.subtracting(priorSaved)
        let clockFn = self.clock
        if !newlyPromotedIDs.isEmpty {
            let preSaveNow = clockFn()
            for promotedID in newlyPromotedIDs {
                if let priorItem = prior.items.first(where: { $0.id == promotedID }),
                   !prior.isOrdinarilyEligible(priorItem, at: preSaveNow, savedIDs: priorSaved) {
                    throw LibraryError.missingItem
                }
            }
        }
        let earliestPromotedDeadline: Date? = {
            guard !newlyPromotedIDs.isEmpty else { return nil }
            let duration: TimeInterval? = {
                switch (prior.settings.retention.duration, proposed.settings.retention.duration) {
                case let (a?, b?): return min(a, b)
                case let (a?, nil): return a
                case (nil, let b?): return b
                case (nil, nil): return nil
                }
            }()
            guard let duration else { return nil }
            return prior.items
                .filter { newlyPromotedIDs.contains($0.id) }
                .map { $0.copiedAt.addingTimeInterval(duration) }
                .min()
        }()
        final class PromotionExpiryFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var expired = false
            func mark() { lock.withLock { expired = true } }
            var didExpire: Bool { lock.withLock { expired } }
        }
        let promotionExpiry = PromotionExpiryFlag()
        func checkCommitAuthorized() async -> Bool {
            guard await isStillAuthorized() else { return false }
            if let isCommitAuthorized {
                guard await isCommitAuthorized(prior, proposed) else { return false }
            }
            if let deadline = earliestPromotedDeadline, clockFn() >= deadline {
                promotionExpiry.mark()
                return false
            }
            return true
        }
        guard await checkCommitAuthorized(), !Task.isCancelled else {
            if promotionExpiry.didExpire { throw LibraryError.missingItem }
            throw CancellationError()
        }
        try await authorizeWrite()
        if candidate.settings.retention == .ramOnly {
            candidate.trimUnsavedRAM(budget: Self.ramBudget)
            if candidate.persistentSnapshot() == state.persistentSnapshot(), !cleanupPending {
                guard await checkCommitAuthorized(), !Task.isCancelled else {
                    if promotionExpiry.didExpire { throw LibraryError.missingItem }
                    throw CancellationError()
                }
                let liveIDs = Set(candidate.items.map(\.id))
                memoryPayloads = memoryPayloads.filter { liveIDs.contains($0.key) }
                state = candidate; hasLoaded = true; advanceRevision()
                return makeSnapshot(usage: (try? await vault.usageBytes()) ?? 0)
            }
        }
        // Promote RAM entries before dropping their memory payloads; switching to RAM removes disk recent immediately.
        do {
            return try await save(candidate, additions: [:], isStillAuthorized: {
                guard await isStillAuthorized() else { return false }
                if let isCommitAuthorized {
                    guard await isCommitAuthorized(prior, proposed) else { return false }
                }
                if let deadline = earliestPromotedDeadline, clockFn() >= deadline {
                    promotionExpiry.mark()
                    return false
                }
                return true
            })
        } catch is CancellationError where promotionExpiry.didExpire {
            throw LibraryError.missingItem
        } catch { noteFailure(error); throw error }
    }
    /// Atomically verifies the item is live, matches `expectedOccurrence` (when supplied), and is
    /// ordinarily eligible against a fresh clock, loads its payload, sets `isPinned = true`
    /// idempotently (promoting RAM-only items to encrypted storage if needed), and commits in one FIFO transaction.
    func pinAndLoadPayload(
        _ id: UUID,
        expectedOccurrence: ItemOccurrence? = nil,
        now: Date? = nil,
        sessionRetainedIDs: Set<UUID> = [],
        isStillAuthorized: @Sendable () async -> Bool = { true }
    ) async throws -> PinAndLoadResult {
        await acquire(); defer { release() }
        func validateEligibleTarget(at checkNow: Date) throws -> ClipboardItem {
            guard let target = state.items.first(where: { $0.id == id }) else { throw LibraryError.missingItem }
            if let expectedOccurrence, target.occurrenceToken != expectedOccurrence { throw LibraryError.missingItem }
            guard state.isOrdinarilyEligible(target, at: checkNow) else { throw LibraryError.missingItem }
            return target
        }
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        await beforeMutation?()
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        _ = try validateEligibleTarget(at: now ?? clock())
        let payload: ClipPayload
        do {
            await beforePayloadRead?(id)
            guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
            _ = try validateEligibleTarget(at: now ?? clock())
            payload = try await payloadUnlocked(id)
        } catch let err as LibraryError {
            throw err
        } catch { noteFailure(error); throw error }
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        let commitNow = now ?? clock()
        let liveTarget = try validateEligibleTarget(at: commitNow)
        let promotedDeadline: Date? = state.isSaved(id)
            ? nil
            : state.settings.retention.duration.map { liveTarget.copiedAt.addingTimeInterval($0) }
        var candidate = state
        try candidate.setPinned(id, true, now: commitNow, sessionRetainedIDs: sessionRetainedIDs)
        if candidate == state {
            return .init(snapshot: makeSnapshot(usage: try await vault.usageBytes()), payload: payload)
        }
        try await authorizeWrite()
        final class PinExpiryFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var expired = false
            func mark() { lock.withLock { expired = true } }
            var didExpire: Bool { lock.withLock { expired } }
        }
        let pinExpiry = PinExpiryFlag()
        let clockFn = self.clock
        let commitAuth: @Sendable () async -> Bool = {
            guard await isStillAuthorized() else { return false }
            if let deadline = promotedDeadline, (now ?? clockFn()) >= deadline {
                pinExpiry.mark()
                return false
            }
            return true
        }
        let snapshot: RepositorySnapshot
        do {
            snapshot = try await save(candidate, additions: [:], isStillAuthorized: commitAuth)
        } catch is CancellationError where pinExpiry.didExpire {
            throw LibraryError.missingItem
        } catch { noteFailure(error); throw error }
        return .init(snapshot: snapshot, payload: payload)
    }
    func ingest(_ payload: ClipPayload, source: SourceApplication, now: Date, sessionIDs: Set<UUID>, isStillAuthorized: @Sendable () async -> Bool = { true }) async throws -> RepositorySnapshot {
        await acquire(); defer { release() }
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        try await authorizeWrite()
        let encoded = try JSONEncoder().encode(payload)
        let effectiveLimit = min(max(1, state.settings.captureByteLimit), CapturePolicy.maxByteLimit)
        guard encoded.count <= effectiveLimit else { throw LibraryError.captureTooLarge }
        guard !payload.containsAnyKind(state.settings.effectiveSkippedCaptureKinds) else { throw LibraryError.captureKindFiltered }
        let kind = ClipKind.classify(representationTypes: payload.representations.map(\.type), hasFileReferences: !payload.fileReferences.isEmpty)
        let text = payload.searchableText ?? ""
        let image = kind == .image ? payload.representations.first { ["public.png", "public.tiff", "public.jpeg"].contains($0.type) } : nil
        let preview = image.map { CapturePolicy().imageDescriptor($0.data, type: $0.type) ?? "Image" } ?? text
        let item = ClipboardItem(
            copiedAt: now,
            source: source,
            kind: kind,
            textPreview: preview,
            searchText: text,
            payloadByteCount: encoded.count,
            fingerprint: payload.fingerprint,
            explicitURL: payload.explicitURLString,
            singleLineDirectPasteEligible: PastePolicy.isSingleLineTextPayload(payload),
            plainTextSingleLineDirectPasteEligible: payload.isPlainTextByDefaultSingleLineEligible(kind: kind),
            hasEmbeddedImage: payload.hasEmbeddedImage,
            searchTextSynthesized: payload.hasSynthesizedSearchText
        )
        var candidate = state
        // Wave 3 Smart Auto-Stack Rules: capture-only, deterministic user-ordered evaluation inside
        // the repository FIFO against authoritative full searchable text and explicit `public.url`.
        // Disabled in RAM-only mode unless `allowAutoStackInRAMOnly == true`.
        let autoStackMatch: AutoStackMatch?
        if candidate.settings.retention != .ramOnly || candidate.settings.effectiveAllowAutoStackInRAMOnly {
            autoStackMatch = AutoStackPolicy.evaluate(
                item: item,
                rules: candidate.settings.effectiveAutoStackRules,
                liveStackIDs: Set(candidate.stacks.map(\.id)),
                fullSearchableText: text,
                authoritativeExplicitURL: payload.explicitURLString
            )
        } else {
            autoStackMatch = nil
        }
        let ingestion = try candidate.ingest(item, now: now, sessionRetainedIDs: sessionIDs, autoStackMatch: autoStackMatch)
        if candidate.settings.retention == .ramOnly {
            let saved = candidate.savedIDs
            let unsaved = candidate.items.enumerated().filter { !saved.contains($0.element.id) }
            var bytes = unsaved.reduce(0) { $0 + $1.element.payloadByteCount }
            var evictedRAM = Set<UUID>()
            for old in unsaved.sorted(by: { LibraryState.isOlder($0, than: $1, lastUserCopyID: candidate.lastUserCopyID) }) where bytes > Self.ramBudget {
                guard !sessionIDs.contains(old.element.id), old.element.id != ingestion.itemID else { continue }
                evictedRAM.insert(old.element.id); bytes -= old.element.payloadByteCount
            }
            candidate.deleteItems(evictedRAM)
            guard bytes <= Self.ramBudget,
                  candidate.items.contains(where: { $0.id == ingestion.itemID }) else {
                throw LibraryError.savedStorageFull
            }
            // No persistence operation is needed for RAM-only ingestion when saved metadata is unchanged.
            if candidate.persistentSnapshot() == state.persistentSnapshot() {
                guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
                if ingestion.inserted { memoryPayloads[ingestion.itemID] = payload }
                let keep = Set(candidate.items.map(\.id)); memoryPayloads = memoryPayloads.filter { keep.contains($0.key) }
                state = candidate; hasLoaded = true; advanceRevision(); return makeSnapshot(usage: try await vault.usageBytes())
            }
        }
        // Encode the binary manifest ONCE (shedding disposable persisted OCR oldest-first and
        // falling back to `WNLM\x03` if eligible before evicting ANY user history).
        var candidateManifestData = try encodeManifestFitting(&candidate, maxBytes: vaultLimits.manifestBytes)
        // Fit the encoded manifest within `vaultLimits.manifestBytes` purely in memory before
        // committing anything to disk, so an unaccommodatable capture never erases recent history.
        // Order eligible victims once, fast-fail if evicting all still exceeds the budget, and
        // binary-search the minimal fitting prefix in O(log k) encodes instead of O(k).
        if candidateManifestData.count > vaultLimits.manifestBytes {
            let savedIDs = candidate.savedIDs
            let eligibleVictims = candidate.items.enumerated()
                .filter { !savedIDs.contains($0.element.id) && !sessionIDs.contains($0.element.id) && $0.element.id != ingestion.itemID }
                .sorted { LibraryState.isOlder($0, than: $1, lastUserCopyID: candidate.lastUserCopyID) }
                .map(\.element.id)
            guard !eligibleVictims.isEmpty else { throw LibraryError.manifestTooLarge }

            func fitStateWithoutPrefix(_ count: Int) throws -> (state: LibraryState, manifest: Data) {
                let evicted = Set(eligibleVictims.prefix(count))
                var probe = candidate
                probe.items.removeAll { evicted.contains($0.id) }
                if let last = probe.lastUserCopyID, evicted.contains(last) {
                    probe.lastUserCopyID = nil
                }
                let encoded = try encodeManifestFitting(&probe, maxBytes: vaultLimits.manifestBytes)
                return (probe, encoded)
            }

            guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
            let allEvicted = try fitStateWithoutPrefix(eligibleVictims.count)
            guard allEvicted.manifest.count <= vaultLimits.manifestBytes else {
                throw LibraryError.manifestTooLarge
            }

            var low = 1
            var high = eligibleVictims.count
            while low < high {
                guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
                let mid = low + (high - low) / 2
                let probe = try fitStateWithoutPrefix(mid)
                if probe.manifest.count <= vaultLimits.manifestBytes {
                    high = mid
                } else {
                    low = mid + 1
                }
            }
            var fitted = try fitStateWithoutPrefix(low)
            while fitted.manifest.count > vaultLimits.manifestBytes && low < eligibleVictims.count {
                low += 1
                fitted = try fitStateWithoutPrefix(low)
            }
            guard fitted.manifest.count <= vaultLimits.manifestBytes else {
                throw LibraryError.manifestTooLarge
            }
            candidate = fitted.state
            candidateManifestData = fitted.manifest
        }
        let preencodedAdditions: [UUID: Data] = ingestion.inserted ? [ingestion.itemID: encoded] : [:]
        let payloadAdditions: [UUID: ClipPayload] = ingestion.inserted ? [ingestion.itemID: payload] : [:]
        var committedEviction: RepositorySnapshot?
        var didAttemptOneStepOCRShed = false
        var didAttemptZeroVictimCompaction = false
        do {
            while true {
                guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
                do {
                    return try await save(
                        candidate,
                        additions: payloadAdditions,
                        preencodedPayloads: preencodedAdditions,
                        preencodedManifest: candidateManifestData,
                        allowStorageLimitFallback: false,
                        isStillAuthorized: isStillAuthorized
                    )
                }
                catch VaultError.storageLimit {
                    let diskAccounting = try await vault.payloadFileSizes()
                    let overhead = EncryptedVault.sealOverhead
                    // Account for EVERY payload newly entering the persistent set (including deduplicated
                    // RAM-only occurrences promoted to disk via a Smart Auto-Stack rule).
                    let priorPersistedIDs = Set(state.persistentSnapshot().items.map(\.id))
                    let candidatePersisted = candidate.persistentSnapshot()
                    var addedDiskMap: [UUID: Int] = [:]
                    for persistedItem in candidatePersisted.items where !priorPersistedIDs.contains(persistedItem.id) && diskAccounting.payloadSizes[persistedItem.id] == nil {
                        if persistedItem.id == ingestion.itemID {
                            addedDiskMap[persistedItem.id] = encoded.count + overhead
                        } else if let ramPayload = try? await payloadUnlocked(persistedItem.id),
                                  let ramEncoded = try? JSONEncoder().encode(ramPayload) {
                            addedDiskMap[persistedItem.id] = ramEncoded.count + overhead
                        } else {
                            addedDiskMap[persistedItem.id] = persistedItem.payloadByteCount + overhead
                        }
                    }

                    // Step 1 (0 victims, 1 commit): try eligible smaller framing and shed minimal disposable
                    // persisted OCR from `candidate` BEFORE considering any history eviction.
                    if !didAttemptOneStepOCRShed && (candidatePersisted.ocrMetadataBytes > 0 || !candidatePersisted.hasWave3PersistentFields) {
                        didAttemptOneStepOCRShed = true
                        var oneStepCandidate = candidate
                        let oneStep = try fitManifestForPhysicalCapacity(
                            &oneStepCandidate,
                            addedPayloadDiskBytesByID: addedDiskMap,
                            diskAccounting: diskAccounting
                        )
                        if oneStep.fits {
                            candidate = oneStepCandidate
                            candidateManifestData = oneStep.manifest
                            continue
                        }
                    }

                    // Preflight whether compacting an untouched v1 manifest to binary or shedding
                    // on-disk disposable OCR alone (0 victims, 2 commits) or reclaiming minimal
                    // eligible persisted recent items (always with disposable OCR shed first) fits.
                    let savedInState = state.savedIDs
                    let persistentIDs = Set(state.persistentSnapshot().items.map(\.id))
                    let candidateIDs = Set(candidate.items.map(\.id))
                    let eligibleVictims = state.items.enumerated().filter {
                        ($0.element.isRecent || !candidateIDs.contains($0.element.id)) && persistentIDs.contains($0.element.id) && !savedInState.contains($0.element.id)
                        && !sessionIDs.contains($0.element.id) && $0.element.id != ingestion.itemID
                    }.sorted { LibraryState.isOlder($0, than: $1, lastUserCopyID: state.lastUserCopyID) }
                    .map(\.element)
                    let canTryZeroVictimCompaction = !didAttemptZeroVictimCompaction
                        && (state.schemaVersion < LibraryState.currentSchemaVersion || state.persistentSnapshot().ocrMetadataBytes > 0)
                    guard canTryZeroVictimCompaction || !eligibleVictims.isEmpty else { throw VaultError.storageLimit }

                    var prefixFreedBytes = [Int](repeating: 0, count: eligibleVictims.count + 1)
                    for i in 0..<eligibleVictims.count {
                        prefixFreedBytes[i + 1] = prefixFreedBytes[i] + (diskAccounting.payloadSizes[eligibleVictims[i].id] ?? 0)
                    }

                    // Exact two-step commit preflight matching `EncryptedVault.commit` and `ManifestCodec.encode`:
                    // prefers `WNLM\x05` with eligible `WNLM\x04`/`WNLM\x03` fallbacks and sheds only the
                    // minimal disposable OCR shortfall required per stage.
                    func evaluateEvictionPlan(removingCount count: Int) throws -> (fits: Bool, evictionState: LibraryState, evictionManifest: Data, captureState: LibraryState, captureManifest: Data) {
                        let victimIDs = Set(eligibleVictims.prefix(count).map(\.id))
                        var evictedCurrent = state
                        var evictedCandidate = candidate
                        evictedCurrent.deleteItems(victimIDs)
                        evictedCandidate.deleteItems(victimIDs)
                        let plan = try planTwoStageCommit(
                            step1Base: evictedCurrent,
                            step2Base: evictedCandidate,
                            freedVictimBytes: prefixFreedBytes[count],
                            addedPayloadDiskBytesByID: addedDiskMap,
                            diskAccounting: diskAccounting
                        )
                        return (plan.fits, plan.step1State, plan.step1Manifest, plan.step2State, plan.step2Manifest)
                    }

                    // Step 2 (0 victims, 2 commits): check whether shedding minimal on-disk OCR and/or
                    // v1->v2 compaction alone frees enough space without evicting any history.
                    if canTryZeroVictimCompaction {
                        let zeroPlan = try evaluateEvictionPlan(removingCount: 0)
                        if zeroPlan.fits {
                            didAttemptZeroVictimCompaction = true
                            guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
                            let snapshot = try await save(
                                zeroPlan.evictionState,
                                additions: [:],
                                preencodedManifest: zeroPlan.evictionManifest,
                                allowStorageLimitFallback: false,
                                isStillAuthorized: isStillAuthorized
                            )
                            committedEviction = snapshot
                            candidate = zeroPlan.captureState
                            candidateManifestData = zeroPlan.captureManifest
                            if snapshot.warning {
                                throw RepositoryTransitionError(
                                    snapshot: snapshot,
                                    cause: snapshot.manifestDurabilityUnconfirmed ? VaultError.manifestDirectorySyncFailed : VaultError.garbageCollectionFailed,
                                    incompleteOperation: true
                                )
                            }
                            continue
                        }
                    }

                    guard !eligibleVictims.isEmpty else { throw VaultError.storageLimit }

                    // Fast-fail if evicting ALL eligible victims still cannot fit the incoming capture.
                    let allPlan = try evaluateEvictionPlan(removingCount: eligibleVictims.count)
                    guard allPlan.fits else { throw VaultError.storageLimit }

                    // Binary search minimal oldest prefix of eligible victims in O(log N) probes
                    // instead of O(N²) linear scans at 5,000 items.
                    var low = 1
                    var high = eligibleVictims.count
                    while low < high {
                        try Task.checkCancellation()
                        let mid = low + (high - low) / 2
                        if try evaluateEvictionPlan(removingCount: mid).fits {
                            high = mid
                        } else {
                            low = mid + 1
                        }
                    }
                    var chosenPlan = try evaluateEvictionPlan(removingCount: low)
                    while !chosenPlan.fits && low < eligibleVictims.count {
                        low += 1
                        chosenPlan = try evaluateEvictionPlan(removingCount: low)
                    }
                    guard chosenPlan.fits else { throw VaultError.storageLimit }

                    guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
                    let snapshot = try await save(
                        chosenPlan.evictionState,
                        additions: [:],
                        preencodedManifest: chosenPlan.evictionManifest,
                        allowStorageLimitFallback: false,
                        isStillAuthorized: isStillAuthorized
                    )
                    committedEviction = snapshot
                    candidate = chosenPlan.captureState
                    candidateManifestData = chosenPlan.captureManifest
                    // A manifest committed but GC/sync failed: surface as a transition error so the caller
                    // adopts the committed eviction snapshot and NEVER claims the incoming capture saved.
                    if snapshot.warning {
                        throw RepositoryTransitionError(
                            snapshot: snapshot,
                            cause: snapshot.manifestDurabilityUnconfirmed ? VaultError.manifestDirectorySyncFailed : VaultError.garbageCollectionFailed,
                            incompleteOperation: true
                        )
                    }
                }
            }
        } catch let transition as RepositoryTransitionError {
            throw transition
        } catch {
            noteFailure(error)
            if let snapshot = committedEviction { throw RepositoryTransitionError(snapshot: snapshot, cause: error, incompleteOperation: true) }
            throw error
        }
    }
    /// Returns the authoritative snapshot currently held by the repository inside FIFO without mutating.
    func currentSnapshot() async -> RepositorySnapshot {
        await acquire(); defer { release() }
        let usage = (try? await vault.usageBytes()) ?? 0
        return makeSnapshot(usage: usage)
    }

    /// Reads raw image bytes for a single live, ordinarily eligible image item matching
    /// `expectedFingerprint` (and optional `expectedOccurrence`), then immediately releases FIFO
    /// so `VNRecognizeTextRequest` never blocks captures or copies.
    func imageDataForOCR(
        _ id: UUID,
        expectedFingerprint: String,
        expectedOccurrence: ItemOccurrence? = nil,
        requireOrdinarilyEligible: Bool = true
    ) async throws -> Data? {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        func authorizedImage() -> Bool {
            let cache = currentLookupCache()
            guard writeAuthorization == .granted,
                  let item = cache.itemsByID[id],
                  item.fingerprint == expectedFingerprint,
                  expectedOccurrence == nil || item.occurrenceToken == expectedOccurrence,
                  item.canRunOCR else {
                return false
            }
            if requireOrdinarilyEligible && !state.isOrdinarilyEligible(item, at: clock(), savedIDs: cache.savedIDs) {
                return false
            }
            return true
        }
        guard authorizedImage() else { return nil }
        await beforePayloadRead?(id)
        try Task.checkCancellation()
        guard authorizedImage() else { return nil }
        let payload = try await payloadUnlocked(id)
        try Task.checkCancellation()
        guard authorizedImage() else { return nil }
        return payload.primaryImageData
    }

    /// Applies a coalesced batch of on-device OCR results in a single FIFO transaction.
    /// Enforces `(id, fingerprint)` identity, RAM-only no-disk semantics, the independent 4 MiB
    /// OCR cap, 75% manifest headroom, and both 2 GiB physical capacity equations. Items that do
    /// not fit on disk are returned in `sessionOnlyIDs` without falsely marking them durably complete.
    func applyOCRBatch(
        _ updates: [OCRBatchUpdate],
        isStillAuthorized: @Sendable () async -> Bool = { true }
    ) async throws -> OCRBatchResult? {
        guard !updates.isEmpty else { return nil }
        await acquire(); defer { release() }
        guard writeAuthorization == .granted, await isStillAuthorized(), !Task.isCancelled else { return nil }

        let saved = state.savedIDs
        let isRAMOnly = state.settings.retention == .ramOnly
        let candidate = state
        var persistedIDs = Set<UUID>()
        var sessionOnlyIDs = Set<UUID>()

        // Measure current physical + manifest headroom before admitting durable OCR text.
        let diskAccounting: (totalBytes: Int, manifestBytes: Int, payloadSizes: [UUID: Int])
        do {
            diskAccounting = try await vault.payloadFileSizes()
        } catch {
            noteFailure(error)
            throw error
        }
        guard writeAuthorization == .granted, await isStillAuthorized(), !Task.isCancelled else { return nil }
        let overhead = EncryptedVault.sealOverhead
        let manifestTargetBudget = max(0, (vaultLimits.manifestBytes * 3) / 4)

        var alreadyPersistedIDs = Set<UUID>()
        var persistentCandidates: [OCRBatchUpdate] = []
        let ocrCheckNow = clock()
        for update in updates {
            guard let live = candidate.items.first(where: { $0.id == update.itemID }),
                  live.fingerprint == update.fingerprint,
                  (update.occurrence == nil || live.occurrenceToken == update.occurrence),
                  live.canRunOCR,
                  candidate.isOrdinarilyEligible(live, at: ocrCheckNow, savedIDs: saved) else {
                continue
            }
            if isRAMOnly && !saved.contains(live.id) {
                // Keep unsaved RAM-only OCR strictly in `OCRCache` (never in `LibraryState.items`)
                // so LRU eviction reclaims all bytes and subsequent pinning cannot bypass OCR admission.
                sessionOnlyIDs.insert(update.itemID)
            } else if live.ocrText == update.text && live.ocrStatus == update.status {
                // Identical durable OCR already persisted on disk (for example manual re-extraction):
                // mark as persisted without redundant disk rewrite or duplicate session-cache entry.
                alreadyPersistedIDs.insert(update.itemID)
            } else {
                persistentCandidates.append(update)
            }
        }

        func manifestAdmitted(_ persistedSnap: LibraryState, encoded: Data) -> Bool {
            let manifestRaw = encoded.count
            let manifestSealed = manifestRaw + overhead
            let retainedBytes = persistedSnap.items.reduce(0) { $0 + (diskAccounting.payloadSizes[$1.id] ?? 0) }
            let fitsManifest = manifestRaw <= manifestTargetBudget && manifestRaw <= vaultLimits.manifestBytes
            let fitsCurrentDisk = manifestSealed <= vaultLimits.totalBytes && diskAccounting.totalBytes <= vaultLimits.totalBytes - manifestSealed
            let fitsRetained = retainedBytes <= vaultLimits.totalBytes - (2 * manifestSealed)
            return fitsManifest && fitsCurrentDisk && fitsRetained
        }

        var workingPersistent = candidate
        var acceptedManifestData: Data? = nil

        // Fast path: probe the entire batch in ONE manifest encode before falling back to per-item admission.
        if !persistentCandidates.isEmpty {
            var wholeProbe = workingPersistent
            var allApplied = true
            for update in persistentCandidates {
                if !wholeProbe.setOCRResult(for: update.itemID, expectedFingerprint: update.fingerprint, text: update.text, status: update.status) {
                    allApplied = false
                    break
                }
            }
            if allApplied {
                wholeProbe.prepareForV2Persistence()
                let persistedSnap = wholeProbe.persistentSnapshot()
                let encoded = try ManifestCodec.encode(persistedSnap)
                if manifestAdmitted(persistedSnap, encoded: encoded) {
                    workingPersistent = wholeProbe
                    acceptedManifestData = encoded
                    persistedIDs.formUnion(persistentCandidates.map(\.itemID))
                }
            }
            if acceptedManifestData == nil {
                for update in persistentCandidates {
                    var probe = workingPersistent
                    guard probe.setOCRResult(for: update.itemID, expectedFingerprint: update.fingerprint, text: update.text, status: update.status) else {
                        sessionOnlyIDs.insert(update.itemID)
                        continue
                    }
                    probe.prepareForV2Persistence()
                    let persistedSnap = probe.persistentSnapshot()
                    let encoded = try ManifestCodec.encode(persistedSnap)
                    if manifestAdmitted(persistedSnap, encoded: encoded) {
                        workingPersistent = probe
                        acceptedManifestData = encoded
                        persistedIDs.insert(update.itemID)
                    } else {
                        sessionOnlyIDs.insert(update.itemID)
                    }
                }
            }
        }

        let allUpdatesByID = Dictionary(uniqueKeysWithValues: updates.map { ($0.itemID, $0) })
        func filterFreshEligible(_ ids: Set<UUID>) -> Set<UUID> {
            guard !ids.isEmpty else { return [] }
            let freshNow = clock()
            let cache = currentLookupCache()
            return ids.filter { id in
                guard let update = allUpdatesByID[id],
                      let live = cache.itemsByID[id],
                      live.fingerprint == update.fingerprint,
                      (update.occurrence == nil || live.occurrenceToken == update.occurrence),
                      live.canRunOCR,
                      state.isOrdinarilyEligible(live, at: freshNow, savedIDs: cache.savedIDs) else {
                    return false
                }
                return true
            }
        }

        if !persistedIDs.isEmpty {
            try await authorizeWrite()
            let checkedIDs = persistedIDs
            let checkedUpdatesByID = Dictionary(uniqueKeysWithValues: persistentCandidates.map { ($0.itemID, $0) })
            let snapshot = try await save(
                workingPersistent,
                additions: [:],
                preencodedManifest: acceptedManifestData,
                isStillAuthorized: { [self] in
                    guard await isStillAuthorized() else { return false }
                    return await self.ocrUpdatesStillEligible(checkedIDs, updatesByID: checkedUpdatesByID)
                }
            )
            // Revalidate non-persisted entries (already-persisted and session-only images) against
            // a fresh clock AFTER `save(...)` suspension so an expired image in a mixed batch can
            // never enter the session OCR cache.
            let liveAlreadyPersisted = filterFreshEligible(alreadyPersistedIDs)
            let liveSessionOnly = filterFreshEligible(sessionOnlyIDs)
            return OCRBatchResult(
                snapshot: snapshot,
                persistedIDs: persistedIDs.union(liveAlreadyPersisted),
                sessionOnlyIDs: liveSessionOnly
            )
        }
        if !alreadyPersistedIDs.isEmpty || !sessionOnlyIDs.isEmpty {
            let usage = (try? await vault.usageBytes()) ?? 0
            // Revalidate authorization and fresh-clock ordinary eligibility AFTER `vault.usageBytes()`
            // suspension so an expired or deleted image never returns stale session-only OCR.
            guard writeAuthorization == .granted, await isStillAuthorized(), !Task.isCancelled else { return nil }
            let livePersisted = filterFreshEligible(alreadyPersistedIDs)
            let liveSessionOnly = filterFreshEligible(sessionOnlyIDs)
            guard !livePersisted.isEmpty || !liveSessionOnly.isEmpty else { return nil }
            return OCRBatchResult(
                snapshot: makeSnapshot(usage: usage),
                persistedIDs: livePersisted,
                sessionOnlyIDs: liveSessionOnly
            )
        }
        return nil
    }

    private func ocrUpdatesStillEligible(_ checkedIDs: Set<UUID>, updatesByID: [UUID: OCRBatchUpdate]) -> Bool {
        let freshNow = clock()
        let cache = currentLookupCache()
        for id in checkedIDs {
            guard let update = updatesByID[id],
                  let live = cache.itemsByID[id],
                  live.fingerprint == update.fingerprint,
                  (update.occurrence == nil || live.occurrenceToken == update.occurrence),
                  live.canRunOCR,
                  state.isOrdinarilyEligible(live, at: freshNow, savedIDs: cache.savedIDs) else {
                return false
            }
        }
        return true
    }

    private func liveOCRSourceStillEligible(_ requiredSource: (id: UUID, fingerprint: String, occurrence: ItemOccurrence?)?) -> Bool {
        guard let requiredSource else { return true }
        let cache = currentLookupCache()
        guard let live = cache.itemsByID[requiredSource.id],
              live.fingerprint == requiredSource.fingerprint,
              (requiredSource.occurrence == nil || live.occurrenceToken == requiredSource.occurrence),
              live.canRunOCR,
              state.isOrdinarilyEligible(live, at: clock(), savedIDs: cache.savedIDs) else {
            return false
        }
        return true
    }

    /// Dedicated non-capture insert for explicit app-created clips (such as OCR "Save Extracted
    /// Text as Clip"). NEVER updates `lastUserCopyID` and NEVER deduplicates against user copies.
    func insertExplicit(
        _ payload: ClipPayload,
        source: SourceApplication = .init(bundleIdentifier: "org.madeordinary.winnel", name: "Winnel", confidence: .established),
        intoStackID: UUID? = nil,
        requiringLiveSource: (id: UUID, fingerprint: String, occurrence: ItemOccurrence?)? = nil,
        now: Date,
        sessionIDs: Set<UUID> = [],
        isStillAuthorized: @Sendable () async -> Bool = { true }
    ) async throws -> (snapshot: RepositorySnapshot, itemID: UUID) {
        await acquire(); defer { release() }
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        try await authorizeWrite()
        guard liveOCRSourceStillEligible(requiringLiveSource) else { throw LibraryError.missingItem }
        let encoded = try JSONEncoder().encode(payload)
        let effectiveLimit = min(max(1, state.settings.captureByteLimit), CapturePolicy.maxByteLimit)
        guard encoded.count <= effectiveLimit else { throw LibraryError.captureTooLarge }
        let kind = ClipKind.classify(representationTypes: payload.representations.map(\.type), hasFileReferences: !payload.fileReferences.isEmpty)
        let text = payload.searchableText ?? ""
        let image = kind == .image ? payload.representations.first { ["public.png", "public.tiff", "public.jpeg"].contains($0.type) } : nil
        let preview = image.map { CapturePolicy().imageDescriptor($0.data, type: $0.type) ?? "Image" } ?? text
        let item = ClipboardItem(
            copiedAt: now,
            source: source,
            kind: kind,
            textPreview: preview,
            searchText: text,
            payloadByteCount: encoded.count,
            fingerprint: payload.fingerprint,
            explicitURL: payload.explicitURLString,
            singleLineDirectPasteEligible: PastePolicy.isSingleLineTextPayload(payload),
            plainTextSingleLineDirectPasteEligible: payload.isPlainTextByDefaultSingleLineEligible(kind: kind),
            hasEmbeddedImage: payload.hasEmbeddedImage,
            searchTextSynthesized: payload.hasSynthesizedSearchText
        )
        var candidate = state
        let insertion = try candidate.insertExplicit(item, intoStackID: intoStackID, now: now, sessionRetainedIDs: sessionIDs)
        if candidate.settings.retention == .ramOnly && intoStackID == nil {
            let saved = candidate.savedIDs
            let unsaved = candidate.items.enumerated().filter { !saved.contains($0.element.id) }
            var bytes = unsaved.reduce(0) { $0 + $1.element.payloadByteCount }
            var evictedRAM = Set<UUID>()
            for old in unsaved.sorted(by: { LibraryState.isOlder($0, than: $1, lastUserCopyID: candidate.lastUserCopyID) }) where bytes > Self.ramBudget {
                guard !sessionIDs.contains(old.element.id), old.element.id != insertion.itemID else { continue }
                evictedRAM.insert(old.element.id); bytes -= old.element.payloadByteCount
            }
            candidate.deleteItems(evictedRAM)
            guard bytes <= Self.ramBudget,
                  candidate.items.contains(where: { $0.id == insertion.itemID }) else {
                throw LibraryError.savedStorageFull
            }
            if candidate.persistentSnapshot() == state.persistentSnapshot() {
                guard await isStillAuthorized(), liveOCRSourceStillEligible(requiringLiveSource), !Task.isCancelled else { throw CancellationError() }
                memoryPayloads[insertion.itemID] = payload
                let keep = Set(candidate.items.map(\.id))
                memoryPayloads = memoryPayloads.filter { keep.contains($0.key) }
                state = candidate; hasLoaded = true; advanceRevision()
                return (makeSnapshot(usage: try await vault.usageBytes()), insertion.itemID)
            }
        }
        let manifestData = try encodeManifestFitting(&candidate, maxBytes: vaultLimits.manifestBytes)
        guard manifestData.count <= vaultLimits.manifestBytes else { throw LibraryError.manifestTooLarge }
        let snapshot = try await save(
            candidate,
            additions: [insertion.itemID: payload],
            preencodedPayloads: [insertion.itemID: encoded],
            preencodedManifest: manifestData,
            allowStorageLimitFallback: true,
            isStillAuthorized: { [self] in
                guard await isStillAuthorized() else { return false }
                return await self.liveOCRSourceStillEligible(requiringLiveSource)
            }
        )
        return (snapshot, insertion.itemID)
    }

    /// Atomic single-transaction batch insert for Floating Drop Shelf ("Save All to Stack" /
    /// "Save to History") and inbound external drops onto Saved Stacks.
    ///
    /// Guarantees:
    /// - Enforces active Secret Ignore Rules against EVERY external payload inside FIFO before
    ///   admitting any entry.
    /// - Revalidates every library-sourced `(itemID, occurrence)` inside FIFO before committing.
    /// - Preflights both 2 GiB physical capacity equations (shedding disposable OCR oldest-first
    ///   before failing) and rejects cleanly with zero disk mutation on insufficient space so the
    ///   Drop Shelf retains its staged items intact.
    /// - Never updates `lastUserCopyID` and never deduplicates against user copies.
    func insertExplicitBatch(
        _ inputs: [ExplicitBatchInput],
        intoStackID: UUID? = nil,
        newStackName: String? = nil,
        expectedStackExactName: String? = nil,
        now: Date? = nil,
        sessionIDs: Set<UUID> = [],
        additionalSecretIgnore: SecretIgnoreConfiguration? = nil,
        isStillAuthorized: @Sendable () async -> Bool = { true }
    ) async throws -> (snapshot: RepositorySnapshot, result: BatchInsertResult) {
        await acquire(); defer { release() }
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        await beforeMutation?()
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        try await authorizeWrite()
        guard !inputs.isEmpty else {
            return (makeSnapshot(usage: (try? await vault.usageBytes()) ?? 0),
                    BatchInsertResult(insertedItemIDs: [], stackedItemIDs: [], removedIDs: []))
        }
        // Resolve the authoritative retention timestamp INSIDE FIFO after acquiring ownership so a
        // staged recent clip crossing its retention deadline while queued is never accepted stale.
        let effectiveNow = now ?? clock()
        let creatingNewStack = !(newStackName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if !creatingNewStack, let stackID = intoStackID {
            guard let liveStack = state.stacks.first(where: { $0.id == stackID }) else { throw LibraryError.missingStack }
            if let exactName = expectedStackExactName {
                let exactMatches = state.stacks.filter { $0.name == exactName }
                guard exactMatches.count == 1, liveStack.name == exactName else { throw LibraryError.missingStack }
            }
        }

        let committedSecretConfig = state.settings.secretIgnoreConfiguration()
        let effectiveLimit = min(max(1, state.settings.captureByteLimit), CapturePolicy.maxByteLimit)
        let targetIsHistoryOnly = !creatingNewStack && intoStackID == nil
        let needsMemoryPayload = state.settings.retention == .ramOnly && targetIsHistoryOnly
        let batchMaterializationCeiling = needsMemoryPayload
            ? min(DropShelfState.maxTotalSerializedBytes, Self.ramBudget)
            : DropShelfState.maxTotalSerializedBytes
        let capturePolicy = CapturePolicy()
        var orderedMembers = [ExplicitBatchMember?](repeating: nil, count: inputs.count)
        var payloadAdditions: [UUID: ClipPayload] = [:]
        var preencodedAdditions: [UUID: Data] = [:]
        var accumulatedAddedBytes = 0

        // Pass 0 (zero-decryption preflight): validate every library reference and bound total
        // expected restoration AND RAM-to-disk stack promotion payload bytes BEFORE decrypting
        // or encoding any payload.
        let priorPersistedIDs = Set(state.persistentSnapshot().items.map(\.id))
        struct ResolvedLibraryInput {
            let index: Int
            let live: ClipboardItem
            let mustBeRecent: Bool
            let needsAgedRestorationCopy: Bool
        }
        var resolvedLibraryInputs: [ResolvedLibraryInput] = []
        var preflightRestoredBytes = 0
        var preflightPromotedRAMBytes = 0
        var preflightPromotedRAMIDs: Set<UUID> = []
        for (index, input) in inputs.enumerated() {
            guard case .libraryOccurrence(let occurrence, let requireRecent) = input else { continue }
            // Enforce recency unconditionally for unsaved clips inside authoritative FIFO state
            // so a direct drag (or queue-retained recent clip) can never resurrect an expired item.
            let mustBeRecent = requireRecent || !state.savedIDs.contains(occurrence.id)
            guard let live = state.items.first(where: { $0.id == occurrence.id }),
                  live.occurrenceToken == occurrence,
                  (!mustBeRecent || live.isRecent) else {
                throw DropShelfError.invalidLibraryReference
            }
            // Only aged-out saved-only clips past their retention deadline become separate History
            // occurrences; saved-only clips still within retention (e.g. recently cleared pins)
            // restore `isRecent = true` in place without duplicating items.
            let isAgedOutSavedOnly = !live.isRecent
                && (state.settings.retention.duration.map { effectiveNow.timeIntervalSince(live.copiedAt) >= $0 } ?? false)
            let needsAgedCopy = targetIsHistoryOnly && isAgedOutSavedOnly
            if needsAgedCopy {
                guard live.payloadByteCount <= effectiveLimit else { throw LibraryError.captureTooLarge }
                guard live.payloadByteCount <= batchMaterializationCeiling - preflightRestoredBytes - preflightPromotedRAMBytes else {
                    throw LibraryError.savedStorageFull
                }
                preflightRestoredBytes += live.payloadByteCount
            } else if !targetIsHistoryOnly && !priorPersistedIDs.contains(live.id) && preflightPromotedRAMIDs.insert(live.id).inserted {
                // Saving RAM-only History clips into a stack promotes them to persisted payloads;
                // charge their deduplicated serialized sizes against the 64 MiB batch ceiling up front.
                guard live.payloadByteCount <= effectiveLimit else { throw LibraryError.captureTooLarge }
                guard live.payloadByteCount <= batchMaterializationCeiling - preflightRestoredBytes - preflightPromotedRAMBytes else {
                    throw LibraryError.savedStorageFull
                }
                preflightPromotedRAMBytes += live.payloadByteCount
            }
            resolvedLibraryInputs.append(ResolvedLibraryInput(
                index: index,
                live: live,
                mustBeRecent: mustBeRecent,
                needsAgedRestorationCopy: needsAgedCopy
            ))
        }

        // Pass 1: admit and encode external inputs first so aggregate external + restoration bytes
        // are checked against the 64 MiB ceiling BEFORE decrypting any aged-out library clips.
        for (index, input) in inputs.enumerated() {
            guard case .external(let rawPayload, let source) = input else { continue }
            try Task.checkCancellation()
            guard writeAuthorization == .granted, await isStillAuthorized(), !Task.isCancelled else {
                throw CancellationError()
            }
            let admitted = capturePolicy.admitDroppedPayload(
                rawRepresentations: rawPayload.representations,
                fileReferences: rawPayload.fileReferences,
                byteLimit: effectiveLimit,
                secretIgnore: committedSecretConfig
            )
            let payload: ClipPayload
            let derivedRTFTexts: [String]
            switch admitted {
            case .admitted(let normalizedPayload, _, let derived):
                payload = normalizedPayload
                derivedRTFTexts = derived
            case .secretMatched:
                throw DropShelfError.secretMatched
            case .oversized:
                throw LibraryError.captureTooLarge
            case .unsupported:
                throw DropShelfError.emptyEntry
            }
            // Defensive check against any caller-bound pending Secret Ignore configuration too.
            if let extraSecret = additionalSecretIgnore, extraSecret.isActive,
               extraSecret.matches(payload: payload, additionalTexts: derivedRTFTexts) {
                throw DropShelfError.secretMatched
            }
            let encoded = try JSONEncoder().encode(payload)
            guard encoded.count <= effectiveLimit else { throw LibraryError.captureTooLarge }
            guard encoded.count <= batchMaterializationCeiling - accumulatedAddedBytes else {
                throw LibraryError.savedStorageFull
            }
            accumulatedAddedBytes += encoded.count
            let kind = ClipKind.classify(
                representationTypes: payload.representations.map(\.type),
                hasFileReferences: !payload.fileReferences.isEmpty
            )
            let text = payload.searchableText ?? ""
            let image = kind == .image ? payload.representations.first { ["public.png", "public.tiff", "public.jpeg"].contains($0.type) } : nil
            let preview = image.map { capturePolicy.imageDescriptor($0.data, type: $0.type) ?? "Image" } ?? text
            let item = ClipboardItem(
                copiedAt: effectiveNow,
                source: source,
                kind: kind,
                textPreview: preview,
                searchText: text,
                payloadByteCount: encoded.count,
                fingerprint: payload.fingerprint,
                explicitURL: payload.explicitURLString,
                singleLineDirectPasteEligible: PastePolicy.isSingleLineTextPayload(payload),
                plainTextSingleLineDirectPasteEligible: payload.isPlainTextByDefaultSingleLineEligible(kind: kind),
                hasEmbeddedImage: payload.hasEmbeddedImage,
                searchTextSynthesized: payload.hasSynthesizedSearchText
            )
            orderedMembers[index] = .newItem(item)
            if needsMemoryPayload {
                payloadAdditions[item.id] = payload
            } else {
                preencodedAdditions[item.id] = encoded
            }
        }

        // Combined pre-decryption ceiling check: reject immediately with zero disk reads if
        // external additions + aged-out restorations + RAM-to-disk promotions exceed 64 MiB.
        guard preflightRestoredBytes <= batchMaterializationCeiling - accumulatedAddedBytes,
              preflightPromotedRAMBytes <= batchMaterializationCeiling - accumulatedAddedBytes - preflightRestoredBytes else {
            throw LibraryError.savedStorageFull
        }

        // Pass 2: resolve library references (checking cancellation/authorization before & after
        // each awaited decryption, enforcing Secret Ignore Rules, and preserving search metadata).
        for entry in resolvedLibraryInputs {
            let live = entry.live
            if entry.needsAgedRestorationCopy {
                guard live.payloadByteCount <= batchMaterializationCeiling - accumulatedAddedBytes else {
                    throw LibraryError.savedStorageFull
                }
                try Task.checkCancellation()
                guard writeAuthorization == .granted, await isStillAuthorized(), !Task.isCancelled else {
                    throw CancellationError()
                }
                await beforePayloadRead?(live.id)
                try Task.checkCancellation()
                guard writeAuthorization == .granted, await isStillAuthorized(), !Task.isCancelled else {
                    throw CancellationError()
                }
                let existingPayload: ClipPayload
                do { existingPayload = try await payloadUnlocked(live.id) } catch { noteFailure(error, payloadID: live.id); throw error }
                try Task.checkCancellation()
                guard writeAuthorization == .granted, await isStillAuthorized(), !Task.isCancelled else {
                    throw CancellationError()
                }
                let derivedRTFTexts: [String] = existingPayload.representations
                    .filter { $0.type == "public.rtf" }
                    .compactMap { capturePolicy.safePlainTextFromRTF($0.data) }
                if committedSecretConfig.isActive,
                   committedSecretConfig.matches(payload: existingPayload, additionalTexts: derivedRTFTexts) {
                    throw DropShelfError.secretMatched
                }
                if let extraSecret = additionalSecretIgnore, extraSecret.isActive,
                   extraSecret.matches(payload: existingPayload, additionalTexts: derivedRTFTexts) {
                    throw DropShelfError.secretMatched
                }
                let encoded = try JSONEncoder().encode(existingPayload)
                guard encoded.count <= effectiveLimit else { throw LibraryError.captureTooLarge }
                guard encoded.count <= batchMaterializationCeiling - accumulatedAddedBytes else {
                    throw LibraryError.savedStorageFull
                }
                accumulatedAddedBytes += encoded.count
                // Reconstruct full searchable text from the decrypted payload AND preserve
                // `live.searchTextTruncated` so long restored clips never lose full-payload search
                // or export truncation fidelity.
                let fullSearchText = existingPayload.searchableText ?? live.searchText
                let restoredItem = ClipboardItem(
                    copiedAt: effectiveNow,
                    source: SourceApplication(bundleIdentifier: "org.madeordinary.winnel", name: "Drop Shelf", confidence: .established),
                    kind: live.kind,
                    textPreview: live.textPreview,
                    searchText: fullSearchText,
                    payloadByteCount: encoded.count,
                    fingerprint: live.fingerprint,
                    isPinned: false,
                    isRecent: true,
                    title: live.title,
                    searchTextTruncated: live.searchTextTruncated == true ? true : nil,
                    explicitURL: live.explicitURL,
                    singleLineDirectPasteEligible: live.singleLineDirectPasteEligible,
                    plainTextSingleLineDirectPasteEligible: live.plainTextSingleLineDirectPasteEligible,
                    hasEmbeddedImage: live.hasEmbeddedImage,
                    searchTextSynthesized: live.searchTextSynthesized
                )
                orderedMembers[entry.index] = .newItem(restoredItem)
                if needsMemoryPayload {
                    payloadAdditions[restoredItem.id] = existingPayload
                } else {
                    preencodedAdditions[restoredItem.id] = encoded
                }
            } else {
                orderedMembers[entry.index] = .existingItem(live.id, requireRecent: entry.mustBeRecent)
            }
        }
        let members = orderedMembers.compactMap { $0 }

        var candidate = state
        let batchResult = try candidate.insertExplicitBatch(
            members,
            intoStackID: intoStackID,
            newStackName: newStackName,
            now: effectiveNow,
            sessionRetainedIDs: sessionIDs
        )
        // Include EVERY existing item restored to History (even recently cleared saved items with
        // `requireRecent == false`) alongside `requireRecent == true` items so crossing the
        // retention deadline before `renameat` aborts cleanly and preserves the shelf.
        let requiredRecentEntries: [(id: UUID, copiedAt: Date)] = members.compactMap {
            guard case .existingItem(let id, let requireRecent) = $0,
                  (requireRecent || targetIsHistoryOnly),
                  let live = candidate.items.first(where: { $0.id == id }) else { return nil }
            return (id: id, copiedAt: live.copiedAt)
        }
        let earliestRequiredRecentDeadline: Date? = {
            guard !requiredRecentEntries.isEmpty, let duration = candidate.settings.retention.duration else { return nil }
            return requiredRecentEntries.map { $0.copiedAt.addingTimeInterval(duration) }.min()
        }()
        func verifyRequiredRecentNotExpired() throws {
            guard let deadline = earliestRequiredRecentDeadline else { return }
            let checkNow = now ?? clock()
            guard checkNow < deadline else {
                throw DropShelfError.invalidLibraryReference
            }
        }
        final class ExpiryAbortFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var triggered = false
            func mark() { lock.withLock { triggered = true } }
            var wasTriggered: Bool { lock.withLock { triggered } }
        }
        let expiryAbort = ExpiryAbortFlag()
        let clockFn = self.clock
        let commitIsStillAuthorized: @Sendable () async -> Bool = {
            // Await external MainActor authorization FIRST, then sample the clock synchronously
            // with zero suspension points before `renameat` in `EncryptedVault`.
            guard await isStillAuthorized() else { return false }
            if let deadline = earliestRequiredRecentDeadline {
                let checkNow = now ?? clockFn()
                guard checkNow < deadline else {
                    expiryAbort.mark()
                    return false
                }
            }
            return true
        }
        if candidate.settings.retention == .ramOnly && targetIsHistoryOnly {
            let saved = candidate.savedIDs
            var protectedBatchIDs = Set(batchResult.insertedItemIDs).union(members.compactMap {
                if case .existingItem(let id, _) = $0 { return id }
                return nil
            })
            if let lastID = candidate.lastUserCopyID { protectedBatchIDs.insert(lastID) }
            let unsaved = candidate.items.enumerated().filter { !saved.contains($0.element.id) }
            var bytes = unsaved.reduce(0) { $0 + $1.element.payloadByteCount }
            var evictedRAM = Set<UUID>()
            for (_, old) in unsaved.sorted(by: { LibraryState.isOlder($0, than: $1, lastUserCopyID: candidate.lastUserCopyID) }) where bytes > Self.ramBudget {
                guard !sessionIDs.contains(old.id), !protectedBatchIDs.contains(old.id) else { continue }
                evictedRAM.insert(old.id); bytes -= old.payloadByteCount
            }
            candidate.deleteItems(evictedRAM)
            guard bytes <= Self.ramBudget else { throw LibraryError.savedStorageFull }
            if candidate.persistentSnapshot() == state.persistentSnapshot() {
                // Resolve disk usage BEFORE publishing RAM mutation so a filesystem error never
                // reports batch failure after RAM state already mutated.
                let usage = try await vault.usageBytes()
                guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
                try verifyRequiredRecentNotExpired()
                let keep = Set(candidate.items.map(\.id))
                for (id, payload) in payloadAdditions where keep.contains(id) {
                    memoryPayloads[id] = payload
                }
                memoryPayloads = memoryPayloads.filter { keep.contains($0.key) }
                state = candidate; hasLoaded = true; advanceRevision()
                return (makeSnapshot(usage: usage), batchResult)
            }
        }

        // Preflight BOTH 2 GiB physical capacity equations (shedding minimal disposable OCR before
        // rejecting) so an insufficient-space batch rejects atomically without modifying disk.
        let diskAccounting: (totalBytes: Int, manifestBytes: Int, payloadSizes: [UUID: Int])
        do {
            diskAccounting = try await vault.payloadFileSizes()
        } catch {
            noteFailure(error)
            throw error
        }
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }

        let overhead = EncryptedVault.sealOverhead
        let persistedCandidate = candidate.persistentSnapshot()
        var addedDiskBytesByID: [UUID: Int] = [:]
        for item in persistedCandidate.items where !priorPersistedIDs.contains(item.id) && diskAccounting.payloadSizes[item.id] == nil {
            if let data = preencodedAdditions[item.id] {
                addedDiskBytesByID[item.id] = data.count + overhead
            } else {
                guard item.payloadByteCount <= effectiveLimit else { throw LibraryError.captureTooLarge }
                guard item.payloadByteCount <= batchMaterializationCeiling - accumulatedAddedBytes else {
                    throw LibraryError.savedStorageFull
                }
                try Task.checkCancellation()
                guard writeAuthorization == .granted, await isStillAuthorized(), !Task.isCancelled else {
                    throw CancellationError()
                }
                await beforePayloadRead?(item.id)
                try Task.checkCancellation()
                guard writeAuthorization == .granted, await isStillAuthorized(), !Task.isCancelled else {
                    throw CancellationError()
                }
                let ramPayload: ClipPayload
                do { ramPayload = try await payloadUnlocked(item.id) } catch { noteFailure(error, payloadID: item.id); throw error }
                try Task.checkCancellation()
                guard writeAuthorization == .granted, await isStillAuthorized(), !Task.isCancelled else {
                    throw CancellationError()
                }
                let encodedData = try JSONEncoder().encode(ramPayload)
                guard encodedData.count <= effectiveLimit else { throw LibraryError.captureTooLarge }
                guard encodedData.count <= batchMaterializationCeiling - accumulatedAddedBytes else {
                    throw LibraryError.savedStorageFull
                }
                accumulatedAddedBytes += encodedData.count
                preencodedAdditions[item.id] = encodedData
                addedDiskBytesByID[item.id] = encodedData.count + overhead
            }
        }
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        try verifyRequiredRecentNotExpired()

        var fittedCandidate = candidate
        let preflight = try fitManifestForPhysicalCapacity(
            &fittedCandidate,
            addedPayloadDiskBytesByID: addedDiskBytesByID,
            diskAccounting: diskAccounting
        )
        guard preflight.manifest.count <= vaultLimits.manifestBytes else {
            throw LibraryError.manifestTooLarge
        }
        do {
            if !preflight.fits {
                // Try a zero-victim two-stage OCR-shed commit before failing with `.storageLimit`.
                let snapshot = try await save(
                    candidate,
                    additions: payloadAdditions,
                    preencodedPayloads: preencodedAdditions,
                    allowStorageLimitFallback: true,
                    isStillAuthorized: commitIsStillAuthorized
                )
                return (snapshot, batchResult)
            }
            let snapshot = try await save(
                fittedCandidate,
                additions: payloadAdditions,
                preencodedPayloads: preencodedAdditions,
                preencodedManifest: preflight.manifest,
                allowStorageLimitFallback: false,
                isStillAuthorized: commitIsStillAuthorized
            )
            return (snapshot, batchResult)
        } catch is CancellationError where expiryAbort.wasTriggered {
            throw DropShelfError.invalidLibraryReference
        } catch let transition as RepositoryTransitionError where transition.cause is CancellationError && expiryAbort.wasTriggered {
            throw RepositoryTransitionError(
                snapshot: transition.snapshot,
                cause: DropShelfError.invalidLibraryReference,
                incompleteOperation: transition.incompleteOperation
            )
        }
    }

    /// Streams scoring one truncated item at a time so repository search never retains
    /// the entire decrypted vault simultaneously in memory.
    func search(
        _ query: String,
        isStillAuthorized: @Sendable () async -> Bool = { true }
    ) async throws -> [ClipboardItem] {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        guard await isStillAuthorized() else { throw CancellationError() }
        let prepared = SearchEngine.prepare(query: query)
        let savedIDs = state.savedIDs
        let searchNow = clock()
        guard !prepared.parsed.isEmpty else {
            return state.ordinarilyEligibleItemsSorted(at: searchNow, savedIDs: savedIDs)
        }
        let stackMap = SearchEngine.stackNamesByItemID(from: state.stacks)
        var ranked: [SearchEngine.RankedMatch] = []
        ranked.reserveCapacity(min(state.items.count, 128))
        let needsBody = prepared.parsed.needsFullPayloadText
        for (offset, item) in state.items.enumerated() {
            try Task.checkCancellation()
            guard state.isOrdinarilyEligible(item, at: searchNow, savedIDs: savedIDs) else { continue }
            let itemStacks = stackMap[item.id] ?? []
            var hydratedText: String? = nil
            if needsBody && item.mayNeedFullPayloadSearch {
                guard await isStillAuthorized() else { throw CancellationError() }
                let payload: ClipPayload
                do { payload = try await payloadUnlocked(item.id) } catch { noteFailure(error, payloadID: item.id); throw error }
                try Task.checkCancellation()
                guard await isStillAuthorized() else { throw CancellationError() }
                hydratedText = payload.searchableText
            }
            if let match = SearchEngine.rankItem(
                item,
                prepared: prepared,
                itemStacks: itemStacks,
                savedIDs: savedIDs,
                hydratedText: hydratedText,
                originalOffset: offset
            ) {
                ranked.append(match)
            }
        }
        try Task.checkCancellation()
        guard await isStillAuthorized() else { throw CancellationError() }
        // Refilter ranked matches against a fresh clock AFTER asynchronous hydration so an unsaved
        // clip that crossed its retention deadline during payload reads is never returned.
        let finalNow = clock()
        let freshSavedIDs = state.savedIDs
        let stillEligible = ranked.filter { state.isOrdinarilyEligible($0.item, at: finalNow, savedIDs: freshSavedIDs) }
        return SearchEngine.sortRanked(stillEligible, lastUserCopyID: state.lastUserCopyID)
    }
    func exportRecovery(to directory: URL) async throws {
        await acquire(); defer { release() }; try await vault.exportEncryptedRecovery(to: directory)
    }
    func reset(
        pausingCapture: Bool = false,
        revokedAutomationCapabilities: Set<String> = [],
        isStillAuthorized: @Sendable () async -> Bool = { true },
        onBeforeCommit: (@Sendable () async -> Void)? = nil
    ) async throws -> RepositorySnapshot {
        await acquire(); defer { release() }
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        var preservedSettings = state.settings
        // Delete All Data explicitly promises to erase user-authored privacy and auto-stack rules,
        // and atomically honors any unresolved automation capability opt-outs so Delete All Data
        // can never reopen a canceled opt-out.
        preservedSettings.customIgnoreRules = nil
        preservedSettings.autoStackRules = nil
        if revokedAutomationCapabilities.contains(AutomationRevocationJournal.control) {
            preservedSettings.automationControlEnabled = nil
        }
        if revokedAutomationCapabilities.contains(AutomationRevocationJournal.write) {
            preservedSettings.automationWriteEnabled = nil
        }
        if revokedAutomationCapabilities.contains(AutomationRevocationJournal.clipboard) {
            preservedSettings.automationClipboardEnabled = nil
        }
        if revokedAutomationCapabilities.contains(AutomationRevocationJournal.read) {
            preservedSettings.automationReadEnabled = nil
        }
        if pausingCapture {
            preservedSettings.capturePaused = true
            preservedSettings.pauseUntil = nil
        }
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        do {
            try await vault.reset(isStillAuthorized: isStillAuthorized)
        } catch VaultError.partialReset {
            // At least one file was already deleted (or unlink succeeded and directory fsync failed).
            // Clear in-memory items so UI never continues displaying already-deleted stacks/clips.
            state = LibraryState(settings: preservedSettings)
            memoryPayloads.removeAll()
            failedPayloadIDs.removeAll()
            cleanupPending = false
            manifestDirSyncPending = false
            advanceRevision()
            writeAuthorization = .revoked
            let emptySnapshot = makeSnapshot(usage: 0)
            throw RepositoryTransitionError(snapshot: emptySnapshot, cause: VaultError.partialReset)
        }
        state = LibraryState(settings: preservedSettings)
        memoryPayloads.removeAll()
        failedPayloadIDs.removeAll()
        cleanupPending = false
        manifestDirSyncPending = false
        advanceRevision()
        // An explicit, confirmed reset leaves a verified-empty vault whose directory was synced.
        hasLoaded = true; writeAuthorization = .granted
        let emptySnapshot = makeSnapshot(usage: 0, manifestDirSyncedOnCommit: true)
        await onBeforeCommit?()
        if pausingCapture {
            await beforeMutation?()
            do {
                return try await save(state, additions: [:], allowInteractiveKey: true)
            } catch {
                // Vault files were ALREADY erased; return the authoritative empty snapshot with
                // `.partialReset` so Recovery never falsely claims saved content was preserved.
                throw RepositoryTransitionError(snapshot: emptySnapshot, cause: VaultError.partialReset)
            }
        }
        return emptySnapshot
    }
}
