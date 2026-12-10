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
    /// A read or commit that shows the library can't be read (not a busy vault or a full one)
    /// revokes writes until a later load validates the library again.
    private func noteFailure(_ error: Error) {
        if error is KeychainVaultError { writeAuthorization = .revoked; return }
        guard let vaultError = error as? VaultError, ![.busy, .sizeLimit, .storageLimit, .garbageCollectionFailed].contains(vaultError) else { return }
        writeAuthorization = .revoked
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
    private func payloadUnlocked(_ id: UUID) async throws -> ClipPayload {
        if let payload = memoryPayloads[id] { return payload }
        return try JSONDecoder().decode(ClipPayload.self, from: await vault.readPayload(id: id))
    }
    func payload(_ id: UUID) async throws -> ClipPayload {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        await beforePayloadRead?(id)
        try Task.checkCancellation()
        let payload: ClipPayload
        do { payload = try await payloadUnlocked(id) } catch { noteFailure(error); throw error }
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
        do { payload = try await payloadUnlocked(id) } catch { noteFailure(error); throw error }
        try Task.checkCancellation()
        return payload
    }
    func load(now: Date) async throws -> RepositorySnapshot {
        await acquire(); defer { release() }
        let previousState = state
        let previousMemory = memoryPayloads
        do {
            guard let manifest = try await vault.loadManifest() else { hasLoaded = true; writeAuthorization = .granted; return .init(state: state, usage: 0, revision: revision) }
            var loaded = try JSONDecoder().decode(LibraryState.self, from: manifest)
            guard loaded.schemaVersion == LibraryState.currentSchemaVersion else { throw VaultError.unsupportedVersion }
            guard loaded.items.count <= 100_000, Set(loaded.items.map(\.id)).count == loaded.items.count,
                  Set(loaded.stacks.map(\.id)).count == loaded.stacks.count,
                  loaded.items.allSatisfy({ $0.payloadByteCount >= 0 && $0.payloadByteCount <= 20 * 1024 * 1024 }),
                  loaded.stacks.allSatisfy({ stack in Set(stack.memberships.map(\.itemID)).count == stack.memberships.count && stack.memberships.allSatisfy { member in loaded.items.contains { $0.id == member.itemID } } }),
                  loaded.hasValidWave1Metadata() else { throw VaultError.corruptData }
            let diskState = loaded
            // Reopening after a recoverable failure is not a new session. Keep RAM-only
            // entries whose payloads still exist in this process; a new repository has none.
            if hasLoaded, previousState.settings.retention == .ramOnly, loaded.settings.retention == .ramOnly {
                let diskIDs = Set(loaded.items.map(\.id))
                loaded.items += previousState.items.filter { !previousState.isSaved($0.id) && previousMemory[$0.id] != nil && !diskIDs.contains($0.id) }
                if let id = previousState.lastUserCopyID, loaded.items.contains(where: { $0.id == id }) { loaded.lastUserCopyID = id }
            }
            loaded.enforceRetention(now: now, endingSession: !hasLoaded && loaded.settings.retention == .ramOnly)
            state = diskState
            let snapshot: RepositorySnapshot
            // A pending cleanup is retried by committing the validated manifest again.
            if loaded != diskState || cleanupPending { snapshot = try await save(loaded, additions: [:]) }
            else {
                state = loaded
                let liveIDs = Set(loaded.items.map(\.id)); memoryPayloads = memoryPayloads.filter { liveIDs.contains($0.key) }
                revision += 1; snapshot = .init(state: loaded, usage: try await vault.usageBytes(), revision: revision)
            }
            hasLoaded = true; writeAuthorization = .granted
            return snapshot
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
    private func save(_ candidate: LibraryState, additions: [UUID: ClipPayload], isStillAuthorized: @Sendable () async -> Bool = { true }) async throws -> RepositorySnapshot {
        var candidate = candidate
        if candidate.settings.retention == .ramOnly { candidate.trimUnsavedRAM(budget: Self.ramBudget) }
        let persisted = candidate.persistentSnapshot()
        let priorIDs = Set(state.persistentSnapshot().items.map(\.id))
        var newPayloads: [UUID: Data] = [:]
        for item in persisted.items where !priorIDs.contains(item.id) {
            let payload: ClipPayload
            if let incoming = additions[item.id] { payload = incoming }
            else { payload = try await payloadUnlocked(item.id) }
            newPayloads[item.id] = try JSONEncoder().encode(payload)
        }
        var nextMemory = memoryPayloads
        let persistentIDs = Set(persisted.items.map(\.id))
        // Release of a final saved reference must move bytes into RAM before GC can unlink them.
        for item in candidate.items where priorIDs.contains(item.id) && !persistentIDs.contains(item.id) {
            nextMemory[item.id] = try await payloadUnlocked(item.id)
        }
        let manifestData = try JSONEncoder().encode(persisted)
        let priorPersisted = state.persistentSnapshot()
        if persisted.wave1MetadataBytes > priorPersisted.wave1MetadataBytes,
           persisted.wave1MetadataBytes > ClipboardAnnotationPolicy.maxAggregateMetadataUTF8Bytes {
            throw LibraryError.manifestTooLarge
        }
        guard manifestData.count <= vaultLimits.manifestBytes else {
            throw LibraryError.manifestTooLarge
        }
        var warning = false
        do { try await vault.commit(manifest: manifestData, newPayloads: newPayloads, retaining: Set(persisted.items.map(\.id)), isStillAuthorized: isStillAuthorized) }
        catch VaultError.garbageCollectionFailed { warning = true }
        catch { noteFailure(error); throw error }
        cleanupPending = warning
        // Publish only once the manifest commit succeeded (including an explicit GC warning).
        for (id, payload) in additions where !persisted.items.contains(where: { $0.id == id }) { nextMemory[id] = payload }
        let memoryIDs = Set(candidate.items.filter { !persistentIDs.contains($0.id) }.map(\.id))
        nextMemory = nextMemory.filter { memoryIDs.contains($0.key) }
        state = candidate; memoryPayloads = nextMemory; hasLoaded = true; revision += 1
        return .init(state: state, usage: (try? await vault.usageBytes()) ?? 0, warning: warning, revision: revision)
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
    func pinAndLoadPayload(_ id: UUID, now: Date, isStillAuthorized: @Sendable () async -> Bool = { true }) async throws -> PinAndLoadResult {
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
        try candidate.setPinned(id, true, now: now)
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
        let text = payload.plainText ?? payload.fileReferences.map(\.displayName).joined(separator: ", ")
        let image = kind == .image ? payload.representations.first { ["public.png", "public.tiff", "public.jpeg"].contains($0.type) } : nil
        let preview = image.map { CapturePolicy().imageDescriptor($0.data, type: $0.type) ?? "Image" } ?? text
        let item = ClipboardItem(copiedAt: now, source: source, kind: kind, textPreview: preview, searchText: text, payloadByteCount: encoded.count, fingerprint: payload.fingerprint)
        var candidate = state
        let ingestion = try candidate.ingest(item, now: now, sessionRetainedIDs: sessionIDs)
        if candidate.settings.retention == .ramOnly {
            let unsaved = candidate.items.filter { !candidate.isSaved($0.id) }
            var bytes = unsaved.reduce(0) { $0 + $1.payloadByteCount }
            for old in unsaved.sorted(by: { $0.copiedAt < $1.copiedAt }) where bytes > Self.ramBudget {
                guard !sessionIDs.contains(old.id) else { continue }
                candidate.deleteEverywhere(old.id); bytes -= old.payloadByteCount
            }
            guard bytes <= Self.ramBudget else { throw LibraryError.savedStorageFull }
            // No persistence operation is needed for RAM-only ingestion when saved metadata is unchanged.
            if candidate.persistentSnapshot() == state.persistentSnapshot() {
                guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
                if candidate.items.contains(where: { $0.id == item.id }) { memoryPayloads[item.id] = payload }
                let keep = Set(candidate.items.map(\.id)); memoryPayloads = memoryPayloads.filter { keep.contains($0.key) }
                state = candidate; hasLoaded = true; revision += 1; return .init(state: state, usage: try await vault.usageBytes(), revision: revision)
            }
        }
        // Fit the encoded manifest within `vaultLimits.manifestBytes` purely in memory before
        // committing anything to disk, so an unaccommodatable capture never erases recent history.
        // Order eligible victims once, fast-fail if evicting all still exceeds the budget, and
        // binary-search the minimal fitting prefix in O(log k) encodes instead of O(k).
        if try JSONEncoder().encode(candidate.persistentSnapshot()).count > vaultLimits.manifestBytes {
            var savedIDs = Set(candidate.items.lazy.filter(\.isPinned).map(\.id))
            for stack in candidate.stacks {
                for membership in stack.memberships {
                    savedIDs.insert(membership.itemID)
                }
            }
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
                // Eligible victims are guaranteed not to belong to any stack (`!savedIDs.contains(id)`),
                // so removing them is a single O(n) pass over `items` plus updating `lastUserCopyID`.
                probe.items.removeAll { evicted.contains($0.id) }
                if let last = probe.lastUserCopyID, evicted.contains(last) {
                    probe.lastUserCopyID = nil
                }
                return probe
            }

            guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
            let allEvicted = stateWithoutPrefix(eligibleVictims.count)
            guard try JSONEncoder().encode(allEvicted.persistentSnapshot()).count <= vaultLimits.manifestBytes else {
                throw LibraryError.manifestTooLarge
            }

            var low = 1
            var high = eligibleVictims.count
            while low < high {
                guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
                let mid = low + (high - low) / 2
                let probe = stateWithoutPrefix(mid)
                if try JSONEncoder().encode(probe.persistentSnapshot()).count <= vaultLimits.manifestBytes {
                    high = mid
                } else {
                    low = mid + 1
                }
            }
            let fitted = stateWithoutPrefix(low)
            guard try JSONEncoder().encode(fitted.persistentSnapshot()).count <= vaultLimits.manifestBytes else {
                throw LibraryError.manifestTooLarge
            }
            candidate = fitted
        }
        var committedEviction: RepositorySnapshot?
        do {
            while true {
                guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
                do { return try await save(candidate, additions: [item.id: payload], isStillAuthorized: isStillAuthorized) }
                catch VaultError.storageLimit {
                    // Payload accounting omits metadata, envelopes and transaction reserves.
                    // Free only eligible persisted recent data. A committed eviction is
                    // necessary: staging a replacement cannot spend space not yet reclaimed.
                    let persistentIDs = Set(state.persistentSnapshot().items.map(\.id))
                    let candidateIDs = Set(candidate.items.map(\.id))
                    guard let victim = state.items.filter({
                        ($0.isRecent || !candidateIDs.contains($0.id)) && persistentIDs.contains($0.id) && !state.isSaved($0.id)
                        && !sessionIDs.contains($0.id) && $0.id != ingestion.itemID
                    }).min(by: { $0.copiedAt < $1.copiedAt }) else { throw VaultError.storageLimit }
                    guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
                    var eviction = state; eviction.deleteEverywhere(victim.id)
                    let snapshot = try await save(eviction, additions: [:], isStillAuthorized: isStillAuthorized)
                    committedEviction = snapshot
                    candidate.deleteEverywhere(victim.id)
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
    func search(_ query: String) async throws -> [ClipboardItem] {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        var matches = state.search(query)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, ClipboardAnnotationPolicy.exactTagQuery(from: trimmed) == nil else { return matches }
        var ids = Set(matches.map(\.id))
        for item in state.items where item.searchText.count >= 16_384 && !ids.contains(item.id) {
            try Task.checkCancellation()
            let payload: ClipPayload
            do { payload = try await payloadUnlocked(item.id) } catch { noteFailure(error); throw error }
            try Task.checkCancellation()
            if let text = payload.plainText, text.localizedCaseInsensitiveContains(trimmed) { matches.append(item); ids.insert(item.id) }
        }
        try Task.checkCancellation()
        return matches.sorted { $0.copiedAt > $1.copiedAt }
    }
    func exportRecovery(to directory: URL) async throws {
        await acquire(); defer { release() }; try await vault.exportEncryptedRecovery(to: directory)
    }
    func reset() async throws -> RepositorySnapshot {
        await acquire(); defer { release() }
        try await vault.reset(); state = LibraryState(settings: state.settings); memoryPayloads.removeAll(); revision += 1
        // An explicit, confirmed reset leaves a verified-empty vault.
        hasLoaded = true; writeAuthorization = .granted
        return .init(state: state, usage: 0, revision: revision)
    }
}
