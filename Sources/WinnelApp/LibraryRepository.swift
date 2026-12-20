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
    let text: String?
    let status: OCRStatus
}
struct OCRBatchResult: Sendable {
    let snapshot: RepositorySnapshot
    let persistedIDs: Set<UUID>
    let sessionOnlyIDs: Set<UUID>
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
            // Sanitize stored `explicitURL` hints and Wave 2 optional rules/collections/OCR state
            // in memory before structural validation so tightened rules in point releases never
            // drop the user into `.unreadable` recovery.
            for index in loaded.items.indices {
                loaded.items[index].explicitURL = ClipboardItem.normalizedStoredExplicitURL(loaded.items[index].explicitURL)
            }
            loaded.sanitizeWave2LoadState()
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
                } catch let capacityError where (capacityError as? VaultError) == .storageLimit || (capacityError as? LibraryError) == .manifestTooLarge {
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
                    throw RepositoryTransitionError(snapshot: authoritative, cause: capacityError)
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
    /// Encodes `candidate.persistentSnapshot()` within `maxBytes`, shedding minimal oldest-first
    /// disposable persisted OCR in a loop before trying eligible `WNLM\x03` framing (when no v4-only
    /// fields are present) so shrinking edits and deletions never fail unnecessarily at the manifest ceiling.
    private func encodeManifestFitting(_ candidate: inout LibraryState, maxBytes: Int) throws -> Data {
        candidate.prepareForV2Persistence()
        var data = try ManifestCodec.encode(candidate.persistentSnapshot())
        while data.count > maxBytes {
            guard candidate.persistentSnapshot().ocrMetadataBytes > 0 else { break }
            let overflow = data.count - maxBytes
            let freed = candidate.shedDisposableOCR(targetBytesToFree: max(1, overflow))
            guard freed > 0 else { break }
            data = try ManifestCodec.encode(candidate.persistentSnapshot())
        }
        if data.count > maxBytes && !candidate.persistentSnapshot().hasWave2PersistentFields {
            var v3Snap = candidate.persistentSnapshot()
            v3Snap.schemaVersion = 2
            let v3Data = try ManifestCodec.encode(v3Snap, formatVersion: ManifestCodec.binaryFormatVersionV3)
            if v3Data.count <= maxBytes {
                candidate.schemaVersion = 2
                data = v3Data
            }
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

    /// Iteratively sheds minimal oldest-first disposable persisted OCR (and tries eligible `WNLM\x03`
    /// framing if smaller and no Wave 2 persistent fields exist) until `candidate` fits both physical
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

        while !commitFitsDisk(
            persisted: persisted,
            manifestRaw: data.count,
            addedPayloadDiskBytesByID: addedPayloadDiskBytesByID,
            diskAccounting: diskAccounting
        ) {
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
            persisted = probe.persistentSnapshot()
            data = try ManifestCodec.encode(persisted)
        }

        var fits = commitFitsDisk(
            persisted: persisted,
            manifestRaw: data.count,
            addedPayloadDiskBytesByID: addedPayloadDiskBytesByID,
            diskAccounting: diskAccounting
        )
        if !fits && !persisted.hasWave2PersistentFields {
            var v3Snap = persisted
            v3Snap.schemaVersion = 2
            let v3Data = try ManifestCodec.encode(v3Snap, formatVersion: ManifestCodec.binaryFormatVersionV3)
            if v3Data.count < data.count {
                probe.schemaVersion = 2
                data = v3Data
                fits = commitFitsDisk(
                    persisted: v3Snap,
                    manifestRaw: data.count,
                    addedPayloadDiskBytesByID: addedPayloadDiskBytesByID,
                    diskAccounting: diskAccounting
                )
            }
        }
        candidate = probe
        return (fits, data)
    }

    /// Plans a minimal two-stage commit (Stage 1: intermediate state `step1Base` with zero new
    /// payloads; Stage 2: final state `step2Base` with `addedPayloadDiskBytesByID` and `freedVictimBytes`
    /// reclaimed after Stage 1). Sheds ONLY the exact shortfall of disposable persisted OCR required
    /// for each stage to fit and evaluates `WNLM\x04` first with eligible `WNLM\x03` fallback per stage.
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

        // Last resort for Stage 1 when Stage 2 still misses by <= 8 framing bytes: try eligible v3 on Stage 1.
        if !stage2.fits && step1.schemaVersion > 2 && !step1.persistentSnapshot().hasWave2PersistentFields {
            var v3Step1 = step1
            var v3Snap = v3Step1.persistentSnapshot()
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
        // Single irreversible schema upgrade rule: ordinary persistent commits write schemaVersion 3
        // (`WNLM\x04`), while callers that already selected a shrinking `WNLM\x03` fallback preserve
        // their matching `schemaVersion = 2`.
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
            let format: UInt8 = persisted.schemaVersion == 2 ? ManifestCodec.binaryFormatVersionV3 : ManifestCodec.binaryFormatVersion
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
                guard !newPayloads.isEmpty && (state.persistentSnapshot().ocrMetadataBytes > 0 || !state.persistentSnapshot().hasWave2PersistentFields) else {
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
                var step1Usage: Int?
                do {
                    step1Usage = try await vault.commit(
                        manifest: plan.step1Manifest,
                        newPayloads: [:],
                        retaining: Set(plan.step1State.persistentSnapshot().items.map(\.id)),
                        allowInteractiveKey: allowInteractiveKey,
                        isStillAuthorized: isStillAuthorized
                    )
                } catch VaultError.garbageCollectionFailed {
                    step1Warning = true
                } catch {
                    noteFailure(error)
                    throw error
                }
                state = plan.step1State
                cleanupPending = step1Warning
                hasLoaded = true
                revision += 1
                let resolvedStep1Usage: Int
                if let step1Usage { resolvedStep1Usage = step1Usage } else { resolvedStep1Usage = (try? await vault.usageBytes()) ?? 0 }
                let step1Snap = RepositorySnapshot(state: state, usage: resolvedStep1Usage, warning: step1Warning, revision: revision)
                // Never claim the intended Step 2 edit/insertion succeeded when Step 1 GC failed!
                if step1Warning {
                    throw RepositoryTransitionError(snapshot: step1Snap, cause: VaultError.garbageCollectionFailed, incompleteOperation: true)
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
        } catch VaultError.garbageCollectionFailed { warning = true }
        catch {
            noteFailure(error)
            throw error
        }
        cleanupPending = warning
        let committedPersisted = candidate.persistentSnapshot()
        let committedPersistentIDs = Set(committedPersisted.items.map(\.id))
        // Publish only once the manifest commit succeeded (including an explicit GC warning).
        for (id, payload) in additions where !committedPersistentIDs.contains(id) { nextMemory[id] = payload }
        let memoryIDs = Set(candidate.items.filter { !committedPersistentIDs.contains($0.id) }.map(\.id))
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
        // Encode the binary manifest ONCE (shedding disposable persisted OCR oldest-first and
        // falling back to `WNLM\x03` if eligible before evicting ANY user history).
        var candidateManifestData = try encodeManifestFitting(&candidate, maxBytes: vaultLimits.manifestBytes)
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
                    let addedPayloadDiskBytes = (ingestion.inserted && diskAccounting.payloadSizes[ingestion.itemID] == nil) ? (encoded.count + overhead) : 0
                    let addedDiskMap: [UUID: Int] = addedPayloadDiskBytes > 0 ? [ingestion.itemID: addedPayloadDiskBytes] : [:]

                    // Step 1 (0 victims, 1 commit): shed minimal disposable persisted OCR from `candidate`
                    // BEFORE considering any history eviction.
                    if !didAttemptOneStepOCRShed && (candidate.persistentSnapshot().ocrMetadataBytes > 0 || !candidate.persistentSnapshot().hasWave2PersistentFields) {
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
                    let eligibleVictims = state.items.filter {
                        ($0.isRecent || !candidateIDs.contains($0.id)) && persistentIDs.contains($0.id) && !savedInState.contains($0.id)
                        && !sessionIDs.contains($0.id) && $0.id != ingestion.itemID
                    }.sorted { lhs, rhs in
                        if lhs.copiedAt != rhs.copiedAt { return lhs.copiedAt < rhs.copiedAt }
                        return lhs.id.uuidString < rhs.id.uuidString
                    }
                    let canTryZeroVictimCompaction = !didAttemptZeroVictimCompaction
                        && (state.schemaVersion < LibraryState.currentSchemaVersion || state.persistentSnapshot().ocrMetadataBytes > 0)
                    guard canTryZeroVictimCompaction || !eligibleVictims.isEmpty else { throw VaultError.storageLimit }

                    var prefixFreedBytes = [Int](repeating: 0, count: eligibleVictims.count + 1)
                    for i in 0..<eligibleVictims.count {
                        prefixFreedBytes[i + 1] = prefixFreedBytes[i] + (diskAccounting.payloadSizes[eligibleVictims[i].id] ?? 0)
                    }

                    // Exact two-step commit preflight matching `EncryptedVault.commit` and `ManifestCodec.encode`:
                    // sheds only the minimal disposable OCR shortfall per stage, prefers `WNLM\x04`,
                    // and evaluates eligible `WNLM\x03` fallback independently per stage.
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
                                throw RepositoryTransitionError(snapshot: snapshot, cause: VaultError.garbageCollectionFailed, incompleteOperation: true)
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
                    // A manifest committed but GC failed: surface as a transition error so the caller
                    // adopts the committed eviction snapshot and NEVER claims the incoming capture saved.
                    if snapshot.warning {
                        throw RepositoryTransitionError(snapshot: snapshot, cause: VaultError.garbageCollectionFailed, incompleteOperation: true)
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
        return .init(state: state, usage: usage, warning: cleanupPending, revision: revision)
    }

    /// Reads raw image bytes for a single live image item matching `expectedFingerprint`, then
    /// immediately releases the FIFO so `VNRecognizeTextRequest` never blocks captures or copies.
    func imageDataForOCR(_ id: UUID, expectedFingerprint: String) async throws -> Data? {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        guard writeAuthorization == .granted,
              let item = state.items.first(where: { $0.id == id }),
              item.fingerprint == expectedFingerprint,
              item.canRunOCR else {
            return nil
        }
        await beforePayloadRead?(id)
        try Task.checkCancellation()
        guard writeAuthorization == .granted,
              let refreshed = state.items.first(where: { $0.id == id }),
              refreshed.fingerprint == expectedFingerprint,
              refreshed.canRunOCR else {
            return nil
        }
        let payload = try await payloadUnlocked(id)
        try Task.checkCancellation()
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
        for update in updates {
            guard let live = candidate.items.first(where: { $0.id == update.itemID }),
                  live.fingerprint == update.fingerprint,
                  live.canRunOCR else {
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

        if !persistedIDs.isEmpty {
            try await authorizeWrite()
            let snapshot = try await save(
                workingPersistent,
                additions: [:],
                preencodedManifest: acceptedManifestData,
                isStillAuthorized: isStillAuthorized
            )
            return OCRBatchResult(
                snapshot: snapshot,
                persistedIDs: persistedIDs.union(alreadyPersistedIDs),
                sessionOnlyIDs: sessionOnlyIDs
            )
        }
        if !alreadyPersistedIDs.isEmpty || !sessionOnlyIDs.isEmpty {
            let usage = (try? await vault.usageBytes()) ?? 0
            // Revalidate authorization AFTER `vault.usageBytes()` suspension so a lock/delete/reset
            // during disk accounting never returns stale session-only OCR to an obsolete worker.
            guard writeAuthorization == .granted, await isStillAuthorized(), !Task.isCancelled else { return nil }
            return OCRBatchResult(
                snapshot: .init(state: state, usage: usage, warning: cleanupPending, revision: revision),
                persistedIDs: alreadyPersistedIDs,
                sessionOnlyIDs: sessionOnlyIDs
            )
        }
        return nil
    }

    /// Dedicated non-capture insert for explicit app-created clips (such as OCR "Save Extracted
    /// Text as Clip"). NEVER updates `lastUserCopyID` and NEVER deduplicates against user copies.
    func insertExplicit(
        _ payload: ClipPayload,
        source: SourceApplication = .init(bundleIdentifier: "org.madeordinary.winnel", name: "Winnel", confidence: .established),
        intoStackID: UUID? = nil,
        requiringLiveSource: (id: UUID, fingerprint: String)? = nil,
        now: Date,
        sessionIDs: Set<UUID> = [],
        isStillAuthorized: @Sendable () async -> Bool = { true }
    ) async throws -> (snapshot: RepositorySnapshot, itemID: UUID) {
        await acquire(); defer { release() }
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        try await authorizeWrite()
        if let requiredSource = requiringLiveSource {
            guard let live = state.items.first(where: { $0.id == requiredSource.id }),
                  live.fingerprint == requiredSource.fingerprint,
                  live.canRunOCR else {
                throw LibraryError.missingItem
            }
        }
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
            let unsaved = candidate.items.filter { !saved.contains($0.id) }
            var bytes = unsaved.reduce(0) { $0 + $1.payloadByteCount }
            var evictedRAM = Set<UUID>()
            for old in unsaved.sorted(by: { $0.copiedAt < $1.copiedAt }) where bytes > Self.ramBudget {
                guard !sessionIDs.contains(old.id), old.id != insertion.itemID else { continue }
                evictedRAM.insert(old.id); bytes -= old.payloadByteCount
            }
            candidate.deleteItems(evictedRAM)
            guard bytes <= Self.ramBudget else { throw LibraryError.savedStorageFull }
            if candidate.persistentSnapshot() == state.persistentSnapshot() {
                guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
                if candidate.items.contains(where: { $0.id == insertion.itemID }) {
                    memoryPayloads[insertion.itemID] = payload
                }
                let keep = Set(candidate.items.map(\.id))
                memoryPayloads = memoryPayloads.filter { keep.contains($0.key) }
                state = candidate; hasLoaded = true; revision += 1
                return (.init(state: state, usage: try await vault.usageBytes(), revision: revision), insertion.itemID)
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
            isStillAuthorized: isStillAuthorized
        )
        return (snapshot, insertion.itemID)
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
    func reset(
        pausingCapture: Bool = false,
        isStillAuthorized: @Sendable () async -> Bool = { true },
        onBeforeCommit: (@Sendable () async -> Void)? = nil
    ) async throws -> RepositorySnapshot {
        await acquire(); defer { release() }
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        var preservedSettings = state.settings
        // Delete All Data explicitly promises to erase user-authored custom privacy ignore rules.
        preservedSettings.customIgnoreRules = nil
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
