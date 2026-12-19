import Foundation
import WinnelCore
import WinnelPlatform
import WinnelStorage

struct RepositorySnapshot: Sendable {
    var state: LibraryState
    var usage: Int
    var warning: Bool = false
    var revision: Int = 0
}
/// Capacity eviction is its own committed retention transaction. If the subsequent
/// capture fails, callers must adopt this snapshot before reporting the cause.
struct RepositoryTransitionError: Error, Sendable {
    let snapshot: RepositorySnapshot
    let cause: any Error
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
        guard ![.busy, .sizeLimit, .storageLimit, .garbageCollectionFailed].contains(vaultError) else { return }
        writeAuthorization = .revoked
        if let payloadID { failedPayloadIDs.insert(payloadID) }
    }
    private let vault: EncryptedVault
    private let vaultLimits: VaultLimits
    private var state = LibraryState()
    private var memoryPayloads: [UUID: ClipPayload] = [:]
    private var revision = 0
    private var hasLoaded = false
    private let beforeMutation: (@Sendable () async -> Void)?
    private let beforePayloadRead: (@Sendable (UUID) async -> Void)?
    var memoryPayloadIDs: Set<UUID> { Set(memoryPayloads.keys) }
    var queuedTransactionCount: Int { waiters.count }
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    static let ramBudget = 64 * 1024 * 1024
    init(directory: URL, provider: any VaultKeyProvider, vaultLimits: VaultLimits = .init(), vaultFailureInjector: (@Sendable (VaultCommitStage) throws -> Void)? = nil, beforePayloadRead: (@Sendable (UUID) async -> Void)? = nil, beforeMutation: (@Sendable () async -> Void)? = nil) throws { vault = try EncryptedVault(directory: directory, keyProvider: provider, limits: vaultLimits, failureInjector: vaultFailureInjector); self.vaultLimits = vaultLimits; self.beforePayloadRead = beforePayloadRead; self.beforeMutation = beforeMutation }
    private func acquire() async {
        if !locked { locked = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func release() { if waiters.isEmpty { locked = false } else { waiters.removeFirst().resume() } }
    func clearCachedKey() async { await vault.clearCachedKey() }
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
    func payloadIfLive(_ id: UUID, requiringLive requiredIDs: Set<UUID>? = nil, requiringStack stackID: UUID? = nil) async throws -> ClipPayload? {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        func isAuthorizedLive() -> Bool {
            let liveIDs = Set(state.items.map(\.id))
            guard liveIDs.contains(id) else { return false }
            if let requiredIDs, !requiredIDs.isSubset(of: liveIDs) { return false }
            if let stackID, !state.stacks.contains(where: { $0.id == stackID }) { return false }
            return true
        }
        guard isAuthorizedLive() else { return nil }
        await beforePayloadRead?(id)
        try Task.checkCancellation()
        guard isAuthorizedLive() else { return nil }
        let payload: ClipPayload
        do { payload = try await payloadUnlocked(id) } catch { noteFailure(error, payloadID: id); throw error }
        try Task.checkCancellation()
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
        return .authorized(payload)
    }
    /// Reads searchable plain text and authoritative URL metadata for a single live item inside
    /// the repository FIFO, then immediately releases the FIFO so coalescing background search
    /// hydration never starves captures or copies.
    /// Returns `nil` harmlessly when the item expired or was deleted; fails closed on vault corruption.
    func snippetMatchesInFIFO(_ expected: SavedSnippet) async -> Bool {
        await acquire(); defer { release() }
        guard writeAuthorization == .granted else { return false }
        return state.effectiveSnippets.first(where: { $0.id == expected.id }) == expected
    }
    func payloadTextForSearch(_ id: UUID) async throws -> (text: String?, plainText: String?, explicitURL: String?, revision: Int)? {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        guard state.items.contains(where: { $0.id == id }) else { return nil }
        let readRevision = revision
        await beforePayloadRead?(id)
        try Task.checkCancellation()
        guard state.items.contains(where: { $0.id == id }), revision == readRevision else { return nil }
        let payload: ClipPayload
        do { payload = try await payloadUnlocked(id) } catch { noteFailure(error, payloadID: id); throw error }
        try Task.checkCancellation()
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
        revision += 1
        return .init(state: state, usage: (try? await vault.usageBytes()) ?? 0, revision: revision)
    }
    func load(now: Date, allowInteractiveKey: Bool = false) async throws -> RepositorySnapshot {
        await acquire(); defer { release() }
        let previousState = state
        let previousMemory = memoryPayloads
        do {
            guard let manifest = try await vault.loadManifest(allowInteractiveKey: allowInteractiveKey) else {
                hasLoaded = true; writeAuthorization = .granted; failedPayloadIDs.removeAll()
                return .init(state: state, usage: 0, revision: revision)
            }
            var loaded: LibraryState
            do {
                loaded = try ManifestCodec.decode(manifest)
            } catch ManifestCodecError.unsupportedVersion {
                throw VaultError.unsupportedVersion
            } catch {
                throw VaultError.corruptData
            }
            guard loaded.isStructurallyValid(maxPayloadBytes: max(vaultLimits.payloadBytes, CapturePolicy.maxByteLimit)) else {
                throw VaultError.corruptData
            }
            // Sanitize stored `explicitURL` hints in memory rather than rejecting the vault if URL
            // validation rules tighten in a future release or OS update.
            for index in loaded.items.indices {
                loaded.items[index].explicitURL = ClipboardItem.normalizedStoredExplicitURL(loaded.items[index].explicitURL)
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
            // Remove leftover stage files / unreferenced sealed payloads directly without requiring
            // a full manifest rewrite (so orphan cleanup works even when the vault is at capacity,
            // and untouched v1 manifests are never upgraded/rewritten just because an unlink failed).
            let diskReferencedIDs = Set(diskState.persistentSnapshot().items.map(\.id))
            var orphanCleanupFailed = false
            if try await vault.hasOrphanArtifacts(retaining: diskReferencedIDs) {
                do {
                    try await vault.removeOrphanArtifacts(retaining: diskReferencedIDs)
                    cleanupPending = false
                } catch {
                    orphanCleanupFailed = true
                }
            }
            state = diskState
            let snapshot: RepositorySnapshot
            if loaded.persistentSnapshot() != diskState.persistentSnapshot() || cleanupPending {
                do {
                    snapshot = try await save(loaded, additions: [:], allowInteractiveKey: allowInteractiveKey)
                } catch VaultError.storageLimit {
                    // The disk manifest is authentic and readable; adopt `diskState` (never empty
                    // `previousState`) and surface a transition error so the user can open Settings
                    // or Saved Stacks and delete items to free space.
                    let diskLiveIDs = Set(diskState.items.map(\.id))
                    state = diskState
                    memoryPayloads = memoryPayloads.filter { diskLiveIDs.contains($0.key) }
                    hasLoaded = true
                    writeAuthorization = .granted
                    revision += 1
                    let usage = (try? await vault.usageBytes()) ?? 0
                    let authoritative = RepositorySnapshot(state: diskState, usage: usage, warning: false, revision: revision)
                    throw RepositoryTransitionError(snapshot: authoritative, cause: VaultError.storageLimit)
                }
            } else {
                state = loaded
                let liveIDs = Set(loaded.items.map(\.id)); memoryPayloads = memoryPayloads.filter { liveIDs.contains($0.key) }
                revision += 1
                snapshot = .init(state: loaded, usage: try await vault.usageBytes(), warning: orphanCleanupFailed, revision: revision)
            }
            hasLoaded = true; writeAuthorization = .granted
            return snapshot
        } catch let transition as RepositoryTransitionError {
            throw transition
        } catch {
            state = previousState; memoryPayloads = previousMemory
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
    private func save(
        _ candidate: LibraryState,
        additions: [UUID: ClipPayload],
        preencodedPayloads: [UUID: Data] = [:],
        preencodedManifest: Data? = nil,
        allowInteractiveKey: Bool = false,
        isStillAuthorized: @Sendable () async -> Bool = { true }
    ) async throws -> RepositorySnapshot {
        var candidate = candidate
        if candidate.settings.retention == .ramOnly { candidate.trimUnsavedRAM(budget: Self.ramBudget) }
        // Single irreversible schema upgrade rule: every persistent commit writes schemaVersion 2
        // as binary `WNLM\x02` (untouched v1 loads never call `save()` and never rewrite ciphertext).
        candidate.prepareForV2Persistence()
        let persisted = candidate.persistentSnapshot()
        guard persisted.isStructurallyValid(maxPayloadBytes: max(vaultLimits.payloadBytes, CapturePolicy.maxByteLimit)) else {
            throw VaultError.corruptData
        }
        let priorPersisted = state.persistentSnapshot()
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
        let manifestData: Data
        if let preencodedManifest {
            #if DEBUG
            let expected = try ManifestCodec.encode(persisted)
            assert(preencodedManifest == expected, "Pre-encoded manifest diverged from persisted snapshot")
            #endif
            manifestData = preencodedManifest
        } else {
            manifestData = try ManifestCodec.encode(persisted)
        }
        if persisted.wave1MetadataBytes > priorPersisted.wave1MetadataBytes,
           persisted.wave1MetadataBytes > ClipboardAnnotationPolicy.maxAggregateMetadataUTF8Bytes {
            throw LibraryError.manifestTooLarge
        }
        guard manifestData.count <= vaultLimits.manifestBytes else {
            throw LibraryError.manifestTooLarge
        }
        var warning = false
        var committedUsage: Int?
        do { committedUsage = try await vault.commit(manifest: manifestData, newPayloads: newPayloads, retaining: Set(persisted.items.map(\.id)), allowInteractiveKey: allowInteractiveKey, isStillAuthorized: isStillAuthorized) }
        catch VaultError.garbageCollectionFailed { warning = true }
        catch { noteFailure(error); throw error }
        cleanupPending = warning
        // Publish only once the manifest commit succeeded (including an explicit GC warning).
        for (id, payload) in additions where !persisted.items.contains(where: { $0.id == id }) { nextMemory[id] = payload }
        let memoryIDs = Set(candidate.items.filter { !persistentIDs.contains($0.id) }.map(\.id))
        nextMemory = nextMemory.filter { memoryIDs.contains($0.key) }
        state = candidate; memoryPayloads = nextMemory; hasLoaded = true; revision += 1
        let usage: Int
        if let committedUsage { usage = committedUsage }
        else { usage = (try? await vault.usageBytes()) ?? 0 }
        return .init(state: state, usage: usage, warning: warning, revision: revision)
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
        if candidate == state { return .init(state: state, usage: try await vault.usageBytes(), revision: revision) }
        let proposed = candidate
        func checkCommitAuthorized() async -> Bool {
            guard await isStillAuthorized() else { return false }
            if let isCommitAuthorized {
                return await isCommitAuthorized(prior, proposed)
            }
            return true
        }
        guard await checkCommitAuthorized(), !Task.isCancelled else { throw CancellationError() }
        try await authorizeWrite()
        if candidate.settings.retention == .ramOnly {
            candidate.trimUnsavedRAM(budget: Self.ramBudget)
            if candidate.persistentSnapshot() == state.persistentSnapshot(), !cleanupPending {
                guard await checkCommitAuthorized(), !Task.isCancelled else { throw CancellationError() }
                let liveIDs = Set(candidate.items.map(\.id))
                memoryPayloads = memoryPayloads.filter { liveIDs.contains($0.key) }
                state = candidate; hasLoaded = true; revision += 1
                return .init(state: state, usage: (try? await vault.usageBytes()) ?? 0, revision: revision)
            }
        }
        // Promote RAM entries before dropping their memory payloads; switching to RAM removes disk recent immediately.
        do {
            return try await save(candidate, additions: [:], isStillAuthorized: {
                guard await isStillAuthorized() else { return false }
                if let isCommitAuthorized {
                    return await isCommitAuthorized(prior, proposed)
                }
                return true
            })
        } catch { noteFailure(error); throw error }
    }
    /// Atomically verifies the item is live, loads its payload, sets `isPinned = true` idempotently
    /// (promoting RAM-only items to encrypted storage if needed), and commits in one FIFO transaction.
    func pinAndLoadPayload(_ id: UUID, now: Date, sessionRetainedIDs: Set<UUID> = [], isStillAuthorized: @Sendable () async -> Bool = { true }) async throws -> PinAndLoadResult {
        await acquire(); defer { release() }
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        await beforeMutation?()
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        guard state.items.contains(where: { $0.id == id }) else { throw LibraryError.missingItem }
        let payload: ClipPayload
        do {
            await beforePayloadRead?(id)
            guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
            guard state.items.contains(where: { $0.id == id }) else { throw LibraryError.missingItem }
            payload = try await payloadUnlocked(id)
        } catch { noteFailure(error); throw error }
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        var candidate = state
        try candidate.setPinned(id, true, now: now, sessionRetainedIDs: sessionRetainedIDs)
        if candidate == state {
            return .init(snapshot: .init(state: state, usage: try await vault.usageBytes(), revision: revision), payload: payload)
        }
        try await authorizeWrite()
        let snapshot: RepositorySnapshot
        do { snapshot = try await save(candidate, additions: [:], isStillAuthorized: isStillAuthorized) } catch { noteFailure(error); throw error }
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
        let ingestion = try candidate.ingest(item, now: now, sessionRetainedIDs: sessionIDs)
        if candidate.settings.retention == .ramOnly {
            let saved = candidate.savedIDs
            let unsaved = candidate.items.filter { !saved.contains($0.id) }
            var bytes = unsaved.reduce(0) { $0 + $1.payloadByteCount }
            var evictedRAM = Set<UUID>()
            for old in unsaved.sorted(by: { $0.copiedAt < $1.copiedAt }) where bytes > Self.ramBudget {
                guard !sessionIDs.contains(old.id) else { continue }
                evictedRAM.insert(old.id); bytes -= old.payloadByteCount
            }
            candidate.deleteItems(evictedRAM)
            guard bytes <= Self.ramBudget else { throw LibraryError.savedStorageFull }
            // No persistence operation is needed for RAM-only ingestion when saved metadata is unchanged.
            if candidate.persistentSnapshot() == state.persistentSnapshot() {
                guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
                if candidate.items.contains(where: { $0.id == ingestion.itemID }), ingestion.inserted { memoryPayloads[ingestion.itemID] = payload }
                let keep = Set(candidate.items.map(\.id)); memoryPayloads = memoryPayloads.filter { keep.contains($0.key) }
                state = candidate; hasLoaded = true; revision += 1; return .init(state: state, usage: try await vault.usageBytes(), revision: revision)
            }
        }
        // Encode the v2 binary manifest ONCE and reuse the exact encoded bytes for preflight and commit.
        candidate.prepareForV2Persistence()
        var candidateManifestData = try ManifestCodec.encode(candidate.persistentSnapshot())
        // Fit the encoded manifest within `vaultLimits.manifestBytes` purely in memory before
        // committing anything to disk, so an unaccommodatable capture never erases recent history.
        // Order eligible victims once, fast-fail if evicting all still exceeds the budget, and
        // binary-search the minimal fitting prefix in O(log k) encodes instead of O(k).
        if candidateManifestData.count > vaultLimits.manifestBytes {
            let savedIDs = candidate.savedIDs
            let eligibleVictims = candidate.items
                .filter { !savedIDs.contains($0.id) && !sessionIDs.contains($0.id) && $0.id != ingestion.itemID }
                .sorted { lhs, rhs in
                    if lhs.copiedAt != rhs.copiedAt { return lhs.copiedAt < rhs.copiedAt }
                    return lhs.id.uuidString < rhs.id.uuidString
                }
                .map(\.id)
            guard !eligibleVictims.isEmpty else { throw LibraryError.manifestTooLarge }

            func stateWithoutPrefix(_ count: Int) -> LibraryState {
                let evicted = Set(eligibleVictims.prefix(count))
                var probe = candidate
                probe.items.removeAll { evicted.contains($0.id) }
                if let last = probe.lastUserCopyID, evicted.contains(last) {
                    probe.lastUserCopyID = nil
                }
                return probe
            }

            guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
            let allEvicted = stateWithoutPrefix(eligibleVictims.count)
            guard try ManifestCodec.encode(allEvicted.persistentSnapshot()).count <= vaultLimits.manifestBytes else {
                throw LibraryError.manifestTooLarge
            }

            var low = 1
            var high = eligibleVictims.count
            while low < high {
                guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
                let mid = low + (high - low) / 2
                let probe = stateWithoutPrefix(mid)
                if try ManifestCodec.encode(probe.persistentSnapshot()).count <= vaultLimits.manifestBytes {
                    high = mid
                } else {
                    low = mid + 1
                }
            }
            var fitted = stateWithoutPrefix(low)
            var fittedBytes = try ManifestCodec.encode(fitted.persistentSnapshot())
            while fittedBytes.count > vaultLimits.manifestBytes && low < eligibleVictims.count {
                low += 1
                fitted = stateWithoutPrefix(low)
                fittedBytes = try ManifestCodec.encode(fitted.persistentSnapshot())
            }
            guard fittedBytes.count <= vaultLimits.manifestBytes else {
                throw LibraryError.manifestTooLarge
            }
            candidate = fitted
            candidateManifestData = fittedBytes
        }
        let preencodedAdditions: [UUID: Data] = ingestion.inserted ? [ingestion.itemID: encoded] : [:]
        let payloadAdditions: [UUID: ClipPayload] = ingestion.inserted ? [ingestion.itemID: payload] : [:]
        var committedEviction: RepositorySnapshot?
        var didAttemptZeroVictimMigration = false
        do {
            while true {
                guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
                do {
                    return try await save(
                        candidate,
                        additions: payloadAdditions,
                        preencodedPayloads: preencodedAdditions,
                        preencodedManifest: candidateManifestData,
                        isStillAuthorized: isStillAuthorized
                    )
                }
                catch VaultError.storageLimit {
                    // Preflight whether compacting an untouched v1 manifest to binary v2 alone (0 victims)
                    // or reclaiming eligible persisted recent items can fit the incoming capture before
                    // committing any destructive eviction.
                    let savedInState = state.savedIDs
                    let persistentIDs = Set(state.persistentSnapshot().items.map(\.id))
                    let candidateIDs = Set(candidate.items.map(\.id))
                    let eligibleVictims = state.items.filter {
                        ($0.isRecent || !candidateIDs.contains($0.id)) && persistentIDs.contains($0.id) && !savedInState.contains($0.id)
                        && !sessionIDs.contains($0.id) && $0.id != ingestion.itemID
                    }.sorted { lhs, rhs in
                        if lhs.copiedAt != rhs.copiedAt { return lhs.copiedAt < rhs.copiedAt }
                        return lhs.id.uuidString < rhs.id.uuidString
                    }
                    let canTryZeroVictimMigration = state.schemaVersion < LibraryState.currentSchemaVersion && !didAttemptZeroVictimMigration
                    guard canTryZeroVictimMigration || !eligibleVictims.isEmpty else { throw VaultError.storageLimit }

                    let diskAccounting = try await vault.payloadFileSizes()
                    let overhead = EncryptedVault.sealOverhead
                    let addedPayloadDiskBytes = (ingestion.inserted && diskAccounting.payloadSizes[ingestion.itemID] == nil) ? (encoded.count + overhead) : 0
                    var prefixFreedBytes = [Int](repeating: 0, count: eligibleVictims.count + 1)
                    for i in 0..<eligibleVictims.count {
                        prefixFreedBytes[i + 1] = prefixFreedBytes[i] + (diskAccounting.payloadSizes[eligibleVictims[i].id] ?? 0)
                    }

                    // Exact two-step commit preflight matching `EncryptedVault.commit` and `ManifestCodec.encode`:
                    // verifies BOTH the intermediate eviction/migration commit AND the follow-up capture commit.
                    func evaluateEvictionPlan(removingCount count: Int) throws -> (fits: Bool, evictionState: LibraryState, evictionManifest: Data, captureState: LibraryState, captureManifest: Data) {
                        let victimIDs = Set(eligibleVictims.prefix(count).map(\.id))
                        var evictedCurrent = state
                        var evictedCandidate = candidate
                        evictedCurrent.deleteItems(victimIDs)
                        evictedCandidate.deleteItems(victimIDs)
                        evictedCurrent.prepareForV2Persistence()
                        evictedCandidate.prepareForV2Persistence()

                        let evictionSnapshot = evictedCurrent.persistentSnapshot()
                        let evictionManifest = try ManifestCodec.encode(evictionSnapshot)
                        let evictionManifestRaw = evictionManifest.count
                        let evictionManifestBytes = evictionManifestRaw + overhead
                        let captureSnapshot = evictedCandidate.persistentSnapshot()
                        let captureManifest = try ManifestCodec.encode(captureSnapshot)
                        let captureManifestRaw = captureManifest.count
                        let captureManifestBytes = captureManifestRaw + overhead

                        guard evictionManifestRaw <= vaultLimits.manifestBytes,
                              evictionManifestBytes <= vaultLimits.totalBytes,
                              diskAccounting.totalBytes <= vaultLimits.totalBytes - evictionManifestBytes else {
                            return (false, evictedCurrent, evictionManifest, evictedCandidate, captureManifest)
                        }
                        let evictionRetainedBytes = evictionSnapshot.items.reduce(0) { $0 + (diskAccounting.payloadSizes[$1.id] ?? 0) }
                        guard evictionRetainedBytes <= vaultLimits.totalBytes - (2 * evictionManifestBytes) else {
                            return (false, evictedCurrent, evictionManifest, evictedCandidate, captureManifest)
                        }

                        let freedVictimBytes = prefixFreedBytes[count]
                        let postEvictionDisk = max(0, diskAccounting.totalBytes - diskAccounting.manifestBytes - freedVictimBytes) + evictionManifestBytes

                        guard captureManifestRaw <= vaultLimits.manifestBytes,
                              addedPayloadDiskBytes <= vaultLimits.totalBytes,
                              captureManifestBytes <= vaultLimits.totalBytes - addedPayloadDiskBytes,
                              postEvictionDisk <= vaultLimits.totalBytes - (captureManifestBytes + addedPayloadDiskBytes) else {
                            return (false, evictedCurrent, evictionManifest, evictedCandidate, captureManifest)
                        }
                        let captureRetainedBytes = captureSnapshot.items.reduce(0) { total, retained in
                            if retained.id == ingestion.itemID && addedPayloadDiskBytes > 0 { return total + addedPayloadDiskBytes }
                            return total + (diskAccounting.payloadSizes[retained.id] ?? 0)
                        }
                        let fits = captureRetainedBytes <= vaultLimits.totalBytes - (2 * captureManifestBytes)
                        return (fits, evictedCurrent, evictionManifest, evictedCandidate, captureManifest)
                    }

                    // First check whether a 0-victim v1 -> v2 binary manifest compaction alone frees enough space.
                    if canTryZeroVictimMigration {
                        let zeroPlan = try evaluateEvictionPlan(removingCount: 0)
                        if zeroPlan.fits {
                            didAttemptZeroVictimMigration = true
                            guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
                            let snapshot = try await save(
                                zeroPlan.evictionState,
                                additions: [:],
                                preencodedManifest: zeroPlan.evictionManifest,
                                isStillAuthorized: isStillAuthorized
                            )
                            committedEviction = snapshot
                            candidate = zeroPlan.captureState
                            candidateManifestData = zeroPlan.captureManifest
                            if snapshot.warning { return snapshot }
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
                        isStillAuthorized: isStillAuthorized
                    )
                    committedEviction = snapshot
                    candidate = chosenPlan.captureState
                    candidateManifestData = chosenPlan.captureManifest
                    // A manifest committed but GC failed: no claim that the incoming
                    // capture was accepted, and no further capacity retries until recovery.
                    if snapshot.warning { return snapshot }
                }
            }
        } catch {
            noteFailure(error)
            if let snapshot = committedEviction { throw RepositoryTransitionError(snapshot: snapshot, cause: error) }
            throw error
        }
    }
    /// Streams scoring one truncated item at a time so repository search never retains
    /// the entire decrypted vault simultaneously in memory.
    func search(_ query: String) async throws -> [ClipboardItem] {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        let prepared = SearchEngine.prepare(query: query)
        guard !prepared.parsed.isEmpty else { return state.recentItems }
        let stackMap = SearchEngine.stackNamesByItemID(from: state.stacks)
        let savedIDs = state.savedIDs
        var ranked: [SearchEngine.RankedMatch] = []
        ranked.reserveCapacity(min(state.items.count, 128))
        let needsBody = prepared.parsed.needsFullPayloadText
        for item in state.items {
            try Task.checkCancellation()
            let itemStacks = stackMap[item.id] ?? []
            var hydratedText: String? = nil
            if needsBody && item.mayNeedFullPayloadSearch {
                let payload: ClipPayload
                do { payload = try await payloadUnlocked(item.id) } catch { noteFailure(error, payloadID: item.id); throw error }
                try Task.checkCancellation()
                hydratedText = payload.searchableText
            }
            if let match = SearchEngine.rankItem(
                item,
                prepared: prepared,
                itemStacks: itemStacks,
                savedIDs: savedIDs,
                hydratedText: hydratedText
            ) {
                ranked.append(match)
            }
        }
        try Task.checkCancellation()
        return SearchEngine.sortRanked(ranked)
    }
    func exportRecovery(to directory: URL) async throws {
        await acquire(); defer { release() }; try await vault.exportEncryptedRecovery(to: directory)
    }
    func reset(pausingCapture: Bool = false, onBeforeCommit: (@Sendable () async -> Void)? = nil) async throws -> RepositorySnapshot {
        await acquire(); defer { release() }
        var preservedSettings = state.settings
        if pausingCapture {
            preservedSettings.capturePaused = true
            preservedSettings.pauseUntil = nil
        }
        do {
            try await vault.reset()
        } catch VaultError.partialReset {
            // At least one file was already deleted (or unlink succeeded and directory fsync failed).
            // Clear in-memory items so UI never continues displaying already-deleted stacks/clips.
            state = LibraryState(settings: preservedSettings)
            memoryPayloads.removeAll()
            failedPayloadIDs.removeAll()
            cleanupPending = false
            revision += 1
            writeAuthorization = .revoked
            let emptySnapshot = RepositorySnapshot(state: state, usage: 0, revision: revision)
            throw RepositoryTransitionError(snapshot: emptySnapshot, cause: VaultError.partialReset)
        }
        state = LibraryState(settings: preservedSettings)
        memoryPayloads.removeAll()
        failedPayloadIDs.removeAll()
        cleanupPending = false
        revision += 1
        // An explicit, confirmed reset leaves a verified-empty vault.
        hasLoaded = true; writeAuthorization = .granted
        let emptySnapshot = RepositorySnapshot(state: state, usage: 0, revision: revision)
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
