import AppKit
import Combine
import CryptoKit
import ImageIO
import ServiceManagement
import WinnelCore
import WinnelPlatform
import WinnelStorage

/// Atomic, acknowledged per-vault journal recording ONLY unresolved automation capability opt-out
/// names (`"control"`, `"write"`, `"clipboard"`, `"read"`) whenever an opt-out settings write is
/// canceled by Library Lock, sleep, or storage failure before committing to the encrypted manifest.
///
/// Stored as a sibling hidden file next to the vault directory (never inside the sealed vault
/// directory) with mode `0600`, `O_NOFOLLOW`, `fsync` + `F_FULLFSYNC`, atomic POSIX `rename`,
/// and parent directory `fsync`. Contains zero user content, clipboard data, or vault paths.
/// Unreadable or corrupted journal state fails closed across all four automation capabilities.
enum AutomationRevocationJournal {
    static let control = "control"
    static let write = "write"
    static let clipboard = "clipboard"
    static let read = "read"
    static let allCapabilities: Set<String> = [control, write, clipboard, read]
    private static let maxJournalBytes = 4_096

    enum LoadResult: Equatable, Sendable {
        case loaded(Set<String>)
        case failed
    }

    enum PersistenceOutcome: Equatable, Sendable {
        case succeeded
        /// Failed strictly before mutating the destination journal path (`unlink`/`rename` did not run).
        case failedBeforeMutation
        /// Mutated the destination journal path (`unlink`/`rename` succeeded or file already absent)
        /// but parent-directory `fsync` failed, so durability of any prior journal entry is no longer guaranteed.
        case failedAfterMutation
    }

    private final class HookBox: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable (_ tmpURL: URL, _ finalURL: URL, _ capabilities: Set<String>) -> Bool)?
        var value: (@Sendable (_ tmpURL: URL, _ finalURL: URL, _ capabilities: Set<String>) -> Bool)? {
            get { lock.withLock { handler } }
            set { lock.withLock { handler = newValue } }
        }
    }
    private final class DirSyncHookBox: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable (_ finalURL: URL) -> Bool)?
        var value: (@Sendable (_ finalURL: URL) -> Bool)? {
            get { lock.withLock { handler } }
            set { lock.withLock { handler = newValue } }
        }
    }
    private static let testHookBox = HookBox()
    private static let testDirSyncHookBox = DirSyncHookBox()
    private static let testUnlinkHookBox = DirSyncHookBox()
    /// Optional thread-safe test seam invoked after `tmpURL` is flushed and before atomic `rename` to `finalURL`.
    /// Returning `false` simulates an interrupted or failed persistence write without committing `rename`.
    static var testBeforeRenameHook: (@Sendable (_ tmpURL: URL, _ finalURL: URL, _ capabilities: Set<String>) -> Bool)? {
        get { testHookBox.value }
        set { testHookBox.value = newValue }
    }
    /// Optional thread-safe test seam invoked immediately before `unlink` removes an emptied journal file.
    /// Returning `false` simulates a pre-mutation removal failure (leaving the journal file on disk).
    static var testBeforeUnlinkHook: (@Sendable (_ finalURL: URL) -> Bool)? {
        get { testUnlinkHookBox.value }
        set { testUnlinkHookBox.value = newValue }
    }
    /// Optional thread-safe test seam invoked during parent-directory `fsync` (after `unlink`/`rename`).
    /// Returning `false` simulates a post-mutation directory synchronization failure.
    static var testSyncParentDirectoryHook: (@Sendable (_ finalURL: URL) -> Bool)? {
        get { testDirSyncHookBox.value }
        set { testDirSyncHookBox.value = newValue }
    }

    static func journalURL(for directory: URL) -> URL {
        let standardized = directory.standardizedFileURL
        let parent = standardized.deletingLastPathComponent()
        let vaultName = standardized.lastPathComponent
        return parent.appendingPathComponent(".\(vaultName).automation-revocations.json", isDirectory: false)
    }

    private static func syncParentDirectory(of fileURL: URL) -> Bool {
        if let hook = testSyncParentDirectoryHook, !hook(fileURL) {
            return false
        }
        let parentPath = fileURL.deletingLastPathComponent().path
        let dirFD = Darwin.open(parentPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dirFD >= 0 else { return false }
        defer { Darwin.close(dirFD) }
        return Darwin.fsync(dirFD) == 0
    }

    static func load(for directory: URL?) -> LoadResult {
        guard let directory else { return .loaded([]) }
        let url = journalURL(for: directory)
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            return errno == ENOENT ? .loaded([]) : .failed
        }
        defer { Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              st.st_size <= maxJournalBytes else {
            return .failed
        }
        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var buffer = [UInt8](repeating: 0, count: 512)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                return .failed
            }
            if n == 0 { break }
            if data.count + n > maxJournalBytes { return .failed }
            data.append(contentsOf: buffer[0..<n])
        }
        guard let decoded = try? JSONDecoder().decode([String].self, from: data) else {
            return .failed
        }
        let set = Set(decoded)
        guard set.isSubset(of: allCapabilities) else {
            return .failed
        }
        return .loaded(set)
    }

    private static func persistOutcome(_ capabilities: Set<String>, for directory: URL) -> PersistenceOutcome {
        let finalURL = journalURL(for: directory)
        if capabilities.isEmpty {
            if let hook = testBeforeUnlinkHook, !hook(finalURL) {
                return .failedBeforeMutation
            }
            if Darwin.unlink(finalURL.path) != 0 && errno != ENOENT {
                return .failedBeforeMutation
            }
            return syncParentDirectory(of: finalURL) ? .succeeded : .failedAfterMutation
        }
        let sanitized = capabilities.intersection(allCapabilities)
        guard let data = try? JSONEncoder().encode(Array(sanitized).sorted()) else { return .failedBeforeMutation }
        let parent = finalURL.deletingLastPathComponent()
        let tmpURL = parent.appendingPathComponent(".\(directory.standardizedFileURL.lastPathComponent).automation-revocations.tmp.\(UUID().uuidString)", isDirectory: false)
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .failedBeforeMutation }
        var renamed = false
        defer {
            if !renamed { _ = Darwin.unlink(tmpURL.path) }
        }
        let writtenAndSynced: Bool = {
            defer { Darwin.close(fd) }
            let wrote = data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return data.isEmpty }
                var offset = 0
                while offset < data.count {
                    let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false }
                    offset += n
                }
                return true
            }
            guard wrote else { return false }
            return Darwin.fsync(fd) == 0 && Darwin.fcntl(fd, F_FULLFSYNC) == 0
        }()
        guard writtenAndSynced else { return .failedBeforeMutation }
        if let hook = testBeforeRenameHook, !hook(tmpURL, finalURL, sanitized) {
            return .failedBeforeMutation
        }
        guard Darwin.rename(tmpURL.path, finalURL.path) == 0 else { return .failedBeforeMutation }
        renamed = true
        return syncParentDirectory(of: finalURL) ? .succeeded : .failedAfterMutation
    }

    @discardableResult
    static func add(_ capabilities: [String], for directory: URL?) -> Bool {
        guard let directory, !capabilities.isEmpty else { return true }
        let existing: Set<String>
        switch load(for: directory) {
        case .loaded(let set): existing = set
        case .failed:
            // Conservative fail-closed merge: never drop an unreadable prior opt-out.
            existing = allCapabilities
        }
        let next = existing.union(capabilities).intersection(allCapabilities)
        return persistOutcome(next, for: directory) == .succeeded
    }

    @discardableResult
    static func removeWithOutcome(
        _ capabilities: [String],
        for directory: URL?,
        requireSyncWhenAbsent: Bool = true
    ) -> PersistenceOutcome {
        guard let directory, !capabilities.isEmpty else { return .succeeded }
        guard case .loaded(var current) = load(for: directory) else {
            // Never silently clear an unreadable/corrupted journal via partial removal.
            return .failedBeforeMutation
        }
        let hadTarget = capabilities.contains(where: { current.contains($0) })
        for cap in capabilities { current.remove(cap) }
        if !hadTarget {
            guard requireSyncWhenAbsent else { return .succeeded }
            // Require successful parent-directory synchronization before accepting an already-empty
            // or already-updated journal as reconciled (for example after an earlier post-unlink or
            // post-rename directory fsync failure).
            return syncParentDirectory(of: journalURL(for: directory)) ? .succeeded : .failedAfterMutation
        }
        return persistOutcome(current, for: directory)
    }

    @discardableResult
    static func remove(_ capabilities: [String], for directory: URL?, requireSyncWhenAbsent: Bool = false) -> Bool {
        removeWithOutcome(capabilities, for: directory, requireSyncWhenAbsent: requireSyncWhenAbsent) == .succeeded
    }

    static func syncDirectory(for directory: URL?) -> Bool {
        guard let directory else { return true }
        return syncParentDirectory(of: journalURL(for: directory))
    }

    @discardableResult
    static func clear(for directory: URL?) -> Bool {
        guard let directory else { return true }
        return persistOutcome([], for: directory) == .succeeded
    }
}

enum LibraryScope: Hashable { case recent, pinned, all, snippets, stack(UUID), smartCollection(UUID) }
/// Central access-state machine for Full Library Lock, strictly independent of `lifecycleSuspended`
/// so wake notifications or clicks on Winnel controls can never bypass Touch ID / password unlock.
enum AccessState: Equatable, Sendable {
    case starting
    case locked
    case authenticating
    case unlocked
    case suspended
    case unreadableRecovery
}
/// Precomputed validated link action for the preview panel so SwiftUI body avoids parsing full URLs.
enum PreviewLinkAction: Equatable, Sendable { case browser, mail }
/// Why capture stopped. Only an unreadable library, newer schema version or partial reset locks
/// settings and library edits; a full or partly cleaned-up library stays readable so space can be freed.
enum RecoveryKind: Equatable { case unreadable, unsupportedVersion, storageFull, cleanupFailed, actionFailed, partialReset }

/// Frozen `(id, copiedAt, occurrenceRevision)` candidate snapshot for timed Clear Recent (15m / 1h)
/// so simulation and execution agree even if a new copy or same-second re-copy arrives while open.
struct ClearRecentWindow: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let approvedOccurrences: Set<ItemOccurrence>
}

/// Interactive `{{prompt:Name}}` fill-in request scoped to the surface and lifecycle generation
/// that triggered snippet copy, ensuring single-consumer request ownership.
struct SnippetPromptRequest: Identifiable, Equatable {
    enum Surface: Equatable { case palette, library }
    let id = UUID()
    let snippet: SavedSnippet
    let promptNames: [String]
    let surface: Surface
    let dismissPalette: Bool
    let editorGeneration: Int
}

/// Snapshot of the exact occurrence, pin status, and affected stack IDs reviewed by the user
/// before confirming Copy & Delete on a saved item.
struct SavedDeletionApproval: Identifiable, Equatable, Sendable {
    let id: UUID
    let occurrence: ItemOccurrence
    let wasPinned: Bool
    let affectedStackIDs: Set<UUID>
    let affectedStackNames: [String]
}

private enum ShortcutSettingsError: Error, Equatable {
    case duplicatePair
}

private enum SettingsValidationError: Error, Equatable {
    case customRuleLimitExceeded
    case autoStackRuleLimitExceeded
    case secretPresetLimitExceeded
    case collectionLimitExceeded
    case metadataLimitExceeded
    case missingAutoStackTarget
}

private struct AutomationAffirmationIntents {
    var control = false
    var write = false
    var clipboard = false
    var read = false
}

/// Captures the full line-preserving explicit OCR result for an image clip so "Save as Clip"
/// preserves line breaks and communicates truncation accurately instead of re-saving the 4 KiB excerpt.
struct ExplicitOCRResult: Equatable, Sendable {
    let itemID: UUID
    let fingerprint: String
    let occurrence: ItemOccurrence
    let text: String
    let truncated: Bool
}

@MainActor final class AppModel: ObservableObject {
    @Published var state = LibraryState() {
        didSet {
            if !suppressIndexCacheRebuild {
                rebuildIndexCache()
                if !inApplySnapshot {
                    refreshSearch()
                    refreshLibrarySearch()
                }
            }
        }
    }
    private var suppressIndexCacheRebuild = false
    private var inApplySnapshot = false
    private(set) var indexCache = LibraryIndexCache()
    private var indexCacheGeneration = 0
    private let fullTextIndex: FullTextSearchIndex
    private let ocrCache = OCRCache()
    private let textRecognizer: any TextRecognizing
    private let deviceAuthenticator: any DeviceAuthenticating
    private let shouldDeferBackgroundOCR: () -> Bool
    private var paletteSearchWorkerID = UUID()
    private var librarySearchWorkerID = UUID()
    /// Oversized truncated items (> `maxSingleEntryBytes`) that cannot be pinned in LRU.
    private var oversizedTruncatedIDs: Set<UUID> = []
    /// Tracked background hydration task for short synthesized multi-flavor text clips (canceled on
    /// lock/sleep/recovery/shutdown so no queued read can repopulate the cleared vault key cache).
    private var synthesizedTextHydrationTask: Task<Void, Never>?
    private var attemptedSynthesizedDragOccurrences: Set<ItemOccurrence> = []
    /// Serialized background OCR task + manual OCR task sharing one concurrency lane,
    /// each guarded by a unique ownership ID so canceled workers never clear replacement handles.
    private var backgroundOCRTask: Task<Void, Never>?
    private var backgroundOCRWorkerID: UUID?
    private var backgroundOCRNeedsRescan = false
    private var manualOCRTask: Task<Void, Never>?
    private var manualOCRWorkerID: UUID?
    private var smartCollectionRefreshTask: Task<Void, Never>?
    private var smartCollectionWorkerID = UUID()
    private var smartCollectionResolvedGeneration = -1
    private var smartCollectionResolvedOCRRevision: UInt64 = 0
    private var idleLockTimer: Timer?
    private var lastUserActivityAt = Date()
    private var lastAppliedVaultLockEnabled = false
    private var lastAppliedVaultLockTimeoutMinutes = 15
    private var resetGeneration = 0
    private var recoveryGeneration = 0
    private var captureResumeGeneration = 0
    private var manualCaptureIntentGeneration: UInt64 = 0
    private var pendingCaptureStopCount = 0
    private static let vaultLockHintDefaultsKey = "org.madeordinary.winnel.vaultLockHint"
    /// Private unpublished authoritative settings used by capture, exclusions, secret rules, and
    /// retention even while the UI is redacted behind Full Library Lock.
    private var enforcementSettings = Settings()
    private var secretPolicyRevision: UInt64 = 0
    private var lastAppliedSecretPresetIDs: [String] = []
    private var lastAppliedCustomIgnoreRules: [ContentIgnoreRule] = []
    private var cachedSecretIgnoreConfig = SecretIgnoreConfiguration(revision: 0, presetIDs: [], customRules: [])
    private var authGeneration: UInt64 = 0
    private(set) var accessGeneration: UInt64 = 1
    @Published private(set) var accessState: AccessState = .starting
    @Published private(set) var isLibraryLocked = false
    @Published private(set) var ocrExtractingItemID: UUID?
    @Published private(set) var previewOCRText: String?
    @Published private(set) var explicitOCRResult: ExplicitOCRResult?
    @Published private(set) var paletteOCRMatchedIDs: Set<UUID> = []
    @Published private(set) var libraryOCRMatchedIDs: Set<UUID> = []
    @Published private(set) var smartCollectionCounts: [UUID: Int] = [:]
    private var smartCollectionItemIDsByID: [UUID: [UUID]] = [:]
    var onLockStateChanged: ((Bool) -> Void)?

    private func rebuildIndexCache() {
        indexCacheGeneration += 1
        indexCache = LibraryIndexCache.build(from: state, revision: appliedRevision)
        let cacheNow = nowProvider()
        let eligibleIDs = Set(state.items.filter { isOrdinarilyEligibleStrict($0, at: cacheNow, savedIDs: indexCache.savedIDs) }.map(\.id))
        fullTextIndex.prune(retaining: eligibleIDs)
        // Do not prune the content-free OCR attempt ledger against the empty redacted lock state;
        // plaintext OCR text is already wiped by `clearCachedTextOnly()`, and unlock prunes expired items.
        if !isLibraryLocked {
            let liveFingerprints = Dictionary(uniqueKeysWithValues: state.items.map { ($0.id, $0.fingerprint) })
            ocrCache.prune(retaining: liveFingerprints)
            for cachedID in Array(ocrCache.textByID.keys) where !eligibleIDs.contains(cachedID) {
                _ = ocrCache.removeCachedText(cachedID)
            }
        }
        oversizedTruncatedIDs.formIntersection(eligibleIDs)
        if !attemptedSynthesizedDragOccurrences.isEmpty {
            let liveOccurrences = Set(state.items.map(\.occurrenceToken))
            attemptedSynthesizedDragOccurrences.formIntersection(liveOccurrences)
        }
        syncLiveDragAccessGate()
    }

    private var shouldRedactPublishedState: Bool {
        isLibraryLocked || (shuttingDown && enforcementSettings.effectiveVaultLockEnabled)
    }

    /// Evaluates retention duration against committed retention AND any MORE restrictive pending
    /// retention — never trusting an uncommitted longer retention (e.g. 1h -> 7d) that could roll back.
    private func effectiveRetentionDurationForEligibility() -> TimeInterval? {
        if shouldRedactPublishedState {
            return enforcementSettings.retention.duration
        }
        guard let pending = pendingSettings?.retention else {
            return state.settings.retention.duration
        }
        let committed = lastCommittedSettings.retention
        let committedDur = committed.duration
        if pending == .ramOnly && committed != .ramOnly {
            return committedDur
        }
        switch (committedDur, pending.duration) {
        case let (c?, p?): return min(c, p)
        case let (c?, nil): return c
        case (nil, let p?): return p
        case (nil, nil): return nil
        }
    }

    /// Centralized ordinary eligibility check against committed retention (plus any stricter pending
    /// retention) using the model's controllable clock (`nowProvider`).
    func isOrdinarilyEligibleStrict(_ item: ClipboardItem, at now: Date? = nil, savedIDs cachedSavedIDs: Set<UUID>? = nil) -> Bool {
        let saved = cachedSavedIDs ?? indexCache.savedIDs
        if saved.contains(item.id) { return true }
        guard item.isRecent else { return false }
        let checkNow = now ?? nowProvider()
        if let duration = effectiveRetentionDurationForEligibility(),
           checkNow.timeIntervalSince(item.copiedAt) >= duration {
            return false
        }
        return true
    }

    /// Synchronizes thread-safe live occurrence & retention-deadline map into `WinnelItemDragID.AccessGate`
    /// so outstanding ordinary drag providers fail closed on expiry, deletion, mutation, lock, or suspension.
    private func syncLiveDragAccessGate() {
        guard !shouldRedactPublishedState, !shuttingDown, !lifecycleSuspended, !isHardRecovery, libraryReady else {
            WinnelItemDragID.AccessGate.shared.updateLiveItems([:])
            return
        }
        let checkNow = nowProvider()
        let saved = indexCache.savedIDs
        let duration = effectiveRetentionDurationForEligibility()
        var live: [UUID: (occurrence: ItemOccurrence, expiresAt: Date?)] = [:]
        live.reserveCapacity(state.items.count)
        for item in state.items where isOrdinarilyEligibleStrict(item, at: checkNow, savedIDs: saved) {
            let expiresAt: Date? = saved.contains(item.id) ? nil : duration.map { item.copiedAt.addingTimeInterval($0) }
            live[item.id] = (occurrence: item.occurrenceToken, expiresAt: expiresAt)
        }
        WinnelItemDragID.AccessGate.shared.updateLiveItems(live)
    }

    /// Centralized drag-gate transition: bumps `accessGeneration` (unless disabled), sets the
    /// unlocked/locked flag, and rebuilds the live-item occurrence/expiry map immediately so
    /// unchanged snapshots (such as a no-op wake) can never leave `AccessGate` without live entries.
    private func reopenDragAccessGate(bumpingGeneration: Bool = true) {
        if bumpingGeneration {
            accessGeneration &+= 1
        }
        let canAuthorize = !shouldRedactPublishedState && !shuttingDown && !lifecycleSuspended && !isHardRecovery && libraryReady
        if canAuthorize {
            WinnelItemDragID.AccessGate.shared.update(unlocked: true, generation: accessGeneration)
            syncLiveDragAccessGate()
            if bumpingGeneration && smartCollectionRefreshTask != nil && !editsLocked {
                refreshSmartCollections()
            }
        } else {
            WinnelItemDragID.AccessGate.shared.update(unlocked: false, generation: accessGeneration)
        }
    }

    private func updateSettingsOnly(_ settings: Settings) {
        suppressIndexCacheRebuild = true
        state.settings = shouldRedactPublishedState ? Self.redactedPresentationState(from: enforcementSettings).settings : settings
        suppressIndexCacheRebuild = false
        reconcileDropShelfEnablement()
        syncLiveDragAccessGate()
        if !shouldRedactPublishedState {
            let now = nowProvider()
            let saved = indexCache.savedIDs
            let eligibleNow = Set(state.items.filter { isOrdinarilyEligibleStrict($0, at: now, savedIDs: saved) }.map(\.id))
            if !dropShelf.isEmpty {
                let purged = dropShelf.purgeLibraryItems(
                    liveItemsByID: indexCache.itemsByID,
                    isEligible: { [self] item in
                        isOrdinarilyEligibleStrict(item, at: now, savedIDs: saved)
                    }
                )
                if purged > 0 {
                    dropShelfGeneration &+= 1
                }
            }
            pruneExpiredOrdinaryPresentationState(eligibleIDs: eligibleNow, liveStackIDs: Set(indexCache.stacksByID.keys))
        }
        syncDropShelfDragGate()
    }
    @Published var searchQuery = "" {
        didSet {
            guard searchQuery != oldValue else { return }
            recordUserActivity()
            reconcileVisibleSelection(allowedIDs: [], reset: true)
            clearDisplayedPaletteSnippets()
            if searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) != oldValue.trimmingCharacters(in: .whitespacesAndNewlines) {
                clearDisplayedPaletteItems()
            }
            autoSelectPending = true
            if libraryScope == .snippets {
                selectedSnippetID = visibleSnippets.first?.id
            }
            refreshSearch()
        }
    }
    @Published var libraryScope: LibraryScope = .recent {
        didSet {
            if libraryScope != oldValue {
                clearDisplayedPaletteSnippets()
                if libraryScope == .snippets {
                    reconcileVisibleSelection(allowedIDs: [], reset: true)
                    searchTask?.cancel()
                    searchTask = nil
                    paletteSearchWorkerID = UUID()
                    searchResults = []
                    paletteSearchComplete = true
                    selectedSnippetID = visibleSnippets.first?.id
                } else {
                    selectedSnippetID = nil
                    if oldValue == .snippets {
                        cancelPendingClipboardAction()
                    }
                    reconcileVisibleSelection()
                    if oldValue == .snippets && !searchQuery.isEmpty {
                        refreshSearch()
                    }
                }
            }
        }
    }
    /// True while the Library window is viewing Snippets so typing in Library search does not
    /// trigger unrelated clip payload decryption searches.
    @Published var libraryViewingSnippets = false {
        didSet {
            if libraryViewingSnippets != oldValue {
                if !libraryViewingSnippets {
                    librarySelectedSnippetID = nil
                    cancelPendingClipboardAction()
                }
                refreshLibrarySearch()
            }
        }
    }
    @Published var librarySelectedSnippetID: UUID? {
        didSet {
            if librarySelectedSnippetID != oldValue {
                cancelPendingClipboardAction()
            }
        }
    }
    /// Incremented whenever displayed Palette snippet snapshots are invalidated (e.g. storage
    /// recovery, scope/query change, dismissal) so SwiftUI re-publishes the rendered snapshot even
    /// when identical snippets reload under the same scope, query, and open count.
    @Published private(set) var displayedPaletteSnippetsRevision = 0
    /// Exact ordered snapshot of snippets and highlighted selection last displayed by `PaletteView`,
    /// binding Return and ⌘1–9 to what the user actually saw before any unrendered edit or deletion.
    private(set) var displayedPaletteSnippets: [SavedSnippet] = []
    private(set) var displayedPaletteSelectedSnippetID: UUID? = nil
    func recordDisplayedPaletteSnippets(_ snippets: [SavedSnippet], selectedID: UUID? = nil) {
        displayedPaletteSnippets = snippets
        displayedPaletteSelectedSnippetID = selectedID
    }
    func clearDisplayedPaletteSnippets() {
        displayedPaletteSnippets = []
        displayedPaletteSelectedSnippetID = nil
        displayedPaletteSnippetsRevision += 1
    }
    /// Synchronously revokes Library snippet/inspector state and any in-flight clipboard copy
    /// on native window close or view disappearance without waiting for SwiftUI callbacks.
    func handleLibraryWindowClosed() {
        libraryInspectedItemID = nil
        librarySelectedSnippetID = nil
        libraryViewingSnippets = false
        librarySearchQuery = ""
        if pendingSnippetPrompt?.surface == .library { pendingSnippetPrompt = nil }
        cancelPendingClipboardAction()
    }
    @Published var kindFilter: ClipKind? { didSet { if kindFilter != oldValue { reconcileVisibleSelection() } } }
    @Published var sourceAppFilter: String? { didSet { if sourceAppFilter != oldValue { reconcileVisibleSelection() } } }
    @Published var tagFilter: String? { didSet { if tagFilter != oldValue { reconcileVisibleSelection() } } }
    @Published var snippetFolderFilter: String? {
        didSet {
            if snippetFolderFilter != oldValue {
                clearDisplayedPaletteSnippets()
                if libraryScope == .snippets {
                    selectedSnippetID = visibleSnippets.first?.id
                }
            }
        }
    }
    @Published var librarySnippetFolderFilter: String?
    @Published var pendingSnippetPrompt: SnippetPromptRequest?
    @Published private(set) var ignoreNextCopyActive = false
    /// Published approval snapshot for the Palette view to show a dedicated Remove Last Capture
    /// confirmation when "Remove Last Capture" targets a saved (pinned or stacked) item.
    @Published var pendingRemoveLastCaptureApproval: SavedDeletionApproval?
    /// Tracks the most recently focused/navigated card ID for Shift-Arrow / Space multi-select and scroll sync.
    @Published private(set) var selectionCursorID: UUID?
    private static let ignoreNextCopyArmedStatus = String(localized: "Ignoring your next copy (for 60 seconds).", bundle: L10n.bundle)
    @Published var selectedSnippetID: UUID? {
        didSet {
            if selectedSnippetID != oldValue {
                cancelPendingClipboardAction()
            }
        }
    }
    @Published private(set) var lastCopiedSnippetID: UUID?
    /// Incremented whenever lifecycle suspension, reset, recovery, or shutdown invalidates open editor drafts.
    @Published private(set) var editorInvalidationGeneration = 0
    /// Controls on-demand preview inside the card-first palette; false avoids eager payload reads
    /// and file-availability probes while browsing cards.
    @Published var palettePreviewVisible = false {
        didSet {
            guard palettePreviewVisible != oldValue else { return }
            if palettePreviewVisible {
                if let first = selectedItems.first?.id, first != previewTargetID { loadPreview(first) }
            } else if libraryInspectedItemID == nil {
                clearPreviewState()
            }
        }
    }
    /// Tracks the specific item currently displayed in an open Library inspector, rather than a
    /// stale boolean, so closing or emptying the inspector stops eager preview loads immediately.
    @Published var libraryInspectedItemID: UUID? = nil {
        didSet {
            guard libraryInspectedItemID != oldValue else { return }
            if let id = libraryInspectedItemID {
                if id != previewTargetID { loadPreview(id) }
            } else if !palettePreviewVisible {
                clearPreviewState()
            }
        }
    }
    @Published private(set) var lastCopiedItemID: UUID?
    @Published private(set) var dropShelf = DropShelfState()
    @Published private(set) var dropShelfSaving = false
    @Published private(set) var isDropShelfLoading = false
    @Published private(set) var isStackDropLoading = false
    @Published private(set) var dropShelfFeedback: String?
    @Published private(set) var stackDropFeedback: String?
    /// Content-free indicator surfaced on locked surfaces / quit confirmation when an automation
    /// privacy opt-out could not yet be written to either the sibling journal or encrypted manifest.
    @Published private(set) var hasUnpersistedAutomationOptOut = false
    /// Authoritative single decision computed at the end of `shutdown()` (after any pre-alert lock
    /// retry) indicating whether termination requires explicit user confirmation vs already finalized.
    private(set) var shutdownNeedsQuitConfirmation = false
    private var settingStackDropFeedback = false
    private let dropShelfBatchLedger = BatchRAMByteLedger(maxBytes: DropShelfState.maxTotalSerializedBytes)
    private(set) var lastStackDropBatchLedgerForTesting: BatchRAMByteLedger?
    private(set) var dropShelfGeneration: UInt64 = 0
    private var dropShelfLoadTasks: [UUID: Task<Void, Never>] = [:]
    private var dropShelfPendingRequests: [UUID: [ExternalDropPayloadLoader.SynchronousDropRequest]] = [:]
    private var settlingDropShelfTasks: [UUID: Task<Void, Never>] = [:]
    private var stackDropLoadTasks: [UUID: Task<Void, Never>] = [:]
    private var stackDropPendingRequests: [UUID: [ExternalDropPayloadLoader.SynchronousDropRequest]] = [:]
    private var explicitStackDropCancelIDs: Set<UUID> = []
    private var stackDropInFlight = false
    private var lastDropShelfEnabled = true
    private var pendingUserDisableCaptureCount = 0
    private var automationPauseInFlight = false
    private var automationSearchInFlight = false
    private var automationSaveInFlight = false
    private var automationJournalUnreadable = false
    private var automationJournalFailedCapabilities: Set<String> = []
    private var automationJournalConfirmedCapabilities: Set<String> = []
    /// Capabilities loaded from an existing sibling opt-out journal on disk whose parent-directory
    /// `fsync` has NOT yet been positively confirmed in this process. Immediately effective as
    /// fail-closed revocations, but NOT treated as durably confirmed until `syncDirectory` succeeds.
    private var automationJournalHydratedUnconfirmedCapabilities: Set<String> = []
    /// Tracks automation capabilities whose OFF manifest rename is visible in VFS/memory while
    /// vault-directory `fsync` has not yet been confirmed durable (preventing premature journal
    /// removal or silent quit without confirmation).
    private var automationManifestDurabilityUnconfirmedCapabilities: Set<String> = []
    /// Committed repository revision at which each unconfirmed OFF manifest rename occurred;
    /// only a confirmed durable commit or explicit directory sync at `>= rev` may discharge it.
    private var unconfirmedManifestRevisionByCapability: [String: Int] = [:]
    /// True whenever the repository has reported an unsynchronized vault-directory manifest rename
    /// (`snapshot.manifestDirSyncPending` / `manifestDurabilityUnconfirmed`) that has not yet been
    /// positively confirmed by a later durable commit or explicit `confirmManifestDirectorySynced()`.
    private var vaultManifestDirSyncPending = false
    /// Highest repository revision for which vault-directory synchronization has been positively
    /// confirmed in this process.
    private var lastConfirmedVaultDirSyncRevision = -1
    /// Highest repository revision for which an unsynchronized vault-directory rename was observed.
    private var lastUnconfirmedVaultDirSyncRevision = -1
    /// True once vault-directory synchronization has been positively confirmed in this process
    /// (via a durable commit or explicit `confirmManifestDirectorySynced()`). Prevents fresh
    /// startup reconciliation from discarding a sibling opt-out journal before confirming directory durability.
    private var startupVaultDirSyncConfirmed = false
    /// Protective pause restoration obligation retained whenever a post-commit automation Resume
    /// fails (sleep, lock, consent loss, permission denial, or compensating storage failure) until
    /// persisted durably on disk or superseded by an explicit user capture action.
    private struct PendingPauseRestoration: Equatable {
        let capturePaused: Bool?
        let pauseUntil: Date?
        let wasExplicitPause: Bool
        let manualIntentGen: UInt64
    }
    private var pendingPauseRestoration: PendingPauseRestoration? = nil
    @Published private(set) var hasUnpersistedPauseRestoration = false
    private var inFlightPauseRestorationTask: Task<Void, Never>? = nil
    private var inFlightWakeSuspensionGen: Int? = nil
    private var activeWakeTask: Task<Void, Never>? = nil
    var onExportModalPresentedForTesting: (@MainActor @Sendable () -> Void)?
    var beforeSmartCollectionComputeForTesting: (@Sendable () async -> Void)?
    var beforeUnlockCleanupForTesting: (@Sendable () async -> Void)?
    var idleLockTimerIsValidForTesting: Bool { idleLockTimer?.isValid == true }
    /// Plaintext export staging URLs whose removal failed after cancellation or error; retained for
    /// bounded automatic retry during maintenance, wake, unlock, and shutdown.
    private var pendingExportStagingCleanupURLs: Set<URL> = []
    @Published private(set) var hasPendingExportStagingCleanup = false
    private var exportModalExpiryTimer: Timer?
    var runExportConfirmationModalInTests = false
    var pendingExportStagingCleanupCountForTesting: Int { pendingExportStagingCleanupURLs.count }
    /// Backoff state for background `tick()` journal reconciliation so persistent filesystem errors
    /// do not hammer `F_FULLFSYNC` on `@MainActor` every 30 seconds.
    private var nextJournalReconcileAttemptAt: Date = .distantPast
    private var journalReconcileFailureStreak = 0
    /// Tracks capabilities whose affirmative ON write committed to the encrypted manifest, while
    /// removing their stale opt-out entry from `AutomationRevocationJournal` failed. Stored with
    /// the committing `settingsGeneration` so any newer OFF request invalidates stale removal
    /// retries immediately and unrelated settings edits never undo the committed ON state.
    private var automationJournalRemovalFailedGen: [String: Int] = [:]
    /// Latest `settingsGeneration` that explicitly opted out or affirmatively enabled each capability,
    /// preventing out-of-order completion hooks (e.g. an older OFF resuming after a newer ON) from
    /// mutating newer journal bookkeeping.
    private var automationControlLatestMutationGen = 0
    private var automationWriteLatestMutationGen = 0
    private var automationClipboardLatestMutationGen = 0
    private var automationReadLatestMutationGen = 0
    var onObscureForShutdown: (() -> Void)?
    private var automationControlGeneration: UInt64 = 0
    private var automationWriteGeneration: UInt64 = 0
    private var automationClipboardGeneration: UInt64 = 0
    private var automationReadGeneration: UInt64 = 0
    private var automationControlRevokedAtSettingsGen: Int? = nil
    private var automationWriteRevokedAtSettingsGen: Int? = nil
    private var automationClipboardRevokedAtSettingsGen: Int? = nil
    private var automationReadRevokedAtSettingsGen: Int? = nil
    private var lastAutomationControlAuthorized = false
    private var lastAutomationWriteAuthorized = false
    private var lastAutomationClipboardAuthorized = false
    private var lastAutomationReadAuthorized = false
    private enum AutomationBlockedError: Error { case captureDisabled, permissionUnavailable }
    var onShowDropShelf: (() -> Void)?
    var onHideDropShelf: (() -> Void)?
    @Published var palettePopoverActive = false
    private var copiedBadgeTask: Task<Void, Never>?
    private var copiedSnippetBadgeTask: Task<Void, Never>?
    @Published var selectedIDs: Set<UUID> = [] {
        didSet {
            if selectedIDs != oldValue {
                selectionRevision += 1
                cancelPendingClipboardAction(fromSelectionChange: true)
                if let inspected = libraryInspectedItemID, selectedIDs != [inspected] {
                    libraryInspectedItemID = nil
                }
            }
        }
    }
    @Published var selectionOrder: [UUID] = []
    @Published var queue: PasteQueue? { didSet { scheduleQueueExpiry() } }
    @Published var status = String(localized: "Capture is off. Enable it when you are ready.", bundle: L10n.bundle) {
        didSet {
            if !settingStackDropFeedback, !status.isEmpty, let existing = stackDropFeedback, status != existing {
                stackDropFeedback = nil
            }
        }
    }
    @Published var recoveryMessage: String? {
        didSet {
            if recoveryMessage != oldValue { recoveryGeneration += 1 }
            if recoveryMessage == nil { recoveryKind = nil; recoveryDiagnostic = nil }
        }
    }
    @Published private(set) var recoveryKind: RecoveryKind?
    /// Safe operational failure code (vault case / Keychain OSStatus) shown in Recovery Details;
    /// never includes clipboard content, secrets or local paths.
    @Published private(set) var recoveryDiagnostic: String?
    /// True once a load validated the library or a confirmed reset emptied it.
    @Published private(set) var libraryReady = false
    /// Settings and library edits (and their side effects such as login items) are refused
    /// until the library is validated, while locked behind Touch ID/password, and while it cannot
    /// be read or belongs to a newer version.
    var editsLocked: Bool {
        editsLockedExcludingLock || isLibraryLocked
    }
    /// True when the vault requires recovery intervention (unreadable, newer schema, partial reset,
    /// or any cold-start failure that prevented the library from becoming ready) that must stay
    /// reachable even if Full Library Lock was active or hinted at startup.
    var isHardRecovery: Bool {
        recoveryMessage != nil && (!libraryReady || recoveryKind == .unreadable || recoveryKind == .unsupportedVersion || recoveryKind == .partialReset)
    }
    private var editsLockedExcludingLock: Bool {
        recoveryKind == .unreadable || recoveryKind == .unsupportedVersion || recoveryKind == .partialReset || !libraryReady
    }
    /// Shortcut edits require an open, unlocked, recovery-free library (including recoverable storage-limit states).
    var shortcutEditsAllowed: Bool { !editsLocked && recoveryMessage == nil }
    /// Setup can be reopened from the menu until it finishes. Before the library loads, while
    /// locked, and during recovery, the default state also reads as "not onboarded", so none count.
    var needsSetup: Bool { libraryReady && !isLibraryLocked && recoveryMessage == nil && !enforcementSettings.onboardingComplete }
    @Published var captureState: CaptureState = .disabled
    @Published private(set) var clipboardAccessStatus: ClipboardAccessStatus = .allowed
    @Published var usageBytes = 0
    @Published var combinationPreview = ""
    @Published var combinationFormat: CombinationFormat = .newline
    @Published private(set) var combinationLoading = false
    /// Per-preparation token binding an invoking Combine sheet and its Copy/Paste/Export actions
    /// to one exact preparation so another sheet or a deletion cannot hijack or reuse it.
    @Published private(set) var combinationToken: UUID?
    private enum StaleSelectionError: Error { case expired }
    @Published var previewPayload: ClipPayload?
    @Published private(set) var previewThumbnailData: Data?
    @Published private(set) var previewThumbnailImage: NSImage?
    @Published private(set) var previewThumbnailFinished = false
    @Published private(set) var previewLinkAction: PreviewLinkAction?
    @Published private(set) var previewCodeHighlight: CodeHighlightResult?
    @Published private(set) var previewSafeHTML: SafeHTMLPreviewResult?
    /// Bounded RAM-only LRU cache of decoded card thumbnails (never written unencrypted to disk).
    @Published private(set) var cardThumbnails: [UUID: NSImage] = [:]
    private var cardThumbnailBytes: [UUID: Int] = [:]
    private var cardThumbnailOrder: [UUID] = []
    private var cardThumbnailTotalBytes = 0
    private var pendingThumbnailIDs: [UUID] = []
    private var pendingThumbnailSet: Set<UUID> = []
    private var inFlightThumbnailID: UUID?
    private var cardThumbnailDrainActive = false
    static let maxCardThumbnails = 24
    static let maxCardThumbnailDecodedBytes = 12 * 1024 * 1024
    static let maxPendingThumbnails = 24
    /// Injectable for offline tests; defaults to NSWorkspace.shared.open on explicit user clicks.
    var openURLHandler: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// Injectable for headless offline tests to observe whether Export reached the save chooser.
    var exportChooserOverride: (() -> URL?)? = nil
    @Published private var searchResults: [ClipboardItem] = []
    @Published private(set) var paletteSearchComplete = true
    @Published private(set) var paletteSearchGeneration = 0
    @Published var librarySearchQuery = "" {
        didSet {
            guard librarySearchQuery != oldValue else { return }
            recordUserActivity()
            if libraryViewingSnippets {
                cancelPendingClipboardAction()
                if let current = librarySelectedSnippetID,
                   !state.searchSnippets(librarySearchQuery).contains(where: { $0.id == current }) {
                    librarySelectedSnippetID = nil
                }
            }
            librarySearchResults = []
            librarySearchMatchIDs = []
            refreshLibrarySearch()
        }
    }
    @Published private(set) var librarySearchResults: [ClipboardItem] = []
    @Published private(set) var librarySearchMatchIDs: Set<UUID> = []
    @Published private(set) var librarySearchComplete = true
    @Published private(set) var librarySearchGeneration = 0
    private var librarySearchTask: Task<Void, Never>?
    /// Incremented each time the palette opens so its view can focus search.
    @Published private(set) var paletteOpenCount = 0
    /// Incremented each time the retained Library window is presented so view state re-syncs.
    @Published private(set) var libraryOpenCount = 0
    func prepareLibraryPresentation() { recordUserActivity(); libraryOpenCount += 1 }
    let fixtureMode: Bool
    let fixtureRecovery: Bool
    private(set) var fixtureRecoverySeed: FixtureRecoverySeed?
    let pasteboardService: PasteboardService
    let targetService = PasteTargetService()
    var onDismissPalette: (() -> Void)?
    var onDismissOnboarding: (() -> Void)?
    var onShowLibrary: (() -> Void)?
    var onShowSettings: (() -> Void)?
    var onShowStorageSettings: (() -> Void)?
    var onShowShortcutsSettings: (() -> Void)?
    var onSettingsChanged: ((Settings) -> Void)?
    /// Called when a failed write rolls back optimistic settings; revokes any unsaved provisional shortcut.
    var onSettingsRollback: ((Settings) -> Void)?
    var onRefreshSystemHotKeys: (() -> Void)?
    var onCheckForUpdates: (() -> Void)?
    /// Drives automatic update checks: withdrawal applies at once, consent only once committed.
    var onUpdatePreference: ((Bool) -> Void)?
    /// Reported only after Winnel's own successful write; never carries clipboard content.
    var onFeedback: ((CopyFeedback) -> Void)?
    var onApplyShortcuts: ((ShortcutSpec, ShortcutSpec) -> Bool)?
    var onApplyOpenShortcut: ((ShortcutSpec) -> Bool)?
    var onApplyNextShortcut: ((ShortcutSpec) -> Bool)?
    var onShortcutModeChanged: ((ShortcutRegistry.Mode) -> Void)?
    private var repository: LibraryRepository?
    private let performanceFixture: PerformanceFixtureSeed?
    private var vaultDirectory: URL?
    private var revocationJournalDirectory: URL? { vaultDirectory ?? repository?.directory }
    private var paletteTarget: WinnelPlatform.PasteTarget?
    /// Live display name of the validated frontmost app captured on palette open; immediately
    /// reverts to `nil` if focus leaves or the target AX element invalidates.
    @Published private(set) var activePasteTargetName: String?
    private var retentionTimer: Timer?
    private var searchTask: Task<Void, Never>?
    private var captureTask: Task<Void, Never>?
    private var combinationGeneration = 0
    private var previewGeneration = 0
    private var captureControlGeneration = 0
    private var suspensionGeneration = 0
    private var derivedSearchInvalidated = false
    private var contentGeneration = 0
    private var mutationAuthorizationGeneration = 0
    private var nonShutdownLifecycleGeneration = 0
    private var mutationTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingConfirmedRemovalTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingSettingsWriteTasks: [UUID: Task<Void, Never>] = [:]
    private let monitorPermissionStatus: (() -> ClipboardAccessStatus)?
    private let monitorFrontmostApplicationProvider: (() -> (bundleIdentifier: String?, name: String?))?
    private var selectionRevision = 0
    private var queueGeneration = 0
    private var queueDispatchGeneration = 0
    private var queueDispatchPending = false
    private var displayedPaletteItemIDs: [UUID] = []
    var isAutoSelectPending: Bool { autoSelectPending }
    func recordDisplayedPaletteItems(_ items: [ClipboardItem]) {
        displayedPaletteItemIDs = items.prefix(9).map(\.id)
    }
    func clearDisplayedPaletteItems() {
        displayedPaletteItemIDs.removeAll()
    }
    /// Lock, sleep or user switch suspended capture and plaintext work. Views key the
    /// "Resume after lock or sleep" control on this flag rather than on the monitor state.
    @Published private(set) var lifecycleSuspended = false
    private var contentTasks: [UUID: Task<Void, Never>] = [:]
    private enum ContentOperationKind: Hashable { case preview, cardThumbnails, combination, queuePreparation, queueDispatch, clipboard, exportPreparation }
    private var contentSlots: [ContentOperationKind: (id: UUID, task: Task<Void, Never>)] = [:]
    private var clearClipboardCount: Int?
    private var appliedRevision = -1
    private var lastCommittedSettings = Settings()
    private var launchAtLoginAppliedValue: Bool?
    private var startupComplete = false
    private var shuttingDown = false
    private var explicitPause = false
    private var autoSelectPending = false
    /// The item whose preview is loading or shown, so views do not request the same load twice.
    private(set) var previewTargetID: UUID?
    /// Display name and spec of shortcuts that are actually registered; nil when registration failed.
    @Published var activeNextShortcut: String?
    @Published var activePaletteShortcut: String?
    @Published var activePaletteSpec: ShortcutSpec?
    @Published var activeNextSpec: ShortcutSpec?
    @Published var paletteShortcutIssue: ShortcutRegistry.ActionIssue?
    @Published var nextShortcutIssue: ShortcutRegistry.ActionIssue?
    @Published var systemHotKeys: Set<ShortcutSpec> = []
    @Published var systemHotKeyCheckUnavailable = false
    /// Published when an asynchronous shortcut persistence rejects a duplicate pair so Settings replaces any optimistic confirmation.
    @Published var shortcutValidationMessage: String?
    /// Published for the latest shortcut-originated error so Settings and Onboarding can clear stale inline copies when resolved.
    @Published private(set) var lastShortcutErrorMessage: String?
    /// Tracks the last shortcut-originated message written to `status` so a subsequent resolution clears only its own scope.
    private var lastShortcutStatus: (action: ShortcutRegistry.Action?, message: String)?
    var savedPaletteShortcut: ShortcutSpec { .init(keyCode: state.settings.paletteShortcutKeyCode, modifiers: state.settings.paletteShortcutModifiers) }
    var savedNextShortcut: ShortcutSpec { .init(keyCode: state.settings.nextShortcutKeyCode, modifiers: state.settings.nextShortcutModifiers) }
    /// Set by an observed screen-lock notification and cleared only by unlock or an explicit user action.
    private var screenLocked = false
    /// Undocumented session state is used only as an extra reason to stay suspended.
    var screenLockProbe: () -> Bool = { SessionLockState.screenAppearsLocked() }
    /// True only during the `onSettingsChanged` delivery of a winning shortcut-only settings write
    /// whose committed shortcut pair matches the provisional pair requested by that write.
    private(set) var lastSettingsChangeWasShortcutEdit = false
    /// True during `onSettingsChanged` when the committed shortcut pair differs from what the winning
    /// write optimistically held (for example, after a superseded shortcut write failed), so any
    /// unsaved provisional binding is revoked even if restoring the persisted shortcut fails.
    private(set) var lastSettingsChangeShouldRevokeProvisionalShortcuts = false
    /// Synthetic test hook invoked right after `updateSettings`'s repository write commits and before it clears `pendingSettings` / applies its snapshot.
    var beforeSettingsApply: (@MainActor () async -> Void)?
    private var settingsWriteTask: Task<Void, Never>?
    private var settingsGeneration = 0
    /// Keeps optimistic in-flight settings edits visible until the latest settings write commits
    /// or fails, so an earlier snapshot cannot overwrite a newer pending toggle.
    private var pendingSettings: Settings?
    private var pendingSettingsTouchesCapture = false
    private var pendingSettingsPausedMonitor = false
    private var activeCombinationStackID: UUID?
    private var activeCombinationItemIDs: Set<UUID> = []
    private var activeCombinationOrderedItemIDs: [UUID] = []
    private var activeCombinationOccurrences: [UUID: ItemOccurrence] = [:]
    let nowProvider: () -> Date
    var beforeExportPublishForTesting: (@Sendable () async -> Void)?
    private var activeExportStackID: UUID?
    private var activeExportItemIDs: Set<UUID> = []
    private var activeExportOccurrences: [UUID: ItemOccurrence] = [:]
    private var activeExportModalAlert: NSAlert?
    private var activeExportModalPreviewView: NSTextView?
    private weak var lastAbortedModalWindow: NSWindow?
    private var activeQueuePreparationStackID: UUID?
    private var activeQueuePreparationIDs: Set<UUID> = []
    private var exportGeneration = 0
    /// Every clipboard write claims a token when the user invokes it; an older pending write
    /// that finds a newer token never writes, dispatches, advances a queue or reports success.
    private var clipboardOwner = 0
    private var clipboardCancellationGeneration = 0
    private var explicitClipboardCancellationGeneration = 0
    private func claimClipboard() -> Int { clipboardOwner += 1; return clipboardOwner }
    private func ownsClipboard(_ token: Int) -> Bool { token == clipboardOwner }
    private var queueExpiryTimer: Timer?
    private func handleMonitorStateChange(_ new: CaptureState) {
        let alreadySuspended = lifecycleSuspended && captureState == .suspended
        captureState = new
        if new == .suspended, !alreadySuspended {
            let inFlightHydration = synthesizedTextHydrationTask
            lifecycleSuspended = true
            suspensionGeneration += 1
            captureControlGeneration += 1
            if enforcementSettings.effectiveVaultLockEnabled && !isLibraryLocked {
                enterLockedState(pausingCapture: false)
            } else {
                _ = retryPendingAutomationJournalWritesIfNeeded()
                deviceAuthenticator.cancelActiveAuthentication()
                authGeneration &+= 1
                clearDropShelfForLifecycle(hidePanel: true)
                WinnelItemDragID.AccessGate.shared.update(unlocked: false, generation: accessGeneration)
                invalidateOpenEditorsForLifecycle()
                invalidateContentOperations()
            }
            if !isLibraryLocked { accessState = .suspended }
            status = String(localized: "Capture paused while locked or asleep.", bundle: L10n.bundle)
            let repo = repository
            Task {
                await inFlightHydration?.value
                await repo?.clearCachedKey()
            }
        }
    }
    lazy var monitor: CaptureMonitor = {
        let m = CaptureMonitor(service: pasteboardService, onCapture: { [weak self] payload, source in
            self?.capture(payload, source: source)
        }, onStateChange: { [weak self] new in
            self?.handleMonitorStateChange(new)
        }, onCaptureFailure: { [weak self] reason in
            guard let self else { return }
            self.refreshClipboardAccessStatus()
            if reason == .permissionDenied { self.status = String(localized: "Capture paused: clipboard access is denied in macOS. Review access in Settings.", bundle: L10n.bundle) }
            else if reason == .permissionRequired { self.status = String(localized: "Capture paused: clipboard access needs your choice. Request access in Settings.", bundle: L10n.bundle) }
        }, onCaptureSkipped: { [weak self] reason in self?.captureSkipped(reason) }, permissionStatus: monitorPermissionStatus, frontmostApplicationProvider: monitorFrontmostApplicationProvider)
        m.onIgnoreNextCopyChanged = { [weak self] active in
            self?.ignoreNextCopyActive = active
        }
        m.onIgnoreNextCopyConsumed = { [weak self] in
            self?.status = String(localized: "Ignored your last copy.", bundle: L10n.bundle)
        }
        m.onIgnoreNextCopyExpired = { [weak self] in
            guard let self else { return }
            if self.status == Self.ignoreNextCopyArmedStatus {
                self.status = String(localized: "Ignore next copy expired.", bundle: L10n.bundle)
            }
        }
        return m
    }()
    init(
        fixtureMode: Bool = false,
        repository: LibraryRepository? = nil,
        pasteboard: NSPasteboard? = nil,
        performanceFixture: PerformanceFixtureSeed? = nil,
        fixtureRecovery: Bool = false,
        monitorPermissionStatus: (() -> ClipboardAccessStatus)? = nil,
        monitorFrontmostApplicationProvider: (() -> (bundleIdentifier: String?, name: String?))? = nil,
        fullTextIndex: FullTextSearchIndex = FullTextSearchIndex(),
        textRecognizer: any TextRecognizing = VisionTextRecognizer(),
        deviceAuthenticator: any DeviceAuthenticating = LAContextDeviceAuthenticator(),
        shouldDeferBackgroundOCR: @escaping () -> Bool = { VisionTextRecognizer.shouldDeferBackgroundWork() },
        nowProvider: @escaping () -> Date = { Date() }
    ) {
        precondition(performanceFixture == nil || (fixtureMode && pasteboard?.name.rawValue.hasPrefix("org.madeordinary.winnel.performance.") == true), "Performance data requires its isolated named pasteboard")
        precondition(!fixtureRecovery || (fixtureMode && repository == nil && pasteboard == nil && performanceFixture == nil), "Recovery testing requires its generated temporary vault and named pasteboard")
        self.fullTextIndex = fullTextIndex
        self.textRecognizer = textRecognizer
        self.deviceAuthenticator = deviceAuthenticator
        self.shouldDeferBackgroundOCR = shouldDeferBackgroundOCR
        self.nowProvider = nowProvider
        self.performanceFixture = performanceFixture
        self.fixtureMode = fixtureMode
        self.fixtureRecovery = fixtureRecovery
        self.repository = repository
        self.monitorPermissionStatus = monitorPermissionStatus
        self.monitorFrontmostApplicationProvider = monitorFrontmostApplicationProvider
        self.startupComplete = repository != nil
        self.libraryReady = repository != nil
        if repository != nil {
            self.accessState = .unlocked
            self.isLibraryLocked = false
        } else if !fixtureMode && UserDefaults.standard.bool(forKey: Self.vaultLockHintDefaultsKey) {
            self.accessState = .locked
            self.isLibraryLocked = true
        } else {
            self.accessState = .starting
            self.isLibraryLocked = false
        }
        let fixtureBoard = fixtureRecovery ? "org.madeordinary.winnel.fixture.recovery." + UUID().uuidString : "org.madeordinary.winnel.fixture"
        pasteboardService = PasteboardService(pasteboard: pasteboard ?? (fixtureMode ? NSPasteboard(name: .init(fixtureBoard)) : .general))
        clipboardAccessStatus = pasteboardService.permissionStatus
        WinnelItemDragID.AccessGate.shared.update(unlocked: !self.isLibraryLocked, generation: self.accessGeneration)
        hydrateAutomationRevocations(for: self.revocationJournalDirectory)
    }
    var hasActivePaletteSearchQuery: Bool {
        !SearchQuery.parse(searchQuery).isEmpty
    }
    var hasActiveLibrarySearchQuery: Bool {
        !SearchQuery.parse(librarySearchQuery).isEmpty
    }
    var visibleItems: [ClipboardItem] {
        guard !isLibraryLocked else { return [] }
        if libraryScope == .snippets { return [] }
        var items: [ClipboardItem]
        let hasQuery = hasActivePaletteSearchQuery
        let filterNow = nowProvider()
        let filterSaved = indexCache.savedIDs
        if hasQuery {
            if case .stack(let stackID) = libraryScope, let stackMembers = indexCache.stackItemsByStackID[stackID] {
                let matched = Set(searchResults.map(\.id))
                items = stackMembers.filter { matched.contains($0.id) }
            } else if case .smartCollection(let colID) = libraryScope {
                let colItems = itemsForSmartCollection(colID)
                let matched = Set(searchResults.map(\.id))
                items = colItems.filter { matched.contains($0.id) && isOrdinarilyEligibleStrict($0, at: filterNow, savedIDs: filterSaved) }
            } else {
                items = searchResults.filter { isOrdinarilyEligibleStrict($0, at: filterNow, savedIDs: filterSaved) }
            }
        } else {
            switch libraryScope {
            case .recent:
                items = indexCache.recentSorted.filter { isOrdinarilyEligibleStrict($0, at: filterNow, savedIDs: filterSaved) }
            case .pinned: items = indexCache.pinnedSorted
            case .all:
                items = indexCache.allSorted.filter { isOrdinarilyEligibleStrict($0, at: filterNow, savedIDs: filterSaved) }
            case .snippets: items = []
            case .stack(let stackID):
                items = indexCache.stackItemsByStackID[stackID] ?? indexCache.recentSorted.filter { isOrdinarilyEligibleStrict($0, at: filterNow, savedIDs: filterSaved) }
            case .smartCollection(let colID):
                items = itemsForSmartCollection(colID).filter { isOrdinarilyEligibleStrict($0, at: filterNow, savedIDs: filterSaved) }
            }
        }
        if let kindFilter { items = items.filter { $0.kind == kindFilter } }
        if let sourceAppFilter { items = items.filter { $0.source.bundleIdentifier == sourceAppFilter } }
        if let tagFilter { items = items.filter { $0.effectiveTags.contains(tagFilter) } }
        return items
    }
    /// Number of matches across All items for the active Palette search + active filters,
    /// used to offer an inline "Search All Items (N)" pivot when a narrower scope has 0 matches.
    var paletteAllScopeMatchCount: Int {
        guard libraryScope != .all, libraryScope != .snippets,
              hasActivePaletteSearchQuery else { return 0 }
        var items = searchResults
        if let kindFilter { items = items.filter { $0.kind == kindFilter } }
        if let sourceAppFilter { items = items.filter { $0.source.bundleIdentifier == sourceAppFilter } }
        if let tagFilter { items = items.filter { $0.effectiveTags.contains(tagFilter) } }
        return items.count
    }
    var visibleSnippets: [SavedSnippet] { state.searchSnippets(searchQuery, folder: snippetFolderFilter) }
    var availableSnippetFolders: [String] {
        Array(Set(state.effectiveSnippets.compactMap(\.folder))).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }
    var selectedSnippet: SavedSnippet? { visibleSnippets.first(where: { $0.id == selectedSnippetID }) }
    var effectivePlainTextByDefault: Bool { state.settings.effectivePlainTextByDefault }
    /// True when copying `item` with default settings will actually strip formatting to plain text
    /// (false for linked images and conservatively false for legacy `.url` items whose embedded-image
    /// status is unknown).
    func willAutomaticallyCopyAsPlainText(_ item: ClipboardItem) -> Bool {
        guard effectivePlainTextByDefault else { return false }
        switch item.kind {
        case .text, .richText: return item.hasEmbeddedImage != true
        case .url: return item.hasEmbeddedImage == false
        case .image, .files: return false
        }
    }
    var lastCapturedItem: ClipboardItem? {
        guard !isLibraryLocked else { return nil }
        return state.lastUserCopyID.flatMap { indexCache.itemsByID[$0] }
    }
    func dragPayload(for item: ClipboardItem) -> WinnelItemDragID {
        guard !shouldRedactPublishedState, !shuttingDown, !lifecycleSuspended,
              isOrdinarilyEligibleStrict(item) else {
            return WinnelItemDragID(
                itemID: item.id,
                accessGeneration: WinnelItemDragID.AccessGate.deniedGenerationSentinel,
                outboundUTF8: nil,
                outboundURLData: nil
            )
        }
        return WinnelItemDragID(
            item: item,
            accessGeneration: accessGeneration,
            fullText: fullTextIndex.searchableTextByID[item.id],
            canonicalPlainText: fullTextIndex.plainTextByID[item.id],
            explicitURL: fullTextIndex.explicitURLByID[item.id]
        )
    }
    var availableTags: [String] { indexCache.allTags }
    /// Distinct known source applications across the current library for the local App filter menu.
    var availableSourceApps: [(id: String, name: String)] { indexCache.availableSourceApps }
    var selectedItems: [ClipboardItem] {
        let ordered = selectionOrder.filter { selectedIDs.contains($0) }
        let orderedSet = Set(ordered)
        let rest = indexCache.allSorted.compactMap { (selectedIDs.contains($0.id) && !orderedSet.contains($0.id)) ? $0.id : nil }
        return (ordered + rest).compactMap { indexCache.itemsByID[$0] }
    }
    var accessibilityGranted: Bool { targetService.hasPermission }
    var postEventAccessGranted: Bool { targetService.hasPostEventPermission }
    /// Non-hard-denied user allowlisted apps configured for Tier 2 Direct Paste.
    var effectiveDirectPasteAllowlist: Set<String> {
        state.settings.effectiveDirectPasteAllowlist.filter { !PasteTargetLists.isHardDenied($0) }
    }
    /// True once Direct Paste is opted in and has at least one eligible target path (Tier 2
    /// allowlist/verified compatibility rule or opt-in Tier 1 Safe Targets).
    var directPasteAvailable: Bool {
        guard state.settings.directPasteEnabled else { return false }
        return state.settings.effectiveDirectPasteMode == .safeTargets
            || !effectiveDirectPasteAllowlist.isEmpty
            || !targetService.compatibilityRules.isEmpty
    }
    /// Return is labeled and performed as Copy unless Direct Paste is opted in and configured.
    var effectiveDefaultAction: ItemAction { state.settings.defaultAction == .paste && directPasteAvailable ? .paste : .copy }
    /// True when the currently captured target can receive Direct Paste for the given item
    /// (reverts immediately to false when focus invalidates or a Tier 1 target gets multiline,
    /// rich/image/file mixed representations, or legacy items lacking single-line metadata).
    func canExplicitlyPasteItem(_ item: ClipboardItem?) -> Bool {
        guard directPasteAvailable, let target = paletteTarget, target.isValid else { return false }
        let estimatedSingleLine: Bool
        if let item {
            if effectivePlainTextByDefault {
                estimatedSingleLine = item.plainTextSingleLineDirectPasteEligible ?? false
            } else {
                estimatedSingleLine = item.singleLineDirectPasteEligible ?? false
            }
        } else {
            estimatedSingleLine = true
        }
        return targetService.canDispatch(to: target, isSingleLineText: estimatedSingleLine)
    }
    func canDirectPasteItem(_ item: ClipboardItem?) -> Bool {
        effectiveDefaultAction == .paste && canExplicitlyPasteItem(item)
    }
    var settings: Settings { state.settings }
    var isShuttingDown: Bool { shuttingDown }
    var isPaused: Bool { captureState == .paused || captureState == .suspended }
    func start(afterRecovery: Bool = false) async {
        guard !startupComplete else { return }
        startupComplete = true
        do {
            let directory: URL
            let provider: any VaultKeyProvider
            if fixtureRecovery {
                let seed = try await FixtureRecovery.prepare()
                fixtureRecoverySeed = seed; directory = seed.directory; provider = seed.keys
            }
            else if let performanceFixture { directory = performanceFixture.directory; provider = performanceFixture.keys }
            else if fixtureMode { directory = FileManager.default.temporaryDirectory.appendingPathComponent("winnel-fixture-" + UUID().uuidString); provider = FixtureVaultKeys() }
            else {
                let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                let isDevBundle = Bundle.main.bundleIdentifier == "org.madeordinary.winnel.dev"
                let namespace = isDevBundle ? "org.madeordinary.winnel.dev" : "org.madeordinary.winnel"
                let parent = support.appendingPathComponent(namespace, isDirectory: true)
                guard parent.deletingLastPathComponent().resolvingSymlinksInPath() == parent.deletingLastPathComponent().standardizedFileURL else { throw VaultError.unsafePath }
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                directory = parent.appendingPathComponent("vault", isDirectory: true)
                provider = KeychainVaultKeyProvider(service: "\(namespace).storage")
            }
            vaultDirectory = directory
            hydrateAutomationRevocations(for: directory)
            let repo = try LibraryRepository(directory: directory, provider: provider)
            repository = repo
            let snapshot = try await repo.load(now: Date())
            libraryReady = true
            enforcementSettings = snapshot.state.settings
            explicitPause = afterRecovery || (enforcementSettings.capturePaused == true && enforcementSettings.pauseUntil == nil)
            if snapshot.state.settings.effectiveVaultLockEnabled {
                accessState = .locked
                isLibraryLocked = true
                reopenDragAccessGate()
            } else {
                accessState = .unlocked
                isLibraryLocked = false
                reopenDragAccessGate()
            }
            apply(snapshot)
            reopenDragAccessGate(bumpingGeneration: false)
            onSettingsChanged?(enforcementSettings)
            onUpdatePreference?(enforcementSettings.updateChecksEnabled)
            if isLibraryLocked {
                onLockStateChanged?(true)
            }
            if afterRecovery {
                // A retry never restarts capture on its own; persist an indefinite pause when
                // capture was enabled so relaunch cannot silently resume without explicit consent.
                if enforcementSettings.captureEnabled && (enforcementSettings.capturePaused != true || enforcementSettings.pauseUntil != nil) {
                    let pausedSnapshot = try await repo.mutate { $0.settings.pauseUntil = nil; $0.settings.capturePaused = true }
                    apply(pausedSnapshot)
                    guard recoveryMessage == nil else { return }
                    onSettingsChanged?(enforcementSettings)
                }
                explicitPause = true
                if enforcementSettings.captureEnabled { monitor.pause() } else { monitor.stop() }
                if !isLibraryLocked {
                    status = String(localized: "Storage reopened. Resume capture when ready.", bundle: L10n.bundle)
                }
            } else {
                resumeIfPermitted()
            }
            await confirmHydratedJournalDirectorySyncedIfNeeded()
            _ = await confirmStartupVaultDirSyncForJournalIfNeeded(using: repo)
            if !isLibraryLocked {
                reconcilePendingAutomationRevocationsIfPossible()
                scheduleLegacyURLMetadataBackfillIfNeeded()
                scheduleBackgroundOCRIfNeeded()
                resetIdleLockTimer()
            }
        } catch let transition as RepositoryTransitionError {
            // The disk manifest is authentic and readable, but a startup retention rewrite hit
            // capacity. Expose the real validated library (respecting Library Lock and hiding
            // expired recent items in memory per PRD §5) so the user can free space in Settings
            // or Saved Stacks instead of deadlocking with edits locked.
            libraryReady = true
            if afterRecovery { explicitPause = true }
            enforcementSettings = transition.snapshot.state.settings
            if transition.snapshot.state.settings.effectiveVaultLockEnabled {
                accessState = .locked
                isLibraryLocked = true
                reopenDragAccessGate()
            } else {
                accessState = .unlocked
                isLibraryLocked = false
                reopenDragAccessGate()
            }
            var presentationSnapshot = transition.snapshot
            _ = presentationSnapshot.state.enforceRetention(now: Date(), sessionRetainedIDs: [])
            apply(presentationSnapshot)
            reopenDragAccessGate(bumpingGeneration: false)
            onSettingsChanged?(enforcementSettings)
            onUpdatePreference?(enforcementSettings.updateChecksEnabled)
            if isLibraryLocked { onLockStateChanged?(true) }
            fail(transition.cause)
        } catch {
            if Self.makesLibraryUnreadable(error) { accessState = .unreadableRecovery }
            fail(error)
            if fixtureRecovery { status = String(localized: "Synthetic recovery fixture: the in-memory key is temporarily unavailable. Retry releases only this fixture key. Capture is off.", bundle: L10n.bundle) }
        }
        if retentionTimer == nil {
            let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            retentionTimer = timer
        }
    }
    /// Only the isolated performance mode calls this. It measures the production
    /// repository search instead of replacing it with a metadata-only mock.
    func performanceSearch(_ query: String) async throws -> Int {
        guard fixtureMode, performanceFixture != nil, let repository else { throw FixturePerformance.Failure.invalidFixture }
        return try await repository.search(query).count
    }
    /// Global lifecycle suspension, unreadable recovery, full erase or shutdown dismisses open editor drafts
    /// and revokes in-flight mutations. Confirmed deletions/clears track `nonShutdownLifecycleGeneration` so
    /// quitting lets already-confirmed removals finish before shutdown maintenance.
    private func invalidateOpenEditorsForLifecycle(forShutdown: Bool = false) {
        editorInvalidationGeneration += 1
        mutationAuthorizationGeneration += 1
        pendingRemoveLastCaptureApproval = nil
        cancelStackDropLoads(explicitUserAction: false)
        if !forShutdown {
            nonShutdownLifecycleGeneration += 1
        }
    }
    /// A deletion, recovery, lock or shutdown revokes every pending plaintext operation.
    /// - `clearOCRCache`: when `false` (ordinary single-clip/recent deletion), surviving session-only
    ///   images keep their cached OCR and `rebuildIndexCache()` prunes only deleted IDs.
    /// - `clearOCRAttempts`: when `true` (Reset / Delete All Data / Shutdown), also clears the
    ///   content-free attempt ledger; lock/sleep/fail preserve it so wake does not re-scan images.
    private func invalidateContentOperations(clearOCRCache: Bool = true, clearOCRAttempts: Bool = false, cancelDrops: Bool = true) {
        contentGeneration += 1; queueGeneration += 1; queueDispatchPending = false
        previewGeneration += 1; combinationGeneration += 1; combinationLoading = false
        exportGeneration += 1
        activeQueuePreparationStackID = nil; activeQueuePreparationIDs.removeAll()
        combinationToken = nil
        activeCombinationStackID = nil; activeCombinationItemIDs.removeAll(); activeCombinationOrderedItemIDs.removeAll()
        activeExportStackID = nil; activeExportItemIDs.removeAll(); activeExportOccurrences.removeAll()
        dismissActiveExportModal()
        for task in contentTasks.values { task.cancel() }
        clipboardCancellationGeneration += 1
        explicitClipboardCancellationGeneration += 1
        selectedIDs.removeAll(); selectionOrder.removeAll()
        selectedSnippetID = nil
        librarySelectedSnippetID = nil
        clearDisplayedPaletteSnippets()
        clearDisplayedPaletteItems()
        clearPaletteTarget(invalidate: true)
        pendingSnippetPrompt = nil
        pendingRemoveLastCaptureApproval = nil
        selectionCursorID = nil
        queueDispatchGeneration += 1
        queueDispatchPending = false
        queue?.cancel(); queue = nil
        previewPayload = nil; previewThumbnailData = nil; previewThumbnailImage = nil; previewThumbnailFinished = false; previewLinkAction = nil; previewCodeHighlight = nil; previewSafeHTML = nil; previewOCRText = nil; explicitOCRResult = nil; combinationPreview = ""
        if cancelDrops {
            dropShelfFeedback = nil
            stackDropFeedback = nil
            cancelDropShelfLoads()
            cancelStackDropLoads(explicitUserAction: false)
        }
        clearCardThumbnails()
        copiedBadgeTask?.cancel(); lastCopiedItemID = nil
        copiedSnippetBadgeTask?.cancel(); lastCopiedSnippetID = nil
        searchTask?.cancel(); searchTask = nil; paletteSearchWorkerID = UUID(); searchResults = []; paletteOCRMatchedIDs = []; paletteSearchComplete = true; autoSelectPending = false; previewTargetID = nil
        librarySearchTask?.cancel(); librarySearchTask = nil; librarySearchWorkerID = UUID(); librarySearchResults = []; librarySearchMatchIDs = []; libraryOCRMatchedIDs = []; librarySearchComplete = true
        oversizedTruncatedIDs.removeAll()
        synthesizedTextHydrationTask?.cancel()
        synthesizedTextHydrationTask = nil
        attemptedSynthesizedDragOccurrences.removeAll()
        backgroundOCRWorkerID = nil
        backgroundOCRNeedsRescan = false
        backgroundOCRTask?.cancel()
        backgroundOCRTask = nil
        manualOCRWorkerID = nil
        manualOCRTask?.cancel()
        manualOCRTask = nil
        ocrExtractingItemID = nil
        smartCollectionWorkerID = UUID()
        smartCollectionRefreshTask?.cancel()
        smartCollectionRefreshTask = nil
        smartCollectionResolvedGeneration = -1
        smartCollectionCounts = [:]
        smartCollectionItemIDsByID = [:]
        fullTextIndex.clearAll()
        if clearOCRAttempts {
            ocrCache.clearAll()
        } else if clearOCRCache {
            ocrCache.clearCachedTextOnly()
        }
        derivedSearchInvalidated = true
    }
    private func clearPreviewState() {
        previewGeneration += 1
        contentSlots[.preview]?.task.cancel()
        previewPayload = nil; previewThumbnailData = nil; previewThumbnailImage = nil; previewThumbnailFinished = false; previewLinkAction = nil; previewCodeHighlight = nil; previewSafeHTML = nil; previewOCRText = nil; explicitOCRResult = nil; previewTargetID = nil
    }
    private func clearCardThumbnails() {
        contentSlots[.cardThumbnails]?.task.cancel()
        cardThumbnails.removeAll()
        cardThumbnailBytes.removeAll()
        cardThumbnailOrder.removeAll()
        cardThumbnailTotalBytes = 0
        pendingThumbnailIDs.removeAll()
        pendingThumbnailSet.removeAll()
        inFlightThumbnailID = nil
        cardThumbnailDrainActive = false
    }
    private func contentOperationIsCurrent(_ generation: Int) -> Bool {
        // Reads stay available in a readable recovery (full library, unfinished cleanup) so
        // items can be previewed, copied and removed; an unreadable library revokes them.
        !Task.isCancelled && generation == contentGeneration && !shuttingDown && !lifecycleSuspended && !editsLocked
    }
    private func runContentOperation(kind: ContentOperationKind, _ action: @escaping @MainActor (Int) async -> Void) {
        let generation = contentGeneration
        guard contentOperationIsCurrent(generation) else { return }
        let predecessor = contentSlots[kind]?.task
        predecessor?.cancel()
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.contentTasks.removeValue(forKey: id)
                if self.contentSlots[kind]?.id == id { self.contentSlots.removeValue(forKey: kind) }
            }
            // Cancellation is cooperative. Wait for the preceding worker to release
            // its plaintext before allowing this kind to load another selection.
            await predecessor?.value
            guard self.contentOperationIsCurrent(generation) else { return }
            await action(generation)
        }
        contentTasks[id] = task
        contentSlots[kind] = (id, task)
    }
    private func detachedContent<T: Sendable>(_ action: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let task = Task.detached {
            try Task.checkCancellation()
            return try action()
        }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            return result
        } onCancel: { task.cancel() }
    }
    private func detachedAsyncContent<T: Sendable>(_ action: @escaping @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let task = Task.detached {
            try Task.checkCancellation()
            return try await action()
        }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            return result
        } onCancel: { task.cancel() }
    }
    // Joins tracked work during deterministic fixture verification without polling/sleeps.
    func waitForContentOperations() async {
        let tasks = Array(contentTasks.values)
        for task in tasks { await task.value }
    }
    func waitForPendingMutations() async {
        let tasks = Array(mutationTasks.values)
        for task in tasks { await task.value }
        await inFlightPauseRestorationTask?.value
        await activeWakeTask?.value
    }
    private func trackMutationTask(confirmedRemoval: Bool = false, _ body: @escaping @MainActor () async -> Void) {
        let id = UUID()
        let task = Task { [weak self] in
            defer {
                self?.mutationTasks.removeValue(forKey: id)
                if confirmedRemoval { self?.pendingConfirmedRemovalTasks.removeValue(forKey: id) }
            }
            await body()
        }
        mutationTasks[id] = task
        if confirmedRemoval { pendingConfirmedRemovalTasks[id] = task }
    }
    func waitForSettingsWrite() async {
        let tasks = Array(pendingSettingsWriteTasks.values)
        for task in tasks { await task.value }
        await settingsWriteTask?.value
    }
    func waitForCapture() async { await captureTask?.value }
    var isCaptureInFlightForTesting: Bool { captureTask != nil }
    var queueExpiryDeadline: Date? { queueExpiryTimer?.isValid == true ? queueExpiryTimer?.fireDate : nil }
    /// Synthetic tests drive the recovery classification without corrupting a real vault.
    func simulateFailure(_ error: Error) {
        precondition(fixtureMode, "Simulated failures are for synthetic tests only")
        fail(error)
    }
    /// Redacted empty presentation state published while `isLibraryLocked == true` so SwiftUI,
    /// VoiceOver, menu bar counts, and searches see zero user content, notes, rules, or stacks.
    private static func redactedPresentationState(from authoritative: Settings) -> LibraryState {
        var safeSettings = Settings()
        safeSettings.onboardingComplete = authoritative.onboardingComplete
        safeSettings.vaultLockEnabled = authoritative.vaultLockEnabled
        safeSettings.vaultLockTimeoutMinutes = authoritative.vaultLockTimeoutMinutes
        safeSettings.pauseCaptureWhileLocked = authoritative.pauseCaptureWhileLocked
        safeSettings.interfaceTextSize = authoritative.interfaceTextSize
        safeSettings.palettePresentation = authoritative.palettePresentation
        safeSettings.paletteShortcutKeyCode = authoritative.paletteShortcutKeyCode
        safeSettings.paletteShortcutModifiers = authoritative.paletteShortcutModifiers
        safeSettings.nextShortcutKeyCode = authoritative.nextShortcutKeyCode
        safeSettings.nextShortcutModifiers = authoritative.nextShortcutModifiers
        safeSettings.openPaletteAtPointer = authoritative.openPaletteAtPointer
        safeSettings.showFloatingQueueCard = authoritative.showFloatingQueueCard
        safeSettings.dropShelfEnabled = authoritative.dropShelfEnabled
        return LibraryState(settings: safeSettings)
    }

    private func syncVaultLockHint(_ enabled: Bool) {
        guard !fixtureMode else { return }
        UserDefaults.standard.set(enabled, forKey: Self.vaultLockHintDefaultsKey)
    }

    /// Centralizes vault-directory durability confirmation around the exact synchronized revision,
    /// preserving any newer unresolved markers and preventing stale snapshots from re-marking pending.
    private func confirmVaultDirSynced(atRevision syncedRev: Int) {
        startupVaultDirSyncConfirmed = true
        lastConfirmedVaultDirSyncRevision = max(lastConfirmedVaultDirSyncRevision, syncedRev)
        for (cap, recordedRev) in unconfirmedManifestRevisionByCapability where lastConfirmedVaultDirSyncRevision >= recordedRev {
            automationManifestDurabilityUnconfirmedCapabilities.remove(cap)
            unconfirmedManifestRevisionByCapability.removeValue(forKey: cap)
        }
        vaultManifestDirSyncPending = !automationManifestDurabilityUnconfirmedCapabilities.isEmpty
            || (lastUnconfirmedVaultDirSyncRevision > lastConfirmedVaultDirSyncRevision)
    }

    /// Updates vault-directory manifest durability tracking whenever ANY authoritative snapshot is
    /// accepted (including RAM-only fast-path captures and no-op ticks), so a newer non-settings
    /// snapshot carrying `manifestDirSyncPending == true` can never conceal an unconfirmed OFF rename
    /// while stale already-confirmed snapshots can never re-mark the directory pending.
    private func recordSnapshotManifestDurability(
        _ snapshot: RepositorySnapshot,
        priorCommitted: Settings
    ) {
        let unconfirmed = snapshot.manifestDurabilityUnconfirmed || snapshot.manifestDirSyncPending
        if unconfirmed {
            guard snapshot.revision > lastConfirmedVaultDirSyncRevision else { return }
            vaultManifestDirSyncPending = true
            lastUnconfirmedVaultDirSyncRevision = max(lastUnconfirmedVaultDirSyncRevision, snapshot.revision)
            func markOffIfRelevant(_ cap: String, enabledNow: Bool, wasEnabledBefore: Bool) {
                guard !enabledNow else { return }
                let tracked = wasEnabledBefore
                    || automationJournalConfirmedCapabilities.contains(cap)
                    || automationJournalHydratedUnconfirmedCapabilities.contains(cap)
                    || automationJournalFailedCapabilities.contains(cap)
                    || automationManifestDurabilityUnconfirmedCapabilities.contains(cap)
                    || automationJournalRemovalFailedGen[cap] != nil
                guard tracked else { return }
                automationManifestDurabilityUnconfirmedCapabilities.insert(cap)
                unconfirmedManifestRevisionByCapability[cap] = max(unconfirmedManifestRevisionByCapability[cap] ?? 0, snapshot.revision)
                if !automationJournalConfirmedCapabilities.contains(cap) {
                    automationJournalFailedCapabilities.insert(cap)
                }
            }
            markOffIfRelevant(AutomationRevocationJournal.control, enabledNow: snapshot.state.settings.effectiveAutomationControlEnabled, wasEnabledBefore: priorCommitted.effectiveAutomationControlEnabled)
            markOffIfRelevant(AutomationRevocationJournal.write, enabledNow: snapshot.state.settings.effectiveAutomationWriteEnabled, wasEnabledBefore: priorCommitted.effectiveAutomationWriteEnabled)
            markOffIfRelevant(AutomationRevocationJournal.clipboard, enabledNow: snapshot.state.settings.effectiveAutomationClipboardEnabled, wasEnabledBefore: priorCommitted.effectiveAutomationClipboardEnabled)
            markOffIfRelevant(AutomationRevocationJournal.read, enabledNow: snapshot.state.settings.effectiveAutomationReadEnabled, wasEnabledBefore: priorCommitted.effectiveAutomationReadEnabled)
        } else if snapshot.manifestDirSyncedOnCommit {
            confirmVaultDirSynced(atRevision: snapshot.revision)
        }
    }

    private func apply(_ snapshot: RepositorySnapshot) {
        guard snapshot.revision >= appliedRevision else { return }
        let priorCommitted = lastCommittedSettings
        recordSnapshotManifestDurability(snapshot, priorCommitted: priorCommitted)
        // Keep authoritative enforcement settings updated even while UI is locked so background
        // capture, app exclusions, secret ignore rules, and retention stay exact.
        enforcementSettings = snapshot.state.settings
        lastCommittedSettings = snapshot.state.settings
        syncAutomationRevocationGenerations()
        syncUnpersistedAutomationOptOutFlag()
        syncVaultLockHint(snapshot.state.settings.effectiveVaultLockEnabled)

        if shouldRedactPublishedState {
            appliedRevision = snapshot.revision
            usageBytes = 0
            if !dropShelf.isEmpty || dropShelf.reservedInFlightCount > 0 {
                clearDropShelfForLifecycle(hidePanel: true)
            }
            let redacted = Self.redactedPresentationState(from: enforcementSettings)
            if state != redacted {
                inApplySnapshot = true
                state = redacted
                inApplySnapshot = false
            }
            syncCapturePolicy()
            if !lifecycleSuspended && !shuttingDown && recoveryMessage == nil && pendingCaptureStopCount == 0 {
                if enforcementSettings.effectivePauseCaptureWhileLocked {
                    if monitor.state == .active {
                        captureControlGeneration += 1
                        monitor.pause()
                    }
                } else {
                    resumeIfPermitted()
                }
            }
            if pendingSettings == nil && pendingSettingsWriteTasks.isEmpty {
                reconcileLaunchAtLoginToCommitted()
            }
            syncLiveDragAccessGate()
            if snapshot.manifestDurabilityUnconfirmed && snapshot.revision > lastConfirmedVaultDirSyncRevision {
                fail(VaultError.manifestDirectorySyncFailed)
            } else if snapshot.warning && !snapshot.manifestDurabilityUnconfirmed {
                fail(VaultError.garbageCollectionFailed)
            }
            return
        }

        // During capacity recovery (`recoveryKind == .storageFull`), keep expired recent items
        // hidden in UI even if a no-op mutation returns the authoritative disk snapshot.
        var presentationState = snapshot.state
        if recoveryKind == .storageFull {
            _ = presentationState.enforceRetention(now: Date(), sessionRetainedIDs: [])
        }

        // Short-circuit idle no-op snapshots (such as the 30-second retention tick when nothing changed)
        // so mounted SwiftUI views and searches are not invalidated unnecessarily. Always refresh
        // the live drag gate and prune any expired ordinary selection/preview/OCR/combine/export/thumbnail state first.
        let canRefreshDerivedSearch = !lifecycleSuspended && !shuttingDown && !editsLocked
        if appliedRevision >= 0, snapshot.revision == appliedRevision, !snapshot.warning,
           pendingSettings == nil, presentationState == state, snapshot.usage == usageBytes {
            let noopNow = nowProvider()
            let eligibleNow = Set(state.items.filter { isOrdinarilyEligibleStrict($0, at: noopNow, savedIDs: indexCache.savedIDs) }.map(\.id))
            pruneExpiredOrdinaryPresentationState(eligibleIDs: eligibleNow, liveStackIDs: Set(indexCache.stacksByID.keys))
            syncLiveDragAccessGate()
            if derivedSearchInvalidated && canRefreshDerivedSearch {
                derivedSearchInvalidated = false
                refreshSearch()
                refreshLibrarySearch()
                refreshSmartCollections()
            }
            return
        }
        if canRefreshDerivedSearch { derivedSearchInvalidated = false }
        appliedRevision = snapshot.revision
        inApplySnapshot = true
        state = presentationState
        inApplySnapshot = false
        usageBytes = snapshot.usage
        if let pendingSettings {
            var overlaid = pendingSettings
            if !pendingSettingsTouchesCapture {
                overlaid.captureEnabled = snapshot.state.settings.captureEnabled
                overlaid.capturePaused = snapshot.state.settings.capturePaused
                overlaid.pauseUntil = snapshot.state.settings.pauseUntil
            }
            updateSettingsOnly(overlaid)
        }
        syncCapturePolicy()
        let liveIDs = Set(indexCache.itemsByID.keys)
        let applyNow = nowProvider()
        let ordinarilyEligibleIDs = Set(state.items.filter { isOrdinarilyEligibleStrict($0, at: applyNow, savedIDs: indexCache.savedIDs) }.map(\.id))
        let liveStackIDs = Set(indexCache.stacksByID.keys)
        if let activeQueue = queue {
            let deletedFromQueue = activeQueue.retainedIDs.subtracting(liveIDs)
            if !deletedFromQueue.isEmpty {
                var updatedQueue = activeQueue
                updatedQueue.removeDeletedItems(deletedFromQueue)
                queueDispatchGeneration += 1
                queueDispatchPending = false
                queue = updatedQueue.entries.isEmpty ? nil : updatedQueue
            }
        }
        pruneExpiredOrdinaryPresentationState(eligibleIDs: ordinarilyEligibleIDs, liveStackIDs: liveStackIDs)
        if !dropShelf.isEmpty {
            let purgeNow = nowProvider()
            let purged = dropShelf.purgeLibraryItems(
                liveItemsByID: indexCache.itemsByID,
                isEligible: { [self] item in
                    isOrdinarilyEligibleStrict(item, at: purgeNow, savedIDs: indexCache.savedIDs)
                }
            )
            if purged > 0 {
                dropShelfGeneration &+= 1
            }
            // Always refresh DropShelfDragGate deadlines on apply so retention changes, pinning,
            // unpinning, or stack membership changes take effect immediately for outbound drags!
            syncDropShelfDragGate()
        }
        syncLiveDragAccessGate()
        reconcileDropShelfEnablement()
        if pendingSettings == nil && pendingSettingsWriteTasks.isEmpty {
            reconcileLaunchAtLoginToCommitted()
        }
        let queueStackGone = activeQueuePreparationStackID.map { !liveStackIDs.contains($0) } ?? false
        let queueItemGone = !activeQueuePreparationIDs.isEmpty && !activeQueuePreparationIDs.isSubset(of: ordinarilyEligibleIDs)
        if queueStackGone || queueItemGone {
            queueGeneration += 1
            activeQueuePreparationStackID = nil
            activeQueuePreparationIDs.removeAll()
            contentSlots[.queuePreparation]?.task.cancel()
        }
        if case .stack(let stackID) = libraryScope, !liveStackIDs.contains(stackID) {
            libraryScope = .recent
        }
        if case .smartCollection(let colID) = libraryScope,
           !state.effectiveSmartCollections.contains(where: { $0.id == colID }) {
            libraryScope = .recent
        }
        if let appID = sourceAppFilter, !indexCache.availableSourceApps.contains(where: { $0.id == appID }) {
            sourceAppFilter = nil
        }
        if let activeTag = tagFilter, !indexCache.allTags.contains(activeTag) {
            tagFilter = nil
        }
        let folders = Set(availableSnippetFolders)
        if let folder = snippetFolderFilter, !folders.contains(folder) {
            snippetFolderFilter = nil
        }
        if let folder = librarySnippetFolderFilter, !folders.contains(folder) {
            librarySnippetFolderFilter = nil
        }
        hydrateSynthesizedTextDragMetadataIfNeeded()
        if let pending = pendingSnippetPrompt,
           state.effectiveSnippets.first(where: { $0.id == pending.snippet.id }) != pending.snippet {
            pendingSnippetPrompt = nil
        }
        if let snippetID = selectedSnippetID, !visibleSnippets.contains(where: { $0.id == snippetID }) {
            selectedSnippetID = libraryScope == .snippets ? visibleSnippets.first?.id : nil
        }
        if let libSnippetID = librarySelectedSnippetID,
           !state.searchSnippets(librarySearchQuery, folder: librarySnippetFolderFilter).contains(where: { $0.id == libSnippetID }) {
            librarySelectedSnippetID = nil
        }
        if snapshot.manifestDurabilityUnconfirmed && snapshot.revision > lastConfirmedVaultDirSyncRevision {
            fail(VaultError.manifestDirectorySyncFailed)
        } else if snapshot.warning && !snapshot.manifestDurabilityUnconfirmed {
            fail(VaultError.garbageCollectionFailed)
        }
        if enforcementSettings.effectiveVaultLockEnabled != lastAppliedVaultLockEnabled
            || enforcementSettings.effectiveVaultLockTimeoutMinutes != lastAppliedVaultLockTimeoutMinutes {
            lastAppliedVaultLockEnabled = enforcementSettings.effectiveVaultLockEnabled
            lastAppliedVaultLockTimeoutMinutes = enforcementSettings.effectiveVaultLockTimeoutMinutes
            resetIdleLockTimer()
        }
        refreshSearch()
        refreshLibrarySearch()
        refreshSmartCollections()
        scheduleBackgroundOCRIfNeeded()
    }

    /// Prunes ordinary presentation caches (selection, thumbnails, inspector preview, explicit OCR,
    /// Combination preview, and active Export preparations/modals) against ordinarily eligible items
    /// and exact occurrences without disturbing any independently authorized active paste queue.
    private func pruneExpiredOrdinaryPresentationState(eligibleIDs: Set<UUID>, liveStackIDs: Set<UUID>) {
        fullTextIndex.prune(retaining: eligibleIDs)
        oversizedTruncatedIDs.formIntersection(eligibleIDs)
        for cachedID in Array(ocrCache.textByID.keys) where !eligibleIDs.contains(cachedID) {
            _ = ocrCache.removeCachedText(cachedID)
        }
        let filteredSearch = searchResults.filter { eligibleIDs.contains($0.id) }
        if filteredSearch.count != searchResults.count {
            searchResults = filteredSearch
            paletteOCRMatchedIDs.formIntersection(eligibleIDs)
        }
        let filteredLibSearch = librarySearchResults.filter { eligibleIDs.contains($0.id) }
        if filteredLibSearch.count != librarySearchResults.count {
            librarySearchResults = filteredLibSearch
            librarySearchMatchIDs.formIntersection(eligibleIDs)
            libraryOCRMatchedIDs.formIntersection(eligibleIDs)
        }
        let nextSelected = selectedIDs.intersection(eligibleIDs)
        if nextSelected != selectedIDs { selectedIDs = nextSelected }
        let nextOrder = selectionOrder.filter { nextSelected.contains($0) }
        if nextOrder != selectionOrder { selectionOrder = nextOrder }
        pruneCardThumbnails(retaining: eligibleIDs)
        if let inspected = libraryInspectedItemID, !eligibleIDs.contains(inspected) {
            libraryInspectedItemID = nil
        }
        if let target = previewTargetID, (!eligibleIDs.contains(target) || (!selectedIDs.contains(target) && libraryInspectedItemID != target)) {
            clearPreviewState()
        } else if selectedIDs.isEmpty && libraryInspectedItemID == nil && (previewPayload != nil || previewThumbnailData != nil || previewTargetID != nil) {
            clearPreviewState()
        }
        if let explicit = explicitOCRResult {
            let liveExplicit = indexCache.itemsByID[explicit.itemID]
            if liveExplicit?.fingerprint != explicit.fingerprint
                || liveExplicit?.occurrenceToken != explicit.occurrence
                || !eligibleIDs.contains(explicit.itemID) {
                explicitOCRResult = nil
            }
        }
        let combineStackGone = activeCombinationStackID.map { !liveStackIDs.contains($0) } ?? false
        let combineItemGone = (!activeCombinationItemIDs.isEmpty && !activeCombinationItemIDs.isSubset(of: eligibleIDs))
            || activeCombinationOccurrences.contains { reqID, reqOcc in
                guard let live = indexCache.itemsByID[reqID] else { return true }
                return live.occurrenceToken != reqOcc || !eligibleIDs.contains(reqID)
            }
        if combineStackGone || combineItemGone {
            clearCombinationState()
        }
        let exportStackGone = activeExportStackID.map { !liveStackIDs.contains($0) } ?? false
        let exportItemGone = (!activeExportItemIDs.isEmpty && !activeExportItemIDs.isSubset(of: eligibleIDs))
            || activeExportOccurrences.contains { reqID, reqOcc in
                guard let live = indexCache.itemsByID[reqID] else { return true }
                return live.occurrenceToken != reqOcc || !eligibleIDs.contains(reqID)
            }
        if exportStackGone || exportItemGone {
            exportGeneration += 1
            activeExportStackID = nil
            activeExportItemIDs.removeAll()
            activeExportOccurrences.removeAll()
            contentSlots[.exportPreparation]?.task.cancel()
            dismissActiveExportModal()
        }
    }
    /// Clears selection and pending selection-dependent work if an item was hidden by a view filter.
    func reconcilePaletteSelectionToVisible() {
        let visible = Set(visibleItems.map(\.id))
        if !selectedIDs.isSubset(of: visible) {
            reconcileVisibleSelection(allowedIDs: visible)
        }
    }
    func clearPreviewIfNoSelection() {
        if selectedItems.isEmpty && libraryInspectedItemID == nil { clearPreviewState() }
    }
    func clearSelectionIfMatching(_ id: UUID) {
        guard selectedIDs == [id] else { return }
        reconcileVisibleSelection(allowedIDs: [], reset: true)
    }
    func currentSecretIgnoreConfiguration() -> SecretIgnoreConfiguration {
        let presets: [String]
        let rules: [ContentIgnoreRule]
        let maxCompiledRules: Int
        if shouldRedactPublishedState {
            presets = Array(Set(enforcementSettings.effectiveEnabledSecretIgnorePresetIDs)).sorted()
            rules = enforcementSettings.effectiveCustomIgnoreRules
            maxCompiledRules = ContentIgnoreRule.maxRules
        } else if pendingSettings != nil {
            // While a settings write is still pending FIFO commit, enforce the conservative union
            // of BOTH committed (`lastCommittedSettings`) and requested (`state.settings`) rules so
            // tightening takes effect immediately while an uncommitted relaxation can never admit
            // content that would survive a storage rollback. Put committed rules FIRST and allow
            // up to 64 compiled rules transiently so a 32-rule replacement never truncates committed rules.
            let committedPresets = lastCommittedSettings.effectiveEnabledSecretIgnorePresetIDs
            let requestedPresets = state.settings.effectiveEnabledSecretIgnorePresetIDs
            presets = Array(Set(committedPresets).union(requestedPresets)).sorted()
            let committedRules = lastCommittedSettings.effectiveCustomIgnoreRules
            let requestedRules = state.settings.effectiveCustomIgnoreRules
            if committedRules == requestedRules {
                rules = requestedRules
                maxCompiledRules = ContentIgnoreRule.maxRules
            } else {
                var mergedRules = committedRules
                var coveredPatterns = Set(mergedRules.filter(\.isEnabled).map { $0.pattern.lowercased() })
                for requestedRule in requestedRules where requestedRule.isEnabled {
                    if coveredPatterns.insert(requestedRule.pattern.lowercased()).inserted {
                        mergedRules.append(requestedRule)
                    }
                }
                rules = mergedRules
                maxCompiledRules = ContentIgnoreRule.maxRules * 2
            }
        } else {
            presets = Array(Set(state.settings.effectiveEnabledSecretIgnorePresetIDs)).sorted()
            rules = state.settings.effectiveCustomIgnoreRules
            maxCompiledRules = ContentIgnoreRule.maxRules
        }
        if presets != lastAppliedSecretPresetIDs || rules != lastAppliedCustomIgnoreRules {
            lastAppliedSecretPresetIDs = presets
            lastAppliedCustomIgnoreRules = rules
            secretPolicyRevision &+= 1
            cachedSecretIgnoreConfig = SecretIgnoreConfiguration(
                revision: secretPolicyRevision,
                presetIDs: presets,
                customRules: rules,
                maxCompiledCustomRules: maxCompiledRules
            )
        }
        return cachedSecretIgnoreConfig
    }

    private func syncCapturePolicy() {
        let active = shouldRedactPublishedState ? enforcementSettings : state.settings
        pasteboardService.policy.byteLimit = min(max(1, active.captureByteLimit), CapturePolicy.maxByteLimit)
        pasteboardService.policy.skippedKinds = active.effectiveSkippedCaptureKinds
        monitor.exclusions = active.excludedBundleIdentifiers
        monitor.secretIgnore = currentSecretIgnoreConfiguration()
        let allowlist = active.effectiveDirectPasteAllowlist.filter { !PasteTargetLists.isHardDenied($0) }
        targetService.configure(
            enabled: active.directPasteEnabled && !shouldRedactPublishedState,
            mode: active.effectiveDirectPasteMode,
            allowlist: allowlist,
            denylist: active.effectiveDirectPasteDenylist
        )
        if !active.directPasteEnabled || shouldRedactPublishedState {
            clearPaletteTarget(invalidate: true)
        }
        syncAutomationRevocationGenerations()
    }
    private func pruneCardThumbnails(retaining liveIDs: Set<UUID>) {
        let stale = Set(cardThumbnails.keys).subtracting(liveIDs)
        for id in stale {
            cardThumbnails.removeValue(forKey: id)
            if let bytes = cardThumbnailBytes.removeValue(forKey: id) { cardThumbnailTotalBytes = max(0, cardThumbnailTotalBytes - bytes) }
        }
        if !stale.isEmpty { cardThumbnailOrder.removeAll { stale.contains($0) } }
        if !pendingThumbnailIDs.isEmpty {
            pendingThumbnailIDs.removeAll { !liveIDs.contains($0) }
            pendingThumbnailSet = Set(pendingThumbnailIDs)
        }
    }
    private var effectiveUpdateChecksEnabled: Bool {
        lastCommittedSettings.updateChecksEnabled && (pendingSettings?.updateChecksEnabled ?? true)
    }
    /// Background OCR requires BOTH committed consent and no pending opt-out so disabling OCR
    /// cannot be restarted by another snapshot or power notification while the write commits.
    private var effectiveAutomaticImageOCREnabledForWork: Bool {
        lastCommittedSettings.effectiveAutomaticImageOCREnabled
            && (pendingSettings?.effectiveAutomaticImageOCREnabled ?? true)
    }
    /// Cancels all in-flight settings writes and reconciles synchronous external side effects
    /// (such as Launch at Login registration) back to the authoritative committed settings.
    @discardableResult
    private func cancelPendingSettingsAndReconcileExternalEffects() -> Bool {
        let hadPending = pendingSettings != nil || !pendingSettingsWriteTasks.isEmpty
        if hadPending {
            settingsGeneration += 1
            for task in pendingSettingsWriteTasks.values { task.cancel() }
            settingsWriteTask?.cancel()
        }
        pendingSettings = nil
        pendingSettingsTouchesCapture = false
        pendingSettingsPausedMonitor = false
        syncAutomationRevocationGenerations()
        reconcileLaunchAtLoginToCommitted()
        return hadPending
    }

    private func fail(_ error: Error, incompleteOperation: Bool = false) {
        captureControlGeneration += 1
        recoveryGeneration += 1
        recoveryDiagnostic = Self.diagnosticText(for: error)
        if (error as? VaultError) == .storageLimit || (error as? LibraryError) == .savedStorageFull || (error as? LibraryError) == .manifestTooLarge {
            recoveryKind = .storageFull
            recoveryMessage = String(localized: "The managed storage budget is full, including encrypted metadata and transaction space. Pins and stacks have been preserved. Open Settings to clear recent history or Saved Stacks to remove items you no longer need, then retry capture.", bundle: L10n.bundle)
        } else if (error as? VaultError) == .garbageCollectionFailed || (error as? VaultError) == .manifestDirectorySyncFailed {
            recoveryKind = .cleanupFailed
            if (error as? VaultError) == .manifestDirectorySyncFailed {
                recoveryMessage = incompleteOperation
                    ? String(localized: "Winnel reclaimed space, but couldn't confirm the updated storage directory on disk. Your latest change wasn't saved yet and capture is paused. Retry to finish.", bundle: L10n.bundle)
                    : String(localized: "Your change was written, but Winnel couldn't confirm the updated storage directory on disk. Capture is paused. Retry to finish.", bundle: L10n.bundle)
            } else {
                recoveryMessage = incompleteOperation
                    ? String(localized: "Winnel reclaimed space, but couldn't finish removing old encrypted files. Your latest change wasn't saved yet and capture is paused. Retry to finish cleanup.", bundle: L10n.bundle)
                    : String(localized: "Your change was saved, but Winnel couldn't finish removing old encrypted files. Capture is paused. Retry to finish the cleanup.", bundle: L10n.bundle)
            }
        } else if (error as? VaultError) == .unsupportedVersion || (error as? ManifestCodecError) == .unsupportedVersion {
            recoveryKind = .unsupportedVersion
            libraryReady = false
            invalidateOpenEditorsForLifecycle()
            recoveryMessage = String(localized: "This library was saved by a newer version of Winnel. Update Winnel to open it safely without losing data.", bundle: L10n.bundle)
        } else if (error as? VaultError) == .partialReset {
            recoveryKind = .partialReset
            libraryReady = false
            invalidateOpenEditorsForLifecycle()
            recoveryMessage = String(localized: "Library reset stopped before every encrypted file could be removed. Some earlier data may already have been deleted. Run Erase Library again to finish cleaning up.", bundle: L10n.bundle)
        } else {
            let unreadable = Self.makesLibraryUnreadable(error)
            recoveryKind = unreadable ? .unreadable : .actionFailed
            if unreadable { libraryReady = false; invalidateOpenEditorsForLifecycle() }
            recoveryMessage = unreadable ? String(localized: "Encrypted storage is unavailable or needs recovery. Existing saved content has been preserved. Retry, export the encrypted recovery files, or explicitly reset app data.", bundle: L10n.bundle) : String(localized: "The action could not finish. Existing content is preserved. Check storage and try again.", bundle: L10n.bundle)
        }
        if isHardRecovery { clearDropShelfForLifecycle(hidePanel: true) }
        invalidateContentOperations()
        cancelPendingSettingsAndReconcileExternalEffects()
        shortcutValidationMessage = nil
        lastShortcutErrorMessage = nil
        lastShortcutStatus = nil
        activeCombinationStackID = nil
        activeExportStackID = nil
        updateSettingsOnly(lastCommittedSettings)
        syncCapturePolicy()
        if let onSettingsRollback { onSettingsRollback(state.settings) } else { onSettingsChanged?(state.settings) }
        monitor.pause()
        status = String(localized: "Capture paused: action or storage failed.", bundle: L10n.bundle)
    }
    /// Errors that mean the library can't be trusted as read: a sealed vault failure, a Keychain
    /// error, a refused write, or an authenticated manifest that doesn't decode.
    nonisolated static func makesLibraryUnreadable(_ error: Error) -> Bool {
        error is VaultError || error is KeychainVaultError || error is RepositoryWriteRefused || error is DecodingError || error is ManifestCodecError
    }
    /// Stable, non-secret diagnostic string for Recovery Details; never includes local paths or user data.
    nonisolated static func diagnosticText(for error: Error) -> String {
        if let keychain = error as? KeychainVaultError { return keychain.diagnosticCode }
        if let vault = error as? VaultError { return vault.diagnosticCode }
        if let codec = error as? ManifestCodecError { return "manifest.\(codec)" }
        if error is RepositoryWriteRefused { return "repository.writeRefused" }
        if let decoding = error as? DecodingError {
            switch decoding {
            case .keyNotFound: return "manifest.decoding.keyNotFound"
            case .valueNotFound: return "manifest.decoding.valueNotFound"
            case .typeMismatch: return "manifest.decoding.typeMismatch"
            case .dataCorrupted: return "manifest.decoding.dataCorrupted"
            @unknown default: return "manifest.decoding.unknown"
            }
        }
        if let library = error as? LibraryError { return "library.\(library)" }
        let ns = error as NSError
        return "error.\(ns.domain) (\(ns.code))"
    }
    private func perform(
        confirmedRemoval: Bool = false,
        allowDuringSuspension: Bool = false,
        captureStopResumeGeneration: Int? = nil,
        invalidAnnotationMessage: String? = nil,
        onComplete: (@MainActor () -> Void)? = nil,
        _ change: @escaping @Sendable (inout LibraryState) throws -> Void,
        success: String? = nil
    ) {
        if !allowDuringSuspension { guard !shuttingDown else { onComplete?(); return } }
        let lockedForOp = allowDuringSuspension ? editsLockedExcludingLock : editsLocked
        guard !lockedForOp else {
            onComplete?()
            status = String(localized: "Edits are locked until Winnel can open your library.", bundle: L10n.bundle)
            return
        }
        let mutationGen = mutationAuthorizationGeneration
        let removalGen = nonShutdownLifecycleGeneration
        trackMutationTask(confirmedRemoval: confirmedRemoval || allowDuringSuspension) { [weak self] in
            defer { onComplete?() }
            guard let self else { return }
            guard let repository = self.repository else { self.status = String(localized: "Storage is not ready.", bundle: L10n.bundle); return }
            do {
                let snapshot = try await repository.mutate(isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        if allowDuringSuspension {
                            guard !self.editsLockedExcludingLock else { return false }
                            if let expectedResumeGen = captureStopResumeGeneration {
                                return self.captureResumeGeneration == expectedResumeGen
                            }
                            return true
                        }
                        if confirmedRemoval {
                            return !self.lifecycleSuspended && !self.editsLocked && self.nonShutdownLifecycleGeneration == removalGen
                        }
                        return !self.shuttingDown && !self.lifecycleSuspended && !self.editsLocked && self.mutationAuthorizationGeneration == mutationGen
                    }
                }, change)
                self.apply(snapshot)
                if !snapshot.warning, let success, !self.isLibraryLocked { self.status = success }
            } catch let transition as RepositoryTransitionError {
                self.apply(transition.snapshot)
                if !(transition.cause is CancellationError) {
                    let genMatches = allowDuringSuspension || (confirmedRemoval ? (self.nonShutdownLifecycleGeneration == removalGen) : (self.mutationAuthorizationGeneration == mutationGen))
                    if genMatches || Self.makesLibraryUnreadable(transition.cause) {
                        self.fail(transition.cause, incompleteOperation: transition.incompleteOperation)
                    }
                }
            } catch LibraryError.invalidAnnotation where invalidAnnotationMessage != nil {
                self.status = invalidAnnotationMessage!
            } catch LibraryError.manifestTooLarge {
                self.status = String(localized: "That edit exceeds Winnel's encrypted metadata limit. Shorten notes/snippets or remove older entries first.", bundle: L10n.bundle)
            } catch is CancellationError {
                return
            } catch {
                let genMatches = allowDuringSuspension || (confirmedRemoval ? (self.nonShutdownLifecycleGeneration == removalGen) : (self.mutationAuthorizationGeneration == mutationGen))
                if genMatches || Self.makesLibraryUnreadable(error) {
                    self.fail(error)
                }
            }
        }
    }
    private func capture(_ payload: ClipPayload, source: SourceApplication) {
        let effectiveCaptureSettings = isLibraryLocked ? enforcementSettings : state.settings
        guard effectiveCaptureSettings.captureEnabled, recoveryMessage == nil, captureState == .active, !shuttingDown else { return }
        if isLibraryLocked && effectiveCaptureSettings.effectivePauseCaptureWhileLocked { return }
        guard captureTask == nil else {
            status = String(localized: "Skipped a clipboard change while the previous capture is saving.", bundle: L10n.bundle)
            return
        }
        let ids = queue?.retainedIDs ?? []
        let generation = captureControlGeneration
        captureTask = Task {
            defer { captureTask = nil }
            guard generation == captureControlGeneration, captureState == .active, let repository else { return }
            do {
                let snapshot = try await repository.ingest(payload, source: source, now: Date(), sessionIDs: ids, isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        let pauseLocked = self.isLibraryLocked && self.enforcementSettings.effectivePauseCaptureWhileLocked
                        return generation == self.captureControlGeneration && self.captureState == .active && !self.lifecycleSuspended && !self.shuttingDown && self.recoveryMessage == nil && !pauseLocked
                    }
                })
                apply(snapshot)
                if !snapshot.warning, generation == captureControlGeneration, captureState == .active, !isLibraryLocked {
                    status = String(localized: "Capture active.", bundle: L10n.bundle)
                }
            } catch let transition as RepositoryTransitionError {
                apply(transition.snapshot)
                if !(transition.cause is CancellationError) { fail(transition.cause, incompleteOperation: transition.incompleteOperation) }
            } catch LibraryError.captureKindFiltered {
                if generation == captureControlGeneration, captureState == .active, !isLibraryLocked {
                    status = String(localized: "Last copy skipped by your capture type rules.", bundle: L10n.bundle)
                }
            } catch is CancellationError {
                return
            } catch {
                fail(error)
            }
        }
    }
    private enum SearchSurface { case palette, library }

    /// Joins active background full-text search & hydration in deterministic tests without polling/sleeps.
    func waitForFullTextHydration() async {
        await searchTask?.value
        await librarySearchTask?.value
    }

    var fullTextCachedCount: Int { fullTextIndex.cachedCount }
    var fullTextEstimatedBytes: Int { fullTextIndex.totalEstimatedBytes }

    /// Runs off-MainActor full-text scoring + streaming single-item FIFO hydration for one search surface.
    /// Guarantees:
    /// 1. Long-text scoring never blocks MainActor (runs in `Task.detached`).
    /// 2. Each worker owns a unique `UUID` so a canceled worker's `defer` can never clear a replacement handle.
    /// 3. Cache overflow / oversized items preserve their exact `SearchEngine.RankedMatch` scores for the
    ///    active query without evicting earlier entries cached during the same cold scan.
    /// 4. Clearing or switching away cancels hydration immediately.
    private func launchSurfaceSearch(surface: SearchSurface, trimmedQuery: String, parsed: SearchQuery) {
        let workerID = UUID()
        let startCacheGen = indexCacheGeneration
        let startContentGen = contentGeneration
        let indexGen = fullTextIndex.generation

        let startNow = nowProvider()
        let savedIDs = indexCache.savedIDs
        let itemsSnapshot = indexCache.allSorted.filter { isOrdinarilyEligibleStrict($0, at: startNow, savedIDs: savedIDs) }
        let eligibleSnapshotIDs = Set(itemsSnapshot.map(\.id))
        let itemsByID = indexCache.itemsByID
        let stackNames = indexCache.stackNamesByItemID
        let truncatedIDs = indexCache.truncatedItemIDs.filter { eligibleSnapshotIDs.contains($0) }
        let cachedTextSnapshot = fullTextIndex.searchableTextByID.filter { eligibleSnapshotIDs.contains($0.key) }
        let cachedOCRSnapshot = ocrCache.textByID.filter { eligibleSnapshotIDs.contains($0.key) }
        let ocrRev = ocrCache.revision
        let uncachedIDs = fullTextIndex.uncachedIDs(from: truncatedIDs)
        let shouldDebounceOversizedOnly = !uncachedIDs.isEmpty
            && !oversizedTruncatedIDs.isEmpty
            && uncachedIDs.allSatisfy { oversizedTruncatedIDs.contains($0) }
        let repo = repository

        switch surface {
        case .palette:
            paletteSearchWorkerID = workerID
            searchTask?.cancel()
            paletteSearchComplete = false
        case .library:
            librarySearchWorkerID = workerID
            librarySearchTask?.cancel()
            librarySearchComplete = false
        }

        let task = Task { [weak self] in
            guard let self else { return }
            @MainActor func isCurrentWorker() -> Bool {
                guard !Task.isCancelled,
                      self.contentOperationIsCurrent(startContentGen),
                      self.indexCacheGeneration == startCacheGen,
                      self.fullTextIndex.generation == indexGen,
                      self.ocrCache.revision == ocrRev else { return false }
                switch surface {
                case .palette:
                    return self.paletteSearchWorkerID == workerID
                        && self.libraryScope != .snippets
                        && self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedQuery
                case .library:
                    return self.librarySearchWorkerID == workerID
                        && !self.libraryViewingSnippets
                        && self.librarySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedQuery
                }
            }
            defer {
                switch surface {
                case .palette:
                    if self.paletteSearchWorkerID == workerID { self.searchTask = nil }
                case .library:
                    if self.librarySearchWorkerID == workerID { self.librarySearchTask = nil }
                }
            }

            let prepared = SearchEngine.prepare(parsed: parsed)
            let stateOffsets = self.indexCache.stateOffsetByID
            // Step 1: Score all metadata + already-cached full texts + OCR text OFF the MainActor.
            let initialResult: ([UUID: SearchEngine.RankedMatch], [UUID]) = await Task.detached(priority: .userInitiated) {
                let matches = SearchEngine.rank(
                    prepared: prepared,
                    items: itemsSnapshot,
                    stackNamesByItemID: stackNames,
                    savedIDs: savedIDs,
                    fullTextByID: cachedTextSnapshot,
                    ocrTextByID: cachedOCRSnapshot,
                    originalOffsetsByID: stateOffsets
                )
                var byID: [UUID: SearchEngine.RankedMatch] = [:]
                byID.reserveCapacity(matches.count)
                var cachedHits: [UUID] = []
                for m in matches {
                    byID[m.item.id] = m
                    if cachedTextSnapshot[m.item.id] != nil { cachedHits.append(m.item.id) }
                }
                return (byID, cachedHits)
            }.value

            guard isCurrentWorker() else { return }
            var rankedByID = initialResult.0
            for hitID in initialResult.1 {
                self.fullTextIndex.touch(hitID)
            }

            @MainActor func publish(complete: Bool) {
                let publishNow = self.nowProvider()
                let liveSaved = self.indexCache.savedIDs
                let liveRanked = rankedByID.values.filter { match in
                    guard let live = self.indexCache.itemsByID[match.item.id],
                          live.occurrenceToken == match.item.occurrenceToken else { return false }
                    return self.isOrdinarilyEligibleStrict(live, at: publishNow, savedIDs: liveSaved)
                }
                let detailed = SearchEngine.sortRankedDetailed(liveRanked, lastUserCopyID: self.state.lastUserCopyID)
                let sorted = detailed.map(\.item)
                let ocrHitIDs = Set(detailed.filter(\.matchedInOCR).map(\.item.id))
                switch surface {
                case .palette:
                    self.searchResults = sorted
                    self.paletteOCRMatchedIDs = ocrHitIDs
                    if complete {
                        self.paletteSearchComplete = true
                        self.autoSelectFirstIfPending()
                    }
                case .library:
                    self.librarySearchResults = sorted
                    self.librarySearchMatchIDs = Set(sorted.map(\.id))
                    self.libraryOCRMatchedIDs = ocrHitIDs
                    if complete {
                        self.librarySearchComplete = true
                    }
                }
            }

            guard let repo, !uncachedIDs.isEmpty else {
                publish(complete: true)
                return
            }
            publish(complete: false)

            if shouldDebounceOversizedOnly {
                try? await Task.sleep(for: .milliseconds(90))
                guard isCurrentWorker() else { return }
            }

            // Step 2: Stream uncached truncated items one at a time, releasing FIFO between reads,
            // scoring each item off-MainActor, and caching only while room remains (never evicting
            // earlier entries from the same scan).
            var dirty = false
            var processedSincePublish = 0
            for id in uncachedIDs {
                guard isCurrentWorker() else { return }
                guard let item = itemsByID[id],
                      let liveBefore = self.indexCache.itemsByID[id],
                      liveBefore.occurrenceToken == item.occurrenceToken,
                      self.isOrdinarilyEligibleStrict(liveBefore, at: self.nowProvider(), savedIDs: self.indexCache.savedIDs) else {
                    rankedByID.removeValue(forKey: id)
                    continue
                }
                let textForItem: String?
                if self.fullTextIndex.isCached(id) {
                    self.fullTextIndex.touch(id)
                    textForItem = self.fullTextIndex.searchableTextByID[id]
                } else {
                    let fetched: (text: String?, plainText: String?, explicitURL: String?, revision: Int)?
                    do {
                        fetched = try await repo.payloadTextForSearch(id, expectedOccurrence: item.occurrenceToken)
                    } catch is CancellationError {
                        return
                    } catch {
                        if self.contentOperationIsCurrent(startContentGen) { self.fail(error) }
                        return
                    }
                    guard isCurrentWorker() else { return }
                    guard let fetched else {
                        rankedByID.removeValue(forKey: id)
                        continue
                    }
                    guard let liveAfter = self.indexCache.itemsByID[id],
                          liveAfter.occurrenceToken == item.occurrenceToken,
                          self.isOrdinarilyEligibleStrict(liveAfter, at: self.nowProvider(), savedIDs: self.indexCache.savedIDs) else {
                        rankedByID.removeValue(forKey: id)
                        continue
                    }
                    textForItem = fetched.text
                    let stored = self.fullTextIndex.storeIfRoom(fetched.text, plainText: fetched.plainText, explicitURL: fetched.explicitURL, for: id)
                    if !stored && FullTextSearchIndex.estimatedMemoryBytes(for: fetched.text, plainText: fetched.plainText, explicitURL: fetched.explicitURL) > self.fullTextIndex.maxSingleEntryBytes {
                        self.oversizedTruncatedIDs.insert(id)
                    }
                }

                if let hydratedText = textForItem, !hydratedText.isEmpty {
                    let itemStacks = stackNames[id] ?? []
                    let itemOCR = cachedOCRSnapshot[id] ?? item.ocrText
                    let itemOffset = stateOffsets[id] ?? 0
                    let match: SearchEngine.RankedMatch? = await Task.detached(priority: .userInitiated) {
                        SearchEngine.rankItem(
                            item,
                            prepared: prepared,
                            itemStacks: itemStacks,
                            savedIDs: savedIDs,
                            hydratedText: hydratedText,
                            ocrText: itemOCR,
                            originalOffset: itemOffset
                        )
                    }.value
                    guard isCurrentWorker() else { return }
                    guard let liveAfterRank = self.indexCache.itemsByID[id],
                          liveAfterRank.occurrenceToken == item.occurrenceToken,
                          self.isOrdinarilyEligibleStrict(liveAfterRank, at: self.nowProvider(), savedIDs: self.indexCache.savedIDs) else {
                        rankedByID.removeValue(forKey: id)
                        self.fullTextIndex.remove(id)
                        continue
                    }
                    if let match {
                        let existing = rankedByID[id]
                        let shouldReplace = existing == nil
                            || match.minTier > existing!.minTier
                            || (match.minTier == existing!.minTier && match.totalTier > existing!.totalTier)
                            || (match.minTier == existing!.minTier && match.totalTier == existing!.totalTier && match.matchedInOCR != existing!.matchedInOCR)
                        if shouldReplace {
                            rankedByID[id] = match
                            dirty = true
                        }
                    }
                }

                processedSincePublish += 1
                if dirty && processedSincePublish >= 16 {
                    processedSincePublish = 0
                    dirty = false
                    publish(complete: false)
                }
            }

            guard isCurrentWorker() else { return }
            publish(complete: true)
        }

        switch surface {
        case .palette: searchTask = task
        case .library: librarySearchTask = task
        }
    }

    private func refreshSearch() {
        searchTask?.cancel()
        searchTask = nil
        paletteSearchWorkerID = UUID()
        paletteSearchGeneration += 1
        guard libraryScope != .snippets else { searchResults = []; paletteOCRMatchedIDs = []; paletteSearchComplete = true; autoSelectPending = false; return }
        let query = searchQuery
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lifecycleSuspended, !shuttingDown, !editsLocked else { searchResults = []; paletteOCRMatchedIDs = []; paletteSearchComplete = true; autoSelectPending = false; return }
        let searchNow = nowProvider()
        let savedIDs = indexCache.savedIDs
        let eligibleRecent = indexCache.recentSorted.filter { isOrdinarilyEligibleStrict($0, at: searchNow, savedIDs: savedIDs) }
        if trimmed.isEmpty {
            searchResults = eligibleRecent
            paletteOCRMatchedIDs = []
            paletteSearchComplete = true
            autoSelectFirstIfPending()
            return
        }
        let parsed = SearchQuery.parse(trimmed)
        if parsed.isEmpty {
            searchResults = eligibleRecent
            paletteOCRMatchedIDs = []
            paletteSearchComplete = true
            autoSelectFirstIfPending()
            return
        }
        let eligibleAll = indexCache.allSorted.filter { isOrdinarilyEligibleStrict($0, at: searchNow, savedIDs: savedIDs) }
        let eligibleIDs = Set(eligibleAll.map(\.id))
        let needsFullText = parsed.needsFullPayloadText && indexCache.truncatedItemIDs.contains(where: { eligibleIDs.contains($0) })
        if !needsFullText {
            let detailed = SearchEngine.searchDetailed(
                parsed: parsed,
                items: eligibleAll,
                stackNamesByItemID: indexCache.stackNamesByItemID,
                savedIDs: savedIDs,
                ocrTextByID: ocrCache.textByID,
                lastUserCopyID: state.lastUserCopyID,
                originalOffsetsByID: indexCache.stateOffsetByID
            )
            searchResults = detailed.map(\.item)
            paletteOCRMatchedIDs = Set(detailed.filter(\.matchedInOCR).map(\.item.id))
            paletteSearchComplete = true
            let workerID = UUID()
            paletteSearchWorkerID = workerID
            // Defer auto-selection by one task turn so explicit user selection right after query
            // change still takes precedence while skipping repository FIFO contention.
            searchTask = Task { [weak self] in
                defer { if self?.paletteSearchWorkerID == workerID { self?.searchTask = nil } }
                await Task.yield()
                guard let self, !Task.isCancelled, self.paletteSearchWorkerID == workerID,
                      self.searchQuery == query, self.libraryScope != .snippets else { return }
                self.autoSelectFirstIfPending()
            }
            return
        }
        // Fast metadata-only provisional preview while off-MainActor full-text scoring + hydration runs.
        let provisional = SearchEngine.searchDetailed(
            parsed: parsed,
            items: eligibleAll,
            stackNamesByItemID: indexCache.stackNamesByItemID,
            savedIDs: savedIDs,
            ocrTextByID: ocrCache.textByID,
            lastUserCopyID: state.lastUserCopyID,
            originalOffsetsByID: indexCache.stateOffsetByID
        )
        searchResults = provisional.map(\.item)
        paletteOCRMatchedIDs = Set(provisional.filter(\.matchedInOCR).map(\.item.id))
        launchSurfaceSearch(surface: .palette, trimmedQuery: trimmed, parsed: parsed)
    }

    private func refreshLibrarySearch() {
        librarySearchTask?.cancel()
        librarySearchTask = nil
        librarySearchWorkerID = UUID()
        librarySearchGeneration += 1
        guard !libraryViewingSnippets else { librarySearchResults = []; librarySearchMatchIDs = []; libraryOCRMatchedIDs = []; librarySearchComplete = true; return }
        let trimmed = librarySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !lifecycleSuspended, !shuttingDown, !editsLocked else {
            librarySearchResults = []
            librarySearchMatchIDs = []
            libraryOCRMatchedIDs = []
            librarySearchComplete = true
            return
        }
        let parsed = SearchQuery.parse(trimmed)
        if parsed.isEmpty {
            librarySearchResults = []
            librarySearchMatchIDs = []
            libraryOCRMatchedIDs = []
            librarySearchComplete = true
            return
        }
        let searchNow = nowProvider()
        let savedIDs = indexCache.savedIDs
        let eligibleAll = indexCache.allSorted.filter { isOrdinarilyEligibleStrict($0, at: searchNow, savedIDs: savedIDs) }
        let eligibleIDs = Set(eligibleAll.map(\.id))
        let needsFullText = parsed.needsFullPayloadText && indexCache.truncatedItemIDs.contains(where: { eligibleIDs.contains($0) })
        if !needsFullText {
            let detailed = SearchEngine.searchDetailed(
                parsed: parsed,
                items: eligibleAll,
                stackNamesByItemID: indexCache.stackNamesByItemID,
                savedIDs: savedIDs,
                ocrTextByID: ocrCache.textByID,
                lastUserCopyID: state.lastUserCopyID,
                originalOffsetsByID: indexCache.stateOffsetByID
            )
            let immediate = detailed.map(\.item)
            librarySearchResults = immediate
            librarySearchMatchIDs = Set(immediate.map(\.id))
            libraryOCRMatchedIDs = Set(detailed.filter(\.matchedInOCR).map(\.item.id))
            librarySearchComplete = true
            return
        }
        let provisional = SearchEngine.searchDetailed(
            parsed: parsed,
            items: eligibleAll,
            stackNamesByItemID: indexCache.stackNamesByItemID,
            savedIDs: savedIDs,
            ocrTextByID: ocrCache.textByID,
            lastUserCopyID: state.lastUserCopyID,
            originalOffsetsByID: indexCache.stateOffsetByID
        )
        let items = provisional.map(\.item)
        librarySearchResults = items
        librarySearchMatchIDs = Set(items.map(\.id))
        libraryOCRMatchedIDs = Set(provisional.filter(\.matchedInOCR).map(\.item.id))
        launchSurfaceSearch(surface: .library, trimmedQuery: trimmed, parsed: parsed)
    }
    private var previewDemandActive: Bool {
        palettePreviewVisible || libraryInspectedItemID != nil || (previewPayload != nil && previewTargetID != nil)
    }
    /// Preview demand specifically for Palette navigation/auto-selection; an open Library
    /// inspector alone must never cause Palette arrows to eagerly load payloads.
    private var palettePreviewDemandActive: Bool {
        palettePreviewVisible || (previewPayload != nil && previewTargetID != nil && libraryInspectedItemID == nil)
    }
    /// A changed query or a newly opened palette has already revoked the previous selection.
    /// Once the results for that query publish, select the first one unless the user chose.
    private func autoSelectFirstIfPending() {
        guard autoSelectPending else { return }
        autoSelectPending = false
        guard selectedIDs.isEmpty, let first = visibleItems.first else { return }
        selectedIDs = [first.id]; selectionOrder = [first.id]; selectionCursorID = first.id
        if palettePreviewDemandActive { loadPreview(first.id) }
    }
    /// Starts each palette session from the newest visible item. Pending selection-dependent
    /// work from the previous session is revoked even when the query is already empty;
    /// an established queue keeps its approved snapshot.
    func prepareForPaletteOpen() {
        recordUserActivity()
        clearStackDropFeedback()
        palettePreviewVisible = false
        selectionCursorID = nil
        reconcileVisibleSelection(allowedIDs: [], reset: true)
        if searchQuery.isEmpty { autoSelectPending = true; refreshSearch() } else { searchQuery = "" }
        if libraryScope == .snippets { selectedSnippetID = visibleSnippets.first?.id }
        paletteOpenCount += 1
    }
    func syncSelectionCursor(_ id: UUID?) {
        selectionCursorID = id
    }
    /// Brings an already open palette forward without touching its query or selection.
    func requestPaletteFocus() {
        recordUserActivity()
        if palettePreviewDemandActive, let first = selectedItems.first?.id, first != previewTargetID { loadPreview(first) }
        paletteOpenCount += 1
    }
    /// Arrow keys from the search field move a single selection through the visible results.
    func moveVisibleSelection(by offset: Int, extend: Bool = false) {
        recordUserActivity()
        if libraryScope == .snippets {
            let snippets = visibleSnippets
            guard !snippets.isEmpty else { selectedSnippetID = nil; return }
            let current = selectedSnippetID.flatMap { id in snippets.firstIndex { $0.id == id } }
            let index = current.map { min(max($0 + offset, 0), snippets.count - 1) } ?? (offset > 0 ? 0 : snippets.count - 1)
            selectedSnippetID = snippets[index].id
            return
        }
        let items = visibleItems
        guard !items.isEmpty else { return }
        let anchorID = selectionCursorID.flatMap { id in items.contains(where: { $0.id == id }) ? id : nil } ?? selectedItems.last?.id
        let current = anchorID.flatMap { id in items.firstIndex { $0.id == id } }
        let index = current.map { min(max($0 + offset, 0), items.count - 1) } ?? (offset > 0 ? 0 : items.count - 1)
        let id = items[index].id
        selectionCursorID = id
        if extend {
            var nextIDs = selectedIDs
            var nextOrder = selectionOrder
            if !nextIDs.contains(id) {
                nextIDs.insert(id)
                if !nextOrder.contains(id) { nextOrder.append(id) }
            }
            selectedIDs = nextIDs
            selectionOrder = nextOrder
            if palettePreviewDemandActive, let first = selectedItems.first?.id, first != previewTargetID { loadPreview(first) }
            return
        }
        guard selectedIDs != [id] else { return }
        let keepPreview = palettePreviewDemandActive
        reconcileVisibleSelection(allowedIDs: [], reset: true)
        selectedIDs = [id]; selectionOrder = [id]; selectionCursorID = id
        if keepPreview { loadPreview(id) }
    }
    func jumpVisibleSelection(toEnd: Bool, extend: Bool = false) {
        recordUserActivity()
        if libraryScope == .snippets {
            let snippets = visibleSnippets
            guard !snippets.isEmpty else { selectedSnippetID = nil; return }
            selectedSnippetID = toEnd ? snippets.last?.id : snippets.first?.id
            return
        }
        let items = visibleItems
        guard let target = toEnd ? items.last : items.first else { return }
        selectionCursorID = target.id
        if extend {
            var nextIDs = selectedIDs
            var nextOrder = selectionOrder
            if !nextIDs.contains(target.id) {
                nextIDs.insert(target.id)
                if !nextOrder.contains(target.id) { nextOrder.append(target.id) }
            }
            selectedIDs = nextIDs
            selectionOrder = nextOrder
            if palettePreviewDemandActive, let first = selectedItems.first?.id, first != previewTargetID { loadPreview(first) }
            return
        }
        guard selectedIDs != [target.id] else { return }
        let keepPreview = palettePreviewDemandActive
        reconcileVisibleSelection(allowedIDs: [], reset: true)
        selectedIDs = [target.id]; selectionOrder = [target.id]; selectionCursorID = target.id
        if keepPreview { loadPreview(target.id) }
    }
    func toggleFocusedCardSelection() {
        guard libraryScope != .snippets else { return }
        let items = visibleItems
        guard !items.isEmpty else { return }
        let targetID = selectionCursorID.flatMap { id in items.contains(where: { $0.id == id }) ? id : nil } ?? selectedItems.last?.id ?? items.first?.id
        guard let id = targetID else { return }
        selectionCursorID = id
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
            selectionOrder.removeAll { $0 == id }
        } else {
            selectedIDs.insert(id)
            if !selectionOrder.contains(id) { selectionOrder.append(id) }
        }
        if palettePreviewDemandActive, let first = selectedItems.first?.id {
            loadPreview(first)
        }
    }
    func armIgnoreNextCopy(expiresAfter seconds: TimeInterval = 60) {
        guard captureState == .active else {
            status = String(localized: "Turn on and resume capture before arming Ignore Next Copy.", bundle: L10n.bundle)
            return
        }
        if monitor.armIgnoreNextCopy(expiresAfter: seconds) {
            status = Self.ignoreNextCopyArmedStatus
        }
    }
    /// Lazily hydrates canonical `plainText` for short, non-truncated multi-flavor text clips
    /// (`searchTextSynthesized == true`) into the bounded RAM `FullTextSearchIndex` independently of
    /// search so dragging them immediately exports canonical plain text. Tracked in
    /// `synthesizedTextHydrationTask` (canceled on lock/sleep/reset/shutdown), deduplicated per
    /// occurrence, and stops cleanly if `FullTextSearchIndex` reaches capacity so search is never starved.
    private func hydrateSynthesizedTextDragMetadataIfNeeded() {
        guard !shuttingDown, !lifecycleSuspended, !editsLocked, recoveryMessage == nil,
              synthesizedTextHydrationTask == nil, let repository else { return }
        // Leave headroom in FullTextSearchIndex for search hydration; skip if already near capacity.
        let capacityCeilingEntries = max(1, (fullTextIndex.maxEntries * 3) / 4)
        let capacityCeilingBytes = max(1, (fullTextIndex.maxEstimatedBytes * 3) / 4)
        guard fullTextIndex.cachedCount < capacityCeilingEntries,
              fullTextIndex.totalEstimatedBytes < capacityCeilingBytes else { return }
        let hasEligible = indexCache.allSorted.contains {
            ($0.kind == .text || $0.kind == .richText)
                && $0.searchTextSynthesized == true
                && $0.searchTextTruncated != true
                && $0.payloadByteCount <= 65_536
                && !fullTextIndex.isCached($0.id)
                && !attemptedSynthesizedDragOccurrences.contains($0.occurrenceToken)
        }
        guard hasEligible else { return }
        let startContentGen = contentGeneration
        let indexGen = fullTextIndex.generation
        let worker = Task { [weak self] in
            defer {
                if let self, self.synthesizedTextHydrationTask != nil,
                   self.contentOperationIsCurrent(startContentGen),
                   self.fullTextIndex.generation == indexGen {
                    self.synthesizedTextHydrationTask = nil
                }
            }
            while let self {
                guard !Task.isCancelled,
                      self.contentOperationIsCurrent(startContentGen),
                      self.fullTextIndex.generation == indexGen,
                      !self.shuttingDown, !self.lifecycleSuspended, !self.editsLocked,
                      self.recoveryMessage == nil,
                      self.fullTextIndex.cachedCount < capacityCeilingEntries,
                      self.fullTextIndex.totalEstimatedBytes < capacityCeilingBytes else { return }
                guard let nextItem = self.indexCache.allSorted.first(where: {
                    ($0.kind == .text || $0.kind == .richText)
                        && $0.searchTextSynthesized == true
                        && $0.searchTextTruncated != true
                        && $0.payloadByteCount <= 65_536
                        && self.isOrdinarilyEligibleStrict($0, at: self.nowProvider(), savedIDs: self.indexCache.savedIDs)
                        && !self.fullTextIndex.isCached($0.id)
                        && !self.attemptedSynthesizedDragOccurrences.contains($0.occurrenceToken)
                }) else { return }
                let occurrence = nextItem.occurrenceToken
                self.attemptedSynthesizedDragOccurrences.insert(occurrence)
                do {
                    if let fetched = try await repository.payloadTextForSearch(nextItem.id, expectedOccurrence: occurrence) {
                        guard !Task.isCancelled,
                              self.contentOperationIsCurrent(startContentGen),
                              self.fullTextIndex.generation == indexGen,
                              !self.shuttingDown, !self.lifecycleSuspended,
                              let liveAfter = self.indexCache.itemsByID[nextItem.id],
                              liveAfter.occurrenceToken == occurrence,
                              self.isOrdinarilyEligibleStrict(liveAfter, at: self.nowProvider(), savedIDs: self.indexCache.savedIDs) else { return }
                        let stored = self.fullTextIndex.storeIfRoom(fetched.text, plainText: fetched.plainText, explicitURL: fetched.explicitURL, for: nextItem.id)
                        if !stored { return }
                    }
                } catch is CancellationError {
                    return
                } catch {
                    if !Task.isCancelled, self.contentOperationIsCurrent(startContentGen) { self.fail(error) }
                    return
                }
            }
        }
        synthesizedTextHydrationTask = worker
    }
    /// One-time background backfill for legacy `.url` items lacking v2 payload metadata so future
    /// searches never re-decrypt them and outbound URL drag / Tier-1 paste labels stay accurate.
    func scheduleLegacyURLMetadataBackfillIfNeeded() {
        guard !shuttingDown, !lifecycleSuspended, !editsLocked, recoveryMessage == nil else { return }
        guard state.items.contains(where: { $0.kind == .url && $0.singleLineDirectPasteEligible == nil }) else { return }
        let mutationGen = mutationAuthorizationGeneration
        trackMutationTask { [weak self] in
            guard let self, let repository = self.repository else { return }
            do {
                if let snapshot = try await repository.backfillLegacyURLMetadataIfNeeded(isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return !self.shuttingDown && !self.lifecycleSuspended && !self.editsLocked
                            && self.recoveryMessage == nil && self.mutationAuthorizationGeneration == mutationGen
                    }
                }) {
                    self.apply(snapshot)
                }
            } catch is CancellationError {
                return
            } catch {
                if self.mutationAuthorizationGeneration == mutationGen || Self.makesLibraryUnreadable(error) {
                    self.fail(error)
                }
            }
        }
    }
    func cancelIgnoreNextCopy() {
        let consumedPending = monitor.disarmIgnoreNextCopy()
        if !consumedPending || status == Self.ignoreNextCopyArmedStatus {
            status = String(localized: "Ignore next copy canceled.", bundle: L10n.bundle)
        }
    }
    func toggleIgnoreNextCopy() {
        if ignoreNextCopyActive { cancelIgnoreNextCopy() } else { armIgnoreNextCopy() }
    }
    /// Removes the most recent captured clip. Unsaved recent copies are deleted immediately via
    /// occurrence-checked FIFO deletion; saved (pinned or stacked) items capture a dedicated
    /// `SavedDeletionApproval` snapshot so confirmation revalidates latest ID, occurrence, pin
    /// status, and affected stacks inside FIFO instead of deleting unconditionally.
    @discardableResult func removeLastCapture() -> SavedDeletionApproval? {
        guard !shuttingDown, !lifecycleSuspended else { return nil }
        guard !editsLocked else {
            status = String(localized: "Edits are locked until Winnel can open your library.", bundle: L10n.bundle)
            return nil
        }
        guard let item = lastCapturedItem else {
            status = String(localized: "No recent capture to remove.", bundle: L10n.bundle)
            return nil
        }
        if state.isSaved(item.id) {
            let approval = makeSavedDeletionApproval(for: item)
            pendingRemoveLastCaptureApproval = approval
            return approval
        }
        let occurrence = item.occurrenceToken
        let removalGen = nonShutdownLifecycleGeneration
        trackMutationTask(confirmedRemoval: true) { [weak self] in
            guard let self, let repository = self.repository else { return }
            do {
                let snapshot = try await repository.mutate(isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return !self.lifecycleSuspended && !self.editsLocked && self.nonShutdownLifecycleGeneration == removalGen
                    }
                }) { state in
                    // Require this occurrence to still be the authoritative latest capture inside FIFO.
                    guard state.lastUserCopyID == occurrence.id, !state.isSaved(occurrence.id) else { return }
                    _ = state.deleteIfUnchanged(occurrence)
                }
                let removed = !snapshot.state.items.contains(where: { $0.id == occurrence.id })
                if removed { self.invalidateContentOperations(clearOCRCache: false, cancelDrops: false) }
                self.apply(snapshot)
                if !snapshot.warning {
                    self.status = removed
                        ? String(localized: "Removed last capture.", bundle: L10n.bundle)
                        : String(localized: "Last capture changed or was saved before removal.", bundle: L10n.bundle)
                }
            } catch is CancellationError {
                return
            } catch {
                if self.nonShutdownLifecycleGeneration == removalGen || Self.makesLibraryUnreadable(error) {
                    self.fail(error)
                }
            }
        }
        return nil
    }
    /// Confirms removal of a saved (pinned/stacked) last capture only if it is STILL the latest
    /// capture with the exact reviewed occurrence, pin state, and affected stacks inside FIFO.
    func confirmRemoveLastCapture(_ approval: SavedDeletionApproval) {
        if pendingRemoveLastCaptureApproval?.id == approval.id {
            pendingRemoveLastCaptureApproval = nil
        }
        guard !shuttingDown, !lifecycleSuspended else { return }
        guard !editsLocked else {
            status = String(localized: "Edits are locked until Winnel can open your library.", bundle: L10n.bundle)
            return
        }
        let removalGen = nonShutdownLifecycleGeneration
        trackMutationTask(confirmedRemoval: true) { [weak self] in
            guard let self, let repository = self.repository else { return }
            do {
                let snapshot = try await repository.mutate(isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return !self.lifecycleSuspended && !self.editsLocked && self.nonShutdownLifecycleGeneration == removalGen
                    }
                }) { state in
                    guard state.lastUserCopyID == approval.id,
                          let live = state.items.first(where: { $0.id == approval.id }),
                          live.occurrenceToken == approval.occurrence,
                          live.isPinned == approval.wasPinned,
                          Set(state.affectedStacks(for: approval.id).map(\.id)) == approval.affectedStackIDs else { return }
                    _ = state.deleteIfUnchanged(approval.occurrence)
                }
                let removed = !snapshot.state.items.contains(where: { $0.id == approval.id })
                if removed { self.invalidateContentOperations(clearOCRCache: false, cancelDrops: false) }
                self.apply(snapshot)
                if !snapshot.warning {
                    self.status = removed
                        ? String(localized: "Removed last capture from all app locations.", bundle: L10n.bundle)
                        : String(localized: "Last capture or its saved references changed before removal; item was kept.", bundle: L10n.bundle)
                }
            } catch is CancellationError {
                return
            } catch {
                if self.nonShutdownLifecycleGeneration == removalGen || Self.makesLibraryUnreadable(error) {
                    self.fail(error)
                }
            }
        }
    }
    private func reconcileVisibleSelection(allowedIDs: Set<UUID>? = nil, reset: Bool = false) {
        let previousFirst = selectedItems.first?.id
        let previousIDs = selectedIDs
        let hadPreviewDemand = previewDemandActive
        selectedIDs.formIntersection(allowedIDs ?? Set(visibleItems.map(\.id)))
        selectionOrder.removeAll { !selectedIDs.contains($0) }
        if reset || selectedIDs.isEmpty {
            selectionCursorID = nil
        } else if let cursor = selectionCursorID, !selectedIDs.contains(cursor) {
            selectionCursorID = selectedItems.last?.id
        }
        if reset || selectedIDs != previousIDs {
            // Library-owned stack Combine/Export operate on explicit stack membership, not Palette selection.
            if activeCombinationStackID == nil { clearCombinationState() }
            if activeExportStackID == nil {
                exportGeneration += 1
                activeExportItemIDs.removeAll()
                activeExportOccurrences.removeAll()
                contentSlots[.exportPreparation]?.task.cancel()
            }
            if activeQueuePreparationStackID == nil {
                queueGeneration += 1
                activeQueuePreparationIDs.removeAll()
                contentSlots[.queuePreparation]?.task.cancel()
            }
            contentSlots[.clipboard]?.task.cancel()
            clipboardCancellationGeneration += 1
        }
        guard reset || previousFirst != selectedItems.first?.id else { return }
        clearPreviewState()
        if hadPreviewDemand, let next = selectedItems.first?.id { loadPreview(next) }
    }
    private func clearCombinationState() {
        combinationGeneration += 1
        combinationToken = nil
        activeCombinationStackID = nil
        activeCombinationItemIDs.removeAll()
        activeCombinationOrderedItemIDs.removeAll()
        activeCombinationOccurrences.removeAll()
        combinationPreview = ""
        combinationLoading = false
        contentSlots[.combination]?.task.cancel()
    }
    func enableCapture() {
        guard !isLibraryLocked else { return }
        guard libraryReady, recoveryMessage == nil else { status = String(localized: "Resolve storage recovery before enabling capture.", bundle: L10n.bundle); return }
        acknowledgeUserPresence()
        pendingPauseRestoration = nil
        hasUnpersistedPauseRestoration = false
        captureControlGeneration += 1
        captureResumeGeneration += 1
        manualCaptureIntentGeneration &+= 1
        let generation = captureControlGeneration
        Task {
            guard let repository else { return }
            do {
                let snapshot = try await repository.mutate(isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return self.libraryReady && self.recoveryMessage == nil && !self.shuttingDown && generation == self.captureControlGeneration
                    }
                }) { $0.settings.captureEnabled = true; $0.settings.pauseUntil = nil; $0.settings.capturePaused = false }
                apply(snapshot)
                guard recoveryMessage == nil, generation == captureControlGeneration else { return }; explicitPause = false; resumeIfPermitted()
                if captureState == .active { status = String(localized: "Capture active. Earlier clipboard contents were not imported.", bundle: L10n.bundle) }
            } catch is CancellationError { return }
            catch { fail(error) }
        }
    }
    func disableCapture() {
        guard !isLibraryLocked else { return }
        pendingPauseRestoration = nil
        hasUnpersistedPauseRestoration = false
        captureControlGeneration += 1
        manualCaptureIntentGeneration &+= 1
        let expectedResumeGen = captureResumeGeneration
        pendingCaptureStopCount += 1
        pendingUserDisableCaptureCount += 1
        monitor.stop()
        perform(
            allowDuringSuspension: true,
            captureStopResumeGeneration: expectedResumeGen,
            onComplete: { [weak self] in
                self?.pendingCaptureStopCount = max(0, (self?.pendingCaptureStopCount ?? 1) - 1)
                self?.pendingUserDisableCaptureCount = max(0, (self?.pendingUserDisableCaptureCount ?? 1) - 1)
            },
            { $0.settings.captureEnabled = false; $0.settings.capturePaused = false; $0.settings.pauseUntil = nil },
            success: String(localized: "Capture is off.", bundle: L10n.bundle)
        )
    }
    func pause(until: Date? = nil) {
        guard !isLibraryLocked else { return }
        pendingPauseRestoration = nil
        hasUnpersistedPauseRestoration = false
        captureControlGeneration += 1
        manualCaptureIntentGeneration &+= 1
        let expectedResumeGen = captureResumeGeneration
        explicitPause = (until == nil)
        pendingCaptureStopCount += 1
        monitor.pause()
        perform(
            allowDuringSuspension: true,
            captureStopResumeGeneration: expectedResumeGen,
            onComplete: { [weak self] in self?.pendingCaptureStopCount = max(0, (self?.pendingCaptureStopCount ?? 1) - 1) },
            { $0.settings.pauseUntil = until; $0.settings.capturePaused = true },
            success: until.map { String(localized: "Paused until \($0.formatted(date: .abbreviated, time: .shortened)).", bundle: L10n.bundle) } ?? String(localized: "Paused until you resume.", bundle: L10n.bundle)
        )
    }
    func resumeCapture() {
        let active = isLibraryLocked ? enforcementSettings : state.settings
        guard recoveryMessage == nil, active.captureEnabled else { return }
        captureControlGeneration += 1; captureResumeGeneration += 1; let generation = captureControlGeneration
        explicitPause = false
        trackMutationTask { [weak self] in
            guard let self, let repository = self.repository else { return }
            do {
                self.apply(try await repository.mutate { $0.settings.pauseUntil = nil; $0.settings.capturePaused = false })
                if generation == self.captureControlGeneration { self.resumeIfPermitted() }
            } catch { self.fail(error) }
        }
    }
    /// Only explicit controls call this. Timers and notifications use resumeCapture().
    func resumeCaptureFromUser() {
        guard !isLibraryLocked else { return }
        guard recoveryMessage == nil, state.settings.captureEnabled else { return }
        acknowledgeUserPresence()
        pendingPauseRestoration = nil
        hasUnpersistedPauseRestoration = false
        manualCaptureIntentGeneration &+= 1
        resumeCapture()
    }
    /// Ends only a lock or sleep suspension whose wake or unlock notice was missed. The saved
    /// capture choice still applies: capture stays off, paused or timed-paused as the user left it.
    func endSuspensionFromUser() {
        guard recoveryMessage == nil, lifecycleSuspended || screenLocked else { return }
        screenLocked = false
        lifecycleSuspended = false
        // Never let a user click clear Full Library Lock without Touch ID / password authentication.
        if isLibraryLocked {
            resumeIfPermitted()
            return
        }
        accessState = .unlocked
        let generation = captureControlGeneration
        let ids = queue?.retainedIDs ?? []
        Task {
            do {
                guard let repository else { return }
                let snapshot = try await repository.mutate { _ = $0.enforceRetention(now: Date(), sessionRetainedIDs: ids) }
                guard generation == captureControlGeneration, !screenLocked, !lifecycleSuspended, !isLibraryLocked, !shuttingDown else { return }
                reopenDragAccessGate()
                apply(snapshot)
                reopenDragAccessGate(bumpingGeneration: false)
                _ = await executePendingPauseRestorationIfNeeded()
                resumeIfPermitted()
                journalReconcileFailureStreak = 0
                nextJournalReconcileAttemptAt = .distantPast
                await reconcilePendingAutomationRevocationsAndVaultSyncIfPossible()
                await retryPendingExportStagingCleanup()
                scheduleLegacyURLMetadataBackfillIfNeeded()
                hydrateSynthesizedTextDragMetadataIfNeeded()
            } catch {
                fail(error)
            }
        }
    }
    var isLifecycleSuspended: Bool { lifecycleSuspended }
    /// A click on a Winnel control proves an active, unlocked macOS session, so it may clear a
    /// missed wake/unlock suspension, but NEVER bypasses Winnel's Full Library Lock.
    private func acknowledgeUserPresence() {
        recordUserActivity()
        guard lifecycleSuspended || screenLocked else { return }
        screenLocked = false; lifecycleSuspended = false
        if !isLibraryLocked {
            accessState = .unlocked
            reopenDragAccessGate()
            if derivedSearchInvalidated && !shuttingDown && !editsLocked {
                derivedSearchInvalidated = false
                refreshSearch()
                refreshLibrarySearch()
                refreshSmartCollections()
            }
        }
    }
    func captureSkipped(_ reason: CaptureSkipReason) {
        guard captureState == .active, recoveryMessage == nil else { return }
        guard !isLibraryLocked else { return }
        switch reason {
        case .oversized: status = String(localized: "Last copy wasn't saved: together, its formats exceed Winnel's per-copy limit (\(WinnelStyle.captureLimitLabel(enforcementSettings.captureByteLimit)) of data).", bundle: L10n.bundle)
        case .invalidImage:
            let policy = pasteboardService.policy
            status = String(localized: "Last copy wasn't saved: the image is unreadable, has several frames, or is larger than \(policy.dimensionLimit) pixels per side or \(policy.pixelLimit / 1_000_000) megapixels.", bundle: L10n.bundle)
        case .unsupported: status = String(localized: "Last copy wasn't saved: Winnel keeps one text, link or PNG, TIFF or JPEG image per copy, or file references.", bundle: L10n.bundle)
        case .filteredKind: status = String(localized: "Last copy skipped by your capture type rules.", bundle: L10n.bundle)
        case .secretRule: status = String(localized: "Last copy skipped by your privacy rules.", bundle: L10n.bundle)
        default: break
        }
    }
    private func resumeIfPermitted() {
        syncCapturePolicy()
        let active = shouldRedactPublishedState ? enforcementSettings : state.settings
        monitor.exclusions = active.excludedBundleIdentifiers
        guard !lifecycleSuspended else {
            if monitor.state != .suspended { monitor.suspend() }
            return
        }
        // Preserve already-requested Pause / Turn Off intent while its commit is still in flight.
        guard pendingCaptureStopCount == 0 else { return }
        guard active.captureEnabled, recoveryMessage == nil, !shuttingDown else { monitor.stop(); return }
        if isLibraryLocked && active.effectivePauseCaptureWhileLocked {
            monitor.pause()
            return
        }
        guard !explicitPause, pendingPauseRestoration == nil else { monitor.pause(); return }
        if active.capturePaused == true && active.pauseUntil == nil { monitor.pause(); if !isLibraryLocked { status = String(localized: "Capture paused until you resume.", bundle: L10n.bundle) } }
        else if let deadline = active.pauseUntil, deadline > Date() { monitor.pause() }
        else {
            // Keep an already-active monitor running across presentation-only lock transitions so
            // armed Ignore Next Copy state and unsettled clipboard reads are never silently dropped.
            if monitor.state != .active {
                monitor.resume()
            }
            refreshClipboardAccessStatus()
            if captureState == .active && !isLibraryLocked { status = String(localized: "Capture active.", bundle: L10n.bundle) }
        }
    }
    func refreshClipboardAccessStatus() { clipboardAccessStatus = pasteboardService.permissionStatus }
    /// Called only by the visible Request clipboard access button. The probe is discarded.
    func requestClipboardAccess() {
        clipboardAccessStatus = pasteboardService.requestAccessFromUserAction()
        if clipboardAccessStatus == .allowed {
            resumeIfPermitted()
            if !state.settings.captureEnabled { status = String(localized: "Clipboard access is available. Capture stays off until you enable it.", bundle: L10n.bundle) }
        } else {
            monitor.pause()
            status = clipboardAccessStatus == .denied ? String(localized: "Clipboard access was not granted. Capture remains paused.", bundle: L10n.bundle) : String(localized: "Choose Allow in macOS for automatic capture, then recheck access. Capture remains paused.", bundle: L10n.bundle)
        }
    }
    private func hydrateAutomationRevocations(for directory: URL?) {
        switch AutomationRevocationJournal.load(for: directory) {
        case .loaded(let pending):
            automationJournalUnreadable = false
            guard !pending.isEmpty else { return }
            // Cold-loaded journal entries are immediately effective as fail-closed revocations,
            // but are NOT promoted to `automationJournalConfirmedCapabilities` until their parent
            // directory `fsync` is positively confirmed in this process (preventing a locked quit
            // after an earlier post-rename journal dir-sync failure from skipping manifest fallback).
            // Preserve unresolved same-process durability failures and still-current affirmative-
            // removal generations across Storage Retry.
            for cap in pending {
                if !automationJournalConfirmedCapabilities.contains(cap)
                    && !automationJournalFailedCapabilities.contains(cap)
                    && automationJournalRemovalFailedGen[cap] == nil {
                    automationJournalHydratedUnconfirmedCapabilities.insert(cap)
                }
            }
            if pending.contains(AutomationRevocationJournal.control)
                && automationControlRevokedAtSettingsGen == nil
                && automationJournalRemovalFailedGen[AutomationRevocationJournal.control] == nil {
                automationControlRevokedAtSettingsGen = 0
            }
            if pending.contains(AutomationRevocationJournal.write)
                && automationWriteRevokedAtSettingsGen == nil
                && automationJournalRemovalFailedGen[AutomationRevocationJournal.write] == nil {
                automationWriteRevokedAtSettingsGen = 0
            }
            if pending.contains(AutomationRevocationJournal.clipboard)
                && automationClipboardRevokedAtSettingsGen == nil
                && automationJournalRemovalFailedGen[AutomationRevocationJournal.clipboard] == nil {
                automationClipboardRevokedAtSettingsGen = 0
            }
            if pending.contains(AutomationRevocationJournal.read)
                && automationReadRevokedAtSettingsGen == nil
                && automationJournalRemovalFailedGen[AutomationRevocationJournal.read] == nil {
                automationReadRevokedAtSettingsGen = 0
            }
            syncAutomationRevocationGenerations()
            syncUnpersistedAutomationOptOutFlag()
        case .failed:
            // Fail closed across all four automation capabilities when the opt-out journal cannot be read.
            automationJournalUnreadable = true
            if automationControlRevokedAtSettingsGen == nil { automationControlRevokedAtSettingsGen = 0 }
            if automationWriteRevokedAtSettingsGen == nil { automationWriteRevokedAtSettingsGen = 0 }
            if automationClipboardRevokedAtSettingsGen == nil { automationClipboardRevokedAtSettingsGen = 0 }
            if automationReadRevokedAtSettingsGen == nil { automationReadRevokedAtSettingsGen = 0 }
            syncAutomationRevocationGenerations()
            syncUnpersistedAutomationOptOutFlag()
        }
    }

    /// Confirms parent-directory durability for any cold-loaded sibling opt-out journal entries
    /// (works even while Library Lock is active because the sibling journal requires no vault key).
    private func confirmHydratedJournalDirectorySyncedIfNeeded() async {
        guard !automationJournalHydratedUnconfirmedCapabilities.isEmpty else { return }
        let dir = revocationJournalDirectory
        let pending = automationJournalHydratedUnconfirmedCapabilities
        let synced = await Task.detached(priority: .utility) {
            AutomationRevocationJournal.syncDirectory(for: dir)
        }.value
        if synced {
            let stillPending = automationJournalHydratedUnconfirmedCapabilities.intersection(pending)
            automationJournalHydratedUnconfirmedCapabilities.subtract(stillPending)
            automationJournalConfirmedCapabilities.formUnion(stillPending)
        }
        syncUnpersistedAutomationOptOutFlag()
    }

    /// Confirms vault-directory durability before removing any sibling opt-out journal entries
    /// based on an apparently-OFF manifest (preventing loss of the only durable opt-out record if
    /// an earlier rename succeeded without directory `fsync`). Also works while Library Lock is
    /// active because syncing the vault directory descriptor requires no vault key.
    @discardableResult
    private func confirmStartupVaultDirSyncForJournalIfNeeded(using repo: LibraryRepository) async -> Bool {
        let hasTrackedJournal = automationJournalUnreadable
            || !automationJournalConfirmedCapabilities.isEmpty
            || !automationJournalHydratedUnconfirmedCapabilities.isEmpty
            || !automationJournalFailedCapabilities.isEmpty
            || !automationManifestDurabilityUnconfirmedCapabilities.isEmpty
            || !automationJournalRemovalFailedGen.isEmpty
        if !hasTrackedJournal && !vaultManifestDirSyncPending {
            startupVaultDirSyncConfirmed = true
            return true
        }
        let needsSync = !startupVaultDirSyncConfirmed
            || vaultManifestDirSyncPending
            || !automationManifestDurabilityUnconfirmedCapabilities.isEmpty
        guard needsSync else { return true }
        if let syncedRev = await repo.confirmManifestDirectorySynced() {
            confirmVaultDirSynced(atRevision: syncedRev)
            syncUnpersistedAutomationOptOutFlag()
            return true
        } else {
            // Vault directory sync failed: mark OFF capabilities that rely on the journal as
            // manifest-durability-unconfirmed so reconciliation preserves the sibling journal and
            // locked quit cannot proceed without confirmation.
            vaultManifestDirSyncPending = true
            lastUnconfirmedVaultDirSyncRevision = max(lastUnconfirmedVaultDirSyncRevision, appliedRevision)
            let committed = isLibraryLocked ? enforcementSettings : lastCommittedSettings
            func markIfOff(_ cap: String, enabled: Bool) {
                guard !enabled else { return }
                if automationJournalUnreadable
                    || automationJournalConfirmedCapabilities.contains(cap)
                    || automationJournalHydratedUnconfirmedCapabilities.contains(cap)
                    || automationJournalFailedCapabilities.contains(cap)
                    || automationManifestDurabilityUnconfirmedCapabilities.contains(cap)
                    || automationJournalRemovalFailedGen[cap] != nil {
                    automationManifestDurabilityUnconfirmedCapabilities.insert(cap)
                    unconfirmedManifestRevisionByCapability[cap] = max(unconfirmedManifestRevisionByCapability[cap] ?? 0, appliedRevision)
                    if !automationJournalConfirmedCapabilities.contains(cap) {
                        automationJournalFailedCapabilities.insert(cap)
                    }
                }
            }
            markIfOff(AutomationRevocationJournal.control, enabled: committed.effectiveAutomationControlEnabled)
            markIfOff(AutomationRevocationJournal.write, enabled: committed.effectiveAutomationWriteEnabled)
            markIfOff(AutomationRevocationJournal.clipboard, enabled: committed.effectiveAutomationClipboardEnabled)
            markIfOff(AutomationRevocationJournal.read, enabled: committed.effectiveAutomationReadEnabled)
            syncUnpersistedAutomationOptOutFlag()
            return false
        }
    }

    private func reconcilePendingAutomationRevocationsAndVaultSyncIfPossible(targetCapability: String? = nil) async {
        await confirmHydratedJournalDirectorySyncedIfNeeded()
        if let repo = repository, !editsLockedExcludingLock, !lifecycleSuspended, !shuttingDown {
            _ = await confirmStartupVaultDirSyncForJournalIfNeeded(using: repo)
        }
        reconcilePendingAutomationRevocationsIfPossible(targetCapability: targetCapability)
    }

    /// Explicit user-triggered retry for pending automation opt-out journal reconciliation (Settings).
    func retryAutomationJournalReconciliation(for capability: String? = nil) {
        guard !editsLocked, !lifecycleSuspended, !shuttingDown else { return }
        journalReconcileFailureStreak = 0
        nextJournalReconcileAttemptAt = .distantPast
        let needsAsyncDirSync = !automationJournalHydratedUnconfirmedCapabilities.isEmpty
            || !startupVaultDirSyncConfirmed
            || vaultManifestDirSyncPending
            || !automationManifestDurabilityUnconfirmedCapabilities.isEmpty
        if needsAsyncDirSync {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.retryAutomationJournalReconciliationAsync(for: capability)
            }
            return
        }
        reconcilePendingAutomationRevocationsIfPossible(targetCapability: capability)
        updateRetryAutomationJournalStatus(for: capability)
    }

    func retryAutomationJournalReconciliationAsync(for capability: String? = nil) async {
        guard !editsLocked, !lifecycleSuspended, !shuttingDown else { return }
        journalReconcileFailureStreak = 0
        nextJournalReconcileAttemptAt = .distantPast
        await reconcilePendingAutomationRevocationsAndVaultSyncIfPossible(targetCapability: capability)
        updateRetryAutomationJournalStatus(for: capability)
    }

    private func updateRetryAutomationJournalStatus(for capability: String?) {
        let pendingCleared: Bool
        if let capability {
            pendingCleared = automationJournalRemovalFailedGen[capability] == nil
                && !automationJournalUnreadable
                && !automationJournalFailedCapabilities.contains(capability)
                && !automationJournalHydratedUnconfirmedCapabilities.contains(capability)
                && !automationManifestDurabilityUnconfirmedCapabilities.contains(capability)
                && !vaultManifestDirSyncPending
        } else {
            pendingCleared = automationJournalRemovalFailedGen.isEmpty
                && !automationJournalUnreadable
                && !hasUnpersistedAutomationOptOut
                && automationJournalHydratedUnconfirmedCapabilities.isEmpty
                && automationManifestDurabilityUnconfirmedCapabilities.isEmpty
                && !vaultManifestDirSyncPending
        }
        if pendingCleared {
            status = String(localized: "Automation opt-out journal updated.", bundle: L10n.bundle)
        } else {
            status = String(localized: "Could not update automation opt-out journal; affected capabilities remain disabled until reconciled.", bundle: L10n.bundle)
        }
    }

    /// Updates the content-free locked/quit durability indicator whenever unresolved opt-out
    /// journal persistence state changes. Excludes capabilities whose journal entry is already
    /// durably persisted on disk (including failed re-enable removals, where relaunch is fail-closed).
    private func syncUnpersistedAutomationOptOutFlag() {
        let committed = isLibraryLocked ? enforcementSettings : lastCommittedSettings
        func isUnpersisted(_ cap: String, committedEnabled: Bool) -> Bool {
            let hydratedWithoutVaultSync = automationJournalHydratedUnconfirmedCapabilities.contains(cap)
                && (!startupVaultDirSyncConfirmed || vaultManifestDirSyncPending)
            let needsDurability = committedEnabled
                || automationManifestDurabilityUnconfirmedCapabilities.contains(cap)
                || hydratedWithoutVaultSync
            guard needsDurability, !automationJournalConfirmedCapabilities.contains(cap) else { return false }
            return automationJournalFailedCapabilities.contains(cap)
                || automationJournalHydratedUnconfirmedCapabilities.contains(cap)
                || automationManifestDurabilityUnconfirmedCapabilities.contains(cap)
        }
        let hasUnpersisted =
            isUnpersisted(AutomationRevocationJournal.control, committedEnabled: committed.effectiveAutomationControlEnabled)
            || isUnpersisted(AutomationRevocationJournal.write, committedEnabled: committed.effectiveAutomationWriteEnabled)
            || isUnpersisted(AutomationRevocationJournal.clipboard, committedEnabled: committed.effectiveAutomationClipboardEnabled)
            || isUnpersisted(AutomationRevocationJournal.read, committedEnabled: committed.effectiveAutomationReadEnabled)
        hasUnpersistedAutomationOptOut = hasUnpersisted
    }

    /// Retries persisting ONLY unresolved automation opt-outs (skipping capabilities already
    /// positively confirmed durable in the per-vault sibling journal so a redundant rewrite
    /// failure cannot falsely mark a durable opt-out as unpersisted).
    @discardableResult
    private func retryPendingAutomationJournalWritesIfNeeded() -> Bool {
        var hydratedSynced = true
        if !automationJournalHydratedUnconfirmedCapabilities.isEmpty {
            if AutomationRevocationJournal.syncDirectory(for: revocationJournalDirectory) {
                automationJournalConfirmedCapabilities.formUnion(automationJournalHydratedUnconfirmedCapabilities)
                automationJournalFailedCapabilities.subtract(automationJournalHydratedUnconfirmedCapabilities)
                automationJournalHydratedUnconfirmedCapabilities.removeAll()
            } else {
                hydratedSynced = false
            }
        }
        var needed: [String] = []
        let committed = isLibraryLocked ? enforcementSettings : lastCommittedSettings
        func check(_ cap: String, revokedGen: Int?, committedEnabled: Bool) {
            let needsDurability = committedEnabled || automationManifestDurabilityUnconfirmedCapabilities.contains(cap)
            if (revokedGen != nil
                    || automationJournalFailedCapabilities.contains(cap)
                    || automationJournalHydratedUnconfirmedCapabilities.contains(cap)
                    || automationManifestDurabilityUnconfirmedCapabilities.contains(cap))
                && !automationJournalConfirmedCapabilities.contains(cap)
                && automationJournalRemovalFailedGen[cap] == nil
                && needsDurability {
                needed.append(cap)
            }
        }
        check(AutomationRevocationJournal.control, revokedGen: automationControlRevokedAtSettingsGen, committedEnabled: committed.effectiveAutomationControlEnabled)
        check(AutomationRevocationJournal.write, revokedGen: automationWriteRevokedAtSettingsGen, committedEnabled: committed.effectiveAutomationWriteEnabled)
        check(AutomationRevocationJournal.clipboard, revokedGen: automationClipboardRevokedAtSettingsGen, committedEnabled: committed.effectiveAutomationClipboardEnabled)
        check(AutomationRevocationJournal.read, revokedGen: automationReadRevokedAtSettingsGen, committedEnabled: committed.effectiveAutomationReadEnabled)
        guard !needed.isEmpty else {
            syncUnpersistedAutomationOptOutFlag()
            return hydratedSynced
        }
        let persisted = AutomationRevocationJournal.add(needed, for: revocationJournalDirectory)
        if persisted {
            automationJournalConfirmedCapabilities.formUnion(needed)
            automationJournalHydratedUnconfirmedCapabilities.subtract(needed)
            automationJournalFailedCapabilities.subtract(needed)
        } else {
            automationJournalFailedCapabilities.formUnion(needed)
        }
        syncUnpersistedAutomationOptOutFlag()
        return persisted && hydratedSynced
    }

    /// Reconciles any unresolved automation opt-outs into the encrypted manifest through FIFO
    /// (and retries any still-current failed affirmative journal removals) as soon as the library
    /// is unlocked, writable, and idle — preventing canceled opt-outs from silently reopening.
    private func reconcilePendingAutomationRevocationsIfPossible(targetCapability: String? = nil) {
        let writesOK = retryPendingAutomationJournalWritesIfNeeded()
        // Retry failed affirmative re-enable removals ONLY when no newer opt-out has superseded them
        // and the committed manifest still has the capability ON.
        var pendingRemovals: [String] = []
        func matchesTarget(_ cap: String) -> Bool { targetCapability == nil || targetCapability == cap }
        if matchesTarget(AutomationRevocationJournal.control),
           automationJournalRemovalFailedGen[AutomationRevocationJournal.control] != nil,
           automationControlRevokedAtSettingsGen == nil,
           !automationManifestDurabilityUnconfirmedCapabilities.contains(AutomationRevocationJournal.control),
           lastCommittedSettings.effectiveAutomationControlEnabled,
           (pendingSettings?.effectiveAutomationControlEnabled ?? true) {
            pendingRemovals.append(AutomationRevocationJournal.control)
        }
        if matchesTarget(AutomationRevocationJournal.write),
           automationJournalRemovalFailedGen[AutomationRevocationJournal.write] != nil,
           automationWriteRevokedAtSettingsGen == nil,
           !automationManifestDurabilityUnconfirmedCapabilities.contains(AutomationRevocationJournal.write),
           lastCommittedSettings.effectiveAutomationWriteEnabled,
           (pendingSettings?.effectiveAutomationWriteEnabled ?? true) {
            pendingRemovals.append(AutomationRevocationJournal.write)
        }
        if matchesTarget(AutomationRevocationJournal.clipboard),
           automationJournalRemovalFailedGen[AutomationRevocationJournal.clipboard] != nil,
           automationClipboardRevokedAtSettingsGen == nil,
           !automationManifestDurabilityUnconfirmedCapabilities.contains(AutomationRevocationJournal.clipboard),
           lastCommittedSettings.effectiveAutomationClipboardEnabled,
           (pendingSettings?.effectiveAutomationClipboardEnabled ?? true) {
            pendingRemovals.append(AutomationRevocationJournal.clipboard)
        }
        if matchesTarget(AutomationRevocationJournal.read),
           automationJournalRemovalFailedGen[AutomationRevocationJournal.read] != nil,
           automationReadRevokedAtSettingsGen == nil,
           !automationManifestDurabilityUnconfirmedCapabilities.contains(AutomationRevocationJournal.read),
           lastCommittedSettings.effectiveAutomationReadEnabled,
           (pendingSettings?.effectiveAutomationReadEnabled ?? true) {
            pendingRemovals.append(AutomationRevocationJournal.read)
        }
        var hadJournalFailure = !writesOK
        if !pendingRemovals.isEmpty {
            switch AutomationRevocationJournal.removeWithOutcome(pendingRemovals, for: revocationJournalDirectory) {
            case .succeeded:
                for cap in pendingRemovals {
                    automationJournalRemovalFailedGen.removeValue(forKey: cap)
                    automationJournalConfirmedCapabilities.remove(cap)
                    automationJournalHydratedUnconfirmedCapabilities.remove(cap)
                    automationJournalFailedCapabilities.remove(cap)
                }
                syncAutomationRevocationGenerations()
            case .failedAfterMutation:
                // Journal unlink/rename already ran before directory fsync failed: invalidate
                // prior durability confirmations so a newer opt-out cannot rely on a deleted entry.
                automationJournalConfirmedCapabilities.subtract(pendingRemovals)
                automationJournalHydratedUnconfirmedCapabilities.subtract(pendingRemovals)
                hadJournalFailure = true
            case .failedBeforeMutation:
                hadJournalFailure = true
            }
            syncUnpersistedAutomationOptOutFlag()
        }
        guard libraryReady, !editsLocked, !lifecycleSuspended, !shuttingDown,
              (recoveryMessage == nil || recoveryKind == .cleanupFailed),
              pendingSettingsWriteTasks.isEmpty else {
            recordJournalReconcileBackoff(failed: hadJournalFailure)
            return
        }
        let needsControl = (automationJournalUnreadable || automationControlRevokedAtSettingsGen != nil || automationJournalFailedCapabilities.contains(AutomationRevocationJournal.control)) && lastCommittedSettings.effectiveAutomationControlEnabled
        let needsWrite = (automationJournalUnreadable || automationWriteRevokedAtSettingsGen != nil || automationJournalFailedCapabilities.contains(AutomationRevocationJournal.write)) && lastCommittedSettings.effectiveAutomationWriteEnabled
        let needsClipboard = (automationJournalUnreadable || automationClipboardRevokedAtSettingsGen != nil || automationJournalFailedCapabilities.contains(AutomationRevocationJournal.clipboard)) && lastCommittedSettings.effectiveAutomationClipboardEnabled
        let needsRead = (automationJournalUnreadable || automationReadRevokedAtSettingsGen != nil || automationJournalFailedCapabilities.contains(AutomationRevocationJournal.read)) && lastCommittedSettings.effectiveAutomationReadEnabled
        guard needsControl || needsWrite || needsClipboard || needsRead else {
            if automationJournalUnreadable {
                // Every capability is already OFF in the committed manifest; safely clear the corrupt journal
                // ONLY if vault-directory sync has been confirmed in this process and no unconfirmed rename remains.
                if startupVaultDirSyncConfirmed && !vaultManifestDirSyncPending && automationManifestDurabilityUnconfirmedCapabilities.isEmpty,
                   AutomationRevocationJournal.clear(for: revocationJournalDirectory) {
                    automationJournalUnreadable = false
                    automationJournalFailedCapabilities.removeAll()
                    automationJournalConfirmedCapabilities.removeAll()
                    automationJournalHydratedUnconfirmedCapabilities.removeAll()
                    automationJournalRemovalFailedGen.removeAll()
                } else {
                    hadJournalFailure = true
                }
                syncUnpersistedAutomationOptOutFlag()
                recordJournalReconcileBackoff(failed: hadJournalFailure)
                return
            }
            // Clear stale journal entries ONLY for capabilities that are durably OFF in the manifest
            // (requiring confirmed vault-directory synchronization in this process) AND actually have
            // tracked journal state. If vault-directory sync is still pending, record failure so
            // backoff does not reset while making no progress.
            var resolved: [String] = []
            var blockedByUnconfirmedVaultSync = false
            func considerResolved(_ cap: String, committedEnabled: Bool) {
                guard matchesTarget(cap), !committedEnabled else { return }
                let hasTrackedState = automationJournalConfirmedCapabilities.contains(cap)
                    || automationJournalHydratedUnconfirmedCapabilities.contains(cap)
                    || automationJournalFailedCapabilities.contains(cap)
                    || automationJournalRemovalFailedGen[cap] != nil
                guard hasTrackedState else { return }
                guard startupVaultDirSyncConfirmed,
                      !vaultManifestDirSyncPending,
                      !automationManifestDurabilityUnconfirmedCapabilities.contains(cap) else {
                    blockedByUnconfirmedVaultSync = true
                    return
                }
                resolved.append(cap)
            }
            considerResolved(AutomationRevocationJournal.control, committedEnabled: lastCommittedSettings.effectiveAutomationControlEnabled)
            considerResolved(AutomationRevocationJournal.write, committedEnabled: lastCommittedSettings.effectiveAutomationWriteEnabled)
            considerResolved(AutomationRevocationJournal.clipboard, committedEnabled: lastCommittedSettings.effectiveAutomationClipboardEnabled)
            considerResolved(AutomationRevocationJournal.read, committedEnabled: lastCommittedSettings.effectiveAutomationReadEnabled)
            if blockedByUnconfirmedVaultSync || vaultManifestDirSyncPending {
                hadJournalFailure = true
            }
            if !resolved.isEmpty {
                let requireDirSyncWhenAbsent = resolved.contains(where: { automationJournalRemovalFailedGen[$0] != nil })
                switch AutomationRevocationJournal.removeWithOutcome(resolved, for: revocationJournalDirectory, requireSyncWhenAbsent: requireDirSyncWhenAbsent) {
                case .succeeded:
                    for cap in resolved {
                        automationJournalFailedCapabilities.remove(cap)
                        automationJournalConfirmedCapabilities.remove(cap)
                        automationJournalHydratedUnconfirmedCapabilities.remove(cap)
                        automationJournalRemovalFailedGen.removeValue(forKey: cap)
                    }
                    syncAutomationRevocationGenerations()
                case .failedAfterMutation:
                    automationJournalConfirmedCapabilities.subtract(resolved)
                    automationJournalHydratedUnconfirmedCapabilities.subtract(resolved)
                    for cap in resolved {
                        automationJournalRemovalFailedGen[cap] = settingsGeneration
                    }
                    hadJournalFailure = true
                case .failedBeforeMutation:
                    for cap in resolved {
                        automationJournalRemovalFailedGen[cap] = settingsGeneration
                    }
                    hadJournalFailure = true
                }
            }
            syncUnpersistedAutomationOptOutFlag()
            recordJournalReconcileBackoff(failed: hadJournalFailure)
            return
        }
        recordJournalReconcileBackoff(failed: hadJournalFailure)
        updateSettings { settings in
            if needsControl { settings.automationControlEnabled = nil }
            if needsWrite { settings.automationWriteEnabled = nil }
            if needsClipboard { settings.automationClipboardEnabled = nil }
            if needsRead { settings.automationReadEnabled = nil }
        }
    }

    private func recordJournalReconcileBackoff(failed: Bool) {
        if failed {
            journalReconcileFailureStreak = min(journalReconcileFailureStreak + 1, 5)
            let delay = min(300.0, 30.0 * pow(2.0, Double(journalReconcileFailureStreak - 1)))
            nextJournalReconcileAttemptAt = nowProvider().addingTimeInterval(delay)
        } else {
            journalReconcileFailureStreak = 0
            nextJournalReconcileAttemptAt = .distantPast
        }
    }

    private func applyAutomationRevocationLatches(to settings: inout Settings) {
        if automationControlRevokedAtSettingsGen != nil && !(pendingSettings?.effectiveAutomationControlEnabled ?? false) {
            settings.automationControlEnabled = nil
        }
        if automationWriteRevokedAtSettingsGen != nil && !(pendingSettings?.effectiveAutomationWriteEnabled ?? false) {
            settings.automationWriteEnabled = nil
        }
        if automationClipboardRevokedAtSettingsGen != nil && !(pendingSettings?.effectiveAutomationClipboardEnabled ?? false) {
            settings.automationClipboardEnabled = nil
        }
        if automationReadRevokedAtSettingsGen != nil && !(pendingSettings?.effectiveAutomationReadEnabled ?? false) {
            settings.automationReadEnabled = nil
        }
    }

    func updateSettings(_ transform: (inout Settings) -> Void, onCommitStatus: String? = nil, onSettled: (@MainActor (Bool) -> Void)? = nil) {
        var settings = state.settings
        applyAutomationRevocationLatches(to: &settings)
        let before = settings
        transform(&settings)
        let intents = AutomationAffirmationIntents(
            control: settings.effectiveAutomationControlEnabled && !before.effectiveAutomationControlEnabled,
            write: settings.effectiveAutomationWriteEnabled && !before.effectiveAutomationWriteEnabled,
            clipboard: settings.effectiveAutomationClipboardEnabled && !before.effectiveAutomationClipboardEnabled,
            read: settings.effectiveAutomationReadEnabled && !before.effectiveAutomationReadEnabled
        )
        updateSettings(settings, isShortcutEdit: false, automationAffirmations: intents, onCommitStatus: onCommitStatus, onSettled: onSettled)
    }
    private func updateShortcutSettings(_ transform: (inout Settings) -> Void) {
        var settings = state.settings
        applyAutomationRevocationLatches(to: &settings)
        let before = settings
        transform(&settings)
        let intents = AutomationAffirmationIntents(
            control: settings.effectiveAutomationControlEnabled && !before.effectiveAutomationControlEnabled,
            write: settings.effectiveAutomationWriteEnabled && !before.effectiveAutomationWriteEnabled,
            clipboard: settings.effectiveAutomationClipboardEnabled && !before.effectiveAutomationClipboardEnabled,
            read: settings.effectiveAutomationReadEnabled && !before.effectiveAutomationReadEnabled
        )
        updateSettings(settings, isShortcutEdit: true, automationAffirmations: intents, onCommitStatus: nil, onSettled: nil)
    }
    private func loginChoice(_ enabled: Bool, previous: Bool) -> Bool {
        guard enabled != previous else { return enabled }
        guard !fixtureMode else { return false }
        do { if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }; return enabled }
        catch { status = String(localized: "Launch at login could not be changed. Use a packaged app and review macOS Login Items.", bundle: L10n.bundle); return previous }
    }
    func updateSettings(_ requested: Settings, isShortcutEdit: Bool = false) {
        updateSettings(requested, isShortcutEdit: isShortcutEdit, automationAffirmations: nil, onCommitStatus: nil, onSettled: nil)
    }
    private func updateSettings(
        _ requested: Settings,
        isShortcutEdit: Bool,
        automationAffirmations: AutomationAffirmationIntents?,
        onCommitStatus: String?,
        onSettled: (@MainActor (Bool) -> Void)?
    ) {
        guard !editsLocked else {
            status = String(localized: "Settings are locked until Winnel can open your library.", bundle: L10n.bundle)
            onSettled?(false)
            return
        }
        let baseline = state.settings
        let promotesRAM = (lastCommittedSettings.retention == .ramOnly || baseline.retention == .ramOnly) && requested.retention != .ramOnly
        if promotesRAM && (lifecycleSuspended || shuttingDown) {
            status = String(localized: "Resume after lock or sleep before switching from RAM-only retention.", bundle: L10n.bundle)
            onSettled?(false)
            return
        }
        settingsGeneration += 1; let settingsWrite = settingsGeneration
        let lifecycleGen = editorInvalidationGeneration
        // Withdrawing update consent takes effect at once, before the write commits.
        if !requested.updateChecksEnabled { onUpdatePreference?(false) }
        var settings = requested
        var affirmations: AutomationAffirmationIntents
        if let automationAffirmations {
            affirmations = automationAffirmations
        } else {
            // Direct full-Settings caller: never allow a stale rolled-back `true` copied from
            // `state.settings` to clear a revocation latch without an explicit false -> true change.
            var derived = AutomationAffirmationIntents()
            if automationControlRevokedAtSettingsGen != nil && !(pendingSettings?.effectiveAutomationControlEnabled ?? false) {
                if requested.effectiveAutomationControlEnabled && !baseline.effectiveAutomationControlEnabled {
                    derived.control = true
                } else if requested.effectiveAutomationControlEnabled {
                    settings.automationControlEnabled = nil
                }
            }
            if automationWriteRevokedAtSettingsGen != nil && !(pendingSettings?.effectiveAutomationWriteEnabled ?? false) {
                if requested.effectiveAutomationWriteEnabled && !baseline.effectiveAutomationWriteEnabled {
                    derived.write = true
                } else if requested.effectiveAutomationWriteEnabled {
                    settings.automationWriteEnabled = nil
                }
            }
            if automationClipboardRevokedAtSettingsGen != nil && !(pendingSettings?.effectiveAutomationClipboardEnabled ?? false) {
                if requested.effectiveAutomationClipboardEnabled && !baseline.effectiveAutomationClipboardEnabled {
                    derived.clipboard = true
                } else if requested.effectiveAutomationClipboardEnabled {
                    settings.automationClipboardEnabled = nil
                }
            }
            if automationReadRevokedAtSettingsGen != nil && !(pendingSettings?.effectiveAutomationReadEnabled ?? false) {
                if requested.effectiveAutomationReadEnabled && !baseline.effectiveAutomationReadEnabled {
                    derived.read = true
                } else if requested.effectiveAutomationReadEnabled {
                    settings.automationReadEnabled = nil
                }
            }
            affirmations = derived
        }
        // Fail closed: refuse re-enabling any capability whose opt-out journal state could not be verified or persisted.
        var blockedByJournalFailure = false
        if (automationJournalUnreadable || automationJournalFailedCapabilities.contains(AutomationRevocationJournal.control)) && settings.effectiveAutomationControlEnabled {
            settings.automationControlEnabled = nil
            affirmations.control = false
            blockedByJournalFailure = true
        }
        if (automationJournalUnreadable || automationJournalFailedCapabilities.contains(AutomationRevocationJournal.write)) && settings.effectiveAutomationWriteEnabled {
            settings.automationWriteEnabled = nil
            affirmations.write = false
            blockedByJournalFailure = true
        }
        if (automationJournalUnreadable || automationJournalFailedCapabilities.contains(AutomationRevocationJournal.clipboard)) && settings.effectiveAutomationClipboardEnabled {
            settings.automationClipboardEnabled = nil
            affirmations.clipboard = false
            blockedByJournalFailure = true
        }
        if (automationJournalUnreadable || automationJournalFailedCapabilities.contains(AutomationRevocationJournal.read)) && settings.effectiveAutomationReadEnabled {
            settings.automationReadEnabled = nil
            affirmations.read = false
            blockedByJournalFailure = true
        }
        if blockedByJournalFailure {
            status = String(localized: "Automation opt-out journal could not be verified; affected capabilities remain disabled.", bundle: L10n.bundle)
        }
        let previousLaunchAtLogin = state.settings.launchAtLogin
        settings.launchAtLogin = loginChoice(requested.launchAtLogin, previous: previousLaunchAtLogin)
        if settings.launchAtLogin != previousLaunchAtLogin {
            launchAtLoginAppliedValue = settings.launchAtLogin
        }
        let committedSettings = settings
        // Record latest explicit OFF / affirmative-ON mutation generation per capability so out-of-order
        // completion hooks can never overwrite newer journal bookkeeping.
        if affirmations.control { automationControlLatestMutationGen = settingsWrite }
        if affirmations.write { automationWriteLatestMutationGen = settingsWrite }
        if affirmations.clipboard { automationClipboardLatestMutationGen = settingsWrite }
        if affirmations.read { automationReadLatestMutationGen = settingsWrite }
        // Latch any automation consent opt-out against this exact `settingsGeneration`, invalidate
        // any obsolete pending journal-removal retry IMMEDIATELY before journal I/O, and record
        // the opt-out durably in `AutomationRevocationJournal`.
        var journalAdditions: [String] = []
        if !settings.effectiveAutomationControlEnabled {
            automationControlLatestMutationGen = settingsWrite
            automationJournalRemovalFailedGen.removeValue(forKey: AutomationRevocationJournal.control)
            automationControlRevokedAtSettingsGen = settingsWrite
            automationControlGeneration &+= 1
            if lastCommittedSettings.effectiveAutomationControlEnabled || baseline.effectiveAutomationControlEnabled {
                journalAdditions.append(AutomationRevocationJournal.control)
            }
        }
        if !settings.effectiveAutomationWriteEnabled {
            automationWriteLatestMutationGen = settingsWrite
            automationJournalRemovalFailedGen.removeValue(forKey: AutomationRevocationJournal.write)
            automationWriteRevokedAtSettingsGen = settingsWrite
            automationWriteGeneration &+= 1
            if lastCommittedSettings.effectiveAutomationWriteEnabled || baseline.effectiveAutomationWriteEnabled {
                journalAdditions.append(AutomationRevocationJournal.write)
            }
        }
        if !settings.effectiveAutomationClipboardEnabled {
            automationClipboardLatestMutationGen = settingsWrite
            automationJournalRemovalFailedGen.removeValue(forKey: AutomationRevocationJournal.clipboard)
            automationClipboardRevokedAtSettingsGen = settingsWrite
            automationClipboardGeneration &+= 1
            if lastCommittedSettings.effectiveAutomationClipboardEnabled || baseline.effectiveAutomationClipboardEnabled {
                journalAdditions.append(AutomationRevocationJournal.clipboard)
            }
        }
        if !settings.effectiveAutomationReadEnabled {
            automationReadLatestMutationGen = settingsWrite
            automationJournalRemovalFailedGen.removeValue(forKey: AutomationRevocationJournal.read)
            automationReadRevokedAtSettingsGen = settingsWrite
            automationReadGeneration &+= 1
            if lastCommittedSettings.effectiveAutomationReadEnabled || baseline.effectiveAutomationReadEnabled {
                journalAdditions.append(AutomationRevocationJournal.read)
            }
        }
        if !journalAdditions.isEmpty {
            let persisted = AutomationRevocationJournal.add(journalAdditions, for: revocationJournalDirectory)
            if !persisted {
                automationJournalFailedCapabilities.formUnion(journalAdditions)
                status = String(localized: "Could not durably record automation opt-out; affected capabilities remain disabled until saved.", bundle: L10n.bundle)
            } else {
                automationJournalConfirmedCapabilities.formUnion(journalAdditions)
                automationJournalFailedCapabilities.subtract(journalAdditions)
            }
            syncUnpersistedAutomationOptOutFlag()
        }
        if settings.captureEnabled != baseline.captureEnabled || settings.capturePaused != baseline.capturePaused || settings.pauseUntil != baseline.pauseUntil {
            pendingSettingsTouchesCapture = true
            pendingPauseRestoration = nil
            hasUnpersistedPauseRestoration = false
        }
        pendingSettings = settings
        updateSettingsOnly(settings)
        syncCapturePolicy()
        let affectsCaptureBehavior =
            settings.captureEnabled != baseline.captureEnabled ||
            settings.capturePaused != baseline.capturePaused ||
            settings.pauseUntil != baseline.pauseUntil ||
            settings.retention != baseline.retention ||
            settings.recentLimit != baseline.recentLimit ||
            settings.effectiveDeduplicationMode != baseline.effectiveDeduplicationMode ||
            settings.excludedBundleIdentifiers != baseline.excludedBundleIdentifiers ||
            settings.captureByteLimit != baseline.captureByteLimit ||
            settings.effectiveSkippedCaptureKinds != baseline.effectiveSkippedCaptureKinds ||
            settings.effectiveEnabledSecretIgnorePresetIDs != baseline.effectiveEnabledSecretIgnorePresetIDs ||
            settings.effectiveCustomIgnoreRules != baseline.effectiveCustomIgnoreRules ||
            settings.effectiveAllowAutoStackInRAMOnly != baseline.effectiveAllowAutoStackInRAMOnly ||
            settings.effectiveAutoStackRules != baseline.effectiveAutoStackRules
        // Withdrawing background OCR takes effect immediately; enabling activates only post-commit.
        if !settings.effectiveAutomaticImageOCREnabled {
            backgroundOCRWorkerID = nil
            backgroundOCRNeedsRescan = false
            backgroundOCRTask?.cancel()
            backgroundOCRTask = nil
        }
        let pauseMonitor = (!isShortcutEdit && affectsCaptureBehavior) || pendingSettingsPausedMonitor
        var generation: Int?
        if pauseMonitor {
            pendingSettingsPausedMonitor = true
            captureControlGeneration += 1
            generation = captureControlGeneration
            if lifecycleSuspended { monitor.suspend() } else { monitor.pause() }
        }
        let retainedQueueIDs = queue?.retainedIDs ?? []
        let startResetGen = resetGeneration
        let settingsTaskID = UUID()
        let task = Task { [weak self] in
            var didCommit = false
            defer {
                onSettled?(didCommit)
                self?.pendingSettingsWriteTasks.removeValue(forKey: settingsTaskID)
                self?.syncAutomationRevocationGenerations()
                if let self, self.pendingSettings == nil && self.pendingSettingsWriteTasks.isEmpty {
                    self.reconcileLaunchAtLoginToCommitted()
                }
            }
            guard let self, let repository = self.repository else { return }
            do {
                let snapshot = try await repository.mutate(
                    isStillAuthorized: { [weak self] in
                        await MainActor.run {
                            guard let self else { return false }
                            guard !self.editsLocked, self.resetGeneration == startResetGen else { return false }
                            if promotesRAM {
                                return !self.shuttingDown && !self.lifecycleSuspended && self.editorInvalidationGeneration == lifecycleGen
                            }
                            return true
                        }
                    },
                    isCommitAuthorized: { [weak self] previousState, nextState in
                        await MainActor.run {
                            guard let self else { return false }
                            guard !self.editsLocked, self.resetGeneration == startResetGen else { return false }
                            // Classify RAM-to-disk promotion against the authoritative FIFO state so
                            // queued retention sequences (e.g. .oneDay -> .ramOnly -> .oneDay -> .sevenDays)
                            // cannot bypass shutdown/lock revocation when an earlier .ramOnly commits.
                            let authoritativePromotesRAM = promotesRAM
                                || (previousState.settings.retention == .ramOnly && nextState.settings.retention != .ramOnly)
                            if authoritativePromotesRAM {
                                return !self.shuttingDown && !self.lifecycleSuspended && self.editorInvalidationGeneration == lifecycleGen
                            }
                            return true
                        }
                    }
                ) { state in
                    let previous = state.settings.retention
                    let previousMetadataBytes = state.wave1MetadataBytes
                    let merged = Self.mergeSettings(requested: committedSettings, baseline: baseline, current: state.settings)
                    let shortcutsChanged = merged.paletteShortcutKeyCode != state.settings.paletteShortcutKeyCode
                        || merged.paletteShortcutModifiers != state.settings.paletteShortcutModifiers
                        || merged.nextShortcutKeyCode != state.settings.nextShortcutKeyCode
                        || merged.nextShortcutModifiers != state.settings.nextShortcutModifiers
                    if shortcutsChanged,
                       merged.paletteShortcutKeyCode == merged.nextShortcutKeyCode,
                       merged.paletteShortcutModifiers == merged.nextShortcutModifiers {
                        throw ShortcutSettingsError.duplicatePair
                    }
                    if merged.effectiveCustomIgnoreRules.count > ContentIgnoreRule.maxRules {
                        throw SettingsValidationError.customRuleLimitExceeded
                    }
                    if merged.effectiveAutoStackRules.count > AutoStackRule.maxRules {
                        throw SettingsValidationError.autoStackRuleLimitExceeded
                    }
                    if merged.effectiveEnabledSecretIgnorePresetIDs.count > 64 {
                        throw SettingsValidationError.secretPresetLimitExceeded
                    }
                    if merged.excludedBundleIdentifiers.count > 4_096
                        || merged.effectiveDirectPasteAllowlist.count > 4_096
                        || merged.effectiveDirectPasteDenylist.count > 4_096 {
                        throw SettingsValidationError.collectionLimitExceeded
                    }
                    let existingRuleIDs = Set(state.settings.effectiveAutoStackRules.map(\.id))
                    let liveStackIDs = Set(state.stacks.map(\.id))
                    for rule in merged.effectiveAutoStackRules where !existingRuleIDs.contains(rule.id) {
                        guard liveStackIDs.contains(rule.targetStackID) else {
                            throw SettingsValidationError.missingAutoStackTarget
                        }
                    }
                    state.settings = merged
                    if state.wave1MetadataBytes > previousMetadataBytes,
                       state.wave1MetadataBytes > ClipboardAnnotationPolicy.maxAggregateMetadataUTF8Bytes {
                        throw SettingsValidationError.metadataLimitExceeded
                    }
                    if previous != .ramOnly && state.settings.retention == .ramOnly { _ = state.clearRecent() }
                    _ = state.enforceRetention(now: Date(), sessionRetainedIDs: retainedQueueIDs)
                }
                if let beforeSettingsApply { await beforeSettingsApply() }
                self.pendingSettingsWriteTasks.removeValue(forKey: settingsTaskID)
                if settingsWrite == settingsGeneration {
                    pendingSettings = nil
                    pendingSettingsTouchesCapture = false
                    pendingSettingsPausedMonitor = false
                    if snapshot.revision < appliedRevision {
                        updateSettingsOnly(lastCommittedSettings)
                        syncCapturePolicy()
                    }
                }
                // Clear a revocation latch ONLY when an explicit affirmative settings transaction
                // generated strictly AFTER the opt-out commits DURABLY to disk (vault-directory
                // `fsync` confirmed and no pending directory sync carried on the repository) AND the
                // sibling journal update succeeds. Record unconfirmed manifest durability by committed
                // repository revision BEFORE checking settings-generation currency so superseded or
                // delayed completions (even behind a newer RAM-only snapshot) can never drop an
                // unresolved OFF commit, and reject obsolete snapshots from discharging newer markers.
                let didSyncManifestOnDisk = snapshot.manifestDirSyncedOnCommit
                let snapshotUnconfirmed = snapshot.manifestDurabilityUnconfirmed || snapshot.manifestDirSyncPending
                let isStaleUnconfirmed = snapshotUnconfirmed && snapshot.revision <= lastConfirmedVaultDirSyncRevision
                if !snapshotUnconfirmed && didSyncManifestOnDisk {
                    confirmVaultDirSynced(atRevision: snapshot.revision)
                } else if snapshotUnconfirmed && !isStaleUnconfirmed {
                    vaultManifestDirSyncPending = true
                    lastUnconfirmedVaultDirSyncRevision = max(lastUnconfirmedVaultDirSyncRevision, snapshot.revision)
                }
                let manifestSyncedDurably = (!snapshotUnconfirmed || isStaleUnconfirmed)
                    && !vaultManifestDirSyncPending
                    && (didSyncManifestOnDisk || startupVaultDirSyncConfirmed)
                    && snapshot.revision >= appliedRevision
                var offJournalRemovals: [String] = []
                var affirmativeRemovals: [String] = []
                @MainActor func processCapabilityCompletion(
                    _ cap: String,
                    enabledInSnapshot: Bool,
                    wasEnabledBefore: Bool,
                    affirmed: Bool,
                    latestMutGen: Int,
                    revokedGen: inout Int?
                ) {
                    let hasTrackedJournalOrPending = journalAdditions.contains(cap)
                        || automationJournalConfirmedCapabilities.contains(cap)
                        || automationJournalHydratedUnconfirmedCapabilities.contains(cap)
                        || automationJournalFailedCapabilities.contains(cap)
                        || automationManifestDurabilityUnconfirmedCapabilities.contains(cap)
                        || automationJournalRemovalFailedGen[cap] != nil
                    // 1. Committed-revision durability bookkeeping (independent of superseded
                    //    settings generations AND newer non-committing RAM-only snapshots!):
                    if snapshotUnconfirmed {
                        if snapshot.revision > lastConfirmedVaultDirSyncRevision && !enabledInSnapshot
                            && (wasEnabledBefore || hasTrackedJournalOrPending) {
                            automationManifestDurabilityUnconfirmedCapabilities.insert(cap)
                            unconfirmedManifestRevisionByCapability[cap] = max(unconfirmedManifestRevisionByCapability[cap] ?? 0, snapshot.revision)
                            if !automationJournalConfirmedCapabilities.contains(cap) {
                                automationJournalFailedCapabilities.insert(cap)
                            }
                        }
                    } else if manifestSyncedDurably,
                              lastConfirmedVaultDirSyncRevision >= (unconfirmedManifestRevisionByCapability[cap] ?? 0) {
                        automationManifestDurabilityUnconfirmedCapabilities.remove(cap)
                        unconfirmedManifestRevisionByCapability.removeValue(forKey: cap)
                    }

                    // 2. Journal cleanup / affirmative-enable removal (currency-guarded per capability):
                    let isCurrent = settingsWrite >= latestMutGen
                        && (revokedGen.map({ settingsWrite >= $0 }) ?? true)
                        && (automationJournalRemovalFailedGen[cap].map({ settingsWrite >= $0 }) ?? true)
                    let durableForCleanup = manifestSyncedDurably
                        && !automationManifestDurabilityUnconfirmedCapabilities.contains(cap)
                    if !enabledInSnapshot {
                        guard isCurrent else { return }
                        if durableForCleanup {
                            if hasTrackedJournalOrPending {
                                offJournalRemovals.append(cap)
                            } else {
                                automationJournalFailedCapabilities.remove(cap)
                                automationJournalConfirmedCapabilities.remove(cap)
                                automationJournalHydratedUnconfirmedCapabilities.remove(cap)
                                automationJournalRemovalFailedGen.removeValue(forKey: cap)
                            }
                        }
                    } else if settingsWrite >= latestMutGen,
                              ((affirmed && revokedGen.map({ settingsWrite > $0 }) == true)
                                || (revokedGen == nil && automationJournalRemovalFailedGen[cap] != nil)) {
                        if durableForCleanup {
                            affirmativeRemovals.append(cap)
                        } else {
                            // Do not discard journal entries on an unconfirmed manifest rename.
                            automationJournalRemovalFailedGen[cap] = settingsWrite
                            revokedGen = nil
                        }
                    }
                }
                processCapabilityCompletion(
                    AutomationRevocationJournal.control,
                    enabledInSnapshot: snapshot.state.settings.effectiveAutomationControlEnabled,
                    wasEnabledBefore: lastCommittedSettings.effectiveAutomationControlEnabled,
                    affirmed: affirmations.control,
                    latestMutGen: automationControlLatestMutationGen,
                    revokedGen: &automationControlRevokedAtSettingsGen
                )
                processCapabilityCompletion(
                    AutomationRevocationJournal.write,
                    enabledInSnapshot: snapshot.state.settings.effectiveAutomationWriteEnabled,
                    wasEnabledBefore: lastCommittedSettings.effectiveAutomationWriteEnabled,
                    affirmed: affirmations.write,
                    latestMutGen: automationWriteLatestMutationGen,
                    revokedGen: &automationWriteRevokedAtSettingsGen
                )
                processCapabilityCompletion(
                    AutomationRevocationJournal.clipboard,
                    enabledInSnapshot: snapshot.state.settings.effectiveAutomationClipboardEnabled,
                    wasEnabledBefore: lastCommittedSettings.effectiveAutomationClipboardEnabled,
                    affirmed: affirmations.clipboard,
                    latestMutGen: automationClipboardLatestMutationGen,
                    revokedGen: &automationClipboardRevokedAtSettingsGen
                )
                processCapabilityCompletion(
                    AutomationRevocationJournal.read,
                    enabledInSnapshot: snapshot.state.settings.effectiveAutomationReadEnabled,
                    wasEnabledBefore: lastCommittedSettings.effectiveAutomationReadEnabled,
                    affirmed: affirmations.read,
                    latestMutGen: automationReadLatestMutationGen,
                    revokedGen: &automationReadRevokedAtSettingsGen
                )
                var affirmativeJournalFailure = false
                if automationJournalUnreadable {
                    let allCommittedOff = !snapshot.state.settings.effectiveAutomationControlEnabled
                        && !snapshot.state.settings.effectiveAutomationWriteEnabled
                        && !snapshot.state.settings.effectiveAutomationClipboardEnabled
                        && !snapshot.state.settings.effectiveAutomationReadEnabled
                    if manifestSyncedDurably && automationManifestDurabilityUnconfirmedCapabilities.isEmpty
                        && settingsWrite == settingsGeneration && allCommittedOff
                        && AutomationRevocationJournal.clear(for: revocationJournalDirectory) {
                        automationJournalUnreadable = false
                        automationJournalFailedCapabilities.removeAll()
                        automationJournalConfirmedCapabilities.removeAll()
                        automationJournalHydratedUnconfirmedCapabilities.removeAll()
                        automationJournalRemovalFailedGen.removeAll()
                    }
                } else {
                    if !offJournalRemovals.isEmpty {
                        let requireDirSyncWhenAbsent = offJournalRemovals.contains(where: { automationJournalRemovalFailedGen[$0] != nil })
                        switch AutomationRevocationJournal.removeWithOutcome(offJournalRemovals, for: revocationJournalDirectory, requireSyncWhenAbsent: requireDirSyncWhenAbsent) {
                        case .succeeded:
                            for cap in offJournalRemovals {
                                automationJournalFailedCapabilities.remove(cap)
                                automationJournalConfirmedCapabilities.remove(cap)
                                automationJournalHydratedUnconfirmedCapabilities.remove(cap)
                                automationJournalRemovalFailedGen.removeValue(forKey: cap)
                            }
                        case .failedAfterMutation:
                            automationJournalConfirmedCapabilities.subtract(offJournalRemovals)
                            automationJournalHydratedUnconfirmedCapabilities.subtract(offJournalRemovals)
                            for cap in offJournalRemovals {
                                automationJournalFailedCapabilities.remove(cap)
                                automationJournalRemovalFailedGen[cap] = settingsWrite
                            }
                        case .failedBeforeMutation:
                            for cap in offJournalRemovals {
                                automationJournalFailedCapabilities.remove(cap)
                                automationJournalRemovalFailedGen[cap] = settingsWrite
                            }
                        }
                    }
                    if !affirmativeRemovals.isEmpty {
                        let removalOutcome = AutomationRevocationJournal.removeWithOutcome(affirmativeRemovals, for: revocationJournalDirectory, requireSyncWhenAbsent: true)
                        switch removalOutcome {
                        case .succeeded:
                            if affirmativeRemovals.contains(AutomationRevocationJournal.control) {
                                automationControlRevokedAtSettingsGen = nil
                                automationJournalFailedCapabilities.remove(AutomationRevocationJournal.control)
                                automationJournalConfirmedCapabilities.remove(AutomationRevocationJournal.control)
                                automationJournalHydratedUnconfirmedCapabilities.remove(AutomationRevocationJournal.control)
                                automationJournalRemovalFailedGen.removeValue(forKey: AutomationRevocationJournal.control)
                            }
                            if affirmativeRemovals.contains(AutomationRevocationJournal.write) {
                                automationWriteRevokedAtSettingsGen = nil
                                automationJournalFailedCapabilities.remove(AutomationRevocationJournal.write)
                                automationJournalConfirmedCapabilities.remove(AutomationRevocationJournal.write)
                                automationJournalHydratedUnconfirmedCapabilities.remove(AutomationRevocationJournal.write)
                                automationJournalRemovalFailedGen.removeValue(forKey: AutomationRevocationJournal.write)
                            }
                            if affirmativeRemovals.contains(AutomationRevocationJournal.clipboard) {
                                automationClipboardRevokedAtSettingsGen = nil
                                automationJournalFailedCapabilities.remove(AutomationRevocationJournal.clipboard)
                                automationJournalConfirmedCapabilities.remove(AutomationRevocationJournal.clipboard)
                                automationJournalHydratedUnconfirmedCapabilities.remove(AutomationRevocationJournal.clipboard)
                                automationJournalRemovalFailedGen.removeValue(forKey: AutomationRevocationJournal.clipboard)
                            }
                            if affirmativeRemovals.contains(AutomationRevocationJournal.read) {
                                automationReadRevokedAtSettingsGen = nil
                                automationJournalFailedCapabilities.remove(AutomationRevocationJournal.read)
                                automationJournalConfirmedCapabilities.remove(AutomationRevocationJournal.read)
                                automationJournalHydratedUnconfirmedCapabilities.remove(AutomationRevocationJournal.read)
                                automationJournalRemovalFailedGen.removeValue(forKey: AutomationRevocationJournal.read)
                            }
                        case .failedBeforeMutation, .failedAfterMutation:
                            if removalOutcome == .failedAfterMutation {
                                automationJournalConfirmedCapabilities.subtract(affirmativeRemovals)
                                automationJournalHydratedUnconfirmedCapabilities.subtract(affirmativeRemovals)
                            }
                            for cap in affirmativeRemovals {
                                automationJournalRemovalFailedGen[cap] = settingsWrite
                                if cap == AutomationRevocationJournal.control { automationControlRevokedAtSettingsGen = nil }
                                if cap == AutomationRevocationJournal.write { automationWriteRevokedAtSettingsGen = nil }
                                if cap == AutomationRevocationJournal.clipboard { automationClipboardRevokedAtSettingsGen = nil }
                                if cap == AutomationRevocationJournal.read { automationReadRevokedAtSettingsGen = nil }
                            }
                            affirmativeJournalFailure = true
                        }
                    }
                }
                journalReconcileFailureStreak = 0
                nextJournalReconcileAttemptAt = .distantPast
                didCommit = true
                syncUnpersistedAutomationOptOutFlag()
                apply(snapshot)
                // A newer write supersedes this one: only the latest may publish its effects.
                guard settingsWrite == settingsGeneration else { return }
                reconcileLaunchAtLoginToCommitted()
                onUpdatePreference?(state.settings.updateChecksEnabled)
                guard recoveryMessage == nil else { return }
                if affirmativeJournalFailure {
                    status = String(localized: "Could not update automation opt-out journal; affected capabilities remain disabled until reconciled.", bundle: L10n.bundle)
                } else if let onCommitStatus {
                    status = onCommitStatus
                }
                let committedShortcutsMatchRequest =
                    lastCommittedSettings.paletteShortcutKeyCode == committedSettings.paletteShortcutKeyCode &&
                    lastCommittedSettings.paletteShortcutModifiers == committedSettings.paletteShortcutModifiers &&
                    lastCommittedSettings.nextShortcutKeyCode == committedSettings.nextShortcutKeyCode &&
                    lastCommittedSettings.nextShortcutModifiers == committedSettings.nextShortcutModifiers
                lastSettingsChangeWasShortcutEdit = isShortcutEdit && committedShortcutsMatchRequest
                lastSettingsChangeShouldRevokeProvisionalShortcuts = !committedShortcutsMatchRequest
                defer {
                    lastSettingsChangeWasShortcutEdit = false
                    lastSettingsChangeShouldRevokeProvisionalShortcuts = false
                }
                onSettingsChanged?(state.settings); if let generation, generation == captureControlGeneration { resumeIfPermitted() }
            } catch is CancellationError {
                guard settingsWrite == settingsGeneration else { return }
                reconcileLaunchAtLoginToCommitted()
                pendingSettings = nil
                pendingSettingsTouchesCapture = false
                pendingSettingsPausedMonitor = false
                updateSettingsOnly(lastCommittedSettings)
                syncCapturePolicy()
                if let onSettingsRollback { onSettingsRollback(state.settings) } else { onSettingsChanged?(state.settings) }
                if let generation, generation == captureControlGeneration { resumeIfPermitted() }
            } catch is ShortcutSettingsError {
                guard settingsWrite == settingsGeneration else { return }
                reconcileLaunchAtLoginToCommitted()
                pendingSettings = nil
                pendingSettingsTouchesCapture = false
                pendingSettingsPausedMonitor = false
                updateSettingsOnly(lastCommittedSettings)
                syncCapturePolicy()
                if let onSettingsRollback { onSettingsRollback(state.settings) } else { onSettingsChanged?(state.settings) }
                if let generation, generation == captureControlGeneration { resumeIfPermitted() }
                let conflictMessage = String(localized: "Open and Queue Next must use different shortcuts. Your previous shortcuts were kept.", bundle: L10n.bundle)
                recordShortcutStatus(conflictMessage)
                shortcutValidationMessage = conflictMessage
            } catch let validationError as SettingsValidationError {
                guard settingsWrite == settingsGeneration else { return }
                reconcileLaunchAtLoginToCommitted()
                pendingSettings = nil
                pendingSettingsTouchesCapture = false
                pendingSettingsPausedMonitor = false
                updateSettingsOnly(lastCommittedSettings)
                syncCapturePolicy()
                if let onSettingsRollback { onSettingsRollback(state.settings) } else { onSettingsChanged?(state.settings) }
                if let generation, generation == captureControlGeneration { resumeIfPermitted() }
                switch validationError {
                case .customRuleLimitExceeded:
                    status = String(localized: "You can save up to 32 custom privacy ignore rules.", bundle: L10n.bundle)
                case .autoStackRuleLimitExceeded:
                    status = String(localized: "You can save up to 32 smart auto-stack rules.", bundle: L10n.bundle)
                case .secretPresetLimitExceeded:
                    status = String(localized: "Too many secret ignore presets are configured.", bundle: L10n.bundle)
                case .collectionLimitExceeded:
                    status = String(localized: "That app list has reached Winnel's maximum limit of 4,096 entries.", bundle: L10n.bundle)
                case .metadataLimitExceeded:
                    status = String(localized: "That setting exceeds Winnel's encrypted metadata limit. Shorten notes, snippets, or custom rules first.", bundle: L10n.bundle)
                case .missingAutoStackTarget:
                    status = String(localized: "That saved stack is no longer available.", bundle: L10n.bundle)
                }
            } catch LibraryError.manifestTooLarge {
                guard settingsWrite == settingsGeneration else { return }
                reconcileLaunchAtLoginToCommitted()
                pendingSettings = nil
                pendingSettingsTouchesCapture = false
                pendingSettingsPausedMonitor = false
                updateSettingsOnly(lastCommittedSettings)
                syncCapturePolicy()
                if let onSettingsRollback { onSettingsRollback(state.settings) } else { onSettingsChanged?(state.settings) }
                if let generation, generation == captureControlGeneration { resumeIfPermitted() }
                status = String(localized: "That setting exceeds Winnel's encrypted metadata limit. Shorten notes, snippets, or custom rules first.", bundle: L10n.bundle)
            } catch let transition as RepositoryTransitionError {
                if settingsWrite == settingsGeneration {
                    pendingSettings = nil
                    pendingSettingsTouchesCapture = false
                    pendingSettingsPausedMonitor = false
                    reconcileLaunchAtLoginToCommitted()
                }
                apply(transition.snapshot)
                if transition.cause is CancellationError {
                    if settingsWrite == settingsGeneration {
                        updateSettingsOnly(lastCommittedSettings)
                        syncCapturePolicy()
                        if let onSettingsRollback { onSettingsRollback(state.settings) } else { onSettingsChanged?(state.settings) }
                        if let generation, generation == captureControlGeneration { resumeIfPermitted() }
                    }
                } else if settingsWrite == settingsGeneration || Self.makesLibraryUnreadable(transition.cause) {
                    fail(transition.cause, incompleteOperation: transition.incompleteOperation)
                }
            } catch {
                if settingsWrite == settingsGeneration { reconcileLaunchAtLoginToCommitted() }
                // A superseded request's failure only matters if it shows the library is unreadable.
                if settingsWrite == settingsGeneration || Self.makesLibraryUnreadable(error) { fail(error) }
            }
        }
        pendingSettingsWriteTasks[settingsTaskID] = task
        settingsWriteTask = task
    }
    private func reconcileLaunchAtLoginToCommitted() {
        guard let applied = launchAtLoginAppliedValue else { return }
        let settled = pendingSettings == nil && pendingSettingsWriteTasks.isEmpty
        if applied != lastCommittedSettings.launchAtLogin {
            let reconciled = loginChoice(lastCommittedSettings.launchAtLogin, previous: applied)
            launchAtLoginAppliedValue = settled ? nil : reconciled
        } else if settled {
            launchAtLoginAppliedValue = nil
        }
    }
    nonisolated static func mergeSettings(requested: Settings, baseline: Settings, current: Settings) -> Settings {
        var result = current
        if requested.onboardingComplete != baseline.onboardingComplete { result.onboardingComplete = requested.onboardingComplete }
        if requested.captureEnabled != baseline.captureEnabled { result.captureEnabled = requested.captureEnabled }
        if requested.capturePaused != baseline.capturePaused { result.capturePaused = requested.capturePaused }
        if requested.pauseUntil != baseline.pauseUntil { result.pauseUntil = requested.pauseUntil }
        if requested.retention != baseline.retention { result.retention = requested.retention }
        if requested.excludedBundleIdentifiers != baseline.excludedBundleIdentifiers {
            let added = requested.excludedBundleIdentifiers.subtracting(baseline.excludedBundleIdentifiers)
            let removed = baseline.excludedBundleIdentifiers.subtracting(requested.excludedBundleIdentifiers)
            result.excludedBundleIdentifiers.formUnion(added)
            result.excludedBundleIdentifiers.subtract(removed)
        }
        if requested.defaultAction != baseline.defaultAction { result.defaultAction = requested.defaultAction }
        if requested.directPasteEnabled != baseline.directPasteEnabled { result.directPasteEnabled = requested.directPasteEnabled }
        if requested.launchAtLogin != baseline.launchAtLogin { result.launchAtLogin = requested.launchAtLogin }
        if requested.updateChecksEnabled != baseline.updateChecksEnabled { result.updateChecksEnabled = requested.updateChecksEnabled }
        if requested.paletteShortcutKeyCode != baseline.paletteShortcutKeyCode || requested.paletteShortcutModifiers != baseline.paletteShortcutModifiers {
            result.paletteShortcutKeyCode = requested.paletteShortcutKeyCode
            result.paletteShortcutModifiers = requested.paletteShortcutModifiers
        }
        if requested.nextShortcutKeyCode != baseline.nextShortcutKeyCode || requested.nextShortcutModifiers != baseline.nextShortcutModifiers {
            result.nextShortcutKeyCode = requested.nextShortcutKeyCode
            result.nextShortcutModifiers = requested.nextShortcutModifiers
        }
        if requested.recentLimit != baseline.recentLimit { result.recentLimit = requested.recentLimit }
        if requested.captureByteLimit != baseline.captureByteLimit { result.captureByteLimit = requested.captureByteLimit }
        if requested.storageByteLimit != baseline.storageByteLimit { result.storageByteLimit = requested.storageByteLimit }
        if requested.effectiveSkippedCaptureKinds != baseline.effectiveSkippedCaptureKinds {
            let added = requested.effectiveSkippedCaptureKinds.subtracting(baseline.effectiveSkippedCaptureKinds)
            let removed = baseline.effectiveSkippedCaptureKinds.subtracting(requested.effectiveSkippedCaptureKinds)
            let merged = result.effectiveSkippedCaptureKinds.union(added).subtracting(removed)
            result.skippedCaptureKinds = merged.isEmpty ? nil : merged
        }
        if requested.showFloatingQueueCard != baseline.showFloatingQueueCard { result.showFloatingQueueCard = requested.showFloatingQueueCard }
        if requested.openPaletteAtPointer != baseline.openPaletteAtPointer { result.openPaletteAtPointer = requested.openPaletteAtPointer }
        if requested.deduplicationMode != baseline.deduplicationMode { result.deduplicationMode = requested.deduplicationMode }
        if requested.directPasteMode != baseline.directPasteMode { result.directPasteMode = requested.directPasteMode }
        if requested.effectiveDirectPasteAllowlist != baseline.effectiveDirectPasteAllowlist {
            let added = requested.effectiveDirectPasteAllowlist.subtracting(baseline.effectiveDirectPasteAllowlist)
            let removed = baseline.effectiveDirectPasteAllowlist.subtracting(requested.effectiveDirectPasteAllowlist)
            let merged = result.effectiveDirectPasteAllowlist.union(added).subtracting(removed)
            result.directPasteAllowlist = merged.isEmpty ? nil : merged
        }
        if requested.effectiveDirectPasteDenylist != baseline.effectiveDirectPasteDenylist {
            let added = requested.effectiveDirectPasteDenylist.subtracting(baseline.effectiveDirectPasteDenylist)
            let removed = baseline.effectiveDirectPasteDenylist.subtracting(requested.effectiveDirectPasteDenylist)
            let merged = result.effectiveDirectPasteDenylist.union(added).subtracting(removed)
            result.directPasteDenylist = merged.isEmpty ? nil : merged
        }
        if requested.plainTextByDefault != baseline.plainTextByDefault { result.plainTextByDefault = requested.plainTextByDefault }
        if requested.interfaceTextSize != baseline.interfaceTextSize { result.interfaceTextSize = requested.interfaceTextSize }
        if requested.palettePresentation != baseline.palettePresentation { result.palettePresentation = requested.palettePresentation }
        if requested.automaticImageOCREnabled != baseline.automaticImageOCREnabled { result.automaticImageOCREnabled = requested.automaticImageOCREnabled }
        if requested.vaultLockEnabled != baseline.vaultLockEnabled { result.vaultLockEnabled = requested.vaultLockEnabled }
        if requested.vaultLockTimeoutMinutes != baseline.vaultLockTimeoutMinutes { result.vaultLockTimeoutMinutes = requested.vaultLockTimeoutMinutes }
        if requested.pauseCaptureWhileLocked != baseline.pauseCaptureWhileLocked { result.pauseCaptureWhileLocked = requested.pauseCaptureWhileLocked }
        if requested.effectiveEnabledSecretIgnorePresetIDs != baseline.effectiveEnabledSecretIgnorePresetIDs {
            let reqSet = Set(requested.effectiveEnabledSecretIgnorePresetIDs)
            let baseSet = Set(baseline.effectiveEnabledSecretIgnorePresetIDs)
            let added = requested.effectiveEnabledSecretIgnorePresetIDs.filter { !baseSet.contains($0) }
            let removed = baseSet.subtracting(reqSet)
            var merged = result.effectiveEnabledSecretIgnorePresetIDs.filter { !removed.contains($0) }
            for id in added where !merged.contains(id) { merged.append(id) }
            result.enabledSecretIgnorePresets = merged.isEmpty ? nil : merged
        }
        if requested.effectiveCustomIgnoreRules != baseline.effectiveCustomIgnoreRules {
            let baseByID = Dictionary(uniqueKeysWithValues: baseline.effectiveCustomIgnoreRules.map { ($0.id, $0) })
            let reqByID = Dictionary(uniqueKeysWithValues: requested.effectiveCustomIgnoreRules.map { ($0.id, $0) })
            var merged = result.effectiveCustomIgnoreRules
            // Remove rules deleted relative to baseline.
            merged.removeAll { baseByID[$0.id] != nil && reqByID[$0.id] == nil }
            // Update modified rules or append newly added rules. Preserve all concurrent additions
            // so the FIFO validator can explicitly reject limit overflow instead of silently dropping rules.
            for rule in requested.effectiveCustomIgnoreRules {
                if let idx = merged.firstIndex(where: { $0.id == rule.id }) {
                    if baseByID[rule.id] != rule { merged[idx] = rule }
                } else if baseByID[rule.id] == nil {
                    merged.append(rule)
                }
            }
            result.customIgnoreRules = merged.isEmpty ? nil : merged
        }
        if requested.allowAutoStackInRAMOnly != baseline.allowAutoStackInRAMOnly { result.allowAutoStackInRAMOnly = requested.allowAutoStackInRAMOnly }
        if requested.dropShelfEnabled != baseline.dropShelfEnabled { result.dropShelfEnabled = requested.dropShelfEnabled }
        if requested.automationControlEnabled != baseline.automationControlEnabled { result.automationControlEnabled = requested.automationControlEnabled }
        if requested.automationWriteEnabled != baseline.automationWriteEnabled { result.automationWriteEnabled = requested.automationWriteEnabled }
        if requested.automationClipboardEnabled != baseline.automationClipboardEnabled { result.automationClipboardEnabled = requested.automationClipboardEnabled }
        if requested.automationReadEnabled != baseline.automationReadEnabled { result.automationReadEnabled = requested.automationReadEnabled }
        if requested.effectiveAutoStackRules != baseline.effectiveAutoStackRules {
            let baseByID = Dictionary(uniqueKeysWithValues: baseline.effectiveAutoStackRules.map { ($0.id, $0) })
            let reqByID = Dictionary(uniqueKeysWithValues: requested.effectiveAutoStackRules.map { ($0.id, $0) })
            var merged = result.effectiveAutoStackRules
            merged.removeAll { baseByID[$0.id] != nil && reqByID[$0.id] == nil }
            for rule in requested.effectiveAutoStackRules {
                if let idx = merged.firstIndex(where: { $0.id == rule.id }) {
                    if baseByID[rule.id] != rule { merged[idx] = rule }
                } else if baseByID[rule.id] == nil {
                    merged.append(rule)
                }
            }
            // Preserve explicit user reordering when the same baseline rule IDs were reordered.
            let baseOrder = baseline.effectiveAutoStackRules.map(\.id)
            let reqOrder = requested.effectiveAutoStackRules.map(\.id)
            if baseOrder != reqOrder && Set(baseOrder) == Set(reqOrder) {
                let rankByID = Dictionary(uniqueKeysWithValues: reqOrder.enumerated().map { ($1, $0) })
                merged.sort { lhs, rhs in
                    let lRank = rankByID[lhs.id] ?? Int.max
                    let rRank = rankByID[rhs.id] ?? Int.max
                    return lRank < rRank
                }
            }
            result.autoStackRules = merged.isEmpty ? nil : merged
        }
        return result
    }
    func finishOnboarding(capture: Bool? = nil, directPaste: Bool, launchAtLogin: Bool, updates: Bool) {
        guard !editsLocked, !isLibraryLocked else { status = String(localized: "Resolve storage recovery before finishing onboarding.", bundle: L10n.bundle); return }
        captureControlGeneration += 1; let generation = captureControlGeneration
        monitor.stop()
        let login = loginChoice(launchAtLogin, previous: state.settings.launchAtLogin)
        Task { do {
            guard let repository else { status = String(localized: "Resolve storage recovery before finishing onboarding.", bundle: L10n.bundle); return }
            let snapshot = try await repository.mutate {
                $0.settings.onboardingComplete = true
                if let capture { $0.settings.captureEnabled = capture }
                $0.settings.directPasteEnabled = directPaste; $0.settings.launchAtLogin = login
                $0.settings.updateChecksEnabled = updates
                if !$0.settings.captureEnabled { $0.settings.pauseUntil = nil; $0.settings.capturePaused = false }
            }
            apply(snapshot); guard recoveryMessage == nil else { return }
            onSettingsChanged?(state.settings)
            onUpdatePreference?(effectiveUpdateChecksEnabled)
            if generation == captureControlGeneration {
                explicitPause = state.settings.capturePaused == true && state.settings.pauseUntil == nil
                resumeIfPermitted()
            }
            onDismissOnboarding?()
        } catch {
            if login != lastCommittedSettings.launchAtLogin {
                _ = loginChoice(lastCommittedSettings.launchAtLogin, previous: login)
            }
            fail(error)
        } }
    }
    func completeOnboarding() { perform({ $0.settings.onboardingComplete = true }, success: String(localized: "Ready. Capture starts when you enable it.", bundle: L10n.bundle)) }
    func requestAccessibility() {
        guard !fixtureRecovery else { status = String(localized: "Accessibility requests are disabled in this synthetic recovery fixture.", bundle: L10n.bundle); return }
        let granted = targetService.requestPermissionFromUserAction()
        status = granted ? String(localized: "Accessibility is available for Direct Paste.", bundle: L10n.bundle) : String(localized: "Accessibility has not been granted. Copy remains available.", bundle: L10n.bundle)
    }
    func capturePaletteTarget() {
        syncCapturePolicy()
        clearPaletteTarget(invalidate: true)
        guard let target = targetService.captureTarget() else { return }
        target.onInvalidated = { [weak self, weak target] in
            guard let self, let target, self.paletteTarget === target else { return }
            self.paletteTarget = nil
            self.activePasteTargetName = nil
        }
        paletteTarget = target
        activePasteTargetName = target.appName
    }
    func clearPaletteTarget(invalidate: Bool = true) {
        if invalidate { paletteTarget?.invalidate() }
        paletteTarget = nil
        activePasteTargetName = nil
    }
    @discardableResult func addDirectPasteAllowlistBundle(_ rawIdentifier: String) -> Bool {
        let identifier = rawIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty else { return false }
        guard !PasteTargetLists.isHardDenied(identifier) else {
            status = String(localized: "Terminals, password managers, and Winnel are always blocked from Direct Paste.", bundle: L10n.bundle)
            return false
        }
        updateSettings { settings in
            var allow = settings.effectiveDirectPasteAllowlist
            allow.insert(identifier)
            settings.directPasteAllowlist = allow
            var deny = settings.effectiveDirectPasteDenylist
            deny.remove(identifier)
            settings.directPasteDenylist = deny.isEmpty ? nil : deny
        }
        return true
    }
    func removeDirectPasteAllowlistBundle(_ identifier: String) {
        updateSettings { settings in
            var allow = settings.effectiveDirectPasteAllowlist
            allow.remove(identifier)
            settings.directPasteAllowlist = allow.isEmpty ? nil : allow
        }
    }
    @discardableResult func addDirectPasteDenylistBundle(_ rawIdentifier: String) -> Bool {
        let identifier = rawIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty else { return false }
        updateSettings { settings in
            var deny = settings.effectiveDirectPasteDenylist
            deny.insert(identifier)
            settings.directPasteDenylist = deny
            var allow = settings.effectiveDirectPasteAllowlist
            allow.remove(identifier)
            settings.directPasteAllowlist = allow.isEmpty ? nil : allow
        }
        return true
    }
    func removeDirectPasteDenylistBundle(_ identifier: String) {
        updateSettings { settings in
            var deny = settings.effectiveDirectPasteDenylist
            deny.remove(identifier)
            settings.directPasteDenylist = deny.isEmpty ? nil : deny
        }
    }
    func loadPreview(_ id: UUID) {
        previewPayload = nil; previewThumbnailData = nil; previewThumbnailImage = nil; previewThumbnailFinished = false; previewLinkAction = nil; previewCodeHighlight = nil; previewSafeHTML = nil; previewOCRText = nil; previewGeneration += 1
        previewTargetID = nil
        let generation = previewGeneration
        guard let targetItem = indexCache.itemsByID[id] ?? state.items.first(where: { $0.id == id }),
              isOrdinarilyEligibleStrict(targetItem) else {
            return
        }
        let expectedOccurrence = targetItem.occurrenceToken
        let itemKind = targetItem.kind
        let fallbackPreviewText = targetItem.textPreview
        let isImage = itemKind == .image
        let isURL = itemKind == .url
        let isFiles = itemKind == .files
        let scheduledBefore = contentSlots[.preview]?.id
        runContentOperation(kind: .preview) { operation in
            // A load that ends without publishing releases the target so reselecting retries.
            defer { if self.previewGeneration == generation, self.previewPayload == nil, self.previewTargetID == id { self.previewTargetID = nil } }
            do {
                guard self.contentOperationIsCurrent(operation), self.previewGeneration == generation else { return }
                guard let payload = try await self.repository?.payloadIfLive(
                    id,
                    requiringOccurrence: expectedOccurrence,
                    requireOrdinarilyEligible: true
                ) else { return }
                guard self.contentOperationIsCurrent(operation), self.previewGeneration == generation else { return }
                let (preview, thumbnail, linkAction, codeHighlight, safeHTML) = try await self.detachedContent { () -> (ClipPayload, Data?, PreviewLinkAction?, CodeHighlightResult?, SafeHTMLPreviewResult?) in
                    let preview = Self.resolvingFileMetadata(payload)
                    try Task.checkCancellation()
                    let bytes = isImage ? payload.representations.first { ["public.png", "public.tiff", "public.jpeg"].contains($0.type) }?.data : nil
                    // ImageIO work cannot be interrupted mid-decode. The preview slot
                    // waits for this worker to finish before loading another payload.
                    let thumbnail = bytes.flatMap { CapturePolicy().thumbnail($0, maximumDimension: 512) }
                    try Task.checkCancellation()
                    let linkAction: PreviewLinkAction?
                    if isURL, let explicit = payload.explicitURLString,
                       let info = LocalLinkInfo(rawString: explicit), info.validatedURL != nil {
                        linkAction = info.isMailto ? .mail : .browser
                    } else {
                        linkAction = nil
                    }
                    let codeHighlight: CodeHighlightResult?
                    let safeHTML: SafeHTMLPreviewResult?
                    if !isImage && !isURL && !isFiles {
                        let excerpt = preview.boundedPlainText()
                        let rawText = excerpt?.text ?? fallbackPreviewText
                        if let text = excerpt?.text, excerpt?.isTruncated == false, ColorLiteral(hexLiteral: text) != nil {
                            safeHTML = nil
                            codeHighlight = nil
                        } else if SafeHTMLPreview.looksLikeHTML(rawText) {
                            let renderedHTML = SafeHTMLPreview.render(rawText)
                            safeHTML = renderedHTML
                            // Precompute HTML source highlight off `@MainActor` so toggling
                            // HTML Source never runs the tokenizer inside SwiftUI's `body`.
                            codeHighlight = CodeHighlighter.highlight(renderedHTML.sourceSnippet, language: .html)
                        } else {
                            safeHTML = nil
                            codeHighlight = CodeHighlighter.highlight(rawText)
                        }
                    } else {
                        safeHTML = nil
                        codeHighlight = nil
                    }
                    try Task.checkCancellation()
                    return (preview, thumbnail, linkAction, codeHighlight, safeHTML)
                }
                guard self.contentOperationIsCurrent(operation), self.previewGeneration == generation,
                      self.selectedItems.first?.id == id || self.libraryInspectedItemID == id,
                      let currentItem = self.indexCache.itemsByID[id] ?? self.state.items.first(where: { $0.id == id }),
                      currentItem.occurrenceToken == expectedOccurrence,
                      self.isOrdinarilyEligibleStrict(currentItem) else { return }
                let resolvedOCR: String?
                if let explicit = self.explicitOCRResult,
                   explicit.itemID == id,
                   explicit.fingerprint == currentItem.fingerprint,
                   explicit.occurrence == expectedOccurrence {
                    resolvedOCR = explicit.text
                } else {
                    resolvedOCR = self.recognizedText(for: currentItem)
                }
                self.previewThumbnailData = thumbnail
                self.previewThumbnailImage = thumbnail.flatMap { NSImage(data: $0) }
                self.previewThumbnailFinished = true; self.previewLinkAction = linkAction; self.previewCodeHighlight = codeHighlight; self.previewSafeHTML = safeHTML; self.previewOCRText = resolvedOCR; self.previewPayload = preview
            }
            catch { if self.contentOperationIsCurrent(operation) { self.fail(error) } }
        }
        if contentSlots[.preview]?.id != scheduledBefore { previewTargetID = id }
    }
    /// Diagnostics render synthetic previews without a repository; the target marks them as loaded.
    func injectFixturePreview(_ payload: ClipPayload, for id: UUID) {
        precondition(fixtureMode, "Injected previews are for synthetic diagnostics only")
        if let explicit = payload.explicitURLString, let info = LocalLinkInfo(rawString: explicit), info.validatedURL != nil {
            previewLinkAction = info.isMailto ? .mail : .browser
        } else {
            previewLinkAction = nil
        }
        previewCodeHighlight = nil
        previewSafeHTML = nil
        previewPayload = payload; previewTargetID = id
    }
    /// Diagnostics render synthetic image cards without a repository.
    func injectFixtureThumbnail(_ image: NSImage, for id: UUID) {
        precondition(fixtureMode, "Injected thumbnails are for synthetic diagnostics only")
        cardThumbnails[id] = image
    }
    /// Diagnostics render synthetic combination sheets without a repository.
    func injectFixtureCombination(_ preview: String) -> UUID {
        precondition(fixtureMode, "Injected combination previews are for synthetic diagnostics only")
        let token = UUID()
        combinationToken = token
        combinationPreview = preview
        return token
    }
    /// Requests a bounded RAM-only thumbnail for a visible image card. Deduplicated, FIFO-capped,
    /// bound to exact occurrence and strict ordinary eligibility inside FIFO and before publication.
    func requestCardThumbnail(_ id: UUID) {
        if cardThumbnails[id] != nil {
            cardThumbnailOrder.removeAll { $0 == id }
            cardThumbnailOrder.append(id)
            return
        }
        guard !pendingThumbnailSet.contains(id), inFlightThumbnailID != id,
              contentOperationIsCurrent(contentGeneration),
              let item = indexCache.itemsByID[id] ?? state.items.first(where: { $0.id == id }),
              item.kind == .image,
              isOrdinarilyEligibleStrict(item) else { return }
        if pendingThumbnailIDs.count >= Self.maxPendingThumbnails {
            let dropped = pendingThumbnailIDs.removeFirst()
            pendingThumbnailSet.remove(dropped)
        }
        pendingThumbnailIDs.append(id)
        pendingThumbnailSet.insert(id)
        guard !cardThumbnailDrainActive else { return }
        drainCardThumbnails()
    }
    private func drainCardThumbnails() {
        cardThumbnailDrainActive = true
        runContentOperation(kind: .cardThumbnails) { [self] operation in
            defer {
                cardThumbnailDrainActive = false
                if !pendingThumbnailIDs.isEmpty, contentOperationIsCurrent(operation) {
                    drainCardThumbnails()
                }
            }
            while !pendingThumbnailIDs.isEmpty && contentOperationIsCurrent(operation) {
                let id = pendingThumbnailIDs.removeFirst()
                pendingThumbnailSet.remove(id)
                guard cardThumbnails[id] == nil,
                      let targetItem = indexCache.itemsByID[id] ?? state.items.first(where: { $0.id == id }),
                      targetItem.kind == .image,
                      isOrdinarilyEligibleStrict(targetItem) else { continue }
                let expectedOccurrence = targetItem.occurrenceToken
                inFlightThumbnailID = id
                defer { if inFlightThumbnailID == id { inFlightThumbnailID = nil } }
                do {
                    guard let payload = try await repository?.payloadIfLive(
                        id,
                        requiringOccurrence: expectedOccurrence,
                        requireOrdinarilyEligible: true
                    ) else { continue }
                    guard contentOperationIsCurrent(operation),
                          let liveAfterRead = indexCache.itemsByID[id] ?? state.items.first(where: { $0.id == id }),
                          liveAfterRead.occurrenceToken == expectedOccurrence,
                          isOrdinarilyEligibleStrict(liveAfterRead) else { continue }
                    let decoded: (Data, Int)? = try await detachedContent {
                        guard let bytes = payload.representations.first(where: { ["public.png", "public.tiff", "public.jpeg"].contains($0.type) })?.data,
                              let png = CapturePolicy().thumbnail(bytes, maximumDimension: 256) else { return nil }
                        try Task.checkCancellation()
                        var decodedBytes = png.count * 4
                        if let src = CGImageSourceCreateWithData(png as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                           let w = props[kCGImagePropertyPixelWidth] as? Int,
                           let h = props[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 {
                            decodedBytes = w * h * 4
                        }
                        return (png, decodedBytes)
                    }
                    guard contentOperationIsCurrent(operation),
                          let liveBeforeStore = indexCache.itemsByID[id] ?? state.items.first(where: { $0.id == id }),
                          liveBeforeStore.occurrenceToken == expectedOccurrence,
                          isOrdinarilyEligibleStrict(liveBeforeStore),
                          let (png, decodedBytes) = decoded, let image = NSImage(data: png) else { continue }
                    storeCardThumbnail(image, bytes: decodedBytes, for: id)
                } catch is CancellationError {
                    return
                } catch {
                    if contentOperationIsCurrent(operation) { fail(error); return }
                }
            }
        }
    }
    private func storeCardThumbnail(_ image: NSImage, bytes: Int, for id: UUID) {
        if let old = cardThumbnailBytes.removeValue(forKey: id) { cardThumbnailTotalBytes = max(0, cardThumbnailTotalBytes - old) }
        cardThumbnailOrder.removeAll { $0 == id }
        cardThumbnails[id] = image
        cardThumbnailBytes[id] = bytes
        cardThumbnailOrder.append(id)
        cardThumbnailTotalBytes += bytes
        while (cardThumbnailOrder.count > Self.maxCardThumbnails || cardThumbnailTotalBytes > Self.maxCardThumbnailDecodedBytes),
              cardThumbnailOrder.count > 1 {
            let oldest = cardThumbnailOrder.removeFirst()
            cardThumbnails.removeValue(forKey: oldest)
            if let old = cardThumbnailBytes.removeValue(forKey: oldest) { cardThumbnailTotalBytes = max(0, cardThumbnailTotalBytes - old) }
        }
    }
    private func markRecentlyCopied(_ id: UUID) {
        copiedBadgeTask?.cancel()
        lastCopiedItemID = id
        copiedBadgeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self, self.lastCopiedItemID == id else { return }
            self.lastCopiedItemID = nil
        }
    }
    private func markRecentlyCopiedSnippet(_ id: UUID) {
        copiedSnippetBadgeTask?.cancel()
        lastCopiedSnippetID = id
        copiedSnippetBadgeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self, self.lastCopiedSnippetID == id else { return }
            self.lastCopiedSnippetID = nil
        }
    }
    var canCopyPlainText: Bool { selectedItems.count == 1 && [.text, .richText, .url].contains(selectedItems[0].kind) }
    func canCopyPlainText(_ item: ClipboardItem) -> Bool { [.text, .richText, .url].contains(item.kind) }
    func cancelPendingClipboardAction(fromSelectionChange: Bool = false) {
        clipboardCancellationGeneration += 1
        if !fromSelectionChange { explicitClipboardCancellationGeneration += 1 }
        contentSlots[.clipboard]?.task.cancel()
    }
    private func revokePendingClipboardAndQueueOwnership() {
        cancelPendingClipboardAction()
        _ = claimClipboard()
    }
    func copySelected(asPlainText: Bool? = nil) { useSelected(paste: false, plainText: asPlainText) }
    /// Primary Return action in the Palette: copies the selected snippet bound to the last
    /// displayed Palette snapshot and highlighted ID when Snippets is active, or invokes the
    /// configured default Copy/Paste action for the selected clip (including an instant first
    /// search match when Return is pressed immediately after typing).
    func invokePrimaryPaletteAction() {
        if libraryScope == .snippets {
            guard let liveID = selectedSnippetID,
                  let displayedID = displayedPaletteSelectedSnippetID,
                  liveID == displayedID,
                  let displayed = displayedPaletteSnippets.first(where: { $0.id == displayedID }) else {
                revokePendingClipboardAndQueueOwnership()
                return
            }
            copySnippet(displayed, surface: .palette)
            return
        }
        if selectedItems.isEmpty, autoSelectPending {
            // Never implicitly invoke a provisional fuzzy result before full-text ranking completes.
            guard paletteSearchComplete else {
                revokePendingClipboardAndQueueOwnership()
                status = String(localized: "Finishing search…", bundle: L10n.bundle)
                return
            }
            if let first = visibleItems.first {
                autoSelectPending = false
                selectedIDs = [first.id]
                selectionOrder = [first.id]
                selectionCursorID = first.id
            }
        }
        if canDirectPasteItem(selectedItems.first) { pasteSelected() } else { copySelected() }
    }
    /// Palette command entry point (e.g. Shift-Return): reconciles against currently visible Palette
    /// results so a newly hidden item cannot be copied before SwiftUI updates.
    func copyVisibleSelected(asPlainText: Bool? = false) {
        guard libraryScope != .snippets else { return }
        reconcilePaletteSelectionToVisible()
        let visibleIDs = Set(visibleItems.map(\.id))
        guard selectedItems.count == 1, let item = selectedItems.first, visibleIDs.contains(item.id) else {
            revokePendingClipboardAndQueueOwnership()
            return
        }
        useSelected(paste: false, plainText: asPlainText)
    }
    /// Shift-Return handler: copies plain text when automatic copy keeps formatting (including
    /// linked images), or copies the original formatting when automatic copy strips to plain text.
    func copyVisibleSelectedInvertedPlainText() {
        let autoPlain = selectedItems.first.map { willAutomaticallyCopyAsPlainText($0) } ?? effectivePlainTextByDefault
        copyVisibleSelected(asPlainText: !autoPlain)
    }
    func pasteSelected(asPlainText: Bool? = nil) { useSelected(paste: true, plainText: asPlainText) }
    /// Copies a specific item by explicit identity (used by Quick Copy ⌘1–9, card double-click,
    /// Library inspector, and transformed text copies). Never relies on truncated textPreview.
    func copyItem(_ id: UUID, asPlainText: Bool? = nil, transform: TextTransform? = nil, dismissPalette: Bool = true) {
        useItem(id, paste: false, plainText: asPlainText, transform: transform, requireSelectionMatch: false, dismissPalette: dismissPalette)
    }
    func pasteItem(_ id: UUID, asPlainText: Bool? = nil) {
        useItem(id, paste: true, plainText: asPlainText, transform: nil, requireSelectionMatch: false, dismissPalette: true)
    }
    func makeSavedDeletionApproval(for item: ClipboardItem) -> SavedDeletionApproval {
        let stacks = state.affectedStacks(for: item.id)
        return SavedDeletionApproval(
            id: item.id,
            occurrence: item.occurrenceToken,
            wasPinned: item.isPinned,
            affectedStackIDs: Set(stacks.map(\.id)),
            affectedStackNames: stacks.map(\.name).sorted()
        )
    }
    /// Copy-first Copy & Delete: atomically validates the occurrence and saved-item approval
    /// inside the repository FIFO BEFORE writing the full original payload to the clipboard, then
    /// hands occurrence- and approval-checked deletion to a tracked confirmed-removal FIFO task so
    /// reopening the palette or quitting cannot orphan the deleted item.
    func copyAndDeleteItem(
        _ id: UUID,
        savedApproval: SavedDeletionApproval? = nil,
        dismissPalette: Bool = true
    ) {
        guard !shuttingDown, !lifecycleSuspended else { return }
        guard !editsLocked else {
            status = String(localized: "Edits are locked until Winnel can open your library.", bundle: L10n.bundle)
            return
        }
        recordUserActivity()
        guard let item = indexCache.itemsByID[id] ?? state.items.first(where: { $0.id == id }),
              isOrdinarilyEligibleStrict(item) else {
            status = String(localized: "That item is no longer available.", bundle: L10n.bundle)
            return
        }
        if let savedApproval, savedApproval.id != id { return }
        if state.isSaved(id) && savedApproval == nil {
            status = String(localized: "Confirm deleting this saved item everywhere before Copy & Delete.", bundle: L10n.bundle)
            return
        }
        let occurrence = savedApproval?.occurrence ?? item.occurrenceToken
        let fifoApproval = savedApproval.map { (wasPinned: $0.wasPinned, affectedStackIDs: $0.affectedStackIDs) }
        let removalGen = nonShutdownLifecycleGeneration
        cancelPendingClipboardAction()
        let token = claimClipboard()
        let explicitCancelGen = explicitClipboardCancellationGeneration
        runContentOperation(kind: .clipboard) { [self] operation in
            do {
                guard let repository else { return }
                let readResult = try await repository.payloadForCopyAndDelete(
                    id,
                    occurrence: occurrence,
                    savedApproval: fifoApproval
                )
                guard contentOperationIsCurrent(operation),
                      ownsClipboard(token),
                      explicitClipboardCancellationGeneration == explicitCancelGen,
                      nonShutdownLifecycleGeneration == removalGen else { return }
                let payload: ClipPayload
                switch readResult {
                case .authorized(let loaded):
                    payload = loaded
                case .missing:
                    status = String(localized: "That item is no longer available.", bundle: L10n.bundle)
                    return
                case .stale:
                    status = String(localized: "Item changed before Copy & Delete. Try again.", bundle: L10n.bundle)
                    return
                case .becameSaved:
                    status = String(localized: "Item was saved before deletion; confirm Delete Everywhere instead.", bundle: L10n.bundle)
                    return
                case .savedReferencesChanged:
                    status = String(localized: "Saved references changed. Review affected stacks before deleting.", bundle: L10n.bundle)
                    return
                }
                guard let validated = try await detachedContent({ PasteboardService.ValidatedOutboundPayload(payload: payload) }) else {
                    if contentOperationIsCurrent(operation) {
                        status = String(localized: "Clipboard write failed. Item was kept.", bundle: L10n.bundle)
                    }
                    return
                }
                guard contentOperationIsCurrent(operation), ownsClipboard(token), explicitClipboardCancellationGeneration == explicitCancelGen else { return }
                guard let liveItem = state.items.first(where: { $0.id == id }),
                      liveItem.occurrenceToken == occurrence else {
                    status = String(localized: "Item changed before Copy & Delete. Try again.", bundle: L10n.bundle)
                    return
                }
                guard isOrdinarilyEligibleStrict(liveItem) else {
                    status = String(localized: "That item is no longer available.", bundle: L10n.bundle)
                    return
                }
                if let approval = savedApproval {
                    let currentStackIDs = Set(state.affectedStacks(for: id).map(\.id))
                    guard liveItem.isPinned == approval.wasPinned, currentStackIDs == approval.affectedStackIDs else {
                        status = String(localized: "Saved references changed. Review affected stacks before deleting.", bundle: L10n.bundle)
                        return
                    }
                } else if state.isSaved(id) {
                    status = String(localized: "Item was saved before deletion; confirm Delete Everywhere instead.", bundle: L10n.bundle)
                    return
                }
                guard pasteboardService.write(validated) else {
                    status = String(localized: "Clipboard write failed. Item was kept.", bundle: L10n.bundle)
                    return
                }
                if dismissPalette { onDismissPalette?() }
                onFeedback?(.copied)
                // Hand off the post-copy deletion to a tracked confirmed-removal task independent
                // of clipboard cancellation or subsequent copies, and drained by shutdown().
                trackMutationTask(confirmedRemoval: true) { [weak self] in
                    guard let self, let repository = self.repository else { return }
                    do {
                        let snapshot = try await repository.mutate(isStillAuthorized: { [weak self] in
                            await MainActor.run {
                                guard let self else { return false }
                                return !self.lifecycleSuspended
                                    && !self.editsLocked
                                    && self.nonShutdownLifecycleGeneration == removalGen
                            }
                        }) { state in
                            guard let live = state.items.first(where: { $0.id == occurrence.id }),
                                  live.occurrenceToken == occurrence else { return }
                            if let approval = savedApproval {
                                let liveStacks = Set(state.affectedStacks(for: occurrence.id).map(\.id))
                                guard live.isPinned == approval.wasPinned, liveStacks == approval.affectedStackIDs else { return }
                            } else if state.isSaved(occurrence.id) {
                                return
                            }
                            _ = state.deleteIfUnchanged(occurrence)
                        }
                        let removed = !snapshot.state.items.contains(where: { $0.id == occurrence.id })
                        self.apply(snapshot)
                        if !snapshot.warning {
                            self.status = removed
                                ? String(localized: "Copied and deleted item.", bundle: L10n.bundle)
                                : String(localized: "Copied. Item or saved stacks changed before deletion; item was kept.", bundle: L10n.bundle)
                        }
                    } catch is CancellationError {
                        self.status = String(localized: "Copied. Item was kept because deletion was interrupted.", bundle: L10n.bundle)
                    } catch {
                        if self.nonShutdownLifecycleGeneration == removalGen || Self.makesLibraryUnreadable(error) {
                            self.fail(error)
                        }
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                if contentOperationIsCurrent(operation) || Self.makesLibraryUnreadable(error) { fail(error) }
            }
        }
    }
    func quickInvokeVisibleItem(at index: Int) {
        if libraryScope == .snippets {
            guard displayedPaletteSnippets.indices.contains(index) else {
                revokePendingClipboardAndQueueOwnership()
                return
            }
            copySnippet(displayedPaletteSnippets[index], surface: .palette)
            return
        }
        let id: UUID
        let currentVisibleIDs = Set(visibleItems.map(\.id))
        if !displayedPaletteItemIDs.isEmpty {
            guard displayedPaletteItemIDs.indices.contains(index) else {
                revokePendingClipboardAndQueueOwnership()
                return
            }
            let candidate = displayedPaletteItemIDs[index]
            guard currentVisibleIDs.contains(candidate) else {
                revokePendingClipboardAndQueueOwnership()
                return
            }
            id = candidate
        } else {
            // Refuse unrendered fallback while ranking is still provisional.
            guard paletteSearchComplete else {
                revokePendingClipboardAndQueueOwnership()
                return
            }
            let items = visibleItems
            guard items.indices.contains(index) else {
                revokePendingClipboardAndQueueOwnership()
                return
            }
            id = items[index].id
        }
        let item = indexCache.itemsByID[id] ?? state.items.first(where: { $0.id == id })
        if canDirectPasteItem(item) { pasteItem(id) } else { copyItem(id) }
    }
    func copyColorFormat(_ id: UUID, format: ColorFormat, dismissPalette: Bool = false) {
        cancelPendingClipboardAction()
        let token = claimClipboard()
        guard let item = state.items.first(where: { $0.id == id }),
              [.text, .richText].contains(item.kind),
              isOrdinarilyEligibleStrict(item) else { return }
        let expectedOccurrence = item.occurrenceToken
        runContentOperation(kind: .clipboard) { [self] operation in
            do {
                guard let payload = try await repository?.payloadIfLive(
                    id,
                    requiringOccurrence: expectedOccurrence,
                    requireOrdinarilyEligible: true
                ) else { return }
                let converted: ClipPayload? = try await detachedContent {
                    guard payload.fileReferences.isEmpty, let text = payload.plainText,
                          let color = ColorLiteral(hexLiteral: text) else { return nil }
                    let formatted = color.formatted(format)
                    return ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(formatted.utf8))])
                }
                guard contentOperationIsCurrent(operation),
                      let live = state.items.first(where: { $0.id == id }),
                      live.occurrenceToken == expectedOccurrence,
                      isOrdinarilyEligibleStrict(live),
                      ownsClipboard(token) else { return }
                guard let converted else {
                    status = String(localized: "This item is not a recognized hex color.", bundle: L10n.bundle)
                    return
                }
                guard pasteboardService.write(converted) else {
                    status = String(localized: "Clipboard write failed.", bundle: L10n.bundle)
                    return
                }
                markRecentlyCopied(id)
                if dismissPalette { onDismissPalette?() }
                status = String(localized: "Copied.", bundle: L10n.bundle)
                onFeedback?(.copied)
            } catch { if contentOperationIsCurrent(operation) { fail(error) } }
        }
    }
    /// Opens a link clip's complete captured `public.url` representation after validating HTTP(S) host or mailto.
    /// Requires a decodable `public.url` representation and never falls back to companion plain text.
    func openLinkItem(_ id: UUID) {
        guard let item = state.items.first(where: { $0.id == id }),
              item.kind == .url,
              isOrdinarilyEligibleStrict(item) else { return }
        let expectedOccurrence = item.occurrenceToken
        runContentOperation(kind: .clipboard) { [self] operation in
            do {
                guard let payload = try await repository?.payloadIfLive(
                    id,
                    requiringOccurrence: expectedOccurrence,
                    requireOrdinarilyEligible: true
                ) else { return }
                guard contentOperationIsCurrent(operation),
                      let live = state.items.first(where: { $0.id == id }),
                      live.occurrenceToken == expectedOccurrence,
                      isOrdinarilyEligibleStrict(live) else { return }
                guard let raw = payload.explicitURLString, let url = LocalLinkInfo.validatedOpenURL(raw) else {
                    status = String(localized: "This link cannot be opened safely.", bundle: L10n.bundle)
                    return
                }
                if !openURLHandler(url) {
                    status = String(localized: "Could not open that link.", bundle: L10n.bundle)
                }
            } catch { if contentOperationIsCurrent(operation) { fail(error) } }
        }
    }
    private func useSelected(paste: Bool, plainText: Bool? = nil) {
        guard selectedItems.count == 1, let item = selectedItems.first else {
            revokePendingClipboardAndQueueOwnership()
            return
        }
        useItem(item.id, paste: paste, plainText: plainText, transform: nil, requireSelectionMatch: true, dismissPalette: true)
    }
    private enum TransformAttempt: Sendable {
        case payload(PasteboardService.ValidatedOutboundPayload)
        case keepOriginal
        case noPlainText
        case transformFailed(TextTransformError)
        case outboundTooLarge
    }
    func copyWithTransformChain(_ itemID: UUID, chainID: UUID, dismissPalette: Bool = true) {
        guard !isLibraryLocked,
              let chain = state.effectiveTransformChains.first(where: { $0.id == chainID }),
              chain.resolvedSteps != nil else { return }
        useItem(itemID, paste: false, plainText: true, transform: nil, transformChain: chain, requireSelectionMatch: false, dismissPalette: dismissPalette)
    }
    private func useItem(_ itemID: UUID, paste: Bool, plainText: Bool?, transform: TextTransform?, transformChain: SavedTransformChain? = nil, requireSelectionMatch: Bool, dismissPalette: Bool, requireOrdinarilyEligible: Bool = true, shelfAuthorization: (@MainActor () -> Bool)? = nil) {
        recordUserActivity()
        cancelPendingClipboardAction()
        let token = claimClipboard()
        guard !isLibraryLocked, let item = state.items.first(where: { $0.id == itemID }) else { return }
        if requireOrdinarilyEligible, !isOrdinarilyEligibleStrict(item) {
            status = String(localized: "That item is no longer available.", bundle: L10n.bundle)
            return
        }
        let expectedOccurrence = item.occurrenceToken
        // Distinguish explicit user Plain Text request from automatic Plain Text by Default.
        let hasTransform = (transform != nil || transformChain != nil)
        let automaticPlainText = (plainText == nil) && !hasTransform && effectivePlainTextByDefault && canCopyPlainText(item)
        let explicitPlainText = (plainText == true)
        let needsText = explicitPlainText || automaticPlainText || hasTransform
        guard !explicitPlainText && !hasTransform || canCopyPlainText(item) else { status = String(localized: "Copy as Plain Text supports text and links.", bundle: L10n.bundle); return }
        let itemKind = item.kind
        let selection = selectionRevision
        let expected = paletteTarget
        runContentOperation(kind: .clipboard) { [self] operation in
            do {
                guard var payload = try await repository?.payloadIfLive(
                    itemID,
                    requiringOccurrence: expectedOccurrence,
                    requireOrdinarilyEligible: requireOrdinarilyEligible,
                    isStillAuthorized: { [weak self] in
                        await MainActor.run {
                            guard let self else { return false }
                            return self.contentOperationIsCurrent(operation)
                                && self.ownsClipboard(token)
                                && (shelfAuthorization?() ?? true)
                        }
                    }
                ) else {
                    if contentOperationIsCurrent(operation), ownsClipboard(token),
                       (!requireSelectionMatch || selectionRevision == selection),
                       (shelfAuthorization?() ?? true) {
                        status = String(localized: "That item is no longer available.", bundle: L10n.bundle)
                    }
                    return
                }
                var validatedPayload: PasteboardService.ValidatedOutboundPayload? = nil
                var convertedToPlainText = false
                if needsText {
                    let original = payload
                    let imageTypes: Set<String> = ["public.png", "public.tiff", "public.jpeg"]
                    let attempt: TransformAttempt = try await detachedContent {
                        // Automatic Plain Text by Default NEVER strips image or file representations
                        // (including linked images that carry both public.url and public.png).
                        if automaticPlainText {
                            if !original.fileReferences.isEmpty || original.representations.contains(where: { imageTypes.contains($0.type) }) {
                                return .keepOriginal
                            }
                        } else {
                            guard original.fileReferences.isEmpty else { return .noPlainText }
                        }
                        let baseText = original.plainText
                        let explicitURL = original.explicitURLString
                        let finalText: String
                        if let transformChain {
                            let sourceText: String
                            if let baseText {
                                sourceText = baseText
                            } else if itemKind == .url, let explicitURL {
                                sourceText = explicitURL
                            } else {
                                return .noPlainText
                            }
                            do {
                                finalText = try transformChain.applyStrict(sourceText, explicitURL: explicitURL, isURLClip: itemKind == .url)
                            } catch let err as TextTransformError {
                                return .transformFailed(err)
                            }
                        } else if let transform {
                            let sourceText: String
                            if let baseText {
                                sourceText = baseText
                            } else if itemKind == .url, let explicitURL {
                                sourceText = explicitURL
                            } else {
                                return .noPlainText
                            }
                            do {
                                finalText = try transform.applyStrict(sourceText, explicitURL: explicitURL, isURLClip: itemKind == .url)
                            } catch let err as TextTransformError {
                                return .transformFailed(err)
                            }
                        } else {
                            // For URL clips, prefer the authoritative URL over companion link title text.
                            let candidate: String? = (itemKind == .url) ? (explicitURL ?? baseText) : baseText
                            guard let candidate else {
                                return automaticPlainText ? .keepOriginal : .noPlainText
                            }
                            finalText = candidate
                        }
                        let result = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(finalText.utf8))])
                        guard let validated = PasteboardService.ValidatedOutboundPayload(payload: result) else { return .outboundTooLarge }
                        return .payload(validated)
                    }
                    switch attempt {
                    case .payload(let converted):
                        validatedPayload = converted
                        payload = converted.payload
                        convertedToPlainText = true
                    case .keepOriginal:
                        convertedToPlainText = false
                    case .noPlainText:
                        if contentOperationIsCurrent(operation), (!requireSelectionMatch || selectionRevision == selection) {
                            status = String(localized: "This item has no supported plain-text representation.", bundle: L10n.bundle)
                        }
                        return
                    case .transformFailed(let err):
                        if contentOperationIsCurrent(operation), (!requireSelectionMatch || selectionRevision == selection) {
                            switch err {
                            case .inputTooLarge:
                                status = String(localized: "This item exceeds the 4 MiB limit for that transform.", bundle: L10n.bundle)
                            case .outputTooLarge:
                                status = String(localized: "Transformed text exceeds the 8 MiB transform output limit.", bundle: L10n.bundle)
                            case .invalidJSON:
                                status = String(localized: "This item is not a valid JSON object or array.", bundle: L10n.bundle)
                            case .invalidURL:
                                status = String(localized: "This item is not a valid HTTP or HTTPS URL.", bundle: L10n.bundle)
                            case .unsupportedTransformStep:
                                status = String(localized: "This transform chain contains a step from a newer version of Winnel.", bundle: L10n.bundle)
                            }
                        }
                        return
                    case .outboundTooLarge:
                        if contentOperationIsCurrent(operation), (!requireSelectionMatch || selectionRevision == selection) {
                            status = String(localized: "Transformed text exceeds the 20 MiB clipboard limit.", bundle: L10n.bundle)
                        }
                        return
                    }
                }
                let finalValidated: PasteboardService.ValidatedOutboundPayload
                if let existing = validatedPayload {
                    finalValidated = existing
                } else {
                    let rawForValidation = payload
                    guard let checked = try await detachedContent({ PasteboardService.ValidatedOutboundPayload(payload: rawForValidation) }) else {
                        if contentOperationIsCurrent(operation), (!requireSelectionMatch || selectionRevision == selection) {
                            status = String(localized: "Clipboard write failed.", bundle: L10n.bundle)
                        }
                        return
                    }
                    finalValidated = checked
                }
                let selectionValid = !requireSelectionMatch || (selectionRevision == selection && selectedIDs == [itemID])
                let shelfValid = shelfAuthorization?() ?? true
                let liveBeforeWrite = state.items.first(where: { $0.id == itemID })
                let occurrenceValid = liveBeforeWrite?.occurrenceToken == expectedOccurrence
                let eligibilityValid = !requireOrdinarilyEligible
                    || (liveBeforeWrite.map { isOrdinarilyEligibleStrict($0) } ?? false)
                guard contentOperationIsCurrent(operation), selectionValid, shelfValid, occurrenceValid, eligibilityValid, ownsClipboard(token) else {
                    if contentOperationIsCurrent(operation), selectionValid, shelfValid, ownsClipboard(token), (!occurrenceValid || !eligibilityValid) {
                        status = String(localized: "That item is no longer available.", bundle: L10n.bundle)
                    }
                    return
                }
                if paste {
                    guard let receipt = pasteboardService.writeReturningReceipt(finalValidated) else {
                        status = String(localized: "Clipboard changed. Paste canceled; copy the selected item again when ready.", bundle: L10n.bundle)
                        return
                    }
                    markRecentlyCopied(itemID)
                    if dismissPalette { onDismissPalette?() }
                    guard pasteboardService.matchesWriteReceipt(receipt) else {
                        status = String(localized: "Clipboard changed. Paste canceled; copy the selected item again when ready.", bundle: L10n.bundle)
                        return
                    }
                    if state.settings.directPasteEnabled, let expected {
                        let isSingleLine = finalValidated.isSingleLineText
                        let result = await targetService.waitForModifiersThenDispatch(to: expected, isSingleLineText: isSingleLine, isCurrent: { [self] in
                            contentOperationIsCurrent(operation) && ownsClipboard(token) && state.settings.directPasteEnabled && pasteboardService.matchesWriteReceipt(receipt)
                        })
                        guard contentOperationIsCurrent(operation), ownsClipboard(token) else { return }
                        switch result {
                        case .indeterminate:
                            status = String(localized: "Paste timed out — check your destination before pasting again.", bundle: L10n.bundle)
                            onFeedback?(.pasteTimedOut)
                        case .dispatched:
                            // Dispatch already fired: never report "Paste canceled" even if another app
                            // changed the clipboard afterward, which could induce a duplicate paste.
                            status = pasteboardService.matchesWriteReceipt(receipt)
                                ? String(localized: "Paste request sent. Destination consumption is unconfirmed.", bundle: L10n.bundle)
                                : String(localized: "Paste request sent; clipboard changed afterward — check your destination before pasting again.", bundle: L10n.bundle)
                            onFeedback?(.pasteSent)
                        case .manualFallback:
                            guard pasteboardService.matchesWriteReceipt(receipt) else {
                                status = String(localized: "Clipboard changed. Paste canceled; copy the selected item again when ready.", bundle: L10n.bundle)
                                return
                            }
                            status = String(localized: "Copied. Press Command-V in your destination.", bundle: L10n.bundle)
                            onFeedback?(.copied)
                        }
                    } else {
                        status = String(localized: "Copied. Press Command-V in your destination.", bundle: L10n.bundle)
                        onFeedback?(.copied)
                    }
                } else {
                    guard pasteboardService.write(finalValidated) else { status = String(localized: "Clipboard write failed.", bundle: L10n.bundle); return }
                    markRecentlyCopied(itemID)
                    if dismissPalette { onDismissPalette?() }
                    status = convertedToPlainText ? String(localized: "Copied as plain text.", bundle: L10n.bundle) : String(localized: "Copied.", bundle: L10n.bundle)
                    onFeedback?(convertedToPlainText ? .copiedPlain : .copied)
                }
            } catch is CancellationError {
                return
            } catch { if contentOperationIsCurrent(operation) { fail(error) } }
        }
    }
    /// Atomically pins an item (idempotently, including RAM-to-disk promotion) and loads its
    /// payload in one FIFO repository transaction, then writes to the clipboard only if this
    /// invocation still owns the clipboard token. Always adopts a committed snapshot first.
    func copyAndPinItem(_ id: UUID, dismissPalette: Bool = true) {
        guard !shuttingDown else { return }
        guard !editsLocked else {
            status = String(localized: "Edits are locked until Winnel can open your library.", bundle: L10n.bundle)
            return
        }
        recordUserActivity()
        cancelPendingClipboardAction()
        let token = claimClipboard()
        guard let targetItem = indexCache.itemsByID[id] ?? state.items.first(where: { $0.id == id }),
              isOrdinarilyEligibleStrict(targetItem) else {
            status = String(localized: "That item is no longer available.", bundle: L10n.bundle)
            return
        }
        let expectedOccurrence = targetItem.occurrenceToken
        let explicitCancelGen = explicitClipboardCancellationGeneration
        let mutationGen = mutationAuthorizationGeneration
        let opGen = contentGeneration
        let retainedQueueIDs = queue?.retainedIDs ?? []
        trackMutationTask { [weak self] in
            guard let self else { return }
            guard let repository = self.repository else {
                self.status = String(localized: "Storage is not ready.", bundle: L10n.bundle)
                return
            }
            do {
                let result = try await repository.pinAndLoadPayload(
                    id,
                    expectedOccurrence: expectedOccurrence,
                    now: nil,
                    sessionRetainedIDs: retainedQueueIDs,
                    isStillAuthorized: { [weak self] in
                        await MainActor.run {
                            guard let self else { return false }
                            return !self.shuttingDown
                                && !self.lifecycleSuspended
                                && !self.editsLocked
                                && self.mutationAuthorizationGeneration == mutationGen
                                && self.promotedSourcesStillStrictlyEligible([id: expectedOccurrence])
                        }
                    }
                )
                self.apply(result.snapshot)
                guard !self.shuttingDown, !self.lifecycleSuspended, self.contentOperationIsCurrent(opGen),
                      self.ownsClipboard(token), self.explicitClipboardCancellationGeneration == explicitCancelGen else {
                    if !result.snapshot.warning, !self.shuttingDown, !self.lifecycleSuspended, self.mutationAuthorizationGeneration == mutationGen {
                        self.status = String(localized: "Item pinned. Clipboard write was canceled or superseded.", bundle: L10n.bundle)
                    }
                    return
                }
                guard let validated = try await self.detachedContent({ PasteboardService.ValidatedOutboundPayload(payload: result.payload) }) else {
                    if !result.snapshot.warning, self.contentOperationIsCurrent(opGen) {
                        self.status = String(localized: "Item pinned, but the clipboard write failed.", bundle: L10n.bundle)
                    }
                    return
                }
                guard !self.shuttingDown, !self.lifecycleSuspended, self.contentOperationIsCurrent(opGen),
                      self.ownsClipboard(token), self.explicitClipboardCancellationGeneration == explicitCancelGen else {
                    if !result.snapshot.warning, !self.shuttingDown, !self.lifecycleSuspended, self.mutationAuthorizationGeneration == mutationGen {
                        self.status = String(localized: "Item pinned. Clipboard write was canceled or superseded.", bundle: L10n.bundle)
                    }
                    return
                }
                guard let liveAfterValidation = self.state.items.first(where: { $0.id == id }),
                      liveAfterValidation.occurrenceToken == expectedOccurrence,
                      liveAfterValidation.isPinned else {
                    if !result.snapshot.warning, !self.shuttingDown, !self.lifecycleSuspended, self.contentOperationIsCurrent(opGen) {
                        self.status = String(localized: "That item is no longer available.", bundle: L10n.bundle)
                    }
                    return
                }
                guard self.pasteboardService.write(validated) else {
                    if !result.snapshot.warning {
                        self.status = String(localized: "Item pinned, but the clipboard write failed.", bundle: L10n.bundle)
                    }
                    return
                }
                self.markRecentlyCopied(id)
                if dismissPalette { self.onDismissPalette?() }
                if !result.snapshot.warning {
                    self.status = String(localized: "Copied and pinned.", bundle: L10n.bundle)
                    self.onFeedback?(.copied)
                }
            } catch let transition as RepositoryTransitionError {
                self.apply(transition.snapshot)
                if !(transition.cause is CancellationError),
                   (self.mutationAuthorizationGeneration == mutationGen || Self.makesLibraryUnreadable(transition.cause)) {
                    self.fail(transition.cause, incompleteOperation: transition.incompleteOperation)
                }
            } catch LibraryError.missingItem {
                if self.mutationAuthorizationGeneration == mutationGen {
                    self.status = String(localized: "That item is no longer available.", bundle: L10n.bundle)
                }
            } catch LibraryError.manifestTooLarge {
                if self.mutationAuthorizationGeneration == mutationGen {
                    self.status = String(localized: "That edit exceeds Winnel's encrypted metadata limit. Remove older items or shorten notes/snippets first.", bundle: L10n.bundle)
                }
            } catch is CancellationError {
                return
            } catch {
                if self.mutationAuthorizationGeneration == mutationGen || Self.makesLibraryUnreadable(error) {
                    self.fail(error)
                }
            }
        }
    }
    /// Explicitly saves normalized optional `title`, `note`, and `tags` to an item by UUID inside
    /// the FIFO transaction, checking the opening baseline so concurrent edits never overwrite silently.
    func updateItemAnnotations(
        itemID: UUID,
        title: String? = nil,
        updateTitle: Bool = false,
        note: String?,
        rawTagInput: String,
        expectedTitle: String? = nil,
        expectedNote: String?,
        expectedTags: [String]?,
        onResult: (@MainActor (Result<Void, Error>) -> Void)? = nil
    ) {
        guard !shuttingDown else { onResult?(.failure(CancellationError())); return }
        guard !editsLocked else {
            status = String(localized: "Edits are locked until Winnel can open your library.", bundle: L10n.bundle)
            onResult?(.failure(RepositoryWriteRefused()))
            return
        }
        let parsedTitle: String?
        let parsedNote: String?
        let parsedTags: [String]?
        do {
            parsedTitle = updateTitle ? try ClipboardAnnotationPolicy.normalizeTitle(title) : nil
            parsedNote = try ClipboardAnnotationPolicy.normalizeNote(note)
            parsedTags = try ClipboardAnnotationPolicy.parseTagInput(rawTagInput)
        } catch {
            status = String(localized: "Titles must be 120 bytes or less (single line), notes 2,000 bytes or less, and items up to 16 tags (48 bytes each, no # or commas).", bundle: L10n.bundle)
            onResult?(.failure(error))
            return
        }
        let isClearingAnnotations = (!updateTitle || parsedTitle == nil) && parsedNote == nil && parsedTags == nil
        let mutationGen = mutationAuthorizationGeneration
        let removalGen = nonShutdownLifecycleGeneration
        trackMutationTask(confirmedRemoval: isClearingAnnotations) { [weak self] in
            guard let self else { return }
            guard let repository = self.repository else {
                self.status = String(localized: "Storage is not ready.", bundle: L10n.bundle)
                onResult?(.failure(RepositoryWriteRefused()))
                return
            }
            do {
                let snapshot = try await repository.mutate(isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        if isClearingAnnotations {
                            return !self.lifecycleSuspended && !self.editsLocked && self.nonShutdownLifecycleGeneration == removalGen
                        }
                        return !self.shuttingDown && !self.lifecycleSuspended && !self.editsLocked && self.mutationAuthorizationGeneration == mutationGen
                    }
                }) { state in
                    try state.updateAnnotations(
                        itemID,
                        title: parsedTitle,
                        updateTitle: updateTitle,
                        note: parsedNote,
                        tags: parsedTags,
                        expectedTitle: expectedTitle,
                        expectedNote: expectedNote,
                        expectedTags: expectedTags,
                        enforceBaseline: true
                    )
                }
                self.apply(snapshot)
                if !snapshot.warning {
                    self.status = String(localized: "Details saved.", bundle: L10n.bundle)
                }
                onResult?(.success(()))
            } catch let transition as RepositoryTransitionError {
                self.apply(transition.snapshot)
                if !(transition.cause is CancellationError),
                   (self.mutationAuthorizationGeneration == mutationGen || Self.makesLibraryUnreadable(transition.cause)) {
                    self.fail(transition.cause, incompleteOperation: transition.incompleteOperation)
                }
                onResult?(.failure(transition.cause))
            } catch LibraryError.missingItem {
                self.status = String(localized: "This item expired or was deleted before your changes were saved.", bundle: L10n.bundle)
                onResult?(.failure(LibraryError.missingItem))
            } catch LibraryError.annotationConflict {
                self.status = String(localized: "This item's title, note or tags changed elsewhere. Reopen the editor to review before saving.", bundle: L10n.bundle)
                onResult?(.failure(LibraryError.annotationConflict))
            } catch LibraryError.manifestTooLarge {
                self.status = String(localized: "That edit exceeds Winnel's encrypted metadata limit. Shorten notes/snippets or remove older entries first.", bundle: L10n.bundle)
                onResult?(.failure(LibraryError.manifestTooLarge))
            } catch VaultError.storageLimit {
                self.status = String(localized: "Storage budget is full. Remove older items or shorten notes/snippets before saving.", bundle: L10n.bundle)
                onResult?(.failure(VaultError.storageLimit))
            } catch is CancellationError {
                onResult?(.failure(CancellationError()))
            } catch {
                if self.mutationAuthorizationGeneration == mutationGen || Self.makesLibraryUnreadable(error) {
                    self.fail(error)
                }
                onResult?(.failure(error))
            }
        }
    }
    func createSnippet(title: String, body: String, folder: String? = nil, onResult: (@MainActor (Result<SavedSnippet, Error>) -> Void)? = nil) {
        guard !shuttingDown else { onResult?(.failure(CancellationError())); return }
        guard !editsLocked else {
            status = String(localized: "Edits are locked until Winnel can open your library.", bundle: L10n.bundle)
            onResult?(.failure(RepositoryWriteRefused()))
            return
        }
        let normalized: (title: String, body: String)
        let normalizedFolder: String?
        do {
            normalized = try ClipboardAnnotationPolicy.normalizeSnippet(title: title, body: body)
            normalizedFolder = try ClipboardAnnotationPolicy.normalizeSnippetFolder(folder)
        } catch {
            status = String(localized: "Snippets require a title (up to 120 bytes), body (up to 16 KiB), and optional folder (up to 64 bytes).", bundle: L10n.bundle)
            onResult?(.failure(error))
            return
        }
        let mutationGen = mutationAuthorizationGeneration
        let newID = UUID()
        let now = Date()
        trackMutationTask { [weak self] in
            guard let self else { return }
            guard let repository = self.repository else {
                self.status = String(localized: "Storage is not ready.", bundle: L10n.bundle)
                onResult?(.failure(RepositoryWriteRefused()))
                return
            }
            do {
                let snapshot = try await repository.mutate(isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return !self.shuttingDown && !self.lifecycleSuspended && !self.editsLocked && self.mutationAuthorizationGeneration == mutationGen
                    }
                }) { state in
                    _ = try state.createSnippet(id: newID, title: normalized.title, body: normalized.body, folder: normalizedFolder, now: now)
                }
                self.apply(snapshot)
                if let created = self.state.effectiveSnippets.first(where: { $0.id == newID }) {
                    if self.libraryScope == .snippets,
                       self.visibleSnippets.contains(where: { $0.id == created.id }) {
                        self.selectedSnippetID = created.id
                    }
                    if !snapshot.warning { self.status = String(localized: "Snippet saved.", bundle: L10n.bundle) }
                    onResult?(.success(created))
                } else {
                    onResult?(.failure(LibraryError.missingSnippet))
                }
            } catch LibraryError.snippetLimitReached {
                self.status = String(localized: "You have reached the 500-snippet limit. Delete a snippet before adding another.", bundle: L10n.bundle)
                onResult?(.failure(LibraryError.snippetLimitReached))
            } catch LibraryError.invalidSnippet {
                self.status = String(localized: "Snippets require a title (up to 120 bytes) and body (up to 16 KiB).", bundle: L10n.bundle)
                onResult?(.failure(LibraryError.invalidSnippet))
            } catch LibraryError.manifestTooLarge {
                self.status = String(localized: "That snippet exceeds Winnel's encrypted metadata limit. Shorten or delete older snippets first.", bundle: L10n.bundle)
                onResult?(.failure(LibraryError.manifestTooLarge))
            } catch VaultError.storageLimit {
                self.status = String(localized: "Storage budget is full. Remove older items or shorten snippets before saving.", bundle: L10n.bundle)
                onResult?(.failure(VaultError.storageLimit))
            } catch is CancellationError {
                onResult?(.failure(CancellationError()))
            } catch {
                if self.mutationAuthorizationGeneration == mutationGen || Self.makesLibraryUnreadable(error) {
                    self.fail(error)
                }
                onResult?(.failure(error))
            }
        }
    }
    func updateSnippet(
        id: UUID,
        title: String,
        body: String,
        folder: String? = nil,
        updateFolder: Bool = false,
        expectedUpdatedAt: Date?,
        onResult: (@MainActor (Result<SavedSnippet, Error>) -> Void)? = nil
    ) {
        guard !shuttingDown else { onResult?(.failure(CancellationError())); return }
        guard !editsLocked else {
            status = String(localized: "Edits are locked until Winnel can open your library.", bundle: L10n.bundle)
            onResult?(.failure(RepositoryWriteRefused()))
            return
        }
        let normalized: (title: String, body: String)
        let normalizedFolder: String?
        do {
            normalized = try ClipboardAnnotationPolicy.normalizeSnippet(title: title, body: body)
            normalizedFolder = updateFolder ? try ClipboardAnnotationPolicy.normalizeSnippetFolder(folder) : nil
        } catch {
            status = String(localized: "Snippets require a title (up to 120 bytes), body (up to 16 KiB), and optional folder (up to 64 bytes).", bundle: L10n.bundle)
            onResult?(.failure(error))
            return
        }
        let mutationGen = mutationAuthorizationGeneration
        let now = Date()
        trackMutationTask { [weak self] in
            guard let self else { return }
            guard let repository = self.repository else {
                self.status = String(localized: "Storage is not ready.", bundle: L10n.bundle)
                onResult?(.failure(RepositoryWriteRefused()))
                return
            }
            do {
                let snapshot = try await repository.mutate(isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return !self.shuttingDown && !self.lifecycleSuspended && !self.editsLocked && self.mutationAuthorizationGeneration == mutationGen
                    }
                }) { state in
                    _ = try state.updateSnippet(id, title: normalized.title, body: normalized.body, folder: normalizedFolder, updateFolder: updateFolder, now: now, expectedUpdatedAt: expectedUpdatedAt)
                }
                self.apply(snapshot)
                if let updated = self.state.effectiveSnippets.first(where: { $0.id == id }) {
                    if !snapshot.warning { self.status = String(localized: "Snippet updated.", bundle: L10n.bundle) }
                    onResult?(.success(updated))
                } else {
                    onResult?(.failure(LibraryError.missingSnippet))
                }
            } catch LibraryError.missingSnippet {
                self.status = String(localized: "That snippet was deleted before your changes were saved.", bundle: L10n.bundle)
                onResult?(.failure(LibraryError.missingSnippet))
            } catch LibraryError.annotationConflict {
                self.status = String(localized: "That snippet changed elsewhere. Reopen the editor to review before saving.", bundle: L10n.bundle)
                onResult?(.failure(LibraryError.annotationConflict))
            } catch LibraryError.invalidSnippet {
                self.status = String(localized: "Snippets require a title (up to 120 bytes) and body (up to 16 KiB).", bundle: L10n.bundle)
                onResult?(.failure(LibraryError.invalidSnippet))
            } catch LibraryError.manifestTooLarge {
                self.status = String(localized: "That edit exceeds Winnel's encrypted metadata limit. Shorten or delete older snippets first.", bundle: L10n.bundle)
                onResult?(.failure(LibraryError.manifestTooLarge))
            } catch VaultError.storageLimit {
                self.status = String(localized: "Storage budget is full. Remove older items or shorten snippets before saving.", bundle: L10n.bundle)
                onResult?(.failure(VaultError.storageLimit))
            } catch is CancellationError {
                onResult?(.failure(CancellationError()))
            } catch {
                if self.mutationAuthorizationGeneration == mutationGen || Self.makesLibraryUnreadable(error) {
                    self.fail(error)
                }
                onResult?(.failure(error))
            }
        }
    }
    func deleteSnippet(_ id: UUID, expectedUpdatedAt: Date? = nil) {
        guard !shuttingDown else { return }
        guard !editsLocked else {
            status = String(localized: "Edits are locked until Winnel can open your library.", bundle: L10n.bundle)
            return
        }
        let removalGen = nonShutdownLifecycleGeneration
        trackMutationTask(confirmedRemoval: true) { [weak self] in
            guard let self else { return }
            guard let repository = self.repository else { return }
            do {
                let snapshot = try await repository.mutate(isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return !self.lifecycleSuspended && !self.editsLocked && self.nonShutdownLifecycleGeneration == removalGen
                    }
                }) { state in
                    guard state.effectiveSnippets.contains(where: { $0.id == id }) else { return }
                    try state.deleteSnippet(id, expectedUpdatedAt: expectedUpdatedAt)
                }
                self.apply(snapshot)
                if !snapshot.warning { self.status = String(localized: "Snippet deleted.", bundle: L10n.bundle) }
            } catch LibraryError.annotationConflict {
                self.status = String(localized: "That snippet was edited elsewhere. Review it before deleting.", bundle: L10n.bundle)
            } catch is CancellationError {
                return
            } catch {
                if self.nonShutdownLifecycleGeneration == removalGen || Self.makesLibraryUnreadable(error) {
                    self.fail(error)
                }
            }
        }
    }
    private enum SnippetRenderAttempt: Sendable {
        case payload(PasteboardService.ValidatedOutboundPayload)
        case renderFailed(SnippetRenderError)
        case outboundTooLarge
    }
    /// Model-owned single-consumer prompt submission verifying request ID and lifecycle generation.
    @discardableResult func submitSnippetPrompt(requestID: UUID, values: [String: String]) -> Bool {
        guard let request = pendingSnippetPrompt,
              request.id == requestID,
              request.editorGeneration == editorInvalidationGeneration,
              !shuttingDown, !lifecycleSuspended, !editsLocked else { return false }
        pendingSnippetPrompt = nil
        copySnippet(request.snippet, promptValues: values, surface: request.surface, dismissPalette: request.dismissPalette)
        return true
    }
    /// Cancels only the matching live prompt request so a superseded sheet can never clear a newer one.
    func cancelSnippetPrompt(requestID: UUID) {
        if pendingSnippetPrompt?.id == requestID {
            pendingSnippetPrompt = nil
        }
    }
    /// Copies an explicit-copy local snippet bound to the exact reviewed version shown in UI.
    func copySnippet(_ snippet: SavedSnippet, promptValues: [String: String] = [:], surface: SnippetPromptRequest.Surface = .palette, now: Date = Date(), dismissPalette: Bool = true) {
        copySnippet(snippet.id, expectedSnippet: snippet, promptValues: promptValues, surface: surface, now: now, dismissPalette: dismissPalette)
    }
    /// Copies an explicit-copy local snippet to the system clipboard. Templates with unfilled
    /// `{{prompt:Name}}` placeholders open an interactive fill-in sheet first without reading
    /// NSPasteboard. Templates without `{{clipboard}}` never read NSPasteboard; templates with
    /// `{{clipboard}}` enforce capture's full permission, marker, provenance, and race gates.
    func copySnippet(_ id: UUID, expectedSnippet: SavedSnippet? = nil, promptValues: [String: String] = [:], surface: SnippetPromptRequest.Surface = .palette, now: Date = Date(), dismissPalette: Bool = true) {
        cancelPendingClipboardAction()
        let token = claimClipboard()
        guard let currentSnippet = state.effectiveSnippets.first(where: { $0.id == id }) else {
            status = String(localized: "That snippet was deleted before it could be copied.", bundle: L10n.bundle)
            return
        }
        if let expectedSnippet, currentSnippet != expectedSnippet {
            status = String(localized: "That snippet changed before it could be copied. Try again.", bundle: L10n.bundle)
            return
        }
        let reviewedSnippet = expectedSnippet ?? currentSnippet
        guard let tokens = try? SnippetRenderer.tokenize(reviewedSnippet.body) else { return }
        let promptNames = SnippetRenderer.promptNames(in: tokens)
        if !promptNames.isEmpty && promptNames.contains(where: { promptValues[$0] == nil }) {
            pendingSnippetPrompt = SnippetPromptRequest(
                snippet: reviewedSnippet,
                promptNames: promptNames,
                surface: surface,
                dismissPalette: dismissPalette,
                editorGeneration: editorInvalidationGeneration
            )
            return
        }
        pendingSnippetPrompt = nil
        let capturedPromptValues = promptValues
        let needsClipboard = tokens.contains(.clipboard)
        let invocationChangeCount: Int? = needsClipboard ? pasteboardService.changeCount : nil
        // Preserve invocation-time, committed, and pending exclusions AND invocation-time Secret
        // Ignore Rules through BOTH provider read and final clipboard publication (matching
        // `automationRunSnippet`) so removing an exclusion or secret rule while waiting on a
        // predecessor or FIFO check can never admit previously blocked clipboard content.
        let invocationExclusions = enforcementSettings.excludedBundleIdentifiers
            .union(lastCommittedSettings.excludedBundleIdentifiers)
            .union(pendingSettings?.excludedBundleIdentifiers ?? [])
            .union(state.settings.excludedBundleIdentifiers)
        let invocationSecretConfig = currentSecretIgnoreConfiguration()
        let cancelGen = clipboardCancellationGeneration
        runContentOperation(kind: .clipboard) { [self] operation in
            do {
                guard contentOperationIsCurrent(operation), ownsClipboard(token), clipboardCancellationGeneration == cancelGen else { return }
                if let repository {
                    let matches = await repository.snippetMatchesInFIFO(reviewedSnippet)
                    guard contentOperationIsCurrent(operation), ownsClipboard(token), clipboardCancellationGeneration == cancelGen else { return }
                    guard matches else {
                        status = String(localized: "That snippet changed before it could be copied. Try again.", bundle: L10n.bundle)
                        return
                    }
                }
                guard state.effectiveSnippets.first(where: { $0.id == id }) == reviewedSnippet else {
                    status = String(localized: "That snippet changed before it could be copied. Try again.", bundle: L10n.bundle)
                    return
                }
                var readChangeCount: Int? = nil
                var clipboardText: String? = nil
                var secretPolicyRevAtRead: UInt64 = secretPolicyRevision
                if needsClipboard, let expectedCount = invocationChangeCount {
                    if monitor.hasPendingRead && monitor.state == .active {
                        await monitor.waitForSettledProvenance(changeCount: expectedCount)
                    }
                    guard contentOperationIsCurrent(operation), ownsClipboard(token), clipboardCancellationGeneration == cancelGen else { return }
                    guard state.effectiveSnippets.first(where: { $0.id == id }) == reviewedSnippet else {
                        status = String(localized: "That snippet changed before it could be copied. Try again.", bundle: L10n.bundle)
                        return
                    }
                    guard pasteboardService.changeCount == expectedCount else {
                        status = String(localized: "Clipboard changed before snippet could read it. Try again.", bundle: L10n.bundle)
                        return
                    }
                    let effectiveExclusionsAtRead = invocationExclusions
                        .union(enforcementSettings.excludedBundleIdentifiers)
                        .union(lastCommittedSettings.excludedBundleIdentifiers)
                        .union(pendingSettings?.excludedBundleIdentifiers ?? [])
                        .union(state.settings.excludedBundleIdentifiers)
                    guard monitor.permitsSnippetClipboard(changeCount: expectedCount, currentExclusions: effectiveExclusionsAtRead) else {
                        status = monitor.isIgnoredChangeCount(expectedCount)
                            ? String(localized: "Current clipboard was skipped by Ignore Next Copy and cannot be inserted into {{clipboard}}.", bundle: L10n.bundle)
                            : String(localized: "Current clipboard cannot be inserted into {{clipboard}} under your active privacy rules.", bundle: L10n.bundle)
                        return
                    }
                    let readResult = await monitor.readPlainTextForSnippet(
                        expectedChangeCount: expectedCount,
                        maxUTF8Bytes: SnippetRenderer.defaultMaxOutputUTF8Bytes
                    )
                    guard contentOperationIsCurrent(operation), ownsClipboard(token), clipboardCancellationGeneration == cancelGen else { return }
                    guard state.effectiveSnippets.first(where: { $0.id == id }) == reviewedSnippet else {
                        status = String(localized: "That snippet changed before it could be copied. Try again.", bundle: L10n.bundle)
                        return
                    }
                    switch readResult {
                    case let .text(text, changeCount):
                        // Always evaluate BOTH invocation-time and current Secret Ignore Rules
                        // off `@MainActor` directly on the actual clipboard text (covering paused,
                        // disabled, or concurrent rule removal while waiting on a predecessor).
                        let secretConfig = currentSecretIgnoreConfiguration()
                        secretPolicyRevAtRead = secretConfig.revision
                        if invocationSecretConfig.isActive || secretConfig.isActive {
                            let matchedSecret = try await detachedContent {
                                (invocationSecretConfig.isActive && invocationSecretConfig.matches(text))
                                    || (secretConfig.isActive && secretConfig.matches(text))
                            }
                            guard contentOperationIsCurrent(operation), ownsClipboard(token), clipboardCancellationGeneration == cancelGen else { return }
                            if matchedSecret {
                                status = String(localized: "Current clipboard matched a privacy rule and was not inserted into {{clipboard}}.", bundle: L10n.bundle)
                                return
                            }
                        }
                        clipboardText = text
                        readChangeCount = changeCount
                    case .blockedMarker:
                        status = String(localized: "Current clipboard is marked private or was just written by Winnel, so {{clipboard}} was not inserted.", bundle: L10n.bundle)
                        return
                    case .permissionDenied:
                        refreshClipboardAccessStatus()
                        status = String(localized: "Clipboard access is denied in macOS, so {{clipboard}} could not be read.", bundle: L10n.bundle)
                        return
                    case .permissionRequired:
                        refreshClipboardAccessStatus()
                        status = String(localized: "Clipboard access needs your permission in Settings before {{clipboard}} can be read.", bundle: L10n.bundle)
                        return
                    case .oversized:
                        status = String(localized: "Current clipboard text is too large to insert into {{clipboard}}.", bundle: L10n.bundle)
                        return
                    case .changed:
                        status = String(localized: "Clipboard changed while reading {{clipboard}}. Try again.", bundle: L10n.bundle)
                        return
                    case .unavailable:
                        status = String(localized: "Current clipboard has no plain text to insert into {{clipboard}}.", bundle: L10n.bundle)
                        return
                    }
                }
                let capturedClipboard = clipboardText
                let attempt: SnippetRenderAttempt = try await detachedContent {
                    let rendered: String
                    do {
                        rendered = try SnippetRenderer.render(
                            tokens: tokens,
                            context: SnippetRenderContext(now: now, clipboardPlainText: capturedClipboard, promptValues: capturedPromptValues)
                        )
                    } catch let err as SnippetRenderError {
                        return .renderFailed(err)
                    }
                    let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(rendered.utf8))])
                    guard let validated = PasteboardService.ValidatedOutboundPayload(payload: payload) else {
                        return .outboundTooLarge
                    }
                    return .payload(validated)
                }
                guard contentOperationIsCurrent(operation), ownsClipboard(token), clipboardCancellationGeneration == cancelGen else { return }
                let payload: PasteboardService.ValidatedOutboundPayload
                switch attempt {
                case .payload(let built):
                    payload = built
                case .renderFailed(.outputTooLarge), .outboundTooLarge:
                    status = String(localized: "Rendered snippet exceeds Winnel's output size limit.", bundle: L10n.bundle)
                    return
                case .renderFailed:
                    status = String(localized: "Current clipboard could not be inserted into {{clipboard}}.", bundle: L10n.bundle)
                    return
                }
                // Bounded off-main secret-policy rescan + final FIFO snippet check so ZERO unchecked
                // interval exists between the last policy revision verification and `writeIfUnchanged`.
                var finalSnippetAndPolicyVerified = false
                for _ in 0..<3 {
                    if readChangeCount != nil, let text = clipboardText {
                        let currentSecret = currentSecretIgnoreConfiguration()
                        if currentSecret.revision != secretPolicyRevAtRead {
                            let scannedRev = currentSecret.revision
                            if currentSecret.isActive {
                                let matchedFinalSecret = try await detachedContent { currentSecret.matches(text) }
                                guard contentOperationIsCurrent(operation), ownsClipboard(token), clipboardCancellationGeneration == cancelGen else { return }
                                if matchedFinalSecret {
                                    status = String(localized: "Current clipboard matched a privacy rule and was not inserted into {{clipboard}}.", bundle: L10n.bundle)
                                    return
                                }
                            }
                            secretPolicyRevAtRead = scannedRev
                        }
                    }
                    if let repository {
                        guard await repository.snippetMatchesInFIFO(reviewedSnippet) else {
                            if contentOperationIsCurrent(operation), ownsClipboard(token), clipboardCancellationGeneration == cancelGen {
                                status = String(localized: "That snippet changed before it could be copied. Try again.", bundle: L10n.bundle)
                            }
                            return
                        }
                        guard contentOperationIsCurrent(operation), ownsClipboard(token), clipboardCancellationGeneration == cancelGen else { return }
                    }
                    guard state.effectiveSnippets.first(where: { $0.id == id }) == reviewedSnippet else {
                        status = String(localized: "That snippet changed before it could be copied. Try again.", bundle: L10n.bundle)
                        return
                    }
                    if readChangeCount == nil || currentSecretIgnoreConfiguration().revision == secretPolicyRevAtRead {
                        finalSnippetAndPolicyVerified = true
                        break
                    }
                }
                guard finalSnippetAndPolicyVerified else {
                    status = String(localized: "Privacy rules changed while preparing snippet. Try again.", bundle: L10n.bundle)
                    return
                }
                if let expectedWriteCount = readChangeCount {
                    guard currentSecretIgnoreConfiguration().revision == secretPolicyRevAtRead else {
                        status = String(localized: "Privacy rules changed while preparing snippet. Try again.", bundle: L10n.bundle)
                        return
                    }
                    let effectiveExclusionsAtWrite = invocationExclusions
                        .union(enforcementSettings.excludedBundleIdentifiers)
                        .union(lastCommittedSettings.excludedBundleIdentifiers)
                        .union(pendingSettings?.excludedBundleIdentifiers ?? [])
                        .union(state.settings.excludedBundleIdentifiers)
                    guard monitor.permitsSnippetClipboard(changeCount: expectedWriteCount, currentExclusions: effectiveExclusionsAtWrite) else {
                        status = monitor.isIgnoredChangeCount(expectedWriteCount)
                            ? String(localized: "Current clipboard was skipped by Ignore Next Copy and cannot be inserted into {{clipboard}}.", bundle: L10n.bundle)
                            : String(localized: "Current clipboard cannot be inserted into {{clipboard}} under your active privacy rules.", bundle: L10n.bundle)
                        return
                    }
                    switch pasteboardService.writeIfUnchanged(payload, expectedChangeCount: expectedWriteCount, permissionOverride: monitor.currentPermissionStatus()) {
                    case .written: break
                    case .changed:
                        status = String(localized: "Clipboard changed before snippet could be copied. Try again.", bundle: L10n.bundle)
                        return
                    case .blockedMarker:
                        status = String(localized: "Current clipboard is marked private or was just written by Winnel, so {{clipboard}} was not inserted.", bundle: L10n.bundle)
                        return
                    case .permissionDenied:
                        refreshClipboardAccessStatus()
                        status = String(localized: "Clipboard access is denied in macOS, so {{clipboard}} could not be read.", bundle: L10n.bundle)
                        return
                    case .permissionRequired:
                        refreshClipboardAccessStatus()
                        status = String(localized: "Clipboard access needs your permission in Settings before {{clipboard}} can be read.", bundle: L10n.bundle)
                        return
                    case .writeFailed:
                        status = String(localized: "Clipboard write failed.", bundle: L10n.bundle)
                        return
                    }
                } else {
                    guard pasteboardService.write(payload) else {
                        status = String(localized: "Clipboard write failed.", bundle: L10n.bundle)
                        return
                    }
                }
                markRecentlyCopiedSnippet(id)
                if dismissPalette { onDismissPalette?() }
                status = String(localized: "Copied snippet.", bundle: L10n.bundle)
                onFeedback?(.copied)
            } catch is CancellationError {
                return
            } catch {
                if contentOperationIsCurrent(operation) { fail(error) }
            }
        }
    }
    /// Verifies that every source occurrence targeted by a promotion (`pinItem`, `setPinned`,
    /// `copyAndPinItem`, `createStack`, `addItems`, library-to-stack drop) is still live, unchanged,
    /// and strictly eligible against committed AND any stricter pending retention at the final
    /// pre-rename authorization boundary.
    private func promotedSourcesStillStrictlyEligible(
        _ requiredOccurrences: [UUID: ItemOccurrence],
        requireRecentIDs: Set<UUID> = []
    ) -> Bool {
        let checkNow = nowProvider()
        let saved = indexCache.savedIDs
        for (itemID, occ) in requiredOccurrences {
            guard let live = indexCache.itemsByID[itemID] ?? state.items.first(where: { $0.id == itemID }),
                  live.occurrenceToken == occ,
                  (!requireRecentIDs.contains(itemID) || live.isRecent),
                  isOrdinarilyEligibleStrict(live, at: checkNow, savedIDs: saved) else {
                return false
            }
        }
        return true
    }

    /// Idempotently pins an item without ever unpinning if clicked twice or already pinned elsewhere,
    /// gated by lifecycle, edit, and strict pending-retention authorization.
    func pinItem(_ id: UUID) {
        guard !shuttingDown, !lifecycleSuspended else { return }
        guard !editsLocked else {
            status = String(localized: "Edits are locked until Winnel can open your library.", bundle: L10n.bundle)
            return
        }
        guard let target = indexCache.itemsByID[id] ?? state.items.first(where: { $0.id == id }),
              isOrdinarilyEligibleStrict(target) else {
            status = String(localized: "This item expired or was deleted before it could be pinned.", bundle: L10n.bundle)
            return
        }
        let requiredOccurrences = [id: target.occurrenceToken]
        let mutationGen = mutationAuthorizationGeneration
        let retainedQueueIDs = queue?.retainedIDs ?? []
        let now = Date()
        trackMutationTask { [weak self] in
            guard let self else { return }
            guard let repository = self.repository else {
                self.status = String(localized: "Storage is not ready.", bundle: L10n.bundle)
                return
            }
            do {
                let snapshot = try await repository.mutate(isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return !self.shuttingDown
                            && !self.lifecycleSuspended
                            && !self.editsLocked
                            && self.mutationAuthorizationGeneration == mutationGen
                            && self.promotedSourcesStillStrictlyEligible(requiredOccurrences)
                    }
                }) { state in
                    guard let live = state.items.first(where: { $0.id == id }),
                          live.occurrenceToken == requiredOccurrences[id] else { throw LibraryError.missingItem }
                    _ = try state.setPinned(id, true, now: now, sessionRetainedIDs: retainedQueueIDs)
                }
                self.apply(snapshot)
                if !snapshot.warning, snapshot.state.items.first(where: { $0.id == id })?.isPinned == true {
                    self.status = String(localized: "Item pinned.", bundle: L10n.bundle)
                }
            } catch let transition as RepositoryTransitionError {
                self.apply(transition.snapshot)
                if !(transition.cause is CancellationError),
                   (self.mutationAuthorizationGeneration == mutationGen || Self.makesLibraryUnreadable(transition.cause)) {
                    self.fail(transition.cause, incompleteOperation: transition.incompleteOperation)
                }
            } catch LibraryError.missingItem {
                self.status = String(localized: "This item expired or was deleted before it could be pinned.", bundle: L10n.bundle)
            } catch LibraryError.manifestTooLarge {
                self.status = String(localized: "That edit exceeds Winnel's encrypted metadata limit. Shorten notes/snippets or remove older entries first.", bundle: L10n.bundle)
            } catch is CancellationError {
                return
            } catch {
                if self.mutationAuthorizationGeneration == mutationGen || Self.makesLibraryUnreadable(error) {
                    self.fail(error)
                }
            }
        }
    }
    func togglePin(_ id: UUID) {
        guard let target = state.items.first(where: { $0.id == id }) else { return }
        setPinned(id, !target.isPinned)
    }
    func setPinned(_ id: UUID, _ desiredPinned: Bool, confirmedRemoval: Bool = false) {
        guard !shuttingDown, !lifecycleSuspended else { return }
        guard !editsLocked else {
            status = String(localized: "Edits are locked until Winnel can open your library.", bundle: L10n.bundle)
            return
        }
        let requiredOccurrences: [UUID: ItemOccurrence]
        if desiredPinned {
            guard let target = indexCache.itemsByID[id] ?? state.items.first(where: { $0.id == id }),
                  isOrdinarilyEligibleStrict(target) else {
                status = String(localized: "This item expired or was deleted before it could be pinned.", bundle: L10n.bundle)
                return
            }
            requiredOccurrences = [id: target.occurrenceToken]
        } else {
            requiredOccurrences = [:]
        }
        let mutationGen = mutationAuthorizationGeneration
        let removalGen = nonShutdownLifecycleGeneration
        let retainedQueueIDs = confirmedRemoval ? [] : (queue?.retainedIDs ?? [])
        let now = Date()
        trackMutationTask(confirmedRemoval: confirmedRemoval) { [weak self] in
            guard let self else { return }
            guard let repository = self.repository else {
                self.status = String(localized: "Storage is not ready.", bundle: L10n.bundle)
                return
            }
            do {
                let snapshot = try await repository.mutate(isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        if confirmedRemoval {
                            return !self.lifecycleSuspended && !self.editsLocked && self.nonShutdownLifecycleGeneration == removalGen
                        }
                        guard !self.shuttingDown && !self.lifecycleSuspended && !self.editsLocked && self.mutationAuthorizationGeneration == mutationGen else {
                            return false
                        }
                        if desiredPinned {
                            return self.promotedSourcesStillStrictlyEligible(requiredOccurrences)
                        }
                        return true
                    }
                }) { state in
                    guard let live = state.items.first(where: { $0.id == id }) else {
                        if desiredPinned { throw LibraryError.missingItem }
                        return
                    }
                    if desiredPinned, let expected = requiredOccurrences[id], live.occurrenceToken != expected {
                        throw LibraryError.missingItem
                    }
                    _ = try state.setPinned(id, desiredPinned, now: now, sessionRetainedIDs: retainedQueueIDs)
                }
                self.apply(snapshot)
            } catch let transition as RepositoryTransitionError {
                self.apply(transition.snapshot)
                if !(transition.cause is CancellationError) {
                    let genMatches = confirmedRemoval ? (self.nonShutdownLifecycleGeneration == removalGen) : (self.mutationAuthorizationGeneration == mutationGen)
                    if genMatches || Self.makesLibraryUnreadable(transition.cause) {
                        self.fail(transition.cause, incompleteOperation: transition.incompleteOperation)
                    }
                }
            } catch LibraryError.missingItem {
                let current = await repository.currentSnapshot()
                if self.mutationAuthorizationGeneration == mutationGen {
                    if current.revision > self.appliedRevision {
                        self.apply(current)
                    }
                    self.status = String(localized: "This item expired or was deleted before it could be pinned.", bundle: L10n.bundle)
                }
            } catch LibraryError.manifestTooLarge {
                self.status = String(localized: "That edit exceeds Winnel's encrypted metadata limit. Shorten notes/snippets or remove older entries first.", bundle: L10n.bundle)
            } catch is CancellationError {
                return
            } catch {
                let genMatches = confirmedRemoval ? (self.nonShutdownLifecycleGeneration == removalGen) : (self.mutationAuthorizationGeneration == mutationGen)
                if genMatches || Self.makesLibraryUnreadable(error) {
                    self.fail(error)
                }
            }
        }
    }
    func createStack(name: String) {
        let itemsToAdd = selectedItems
        let ids = itemsToAdd.map(\.id)
        guard !shuttingDown, !lifecycleSuspended else { return }
        guard !editsLocked else { status = String(localized: "Edits are locked until Winnel can open your library.", bundle: L10n.bundle); return }
        guard itemsToAdd.allSatisfy({ isOrdinarilyEligibleStrict($0) }) else {
            status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
            return
        }
        let requiredOccurrences = Dictionary(uniqueKeysWithValues: itemsToAdd.map { ($0.id, $0.occurrenceToken) })
        let mutationGen = mutationAuthorizationGeneration
        trackMutationTask { [weak self] in
            guard let self else { return }
            guard let repository = self.repository else { self.status = String(localized: "Storage is not ready.", bundle: L10n.bundle); return }
            do {
                let snapshot = try await repository.mutate(isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return !self.shuttingDown
                            && !self.lifecycleSuspended
                            && !self.editsLocked
                            && self.mutationAuthorizationGeneration == mutationGen
                            && self.promotedSourcesStillStrictlyEligible(requiredOccurrences)
                    }
                }) { state in
                    guard ids.allSatisfy({ id in
                        guard let live = state.items.first(where: { $0.id == id }) else { return false }
                        return live.occurrenceToken == requiredOccurrences[id]
                    }) else {
                        throw StaleSelectionError.expired
                    }
                    _ = try state.createStack(name: name, itemIDs: ids)
                }
                self.apply(snapshot)
                if !snapshot.warning { self.status = String(localized: "Stack saved.", bundle: L10n.bundle) }
            } catch let transition as RepositoryTransitionError {
                self.apply(transition.snapshot)
                if !(transition.cause is CancellationError),
                   (self.mutationAuthorizationGeneration == mutationGen || Self.makesLibraryUnreadable(transition.cause)) {
                    self.fail(transition.cause, incompleteOperation: transition.incompleteOperation)
                }
            } catch LibraryError.missingItem {
                if self.mutationAuthorizationGeneration == mutationGen {
                    self.status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
                }
            } catch StaleSelectionError.expired {
                self.status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
            } catch LibraryError.invalidAnnotation {
                self.status = String(localized: "You have reached Winnel's maximum saved stack limit.", bundle: L10n.bundle)
            } catch LibraryError.manifestTooLarge {
                self.status = String(localized: "That edit exceeds Winnel's encrypted metadata limit. Shorten notes/snippets or remove older entries first.", bundle: L10n.bundle)
            } catch is CancellationError {
                return
            } catch {
                if self.mutationAuthorizationGeneration == mutationGen || Self.makesLibraryUnreadable(error) {
                    self.fail(error)
                }
            }
        }
    }
    func renameStack(_ id: UUID, name: String) { perform { guard $0.stacks.contains(where: { $0.id == id }) else { return }; try $0.renameStack(id, name: name) } }
    func reorderStack(_ id: UUID, itemIDs: [UUID]) { perform { try $0.reorderStack(id, itemIDs: itemIDs) } }
    func moveStackItem(stackID: UUID, itemID: UUID, toTargetID targetID: UUID) {
        perform { _ = $0.moveStackItem(stackID, itemID: itemID, toTargetID: targetID) }
    }
    func moveStackItem(stackID: UUID, itemID: UUID, by offset: Int) {
        perform { _ = $0.moveStackItem(stackID, itemID: itemID, by: offset) }
    }
    func deleteStack(_ id: UUID) {
        if activeCombinationStackID == id { clearCombinationState() }
        if activeExportStackID == id {
            exportGeneration += 1
            activeExportStackID = nil
            activeExportItemIDs.removeAll()
            activeExportOccurrences.removeAll()
            contentSlots[.exportPreparation]?.task.cancel()
        }
        if activeQueuePreparationStackID == id {
            queueGeneration += 1
            activeQueuePreparationStackID = nil
            activeQueuePreparationIDs.removeAll()
            contentSlots[.queuePreparation]?.task.cancel()
        }
        let retainedQueueIDs = queue?.retainedIDs ?? []
        perform(confirmedRemoval: true) { _ = $0.deleteStack(id, now: Date(), sessionRetainedIDs: retainedQueueIDs) }
    }
    func addToStack(_ id: UUID) { addItems(selectedItems.map(\.id), toStack: id) }
    func addItems(_ ids: [UUID], toStack id: UUID) {
        guard !ids.isEmpty, !shuttingDown, !lifecycleSuspended else { return }
        guard !editsLocked else {
            status = String(localized: "Edits are locked until Winnel can open your library.", bundle: L10n.bundle)
            return
        }
        var requiredOccurrences: [UUID: ItemOccurrence] = [:]
        requiredOccurrences.reserveCapacity(ids.count)
        for itemID in ids {
            guard let live = indexCache.itemsByID[itemID] ?? state.items.first(where: { $0.id == itemID }),
                  isOrdinarilyEligibleStrict(live) else {
                status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
                return
            }
            requiredOccurrences[itemID] = live.occurrenceToken
        }
        let frozenOccurrences = requiredOccurrences
        let mutationGen = mutationAuthorizationGeneration
        let retainedQueueIDs = queue?.retainedIDs ?? []
        let now = Date()
        trackMutationTask { [weak self] in
            guard let self else { return }
            guard let repository = self.repository else {
                self.status = String(localized: "Storage is not ready.", bundle: L10n.bundle)
                return
            }
            do {
                let snapshot = try await repository.mutate(isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return !self.shuttingDown
                            && !self.lifecycleSuspended
                            && !self.editsLocked
                            && self.mutationAuthorizationGeneration == mutationGen
                            && self.promotedSourcesStillStrictlyEligible(frozenOccurrences)
                    }
                }) { state in
                    guard let stack = state.stacks.first(where: { $0.id == id }) else {
                        throw LibraryError.missingStack
                    }
                    var members = stack.memberships
                    for itemID in ids {
                        guard let live = state.items.first(where: { $0.id == itemID }),
                              live.occurrenceToken == frozenOccurrences[itemID] else {
                            throw LibraryError.missingItem
                        }
                        if !members.contains(where: { $0.itemID == itemID }) {
                            members.append(.init(itemID: itemID))
                        }
                    }
                    _ = try state.setMemberships(id, memberships: members, now: now, sessionRetainedIDs: retainedQueueIDs)
                }
                self.apply(snapshot)
                if !snapshot.warning { self.status = String(localized: "Added to stack.", bundle: L10n.bundle) }
            } catch let transition as RepositoryTransitionError {
                self.apply(transition.snapshot)
                if !(transition.cause is CancellationError),
                   (self.mutationAuthorizationGeneration == mutationGen || Self.makesLibraryUnreadable(transition.cause)) {
                    self.fail(transition.cause, incompleteOperation: transition.incompleteOperation)
                }
            } catch LibraryError.missingStack {
                if self.mutationAuthorizationGeneration == mutationGen {
                    self.status = String(localized: "That saved stack is no longer available.", bundle: L10n.bundle)
                }
            } catch LibraryError.missingItem {
                if self.mutationAuthorizationGeneration == mutationGen {
                    self.status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
                }
            } catch LibraryError.manifestTooLarge {
                self.status = String(localized: "That edit exceeds Winnel's encrypted metadata limit. Shorten notes/snippets or remove older entries first.", bundle: L10n.bundle)
            } catch is CancellationError {
                return
            } catch {
                if self.mutationAuthorizationGeneration == mutationGen || Self.makesLibraryUnreadable(error) {
                    self.fail(error)
                }
            }
        }
    }
    func removeFromStack(_ id: UUID, itemID: UUID) {
        let retainedQueueIDs = queue?.retainedIDs ?? []
        perform(confirmedRemoval: true) { state in guard let stack = state.stacks.first(where: { $0.id == id }) else { return }; _ = try state.setMemberships(id, memberships: stack.memberships.filter { $0.itemID != itemID }, now: Date(), sessionRetainedIDs: retainedQueueIDs) }
    }
    func associateURL(stackID: UUID, itemID: UUID, url: String?) {
        if let url, LocalLinkInfo.validatedOpenURL(url) == nil { status = String(localized: "Use an absolute HTTP, HTTPS or mailto URL.", bundle: L10n.bundle); return }
        let retainedQueueIDs = queue?.retainedIDs ?? []
        perform { state in guard let stack = state.stacks.first(where: { $0.id == stackID }) else { return }; var members = stack.memberships; guard let index = members.firstIndex(where: { $0.itemID == itemID }) else { return }; members[index].associatedURL = url; _ = try state.setMemberships(stackID, memberships: members, now: Date(), sessionRetainedIDs: retainedQueueIDs) }
    }
    func deleteEverywhere(_ id: UUID) { deleteEverywhere([id]) }
    func deleteEverywhere(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        invalidateContentOperations(clearOCRCache: false, cancelDrops: false)
        perform(confirmedRemoval: true, { state in for id in ids { state.deleteEverywhere(id) } }, success: ids.count == 1 ? String(localized: "Deleted from all app locations.", bundle: L10n.bundle) : String(localized: "Deleted \(ids.count) items from all app locations.", bundle: L10n.bundle))
    }
    /// Runs the real library mutation on a copy so confirmations name exactly what would be removed.
    private func simulatedRemovals(_ change: (inout LibraryState) throws -> Set<UUID>) -> Set<UUID> {
        var copy = state
        guard var removed = try? change(&copy) else { return [] }
        // The repository save step also trims RAM-only history to its memory budget.
        if copy.settings.retention == .ramOnly { removed.formUnion(copy.trimUnsavedRAM(budget: LibraryRepository.ramBudget)) }
        return removed
    }
    func unpinWouldRemove(_ id: UUID) -> Bool { simulatedRemovals { try $0.setPinned(id, false, now: Date()) }.contains(id) }
    func stackRemovalWouldRemove(stackID: UUID, itemID: UUID) -> Bool {
        simulatedRemovals { state in
            guard let stack = state.stacks.first(where: { $0.id == stackID }) else { return [] }
            return try state.setMemberships(stackID, memberships: stack.memberships.filter { $0.itemID != itemID }, now: Date())
        }.contains(itemID)
    }
    func itemsRemovedByDeletingStack(_ id: UUID) -> Int { simulatedRemovals { $0.deleteStack(id, now: Date()) }.count }
    /// Mirrors the settings transaction for retention and recent-limit changes so confirmation dialogs
    /// show the exact number of unsaved recent items that would be removed now.
    func itemsRemovedByPolicyChange(retention: Retention? = nil, recentLimit: Int? = nil) -> Int {
        simulatedRemovals { state in
            let previous = state.settings.retention
            let targetRetention = retention ?? previous
            state.settings.retention = targetRetention
            if let recentLimit {
                state.settings.recentLimit = min(max(1, recentLimit), Settings.maxRecentLimit)
            }
            var removed = previous != .ramOnly && targetRetention == .ramOnly ? state.clearRecent() : []
            removed.formUnion(state.enforceRetention(now: Date()))
            return removed
        }.count
    }
    /// Mirrors the settings transaction: switching to RAM-only clears unsaved recent items first.
    func itemsRemovedByRetention(_ retention: Retention) -> Int {
        itemsRemovedByPolicyChange(retention: retention)
    }
    func itemsRemovedByRecentLimit(_ limit: Int) -> Int {
        itemsRemovedByPolicyChange(recentLimit: limit)
    }
    func clearRecent() { invalidateContentOperations(clearOCRCache: false, cancelDrops: false); perform(confirmedRemoval: true, { _ = $0.clearRecent() }, success: String(localized: "Recent history cleared. Saved items remain.", bundle: L10n.bundle)) }
    func makeClearRecentWindow(since cutoff: Date, title: String) -> ClearRecentWindow {
        let occurrences = Set(state.items.filter { $0.isRecent && $0.copiedAt >= cutoff }.map(\.occurrenceToken))
        return ClearRecentWindow(title: title, approvedOccurrences: occurrences)
    }
    func itemsRemovedByClearRecent(_ window: ClearRecentWindow) -> Int {
        simulatedRemovals { $0.clearRecent(matching: window.approvedOccurrences) }.count
    }
    func clearRecent(_ window: ClearRecentWindow) {
        guard !window.approvedOccurrences.isEmpty else { return }
        invalidateContentOperations(clearOCRCache: false, cancelDrops: false)
        let occurrences = window.approvedOccurrences
        perform(confirmedRemoval: true, { _ = $0.clearRecent(matching: occurrences) }, success: String(localized: "Matching recent history cleared. Saved items remain.", bundle: L10n.bundle))
    }
    func resetStorageAfterConfirmation() {
        let requiresAuth = isLibraryLocked || (enforcementSettings.effectiveVaultLockEnabled && !libraryReady)
        if requiresAuth {
            guard deviceAuthenticator.canAuthenticate() else {
                status = String(localized: "macOS authentication is required to erase a locked library, but authentication is unavailable. Check Touch ID & Password settings.", bundle: L10n.bundle)
                return
            }
            authGeneration &+= 1
            let expectedAuth = authGeneration
            let expectedRecovery = recoveryGeneration
            Task { [weak self] in
                guard let self, !self.shuttingDown else { return }
                let reason = String(localized: "Authenticate to erase the encrypted Winnel library", bundle: L10n.bundle)
                let result = await self.deviceAuthenticator.authenticate(reason: reason)
                guard !self.shuttingDown else { return }
                guard result == .authenticated else {
                    switch result {
                    case .unavailable:
                        self.status = String(localized: "macOS authentication is unavailable. Library was not erased.", bundle: L10n.bundle)
                    case .failed:
                        self.status = String(localized: "Authentication failed. Library was not erased.", bundle: L10n.bundle)
                    case .canceled, .authenticated:
                        self.status = String(localized: "Authentication canceled. Library was not erased.", bundle: L10n.bundle)
                    }
                    return
                }
                guard self.authGeneration == expectedAuth,
                      self.recoveryGeneration == expectedRecovery,
                      !self.screenLocked else {
                    self.status = String(localized: "Authentication expired before erase began. Library was not erased.", bundle: L10n.bundle)
                    return
                }
                self.performDeleteAllData(expectedAuth: expectedAuth, expectedRecovery: expectedRecovery)
            }
            return
        }
        performDeleteAllData(expectedAuth: nil, expectedRecovery: nil)
    }
    func deleteAllData() {
        guard !isLibraryLocked else { return }
        performDeleteAllData(expectedAuth: nil, expectedRecovery: nil)
    }
    private func performDeleteAllData(expectedAuth: UInt64?, expectedRecovery: Int?) {
        resetGeneration += 1
        let startResetGen = resetGeneration
        let startSuspensionGen = suspensionGeneration
        let startAccessGen = accessGeneration
        let startAuthGen = expectedAuth ?? authGeneration
        let startRecoveryGen = expectedRecovery ?? recoveryGeneration
        cancelPendingSettingsAndReconcileExternalEffects()
        clearDropShelfForLifecycle(hidePanel: true)
        captureControlGeneration += 1; explicitPause = true; invalidateOpenEditorsForLifecycle(); invalidateContentOperations(clearOCRAttempts: true); monitor.pause()
        let startControlRev = automationControlRevokedAtSettingsGen
        let startWriteRev = automationWriteRevokedAtSettingsGen
        let startClipboardRev = automationClipboardRevokedAtSettingsGen
        let startReadRev = automationReadRevokedAtSettingsGen
        var revokedForReset: Set<String>
        switch AutomationRevocationJournal.load(for: revocationJournalDirectory) {
        case .loaded(let set): revokedForReset = set
        case .failed: revokedForReset = AutomationRevocationJournal.allCapabilities
        }
        if automationJournalUnreadable { revokedForReset.formUnion(AutomationRevocationJournal.allCapabilities) }
        revokedForReset.formUnion(automationJournalFailedCapabilities)
        if startControlRev != nil { revokedForReset.insert(AutomationRevocationJournal.control) }
        if startWriteRev != nil { revokedForReset.insert(AutomationRevocationJournal.write) }
        if startClipboardRev != nil { revokedForReset.insert(AutomationRevocationJournal.clipboard) }
        if startReadRev != nil { revokedForReset.insert(AutomationRevocationJournal.read) }
        let frozenRevokedForReset = revokedForReset
        let recoverySeed = fixtureRecoverySeed
        trackMutationTask(confirmedRemoval: true) { [weak self] in
            guard let self else { return }
            do {
                guard let repository = self.repository else { self.status = String(localized: "The storage directory cannot safely be opened. Close other Winnel instances or restore directory access, then retry.", bundle: L10n.bundle); return }
                let resetSnapshot = try await repository.reset(
                    pausingCapture: true,
                    revokedAutomationCapabilities: frozenRevokedForReset,
                    isStillAuthorized: { [weak self] in
                        await MainActor.run {
                            guard let self else { return false }
                            // Confirmed Delete All Data drains across shutdown (matching other confirmed
                            // removals), while still revoking on screen lock, manual lock, suspension,
                            // or a newer recovery/reset transition.
                            guard !self.screenLocked,
                                  self.resetGeneration == startResetGen,
                                  self.suspensionGeneration == startSuspensionGen,
                                  self.accessGeneration == startAccessGen,
                                  self.authGeneration == startAuthGen,
                                  self.recoveryGeneration == startRecoveryGen else { return false }
                            return true
                        }
                    },
                    onBeforeCommit: {
                        // Only an explicit reset of the generated fixture releases its RAM key,
                        // right after vault files are removed and before the paused manifest saves.
                        if let recoverySeed { await recoverySeed.keys.release() }
                    }
                )
                self.libraryReady = true
                self.recoveryMessage = nil; self.explicitPause = true
                let preserveNewerLock = self.screenLocked
                    || self.lifecycleSuspended
                    || self.suspensionGeneration != startSuspensionGen
                    || self.accessGeneration != startAccessGen
                    || self.authGeneration != startAuthGen
                let wasLocked = self.isLibraryLocked
                if !preserveNewerLock {
                    self.isLibraryLocked = false
                    self.accessState = .unlocked
                    self.reopenDragAccessGate()
                }
                // Clear ONLY revocations resolved by this atomic reset (never wiping a newer opt-out
                // that arrived while reset was in flight, and consuming journal removal outcomes so
                // a failed removal stays tracked for any subsequent affirmative ON edit!).
                var resolvedJournal: [String] = []
                @MainActor func collectResetResolved(_ cap: String, enabledAfterReset: Bool, startRev: Int?, currentRev: inout Int?) {
                    guard !enabledAfterReset, currentRev == startRev else { return }
                    currentRev = nil
                    if frozenRevokedForReset.contains(cap)
                        || self.automationJournalConfirmedCapabilities.contains(cap)
                        || self.automationJournalHydratedUnconfirmedCapabilities.contains(cap)
                        || self.automationJournalFailedCapabilities.contains(cap)
                        || self.automationManifestDurabilityUnconfirmedCapabilities.contains(cap)
                        || self.automationJournalRemovalFailedGen[cap] != nil {
                        resolvedJournal.append(cap)
                    }
                }
                collectResetResolved(AutomationRevocationJournal.control, enabledAfterReset: resetSnapshot.state.settings.effectiveAutomationControlEnabled, startRev: startControlRev, currentRev: &self.automationControlRevokedAtSettingsGen)
                collectResetResolved(AutomationRevocationJournal.write, enabledAfterReset: resetSnapshot.state.settings.effectiveAutomationWriteEnabled, startRev: startWriteRev, currentRev: &self.automationWriteRevokedAtSettingsGen)
                collectResetResolved(AutomationRevocationJournal.clipboard, enabledAfterReset: resetSnapshot.state.settings.effectiveAutomationClipboardEnabled, startRev: startClipboardRev, currentRev: &self.automationClipboardRevokedAtSettingsGen)
                collectResetResolved(AutomationRevocationJournal.read, enabledAfterReset: resetSnapshot.state.settings.effectiveAutomationReadEnabled, startRev: startReadRev, currentRev: &self.automationReadRevokedAtSettingsGen)
                let resetManifestSynced = !resetSnapshot.manifestDurabilityUnconfirmed && !resetSnapshot.manifestDirSyncPending && resetSnapshot.manifestDirSyncedOnCommit
                if !resetManifestSynced {
                    self.vaultManifestDirSyncPending = true
                    self.automationManifestDurabilityUnconfirmedCapabilities.formUnion(resolvedJournal)
                    for cap in resolvedJournal {
                        self.unconfirmedManifestRevisionByCapability[cap] = max(self.unconfirmedManifestRevisionByCapability[cap] ?? 0, resetSnapshot.revision)
                        if !self.automationJournalConfirmedCapabilities.contains(cap) {
                            self.automationJournalFailedCapabilities.insert(cap)
                        }
                    }
                } else if self.automationJournalUnreadable {
                    self.vaultManifestDirSyncPending = false
                    self.startupVaultDirSyncConfirmed = true
                    self.lastConfirmedVaultDirSyncRevision = max(self.lastConfirmedVaultDirSyncRevision, resetSnapshot.revision)
                    let allOff = !resetSnapshot.state.settings.effectiveAutomationControlEnabled
                        && !resetSnapshot.state.settings.effectiveAutomationWriteEnabled
                        && !resetSnapshot.state.settings.effectiveAutomationClipboardEnabled
                        && !resetSnapshot.state.settings.effectiveAutomationReadEnabled
                    if allOff && AutomationRevocationJournal.clear(for: self.revocationJournalDirectory) {
                        self.automationJournalUnreadable = false
                        self.automationJournalFailedCapabilities.removeAll()
                        self.automationJournalConfirmedCapabilities.removeAll()
                        self.automationJournalHydratedUnconfirmedCapabilities.removeAll()
                        self.automationManifestDurabilityUnconfirmedCapabilities.removeAll()
                        self.unconfirmedManifestRevisionByCapability.removeAll()
                        self.automationJournalRemovalFailedGen.removeAll()
                    }
                } else if !resolvedJournal.isEmpty {
                    self.vaultManifestDirSyncPending = false
                    self.startupVaultDirSyncConfirmed = true
                    self.lastConfirmedVaultDirSyncRevision = max(self.lastConfirmedVaultDirSyncRevision, resetSnapshot.revision)
                    self.automationManifestDurabilityUnconfirmedCapabilities.subtract(resolvedJournal)
                    for cap in resolvedJournal { self.unconfirmedManifestRevisionByCapability.removeValue(forKey: cap) }
                    let requireDirSyncWhenAbsent = resolvedJournal.contains(where: { self.automationJournalRemovalFailedGen[$0] != nil })
                    switch AutomationRevocationJournal.removeWithOutcome(resolvedJournal, for: self.revocationJournalDirectory, requireSyncWhenAbsent: requireDirSyncWhenAbsent) {
                    case .succeeded:
                        for cap in resolvedJournal {
                            self.automationJournalFailedCapabilities.remove(cap)
                            self.automationJournalConfirmedCapabilities.remove(cap)
                            self.automationJournalHydratedUnconfirmedCapabilities.remove(cap)
                            self.automationJournalRemovalFailedGen.removeValue(forKey: cap)
                        }
                    case .failedAfterMutation:
                        self.automationJournalConfirmedCapabilities.subtract(resolvedJournal)
                        self.automationJournalHydratedUnconfirmedCapabilities.subtract(resolvedJournal)
                        for cap in resolvedJournal {
                            self.automationJournalFailedCapabilities.remove(cap)
                            self.automationJournalRemovalFailedGen[cap] = self.settingsGeneration
                        }
                    case .failedBeforeMutation:
                        for cap in resolvedJournal {
                            self.automationJournalFailedCapabilities.remove(cap)
                            self.automationJournalRemovalFailedGen[cap] = self.settingsGeneration
                        }
                    }
                } else {
                    self.vaultManifestDirSyncPending = false
                    self.startupVaultDirSyncConfirmed = true
                    self.lastConfirmedVaultDirSyncRevision = max(self.lastConfirmedVaultDirSyncRevision, resetSnapshot.revision)
                    self.automationManifestDurabilityUnconfirmedCapabilities.removeAll()
                    self.unconfirmedManifestRevisionByCapability.removeAll()
                }
                self.syncAutomationRevocationGenerations()
                self.syncUnpersistedAutomationOptOutFlag()
                self.apply(resetSnapshot)
                if !preserveNewerLock { self.reopenDragAccessGate(bumpingGeneration: false) }
                await self.reconcilePendingAutomationRevocationsAndVaultSyncIfPossible()
                if wasLocked && !self.isLibraryLocked { self.onLockStateChanged?(false) }
                self.onSettingsChanged?(self.state.settings)
                self.onUpdatePreference?(self.effectiveUpdateChecksEnabled)
                if !self.isLibraryLocked {
                    self.status = String(localized: "All app content deleted. Capture is paused; resume when ready.", bundle: L10n.bundle)
                }
            } catch is CancellationError {
                if !self.isLibraryLocked && !self.shuttingDown {
                    self.status = String(localized: "Library erase was canceled before completion. Existing content remains.", bundle: L10n.bundle)
                }
                return
            } catch let transition as RepositoryTransitionError {
                // Files were already deleted; immediately show the authoritative empty state so
                // UI never lists deleted clips, then enter partialReset recovery truthfully.
                self.apply(transition.snapshot)
                self.fail(transition.cause, incompleteOperation: transition.incompleteOperation)
            } catch { self.fail(error) }
        }
    }
    func startQueue(mode: ItemAction = .copy, stackID: UUID? = nil) {
        let stack: SavedStack?
        if let stackID {
            guard let found = state.stacks.first(where: { $0.id == stackID }) else {
                status = String(localized: "That saved stack is no longer available.", bundle: L10n.bundle)
                return
            }
            stack = found
        } else {
            stack = nil
        }
        let items = stack.map(stackItems) ?? selectedItems
        guard !items.isEmpty, items.allSatisfy({ isOrdinarilyEligibleStrict($0) }) else {
            status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
            return
        }
        let requiredIDs = Set(items.map(\.id))
        let requiredOccurrences = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.occurrenceToken) })
        queueGeneration += 1; let generation = queueGeneration
        activeQueuePreparationStackID = stackID
        activeQueuePreparationIDs = requiredIDs
        runContentOperation(kind: .queuePreparation) { [self] operation in
            defer {
                if queueGeneration == generation {
                    activeQueuePreparationStackID = nil
                    activeQueuePreparationIDs.removeAll()
                }
            }
            let sourceValid: () -> Bool = {
                guard stackID == nil || self.state.stacks.contains(where: { $0.id == stackID }) else { return false }
                let checkNow = self.nowProvider()
                let saved = self.indexCache.savedIDs
                return requiredOccurrences.allSatisfy { reqID, reqOcc in
                    guard let live = self.indexCache.itemsByID[reqID] ?? self.state.items.first(where: { $0.id == reqID }) else { return false }
                    return live.occurrenceToken == reqOcc && self.isOrdinarilyEligibleStrict(live, at: checkNow, savedIDs: saved)
                }
            }
            do { guard let repository else { return }; var entries: [QueueEntry] = []; var bytes = 0
            for item in items {
                guard contentOperationIsCurrent(operation), queueGeneration == generation, sourceValid() else {
                    if contentOperationIsCurrent(operation), queueGeneration == generation, !sourceValid() {
                        status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
                    }
                    return
                }
                bytes += item.payloadByteCount; guard bytes <= LibraryRepository.ramBudget else { status = String(localized: "Queue exceeds the 64 MiB session limit.", bundle: L10n.bundle); return }
                guard let payload = try await repository.payloadIfLive(
                    item.id,
                    requiringOccurrence: item.occurrenceToken,
                    requiringOccurrences: requiredOccurrences,
                    requiringStack: stackID,
                    requireOrdinarilyEligible: true
                ) else {
                    if contentOperationIsCurrent(operation), queueGeneration == generation {
                        status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
                    }
                    return
                }
                guard contentOperationIsCurrent(operation), queueGeneration == generation, sourceValid() else {
                    if contentOperationIsCurrent(operation), queueGeneration == generation, !sourceValid() {
                        status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
                    }
                    return
                }
                entries.append(.init(item: item, payload: payload))
            }
            guard contentOperationIsCurrent(operation), queueGeneration == generation, sourceValid(), !entries.isEmpty else {
                if contentOperationIsCurrent(operation), queueGeneration == generation, !sourceValid() {
                    status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
                }
                return
            }
            queueDispatchGeneration += 1; queueDispatchPending = false
            queue = .init(entries: entries, mode: mode, now: nowProvider()); status = mode == .paste ? String(localized: "Queue ready. Next validates your target and sends one paste request.", bundle: L10n.bundle) : String(localized: "Queue ready. Each Next copies one item; paste it with Command-V.", bundle: L10n.bundle)
        } catch { if contentOperationIsCurrent(operation), queueGeneration == generation { fail(error) } } }
    }
    /// Expires the queue at its actual idle deadline rather than on the next maintenance tick,
    /// so the Next shortcut is released when the queue ends. Dispatch still rechecks the deadline.
    private func scheduleQueueExpiry() {
        queueExpiryTimer?.invalidate(); queueExpiryTimer = nil
        guard let queue, queue.cancellation == nil, !queue.entries.isEmpty, !shuttingDown else { return }
        let timer = Timer(fire: queue.lastInteraction.addingTimeInterval(PasteQueue.idleLimit), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.expireQueue() }
        }
        RunLoop.main.add(timer, forMode: .common)
        queueExpiryTimer = timer
    }
    @discardableResult func expireQueue(now: Date = Date()) -> Bool {
        guard queue?.expire(now: now) == true || queue?.cancellation == .idle else { return false }
        cancelQueue()
        status = String(localized: "Queue cancelled after five minutes without interaction.", bundle: L10n.bundle)
        return true
    }
    /// Changes the active queue's Copy/Paste mode while invalidating any pending detached queue
    /// dispatch so an in-flight Copy or Paste can never execute or advance under an obsolete mode.
    func setQueueMode(_ mode: ItemAction) {
        guard !expireQueue(), queue != nil else { return }
        guard queue?.mode != mode else {
            queue?.interact(now: Date())
            return
        }
        queueDispatchGeneration += 1
        queueDispatchPending = false
        queue?.mode = mode
        queue?.interact(now: Date())
    }
    func nextInQueue() {
        guard !expireQueue(), !queueDispatchPending, let entry = queue?.current else { return }
        let token = claimClipboard()
        let mode = queue!.mode, position = queue!.position, dispatchGen = queueDispatchGeneration
        if mode == .paste { syncCapturePolicy() }
        let target = mode == .paste ? targetService.captureTarget() : nil
        runContentOperation(kind: .queueDispatch) { [self] operation in
            guard !expireQueue(), !queueDispatchPending, queueDispatchGeneration == dispatchGen, queue?.current?.id == entry.id, queue?.position == position, queue?.mode == mode, ownsClipboard(token) else { return }
            queueDispatchPending = true
            defer { if queueDispatchGeneration == dispatchGen { queueDispatchPending = false } }
            guard let validated = try? await detachedContent({ PasteboardService.ValidatedOutboundPayload(payload: entry.payload) }) else {
                if !expireQueue(), contentOperationIsCurrent(operation), ownsClipboard(token), queueDispatchGeneration == dispatchGen, queue?.current?.id == entry.id, queue?.position == position, queue?.mode == mode {
                    queue?.recordDispatch(success: false, now: Date())
                    status = String(localized: "Clipboard write failed. Queue did not advance.", bundle: L10n.bundle)
                }
                return
            }
            guard !expireQueue(), contentOperationIsCurrent(operation), ownsClipboard(token), queueDispatchGeneration == dispatchGen, queue?.current?.id == entry.id, queue?.position == position, queue?.mode == mode else { return }
            if mode == .paste {
                guard let receipt = pasteboardService.writeReturningReceipt(validated) else {
                    queue?.recordDispatch(success: false, now: Date())
                    status = String(localized: "Clipboard write failed. Queue did not advance.", bundle: L10n.bundle)
                    return
                }
                guard state.settings.directPasteEnabled, let target else { queue?.recordDispatch(success: false, now: Date()); status = String(localized: "Copied for manual paste. Queue did not advance; switch to Copy Next or retry.", bundle: L10n.bundle); return }
                let isSingleLine = validated.isSingleLineText
                let result = await targetService.waitForModifiersThenDispatch(to: target, isSingleLineText: isSingleLine, isCurrent: { [self] in
                    !expireQueue() && contentOperationIsCurrent(operation) && ownsClipboard(token) && queueDispatchGeneration == dispatchGen && queue?.position == position && queue?.current?.id == entry.id && queue?.mode == mode && state.settings.directPasteEnabled && pasteboardService.matchesWriteReceipt(receipt)
                })
                guard !expireQueue(), contentOperationIsCurrent(operation), ownsClipboard(token), queueDispatchGeneration == dispatchGen, queue?.position == position, queue?.current?.id == entry.id, queue?.mode == mode else { return }
                guard result == .dispatched else {
                    queue?.recordDispatch(success: false, now: Date())
                    if result == .indeterminate {
                        status = String(localized: "Paste timed out — check your destination before retrying. Queue did not advance.", bundle: L10n.bundle)
                        onFeedback?(.pasteTimedOut)
                    } else {
                        status = pasteboardService.matchesWriteReceipt(receipt) ? String(localized: "Copied for manual paste. Queue did not advance; switch to Copy Next or retry.", bundle: L10n.bundle) : String(localized: "Clipboard changed. Queue did not advance; use Next to copy this item again.", bundle: L10n.bundle)
                    }
                    return
                }
                status = String(localized: "Paste request sent. Destination consumption is unconfirmed.", bundle: L10n.bundle)
            } else {
                guard pasteboardService.write(validated) else { queue?.recordDispatch(success: false, now: Date()); status = String(localized: "Clipboard write failed. Queue did not advance.", bundle: L10n.bundle); return }
                status = String(localized: "Copied queue item. Press Command-V in your destination.", bundle: L10n.bundle)
            }
            guard !expireQueue(), contentOperationIsCurrent(operation), ownsClipboard(token), queueDispatchGeneration == dispatchGen, queue?.position == position, queue?.current?.id == entry.id, queue?.mode == mode else { return }
            queue?.recordDispatch(success: true, now: Date())
            if let queue { onFeedback?(queue.isComplete ? .queueFinished(queue.entries.count) : (mode == .paste ? .queuePasteSent(queue.position, queue.entries.count) : .queueStep(queue.position, queue.entries.count))) }
        }
    }
    func backInQueue() { guard !expireQueue() else { return }; queueDispatchGeneration += 1; queueDispatchPending = false; queue?.back(now: Date()) }
    func cancelQueue() { queueGeneration += 1; queueDispatchGeneration += 1; queueDispatchPending = false; queue?.cancel(); queue = nil }
    func moveSelection(_ id: UUID, offset: Int) {
        var ids = selectedItems.map(\.id); guard let index = ids.firstIndex(of: id), ids.indices.contains(index + offset) else { return }; ids.swapAt(index, index + offset); selectionOrder = ids
    }
    @discardableResult func prepareCombination(format: CombinationFormat, stackID: UUID? = nil) -> UUID {
        let stack: SavedStack?
        if let stackID {
            guard let found = state.stacks.first(where: { $0.id == stackID }) else {
                clearCombinationState()
                status = String(localized: "That saved stack is no longer available.", bundle: L10n.bundle)
                return UUID()
            }
            stack = found
        } else {
            stack = nil
        }
        let orderedIDs = stack.map { $0.memberships.map(\.itemID) } ?? selectedItems.map(\.id)
        return startCombination(format: format, stackID: stackID, orderedItemIDs: orderedIDs)
    }
    /// Changes the combination format only if the caller still owns the active combination token,
    /// reusing that preparation's original ordered source IDs instead of re-reading shared selection.
    @discardableResult func updateCombinationFormat(_ format: CombinationFormat, token: UUID) -> UUID? {
        guard combinationToken == token, !activeCombinationOrderedItemIDs.isEmpty else { return nil }
        let stackID = activeCombinationStackID
        if let stackID, !state.stacks.contains(where: { $0.id == stackID }) {
            clearCombinationState()
            status = String(localized: "That saved stack is no longer available.", bundle: L10n.bundle)
            return nil
        }
        let orderedIDs = activeCombinationOrderedItemIDs
        return startCombination(format: format, stackID: stackID, orderedItemIDs: orderedIDs)
    }
    private func startCombination(format: CombinationFormat, stackID: UUID?, orderedItemIDs: [UUID]) -> UUID {
        let token = UUID()
        combinationFormat = format; combinationPreview = ""; combinationGeneration += 1
        let generation = combinationGeneration
        let stack = stackID.flatMap { id in state.stacks.first(where: { $0.id == id }) }
        let items = orderedItemIDs.compactMap { id in state.items.first(where: { $0.id == id }) }
        guard items.count == orderedItemIDs.count, items.allSatisfy({ isOrdinarilyEligibleStrict($0) }) else {
            combinationToken = nil; activeCombinationStackID = nil; activeCombinationItemIDs.removeAll(); activeCombinationOrderedItemIDs.removeAll(); activeCombinationOccurrences.removeAll()
            combinationLoading = false
            status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
            return token
        }
        let requiredIDs = Set(orderedItemIDs)
        let requiredOccurrences = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.occurrenceToken) })
        combinationToken = token
        activeCombinationStackID = stackID
        activeCombinationItemIDs = requiredIDs
        activeCombinationOrderedItemIDs = orderedItemIDs
        activeCombinationOccurrences = requiredOccurrences
        combinationLoading = contentOperationIsCurrent(contentGeneration) && !items.isEmpty
        runContentOperation(kind: .combination) { [self] operation in
            var keepTokenForFormatRetry = false
            defer {
                if generation == combinationGeneration {
                    combinationLoading = false
                    // Keep source token/stack/item identity attached while combinationPreview is populated
                    // or after a recoverable format mismatch (e.g. Markdown Links on plain text) so the
                    // user can switch back to another format in the same sheet.
                    if combinationPreview.isEmpty && !keepTokenForFormatRetry {
                        combinationToken = nil
                        activeCombinationStackID = nil
                        activeCombinationItemIDs.removeAll()
                        activeCombinationOrderedItemIDs.removeAll()
                        activeCombinationOccurrences.removeAll()
                    }
                }
            }
            let sourceValid: () -> Bool = {
                guard self.combinationToken == token,
                      !requiredOccurrences.isEmpty,
                      (stackID == nil || self.state.stacks.contains(where: { $0.id == stackID })) else { return false }
                let checkNow = self.nowProvider()
                let saved = self.indexCache.savedIDs
                return requiredOccurrences.allSatisfy { reqID, reqOcc in
                    guard let live = self.indexCache.itemsByID[reqID] ?? self.state.items.first(where: { $0.id == reqID }) else { return false }
                    return live.occurrenceToken == reqOcc && self.isOrdinarilyEligibleStrict(live, at: checkNow, savedIDs: saved)
                }
            }
            do { guard let repository else { return }; var entries: [CombinationEntry] = []; var bytes = 0
            for item in items {
                guard contentOperationIsCurrent(operation), generation == combinationGeneration, sourceValid() else {
                    if contentOperationIsCurrent(operation), generation == combinationGeneration, !sourceValid() {
                        combinationPreview = ""
                        status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
                    }
                    return
                }
                bytes += item.payloadByteCount; guard bytes <= LibraryRepository.ramBudget else { status = String(localized: "Combination exceeds the 64 MiB preview limit.", bundle: L10n.bundle); return }
                guard let payload = try await repository.payloadIfLive(
                    item.id,
                    requiringOccurrence: item.occurrenceToken,
                    requiringOccurrences: requiredOccurrences,
                    requiringStack: stackID,
                    requireOrdinarilyEligible: true
                ) else {
                    if contentOperationIsCurrent(operation), generation == combinationGeneration {
                        combinationPreview = ""
                        status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
                    }
                    return
                }
                guard contentOperationIsCurrent(operation), generation == combinationGeneration, sourceValid() else {
                    if contentOperationIsCurrent(operation), generation == combinationGeneration, !sourceValid() {
                        combinationPreview = ""
                        status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
                    }
                    return
                }
                entries.append(.init(item: item, payload: payload, associatedURL: stack?.memberships.first(where: { $0.itemID == item.id })?.associatedURL))
            }
            guard contentOperationIsCurrent(operation), generation == combinationGeneration, sourceValid() else {
                if contentOperationIsCurrent(operation), generation == combinationGeneration, !sourceValid() {
                    combinationPreview = ""
                    status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
                }
                return
            }
            let capturedEntries = entries
            let preview = try await detachedContent { try Combination.preview(capturedEntries, format: format) }
            guard contentOperationIsCurrent(operation), generation == combinationGeneration, sourceValid() else {
                if contentOperationIsCurrent(operation), generation == combinationGeneration, !sourceValid() {
                    combinationPreview = ""
                    status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
                }
                return
            }
            combinationPreview = preview
        } catch {
            guard contentOperationIsCurrent(operation), generation == combinationGeneration else { return }
            if Self.makesLibraryUnreadable(error) { fail(error); return }
            combinationPreview = ""
            keepTokenForFormatRetry = sourceValid()
            status = String(localized: "This selection cannot use that combination format.", bundle: L10n.bundle)
        } }
        return token
    }
    private func combinationSourceIsValid(for requestedToken: UUID) -> Bool {
        guard !combinationPreview.isEmpty,
              combinationToken == requestedToken,
              !activeCombinationOccurrences.isEmpty else { return false }
        if let stackID = activeCombinationStackID, !state.stacks.contains(where: { $0.id == stackID }) { return false }
        let checkNow = nowProvider()
        let saved = indexCache.savedIDs
        return activeCombinationOccurrences.allSatisfy { reqID, reqOcc in
            guard let live = indexCache.itemsByID[reqID] ?? state.items.first(where: { $0.id == reqID }) else { return false }
            return live.occurrenceToken == reqOcc && isOrdinarilyEligibleStrict(live, at: checkNow, savedIDs: saved)
        }
    }
    @discardableResult func copyCombination(token: UUID) -> Bool {
        guard contentOperationIsCurrent(contentGeneration), combinationSourceIsValid(for: token) else { return false }
        _ = claimClipboard()
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(combinationPreview.utf8))])
        let serializedBytes = pasteboardService.policy.serializedSize(payload)
        let written = pasteboardService.write(payload)
        if written {
            status = String(localized: "Exact preview copied.", bundle: L10n.bundle)
            onFeedback?(.copied)
        } else if let serializedBytes, serializedBytes > PasteboardService.maxOutboundBytes {
            status = String(localized: "Preview exceeds the clipboard limit.", bundle: L10n.bundle)
        } else {
            status = String(localized: "Could not write preview to the clipboard.", bundle: L10n.bundle)
        }
        return written
    }
    func pasteCombination(token: UUID) {
        guard contentOperationIsCurrent(contentGeneration), combinationSourceIsValid(for: token) else { return }
        let expectedComboGen = combinationGeneration
        let clipboardToken = claimClipboard()
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(combinationPreview.utf8))])
        guard let receipt = pasteboardService.writeReturningReceipt(payload) else {
            let fits = (CapturePolicy().serializedSize(payload) ?? Int.max) <= PasteboardService.maxOutboundBytes
            status = fits
                ? String(localized: "Clipboard changed. Paste canceled; copy the preview again when ready.", bundle: L10n.bundle)
                : String(localized: "Preview exceeds the clipboard limit.", bundle: L10n.bundle)
            return
        }
        let target = paletteTarget; onDismissPalette?()
        runContentOperation(kind: .clipboard) { [self] operation in await Task.yield()
            let comboStillValid: () -> Bool = {
                self.combinationGeneration == expectedComboGen &&
                self.combinationSourceIsValid(for: token)
            }
            guard contentOperationIsCurrent(operation), ownsClipboard(clipboardToken), comboStillValid() else { return }
            guard pasteboardService.matchesWriteReceipt(receipt) else { status = String(localized: "Clipboard changed. Paste canceled; copy the preview again when ready.", bundle: L10n.bundle); return }
            if state.settings.directPasteEnabled, let target {
                guard let isSingleLine = try? await detachedContent({ PastePolicy.isSingleLineTextPayload(payload) }) else { return }
                guard contentOperationIsCurrent(operation), ownsClipboard(clipboardToken), comboStillValid() else { return }
                guard pasteboardService.matchesWriteReceipt(receipt) else { status = String(localized: "Clipboard changed. Paste canceled; copy the preview again when ready.", bundle: L10n.bundle); return }
                let result = await targetService.waitForModifiersThenDispatch(to: target, isSingleLineText: isSingleLine, isCurrent: { [self] in
                    contentOperationIsCurrent(operation) && ownsClipboard(clipboardToken) && comboStillValid() && state.settings.directPasteEnabled && pasteboardService.matchesWriteReceipt(receipt)
                })
                guard contentOperationIsCurrent(operation), ownsClipboard(clipboardToken), comboStillValid() else { return }
                switch result {
                case .indeterminate:
                    status = String(localized: "Exact preview paste timed out — check your destination before pasting again.", bundle: L10n.bundle)
                    onFeedback?(.pasteTimedOut)
                case .dispatched:
                    // Dispatch already fired: preserve the dispatched status rather than reporting canceled.
                    status = pasteboardService.matchesWriteReceipt(receipt)
                        ? String(localized: "Exact preview paste request sent. Consumption is unconfirmed.", bundle: L10n.bundle)
                        : String(localized: "Exact preview paste request sent; clipboard changed afterward — check your destination before pasting again.", bundle: L10n.bundle)
                    onFeedback?(.pasteSent)
                case .manualFallback:
                    guard pasteboardService.matchesWriteReceipt(receipt) else { status = String(localized: "Clipboard changed. Paste canceled; copy the preview again when ready.", bundle: L10n.bundle); return }
                    status = String(localized: "Exact preview copied. Press Command-V in your destination.", bundle: L10n.bundle)
                    onFeedback?(.copied)
                }
            } else { status = String(localized: "Exact preview copied. Press Command-V in your destination.", bundle: L10n.bundle); onFeedback?(.copied) }
        }
    }
    func exportCombination(token: UUID) {
        guard contentOperationIsCurrent(contentGeneration), combinationSourceIsValid(for: token) else { return }
        let preview = combinationPreview
        let expectedComboGen = combinationGeneration
        let stackID = activeCombinationStackID
        let requiredIDs = activeCombinationItemIDs
        let requiredOccurrences = activeCombinationOccurrences
        exportGeneration += 1; let generation = exportGeneration
        activeExportStackID = stackID
        activeExportItemIDs = requiredIDs
        activeExportOccurrences = requiredOccurrences
        runContentOperation(kind: .exportPreparation) { [self] operation in
            defer {
                if generation == exportGeneration {
                    activeExportStackID = nil
                    activeExportItemIDs.removeAll()
                    activeExportOccurrences.removeAll()
                }
            }
            let sourceValid: @MainActor @Sendable () -> Bool = {
                self.combinationGeneration == expectedComboGen &&
                self.combinationSourceIsValid(for: token) &&
                !self.isLibraryLocked &&
                !self.lifecycleSuspended &&
                !self.shuttingDown &&
                self.recoveryMessage == nil
            }
            guard contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else { return }
            let url: URL?
            if let override = exportChooserOverride {
                url = override()
            } else {
                let panel = NSSavePanel(); panel.nameFieldStringValue = "winnel-combination.txt"; panel.message = String(localized: "Export the exact combination preview.", bundle: L10n.bundle)
                prepareExportModal()
                guard contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else { return }
                url = panel.runModal() == .OK ? panel.url : nil
            }
            guard let url, contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else { return }
            let prePublishHook = beforeExportPublishForTesting
            do {
                try await detachedAsyncContent {
                    let fm = FileManager.default
                    let parent = url.deletingLastPathComponent().standardizedFileURL
                    guard url.isFileURL, url.lastPathComponent != ".", url.lastPathComponent != "..",
                          parent.resolvingSymlinksInPath() == parent else { throw ExportError.unsafeDestination }
                    let staging = parent.appendingPathComponent(".winnel-combo-export-" + UUID().uuidString)
                    let bytes = Data(preview.utf8)
                    try Task.checkCancellation()
                    let fd = Darwin.open(staging.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                    guard fd >= 0 else { throw ExportError.unsafeDestination }
                    do {
                        let wroteAll: Bool = {
                            defer { Darwin.close(fd) }
                            return bytes.withUnsafeBytes { raw -> Bool in
                                guard let base = raw.baseAddress else { return bytes.isEmpty }
                                var offset = 0
                                while offset < bytes.count {
                                    let n = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                                    if n < 0 {
                                        if errno == EINTR { continue }
                                        return false
                                    }
                                    if n == 0 { return false }
                                    offset += n
                                }
                                return true
                            }
                        }()
                        guard wroteAll else { throw CocoaError(.fileWriteUnknown) }
                        try Task.checkCancellation()
                        await prePublishHook?()
                        let authorized = await MainActor.run {
                            self.contentOperationIsCurrent(operation) && generation == self.exportGeneration && sourceValid()
                        }
                        guard authorized else { throw CancellationError() }
                        try Task.checkCancellation()
                        if fm.fileExists(atPath: url.path) {
                            _ = try fm.replaceItemAt(url, withItemAt: staging)
                        } else {
                            try fm.moveItem(at: staging, to: url)
                        }
                    } catch let writeError {
                        do {
                            try fm.removeItem(at: staging)
                        } catch let cleanupError where !Self.isConfirmedAbsentFileError(cleanupError) {
                            throw ExportStagingCleanupError(
                                stagingURL: staging,
                                operationWasCancelled: writeError is CancellationError,
                                underlyingErrorDescription: cleanupError.localizedDescription
                            )
                        } catch {}
                        throw writeError
                    }
                }
                guard contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else { return }
                status = String(localized: "Combination exported.", bundle: L10n.bundle)
            } catch let cleanupFailure as ExportStagingCleanupError {
                recordFailedExportStagingCleanup(cleanupFailure.stagingURL, operationWasCancelled: cleanupFailure.operationWasCancelled)
            } catch is CancellationError {
                return
            } catch { if contentOperationIsCurrent(operation), generation == exportGeneration { status = String(localized: "Export failed.", bundle: L10n.bundle) } }
        }
    }
    /// A stack action works on that stack's members in order, so another window's selection
    /// can never change what a Library export or combination contains.
    private func stackItems(_ stack: SavedStack) -> [ClipboardItem] {
        indexCache.stackItemsByStackID[stack.id]
            ?? stack.memberships.compactMap { membership in indexCache.itemsByID[membership.itemID] }
    }
    /// Synthetic diagnostics render Settings as for a loaded library.
    func markLibraryReadyForDiagnostics() { precondition(fixtureMode, "Diagnostics only"); libraryReady = true }
    func exportSelected() { exportSelection(format: .markdown, includeImages: false) }
    nonisolated private static func resolvingFileMetadata(_ payload: ClipPayload) -> ClipPayload {
        var result = payload
        result.fileReferences = payload.fileReferences.map(FileReferenceMetadata.resolve)
        return result
    }
    func exportSelection(format: ExportFormat, includeImages: Bool, includeAnnotations: Bool = true, stackID: UUID? = nil) {
        let stack: SavedStack?
        if let stackID {
            guard let found = state.stacks.first(where: { $0.id == stackID }) else {
                status = String(localized: "That saved stack is no longer available.", bundle: L10n.bundle)
                return
            }
            stack = found
        } else {
            stack = nil
        }
        let title = stack?.name ?? String(localized: "Winnel Export", bundle: L10n.bundle)
        let items = stack.map(stackItems) ?? selectedItems
        guard !items.isEmpty, items.allSatisfy({ isOrdinarilyEligibleStrict($0) }) else {
            status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
            return
        }
        let requiredIDs = Set(items.map(\.id))
        let requiredOccurrences = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.occurrenceToken) })
        exportGeneration += 1; let generation = exportGeneration
        activeExportStackID = stackID
        activeExportItemIDs = requiredIDs
        activeExportOccurrences = requiredOccurrences
        runContentOperation(kind: .exportPreparation) { [self] operation in
            defer {
                if generation == exportGeneration {
                    activeExportStackID = nil
                    activeExportItemIDs.removeAll()
                    activeExportOccurrences.removeAll()
                }
            }
            let sourceValid: @MainActor @Sendable () -> Bool = {
                guard !self.isLibraryLocked,
                      !self.lifecycleSuspended,
                      !self.shuttingDown,
                      self.recoveryMessage == nil,
                      stackID == nil || self.state.stacks.contains(where: { $0.id == stackID }) else { return false }
                let checkNow = self.nowProvider()
                let saved = self.indexCache.savedIDs
                return requiredOccurrences.allSatisfy { reqID, reqOcc in
                    guard let live = self.indexCache.itemsByID[reqID] ?? self.state.items.first(where: { $0.id == reqID }) else { return false }
                    return live.occurrenceToken == reqOcc && self.isOrdinarilyEligibleStrict(live, at: checkNow, savedIDs: saved)
                }
            }
            do { guard let repository else { return }; var entries: [ExportEntry] = []; var bytes = 0
            for item in items {
                guard contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else {
                    if contentOperationIsCurrent(operation), generation == exportGeneration, !sourceValid() {
                        status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
                    }
                    return
                }
                bytes += item.payloadByteCount + (includeAnnotations ? ((item.title?.utf8.count ?? 0) + (item.note?.utf8.count ?? 0) + item.effectiveTags.reduce(0, { $0 + $1.utf8.count + 4 })) : 0)
                guard bytes <= LibraryRepository.ramBudget else { status = String(localized: "Export selection exceeds the 64 MiB preview limit.", bundle: L10n.bundle); return }
                guard let payload = try await repository.payloadIfLive(
                    item.id,
                    requiringOccurrence: item.occurrenceToken,
                    requiringOccurrences: requiredOccurrences,
                    requiringStack: stackID,
                    requireOrdinarilyEligible: true
                ) else {
                    if contentOperationIsCurrent(operation), generation == exportGeneration { status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle) }
                    return
                }
                guard contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else {
                    if contentOperationIsCurrent(operation), generation == exportGeneration, !sourceValid() {
                        status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
                    }
                    return
                }
                entries.append(.init(item: item, payload: payload, associatedURL: stack?.memberships.first(where: { $0.itemID == item.id })?.associatedURL))
            }
            guard contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else { return }
            let capturedEntries = entries
            let document = try await detachedContent {
                let resolved = capturedEntries.map { entry in ExportEntry(item: entry.item, payload: Self.resolvingFileMetadata(entry.payload), associatedURL: entry.associatedURL) }
                return try ExportBuilder.make(entries: resolved, title: title, format: format, includeImages: includeImages, includeAnnotations: includeAnnotations)
            }
            guard contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else { return }
            let url: URL?
            if let override = exportChooserOverride {
                url = override()
            } else {
                let panel = NSSavePanel(); panel.nameFieldStringValue = String(localized: "Winnel Export", bundle: L10n.bundle); panel.message = String(localized: "Export \(entries.count) selected items and \(document.assets.count) image assets into a new folder.", bundle: L10n.bundle)
                prepareExportModal()
                guard contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else { return }
                url = panel.runModal() == .OK ? panel.url : nil
            }
            guard let url, contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else { return }
            if exportChooserOverride == nil || runExportConfirmationModalInTests {
                let confirmation = NSAlert(); confirmation.messageText = String(localized: "Export this preview?", bundle: L10n.bundle); confirmation.informativeText = String(localized: "Destination: \(url.path)\nAssets: \(document.assets.keys.sorted().joined(separator: ", "))", bundle: L10n.bundle)
                let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 360)); scroll.hasVerticalScroller = true
                let text = NSTextView(frame: scroll.bounds); text.isEditable = false; text.string = document.preview; text.font = .monospacedSystemFont(ofSize: 12, weight: .regular); text.isVerticallyResizable = true; text.textContainer?.widthTracksTextView = true
                scroll.documentView = text; confirmation.accessoryView = scroll
                confirmation.addButton(withTitle: String(localized: "Export", bundle: L10n.bundle)); confirmation.addButton(withTitle: String(localized: "Cancel", bundle: L10n.bundle))
                activeExportModalAlert = confirmation
                activeExportModalPreviewView = text
                scheduleExportModalExpiryTimer(for: items)
                if let onPresented = onExportModalPresentedForTesting {
                    let presentedTimer = Timer(timeInterval: 0, repeats: false) { _ in
                        MainActor.assumeIsolated { onPresented() }
                    }
                    RunLoop.main.add(presentedTimer, forMode: .common)
                }
                let response = confirmation.runModal()
                exportModalExpiryTimer?.invalidate()
                exportModalExpiryTimer = nil
                text.string = ""
                if activeExportModalAlert === confirmation { activeExportModalAlert = nil }
                if activeExportModalPreviewView === text { activeExportModalPreviewView = nil }
                guard response == .alertFirstButtonReturn, contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else { return }
            }
            let prePublishHook = beforeExportPublishForTesting
            try await detachedAsyncContent {
                try await ExportWriter.write(document: document, to: url) {
                    await prePublishHook?()
                    return await MainActor.run {
                        self.contentOperationIsCurrent(operation) && generation == self.exportGeneration && sourceValid()
                    }
                }
            }
            guard contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else { return }; status = String(localized: "Selected content exported.", bundle: L10n.bundle)
        } catch let cleanupFailure as ExportStagingCleanupError {
            recordFailedExportStagingCleanup(cleanupFailure.stagingURL, operationWasCancelled: cleanupFailure.operationWasCancelled)
        } catch is CancellationError {
            return
        } catch {
            guard contentOperationIsCurrent(operation), generation == exportGeneration else { return }
            if Self.makesLibraryUnreadable(error) { fail(error); return }
            status = String(localized: "Export failed. No referenced file contents were read.", bundle: L10n.bundle)
        } }
    }
    func requestClearSystemClipboardApproval() { clearClipboardCount = pasteboardService.changeCount }
    func clearSystemClipboardIfUnchanged() {
        guard let count = clearClipboardCount else { return }; clearClipboardCount = nil
        _ = claimClipboard()
        let clearedCount = pasteboardService.clearReturningChangeCount(expectedChangeCount: count)
        if let clearedCount { monitor.recordOwnClipboardClear(changeCount: clearedCount) }
        status = clearedCount != nil ? String(localized: "System clipboard cleared.", bundle: L10n.bundle) : String(localized: "Clipboard changed; the newer copy was preserved.", bundle: L10n.bundle)
    }
    /// Manual "Check for Updates…". Sparkle shows the result and asks before downloading anything.
    func checkForUpdates() {
        guard !fixtureMode else { status = String(localized: "Update checks are disabled in fixture mode.", bundle: L10n.bundle); return }
        onCheckForUpdates?()
    }
    func refreshSystemHotKeys() { onRefreshSystemHotKeys?() }
    func setShortcutMode(_ mode: ShortcutRegistry.Mode) { onShortcutModeChanged?(mode) }
    func recordShortcutStatus(_ message: String, action: ShortcutRegistry.Action? = nil) {
        status = message
        lastShortcutStatus = (action, message)
        lastShortcutErrorMessage = message
    }
    func clearShortcutStatusIfMatching(action: ShortcutRegistry.Action? = nil, clearValidation: Bool = false) {
        if let previous = lastShortcutStatus {
            let matchesScope = action == nil || previous.action == action || (clearValidation && previous.action == nil)
            if matchesScope {
                if status == previous.message { status = "" }
                lastShortcutStatus = nil
                lastShortcutErrorMessage = nil
            }
        }
        if clearValidation || action == nil {
            if let previous = shortcutValidationMessage, status == previous { status = "" }
            shortcutValidationMessage = nil
        }
    }
    @discardableResult func applyShortcuts(palette: ShortcutSpec, next: ShortcutSpec) -> Bool {
        guard shortcutEditsAllowed, repository != nil else {
            status = String(localized: "Resolve storage recovery before changing shortcuts.", bundle: L10n.bundle); return false
        }
        clearShortcutStatusIfMatching(clearValidation: true)
        guard onApplyShortcuts?(palette, next) == true else { return false }
        updateShortcutSettings {
            $0.paletteShortcutKeyCode = palette.keyCode; $0.paletteShortcutModifiers = palette.modifiers
            $0.nextShortcutKeyCode = next.keyCode; $0.nextShortcutModifiers = next.modifiers
        }
        return true
    }
    @discardableResult func applyOpenShortcut(_ palette: ShortcutSpec) -> Bool {
        guard shortcutEditsAllowed, repository != nil else {
            status = String(localized: "Resolve storage recovery before changing shortcuts.", bundle: L10n.bundle); return false
        }
        clearShortcutStatusIfMatching(action: .palette, clearValidation: true)
        guard onApplyOpenShortcut?(palette) == true else { return false }
        updateShortcutSettings {
            $0.paletteShortcutKeyCode = palette.keyCode; $0.paletteShortcutModifiers = palette.modifiers
        }
        return true
    }
    @discardableResult func applyNextShortcut(_ next: ShortcutSpec) -> Bool {
        guard shortcutEditsAllowed, repository != nil else {
            status = String(localized: "Resolve storage recovery before changing shortcuts.", bundle: L10n.bundle); return false
        }
        clearShortcutStatusIfMatching(action: .next, clearValidation: true)
        guard onApplyNextShortcut?(next) == true else { return false }
        updateShortcutSettings {
            $0.nextShortcutKeyCode = next.keyCode; $0.nextShortcutModifiers = next.modifiers
        }
        return true
    }
    func addPracticeExamples() {
        guard fixtureMode else { status = String(localized: "Copy the three practice examples yourself after enabling capture.", bundle: L10n.bundle); return }
        Task { do { guard let repository else { return }
            for text in ["Winnel synthetic practice: first copy", "https://example.com/winnel-fixture", "Winnel synthetic practice: third copy"] {
                let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(text.utf8))])
                apply(try await repository.ingest(payload, source: .init(bundleIdentifier: "org.madeordinary.winnel.fixture", name: "Synthetic fixture", confidence: .established), now: Date(), sessionIDs: []))
            }
            status = String(localized: "Three synthetic examples added to the isolated fixture store.", bundle: L10n.bundle)
        } catch { fail(error) } }
    }
    func retryStorage() {
        mutationAuthorizationGeneration += 1
        invalidateContentOperations()
        Task { do {
            if let fixtureRecoverySeed { await fixtureRecoverySeed.keys.release() }
            guard let repository else { startupComplete = false; recoveryMessage = nil; await start(afterRecovery: true); return }
            let snapshot = try await repository.load(now: Date(), allowInteractiveKey: true)
            if snapshot.manifestDirSyncedOnCommit && !snapshot.manifestDurabilityUnconfirmed && !snapshot.manifestDirSyncPending {
                confirmVaultDirSynced(atRevision: snapshot.revision)
            }
            hydrateAutomationRevocations(for: vaultDirectory ?? repository.directory)
            libraryReady = true
            recoveryMessage = nil
            explicitPause = true
            enforcementSettings = snapshot.state.settings
            if snapshot.state.settings.effectiveVaultLockEnabled {
                isLibraryLocked = true
                accessState = .locked
                reopenDragAccessGate()
            } else {
                isLibraryLocked = false
                accessState = lifecycleSuspended ? .suspended : .unlocked
                reopenDragAccessGate()
            }
            apply(snapshot)
            reopenDragAccessGate(bumpingGeneration: false)
            if isLibraryLocked { onLockStateChanged?(true) }
            guard recoveryMessage == nil else { return }
            // Same callbacks as a successful startup: if a failed automation Resume left an
            // unresolved protective timed/indefinite pause obligation, restore its original deadline
            // (when still future); otherwise keep capture paused indefinitely until explicit Resume.
            if let pending = pendingPauseRestoration,
               manualCaptureIntentGeneration == pending.manualIntentGen,
               pendingUserDisableCaptureCount == 0,
               pendingCaptureStopCount == 0 {
                let effectiveUntil: Date? = pending.pauseUntil.flatMap { $0 > nowProvider() ? $0 : nil }
                let restoredPaused: Bool? = effectiveUntil != nil ? pending.capturePaused : true
                let restoredSnap = try await repository.mutate { state in
                    state.settings.capturePaused = restoredPaused
                    state.settings.pauseUntil = effectiveUntil
                }
                apply(restoredSnap)
                guard recoveryMessage == nil else { return }
                pendingPauseRestoration = nil
                hasUnpersistedPauseRestoration = false
                explicitPause = pending.wasExplicitPause || (effectiveUntil == nil)
            } else if enforcementSettings.captureEnabled && (enforcementSettings.capturePaused != true || enforcementSettings.pauseUntil != nil) {
                let pausedSnapshot = try await repository.mutate { $0.settings.pauseUntil = nil; $0.settings.capturePaused = true }
                apply(pausedSnapshot)
                guard recoveryMessage == nil else { return }
                explicitPause = true
            } else {
                explicitPause = true
            }
            onSettingsChanged?(enforcementSettings)
            onUpdatePreference?(effectiveUpdateChecksEnabled)
            if enforcementSettings.captureEnabled { monitor.pause() } else { monitor.stop() }
            await confirmHydratedJournalDirectorySyncedIfNeeded()
            let dirSynced = await confirmStartupVaultDirSyncForJournalIfNeeded(using: repository)
            if !isLibraryLocked {
                journalReconcileFailureStreak = 0
                nextJournalReconcileAttemptAt = .distantPast
                reconcilePendingAutomationRevocationsIfPossible()
                await retryPendingExportStagingCleanup()
                if !dirSynced || vaultManifestDirSyncPending || !automationManifestDurabilityUnconfirmedCapabilities.isEmpty {
                    fail(VaultError.manifestDirectorySyncFailed)
                } else {
                    status = String(localized: "Storage reopened. Resume capture when ready.", bundle: L10n.bundle)
                }
                scheduleLegacyURLMetadataBackfillIfNeeded()
                scheduleBackgroundOCRIfNeeded()
            }
        } catch let transition as RepositoryTransitionError {
            libraryReady = true
            explicitPause = true
            enforcementSettings = transition.snapshot.state.settings
            if transition.snapshot.state.settings.effectiveVaultLockEnabled {
                isLibraryLocked = true
                accessState = .locked
                reopenDragAccessGate()
            } else {
                isLibraryLocked = false
                accessState = lifecycleSuspended ? .suspended : .unlocked
                reopenDragAccessGate()
            }
            var presentationSnapshot = transition.snapshot
            _ = presentationSnapshot.state.enforceRetention(now: Date(), sessionRetainedIDs: [])
            apply(presentationSnapshot)
            reopenDragAccessGate(bumpingGeneration: false)
            onSettingsChanged?(enforcementSettings)
            onUpdatePreference?(effectiveUpdateChecksEnabled)
            if isLibraryLocked { onLockStateChanged?(true) }
            fail(transition.cause, incompleteOperation: transition.incompleteOperation)
        } catch { fail(error) } }
    }
    /// Clears and aborts any active application-modal export preview alert (and optionally any
    /// other active AppKit modal panel on lock) at most once per modal window so plaintext previews
    /// can never remain visible behind Full Library Lock, sleep, or recovery.
    func dismissActiveExportModal(includeAnyActiveModal: Bool = false) {
        exportModalExpiryTimer?.invalidate()
        exportModalExpiryTimer = nil
        activeExportModalPreviewView?.string = ""
        activeExportModalPreviewView = nil
        if let alert = activeExportModalAlert {
            activeExportModalAlert = nil
            alert.window.orderOut(nil)
            if let modal = NSApp.modalWindow, modal !== lastAbortedModalWindow {
                lastAbortedModalWindow = modal
                NSApp.abortModal()
            }
            return
        }
        if includeAnyActiveModal, let modal = NSApp.modalWindow, modal !== lastAbortedModalWindow {
            lastAbortedModalWindow = modal
            modal.orderOut(nil)
            NSApp.abortModal()
        }
    }

    private func scheduleExportModalExpiryTimer(for items: [ClipboardItem]) {
        exportModalExpiryTimer?.invalidate()
        exportModalExpiryTimer = nil
        guard let duration = effectiveRetentionDurationForEligibility() else { return }
        let saved = indexCache.savedIDs
        let earliestDeadline = items
            .filter { !saved.contains($0.id) }
            .map { $0.copiedAt.addingTimeInterval(duration) }
            .min()
        guard let earliestDeadline else { return }
        let delay = max(0.01, earliestDeadline.timeIntervalSince(nowProvider()))
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.exportModalExpiryTimer = nil
                let now = self.nowProvider()
                let eligibleNow = Set(self.state.items.filter { self.isOrdinarilyEligibleStrict($0, at: now, savedIDs: self.indexCache.savedIDs) }.map(\.id))
                self.pruneExpiredOrdinaryPresentationState(eligibleIDs: eligibleNow, liveStackIDs: Set(self.indexCache.stacksByID.keys))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        exportModalExpiryTimer = timer
    }

    private func recordFailedExportStagingCleanup(_ stagingURL: URL, operationWasCancelled: Bool) {
        pendingExportStagingCleanupURLs.insert(stagingURL)
        hasPendingExportStagingCleanup = true
        if operationWasCancelled {
            status = String(localized: "Export was canceled, but a temporary export staging file could not be removed. Winnel will retry cleanup automatically.", bundle: L10n.bundle)
        } else {
            status = String(localized: "Export failed, and a temporary export staging file could not be removed. Winnel will retry cleanup automatically.", bundle: L10n.bundle)
        }
    }

    private nonisolated static func isConfirmedAbsentFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileNoSuchFileError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(ENOENT)
        }
        return false
    }

    func retryPendingExportStagingCleanup() async {
        guard !pendingExportStagingCleanupURLs.isEmpty else {
            hasPendingExportStagingCleanup = false
            return
        }
        let targets = Array(pendingExportStagingCleanupURLs)
        let remaining: Set<URL> = await Task.detached(priority: .utility) {
            let fm = FileManager.default
            var stillRemaining = Set<URL>()
            for url in targets {
                // Attempt direct removal without a `fileExists` pre-check so an inaccessible parent
                // directory (e.g. `chmod 0000`, `EACCES`) NEVER falsely discards cleanup ownership!
                do {
                    try fm.removeItem(at: url)
                } catch where Self.isConfirmedAbsentFileError(error) {
                    continue
                } catch {
                    stillRemaining.insert(url)
                }
            }
            return stillRemaining
        }.value
        let cleaned = Set(targets).subtracting(remaining)
        pendingExportStagingCleanupURLs.subtract(cleaned)
        hasPendingExportStagingCleanup = !pendingExportStagingCleanupURLs.isEmpty
    }
    private func prepareExportModal() {
        cancelPendingClipboardAction()
        onDismissPalette?()
        NSApp.activate(ignoringOtherApps: true)
    }
    func exportRecovery() {
        guard vaultDirectory != nil else { return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = String(localized: "Winnel Encrypted Recovery", bundle: L10n.bundle); panel.message = String(localized: "Copy encrypted app storage for recovery. This includes no decrypted preview.", bundle: L10n.bundle)
        prepareExportModal()
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        Task { do {
            guard let repository else { status = String(localized: "Storage must be safely reopened before recovery export.", bundle: L10n.bundle); return }
            try await repository.exportRecovery(to: destination)
            status = String(localized: "Encrypted recovery files exported. The original key is still required.", bundle: L10n.bundle)
        } catch { status = String(localized: "Encrypted recovery export failed.", bundle: L10n.bundle) } }
    }
    func handleLifecycleSuspension(screenLocked locked: Bool = false) {
        if locked { screenLocked = true }
        let inFlightHydration = synthesizedTextHydrationTask
        let inFlightBGOCR = backgroundOCRTask
        let inFlightManualOCR = manualOCRTask
        lifecycleSuspended = true; suspensionGeneration += 1; captureControlGeneration += 1
        // Drop Shelf is strictly ephemeral: clear ALL entries (external + library) on sleep,
        // screen lock, and fast user switch EVEN when Library Lock is disabled.
        clearDropShelfForLifecycle(hidePanel: true)
        // Synchronously revoke ALL outstanding ordinary drag providers during every lifecycle
        // suspension (even when Library Lock is disabled) so cached drag bytes cannot be delivered
        // while locked, asleep, or switched away.
        WinnelItemDragID.AccessGate.shared.update(unlocked: false, generation: accessGeneration)
        if enforcementSettings.effectiveVaultLockEnabled && !isLibraryLocked {
            enterLockedState(pausingCapture: false)
        } else {
            deviceAuthenticator.cancelActiveAuthentication()
            authGeneration &+= 1
            invalidateOpenEditorsForLifecycle()
            invalidateContentOperations()
        }
        if !isLibraryLocked { accessState = .suspended }
        monitor.suspend()
        status = String(localized: "Capture paused while locked or asleep.", bundle: L10n.bundle)
        let repo = repository
        Task {
            await inFlightHydration?.value
            await inFlightBGOCR?.value
            await inFlightManualOCR?.value
            await repo?.clearCachedKey()
        }
    }
    func handleScreenUnlocked() { screenLocked = false; resumeAfterWake() }
    /// Wake and session activation never end a suspension while the screen is known to be locked,
    /// NEVER bypass Full Library Lock without authentication, and never expose results until
    /// retention enforcement has completed.
    func resumeAfterWake() {
        guard !screenLocked, !screenLockProbe() else { return }
        let generation = captureControlGeneration
        let wakeSuspension = suspensionGeneration
        guard inFlightWakeSuspensionGen != wakeSuspension else { return }
        guard !editsLockedExcludingLock else { lifecycleSuspended = false; return }
        inFlightWakeSuspensionGen = wakeSuspension
        let ids = queue?.retainedIDs ?? []
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.inFlightWakeSuspensionGen == wakeSuspension {
                    self.inFlightWakeSuspensionGen = nil
                }
                self.activeWakeTask = nil
            }
            do {
                guard let repository = self.repository else { self.lifecycleSuspended = false; return }
                let snapshot = try await repository.mutate { _ = $0.enforceRetention(now: Date(), sessionRetainedIDs: ids) }
                guard wakeSuspension == self.suspensionGeneration, !self.screenLocked, !self.screenLockProbe(), !self.shuttingDown else { return }
                self.lifecycleSuspended = false
                if !self.isLibraryLocked {
                    self.accessState = .unlocked
                    self.reopenDragAccessGate()
                }
                self.apply(snapshot)
                if !self.isLibraryLocked {
                    self.reopenDragAccessGate(bumpingGeneration: false)
                    // If `apply()` took the no-op early return while Smart Collections still needed
                    // computing (or an earlier worker was invalidated), ensure they recompute now.
                    if !self.state.effectiveSmartCollections.isEmpty
                        && self.smartCollectionRefreshTask == nil
                        && self.smartCollectionResolvedGeneration != self.indexCacheGeneration {
                        self.refreshSmartCollections()
                    }
                }
                _ = await self.executePendingPauseRestorationIfNeeded()
                guard wakeSuspension == self.suspensionGeneration, !self.screenLocked, !self.screenLockProbe(), !self.shuttingDown else { return }
                if generation == self.captureControlGeneration { self.resumeIfPermitted() }
                if !self.isLibraryLocked {
                    self.journalReconcileFailureStreak = 0
                    self.nextJournalReconcileAttemptAt = .distantPast
                    await self.reconcilePendingAutomationRevocationsAndVaultSyncIfPossible()
                    await self.retryPendingExportStagingCleanup()
                    guard wakeSuspension == self.suspensionGeneration, !self.isLibraryLocked, !self.screenLocked, !self.screenLockProbe(), !self.shuttingDown else { return }
                    self.scheduleLegacyURLMetadataBackfillIfNeeded()
                    self.hydrateSynthesizedTextDragMetadataIfNeeded()
                    self.scheduleBackgroundOCRIfNeeded()
                    self.resetIdleLockTimer()
                }
            } catch {
                if wakeSuspension == self.suspensionGeneration { self.lifecycleSuspended = false }
                self.fail(error)
            }
        }
        activeWakeTask = task
    }
    private func tick() {
        expireQueue()
        // Safe maintenance (unresolved journal/vault-dir-sync reconciliation, pending export staging
        // cleanup, and protective pause restoration) runs even during readable `.cleanupFailed`
        // recovery so startup/commit dir-sync faults can recover via idle ticks without touching
        // retention or background OCR while recovery is active.
        guard !editsLockedExcludingLock, !lifecycleSuspended, !shuttingDown else { return }
        if recoveryMessage != nil {
            guard recoveryKind == .cleanupFailed else { return }
            trackMutationTask { [weak self] in
                guard let self else { return }
                if !self.pendingExportStagingCleanupURLs.isEmpty {
                    await self.retryPendingExportStagingCleanup()
                }
                if self.pendingPauseRestoration != nil {
                    _ = await self.executePendingPauseRestorationIfNeeded()
                }
                let hasPendingJournalOrSync = !self.automationJournalRemovalFailedGen.isEmpty
                    || self.automationJournalUnreadable
                    || self.hasUnpersistedAutomationOptOut
                    || !self.automationJournalHydratedUnconfirmedCapabilities.isEmpty
                    || !self.automationManifestDurabilityUnconfirmedCapabilities.isEmpty
                    || self.vaultManifestDirSyncPending
                    || !self.startupVaultDirSyncConfirmed
                if hasPendingJournalOrSync && self.nowProvider() >= self.nextJournalReconcileAttemptAt {
                    await self.reconcilePendingAutomationRevocationsAndVaultSyncIfPossible()
                }
            }
            return
        }
        expireTimedPause()
        let ids = queue?.retainedIDs ?? []
        let repo = repository
        let mutGen = mutationAuthorizationGeneration
        let tickNow = nowProvider()
        trackMutationTask { [weak self] in
            guard let self, let repo else { return }
            do {
                let snapshot = try await repo.mutate(isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return !self.editsLockedExcludingLock && !self.lifecycleSuspended && !self.shuttingDown && self.mutationAuthorizationGeneration == mutGen
                    }
                }) { _ = $0.enforceRetention(now: tickNow, sessionRetainedIDs: ids) }
                self.apply(snapshot)
                if !self.pendingExportStagingCleanupURLs.isEmpty {
                    await self.retryPendingExportStagingCleanup()
                }
                if self.pendingPauseRestoration != nil {
                    _ = await self.executePendingPauseRestorationIfNeeded()
                }
                if !self.isLibraryLocked {
                    let hasPendingJournal = !self.automationJournalRemovalFailedGen.isEmpty
                        || self.automationJournalUnreadable
                        || self.hasUnpersistedAutomationOptOut
                        || !self.automationJournalHydratedUnconfirmedCapabilities.isEmpty
                        || !self.automationManifestDurabilityUnconfirmedCapabilities.isEmpty
                        || self.vaultManifestDirSyncPending
                        || !self.startupVaultDirSyncConfirmed
                    if hasPendingJournal && self.nowProvider() >= self.nextJournalReconcileAttemptAt {
                        await self.reconcilePendingAutomationRevocationsAndVaultSyncIfPossible()
                    }
                    self.scheduleBackgroundOCRIfNeeded()
                }
            } catch is CancellationError {
                return
            } catch {
                if self.mutationAuthorizationGeneration == mutGen || Self.makesLibraryUnreadable(error) {
                    self.fail(error)
                }
            }
        }
    }
    func expireTimedPause(now: Date = Date()) {
        guard !editsLockedExcludingLock, !lifecycleSuspended, !shuttingDown, !explicitPause, recoveryMessage == nil,
              let until = enforcementSettings.pauseUntil, until <= now else { return }
        captureControlGeneration += 1; let generation = captureControlGeneration
        let expectedDeadline = until
        Task {
            guard let repository else { return }
            do {
                let snapshot = try await repository.mutate { state in
                    guard state.settings.pauseUntil == expectedDeadline else { return }
                    state.settings.pauseUntil = nil
                    state.settings.capturePaused = false
                }
                apply(snapshot)
                if generation == captureControlGeneration { resumeIfPermitted() }
            } catch { fail(error) }
        }
    }
    func shutdown() async {
        shutdownNeedsQuitConfirmation = false
        let inFlightHydration = synthesizedTextHydrationTask
        let inFlightBGOCR = backgroundOCRTask
        let inFlightManualOCR = manualOCRTask
        let inFlightExport = contentSlots[.exportPreparation]?.task
        deviceAuthenticator.cancelActiveAuthentication()
        idleLockTimer?.invalidate(); idleLockTimer = nil
        captureControlGeneration += 1; shuttingDown = true; suspendDropShelfForShutdown(); invalidateOpenEditorsForLifecycle(forShutdown: true); invalidateContentOperations(clearOCRAttempts: true); monitor.stop(); retentionTimer?.invalidate(); retentionTimer = nil; queueExpiryTimer?.invalidate(); queueExpiryTimer = nil; searchTask?.cancel(); librarySearchTask?.cancel()
        // Synchronously revoke outstanding ordinary drag providers during shutdown WITHOUT bumping
        // `accessGeneration` (so already-confirmed Delete All Data transactions can still drain
        // across shutdown); Cancel Quit or unlock later bumps `accessGeneration` before re-opening.
        WinnelItemDragID.AccessGate.shared.update(unlocked: false, generation: accessGeneration)
        // When Library Lock is enabled, synchronously obscure and redact all content-bearing UI
        // BEFORE awaiting any pending OCR/settings/removal/shutdown tasks so a stalled transaction
        // can never leave clips visible past the configured idle-lock timeout while preserving
        // authorization for already-confirmed writes.
        if enforcementSettings.effectiveVaultLockEnabled && !isLibraryLocked {
            clearDropShelfForLifecycle(hidePanel: true)
            inApplySnapshot = true
            state = Self.redactedPresentationState(from: enforcementSettings)
            inApplySnapshot = false
            usageBytes = 0
            onObscureForShutdown?()
        }
        // Drain canceled export workers, in-flight pause restorations, and retry staging cleanup before authorizing quit.
        await inFlightExport?.value
        await retryPendingExportStagingCleanup()
        await inFlightPauseRestorationTask?.value
        await inFlightHydration?.value
        await inFlightBGOCR?.value
        await inFlightManualOCR?.value
        // Allow any already-confirmed non-RAM-promoting settings write (such as switching to
        // RAM-only retention to clear recent history) and confirmed removals (snippet deletes,
        // annotation clears, confirmed deletes) to complete before shutdown maintenance.
        await waitForSettingsWrite()
        let removals = Array(pendingConfirmedRemovalTasks.values)
        for task in removals { await task.value }
        // Retry any failed per-vault automation opt-out journal writes BEFORE closing down (works even
        // while Library Lock is active). If sibling-journal persistence is still failing, ALSO persist
        // unresolved automation opt-outs directly into the authorized shutdown manifest transaction so
        // persistent journal I/O failures can never reopen revoked automation consent after locked quit!
        let journalOKBeforeShutdown = retryPendingAutomationJournalWritesIfNeeded()
        func needsShutdownPersist(_ cap: String, revokedGen: Int?) -> Bool {
            !journalOKBeforeShutdown
                && !automationJournalConfirmedCapabilities.contains(cap)
                && automationJournalRemovalFailedGen[cap] == nil
                && (revokedGen != nil
                    || automationJournalFailedCapabilities.contains(cap)
                    || automationJournalHydratedUnconfirmedCapabilities.contains(cap)
                    || automationManifestDurabilityUnconfirmedCapabilities.contains(cap))
        }
        let persistControlOff = needsShutdownPersist(AutomationRevocationJournal.control, revokedGen: automationControlRevokedAtSettingsGen)
        let persistWriteOff = needsShutdownPersist(AutomationRevocationJournal.write, revokedGen: automationWriteRevokedAtSettingsGen)
        let persistClipboardOff = needsShutdownPersist(AutomationRevocationJournal.clipboard, revokedGen: automationClipboardRevokedAtSettingsGen)
        let persistReadOff = needsShutdownPersist(AutomationRevocationJournal.read, revokedGen: automationReadRevokedAtSettingsGen)
        let applyPendingPause: PendingPauseRestoration? = {
            guard let pending = pendingPauseRestoration,
                  manualCaptureIntentGeneration == pending.manualIntentGen,
                  pendingUserDisableCaptureCount == 0,
                  pendingCaptureStopCount == 0 else { return nil }
            return pending
        }()
        let hasUnconfirmedHydratedOrPending = automationJournalUnreadable
            || !automationJournalHydratedUnconfirmedCapabilities.isEmpty
            || !automationJournalFailedCapabilities.isEmpty
            || !automationManifestDurabilityUnconfirmedCapabilities.isEmpty
        let needsShutdownDirSync = vaultManifestDirSyncPending
            || (!startupVaultDirSyncConfirmed && hasUnconfirmedHydratedOrPending)
            || (persistControlOff && automationManifestDurabilityUnconfirmedCapabilities.contains(AutomationRevocationJournal.control))
            || (persistWriteOff && automationManifestDurabilityUnconfirmedCapabilities.contains(AutomationRevocationJournal.write))
            || (persistClipboardOff && automationManifestDurabilityUnconfirmedCapabilities.contains(AutomationRevocationJournal.clipboard))
            || (persistReadOff && automationManifestDurabilityUnconfirmedCapabilities.contains(AutomationRevocationJournal.read))
        do {
            if let repository, !editsLockedExcludingLock {
                // Keep provisional shutdown retention non-destructive (`endingSession: false`) so
                // unsaved RAM-only clips and their payloads remain intact if quit is canceled!
                // `persistentSnapshot()` already excludes unsaved RAM-only items from disk.
                var snap = try await repository.mutate { state in
                    if persistControlOff { state.settings.automationControlEnabled = nil }
                    if persistWriteOff { state.settings.automationWriteEnabled = nil }
                    if persistClipboardOff { state.settings.automationClipboardEnabled = nil }
                    if persistReadOff { state.settings.automationReadEnabled = nil }
                    if let applyPendingPause {
                        state.settings.capturePaused = applyPendingPause.capturePaused
                        state.settings.pauseUntil = applyPendingPause.pauseUntil
                    }
                    _ = state.enforceRetention(now: Date())
                }
                var manifestConfirmed = !snap.manifestDurabilityUnconfirmed
                    && !snap.manifestDirSyncPending
                    && (snap.manifestDirSyncedOnCommit || startupVaultDirSyncConfirmed)
                if !manifestConfirmed || needsShutdownDirSync {
                    // Explicitly synchronize the vault directory whenever durability is unconfirmed
                    // or `mutate` no-oped while startup/pending directory sync was never confirmed.
                    do {
                        try await repository.syncManifestDirectory()
                        manifestConfirmed = true
                        confirmVaultDirSynced(atRevision: snap.revision)
                        snap.manifestDurabilityUnconfirmed = false
                        snap.manifestDirSyncPending = false
                        snap.manifestDirSyncedOnCommit = true
                    } catch {
                        manifestConfirmed = false
                    }
                }
                if manifestConfirmed {
                    if let applyPendingPause, pendingPauseRestoration == applyPendingPause {
                        pendingPauseRestoration = nil
                        hasUnpersistedPauseRestoration = false
                    }
                    if persistControlOff {
                        automationJournalFailedCapabilities.remove(AutomationRevocationJournal.control)
                        automationJournalConfirmedCapabilities.remove(AutomationRevocationJournal.control)
                        automationJournalHydratedUnconfirmedCapabilities.remove(AutomationRevocationJournal.control)
                        automationManifestDurabilityUnconfirmedCapabilities.remove(AutomationRevocationJournal.control)
                        unconfirmedManifestRevisionByCapability.removeValue(forKey: AutomationRevocationJournal.control)
                    }
                    if persistWriteOff {
                        automationJournalFailedCapabilities.remove(AutomationRevocationJournal.write)
                        automationJournalConfirmedCapabilities.remove(AutomationRevocationJournal.write)
                        automationJournalHydratedUnconfirmedCapabilities.remove(AutomationRevocationJournal.write)
                        automationManifestDurabilityUnconfirmedCapabilities.remove(AutomationRevocationJournal.write)
                        unconfirmedManifestRevisionByCapability.removeValue(forKey: AutomationRevocationJournal.write)
                    }
                    if persistClipboardOff {
                        automationJournalFailedCapabilities.remove(AutomationRevocationJournal.clipboard)
                        automationJournalConfirmedCapabilities.remove(AutomationRevocationJournal.clipboard)
                        automationJournalHydratedUnconfirmedCapabilities.remove(AutomationRevocationJournal.clipboard)
                        automationManifestDurabilityUnconfirmedCapabilities.remove(AutomationRevocationJournal.clipboard)
                        unconfirmedManifestRevisionByCapability.removeValue(forKey: AutomationRevocationJournal.clipboard)
                    }
                    if persistReadOff {
                        automationJournalFailedCapabilities.remove(AutomationRevocationJournal.read)
                        automationJournalConfirmedCapabilities.remove(AutomationRevocationJournal.read)
                        automationJournalHydratedUnconfirmedCapabilities.remove(AutomationRevocationJournal.read)
                        automationManifestDurabilityUnconfirmedCapabilities.remove(AutomationRevocationJournal.read)
                        unconfirmedManifestRevisionByCapability.removeValue(forKey: AutomationRevocationJournal.read)
                    }
                } else {
                    vaultManifestDirSyncPending = true
                    lastUnconfirmedVaultDirSyncRevision = max(lastUnconfirmedVaultDirSyncRevision, snap.revision)
                    if persistControlOff {
                        automationManifestDurabilityUnconfirmedCapabilities.insert(AutomationRevocationJournal.control)
                        unconfirmedManifestRevisionByCapability[AutomationRevocationJournal.control] = max(unconfirmedManifestRevisionByCapability[AutomationRevocationJournal.control] ?? 0, snap.revision)
                    }
                    if persistWriteOff {
                        automationManifestDurabilityUnconfirmedCapabilities.insert(AutomationRevocationJournal.write)
                        unconfirmedManifestRevisionByCapability[AutomationRevocationJournal.write] = max(unconfirmedManifestRevisionByCapability[AutomationRevocationJournal.write] ?? 0, snap.revision)
                    }
                    if persistClipboardOff {
                        automationManifestDurabilityUnconfirmedCapabilities.insert(AutomationRevocationJournal.clipboard)
                        unconfirmedManifestRevisionByCapability[AutomationRevocationJournal.clipboard] = max(unconfirmedManifestRevisionByCapability[AutomationRevocationJournal.clipboard] ?? 0, snap.revision)
                    }
                    if persistReadOff {
                        automationManifestDurabilityUnconfirmedCapabilities.insert(AutomationRevocationJournal.read)
                        unconfirmedManifestRevisionByCapability[AutomationRevocationJournal.read] = max(unconfirmedManifestRevisionByCapability[AutomationRevocationJournal.read] ?? 0, snap.revision)
                    }
                }
                apply(snap)
            }
        } catch {
            fail(error)
        }
        _ = retryPendingAutomationJournalWritesIfNeeded()
        await retryPendingExportStagingCleanup()
        syncUnpersistedAutomationOptOutFlag()
        hasUnpersistedPauseRestoration = (pendingPauseRestoration != nil)
        var needsQuitConfirmation = hasUnpersistedAutomationOptOut
            || hasUnpersistedPauseRestoration
            || hasPendingExportStagingCleanup
        if needsQuitConfirmation && enforcementSettings.effectiveVaultLockEnabled && !isLibraryLocked {
            // Lock immediately before presenting a quit-confirmation warning when Library Lock is
            // enabled so an unattended quit alert can never bypass idle auto-lock.
            enterLockedState(pausingCapture: true)
            syncUnpersistedAutomationOptOutFlag()
            needsQuitConfirmation = hasUnpersistedAutomationOptOut
                || hasUnpersistedPauseRestoration
                || hasPendingExportStagingCleanup
        }
        if !needsQuitConfirmation {
            shutdownNeedsQuitConfirmation = false
            await finalizeShutdownAfterUserConfirmedQuit()
        } else {
            shutdownNeedsQuitConfirmation = true
        }
    }

    /// Completes irreversible Drop Shelf clearing, volatile RAM-only session discard, key zeroing,
    /// and fixture cleanup once shutdown is confirmed (automatically or after explicit "Quit Anyway").
    func finalizeShutdownAfterUserConfirmedQuit() async {
        clearDropShelfForLifecycle(hidePanel: true)
        if let repository {
            let finalized = await repository.discardVolatileSessionItemsForConfirmedQuit(now: Date())
            if !shouldRedactPublishedState {
                apply(finalized)
            }
        }
        await retryPendingExportStagingCleanup()
        await repository?.clearCachedKey()
        if fixtureMode, let vaultDirectory {
            AutomationRevocationJournal.clear(for: vaultDirectory)
            try? FileManager.default.removeItem(at: vaultDirectory)
        }
    }

    /// Re-arms the model when the user cancels quit after an unpersisted automation opt-out warning
    /// so they can unlock Winnel (or retry saving) without losing staged shelf items or RAM-only
    /// session history when unlocked.
    /// Note: any active paste queue was intentionally canceled on attempted quit by
    /// `invalidateContentOperations` in `shutdown()`.
    func cancelIncompleteShutdownForUserRetry() {
        shuttingDown = false
        shutdownNeedsQuitConfirmation = false
        syncUnpersistedAutomationOptOutFlag()
        if retentionTimer == nil || retentionTimer?.isValid != true {
            let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            retentionTimer = timer
        }
        // Preserve original `lastUserActivityAt` rather than extending an idle-lock deadline.
        if !isLibraryLocked && enforcementSettings.effectiveVaultLockEnabled {
            let minutes = enforcementSettings.effectiveVaultLockTimeoutMinutes
            if minutes > 0 {
                let remaining = TimeInterval(minutes * 60) - Date().timeIntervalSince(lastUserActivityAt)
                if remaining <= 0.5 {
                    lockLibrary()
                } else {
                    scheduleIdleLockTimer(after: remaining)
                }
            }
        }
        if !isLibraryLocked && !isHardRecovery && libraryReady {
            reopenDragAccessGate()
        }
        if !isLibraryLocked && !lifecycleSuspended {
            if effectiveDropShelfEnabled { syncDropShelfDragGate() }
            refreshSearch()
            refreshLibrarySearch()
            refreshSmartCollections()
            hydrateSynthesizedTextDragMetadataIfNeeded()
            scheduleBackgroundOCRIfNeeded()
        }
        if !lifecycleSuspended {
            resumeIfPermitted()
        }
    }

    var retentionTimerIsValidForTesting: Bool {
        retentionTimer?.isValid == true
    }

    func runMaintenanceTickForTesting() {
        tick()
    }

    var dropShelfLedgerPeakBytesForTesting: Int {
        dropShelfBatchLedger.peakTotalAccountedBytes
    }

    var dropShelfLedgerCurrentTotalBytesForTesting: Int {
        dropShelfBatchLedger.currentTotalAccountedBytes
    }

    func resetDropShelfLedgerPeakForTesting() {
        dropShelfBatchLedger.resetPeakForTesting()
    }

    // MARK: - Wave 2: Full Library Lock (LocalAuthentication)

    var canAuthenticateWithDevice: Bool { deviceAuthenticator.canAuthenticate() }

    /// Records explicit user interaction with unlocked Winnel UI to defer idle auto-lock.
    /// Uses an O(1) timestamp update rather than reallocating timers on high-frequency scroll/key events.
    func recordUserActivity() {
        guard !isLibraryLocked, enforcementSettings.effectiveVaultLockEnabled else { return }
        lastUserActivityAt = Date()
        if idleLockTimer == nil && enforcementSettings.effectiveVaultLockTimeoutMinutes > 0 {
            resetIdleLockTimer()
        }
    }

    private func resetIdleLockTimer() {
        idleLockTimer?.invalidate()
        idleLockTimer = nil
        guard !isLibraryLocked, !shuttingDown, enforcementSettings.effectiveVaultLockEnabled else { return }
        let minutes = enforcementSettings.effectiveVaultLockTimeoutMinutes
        guard minutes > 0 else { return }
        lastUserActivityAt = Date()
        scheduleIdleLockTimer(after: TimeInterval(minutes * 60))
    }

    private func scheduleIdleLockTimer(after interval: TimeInterval) {
        idleLockTimer?.invalidate()
        idleLockTimer = nil
        guard !isLibraryLocked, !shuttingDown, enforcementSettings.effectiveVaultLockEnabled else { return }
        let clamped = max(1, interval)
        let timer = Timer(timeInterval: clamped, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      !self.isLibraryLocked,
                      !self.shuttingDown,
                      self.enforcementSettings.effectiveVaultLockEnabled else { return }
                let minutes = self.enforcementSettings.effectiveVaultLockTimeoutMinutes
                guard minutes > 0 else { return }
                let timeout = TimeInterval(minutes * 60)
                let elapsed = Date().timeIntervalSince(self.lastUserActivityAt)
                if elapsed >= timeout - 0.5 {
                    self.lockLibrary()
                } else {
                    self.scheduleIdleLockTimer(after: max(1, timeout - elapsed))
                }
            }
        }
        timer.tolerance = min(10, clamped * 0.05)
        // Add in `.common` RunLoop mode so idle auto-lock still fires while an export modal or menu is open.
        RunLoop.main.add(timer, forMode: .common)
        idleLockTimer = timer
    }

    private func enterLockedState(pausingCapture: Bool) {
        let hadPendingOverlay = pendingSettings != nil
        deviceAuthenticator.cancelActiveAuthentication()
        authGeneration &+= 1
        idleLockTimer?.invalidate()
        idleLockTimer = nil
        isLibraryLocked = true
        accessState = .locked
        accessGeneration &+= 1
        WinnelItemDragID.AccessGate.shared.update(unlocked: false, generation: accessGeneration)
        invalidateOpenEditorsForLifecycle()
        invalidateContentOperations()
        clearDropShelfForLifecycle(hidePanel: true)
        let canceledPendingSettings = cancelPendingSettingsAndReconcileExternalEffects()
        // Retry persisting any previously failed automation opt-out journal writes even while locked
        // so quitting while locked never loses an unpersisted opt-out!
        let journalPersistedOnLock = retryPendingAutomationJournalWritesIfNeeded()
        inApplySnapshot = true
        state = Self.redactedPresentationState(from: enforcementSettings)
        inApplySnapshot = false
        usageBytes = 0
        syncCapturePolicy()
        if canceledPendingSettings {
            if let onSettingsRollback { onSettingsRollback(enforcementSettings) } else { onSettingsChanged?(enforcementSettings) }
        }
        if pausingCapture && enforcementSettings.effectivePauseCaptureWhileLocked {
            captureControlGeneration += 1
            monitor.pause()
        } else if !enforcementSettings.effectivePauseCaptureWhileLocked {
            resumeIfPermitted()
        }
        if !journalPersistedOnLock {
            status = String(localized: "Winnel is locked, but an automation opt-out could not be written to disk. Unlock Winnel to finish saving privacy settings.", bundle: L10n.bundle)
        } else if hadPendingOverlay {
            status = String(localized: "Winnel is locked. Unsaved settings changes were discarded.", bundle: L10n.bundle)
        }
        onLockStateChanged?(true)
    }

    /// Manually locks Winnel's UI behind Touch ID / Mac password (available whenever Library Lock is enabled).
    func lockLibrary() {
        guard libraryReady, enforcementSettings.effectiveVaultLockEnabled, !isLibraryLocked else { return }
        let hadPendingSettings = pendingSettings != nil
        enterLockedState(pausingCapture: true)
        if !hadPendingSettings && !hasUnpersistedAutomationOptOut {
            status = String(localized: "Winnel is locked. Authenticate to view your library.", bundle: L10n.bundle)
        }
    }

    /// Prompts Touch ID / Apple Watch / Mac password to unlock Winnel, enforcing retention BEFORE
    /// publishing any content back to SwiftUI. If macOS missed a screen-unlock notification while
    /// Winnel was locked, clicking Unlock checks live session state and still requires fresh device
    /// authentication. If the vault became unreadable or write-refused while locked, unlock exposes
    /// RecoveryView (with expired items trimmed in memory) rather than stranding the user.
    func unlockLibrary() async {
        guard libraryReady, isLibraryLocked, !shuttingDown else { return }
        if screenLocked {
            // Recover cleanly from a missed macOS unlock notification when the live session is unlocked;
            // still requires fresh Touch ID / Mac password evaluation below.
            guard !screenLockProbe() else { return }
            screenLocked = false
            lifecycleSuspended = false
        }
        guard accessState != .authenticating else { return }
        accessState = .authenticating
        authGeneration &+= 1
        let expectedAuth = authGeneration
        let expectedSuspension = suspensionGeneration
        let reason = String(localized: "Unlock your Winnel clipboard library", bundle: L10n.bundle)
        let result = await deviceAuthenticator.authenticate(reason: reason)
        guard authGeneration == expectedAuth, suspensionGeneration == expectedSuspension, !shuttingDown, !screenLocked else {
            if isLibraryLocked { accessState = .locked }
            return
        }
        guard result == .authenticated else {
            accessState = .locked
            if result == .unavailable {
                status = String(localized: "macOS authentication is unavailable. Check Touch ID & Password settings.", bundle: L10n.bundle)
            } else if result == .failed {
                status = String(localized: "Authentication failed. Winnel remains locked.", bundle: L10n.bundle)
            }
            return
        }
        guard let repository else {
            accessState = .locked
            return
        }
        do {
            // If the vault already revoked writes while locked, surface RecoveryView immediately
            // (with expired items trimmed in memory) rather than unlocking a write-refused UI.
            guard await repository.isWritable else { throw RepositoryWriteRefused() }
            // Enforce retention before showing any content after unlock (PRD §5).
            let snapshot = try await repository.mutate(isStillAuthorized: { [weak self] in
                await MainActor.run {
                    guard let self else { return false }
                    return self.authGeneration == expectedAuth
                        && self.suspensionGeneration == expectedSuspension
                        && !self.shuttingDown
                        && !self.screenLocked
                }
            }) { _ = $0.enforceRetention(now: Date(), sessionRetainedIDs: []) }
            guard authGeneration == expectedAuth, suspensionGeneration == expectedSuspension, !shuttingDown, !screenLocked else {
                accessState = .locked
                return
            }
            isLibraryLocked = false
            accessState = lifecycleSuspended ? .suspended : .unlocked
            reopenDragAccessGate()
            apply(snapshot)
            reopenDragAccessGate(bumpingGeneration: false)
            // Arm idle auto-lock IMMEDIATELY upon publishing unlocked state (BEFORE any cleanup
            // awaits so a stalled export-staging or directory-sync operation can never leave an
            // unattended library unlocked past its timeout, and cleanup never resets the deadline).
            resetIdleLockTimer()
            onLockStateChanged?(false)
            journalReconcileFailureStreak = 0
            nextJournalReconcileAttemptAt = .distantPast
            if let unlockCleanupHook = beforeUnlockCleanupForTesting {
                await unlockCleanupHook()
            }
            _ = await executePendingPauseRestorationIfNeeded()
            guard authGeneration == expectedAuth,
                  suspensionGeneration == expectedSuspension,
                  !isLibraryLocked, !shuttingDown, !screenLocked else {
                return
            }
            resumeIfPermitted()
            await reconcilePendingAutomationRevocationsAndVaultSyncIfPossible()
            await retryPendingExportStagingCleanup()
            guard authGeneration == expectedAuth,
                  suspensionGeneration == expectedSuspension,
                  !isLibraryLocked, !lifecycleSuspended, !shuttingDown, !screenLocked else {
                return
            }
            scheduleLegacyURLMetadataBackfillIfNeeded()
            hydrateSynthesizedTextDragMetadataIfNeeded()
            scheduleBackgroundOCRIfNeeded()
        } catch is CancellationError {
            if isLibraryLocked { accessState = .locked }
            return
        } catch {
            guard authGeneration == expectedAuth, suspensionGeneration == expectedSuspension, !shuttingDown, !screenLocked else {
                accessState = .locked
                return
            }
            var fallback = await repository.currentSnapshot()
            // Revalidate authentication and lifecycle state AFTER `currentSnapshot()` suspension!
            guard authGeneration == expectedAuth, suspensionGeneration == expectedSuspension, !shuttingDown, !screenLocked else {
                accessState = .locked
                return
            }
            _ = fallback.state.enforceRetention(now: Date(), sessionRetainedIDs: [])
            isLibraryLocked = false
            reopenDragAccessGate()
            apply(fallback)
            onLockStateChanged?(false)
            fail(error)
            // Classify readable (e.g. `.storageFull`) vs hard unreadable recovery consistently with `fail(_:)`.
            let hard = isHardRecovery || !libraryReady
            accessState = hard ? .unreadableRecovery : (lifecycleSuspended ? .suspended : .unlocked)
            reopenDragAccessGate(bumpingGeneration: false)
            if !hard { resetIdleLockTimer() }
        }
    }

    /// Enables or disables Full Library Lock only after live device-owner authentication succeeds.
    /// Refuses enabling when `canAuthenticateWithDevice` is false so a passwordless account can
    /// never lock itself out of Winnel. Binds the repository mutation to auth & lifecycle generations.
    @discardableResult
    func setVaultLockEnabled(_ enabled: Bool) async -> Bool {
        guard !editsLocked, !lifecycleSuspended, !shuttingDown, let repository else { return false }
        if enabled && !deviceAuthenticator.canAuthenticate() {
            status = String(localized: "Library Lock requires Touch ID or a macOS login password.", bundle: L10n.bundle)
            return false
        }
        authGeneration &+= 1
        let expectedAuth = authGeneration
        let startAccessGen = accessGeneration
        let startSuspensionGen = suspensionGeneration
        let reason = enabled
            ? String(localized: "Enable Library Lock for Winnel", bundle: L10n.bundle)
            : String(localized: "Disable Library Lock for Winnel", bundle: L10n.bundle)
        let authResult = await deviceAuthenticator.authenticate(reason: reason)
        guard authResult == .authenticated,
              authGeneration == expectedAuth,
              accessGeneration == startAccessGen,
              suspensionGeneration == startSuspensionGen,
              !editsLocked, !lifecycleSuspended, !screenLocked, !shuttingDown else {
            if !shuttingDown && !isLibraryLocked {
                status = String(localized: "Authentication canceled. Library Lock setting was not changed.", bundle: L10n.bundle)
            }
            return false
        }
        do {
            let snapshot = try await repository.mutate(isStillAuthorized: { [weak self] in
                await MainActor.run {
                    guard let self else { return false }
                    return self.authGeneration == expectedAuth
                        && self.accessGeneration == startAccessGen
                        && self.suspensionGeneration == startSuspensionGen
                        && !self.editsLocked
                        && !self.lifecycleSuspended
                        && !self.screenLocked
                        && !self.shuttingDown
                }
            }) { state in
                state.settings.vaultLockEnabled = enabled ? true : nil
                if enabled && state.settings.vaultLockTimeoutMinutes == nil {
                    state.settings.vaultLockTimeoutMinutes = 15
                }
            }
            let suspendedDuringCommit = lifecycleSuspended || screenLocked || suspensionGeneration != startSuspensionGen
            apply(snapshot)
            if suspendedDuringCommit {
                // If sleep/screen-lock landed after the enable committed on disk but before this
                // snapshot reached MainActor, engage locked state immediately so wake never exposes content.
                if snapshot.state.settings.effectiveVaultLockEnabled && !isLibraryLocked {
                    enterLockedState(pausingCapture: false)
                }
                return false
            }
            guard authGeneration == expectedAuth, accessGeneration == startAccessGen, !shuttingDown else {
                return false
            }
            if enabled {
                resetIdleLockTimer()
                status = String(localized: "Library Lock enabled.", bundle: L10n.bundle)
            } else {
                idleLockTimer?.invalidate()
                idleLockTimer = nil
                status = String(localized: "Library Lock disabled.", bundle: L10n.bundle)
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            fail(error)
            return false
        }
    }

    // MARK: - Wave 2: On-Device Vision OCR

    func recognizedText(for item: ClipboardItem) -> String? {
        guard !isLibraryLocked else { return nil }
        return ocrCache.text(for: item.id, fingerprint: item.fingerprint) ?? item.ocrText
    }

    func waitForBackgroundOCR() async {
        while let task = manualOCRTask ?? backgroundOCRTask {
            await task.value
        }
    }

    /// On-demand Vision OCR for a single image item (optionally copying the extracted text directly
    /// to the clipboard without mutating the original image clip). Participates in explicit clipboard
    /// cancellation, separates line-preserving bounded explicit output (up to 64 KiB) from the
    /// compact 4 KiB search excerpt, and routes unreadable storage errors through recovery.
    func extractTextFromImage(_ itemID: UUID, copyToClipboard: Bool = false) {
        guard !editsLocked, !lifecycleSuspended, !shuttingDown,
              let item = indexCache.itemsByID[itemID] ?? state.items.first(where: { $0.id == itemID }),
              item.canRunOCR,
              isOrdinarilyEligibleStrict(item) else { return }
        recordUserActivity()
        let fingerprint = item.fingerprint
        let expectedOccurrence = item.occurrenceToken
        let startAccessGen = accessGeneration
        let startContentGen = contentGeneration
        let startSuspGen = suspensionGeneration
        let startMutGen = mutationAuthorizationGeneration
        let token: Int
        let explicitCancelGen: Int
        if copyToClipboard {
            cancelPendingClipboardAction()
            token = claimClipboard()
            explicitCancelGen = explicitClipboardCancellationGeneration
        } else {
            token = 0
            explicitCancelGen = 0
        }
        let workerID = UUID()
        let prevTask = manualOCRTask
        manualOCRWorkerID = workerID
        prevTask?.cancel()
        backgroundOCRWorkerID = nil
        backgroundOCRTask?.cancel()
        backgroundOCRTask = nil
        ocrExtractingItemID = itemID

        let recognizer = textRecognizer
        let repo = repository
        let task = Task { [weak self] in
            await prevTask?.value
            guard let self else { return }
            defer {
                if self.manualOCRWorkerID == workerID {
                    self.manualOCRWorkerID = nil
                    self.manualOCRTask = nil
                    if self.ocrExtractingItemID == itemID { self.ocrExtractingItemID = nil }
                    self.scheduleBackgroundOCRIfNeeded()
                }
            }
            guard !Task.isCancelled, self.manualOCRWorkerID == workerID,
                  self.accessGeneration == startAccessGen,
                  self.suspensionGeneration == startSuspGen,
                  self.mutationAuthorizationGeneration == startMutGen,
                  self.contentOperationIsCurrent(startContentGen),
                  let repo else { return }
            do {
                guard let imageData = try await repo.imageDataForOCR(
                    itemID,
                    expectedFingerprint: fingerprint,
                    expectedOccurrence: expectedOccurrence,
                    requireOrdinarilyEligible: true
                ) else { return }
                guard !Task.isCancelled, self.manualOCRWorkerID == workerID,
                      self.accessGeneration == startAccessGen,
                      self.suspensionGeneration == startSuspGen,
                      self.mutationAuthorizationGeneration == startMutGen,
                      self.contentOperationIsCurrent(startContentGen) else { return }
                let rawText = try await recognizer.recognizeText(from: imageData)
                guard !Task.isCancelled, self.manualOCRWorkerID == workerID,
                      self.accessGeneration == startAccessGen,
                      self.suspensionGeneration == startSuspGen,
                      self.mutationAuthorizationGeneration == startMutGen,
                      self.contentOperationIsCurrent(startContentGen),
                      let preFlushItem = self.indexCache.itemsByID[itemID] ?? self.state.items.first(where: { $0.id == itemID }),
                      preFlushItem.fingerprint == fingerprint,
                      preFlushItem.occurrenceToken == expectedOccurrence,
                      preFlushItem.canRunOCR,
                      self.isOrdinarilyEligibleStrict(preFlushItem) else { return }
                let explicitExtracted = ClipboardAnnotationPolicy.normalizeExplicitOCRText(rawText)
                let normalizedSearch = ClipboardAnnotationPolicy.normalizeOCRText(rawText)
                let secretConfig = self.currentSecretIgnoreConfiguration()
                let flushPolicyRev = secretConfig.revision
                let matchesSecret = secretConfig.isActive && (
                    (rawText.map { secretConfig.matches($0) } ?? false)
                    || (explicitExtracted.map { secretConfig.matches($0.text) } ?? false)
                    || (normalizedSearch.map { secretConfig.matches($0) } ?? false)
                )
                if matchesSecret {
                    self.ocrCache.markAttempted(id: itemID, fingerprint: fingerprint)
                    self.status = String(localized: "Recognized text matched a privacy rule and was not saved.", bundle: L10n.bundle)
                    return
                }
                let update = OCRBatchUpdate(
                    itemID: itemID,
                    fingerprint: fingerprint,
                    occurrence: expectedOccurrence,
                    text: normalizedSearch,
                    status: normalizedSearch != nil ? .completedWithText : .verifiedNoText
                )
                guard let result = try await repo.applyOCRBatch([update], isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        guard let live = self.indexCache.itemsByID[itemID] ?? self.state.items.first(where: { $0.id == itemID }),
                              live.fingerprint == fingerprint,
                              live.occurrenceToken == expectedOccurrence,
                              live.canRunOCR,
                              self.isOrdinarilyEligibleStrict(live) else {
                            return false
                        }
                        return !self.isLibraryLocked
                            && !self.lifecycleSuspended
                            && !self.shuttingDown
                            && self.accessGeneration == startAccessGen
                            && self.suspensionGeneration == startSuspGen
                            && self.mutationAuthorizationGeneration == startMutGen
                            && self.currentSecretIgnoreConfiguration().revision == flushPolicyRev
                    }
                }) else {
                    // Item expired, changed, deleted, or privacy rules changed before commit; never publish stale text.
                    return
                }
                self.apply(result.snapshot)
                guard !Task.isCancelled, self.manualOCRWorkerID == workerID,
                      !self.isLibraryLocked, !self.lifecycleSuspended, !self.shuttingDown,
                      self.accessGeneration == startAccessGen,
                      self.contentOperationIsCurrent(startContentGen) else {
                    return
                }
                let latestSecretConfig = self.currentSecretIgnoreConfiguration()
                let latestMatchesSecret = latestSecretConfig.isActive && (
                    (rawText.map { latestSecretConfig.matches($0) } ?? false)
                    || (explicitExtracted.map { latestSecretConfig.matches($0.text) } ?? false)
                    || (normalizedSearch.map { latestSecretConfig.matches($0) } ?? false)
                )
                if latestMatchesSecret {
                    self.ocrCache.markAttempted(id: itemID, fingerprint: fingerprint)
                    self.status = String(localized: "Recognized text matched a privacy rule and was not saved.", bundle: L10n.bundle)
                    return
                }
                guard let liveItem = self.indexCache.itemsByID[itemID] ?? self.state.items.first(where: { $0.id == itemID }),
                      liveItem.fingerprint == fingerprint,
                      liveItem.occurrenceToken == expectedOccurrence,
                      liveItem.canRunOCR,
                      self.isOrdinarilyEligibleStrict(liveItem) else {
                    return
                }
                var ocrCacheChanged = false
                if result.persistedIDs.contains(itemID) {
                    if self.ocrCache.removeCachedText(itemID) { ocrCacheChanged = true }
                } else if result.sessionOnlyIDs.contains(itemID) {
                    if self.ocrCache.store(normalizedSearch, for: itemID, fingerprint: fingerprint) {
                        ocrCacheChanged = true
                    }
                }
                if ocrCacheChanged {
                    self.refreshSearch()
                    self.refreshLibrarySearch()
                    self.refreshSmartCollections()
                }
                if let extracted = explicitExtracted {
                    self.explicitOCRResult = ExplicitOCRResult(
                        itemID: itemID,
                        fingerprint: fingerprint,
                        occurrence: expectedOccurrence,
                        text: extracted.text,
                        truncated: extracted.truncated
                    )
                    if self.previewTargetID == itemID {
                        self.previewOCRText = extracted.text
                    }
                    if copyToClipboard {
                        guard self.ownsClipboard(token),
                              self.explicitClipboardCancellationGeneration == explicitCancelGen,
                              self.manualOCRWorkerID == workerID,
                              self.accessGeneration == startAccessGen,
                              self.contentOperationIsCurrent(startContentGen),
                              let clipItem = self.indexCache.itemsByID[itemID] ?? self.state.items.first(where: { $0.id == itemID }),
                              clipItem.fingerprint == fingerprint,
                              clipItem.occurrenceToken == expectedOccurrence,
                              self.isOrdinarilyEligibleStrict(clipItem) else { return }
                        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(extracted.text.utf8))])
                        if self.pasteboardService.write(payload) {
                            self.status = extracted.truncated
                                ? String(localized: "Copied text from image (truncated to 64 KiB).", bundle: L10n.bundle)
                                : String(localized: "Copied text from image.", bundle: L10n.bundle)
                            self.onFeedback?(.copiedPlain)
                        } else {
                            self.status = String(localized: "Clipboard write failed.", bundle: L10n.bundle)
                        }
                    } else {
                        self.status = extracted.truncated
                            ? String(localized: "Extracted text from image (truncated to 64 KiB).", bundle: L10n.bundle)
                            : String(localized: "Extracted text from image.", bundle: L10n.bundle)
                    }
                } else {
                    if self.explicitOCRResult?.itemID == itemID { self.explicitOCRResult = nil }
                    if self.previewTargetID == itemID { self.previewOCRText = nil }
                    self.status = String(localized: "No text was recognized in this image.", bundle: L10n.bundle)
                }
            } catch is CancellationError {
                return
            } catch is VisionOCRError {
                if self.contentOperationIsCurrent(startContentGen) {
                    self.status = String(localized: "Could not extract text from this image.", bundle: L10n.bundle)
                }
            } catch {
                if Self.makesLibraryUnreadable(error) {
                    self.fail(error)
                } else if self.contentOperationIsCurrent(startContentGen) {
                    self.status = String(localized: "Could not extract text from this image.", bundle: L10n.bundle)
                }
            }
        }
        manualOCRTask = task
    }

    /// Saves full line-preserving explicit OCR text for an image clip. Reuses the cached
    /// `explicitOCRResult` when it matches `(itemID, fingerprint, occurrence)`; otherwise runs
    /// fresh on-demand explicit extraction so "Save as Clip" never silently saves a flattened 4 KiB excerpt.
    func saveExtractedOCRTextFromImage(_ itemID: UUID, intoStackID: UUID? = nil) {
        guard !editsLocked, !lifecycleSuspended, !shuttingDown,
              let item = indexCache.itemsByID[itemID] ?? state.items.first(where: { $0.id == itemID }),
              item.canRunOCR,
              isOrdinarilyEligibleStrict(item) else { return }
        let expectedOccurrence = item.occurrenceToken
        if let explicit = explicitOCRResult,
           explicit.itemID == itemID,
           explicit.fingerprint == item.fingerprint,
           explicit.occurrence == expectedOccurrence {
            saveExtractedOCRTextAsClip(
                explicit.text,
                intoStackID: intoStackID,
                alreadyTruncated: explicit.truncated,
                requiringLiveSource: (itemID, item.fingerprint, expectedOccurrence)
            )
            return
        }
        recordUserActivity()
        let fingerprint = item.fingerprint
        let startAccessGen = accessGeneration
        let startContentGen = contentGeneration
        let startSuspGen = suspensionGeneration
        let startMutGen = mutationAuthorizationGeneration
        let workerID = UUID()
        let prevTask = manualOCRTask
        manualOCRWorkerID = workerID
        prevTask?.cancel()
        backgroundOCRWorkerID = nil
        backgroundOCRTask?.cancel()
        backgroundOCRTask = nil
        ocrExtractingItemID = itemID
        let recognizer = textRecognizer
        let repo = repository
        let task = Task { [weak self] in
            await prevTask?.value
            guard let self else { return }
            defer {
                if self.manualOCRWorkerID == workerID {
                    self.manualOCRWorkerID = nil
                    self.manualOCRTask = nil
                    if self.ocrExtractingItemID == itemID { self.ocrExtractingItemID = nil }
                    self.scheduleBackgroundOCRIfNeeded()
                }
            }
            guard !Task.isCancelled, self.manualOCRWorkerID == workerID,
                  self.accessGeneration == startAccessGen,
                  self.suspensionGeneration == startSuspGen,
                  self.mutationAuthorizationGeneration == startMutGen,
                  self.contentOperationIsCurrent(startContentGen),
                  let repo else { return }
            do {
                guard let imageData = try await repo.imageDataForOCR(
                    itemID,
                    expectedFingerprint: fingerprint,
                    expectedOccurrence: expectedOccurrence,
                    requireOrdinarilyEligible: true
                ) else { return }
                guard !Task.isCancelled, self.manualOCRWorkerID == workerID,
                      self.accessGeneration == startAccessGen,
                      self.suspensionGeneration == startSuspGen,
                      self.mutationAuthorizationGeneration == startMutGen,
                      self.contentOperationIsCurrent(startContentGen) else { return }
                let rawText = try await recognizer.recognizeText(from: imageData)
                guard !Task.isCancelled, self.manualOCRWorkerID == workerID,
                      self.accessGeneration == startAccessGen,
                      self.suspensionGeneration == startSuspGen,
                      self.mutationAuthorizationGeneration == startMutGen,
                      self.contentOperationIsCurrent(startContentGen) else { return }
                guard let extracted = ClipboardAnnotationPolicy.normalizeExplicitOCRText(rawText) else {
                    self.status = String(localized: "No text was recognized in this image.", bundle: L10n.bundle)
                    return
                }
                let secretConfig = self.currentSecretIgnoreConfiguration()
                if secretConfig.isActive && ((rawText.map { secretConfig.matches($0) } ?? false) || secretConfig.matches(extracted.text)) {
                    self.ocrCache.markAttempted(id: itemID, fingerprint: fingerprint)
                    self.status = String(localized: "Recognized text matched a privacy rule and was not saved.", bundle: L10n.bundle)
                    return
                }
                guard let liveAfterOCR = self.indexCache.itemsByID[itemID] ?? self.state.items.first(where: { $0.id == itemID }),
                      liveAfterOCR.fingerprint == fingerprint,
                      liveAfterOCR.occurrenceToken == expectedOccurrence,
                      liveAfterOCR.canRunOCR,
                      self.isOrdinarilyEligibleStrict(liveAfterOCR) else {
                    self.status = String(localized: "That item is no longer available.", bundle: L10n.bundle)
                    return
                }
                self.explicitOCRResult = ExplicitOCRResult(itemID: itemID, fingerprint: fingerprint, occurrence: expectedOccurrence, text: extracted.text, truncated: extracted.truncated)
                if self.previewTargetID == itemID { self.previewOCRText = extracted.text }
                self.saveExtractedOCRTextAsClip(
                    extracted.text,
                    intoStackID: intoStackID,
                    alreadyTruncated: extracted.truncated,
                    requiringLiveSource: (itemID, fingerprint, expectedOccurrence)
                )
            } catch is CancellationError {
                return
            } catch is VisionOCRError {
                if self.contentOperationIsCurrent(startContentGen) {
                    self.status = String(localized: "Could not extract text from this image.", bundle: L10n.bundle)
                }
            } catch {
                if Self.makesLibraryUnreadable(error) {
                    self.fail(error)
                } else if self.contentOperationIsCurrent(startContentGen) {
                    self.status = String(localized: "Could not extract text from this image.", bundle: L10n.bundle)
                }
            }
        }
        manualOCRTask = task
    }

    /// Saves extracted OCR text as a new explicit `.text` clip via `insertExplicit` (NEVER updating
    /// `lastUserCopyID` and NEVER deduplicating against user copies). Rechecks the privacy-policy
    /// revision and strict source retention eligibility inside the repository FIFO authorization boundary.
    func saveExtractedOCRTextAsClip(
        _ rawText: String,
        intoStackID: UUID? = nil,
        alreadyTruncated: Bool = false,
        requiringLiveSource: (id: UUID, fingerprint: String, occurrence: ItemOccurrence?)? = nil
    ) {
        guard !editsLocked, let normalized = ClipboardAnnotationPolicy.normalizeExplicitOCRText(rawText), let repository else { return }
        if let required = requiringLiveSource {
            guard let live = indexCache.itemsByID[required.id] ?? state.items.first(where: { $0.id == required.id }),
                  live.fingerprint == required.fingerprint,
                  (required.occurrence == nil || live.occurrenceToken == required.occurrence),
                  live.canRunOCR,
                  isOrdinarilyEligibleStrict(live) else {
                status = String(localized: "That image is no longer available.", bundle: L10n.bundle)
                return
            }
        }
        recordUserActivity()
        let secretConfig = currentSecretIgnoreConfiguration()
        let expectedPolicyRev = secretConfig.revision
        if secretConfig.isActive && (secretConfig.matches(rawText) || secretConfig.matches(normalized.text)) {
            status = String(localized: "Recognized text matched a privacy rule and was not saved.", bundle: L10n.bundle)
            return
        }
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(normalized.text.utf8))])
        let ids = queue?.retainedIDs ?? []
        let startAccessGen = accessGeneration
        let startSuspGen = suspensionGeneration
        let startMutGen = mutationAuthorizationGeneration
        let wasTruncated = alreadyTruncated || normalized.truncated
        trackMutationTask { [weak self] in
            guard let self else { return }
            do {
                let result = try await repository.insertExplicit(
                    payload,
                    intoStackID: intoStackID,
                    requiringLiveSource: requiringLiveSource,
                    now: Date(),
                    sessionIDs: ids,
                    isStillAuthorized: { [weak self] in
                        await MainActor.run {
                            guard let self else { return false }
                            if let required = requiringLiveSource {
                                guard let live = self.indexCache.itemsByID[required.id] ?? self.state.items.first(where: { $0.id == required.id }),
                                      live.fingerprint == required.fingerprint,
                                      (required.occurrence == nil || live.occurrenceToken == required.occurrence),
                                      live.canRunOCR,
                                      self.isOrdinarilyEligibleStrict(live) else {
                                    return false
                                }
                            }
                            return !self.editsLocked
                                && !self.lifecycleSuspended
                                && !self.shuttingDown
                                && self.accessGeneration == startAccessGen
                                && self.suspensionGeneration == startSuspGen
                                && self.mutationAuthorizationGeneration == startMutGen
                                && self.currentSecretIgnoreConfiguration().revision == expectedPolicyRev
                        }
                    }
                )
                self.apply(result.snapshot)
                if result.snapshot.state.items.contains(where: { $0.id == result.itemID }) && !result.snapshot.warning {
                    self.status = wasTruncated
                        ? String(localized: "Saved extracted text as a new clip (truncated to 64 KiB).", bundle: L10n.bundle)
                        : String(localized: "Saved extracted text as a new clip.", bundle: L10n.bundle)
                }
            } catch LibraryError.missingItem {
                self.status = String(localized: "That image is no longer available.", bundle: L10n.bundle)
            } catch let transition as RepositoryTransitionError {
                self.apply(transition.snapshot)
                if !(transition.cause is CancellationError) { self.fail(transition.cause, incompleteOperation: transition.incompleteOperation) }
            } catch is CancellationError {
                return
            } catch {
                self.fail(error)
            }
        }
    }

    /// Serialized, batched background Vision OCR worker (opt-in only; OFF by default).
    /// Coalesces up to 16 results or 3 seconds of idle into ONE manifest commit, pauses when locked,
    /// suspended, in Low Power Mode, or thermally constrained, revalidates privacy rules against
    /// raw recognized text before commit/cache publication, rescans newly arriving captures after
    /// finishing a pass, and routes unreadable storage failures through recovery.
    func scheduleBackgroundOCRIfNeeded() {
        guard !isLibraryLocked, !lifecycleSuspended, !shuttingDown, !editsLocked, recoveryMessage == nil,
              effectiveAutomaticImageOCREnabledForWork,
              manualOCRTask == nil,
              !shouldDeferBackgroundOCR(),
              let repo = repository else {
            return
        }
        if backgroundOCRTask != nil {
            backgroundOCRNeedsRescan = true
            return
        }
        let candidates = indexCache.allSorted.filter {
            $0.canRunOCR && $0.ocrStatus == nil && !ocrCache.hasAttempted(id: $0.id, fingerprint: $0.fingerprint)
        }
        guard !candidates.isEmpty else { return }
        let workerID = UUID()
        backgroundOCRWorkerID = workerID
        backgroundOCRNeedsRescan = false
        let startAccessGen = accessGeneration
        let startSuspensionGen = suspensionGeneration
        let recognizer = textRecognizer

        backgroundOCRTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.backgroundOCRWorkerID == workerID {
                    self.backgroundOCRWorkerID = nil
                    self.backgroundOCRTask = nil
                    let shouldRescan = self.backgroundOCRNeedsRescan
                    self.backgroundOCRNeedsRescan = false
                    if shouldRescan {
                        self.scheduleBackgroundOCRIfNeeded()
                    }
                }
            }

            var pendingBatch: [OCRBatchUpdate] = []
            var pendingRawTextByID: [UUID: (fingerprint: String, occurrence: ItemOccurrence, rawText: String?, normalizedText: String?)] = [:]
            var lastFlushTime = ContinuousClock.now

            @MainActor func flushBatch() async {
                guard !pendingBatch.isEmpty else { return }
                let initialBatch = pendingBatch
                let rawMap = pendingRawTextByID
                pendingBatch.removeAll(keepingCapacity: true)
                pendingRawTextByID.removeAll(keepingCapacity: true)
                lastFlushTime = ContinuousClock.now

                // Re-evaluate privacy rules AND strict pending-retention eligibility across the
                // entire batch immediately before persistence so a rule or tighter retention added
                // mid-batch can never persist or cache stale OCR results.
                let flushConfig = self.currentSecretIgnoreConfiguration()
                let flushPolicyRev = flushConfig.revision
                let preFlushNow = self.nowProvider()
                let preFlushSaved = self.indexCache.savedIDs
                var filteredBatch: [OCRBatchUpdate] = []
                filteredBatch.reserveCapacity(initialBatch.count)
                for entry in initialBatch {
                    guard let live = self.indexCache.itemsByID[entry.itemID] ?? self.state.items.first(where: { $0.id == entry.itemID }),
                          live.fingerprint == entry.fingerprint,
                          (entry.occurrence == nil || live.occurrenceToken == entry.occurrence),
                          live.canRunOCR,
                          self.isOrdinarilyEligibleStrict(live, at: preFlushNow, savedIDs: preFlushSaved) else {
                        continue
                    }
                    let info = rawMap[entry.itemID]
                    let matchesSecret = flushConfig.isActive && (
                        (info?.rawText.map { flushConfig.matches($0) } ?? false)
                        || (info?.normalizedText.map { flushConfig.matches($0) } ?? false)
                    )
                    if matchesSecret {
                        self.ocrCache.markAttempted(id: entry.itemID, fingerprint: entry.fingerprint)
                    } else {
                        filteredBatch.append(entry)
                    }
                }
                guard !filteredBatch.isEmpty else { return }

                do {
                    let authorizedEntries = filteredBatch
                    if let result = try await repo.applyOCRBatch(filteredBatch, isStillAuthorized: { [weak self] in
                        await MainActor.run {
                            guard let self else { return false }
                            guard !self.isLibraryLocked
                                && !self.lifecycleSuspended
                                && !self.shuttingDown
                                && self.accessGeneration == startAccessGen
                                && self.suspensionGeneration == startSuspensionGen
                                && self.effectiveAutomaticImageOCREnabledForWork
                                && self.currentSecretIgnoreConfiguration().revision == flushPolicyRev else {
                                return false
                            }
                            let checkNow = self.nowProvider()
                            let saved = self.indexCache.savedIDs
                            return authorizedEntries.allSatisfy { entry in
                                guard let live = self.indexCache.itemsByID[entry.itemID] ?? self.state.items.first(where: { $0.id == entry.itemID }),
                                      live.fingerprint == entry.fingerprint,
                                      (entry.occurrence == nil || live.occurrenceToken == entry.occurrence),
                                      live.canRunOCR,
                                      self.isOrdinarilyEligibleStrict(live, at: checkNow, savedIDs: saved) else {
                                    return false
                                }
                                return true
                            }
                        }
                    }) {
                        self.apply(result.snapshot)
                        guard !Task.isCancelled,
                              self.backgroundOCRWorkerID == workerID,
                              !self.isLibraryLocked,
                              !self.lifecycleSuspended,
                              !self.shuttingDown,
                              self.accessGeneration == startAccessGen,
                              self.suspensionGeneration == startSuspensionGen else {
                            return
                        }
                        var ocrCacheChanged = false
                        for id in result.persistedIDs {
                            if self.ocrCache.removeCachedText(id) { ocrCacheChanged = true }
                        }
                        let postConfig = self.currentSecretIgnoreConfiguration()
                        let postCheckNow = self.nowProvider()
                        for id in result.sessionOnlyIDs {
                            guard let info = rawMap[id],
                                  let live = self.indexCache.itemsByID[id] ?? self.state.items.first(where: { $0.id == id }),
                                  live.fingerprint == info.fingerprint,
                                  live.occurrenceToken == info.occurrence,
                                  live.canRunOCR,
                                  self.isOrdinarilyEligibleStrict(live, at: postCheckNow, savedIDs: self.indexCache.savedIDs) else { continue }
                            let secretBlocked = postConfig.isActive && (
                                (info.rawText.map { postConfig.matches($0) } ?? false)
                                || (info.normalizedText.map { postConfig.matches($0) } ?? false)
                            )
                            if secretBlocked {
                                self.ocrCache.markAttempted(id: id, fingerprint: info.fingerprint)
                            } else if self.ocrCache.store(info.normalizedText, for: id, fingerprint: info.fingerprint) {
                                ocrCacheChanged = true
                            }
                        }
                        if ocrCacheChanged {
                            self.refreshSearch()
                            self.refreshLibrarySearch()
                            self.refreshSmartCollections()
                        }
                    }
                } catch is CancellationError {
                    return
                } catch {
                    // Mark attempted on non-cancellation failures so failing commits don't retry every 30s.
                    for entry in filteredBatch {
                        self.ocrCache.markAttempted(id: entry.itemID, fingerprint: entry.fingerprint)
                    }
                    if Self.makesLibraryUnreadable(error) { self.fail(error) }
                }
            }

            for item in candidates {
                guard !Task.isCancelled,
                      self.backgroundOCRWorkerID == workerID,
                      !self.isLibraryLocked,
                      !self.lifecycleSuspended,
                      !self.shuttingDown,
                      self.accessGeneration == startAccessGen,
                      self.suspensionGeneration == startSuspensionGen,
                      self.effectiveAutomaticImageOCREnabledForWork,
                      !self.shouldDeferBackgroundOCR() else {
                    break
                }
                let imageData: Data?
                do {
                    imageData = try await repo.imageDataForOCR(
                        item.id,
                        expectedFingerprint: item.fingerprint,
                        expectedOccurrence: item.occurrenceToken,
                        requireOrdinarilyEligible: true
                    )
                } catch is CancellationError {
                    break
                } catch {
                    if Self.makesLibraryUnreadable(error) {
                        self.fail(error)
                        break
                    }
                    self.ocrCache.markAttempted(id: item.id, fingerprint: item.fingerprint)
                    continue
                }
                guard let imageData else { continue }
                guard !Task.isCancelled, self.backgroundOCRWorkerID == workerID,
                      self.accessGeneration == startAccessGen, !self.isLibraryLocked else { break }
                let recognized: String?
                do {
                    recognized = try await recognizer.recognizeText(from: imageData)
                } catch is CancellationError {
                    break
                } catch {
                    self.ocrCache.markAttempted(id: item.id, fingerprint: item.fingerprint)
                    continue
                }
                guard !Task.isCancelled, self.backgroundOCRWorkerID == workerID,
                      self.accessGeneration == startAccessGen, !self.isLibraryLocked else { break }
                let normalized = ClipboardAnnotationPolicy.normalizeOCRText(recognized)
                let secretConfig = self.currentSecretIgnoreConfiguration()
                let secretMatched = secretConfig.isActive && (
                    (recognized.map { secretConfig.matches($0) } ?? false)
                    || (normalized.map { secretConfig.matches($0) } ?? false)
                )
                if secretMatched {
                    // Secret match in screenshot: mark attempted in session RAM only; never persist secret text.
                    self.ocrCache.markAttempted(id: item.id, fingerprint: item.fingerprint)
                    continue
                }
                pendingBatch.append(OCRBatchUpdate(
                    itemID: item.id,
                    fingerprint: item.fingerprint,
                    occurrence: item.occurrenceToken,
                    text: normalized,
                    status: normalized != nil ? .completedWithText : .verifiedNoText
                ))
                pendingRawTextByID[item.id] = (item.fingerprint, item.occurrenceToken, recognized, normalized)

                let elapsed = ContinuousClock.now - lastFlushTime
                if pendingBatch.count >= 16 || elapsed >= .seconds(3) {
                    await flushBatch()
                }
            }
            await flushBatch()
        }
    }

    // MARK: - Wave 2: Secret Ignore Rules, Transform Chains & Smart Collections

    func testSecretIgnoreRules(sampleText: String) -> [String] {
        currentSecretIgnoreConfiguration().testMatchSummary(for: sampleText)
    }

    func toggleSecretIgnorePreset(_ preset: SecretIgnorePreset, enabled: Bool) {
        updateSettings { settings in
            var current = settings.effectiveEnabledSecretIgnorePresetIDs
            if enabled {
                if !current.contains(preset.rawValue) { current.append(preset.rawValue) }
            } else {
                current.removeAll { $0 == preset.rawValue }
            }
            settings.enabledSecretIgnorePresets = current.isEmpty ? nil : current
        }
    }

    @discardableResult
    func addCustomIgnoreRule(name: String, pattern: String) -> Bool {
        guard let normalized = ContentIgnoreRule.normalize(name: name, pattern: pattern) else {
            status = String(localized: "Enter a non-empty ignore pattern up to 256 bytes.", bundle: L10n.bundle)
            return false
        }
        guard state.settings.effectiveCustomIgnoreRules.count < ContentIgnoreRule.maxRules else {
            status = String(localized: "You can save up to 32 custom privacy ignore rules.", bundle: L10n.bundle)
            return false
        }
        let rule = ContentIgnoreRule(name: normalized.name, pattern: normalized.pattern, isEnabled: true)
        updateSettings { settings in
            var list = settings.effectiveCustomIgnoreRules
            list.append(rule)
            settings.customIgnoreRules = list
        }
        return true
    }

    func toggleCustomIgnoreRule(_ id: UUID, isEnabled: Bool) {
        updateSettings { settings in
            var list = settings.effectiveCustomIgnoreRules
            guard let index = list.firstIndex(where: { $0.id == id }) else { return }
            list[index].isEnabled = isEnabled
            settings.customIgnoreRules = list
        }
    }

    func deleteCustomIgnoreRule(_ id: UUID) {
        updateSettings { settings in
            var list = settings.effectiveCustomIgnoreRules
            list.removeAll { $0.id == id }
            settings.customIgnoreRules = list.isEmpty ? nil : list
        }
    }

    func saveTransformChain(id: UUID = UUID(), name: String, steps: [TextTransform]) {
        let stepIDs = steps.map(\.rawValue)
        perform(
            invalidAnnotationMessage: String(localized: "Enter a valid transform chain name and steps (up to 50 saved chains).", bundle: L10n.bundle),
            { try _ = $0.saveTransformChain(id: id, name: name, stepIDs: stepIDs, now: Date()) },
            success: String(localized: "Transform chain saved.", bundle: L10n.bundle)
        )
    }

    func deleteTransformChain(_ id: UUID) {
        perform(confirmedRemoval: true, { $0.deleteTransformChain(id) },
                success: String(localized: "Transform chain deleted.", bundle: L10n.bundle))
    }

    func saveSmartCollection(id: UUID = UUID(), name: String, query: String) {
        perform(
            invalidAnnotationMessage: String(localized: "Enter a valid collection name and search query (up to 50 saved collections).", bundle: L10n.bundle),
            { try _ = $0.saveSmartCollection(id: id, name: name, query: query, now: Date()) },
            success: String(localized: "Smart Collection saved.", bundle: L10n.bundle)
        )
    }

    func deleteSmartCollection(_ id: UUID) {
        perform(confirmedRemoval: true, { $0.deleteSmartCollection(id) },
                success: String(localized: "Smart Collection deleted.", bundle: L10n.bundle))
    }

    func itemsForSmartCollection(_ id: UUID) -> [ClipboardItem] {
        guard !isLibraryLocked, let orderedIDs = smartCollectionItemIDsByID[id] else { return [] }
        let eligibilityNow = nowProvider()
        let savedIDs = indexCache.savedIDs
        let liveItems = orderedIDs.compactMap { itemID -> ClipboardItem? in
            guard let item = indexCache.itemsByID[itemID],
                  isOrdinarilyEligibleStrict(item, at: eligibilityNow, savedIDs: savedIDs) else {
                return nil
            }
            return item
        }
        if smartCollectionResolvedGeneration == indexCacheGeneration && smartCollectionResolvedOCRRevision == ocrCache.revision {
            return liveItems
        }
        // While an asynchronous refresh is in flight after a state/OCR change, keep already-matching
        // ordinarily eligible items visible (avoiding selection flicker) while immediately filtering
        // out expired queue-only items or items that no longer match live metadata/OCR.
        guard let collection = state.effectiveSmartCollections.first(where: { $0.id == id }) else { return [] }
        let parsed = SearchQuery.parse(collection.query)
        guard !parsed.isEmpty, !parsed.hasImpossibleFilter else { return [] }
        let prepared = SearchEngine.prepare(parsed: parsed)
        let stackNames = indexCache.stackNamesByItemID
        return liveItems.filter { item in
            SearchEngine.rankItem(
                item,
                prepared: prepared,
                itemStacks: stackNames[item.id] ?? [],
                savedIDs: savedIDs,
                hydratedText: nil,
                ocrText: ocrCache.textByID[item.id] ?? item.ocrText
            ) != nil
        }
    }

    /// Recomputes Smart Collection membership IDs and counts deterministically off MainActor using
    /// consistent metadata + recognized OCR indexes (independent of transient full-text search cache
    /// state and never launching background payload decryption scans).
    func refreshSmartCollections() {
        smartCollectionRefreshTask?.cancel()
        smartCollectionRefreshTask = nil
        let workerID = UUID()
        smartCollectionWorkerID = workerID
        let collections = state.effectiveSmartCollections
        guard !isLibraryLocked, !lifecycleSuspended, !shuttingDown, !editsLocked, !collections.isEmpty else {
            smartCollectionResolvedGeneration = -1
            smartCollectionCounts = [:]
            smartCollectionItemIDsByID = [:]
            return
        }
        let validIDs = Set(collections.map(\.id))
        smartCollectionItemIDsByID = smartCollectionItemIDsByID.filter { validIDs.contains($0.key) }
        smartCollectionCounts = smartCollectionCounts.filter { validIDs.contains($0.key) }
        let startCacheGen = indexCacheGeneration
        let startAccessGen = accessGeneration
        let ocrRev = ocrCache.revision
        let smartNow = nowProvider()
        let savedIDs = indexCache.savedIDs
        let itemsSnapshot = indexCache.allSorted.filter { isOrdinarilyEligibleStrict($0, at: smartNow, savedIDs: savedIDs) }
        let stackNames = indexCache.stackNamesByItemID
        let ocrSnapshot = ocrCache.textByID
        let stateOffsets = indexCache.stateOffsetByID
        let lastUserCopy = state.lastUserCopyID

        let computeHook = beforeSmartCollectionComputeForTesting
        smartCollectionRefreshTask = Task { [weak self] in
            defer {
                if let self, self.smartCollectionWorkerID == workerID {
                    self.smartCollectionRefreshTask = nil
                }
            }
            let detached = Task.detached(priority: .utility) { () -> ([UUID: [UUID]], [UUID: Int]) in
                if let computeHook {
                    await computeHook()
                }
                var byID: [UUID: [UUID]] = [:]
                var counts: [UUID: Int] = [:]
                for col in collections {
                    if Task.isCancelled { return ([:], [:]) }
                    let parsed = SearchQuery.parse(col.query)
                    guard !parsed.isEmpty, !parsed.hasImpossibleFilter else {
                        byID[col.id] = []
                        counts[col.id] = 0
                        continue
                    }
                    let matched = SearchEngine.search(
                        parsed: parsed,
                        items: itemsSnapshot,
                        stackNamesByItemID: stackNames,
                        savedIDs: savedIDs,
                        fullTextByID: [:],
                        ocrTextByID: ocrSnapshot,
                        lastUserCopyID: lastUserCopy,
                        originalOffsetsByID: stateOffsets
                    )
                    byID[col.id] = matched.map(\.id)
                    counts[col.id] = matched.count
                }
                return (byID, counts)
            }
            let computed = await withTaskCancellationHandler {
                await detached.value
            } onCancel: {
                detached.cancel()
            }
            guard let self, !Task.isCancelled,
                  self.smartCollectionWorkerID == workerID,
                  !self.isLibraryLocked,
                  self.indexCacheGeneration == startCacheGen,
                  self.accessGeneration == startAccessGen,
                  self.ocrCache.revision == ocrRev else { return }
            self.smartCollectionItemIDsByID = computed.0
            self.smartCollectionCounts = computed.1
            self.smartCollectionResolvedGeneration = startCacheGen
            self.smartCollectionResolvedOCRRevision = ocrRev
            if case .smartCollection = self.libraryScope {
                self.reconcilePaletteSelectionToVisible()
            }
        }
    }

    // MARK: - Wave 3: Ephemeral Drop Shelf, Inbound Stack Drops, Code Block Copy, Auto-Stack Rules & Automation

    /// Drop Shelf requires BOTH committed (`enforcementSettings`) AND active presentation
    /// (`state.settings`) enablement so an uncommitted or rolled-back enable can never open,
    /// stage, copy, or save Drop Shelf entries while a disable takes effect immediately.
    var effectiveDropShelfEnabled: Bool {
        enforcementSettings.effectiveDropShelfEnabled && state.settings.effectiveDropShelfEnabled
    }

    private func reconcileDropShelfEnablement() {
        let shelfEnabledNow = effectiveDropShelfEnabled
        if !shelfEnabledNow {
            if !dropShelf.isEmpty || dropShelf.reservedInFlightCount > 0 || isDropShelfLoading {
                clearDropShelfForLifecycle(hidePanel: true)
            } else if lastDropShelfEnabled {
                onHideDropShelf?()
            }
        }
        lastDropShelfEnabled = shelfEnabledNow
    }

    private func syncDropShelfDragGate() {
        dropShelfBatchLedger.setOccupiedBytes(dropShelf.totalCommittedBytes)
        let authorized = !isLibraryLocked && !lifecycleSuspended && !shuttingDown && !isHardRecovery && effectiveDropShelfEnabled
        let now = nowProvider()
        let retentionDuration = effectiveRetentionDurationForEligibility()
        var deadlines: [UUID: Date?] = [:]
        deadlines.reserveCapacity(dropShelf.entries.count)
        for entry in dropShelf.entries {
            if let itemID = entry.libraryItemID {
                guard let live = indexCache.itemsByID[itemID] ?? state.items.first(where: { $0.id == itemID }),
                      live.occurrenceToken == entry.libraryOccurrence,
                      !(entry.stagedLibraryWasRecent && !live.isRecent),
                      isOrdinarilyEligibleStrict(live, at: now, savedIDs: indexCache.savedIDs) else {
                    continue
                }
                if indexCache.savedIDs.contains(itemID) {
                    deadlines[entry.id] = .some(nil)
                } else {
                    let expiry = retentionDuration.map { live.copiedAt.addingTimeInterval($0) }
                    deadlines[entry.id] = .some(expiry)
                }
            } else {
                deadlines[entry.id] = .some(nil)
            }
        }
        DropShelfDragGate.shared.update(
            authorized: authorized,
            generation: dropShelfGeneration,
            entryDeadlines: deadlines
        )
    }

    private func setDropShelfFeedback(_ message: String?) {
        dropShelfFeedback = message
        if let message { status = message }
    }

    func clearDropShelfFeedback() {
        let existing = dropShelfFeedback
        dropShelfFeedback = nil
        if let existing, status == existing {
            status = ""
        }
    }

    private func setStackDropFeedback(_ message: String) {
        settingStackDropFeedback = true
        defer { settingStackDropFeedback = false }
        stackDropFeedback = message
        status = message
        if let app = NSApp {
            NSAccessibility.post(element: app, notification: .announcementRequested, userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ])
        }
    }

    func clearStackDropFeedback() {
        let existing = stackDropFeedback
        stackDropFeedback = nil
        if let existing, status == existing {
            status = ""
        }
    }

    private func syncDropShelfLoadingState() {
        isDropShelfLoading = !dropShelfLoadTasks.isEmpty || dropShelf.reservedInFlightCount > 0
    }

    private func syncStackDropLoadingState() {
        isStackDropLoading = stackDropInFlight || !stackDropLoadTasks.isEmpty
    }

    func cancelDropShelfLoads() {
        for requests in dropShelfPendingRequests.values {
            for req in requests { req.cancel() }
        }
        dropShelfPendingRequests.removeAll()
        for task in dropShelfLoadTasks.values { task.cancel() }
        dropShelfLoadTasks.removeAll()
        // Immediately release in-flight reservations on `@MainActor` so a stalled provider
        // never leaks Drop Shelf slot or 64 MiB byte budget after cancellation.
        dropShelf.clearReservations()
        syncDropShelfLoadingState()
    }

    func cancelStackDropLoads(explicitUserAction: Bool = true) {
        if explicitUserAction {
            for id in stackDropLoadTasks.keys {
                explicitStackDropCancelIDs.insert(id)
            }
        } else {
            explicitStackDropCancelIDs.removeAll()
        }
        for requests in stackDropPendingRequests.values {
            for req in requests { req.cancel() }
        }
        stackDropPendingRequests.removeAll()
        for task in stackDropLoadTasks.values {
            task.cancel()
        }
        syncStackDropLoadingState()
    }

    func waitForDropShelfLoads() async {
        while true {
            let pending = Array(settlingDropShelfTasks.values) + Array(stackDropLoadTasks.values)
            guard !pending.isEmpty else { break }
            for task in pending { await task.value }
        }
    }

    /// Temporarily halts Drop Shelf loads, hides the panel, and revokes drag delivery during
    /// shutdown preparation without discarding staged entries until termination is confirmed
    /// (preserving staged external entries if the user cancels quit on an unpersisted opt-out warning).
    private func suspendDropShelfForShutdown() {
        cancelDropShelfLoads()
        syncDropShelfDragGate()
        onHideDropShelf?()
    }

    func clearDropShelfForLifecycle(hidePanel: Bool = false) {
        cancelDropShelfLoads()
        dropShelf.clearAll()
        dropShelfFeedback = nil
        stackDropFeedback = nil
        dropShelfGeneration &+= 1
        syncDropShelfDragGate()
        if hidePanel { onHideDropShelf?() }
    }

    func showDropShelf() {
        guard !isLibraryLocked, !isHardRecovery, !lifecycleSuspended, !shuttingDown,
              effectiveDropShelfEnabled else { return }
        recordUserActivity()
        onShowDropShelf?()
    }

    func clearDropShelf() {
        guard !isLibraryLocked, !dropShelfSaving else { return }
        recordUserActivity()
        cancelDropShelfLoads()
        dropShelf.clearAll()
        dropShelfGeneration &+= 1
        syncDropShelfDragGate()
        setDropShelfFeedback(String(localized: "Drop Shelf cleared.", bundle: L10n.bundle))
    }

    func removeDropShelfEntry(_ id: UUID) {
        guard !isLibraryLocked, !dropShelfSaving else { return }
        recordUserActivity()
        dropShelf.remove(id: id)
        dropShelfGeneration &+= 1
        syncDropShelfDragGate()
    }

    func moveDropShelfEntry(fromID: UUID, toID: UUID) {
        guard !isLibraryLocked, !dropShelfSaving else { return }
        recordUserActivity()
        dropShelf.move(fromID: fromID, toID: toID)
        dropShelfGeneration &+= 1
        syncDropShelfDragGate()
    }

    func moveDropShelfEntry(_ id: UUID, by offset: Int) {
        guard !isLibraryLocked, !dropShelfSaving, offset != 0 else { return }
        guard let fromIdx = dropShelf.entries.firstIndex(where: { $0.id == id }) else { return }
        let toIdx = fromIdx + offset
        guard dropShelf.entries.indices.contains(toIdx) else { return }
        let targetID = dropShelf.entries[toIdx].id
        moveDropShelfEntry(fromID: id, toID: targetID)
    }

    func stageLibraryItemsToDropShelf(_ itemIDs: [UUID]) {
        guard !editsLocked, !lifecycleSuspended, !shuttingDown, !dropShelfSaving,
              effectiveDropShelfEnabled else { return }
        recordUserActivity()
        var added = 0
        var alreadyStaged = false
        var hitLimit = false
        let eligibilityNow = nowProvider()
        for id in itemIDs {
            guard let live = indexCache.itemsByID[id] ?? state.items.first(where: { $0.id == id }),
                  isOrdinarilyEligibleStrict(live, at: eligibilityNow, savedIDs: indexCache.savedIDs) else { continue }
            do {
                let beforeCount = dropShelf.entries.count
                _ = try dropShelf.appendLibraryReference(item: live)
                if dropShelf.entries.count > beforeCount {
                    added += 1
                } else {
                    alreadyStaged = true
                }
            } catch DropShelfError.shelfFull {
                hitLimit = true
                break
            } catch {
                continue
            }
        }
        if added > 0 {
            dropShelfGeneration &+= 1
            syncDropShelfDragGate()
            onShowDropShelf?()
            setDropShelfFeedback(
                hitLimit
                    ? String(localized: "Staged items to Drop Shelf (32-item shelf limit reached).", bundle: L10n.bundle)
                    : String(localized: "Added to Drop Shelf (RAM only).", bundle: L10n.bundle)
            )
        } else if hitLimit {
            setDropShelfFeedback(String(localized: "Drop Shelf is full (32 items max).", bundle: L10n.bundle))
        } else if alreadyStaged {
            onShowDropShelf?()
        }
    }

    /// Test-only direct external staging seam (production drops go through `handleDropShelfProviders`).
    @discardableResult
    func stageExternalPayloadToDropShelf(_ payload: ClipPayload, serializedByteCount: Int, title: String? = nil, reservationToken: UUID? = nil) -> Bool {
        precondition(fixtureMode, "Direct external staging is for synthetic tests; production uses handleDropShelfProviders")
        guard !editsLocked, !lifecycleSuspended, !shuttingDown, !dropShelfSaving,
              effectiveDropShelfEnabled else {
            if let token = reservationToken { dropShelf.releaseReservation(token) }
            return false
        }
        let effectiveMax = DropShelfState.effectiveMaxEntryBytes(captureByteLimit: enforcementSettings.captureByteLimit)
        let admitted = CapturePolicy().admitDroppedPayload(
            rawRepresentations: payload.representations,
            fileReferences: payload.fileReferences,
            byteLimit: effectiveMax,
            secretIgnore: currentSecretIgnoreConfiguration()
        )
        let normalizedPayload: ClipPayload
        let admittedBytes: Int
        switch admitted {
        case .admitted(let p, let bytes, _):
            normalizedPayload = p
            admittedBytes = max(bytes, serializedByteCount)
        case .secretMatched:
            if let token = reservationToken { dropShelf.releaseReservation(token) }
            setDropShelfFeedback(String(localized: "Dropped item matched a privacy rule and was not staged.", bundle: L10n.bundle))
            return false
        case .oversized:
            if let token = reservationToken { dropShelf.releaseReservation(token) }
            setDropShelfFeedback(String(localized: "Dropped item exceeds the capture size limit.", bundle: L10n.bundle))
            return false
        case .unsupported:
            if let token = reservationToken { dropShelf.releaseReservation(token) }
            setDropShelfFeedback(String(localized: "Dropped item format is not supported on the Drop Shelf.", bundle: L10n.bundle))
            return false
        }
        do {
            _ = try dropShelf.appendExternal(
                payload: normalizedPayload,
                serializedByteCount: admittedBytes,
                captureByteLimit: enforcementSettings.captureByteLimit,
                title: title,
                reservationToken: reservationToken
            )
            dropShelfGeneration &+= 1
            syncDropShelfDragGate()
            return true
        } catch DropShelfError.shelfFull {
            if let token = reservationToken { dropShelf.releaseReservation(token) }
            setDropShelfFeedback(String(localized: "Drop Shelf is full (32 items max).", bundle: L10n.bundle))
            return false
        } catch DropShelfError.entryTooLarge {
            if let token = reservationToken { dropShelf.releaseReservation(token) }
            setDropShelfFeedback(String(localized: "Dropped item exceeds the capture size limit.", bundle: L10n.bundle))
            return false
        } catch DropShelfError.totalBudgetExceeded {
            if let token = reservationToken { dropShelf.releaseReservation(token) }
            setDropShelfFeedback(String(localized: "Drop Shelf exceeds the 64 MiB memory budget.", bundle: L10n.bundle))
            return false
        } catch {
            if let token = reservationToken { dropShelf.releaseReservation(token) }
            return false
        }
    }

    @discardableResult
    func handleDropShelfRowProviders(_ providers: [NSItemProvider], targetEntryID: UUID) -> Bool {
        guard !editsLocked, !lifecycleSuspended, !shuttingDown, !dropShelfSaving,
              effectiveDropShelfEnabled, !providers.isEmpty else { return false }
        if providers.count == 1,
           providers[0].hasItemConformingToTypeIdentifier(DropShelfReorderPayload.contentType.identifier) {
            recordUserActivity()
            // Start loading the reorder payload synchronously BEFORE `.onDrop` returns.
            let syncReq = ExternalDropPayloadLoader.beginLoading(
                provider: providers[0],
                maxRawEntryBytes: DropShelfReorderPayload.maxEncodedBytes,
                batchLedger: dropShelfBatchLedger
            )
            guard syncReq.startedProviderWork else { return false }
            let startAccessGen = accessGeneration
            let startSuspGen = suspensionGeneration
            let taskID = UUID()
            dropShelfPendingRequests[taskID] = [syncReq]
            let task = Task { @MainActor [weak self] in
                defer {
                    self?.dropShelfPendingRequests.removeValue(forKey: taskID)?.forEach { $0.cancel() }
                    self?.dropShelfLoadTasks.removeValue(forKey: taskID)
                    self?.settlingDropShelfTasks.removeValue(forKey: taskID)
                    self?.syncDropShelfLoadingState()
                }
                let loaded = await ExternalDropPayloadLoader.finishLoading(
                    syncReq,
                    captureByteLimit: 1,
                    maxAllowedBudgetBytes: 0,
                    secretIgnore: .disabled
                )
                guard let self, !Task.isCancelled,
                      !self.editsLocked, !self.lifecycleSuspended, !self.shuttingDown, !self.dropShelfSaving,
                      self.accessGeneration == startAccessGen,
                      self.suspensionGeneration == startSuspGen,
                      self.effectiveDropShelfEnabled else { return }
                if case .shelfReorder(let reorder) = loaded.kind,
                   reorder.isCurrentProcess,
                   reorder.shelfGeneration == self.dropShelfGeneration {
                    self.moveDropShelfEntry(fromID: reorder.entryID, toID: targetEntryID)
                }
            }
            dropShelfLoadTasks[taskID] = task
            settlingDropShelfTasks[taskID] = task
            syncDropShelfLoadingState()
            return true
        }
        return handleDropShelfProviders(providers)
    }

    @discardableResult
    func handleDropShelfProviders(_ providers: [NSItemProvider]) -> Bool {
        guard !editsLocked, !lifecycleSuspended, !shuttingDown, !dropShelfSaving,
              effectiveDropShelfEnabled, !providers.isEmpty else { return false }
        // Dropping a shelf reorder drag onto empty shelf space is a harmless no-op, not a "shelf full" error.
        if providers.count == 1,
           providers[0].hasItemConformingToTypeIdentifier(DropShelfReorderPayload.contentType.identifier) {
            return false
        }
        recordUserActivity()
        let availableSlots = dropShelf.remainingEntrySlots
        guard availableSlots > 0 else {
            setDropShelfFeedback(String(localized: "Drop Shelf is full (32 items max).", bundle: L10n.bundle))
            return false
        }
        let truncatedByCount = providers.count > availableSlots
        let countToReserve = min(providers.count, availableSlots)
        let capturedProviders = Array(providers.prefix(countToReserve))

        // Synchronously initiate all provider requests BEFORE `.onDrop` returns (Apple SwiftUI lifetime
        // contract) while rejecting synchronously-blocked/unsupported-only batches with `false`.
        let initialCaptureLimit = enforcementSettings.captureByteLimit
        let initialMaxSingle = DropShelfState.effectiveMaxEntryBytes(captureByteLimit: initialCaptureLimit)
        dropShelfBatchLedger.setOccupiedBytes(dropShelf.totalCommittedBytes)
        let initialRawCap = min(initialMaxSingle, dropShelf.remainingByteBudget)
        let syncRequests = capturedProviders.map {
            ExternalDropPayloadLoader.beginLoading(
                provider: $0,
                maxRawEntryBytes: initialRawCap,
                batchLedger: dropShelfBatchLedger
            )
        }
        if !syncRequests.contains(where: \.startedProviderWork) {
            var sawSecret = false
            var sawTooLarge = false
            for req in syncRequests {
                if case .immediate(let drop) = req.kind {
                    if case .rejectedSecret = drop.kind { sawSecret = true }
                    if case .rejectedTooLarge = drop.kind { sawTooLarge = true }
                }
            }
            if sawSecret {
                setDropShelfFeedback(String(localized: "Dropped item matched a privacy rule and was not staged.", bundle: L10n.bundle))
            } else if sawTooLarge {
                setDropShelfFeedback(String(localized: "One or more dropped items exceeded the size or 64 MiB shelf limit.", bundle: L10n.bundle))
            } else {
                setDropShelfFeedback(String(localized: "Dropped item format is not supported on the Drop Shelf.", bundle: L10n.bundle))
            }
            return false
        }

        let token: UUID
        do {
            token = try dropShelf.reserve(entryCount: countToReserve, estimatedBytes: 0)
        } catch {
            for req in syncRequests { req.cancel() }
            setDropShelfFeedback(String(localized: "Drop Shelf is full or exceeds its 64 MiB memory budget.", bundle: L10n.bundle))
            return false
        }
        let startAccessGen = accessGeneration
        let startSuspGen = suspensionGeneration
        let initialSecretConfig = currentSecretIgnoreConfiguration()
        let taskID = UUID()
        dropShelfPendingRequests[taskID] = syncRequests
        let task = Task { @MainActor [weak self] in
            guard let self else {
                for req in syncRequests { req.cancel() }
                return
            }
            var completedOwnReservation = false
            defer {
                for req in syncRequests { req.cancel() }
                self.dropShelfPendingRequests.removeValue(forKey: taskID)
                if !completedOwnReservation {
                    self.dropShelf.consumeReservation(token)
                }
                self.dropShelfLoadTasks.removeValue(forKey: taskID)
                self.settlingDropShelfTasks.removeValue(forKey: taskID)
                self.syncDropShelfLoadingState()
            }
            var stagedAny = false
            var rejectedSecret = false
            var rejectedLarge = false
            var rejectedFull = false
            var rejectedUnsupported = false

            providerLoop: for (index, syncReq) in syncRequests.enumerated() {
                guard !Task.isCancelled,
                      self.dropShelf.hasReservation(token),
                      !self.editsLocked, !self.lifecycleSuspended, !self.shuttingDown, !self.dropShelfSaving,
                      self.accessGeneration == startAccessGen,
                      self.suspensionGeneration == startSuspGen,
                      self.effectiveDropShelfEnabled else { break providerLoop }

                let remainingSlots = syncRequests.count - index
                let captureLimit = self.enforcementSettings.captureByteLimit
                let maxSingle = DropShelfState.effectiveMaxEntryBytes(captureByteLimit: captureLimit)
                let byteAllowance = min(maxSingle, self.dropShelf.remainingByteBudget)
                do {
                    try self.dropShelf.updateReservation(token, entryCount: remainingSlots, bytes: byteAllowance)
                } catch {
                    break providerLoop
                }

                let secretConfigAtStart = self.currentSecretIgnoreConfiguration()
                let loaded = await ExternalDropPayloadLoader.finishLoading(
                    syncReq,
                    captureByteLimit: captureLimit,
                    maxAllowedBudgetBytes: byteAllowance,
                    secretIgnore: secretConfigAtStart
                )

                guard !Task.isCancelled,
                      self.dropShelf.hasReservation(token),
                      !self.editsLocked, !self.lifecycleSuspended, !self.shuttingDown, !self.dropShelfSaving,
                      self.accessGeneration == startAccessGen,
                      self.suspensionGeneration == startSuspGen,
                      self.effectiveDropShelfEnabled else { break providerLoop }

                let nextRemainingSlots = remainingSlots - 1
                switch loaded.kind {
                case .internalLibraryItem(let itemID, let expectedOccurrence):
                    try? self.dropShelf.updateReservation(token, entryCount: nextRemainingSlots, bytes: 0)
                    guard let expectedOccurrence,
                          let live = self.indexCache.itemsByID[itemID] ?? self.state.items.first(where: { $0.id == itemID }),
                          live.occurrenceToken == expectedOccurrence,
                          self.isOrdinarilyEligibleStrict(live) else {
                        rejectedUnsupported = true
                        continue providerLoop
                    }
                    do {
                        let beforeCount = self.dropShelf.entries.count
                        _ = try self.dropShelf.appendLibraryReference(item: live)
                        if self.dropShelf.entries.count > beforeCount {
                            stagedAny = true
                            self.dropShelfGeneration &+= 1
                            self.syncDropShelfDragGate()
                        }
                    } catch DropShelfError.shelfFull {
                        rejectedFull = true
                    } catch {
                        rejectedUnsupported = true
                    }

                case .external(let payload, let bytes, let title, let companionTexts, let ledgerHold):
                    // `ledgerHold` keeps the normalized serialized bytes charged against
                    // `dropShelfBatchLedger` across all async secret rechecks until committed or dropped!
                    // Enforce BOTH the batch-start Secret Ignore Policy (so disabling a rule while
                    // provider 1 is stalled cannot let provider 2 bypass it) AND the live policy,
                    // including any mixed-provider textual companions!
                    var verifiedRev = secretConfigAtStart.revision
                    var rescans = 0
                    var finalAdmitted = true
                    if initialSecretConfig.isActive && initialSecretConfig.revision != secretConfigAtStart.revision {
                        let recheckLimit = min(DropShelfState.effectiveMaxEntryBytes(captureByteLimit: self.enforcementSettings.captureByteLimit), byteAllowance)
                        let initialCheck = await Task.detached {
                            CapturePolicy().admitDroppedPayload(
                                rawRepresentations: payload.representations,
                                fileReferences: payload.fileReferences,
                                additionalCompanionTexts: companionTexts,
                                byteLimit: recheckLimit,
                                secretIgnore: initialSecretConfig
                            )
                        }.value
                        guard !Task.isCancelled,
                              self.dropShelf.hasReservation(token),
                              !self.editsLocked, !self.lifecycleSuspended, !self.shuttingDown, !self.dropShelfSaving,
                              self.accessGeneration == startAccessGen,
                              self.suspensionGeneration == startSuspGen,
                              self.effectiveDropShelfEnabled else { break providerLoop }
                        switch initialCheck {
                        case .admitted: break
                        case .secretMatched:
                            rejectedSecret = true
                            finalAdmitted = false
                        case .oversized:
                            rejectedLarge = true
                            finalAdmitted = false
                        case .unsupported:
                            rejectedUnsupported = true
                            finalAdmitted = false
                        }
                    }
                    while finalAdmitted && self.currentSecretIgnoreConfiguration().revision != verifiedRev {
                        guard rescans < 2 else {
                            rejectedSecret = true
                            finalAdmitted = false
                            break
                        }
                        rescans += 1
                        let latestSecret = self.currentSecretIgnoreConfiguration()
                        verifiedRev = latestSecret.revision
                        let recheckLimit = min(DropShelfState.effectiveMaxEntryBytes(captureByteLimit: self.enforcementSettings.captureByteLimit), byteAllowance)
                        let rechecked = await Task.detached {
                            CapturePolicy().admitDroppedPayload(
                                rawRepresentations: payload.representations,
                                fileReferences: payload.fileReferences,
                                additionalCompanionTexts: companionTexts,
                                byteLimit: recheckLimit,
                                secretIgnore: latestSecret
                            )
                        }.value
                        guard !Task.isCancelled,
                              self.dropShelf.hasReservation(token),
                              !self.editsLocked, !self.lifecycleSuspended, !self.shuttingDown, !self.dropShelfSaving,
                              self.accessGeneration == startAccessGen,
                              self.suspensionGeneration == startSuspGen,
                              self.effectiveDropShelfEnabled else { break providerLoop }
                        switch rechecked {
                        case .admitted: break
                        case .secretMatched:
                            rejectedSecret = true
                            finalAdmitted = false
                        case .oversized:
                            rejectedLarge = true
                            finalAdmitted = false
                        case .unsupported:
                            rejectedUnsupported = true
                            finalAdmitted = false
                        }
                        if !finalAdmitted { break }
                    }
                    // Release the companion-text portion of `ledgerHold` atomically once async
                    // privacy rechecks finish, before committing `bytes` into shelf occupancy.
                    self.dropShelfBatchLedger.shrinkHold(ledgerHold, to: bytes)
                    try? self.dropShelf.updateReservation(token, entryCount: nextRemainingSlots, bytes: 0)
                    guard finalAdmitted, self.currentSecretIgnoreConfiguration().revision == verifiedRev else {
                        if finalAdmitted { rejectedSecret = true }
                        continue providerLoop
                    }
                    do {
                        _ = try self.dropShelf.appendExternal(
                            payload: payload,
                            serializedByteCount: bytes,
                            captureByteLimit: self.enforcementSettings.captureByteLimit,
                            title: title
                        )
                        self.dropShelfBatchLedger.commitHold(ledgerHold, newCommittedTotal: self.dropShelf.totalCommittedBytes)
                        stagedAny = true
                        self.dropShelfGeneration &+= 1
                        self.syncDropShelfDragGate()
                    } catch DropShelfError.shelfFull {
                        rejectedFull = true
                    } catch DropShelfError.entryTooLarge, DropShelfError.totalBudgetExceeded {
                        rejectedLarge = true
                    } catch {
                        rejectedUnsupported = true
                    }

                case .rejectedSecret:
                    try? self.dropShelf.updateReservation(token, entryCount: nextRemainingSlots, bytes: 0)
                    rejectedSecret = true

                case .rejectedTooLarge:
                    try? self.dropShelf.updateReservation(token, entryCount: nextRemainingSlots, bytes: 0)
                    rejectedLarge = true

                case .rejectedUnsupported:
                    try? self.dropShelf.updateReservation(token, entryCount: nextRemainingSlots, bytes: 0)
                    rejectedUnsupported = true

                case .shelfReorder:
                    try? self.dropShelf.updateReservation(token, entryCount: nextRemainingSlots, bytes: 0)
                }
            }

            let stillAuthorized = self.dropShelf.consumeReservation(token)
            completedOwnReservation = true
            guard stillAuthorized,
                  !Task.isCancelled,
                  !self.editsLocked, !self.lifecycleSuspended, !self.shuttingDown,
                  self.accessGeneration == startAccessGen,
                  self.suspensionGeneration == startSuspGen else { return }

            if rejectedSecret {
                self.setDropShelfFeedback(
                    stagedAny
                        ? String(localized: "Some dropped items matched a privacy rule and were not staged.", bundle: L10n.bundle)
                        : String(localized: "Dropped item matched a privacy rule and was not staged.", bundle: L10n.bundle)
                )
            } else if truncatedByCount || rejectedFull {
                self.setDropShelfFeedback(String(localized: "Drop Shelf is full (32 items max).", bundle: L10n.bundle))
            } else if rejectedLarge {
                self.setDropShelfFeedback(String(localized: "One or more dropped items exceeded the size or 64 MiB shelf limit.", bundle: L10n.bundle))
            } else if rejectedUnsupported {
                self.setDropShelfFeedback(
                    stagedAny
                        ? String(localized: "Staged supported items; unsupported items were skipped.", bundle: L10n.bundle)
                        : String(localized: "Dropped item format is not supported on the Drop Shelf.", bundle: L10n.bundle)
                )
            } else if stagedAny {
                self.setDropShelfFeedback(String(localized: "Staged on Drop Shelf (RAM only).", bundle: L10n.bundle))
            }
        }
        dropShelfLoadTasks[taskID] = task
        settlingDropShelfTasks[taskID] = task
        syncDropShelfLoadingState()
        return true
    }

    func copyDropShelfEntry(_ entryID: UUID) {
        guard !editsLocked, !lifecycleSuspended, !shuttingDown, effectiveDropShelfEnabled,
              let entry = dropShelf.entries.first(where: { $0.id == entryID }) else { return }
        recordUserActivity()
        switch entry.source {
        case .libraryItem(let itemID, let occurrence, _, _, _, _, _):
            guard let live = indexCache.itemsByID[itemID] ?? state.items.first(where: { $0.id == itemID }),
                  live.occurrenceToken == occurrence,
                  !(entry.stagedLibraryWasRecent && !live.isRecent),
                  isOrdinarilyEligibleStrict(live) else {
                dropShelf.remove(id: entryID)
                dropShelfGeneration &+= 1
                syncDropShelfDragGate()
                setDropShelfFeedback(String(localized: "That library clip is no longer available.", bundle: L10n.bundle))
                return
            }
            useItem(
                itemID,
                paste: false,
                plainText: nil,
                transform: nil,
                requireSelectionMatch: false,
                dismissPalette: false,
                requireOrdinarilyEligible: true,
                shelfAuthorization: { [weak self] in
                    guard let self else { return false }
                    guard self.effectiveDropShelfEnabled,
                          self.dropShelf.entries.contains(where: {
                              $0.id == entryID && $0.libraryOccurrence == occurrence
                          }),
                    let live = self.indexCache.itemsByID[itemID] ?? self.state.items.first(where: { $0.id == itemID }),
                    live.occurrenceToken == occurrence,
                    !(entry.stagedLibraryWasRecent && !live.isRecent),
                    self.isOrdinarilyEligibleStrict(live) else {
                        return false
                    }
                    return true
                }
            )
        case .external(let payload, _, _, _, _):
            cancelPendingClipboardAction()
            let token = claimClipboard()
            let explicitCancelGen = explicitClipboardCancellationGeneration
            let startAccessGen = accessGeneration
            let startSuspGen = suspensionGeneration
            runContentOperation(kind: .clipboard) { [self] operation in
                guard let validated = try? await detachedContent({ PasteboardService.ValidatedOutboundPayload(payload: payload) }) else {
                    if contentOperationIsCurrent(operation) {
                        setDropShelfFeedback(String(localized: "Could not copy item from Drop Shelf.", bundle: L10n.bundle))
                    }
                    return
                }
                guard contentOperationIsCurrent(operation),
                      ownsClipboard(token),
                      explicitClipboardCancellationGeneration == explicitCancelGen,
                      accessGeneration == startAccessGen,
                      suspensionGeneration == startSuspGen,
                      !editsLocked, !lifecycleSuspended, !shuttingDown, effectiveDropShelfEnabled,
                      dropShelf.entries.contains(where: { $0.id == entryID }) else { return }
                guard pasteboardService.write(validated) else {
                    setDropShelfFeedback(String(localized: "Could not copy item from Drop Shelf.", bundle: L10n.bundle))
                    return
                }
                onFeedback?(.copied)
                setDropShelfFeedback(String(localized: "Copied item from Drop Shelf.", bundle: L10n.bundle))
            }
        }
    }

    func saveDropShelf(intoStackID: UUID?, newStackName: String? = nil) {
        guard !editsLocked, !lifecycleSuspended, !shuttingDown, effectiveDropShelfEnabled,
              !dropShelf.isEmpty, !dropShelfSaving, !isDropShelfLoading, let repository else { return }
        let trimmedNewStackName = newStackName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if newStackName != nil && (trimmedNewStackName?.isEmpty ?? true) { return }
        recordUserActivity()
        let snapshotEntries = dropShelf.entries
        let libraryChecks: [(id: UUID, occurrence: ItemOccurrence, requireRecent: Bool)] = snapshotEntries.compactMap { entry in
            guard case let .libraryItem(itemID, occurrence, _, _, _, _, stagedWasRecent) = entry.source else { return nil }
            return (itemID, occurrence, stagedWasRecent)
        }
        func libraryEntriesStrictlyEligible() -> Bool {
            let checkNow = nowProvider()
            let saved = indexCache.savedIDs
            for check in libraryChecks {
                guard let live = indexCache.itemsByID[check.id] ?? state.items.first(where: { $0.id == check.id }),
                      live.occurrenceToken == check.occurrence,
                      !(check.requireRecent && !live.isRecent),
                      isOrdinarilyEligibleStrict(live, at: checkNow, savedIDs: saved) else {
                    return false
                }
            }
            return true
        }
        guard libraryEntriesStrictlyEligible() else {
            let purgeNow = nowProvider()
            let purged = dropShelf.purgeLibraryItems(
                liveItemsByID: indexCache.itemsByID,
                isEligible: { [self] item in isOrdinarilyEligibleStrict(item, at: purgeNow, savedIDs: indexCache.savedIDs) }
            )
            if purged > 0 { dropShelfGeneration &+= 1 }
            syncDropShelfDragGate()
            setDropShelfFeedback(String(localized: "Some staged items are no longer available.", bundle: L10n.bundle))
            return
        }
        let savedEntryIDs = Set(snapshotEntries.map(\.id))
        let dropSource = SourceApplication(bundleIdentifier: "org.madeordinary.winnel", name: "Drop Shelf", confidence: .established)
        let inputs: [ExplicitBatchInput] = snapshotEntries.map { entry in
            switch entry.source {
            case .external(let payload, _, _, _, _):
                return .external(payload: payload, source: dropSource)
            case .libraryItem(_, let occurrence, _, _, _, _, let stagedWasRecent):
                return .libraryOccurrence(occurrence, requireRecent: stagedWasRecent)
            }
        }
        let ids = queue?.retainedIDs ?? []
        let startAccessGen = accessGeneration
        let startSuspGen = suspensionGeneration
        let startMutGen = mutationAuthorizationGeneration
        let boundSecretConfig = currentSecretIgnoreConfiguration()
        let startSecretRev = boundSecretConfig.revision
        dropShelfSaving = true
        trackMutationTask { [weak self] in
            guard let self else { return }
            defer { self.dropShelfSaving = false }
            do {
                let (snapshot, _) = try await repository.insertExplicitBatch(
                    inputs,
                    intoStackID: intoStackID,
                    newStackName: trimmedNewStackName,
                    now: nil,
                    sessionIDs: ids,
                    additionalSecretIgnore: boundSecretConfig,
                    isStillAuthorized: { [weak self] in
                        await MainActor.run {
                            guard let self else { return false }
                            let currentIDs = Set(self.dropShelf.entries.map(\.id))
                            let checkNow = self.nowProvider()
                            let saved = self.indexCache.savedIDs
                            let libValid = libraryChecks.allSatisfy { check in
                                guard let live = self.indexCache.itemsByID[check.id] ?? self.state.items.first(where: { $0.id == check.id }),
                                      live.occurrenceToken == check.occurrence,
                                      !(check.requireRecent && !live.isRecent),
                                      self.isOrdinarilyEligibleStrict(live, at: checkNow, savedIDs: saved) else {
                                    return false
                                }
                                return true
                            }
                            return !self.editsLocked
                                && !self.lifecycleSuspended
                                && !self.shuttingDown
                                && self.effectiveDropShelfEnabled
                                && self.accessGeneration == startAccessGen
                                && self.suspensionGeneration == startSuspGen
                                && self.mutationAuthorizationGeneration == startMutGen
                                && self.currentSecretIgnoreConfiguration().revision == startSecretRev
                                && savedEntryIDs.isSubset(of: currentIDs)
                                && libValid
                        }
                    }
                )
                // Always clear committed shelf entries once the manifest commit succeeded — even when
                // post-commit garbage collection emits a warning or concurrent activity bumped the
                // shelf generation — so a subsequent retry can never duplicate committed items.
                for id in savedEntryIDs { self.dropShelf.remove(id: id) }
                self.dropShelfGeneration &+= 1
                self.syncDropShelfDragGate()
                self.apply(snapshot)
                if !snapshot.warning {
                    self.setDropShelfFeedback(
                        (intoStackID != nil || trimmedNewStackName != nil)
                            ? String(localized: "Saved Drop Shelf items to stack.", bundle: L10n.bundle)
                            : String(localized: "Saved Drop Shelf items to history.", bundle: L10n.bundle)
                    )
                }
            } catch DropShelfError.secretMatched {
                self.setDropShelfFeedback(String(localized: "A Drop Shelf item matched a privacy rule. Shelf items were retained.", bundle: L10n.bundle))
            } catch DropShelfError.invalidLibraryReference, LibraryError.missingItem {
                self.setDropShelfFeedback(String(localized: "A staged library clip changed or expired. Remove it or retry.", bundle: L10n.bundle))
            } catch LibraryError.captureTooLarge {
                self.setDropShelfFeedback(String(localized: "A Drop Shelf item exceeds your current capture size limit. Shelf items were retained.", bundle: L10n.bundle))
            } catch DropShelfError.emptyEntry {
                self.setDropShelfFeedback(String(localized: "A Drop Shelf item is empty or unsupported. Shelf items were retained.", bundle: L10n.bundle))
            } catch LibraryError.missingStack {
                self.setDropShelfFeedback(String(localized: "That saved stack is no longer available. Shelf items were retained.", bundle: L10n.bundle))
            } catch LibraryError.invalidAnnotation {
                self.setDropShelfFeedback(
                    trimmedNewStackName != nil
                        ? String(localized: "Could not create a new stack for Drop Shelf items.", bundle: L10n.bundle)
                        : String(localized: "Could not save one or more Drop Shelf items to history.", bundle: L10n.bundle)
                )
            } catch VaultError.storageLimit, LibraryError.savedStorageFull, LibraryError.manifestTooLarge {
                // Retain the shelf intact when storage or history capacity is insufficient so the user can free space!
                self.setDropShelfFeedback(String(localized: "Not enough storage or history capacity to save Drop Shelf. Staged items were kept on the shelf.", bundle: L10n.bundle))
            } catch let transition as RepositoryTransitionError {
                self.apply(transition.snapshot)
                if let shelfErr = transition.cause as? DropShelfError {
                    switch shelfErr {
                    case .invalidLibraryReference:
                        self.setDropShelfFeedback(String(localized: "A staged library clip changed or expired. Remove it or retry.", bundle: L10n.bundle))
                    case .secretMatched:
                        self.setDropShelfFeedback(String(localized: "A Drop Shelf item matched a privacy rule. Shelf items were retained.", bundle: L10n.bundle))
                    default:
                        self.setDropShelfFeedback(String(localized: "A Drop Shelf item is empty or unsupported. Shelf items were retained.", bundle: L10n.bundle))
                    }
                } else if !(transition.cause is CancellationError) {
                    self.fail(transition.cause, incompleteOperation: transition.incompleteOperation)
                }
            } catch is CancellationError {
                if !self.editsLocked && !self.lifecycleSuspended && !self.shuttingDown {
                    self.setDropShelfFeedback(String(localized: "Drop Shelf or privacy rules changed before saving. Review the shelf and try again.", bundle: L10n.bundle))
                }
                return
            } catch {
                self.fail(error)
            }
        }
    }

    func saveDropShelfToNewStack(named rawName: String) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        saveDropShelf(intoStackID: nil, newStackName: trimmed)
    }

    /// Handles inbound external, library-clip, or Drop Shelf row drags directly onto a Saved Stack
    /// through the exact same validated all-or-nothing `insertExplicitBatch` repository transaction.
    /// Initiates all provider loads synchronously BEFORE `.onDrop` returns and returns `false` on
    /// synchronous refusals.
    @discardableResult
    func handleStackDropProviders(_ providers: [NSItemProvider], intoStackID stackID: UUID) -> Bool {
        guard !editsLocked, !lifecycleSuspended, !shuttingDown,
              !providers.isEmpty, state.stacks.contains(where: { $0.id == stackID }) else { return false }
        guard !stackDropInFlight else {
            setStackDropFeedback(String(localized: "Another stack drop is already in progress. Try again in a moment.", bundle: L10n.bundle))
            return false
        }
        recordUserActivity()
        guard providers.count <= DropShelfState.maxEntries else {
            setStackDropFeedback(String(localized: "Dropped batch exceeds the 32-item limit and was not saved.", bundle: L10n.bundle))
            return false
        }
        // All-or-nothing preflight: reject blocked privacy markers BEFORE starting any provider loads.
        if providers.contains(where: { $0.registeredTypeIdentifiers.contains(where: { CapturePolicy.blockedMarkers.contains($0) }) }) {
            setStackDropFeedback(String(localized: "Dropped item matched a privacy rule and was not saved.", bundle: L10n.bundle))
            return false
        }
        let initialCaptureLimit = enforcementSettings.captureByteLimit
        let initialMaxSingle = DropShelfState.effectiveMaxEntryBytes(captureByteLimit: initialCaptureLimit)
        let stackBatchLedger = BatchRAMByteLedger(maxBytes: DropShelfState.maxTotalSerializedBytes)
        lastStackDropBatchLedgerForTesting = stackBatchLedger
        let syncRequests = providers.map {
            ExternalDropPayloadLoader.beginLoading(
                provider: $0,
                maxRawEntryBytes: initialMaxSingle,
                batchLedger: stackBatchLedger
            )
        }
        // All-or-nothing synchronous refusal if any provider immediately rejected before loading.
        for req in syncRequests {
            if case .immediate(let drop) = req.kind {
                for r in syncRequests { r.cancel() }
                switch drop.kind {
                case .rejectedSecret:
                    setStackDropFeedback(String(localized: "Dropped item matched a privacy rule and was not saved.", bundle: L10n.bundle))
                case .rejectedTooLarge:
                    setStackDropFeedback(String(localized: "Dropped item exceeds the capture size or 64 MiB batch limit and was not saved.", bundle: L10n.bundle))
                default:
                    setStackDropFeedback(String(localized: "One or more dropped items are unsupported and the batch was not saved.", bundle: L10n.bundle))
                }
                return false
            }
        }
        let startAccessGen = accessGeneration
        let startSuspGen = suspensionGeneration
        let startMutGen = mutationAuthorizationGeneration
        let boundSecretConfig = currentSecretIgnoreConfiguration()
        let startSecretRev = boundSecretConfig.revision
        stackDropInFlight = true
        let taskID = UUID()
        stackDropPendingRequests[taskID] = syncRequests
        let task = Task { @MainActor [weak self] in
            guard let self else {
                for req in syncRequests { req.cancel() }
                return
            }
            defer {
                for req in syncRequests { req.cancel() }
                self.stackDropPendingRequests.removeValue(forKey: taskID)
                self.stackDropInFlight = false
                self.stackDropLoadTasks.removeValue(forKey: taskID)
                self.explicitStackDropCancelIDs.remove(taskID)
                self.settlingDropShelfTasks.removeValue(forKey: taskID)
                self.mutationTasks.removeValue(forKey: taskID)
                self.syncStackDropLoadingState()
            }
            @MainActor func reportExplicitCancellationIfApplicable() {
                if self.explicitStackDropCancelIDs.contains(taskID),
                   !self.editsLocked, !self.lifecycleSuspended, !self.shuttingDown {
                    self.setStackDropFeedback(String(localized: "Stack drop canceled.", bundle: L10n.bundle))
                }
            }
            let dropSource = SourceApplication(bundleIdentifier: "org.madeordinary.winnel", name: "Dropped Item", confidence: .established)
            var inputs: [ExplicitBatchInput] = []
            inputs.reserveCapacity(syncRequests.count)
            // Keep normalized serialized byte holds alive in `stackBatchLedger` for every accepted
            // payload across remaining provider loads AND repository batch execution!
            var activeBatchHolds: [LedgerByteHold] = []
            activeBatchHolds.reserveCapacity(syncRequests.count)
            var originatingShelfEntryIDs: [UUID] = []
            var remainingBatchBytes = DropShelfState.maxTotalSerializedBytes

            for syncReq in syncRequests {
                if Task.isCancelled || self.explicitStackDropCancelIDs.contains(taskID) {
                    reportExplicitCancellationIfApplicable()
                    return
                }
                guard !self.editsLocked, !self.lifecycleSuspended, !self.shuttingDown,
                      self.accessGeneration == startAccessGen,
                      self.suspensionGeneration == startSuspGen,
                      self.mutationAuthorizationGeneration == startMutGen else { return }

                let captureLimit = self.enforcementSettings.captureByteLimit
                let maxSingle = DropShelfState.effectiveMaxEntryBytes(captureByteLimit: captureLimit)
                let allowance = min(maxSingle, remainingBatchBytes)
                let secretConfig = self.currentSecretIgnoreConfiguration()
                guard secretConfig.revision == startSecretRev else {
                    self.setStackDropFeedback(String(localized: "Privacy rules changed during drop. Drop the items again.", bundle: L10n.bundle))
                    return
                }
                let loaded = await ExternalDropPayloadLoader.finishLoading(
                    syncReq,
                    captureByteLimit: captureLimit,
                    maxAllowedBudgetBytes: allowance,
                    secretIgnore: secretConfig
                )

                if Task.isCancelled || self.explicitStackDropCancelIDs.contains(taskID) {
                    reportExplicitCancellationIfApplicable()
                    return
                }
                guard !self.editsLocked, !self.lifecycleSuspended, !self.shuttingDown,
                      self.accessGeneration == startAccessGen,
                      self.suspensionGeneration == startSuspGen,
                      self.mutationAuthorizationGeneration == startMutGen else { return }
                guard self.currentSecretIgnoreConfiguration().revision == startSecretRev else {
                    self.setStackDropFeedback(String(localized: "Privacy rules changed during drop. Drop the items again.", bundle: L10n.bundle))
                    return
                }

                switch loaded.kind {
                case .shelfReorder(let reorder):
                    // Dragging a staged Drop Shelf row directly onto a Saved Stack pill resolves the
                    // live authorized shelf entry AND binds per-entry presence so removing or clearing
                    // that shelf entry revokes the pending stack save inside FIFO (without breaking
                    // on unrelated shelf additions/reorders).
                    guard reorder.isCurrentProcess,
                          DropShelfDragGate.shared.isEntryAuthorized(entryID: reorder.entryID),
                          let entry = self.dropShelf.entries.first(where: { $0.id == reorder.entryID }) else {
                        self.setStackDropFeedback(String(localized: "That Drop Shelf item is no longer available. Dropped items were not saved.", bundle: L10n.bundle))
                        return
                    }
                    originatingShelfEntryIDs.append(reorder.entryID)
                    switch entry.source {
                    case .external(let payload, let bytes, _, _, _):
                        guard bytes <= remainingBatchBytes,
                              let shelfHold = stackBatchLedger.tryReserveHold(bytes) else {
                            self.setStackDropFeedback(String(localized: "Dropped batch exceeds the 64 MiB limit and was not saved.", bundle: L10n.bundle))
                            return
                        }
                        activeBatchHolds.append(shelfHold)
                        remainingBatchBytes -= bytes
                        inputs.append(.external(payload: payload, source: dropSource))
                    case .libraryItem(let itemID, let occurrence, _, _, _, _, let stagedWasRecent):
                        guard let live = self.indexCache.itemsByID[itemID] ?? self.state.items.first(where: { $0.id == itemID }),
                              live.occurrenceToken == occurrence,
                              (!stagedWasRecent || live.isRecent),
                              self.isOrdinarilyEligibleStrict(live) else {
                            self.setStackDropFeedback(String(localized: "A dropped clip is no longer available. Dropped items were not saved.", bundle: L10n.bundle))
                            return
                        }
                        inputs.append(.libraryOccurrence(occurrence, requireRecent: stagedWasRecent))
                    }
                case .internalLibraryItem(let itemID, let expectedOccurrence):
                    guard let expectedOccurrence,
                          let live = self.indexCache.itemsByID[itemID] ?? self.state.items.first(where: { $0.id == itemID }),
                          live.occurrenceToken == expectedOccurrence,
                          self.isOrdinarilyEligibleStrict(live) else {
                        self.setStackDropFeedback(String(localized: "A dropped clip is no longer available. Dropped items were not saved.", bundle: L10n.bundle))
                        return
                    }
                    inputs.append(.libraryOccurrence(live.occurrenceToken, requireRecent: false))
                case .external(let payload, let bytes, _, _, let ledgerHold):
                    // Stack Drop does not retain decoded companion strings after `finishLoading`;
                    // release any companion-text charge atomically while keeping `bytes` reserved.
                    stackBatchLedger.shrinkHold(ledgerHold, to: bytes)
                    guard bytes <= remainingBatchBytes else {
                        self.setStackDropFeedback(String(localized: "Dropped batch exceeds the 64 MiB limit and was not saved.", bundle: L10n.bundle))
                        return
                    }
                    activeBatchHolds.append(ledgerHold)
                    remainingBatchBytes -= bytes
                    inputs.append(.external(payload: payload, source: dropSource))
                case .rejectedSecret:
                    self.setStackDropFeedback(String(localized: "Dropped item matched a privacy rule and was not saved.", bundle: L10n.bundle))
                    return
                case .rejectedTooLarge:
                    self.setStackDropFeedback(String(localized: "Dropped item exceeds the capture size or 64 MiB batch limit and was not saved.", bundle: L10n.bundle))
                    return
                case .rejectedUnsupported:
                    self.setStackDropFeedback(String(localized: "One or more dropped items are unsupported and the batch was not saved.", bundle: L10n.bundle))
                    return
                }
            }
            guard !inputs.isEmpty else { return }
            // Await the complete repository batch transaction INSIDE the `stackDropInFlight` guard
            // so concurrent stack drops cannot pile up 64 MiB batches behind a blocked FIFO.
            await self.runExplicitBatch(
                inputs,
                intoStackID: stackID,
                boundSecretConfig: boundSecretConfig,
                startAccessGen: startAccessGen,
                startSuspGen: startSuspGen,
                startMutGen: startMutGen,
                originatingShelfEntryIDs: originatingShelfEntryIDs,
                stackDropTaskID: taskID
            )
            activeBatchHolds.removeAll()
        }
        stackDropLoadTasks[taskID] = task
        settlingDropShelfTasks[taskID] = task
        mutationTasks[taskID] = task
        syncStackDropLoadingState()
        return true
    }

    func acceptExplicitBatch(_ inputs: [ExplicitBatchInput], intoStackID stackID: UUID, expectedSecretPolicyRevision: UInt64? = nil) {
        guard !editsLocked, !lifecycleSuspended, !shuttingDown, !inputs.isEmpty, repository != nil else { return }
        let startAccessGen = accessGeneration
        let startSuspGen = suspensionGeneration
        let startMutGen = mutationAuthorizationGeneration
        let boundSecret = currentSecretIgnoreConfiguration()
        let expectedRev = expectedSecretPolicyRevision ?? boundSecret.revision
        trackMutationTask { [weak self] in
            guard let self else { return }
            await self.runExplicitBatch(
                inputs,
                intoStackID: stackID,
                boundSecretConfig: boundSecret,
                expectedSecretRevOverride: expectedRev,
                startAccessGen: startAccessGen,
                startSuspGen: startSuspGen,
                startMutGen: startMutGen,
                originatingShelfEntryIDs: [],
                stackDropTaskID: nil
            )
        }
    }

    private func runExplicitBatch(
        _ inputs: [ExplicitBatchInput],
        intoStackID stackID: UUID,
        boundSecretConfig: SecretIgnoreConfiguration,
        expectedSecretRevOverride: UInt64? = nil,
        startAccessGen: UInt64,
        startSuspGen: Int,
        startMutGen: Int,
        originatingShelfEntryIDs: [UUID],
        stackDropTaskID: UUID?
    ) async {
        guard !editsLocked, !lifecycleSuspended, !shuttingDown, !inputs.isEmpty, let repository else { return }
        var requiredLibraryOccurrences: [UUID: ItemOccurrence] = [:]
        var requireRecentIDs = Set<UUID>()
        for input in inputs {
            if case let .libraryOccurrence(occ, requireRecent) = input {
                requiredLibraryOccurrences[occ.id] = occ
                if requireRecent { requireRecentIDs.insert(occ.id) }
            }
        }
        guard promotedSourcesStillStrictlyEligible(requiredLibraryOccurrences, requireRecentIDs: requireRecentIDs) else {
            setStackDropFeedback(String(localized: "A dropped clip is no longer available.", bundle: L10n.bundle))
            return
        }
        let frozenLibOccurrences = requiredLibraryOccurrences
        let frozenRequireRecent = requireRecentIDs
        let ids = queue?.retainedIDs ?? []
        let boundSecretRev = expectedSecretRevOverride ?? boundSecretConfig.revision
        do {
            let (snapshot, _) = try await repository.insertExplicitBatch(
                inputs,
                intoStackID: stackID,
                now: nil,
                sessionIDs: ids,
                additionalSecretIgnore: boundSecretConfig,
                isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        let shelfEntriesStillAuthorized = originatingShelfEntryIDs.allSatisfy { entryID in
                            self.dropShelf.entries.contains(where: { $0.id == entryID })
                                && DropShelfDragGate.shared.isEntryAuthorized(entryID: entryID)
                        }
                        let explicitlyCanceled = stackDropTaskID.map { self.explicitStackDropCancelIDs.contains($0) } ?? false
                        return !explicitlyCanceled
                            && !self.editsLocked
                            && !self.lifecycleSuspended
                            && !self.shuttingDown
                            && self.accessGeneration == startAccessGen
                            && self.suspensionGeneration == startSuspGen
                            && self.mutationAuthorizationGeneration == startMutGen
                            && self.currentSecretIgnoreConfiguration().revision == boundSecretRev
                            && shelfEntriesStillAuthorized
                            && self.promotedSourcesStillStrictlyEligible(frozenLibOccurrences, requireRecentIDs: frozenRequireRecent)
                    }
                }
            )
            self.apply(snapshot)
            if !snapshot.warning {
                self.setStackDropFeedback(String(localized: "Added dropped items to stack.", bundle: L10n.bundle))
            }
        } catch DropShelfError.secretMatched {
            self.setStackDropFeedback(String(localized: "Dropped item matched a privacy rule and was not saved.", bundle: L10n.bundle))
        } catch DropShelfError.invalidLibraryReference, LibraryError.missingItem {
            self.setStackDropFeedback(String(localized: "A dropped clip is no longer available.", bundle: L10n.bundle))
        } catch LibraryError.captureTooLarge {
            self.setStackDropFeedback(String(localized: "Dropped item exceeds your current capture size limit.", bundle: L10n.bundle))
        } catch DropShelfError.emptyEntry {
            self.setStackDropFeedback(String(localized: "Dropped item is empty or unsupported.", bundle: L10n.bundle))
        } catch LibraryError.missingStack {
            self.setStackDropFeedback(String(localized: "That saved stack is no longer available.", bundle: L10n.bundle))
        } catch VaultError.storageLimit, LibraryError.savedStorageFull, LibraryError.manifestTooLarge {
            self.setStackDropFeedback(String(localized: "Not enough storage space to add dropped items to this stack.", bundle: L10n.bundle))
        } catch let transition as RepositoryTransitionError {
            self.apply(transition.snapshot)
            if let shelfErr = transition.cause as? DropShelfError {
                switch shelfErr {
                case .invalidLibraryReference:
                    self.setStackDropFeedback(String(localized: "A dropped clip is no longer available.", bundle: L10n.bundle))
                case .secretMatched:
                    self.setStackDropFeedback(String(localized: "Dropped item matched a privacy rule and was not saved.", bundle: L10n.bundle))
                default:
                    self.setStackDropFeedback(String(localized: "Dropped item is empty or unsupported.", bundle: L10n.bundle))
                }
            } else if transition.cause is CancellationError {
                self.reportStackDropCancellation(
                    stackDropTaskID: stackDropTaskID,
                    originatingShelfEntryIDs: originatingShelfEntryIDs
                )
            } else {
                self.fail(transition.cause, incompleteOperation: transition.incompleteOperation)
            }
        } catch is CancellationError {
            self.reportStackDropCancellation(
                stackDropTaskID: stackDropTaskID,
                originatingShelfEntryIDs: originatingShelfEntryIDs
            )
            return
        } catch {
            self.fail(error)
        }
    }

    private func reportStackDropCancellation(
        stackDropTaskID: UUID?,
        originatingShelfEntryIDs: [UUID]
    ) {
        guard !editsLocked, !lifecycleSuspended, !shuttingDown else { return }
        let explicitlyCanceled = stackDropTaskID.map { explicitStackDropCancelIDs.contains($0) } ?? false
        if explicitlyCanceled {
            setStackDropFeedback(String(localized: "Stack drop canceled.", bundle: L10n.bundle))
        } else {
            let shelfChanged = !originatingShelfEntryIDs.allSatisfy { entryID in
                dropShelf.entries.contains(where: { $0.id == entryID })
                    && DropShelfDragGate.shared.isEntryAuthorized(entryID: entryID)
            }
            setStackDropFeedback(
                shelfChanged
                    ? String(localized: "Drop Shelf item was removed before it could be saved.", bundle: L10n.bundle)
                    : String(localized: "Privacy rules changed before the dropped items could be saved. Drop them again.", bundle: L10n.bundle)
            )
        }
    }

    // MARK: - Wave 3: Copy as Code Block

    /// Centralized eligibility for Copy as Code Block across Card, List, Preview, and Actions surfaces.
    func canCopyAsCodeBlock(_ item: ClipboardItem) -> Bool {
        item.kind == .text || item.kind == .richText
    }

    /// Loads the complete authoritative payload for `itemID`, wraps it in an adaptive Markdown
    /// fenced code block off `@MainActor` (never truncated to the 32 KiB preview limit), and writes
    /// it with Winnel's self-write marker.
    func copyAsCodeBlock(_ itemID: UUID, language: CodeLanguage? = nil) {
        guard !editsLocked, !lifecycleSuspended, !shuttingDown,
              let item = indexCache.itemsByID[itemID] ?? state.items.first(where: { $0.id == itemID }),
              let repository else { return }
        guard isOrdinarilyEligibleStrict(item) else {
            status = String(localized: "That clip is no longer available.", bundle: L10n.bundle)
            return
        }
        guard canCopyAsCodeBlock(item) else {
            status = String(localized: "Copy as Code Block supports text and rich-text clips.", bundle: L10n.bundle)
            return
        }
        let expectedOccurrence = item.occurrenceToken
        recordUserActivity()
        cancelPendingClipboardAction()
        let token = claimClipboard()
        let explicitCancelGen = explicitClipboardCancellationGeneration
        let startAccessGen = accessGeneration
        let startSuspGen = suspensionGeneration
        enum CodeBlockBuildOutcome: Sendable {
            case ready(PasteboardService.ValidatedOutboundPayload)
            case noText
            case outboundTooLarge
        }
        runContentOperation(kind: .clipboard) { [self] operation in
            do {
                guard let payload = try await repository.payloadIfLive(
                    itemID,
                    requireOrdinarilyEligible: true,
                    isStillAuthorized: { [weak self] in
                        await MainActor.run {
                            guard let self else { return false }
                            let live = self.state.items.first(where: { $0.id == itemID })
                            return self.contentOperationIsCurrent(operation)
                                && self.ownsClipboard(token)
                                && self.explicitClipboardCancellationGeneration == explicitCancelGen
                                && self.accessGeneration == startAccessGen
                                && self.suspensionGeneration == startSuspGen
                                && !self.isLibraryLocked && !self.lifecycleSuspended && !self.shuttingDown
                                && live?.occurrenceToken == expectedOccurrence
                                && (live.map { self.isOrdinarilyEligibleStrict($0) } ?? false)
                        }
                    }
                ) else {
                    if contentOperationIsCurrent(operation) {
                        status = String(localized: "That clip is no longer available.", bundle: L10n.bundle)
                    }
                    return
                }
                let liveAfterRead = state.items.first(where: { $0.id == itemID })
                guard contentOperationIsCurrent(operation),
                      ownsClipboard(token),
                      explicitClipboardCancellationGeneration == explicitCancelGen,
                      accessGeneration == startAccessGen,
                      suspensionGeneration == startSuspGen,
                      !isLibraryLocked, !lifecycleSuspended, !shuttingDown,
                      liveAfterRead?.occurrenceToken == expectedOccurrence,
                      (liveAfterRead.map { isOrdinarilyEligibleStrict($0) } ?? false) else { return }
                let built: CodeBlockBuildOutcome = try await detachedContent {
                    guard let fullText = payload.plainText, !fullText.isEmpty else {
                        return .noText
                    }
                    let fenced = CodeHighlighter.markdownCodeBlock(for: fullText, language: language)
                    let fencedPayload = ClipPayload(representations: [
                        PayloadRepresentation(type: "public.utf8-plain-text", data: Data(fenced.utf8))
                    ])
                    guard let validated = PasteboardService.ValidatedOutboundPayload(payload: fencedPayload) else {
                        return .outboundTooLarge
                    }
                    return .ready(validated)
                }
                let liveBeforeWrite = state.items.first(where: { $0.id == itemID })
                guard contentOperationIsCurrent(operation),
                      ownsClipboard(token),
                      explicitClipboardCancellationGeneration == explicitCancelGen,
                      accessGeneration == startAccessGen,
                      suspensionGeneration == startSuspGen,
                      !isLibraryLocked, !lifecycleSuspended, !shuttingDown,
                      liveBeforeWrite?.occurrenceToken == expectedOccurrence,
                      (liveBeforeWrite.map { isOrdinarilyEligibleStrict($0) } ?? false) else { return }
                switch built {
                case .noText:
                    status = String(localized: "This clip does not contain text to copy as a code block.", bundle: L10n.bundle)
                    return
                case .outboundTooLarge:
                    status = String(localized: "Code block exceeds the 20 MiB clipboard limit.", bundle: L10n.bundle)
                    return
                case .ready(let validatedPayload):
                    guard pasteboardService.write(validatedPayload) else {
                        status = String(localized: "Could not copy code block.", bundle: L10n.bundle)
                        return
                    }
                    markRecentlyCopied(itemID)
                    onFeedback?(.copiedPlain)
                    status = String(localized: "Copied as Markdown code block.", bundle: L10n.bundle)
                }
            } catch is CancellationError {
                return
            } catch {
                guard contentOperationIsCurrent(operation) else { return }
                if Self.makesLibraryUnreadable(error) { fail(error); return }
                status = String(localized: "Could not copy code block.", bundle: L10n.bundle)
            }
        }
    }

    // MARK: - Wave 3: Smart Auto-Stack Rules Management

    @discardableResult
    func addAutoStackRule(_ rawRule: AutoStackRule, onSettled: (@MainActor (Bool) -> Void)? = nil) -> Bool {
        guard !editsLocked else { return false }
        guard state.stacks.contains(where: { $0.id == rawRule.targetStackID }) else {
            status = String(localized: "Choose an existing saved stack for the rule.", bundle: L10n.bundle)
            return false
        }
        if !rawRule.autoTags.isEmpty {
            guard let parsedTags = try? ClipboardAnnotationPolicy.normalizeTags(rawRule.autoTags) else {
                status = String(localized: "One or more auto-tags are invalid.", bundle: L10n.bundle)
                return false
            }
            guard parsedTags.count <= AutoStackRule.maxAutoTags else {
                status = String(localized: "Auto-stack rules support up to \(AutoStackRule.maxAutoTags) tags.", bundle: L10n.bundle)
                return false
            }
        }
        guard let normalized = rawRule.normalized() else {
            status = String(localized: "Auto-stack rules need a name and at least one matching condition.", bundle: L10n.bundle)
            return false
        }
        guard state.settings.effectiveAutoStackRules.count < AutoStackRule.maxRules else {
            status = String(localized: "Maximum of \(AutoStackRule.maxRules) auto-stack rules reached.", bundle: L10n.bundle)
            return false
        }
        updateSettings(
            { settings in
                var list = settings.effectiveAutoStackRules
                list.append(normalized)
                settings.autoStackRules = list
            },
            onCommitStatus: String(localized: "Auto-stack rule saved.", bundle: L10n.bundle),
            onSettled: onSettled
        )
        return true
    }

    func toggleAutoStackRule(_ id: UUID, enabled: Bool) {
        guard !editsLocked else { return }
        updateSettings { settings in
            var list = settings.effectiveAutoStackRules
            guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
            list[idx].isEnabled = enabled
            settings.autoStackRules = list
        }
    }

    func deleteAutoStackRule(_ id: UUID) {
        guard !editsLocked else { return }
        updateSettings { settings in
            var list = settings.effectiveAutoStackRules
            list.removeAll { $0.id == id }
            settings.autoStackRules = list.isEmpty ? nil : list
        }
    }

    func moveAutoStackRule(_ id: UUID, by offset: Int) {
        guard !editsLocked, offset != 0 else { return }
        updateSettings { settings in
            var list = settings.effectiveAutoStackRules
            guard let from = list.firstIndex(where: { $0.id == id }) else { return }
            let to = from + offset
            guard list.indices.contains(to) else { return }
            list.swapAt(from, to)
            settings.autoStackRules = list
        }
    }

    // MARK: - Wave 3: Granular Post-Commit Local Automation (.sdef / AppleScript)

    /// Privilege-granting automation gates activate strictly post-commit, deactivate immediately
    /// when an opt-out is requested, and stay latched OFF through any uncommitted OFF -> ON sequence
    /// OR canceled/failed settings write until a later affirmative settings transaction commits.
    var effectiveAutomationControlAuthorized: Bool {
        !automationJournalUnreadable
            && !automationJournalFailedCapabilities.contains(AutomationRevocationJournal.control)
            && automationJournalRemovalFailedGen[AutomationRevocationJournal.control] == nil
            && automationControlRevokedAtSettingsGen == nil
            && lastCommittedSettings.effectiveAutomationControlEnabled
            && (pendingSettings?.effectiveAutomationControlEnabled ?? true)
    }
    var effectiveAutomationWriteAuthorized: Bool {
        !automationJournalUnreadable
            && !automationJournalFailedCapabilities.contains(AutomationRevocationJournal.write)
            && automationJournalRemovalFailedGen[AutomationRevocationJournal.write] == nil
            && automationWriteRevokedAtSettingsGen == nil
            && lastCommittedSettings.effectiveAutomationWriteEnabled
            && (pendingSettings?.effectiveAutomationWriteEnabled ?? true)
    }
    var effectiveAutomationClipboardAuthorized: Bool {
        !automationJournalUnreadable
            && !automationJournalFailedCapabilities.contains(AutomationRevocationJournal.clipboard)
            && automationJournalRemovalFailedGen[AutomationRevocationJournal.clipboard] == nil
            && automationClipboardRevokedAtSettingsGen == nil
            && lastCommittedSettings.effectiveAutomationClipboardEnabled
            && (pendingSettings?.effectiveAutomationClipboardEnabled ?? true)
    }
    var effectiveAutomationReadAuthorized: Bool {
        !automationJournalUnreadable
            && !automationJournalFailedCapabilities.contains(AutomationRevocationJournal.read)
            && automationJournalRemovalFailedGen[AutomationRevocationJournal.read] == nil
            && automationReadRevokedAtSettingsGen == nil
            && lastCommittedSettings.effectiveAutomationReadEnabled
            && (pendingSettings?.effectiveAutomationReadEnabled ?? true)
    }
    var isClipboardAutomationPreflightAuthorized: Bool {
        effectiveAutomationClipboardAuthorized
            && libraryReady
            && recoveryMessage == nil
            && !isLibraryLocked
            && !editsLocked
            && !lifecycleSuspended
            && !shuttingDown
    }

    /// Synchronous preflight check for `copy latest clip` run BEFORE claiming clipboard ownership
    /// or consuming a rate-limit slot so empty-library commands never cancel foreground copies.
    func preflightAutomationCopyLatestClip() -> AutomationOutcome? {
        let now = nowProvider()
        guard indexCache.allSorted.contains(where: { isOrdinarilyEligibleStrict($0, at: now, savedIDs: indexCache.savedIDs) }),
              repository != nil else {
            return .failure(code: .notFound, message: String(localized: "No clips available to copy.", bundle: L10n.bundle))
        }
        return nil
    }

    /// Synchronous preflight check for `run snippet` run BEFORE claiming clipboard ownership or
    /// consuming a rate-limit slot so invalid, missing, ambiguous, or interactive snippets never
    /// cancel a foreground user copy.
    func preflightAutomationRunSnippet(named rawTitle: String?) -> AutomationOutcome? {
        guard let rawTitle else {
            return .failure(code: .invalidArgument, message: String(localized: "Expected a snippet title.", bundle: L10n.bundle))
        }
        guard rawTitle.utf8.count <= WinnelAutomationBridge.maxSnippetNameUTF8Bytes else {
            return .failure(code: .invalidArgument, message: String(localized: "Snippet title exceeds the 1,024-byte automation limit.", bundle: L10n.bundle))
        }
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(code: .invalidArgument, message: String(localized: "Expected a snippet title.", bundle: L10n.bundle))
        }
        let exactMatches = state.effectiveSnippets.filter { $0.title == trimmed }
        if exactMatches.count > 1 {
            return .failure(code: .invalidArgument, message: String(localized: "Multiple saved snippets share that exact title. Use a unique exact snippet title.", bundle: L10n.bundle))
        }
        guard let snippet = exactMatches.first, repository != nil else {
            return .failure(code: .notFound, message: String(localized: "No saved snippet with that exact title was found.", bundle: L10n.bundle))
        }
        guard let tokens = try? SnippetRenderer.tokenize(snippet.body) else {
            return .failure(code: .invalidArgument, message: String(localized: "Snippet template could not be parsed.", bundle: L10n.bundle))
        }
        if !SnippetRenderer.promptNames(in: tokens).isEmpty {
            return .failure(code: .interactivePromptUnsupported, message: String(localized: "Snippets with interactive {{prompt:...}} placeholders cannot run headlessly via automation.", bundle: L10n.bundle))
        }
        return nil
    }
    /// True when the encrypted manifest has saved an affirmative ON preference for a capability,
    /// no newer opt-out exists, and runtime authorization remains fail-closed only until the
    /// sibling opt-out journal cleanup succeeds.
    var automationControlPendingJournalCleanup: Bool {
        !automationJournalUnreadable
            && automationControlRevokedAtSettingsGen == nil
            && automationJournalRemovalFailedGen[AutomationRevocationJournal.control] != nil
            && (pendingSettings?.effectiveAutomationControlEnabled ?? lastCommittedSettings.effectiveAutomationControlEnabled)
    }
    var automationWritePendingJournalCleanup: Bool {
        !automationJournalUnreadable
            && automationWriteRevokedAtSettingsGen == nil
            && automationJournalRemovalFailedGen[AutomationRevocationJournal.write] != nil
            && (pendingSettings?.effectiveAutomationWriteEnabled ?? lastCommittedSettings.effectiveAutomationWriteEnabled)
    }
    var automationClipboardPendingJournalCleanup: Bool {
        !automationJournalUnreadable
            && automationClipboardRevokedAtSettingsGen == nil
            && automationJournalRemovalFailedGen[AutomationRevocationJournal.clipboard] != nil
            && (pendingSettings?.effectiveAutomationClipboardEnabled ?? lastCommittedSettings.effectiveAutomationClipboardEnabled)
    }
    var automationReadPendingJournalCleanup: Bool {
        !automationJournalUnreadable
            && automationReadRevokedAtSettingsGen == nil
            && automationJournalRemovalFailedGen[AutomationRevocationJournal.read] != nil
            && (pendingSettings?.effectiveAutomationReadEnabled ?? lastCommittedSettings.effectiveAutomationReadEnabled)
    }
    var automationControlDisplayEnabled: Bool {
        pendingSettings?.effectiveAutomationControlEnabled
            ?? (automationControlPendingJournalCleanup ? true : effectiveAutomationControlAuthorized)
    }
    var automationWriteDisplayEnabled: Bool {
        pendingSettings?.effectiveAutomationWriteEnabled
            ?? (automationWritePendingJournalCleanup ? true : effectiveAutomationWriteAuthorized)
    }
    var automationClipboardDisplayEnabled: Bool {
        pendingSettings?.effectiveAutomationClipboardEnabled
            ?? (automationClipboardPendingJournalCleanup ? true : effectiveAutomationClipboardAuthorized)
    }
    var automationReadDisplayEnabled: Bool {
        pendingSettings?.effectiveAutomationReadEnabled
            ?? (automationReadPendingJournalCleanup ? true : effectiveAutomationReadAuthorized)
    }

    private func syncAutomationRevocationGenerations() {
        let control = effectiveAutomationControlAuthorized
        if lastAutomationControlAuthorized && !control { automationControlGeneration &+= 1 }
        lastAutomationControlAuthorized = control

        let write = effectiveAutomationWriteAuthorized
        if lastAutomationWriteAuthorized && !write { automationWriteGeneration &+= 1 }
        lastAutomationWriteAuthorized = write

        let clipboard = effectiveAutomationClipboardAuthorized
        if lastAutomationClipboardAuthorized && !clipboard { automationClipboardGeneration &+= 1 }
        lastAutomationClipboardAuthorized = clipboard

        let read = effectiveAutomationReadAuthorized
        if lastAutomationReadAuthorized && !read { automationReadGeneration &+= 1 }
        lastAutomationReadAuthorized = read
    }

    /// Captures receipt-time clipboard and authorization state synchronously on `@MainActor`
    /// at the Apple Event boundary before scheduling any asynchronous command task.
    func captureAutomationInvocation(claimClipboard shouldClaim: Bool, clipboardSlotAcquiredInBridge: Bool = false) -> AutomationInvocationSnapshot {
        let sampledCount = pasteboardService.changeCount
        let controlAuth = effectiveAutomationControlAuthorized
        let writeAuth = effectiveAutomationWriteAuthorized
        let clipboardAuth = effectiveAutomationClipboardAuthorized
        let readAuth = effectiveAutomationReadAuthorized
        let ready = libraryReady
        let recoveryClear = (recoveryMessage == nil)
        let locked = isLibraryLocked
        let suspended = lifecycleSuspended
        let down = shuttingDown
        let secretConfig = currentSecretIgnoreConfiguration()
        let token: Int?
        let claimed: Bool
        if shouldClaim && clipboardAuth && ready && recoveryClear && !locked && !editsLocked && !suspended && !down {
            cancelPendingClipboardAction()
            token = claimClipboard()
            claimed = true
        } else {
            token = nil
            claimed = false
        }
        return AutomationInvocationSnapshot(
            sampledClipboardChangeCount: sampledCount,
            clipboardToken: token,
            claimedClipboardAtReceipt: claimed,
            clipboardSlotAcquiredInBridge: clipboardSlotAcquiredInBridge,
            explicitClipboardCancelGen: explicitClipboardCancellationGeneration,
            controlAuthorizedAtReceipt: controlAuth,
            writeAuthorizedAtReceipt: writeAuth,
            clipboardAuthorizedAtReceipt: clipboardAuth,
            readAuthorizedAtReceipt: readAuth,
            libraryReadyAtReceipt: ready,
            recoveryClearAtReceipt: recoveryClear,
            lockedAtReceipt: locked,
            suspendedAtReceipt: suspended,
            shuttingDownAtReceipt: down,
            captureControlGen: captureControlGeneration,
            manualCaptureIntentGen: manualCaptureIntentGeneration,
            captureStopPendingAtReceipt: pendingCaptureStopCount > 0 || pendingUserDisableCaptureCount > 0,
            excludedBundleIDsAtReceipt: state.settings.excludedBundleIdentifiers.union(enforcementSettings.excludedBundleIdentifiers),
            controlGen: automationControlGeneration,
            writeGen: automationWriteGeneration,
            clipboardGen: automationClipboardGeneration,
            readGen: automationReadGeneration,
            accessGen: accessGeneration,
            suspensionGen: suspensionGeneration,
            contentGen: contentGeneration,
            mutationGen: mutationAuthorizationGeneration,
            captureResumeGen: captureResumeGeneration,
            secretIgnoreAtReceipt: secretConfig
        )
    }

    func automationPauseCapture(minutes: Int?, invocation: AutomationInvocationSnapshot? = nil) async -> AutomationOutcome {
        let startControlGen = invocation?.controlGen ?? automationControlGeneration
        let startSuspGen = invocation?.suspensionGen ?? suspensionGeneration
        let expectedResumeGen = invocation?.captureResumeGen ?? captureResumeGeneration
        let expectedManualIntentGen = invocation?.manualCaptureIntentGen ?? manualCaptureIntentGeneration
        guard (invocation?.controlAuthorizedAtReceipt ?? true),
              effectiveAutomationControlAuthorized,
              automationControlGeneration == startControlGen else {
            return .failure(code: .consentDisabled, message: String(localized: "Capture Control automation is turned off in Winnel Settings › Privacy.", bundle: L10n.bundle))
        }
        guard (invocation?.libraryReadyAtReceipt ?? true),
              (invocation?.recoveryClearAtReceipt ?? true),
              !(invocation?.suspendedAtReceipt ?? false),
              !(invocation?.shuttingDownAtReceipt ?? false),
              libraryReady, !editsLockedExcludingLock, !lifecycleSuspended, !shuttingDown, recoveryMessage == nil,
              suspensionGeneration == startSuspGen else {
            return .failure(code: .suspendedOrRecovery, message: String(localized: "Winnel cannot pause capture while suspended or in recovery.", bundle: L10n.bundle))
        }
        guard manualCaptureIntentGeneration == expectedManualIntentGen,
              captureResumeGeneration == expectedResumeGen else {
            return .failure(code: .unavailable, message: String(localized: "Automation pause was superseded by a manual capture change.", bundle: L10n.bundle))
        }
        guard enforcementSettings.captureEnabled,
              (pendingSettings?.captureEnabled ?? true),
              pendingUserDisableCaptureCount == 0 else {
            return .failure(code: .invalidArgument, message: String(localized: "Capture is turned off in Winnel Settings.", bundle: L10n.bundle))
        }
        guard !automationPauseInFlight else {
            return .failure(code: .unavailable, message: String(localized: "Another automation pause request is already in progress.", bundle: L10n.bundle))
        }
        let until: Date?
        if let minutes {
            guard (1...1440).contains(minutes) else {
                return .failure(code: .invalidArgument, message: String(localized: "Pause duration must be between 1 and 1440 minutes.", bundle: L10n.bundle))
            }
            until = Date().addingTimeInterval(TimeInterval(minutes * 60))
        } else {
            until = nil
        }
        guard let repository else {
            return .failure(code: .unavailable, message: String(localized: "Winnel repository is unavailable.", bundle: L10n.bundle))
        }
        captureControlGeneration += 1
        let startCaptureGen = captureControlGeneration
        automationPauseInFlight = true
        // Hold temporary pause strictly under `pendingCaptureStopCount` until persistence commits;
        // never mutate `explicitPause` before disk commit so a lifecycle-canceled pause cannot leave
        // capture stuck paused after wake.
        monitor.pause()
        pendingCaptureStopCount += 1
        var holdsStopCount = true
        func releasePauseLocks() {
            if holdsStopCount {
                holdsStopCount = false
                pendingCaptureStopCount = max(0, pendingCaptureStopCount - 1)
                automationPauseInFlight = false
            }
        }
        defer { releasePauseLocks() }

        do {
            let snapshot = try await repository.mutate(
                isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return !self.editsLockedExcludingLock
                            && !self.lifecycleSuspended
                            && !self.shuttingDown
                            && self.recoveryMessage == nil
                            && self.suspensionGeneration == startSuspGen
                            && self.effectiveAutomationControlAuthorized
                            && self.automationControlGeneration == startControlGen
                            && self.captureResumeGeneration == expectedResumeGen
                            && self.manualCaptureIntentGeneration == expectedManualIntentGen
                    }
                },
                isCommitAuthorized: { [weak self] previousState, nextState in
                    await MainActor.run {
                        guard let self else { return false }
                        guard !self.editsLockedExcludingLock,
                              !self.lifecycleSuspended,
                              !self.shuttingDown,
                              self.recoveryMessage == nil,
                              self.suspensionGeneration == startSuspGen,
                              self.effectiveAutomationControlAuthorized,
                              self.automationControlGeneration == startControlGen,
                              self.captureResumeGeneration == expectedResumeGen,
                              self.manualCaptureIntentGeneration == expectedManualIntentGen else { return false }
                        // Unconditionally preserve monotonic pauses (both locked AND unlocked):
                        // a `pause capture` command must NEVER weaken an existing indefinite pause
                        // into a timed pause or shorten an existing active timed pause deadline.
                        if previousState.settings.capturePaused == true && previousState.settings.pauseUntil == nil {
                            guard nextState.settings.capturePaused == true && nextState.settings.pauseUntil == nil else {
                                return false
                            }
                        } else if previousState.settings.capturePaused == true,
                                  let prevUntil = previousState.settings.pauseUntil {
                            guard nextState.settings.capturePaused == true,
                                  nextState.settings.pauseUntil == nil || nextState.settings.pauseUntil! >= prevUntil else {
                                return false
                            }
                        }
                        return true
                    }
                }
            ) { state in
                guard state.settings.captureEnabled else {
                    throw AutomationBlockedError.captureDisabled
                }
                if let requestedUntil = until {
                    let alreadyIndefinite = state.settings.capturePaused == true && state.settings.pauseUntil == nil
                    if alreadyIndefinite { return }
                    if state.settings.capturePaused == true,
                       let existingUntil = state.settings.pauseUntil,
                       existingUntil >= requestedUntil {
                        return
                    }
                    state.settings.pauseUntil = requestedUntil
                    state.settings.capturePaused = true
                } else {
                    state.settings.pauseUntil = nil
                    state.settings.capturePaused = true
                }
            }
            releasePauseLocks()
            let committedIndefinite = snapshot.state.settings.capturePaused == true && snapshot.state.settings.pauseUntil == nil
            if captureControlGeneration == startCaptureGen {
                explicitPause = committedIndefinite
            }
            apply(snapshot)
            if snapshot.warning {
                return .failure(code: .storageFailed, message: String(localized: "Pause saved, but cleanup failed.", bundle: L10n.bundle))
            }
            if committedIndefinite {
                return .success(String(localized: "Capture paused until manually resumed.", bundle: L10n.bundle))
            }
            guard let committedUntil = snapshot.state.settings.pauseUntil else {
                return .success(String(localized: "Capture paused until manually resumed.", bundle: L10n.bundle))
            }
            let remainingSeconds = committedUntil.timeIntervalSinceNow
            guard remainingSeconds > 0 else {
                return .failure(code: .unavailable, message: String(localized: "Requested pause duration elapsed before persistence finished.", bundle: L10n.bundle))
            }
            let effectiveMinutes = max(1, Int(ceil(remainingSeconds / 60.0)))
            return .success(String(localized: "Capture paused for \(effectiveMinutes) minutes.", bundle: L10n.bundle))
        } catch AutomationBlockedError.captureDisabled {
            releasePauseLocks()
            resumeIfPermitted()
            return .failure(code: .invalidArgument, message: String(localized: "Capture is turned off in Winnel Settings.", bundle: L10n.bundle))
        } catch let transition as RepositoryTransitionError {
            releasePauseLocks()
            apply(transition.snapshot)
            if !(transition.cause is CancellationError) {
                fail(transition.cause, incompleteOperation: transition.incompleteOperation)
                return .failure(code: .storageFailed, message: String(localized: "Could not persist pause state.", bundle: L10n.bundle))
            }
            resumeIfPermitted()
            if lifecycleSuspended || shuttingDown || recoveryMessage != nil || suspensionGeneration != startSuspGen {
                return .failure(code: .suspendedOrRecovery, message: String(localized: "Winnel cannot pause capture while suspended or in recovery.", bundle: L10n.bundle))
            }
            if captureResumeGeneration != expectedResumeGen || manualCaptureIntentGeneration != expectedManualIntentGen {
                return .failure(code: .unavailable, message: String(localized: "Automation pause was superseded by a manual capture change.", bundle: L10n.bundle))
            }
            return .failure(code: .consentDisabled, message: String(localized: "Automation pause was revoked before completing.", bundle: L10n.bundle))
        } catch is CancellationError {
            releasePauseLocks()
            resumeIfPermitted()
            if lifecycleSuspended || shuttingDown || recoveryMessage != nil || suspensionGeneration != startSuspGen {
                return .failure(code: .suspendedOrRecovery, message: String(localized: "Winnel cannot pause capture while suspended or in recovery.", bundle: L10n.bundle))
            }
            if captureResumeGeneration != expectedResumeGen || manualCaptureIntentGeneration != expectedManualIntentGen {
                return .failure(code: .unavailable, message: String(localized: "Automation pause was superseded by a manual capture change.", bundle: L10n.bundle))
            }
            return .failure(code: .consentDisabled, message: String(localized: "Automation pause was revoked before completing.", bundle: L10n.bundle))
        } catch {
            releasePauseLocks()
            fail(error)
            return .failure(code: .storageFailed, message: String(localized: "Could not persist pause state.", bundle: L10n.bundle))
        }
    }

    /// Persists an unresolved protective pause restoration across lock, suspension, recovery retry,
    /// or shutdown while preserving any newer explicit user capture control intent.
    @discardableResult
    private func executePendingPauseRestorationIfNeeded() async -> Result<Void, Error> {
        if let existing = inFlightPauseRestorationTask {
            await existing.value
        }
        guard let pending = pendingPauseRestoration else {
            hasUnpersistedPauseRestoration = false
            return .success(())
        }
        func isStillPending() -> Bool {
            guard pendingPauseRestoration == pending else { return false }
            let superseded = manualCaptureIntentGeneration != pending.manualIntentGen
                || pendingUserDisableCaptureCount > 0
                || pendingCaptureStopCount > 0
                || (pendingSettingsTouchesCapture && pendingSettings != nil)
            if superseded {
                pendingPauseRestoration = nil
                hasUnpersistedPauseRestoration = false
                return false
            }
            return true
        }
        guard isStillPending() else { return .success(()) }
        guard let repository, !editsLockedExcludingLock else {
            hasUnpersistedPauseRestoration = true
            explicitPause = true
            monitor.pause()
            return .failure(RepositoryWriteRefused())
        }
        var outcome: Result<Void, Error> = .success(())
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let restored = try await repository.mutate(isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return !self.editsLockedExcludingLock
                            && self.pendingPauseRestoration == pending
                            && self.manualCaptureIntentGeneration == pending.manualIntentGen
                            && self.pendingUserDisableCaptureCount == 0
                            && self.pendingCaptureStopCount == 0
                            && !(self.pendingSettingsTouchesCapture && self.pendingSettings != nil)
                    }
                }, { state in
                    state.settings.capturePaused = pending.capturePaused
                    state.settings.pauseUntil = pending.pauseUntil
                })
                self.apply(restored)
                if restored.warning || restored.manifestDirSyncPending {
                    if self.pendingPauseRestoration == pending {
                        self.hasUnpersistedPauseRestoration = true
                    }
                    self.explicitPause = true
                    self.monitor.pause()
                    outcome = .failure(VaultError.manifestDirectorySyncFailed)
                } else {
                    if self.pendingPauseRestoration == pending {
                        self.pendingPauseRestoration = nil
                        self.hasUnpersistedPauseRestoration = false
                    }
                    self.explicitPause = pending.wasExplicitPause || (pending.capturePaused == true && pending.pauseUntil == nil)
                    self.monitor.pause()
                    outcome = .success(())
                }
            } catch is CancellationError {
                _ = isStillPending()
                outcome = .failure(CancellationError())
            } catch {
                if self.pendingPauseRestoration == pending {
                    self.hasUnpersistedPauseRestoration = true
                }
                self.explicitPause = true
                self.monitor.pause()
                self.fail(error)
                outcome = .failure(error)
            }
        }
        inFlightPauseRestorationTask = task
        await task.value
        if inFlightPauseRestorationTask == task {
            inFlightPauseRestorationTask = nil
        }
        return outcome
    }

    func automationResumeCapture(invocation: AutomationInvocationSnapshot? = nil) async -> AutomationOutcome {
        let startControlGen = invocation?.controlGen ?? automationControlGeneration
        let startAccessGen = invocation?.accessGen ?? accessGeneration
        let startSuspGen = invocation?.suspensionGen ?? suspensionGeneration
        guard (invocation?.controlAuthorizedAtReceipt ?? true),
              effectiveAutomationControlAuthorized,
              automationControlGeneration == startControlGen else {
            return .failure(code: .consentDisabled, message: String(localized: "Capture Control automation is turned off in Winnel Settings › Privacy.", bundle: L10n.bundle))
        }
        guard !(invocation?.lockedAtReceipt ?? false), !isLibraryLocked else {
            return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before resuming capture via automation.", bundle: L10n.bundle))
        }
        guard (invocation?.libraryReadyAtReceipt ?? true),
              (invocation?.recoveryClearAtReceipt ?? true),
              !(invocation?.suspendedAtReceipt ?? false),
              !(invocation?.shuttingDownAtReceipt ?? false),
              libraryReady, !editsLocked, !lifecycleSuspended, !shuttingDown, recoveryMessage == nil,
              accessGeneration == startAccessGen, suspensionGeneration == startSuspGen else {
            return .failure(code: .suspendedOrRecovery, message: String(localized: "Winnel cannot resume capture while suspended or in recovery.", bundle: L10n.bundle))
        }
        // Never allow automated Resume to race or cancel a pending user Turn Off / Pause,
        // including a manual Pause/Turn Off that was already in flight or advanced captureControlGeneration at receipt.
        guard !(invocation?.captureStopPendingAtReceipt ?? false),
              (invocation.map { $0.captureControlGen == captureControlGeneration } ?? true),
              pendingUserDisableCaptureCount == 0,
              pendingCaptureStopCount == 0,
              enforcementSettings.captureEnabled,
              (pendingSettings?.captureEnabled ?? true),
              !(pendingSettingsTouchesCapture && (pendingSettings?.capturePaused == true || pendingSettings?.pauseUntil != nil)) else {
            return .failure(code: .invalidArgument, message: String(localized: "Capture is turned off or stopping in Winnel.", bundle: L10n.bundle))
        }
        // Idempotent fast path: if capture is already active and not paused, return success
        // without advancing `captureControlGeneration` so an in-flight capture is never discarded.
        if monitor.state == .active
            && enforcementSettings.capturePaused != true
            && enforcementSettings.pauseUntil == nil
            && !explicitPause {
            return .success(String(localized: "Capture is already active.", bundle: L10n.bundle))
        }
        guard let repository else {
            return .failure(code: .unavailable, message: String(localized: "Winnel repository is unavailable.", bundle: L10n.bundle))
        }
        // Verify clipboard permission and screen state BEFORE mutating saved pause settings so a
        // denied Resume never erases an active manual/timed pause.
        guard monitor.currentPermissionStatus() == .allowed, !screenLocked, !screenLockProbe() else {
            refreshClipboardAccessStatus()
            return .failure(code: .unavailable, message: String(localized: "Clipboard permission or system state prevented resuming capture.", bundle: L10n.bundle))
        }
        // Observe the current `captureControlGeneration` without advancing it so queuing behind
        // an unrelated capture-affecting settings edit never steals ownership of that edit's
        // temporary monitor pause if this automation Resume is subsequently revoked or canceled.
        let startGen = invocation?.captureControlGen ?? captureControlGeneration
        let startManualIntentGen = manualCaptureIntentGeneration
        let priorExplicitPause = explicitPause
        let priorCapturePaused = enforcementSettings.capturePaused
        let priorPauseUntil = enforcementSettings.pauseUntil
        let hadPriorPause = priorExplicitPause || (priorCapturePaused == true) || (priorPauseUntil.map { $0 > nowProvider() } ?? false)
        let restoredCapturePaused: Bool? = (priorPauseUntil != nil) ? priorCapturePaused : true
        let restoredPauseUntil: Date? = priorPauseUntil

        /// Persists any pending protective pause restoration across lifecycle suspension or Library
        /// Lock using protective-stop authorization (preserving newer explicit user capture actions).
        @discardableResult
        @MainActor func runPendingPauseRestoration() async -> Result<Void, Error> {
            await executePendingPauseRestorationIfNeeded()
        }

        /// Attempts to restore the prior pause state on disk after a post-commit resume failure
        /// while distinguishing genuine newer user capture intent from lifecycle transitions
        /// (sleep, screen lock, Library Lock, or recovery). Retains an unresolved obligation if
        /// restoration cannot commit yet so recovery retry and shutdown never silently drop the pause.
        @MainActor func compensateAfterPostCommitResumeFailure(
            defaultCode: AutomationErrorCode,
            defaultMessage: String
        ) async -> AutomationOutcome {
            guard hadPriorPause else {
                return .failure(code: defaultCode, message: defaultMessage)
            }
            let noNewerUserIntent = self.manualCaptureIntentGeneration == startManualIntentGen
                && self.pendingUserDisableCaptureCount == 0
                && self.pendingCaptureStopCount == 0
                && !(self.pendingSettingsTouchesCapture && self.pendingSettings != nil)
            guard noNewerUserIntent else {
                return .failure(code: defaultCode, message: defaultMessage)
            }
            self.pendingPauseRestoration = PendingPauseRestoration(
                capturePaused: restoredCapturePaused,
                pauseUntil: restoredPauseUntil,
                wasExplicitPause: priorExplicitPause,
                manualIntentGen: startManualIntentGen
            )
            self.hasUnpersistedPauseRestoration = true
            self.explicitPause = true
            self.monitor.pause()
            switch await runPendingPauseRestoration() {
            case .success:
                return .failure(code: defaultCode, message: defaultMessage)
            case .failure(let error):
                if error is CancellationError {
                    return .failure(code: defaultCode, message: defaultMessage)
                }
                return .failure(code: .storageFailed, message: String(localized: "Could not restore previous pause state after capture resume failed.", bundle: L10n.bundle))
            }
        }

        @MainActor final class PermissionDenyFlag { var denied = false }
        let denyFlag = PermissionDenyFlag()
        do {
            let snapshot = try await repository.mutate(isStillAuthorized: { [weak self] in
                await MainActor.run {
                    guard let self else { return false }
                    if self.monitor.currentPermissionStatus() != .allowed || self.screenLocked || self.screenLockProbe() {
                        denyFlag.denied = true
                        return false
                    }
                    return !self.isLibraryLocked
                        && !self.editsLocked
                        && !self.lifecycleSuspended
                        && !self.shuttingDown
                        && self.recoveryMessage == nil
                        && self.pendingUserDisableCaptureCount == 0
                        && self.pendingCaptureStopCount == 0
                        && (self.pendingSettings?.captureEnabled ?? true)
                        && !(self.pendingSettingsTouchesCapture && (self.pendingSettings?.capturePaused == true || self.pendingSettings?.pauseUntil != nil))
                        && self.effectiveAutomationControlAuthorized
                        && self.automationControlGeneration == startControlGen
                        && self.captureControlGeneration == startGen
                        && self.accessGeneration == startAccessGen
                        && self.suspensionGeneration == startSuspGen
                }
            }) { state in
                guard state.settings.captureEnabled else {
                    throw AutomationBlockedError.captureDisabled
                }
                state.settings.pauseUntil = nil
                state.settings.capturePaused = false
            }
            apply(snapshot)
            if snapshot.warning {
                return await compensateAfterPostCommitResumeFailure(
                    defaultCode: .storageFailed,
                    defaultMessage: String(localized: "Could not finish cleanup while resuming capture.", bundle: L10n.bundle)
                )
            }
            guard startGen == captureControlGeneration,
                  pendingUserDisableCaptureCount == 0,
                  pendingCaptureStopCount == 0,
                  enforcementSettings.captureEnabled,
                  effectiveAutomationControlAuthorized,
                  automationControlGeneration == startControlGen,
                  accessGeneration == startAccessGen,
                  suspensionGeneration == startSuspGen,
                  !isLibraryLocked, !editsLocked, !lifecycleSuspended, !shuttingDown, recoveryMessage == nil else {
                if isLibraryLocked {
                    return await compensateAfterPostCommitResumeFailure(
                        defaultCode: .libraryLocked,
                        defaultMessage: String(localized: "Unlock Winnel before resuming capture via automation.", bundle: L10n.bundle)
                    )
                }
                return await compensateAfterPostCommitResumeFailure(
                    defaultCode: .consentDisabled,
                    defaultMessage: String(localized: "Automation resume was revoked before completing.", bundle: L10n.bundle)
                )
            }
            explicitPause = false
            resumeIfPermitted()
            guard monitor.state == .active else {
                return await compensateAfterPostCommitResumeFailure(
                    defaultCode: .unavailable,
                    defaultMessage: String(localized: "Clipboard permission or system state prevented resuming capture.", bundle: L10n.bundle)
                )
            }
            return .success(String(localized: "Capture resumed.", bundle: L10n.bundle))
        } catch AutomationBlockedError.captureDisabled {
            return .failure(code: .invalidArgument, message: String(localized: "Capture is turned off in Winnel Settings.", bundle: L10n.bundle))
        } catch let transition as RepositoryTransitionError {
            apply(transition.snapshot)
            if !(transition.cause is CancellationError) {
                fail(transition.cause, incompleteOperation: transition.incompleteOperation)
                return .failure(code: .storageFailed, message: String(localized: "Could not persist resumed capture state.", bundle: L10n.bundle))
            }
            if denyFlag.denied {
                refreshClipboardAccessStatus()
                return .failure(code: .unavailable, message: String(localized: "Clipboard permission or system state prevented resuming capture.", bundle: L10n.bundle))
            }
            return .failure(code: .consentDisabled, message: String(localized: "Automation resume was revoked before completing.", bundle: L10n.bundle))
        } catch is CancellationError {
            if denyFlag.denied {
                refreshClipboardAccessStatus()
                return .failure(code: .unavailable, message: String(localized: "Clipboard permission or system state prevented resuming capture.", bundle: L10n.bundle))
            }
            if isLibraryLocked {
                return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before resuming capture via automation.", bundle: L10n.bundle))
            }
            return .failure(code: .consentDisabled, message: String(localized: "Automation resume was revoked before completing.", bundle: L10n.bundle))
        } catch {
            fail(error)
            return .failure(code: .storageFailed, message: String(localized: "Could not persist resumed capture state.", bundle: L10n.bundle))
        }
    }

    func automationSaveText(_ text: String, intoStackNamed stackName: String?, invocation: AutomationInvocationSnapshot? = nil) async -> AutomationOutcome {
        let startWriteGen = invocation?.writeGen ?? automationWriteGeneration
        let startAccessGen = invocation?.accessGen ?? accessGeneration
        let startSuspGen = invocation?.suspensionGen ?? suspensionGeneration
        let startMutGen = invocation?.mutationGen ?? mutationAuthorizationGeneration
        guard (invocation?.writeAuthorizedAtReceipt ?? true),
              effectiveAutomationWriteAuthorized,
              automationWriteGeneration == startWriteGen else {
            return .failure(code: .consentDisabled, message: String(localized: "Write automation is turned off in Winnel Settings › Privacy.", bundle: L10n.bundle))
        }
        guard !(invocation?.lockedAtReceipt ?? false), !isLibraryLocked else {
            return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before saving clips via automation.", bundle: L10n.bundle))
        }
        guard (invocation?.libraryReadyAtReceipt ?? true),
              (invocation?.recoveryClearAtReceipt ?? true),
              !(invocation?.suspendedAtReceipt ?? false),
              !(invocation?.shuttingDownAtReceipt ?? false),
              libraryReady, !editsLocked, !lifecycleSuspended, !shuttingDown, recoveryMessage == nil,
              accessGeneration == startAccessGen, suspensionGeneration == startSuspGen, mutationAuthorizationGeneration == startMutGen else {
            return .failure(code: .suspendedOrRecovery, message: String(localized: "Winnel cannot save clips while suspended or in recovery.", bundle: L10n.bundle))
        }
        let captureLimit = min(max(1, enforcementSettings.captureByteLimit), CapturePolicy.maxByteLimit)
        guard !text.isEmpty else {
            return .failure(code: .invalidArgument, message: String(localized: "Cannot save empty text.", bundle: L10n.bundle))
        }
        guard text.utf8.count <= captureLimit else {
            return .failure(code: .invalidArgument, message: String(localized: "Text exceeds Winnel's capture size limit.", bundle: L10n.bundle))
        }
        guard !automationSaveInFlight else {
            return .failure(code: .rateLimited, message: String(localized: "Another automation save is already in progress.", bundle: L10n.bundle))
        }
        guard WinnelAutomationBridge.shared.checkAndRecordSaveRateLimit() else {
            return .failure(code: .rateLimited, message: String(localized: "Automation save rate limit exceeded (30 per minute).", bundle: L10n.bundle))
        }
        automationSaveInFlight = true
        defer { automationSaveInFlight = false }
        let targetStackID: UUID?
        let expectedStackExactName: String?
        if let providedStackName = stackName {
            guard providedStackName.utf8.count <= WinnelAutomationBridge.maxStackNameUTF8Bytes else {
                return .failure(code: .invalidArgument, message: String(localized: "Stack name exceeds the 1,024-byte automation limit.", bundle: L10n.bundle))
            }
            let rawName = providedStackName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawName.isEmpty else {
                return .failure(code: .invalidArgument, message: String(localized: "Stack name cannot be blank.", bundle: L10n.bundle))
            }
            let exactMatches = state.stacks.filter { $0.name == rawName }
            if exactMatches.count > 1 {
                return .failure(code: .invalidArgument, message: String(localized: "Multiple saved stacks share that exact name. Use a unique exact stack name.", bundle: L10n.bundle))
            }
            guard let found = exactMatches.first else {
                return .failure(code: .notFound, message: String(localized: "No saved stack with that exact name was found.", bundle: L10n.bundle))
            }
            targetStackID = found.id
            expectedStackExactName = rawName
        } else {
            targetStackID = nil
            expectedStackExactName = nil
        }
        guard let repository else {
            return .failure(code: .unavailable, message: String(localized: "Winnel repository is unavailable.", bundle: L10n.bundle))
        }
        enum SavePrepOutcome: Sendable {
            case ready(ClipPayload)
            case invalidText
            case tooLarge
            case secretMatched
        }
        let receiptSecret = invocation?.secretIgnoreAtReceipt
        let prepOutcome: SavePrepOutcome = (try? await detachedContent {
            guard !text.unicodeScalars.contains(where: { $0.value == 0 }) else {
                return .invalidText
            }
            let built = ClipPayload(representations: [
                PayloadRepresentation(type: "public.utf8-plain-text", data: Data(text.utf8))
            ])
            guard let size = CapturePolicy().serializedSize(built), size <= captureLimit else {
                return .tooLarge
            }
            if let receiptSecret, receiptSecret.isActive, receiptSecret.matches(text) {
                return .secretMatched
            }
            return .ready(built)
        }) ?? .invalidText
        guard effectiveAutomationWriteAuthorized,
              automationWriteGeneration == startWriteGen,
              !isLibraryLocked, !editsLocked, !lifecycleSuspended, !shuttingDown, recoveryMessage == nil,
              accessGeneration == startAccessGen,
              suspensionGeneration == startSuspGen,
              mutationAuthorizationGeneration == startMutGen else {
            if isLibraryLocked {
                return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before saving clips via automation.", bundle: L10n.bundle))
            }
            return .failure(code: .consentDisabled, message: String(localized: "Automation save was revoked before completing.", bundle: L10n.bundle))
        }
        let payload: ClipPayload
        switch prepOutcome {
        case .ready(let built): payload = built
        case .invalidText:
            return .failure(code: .invalidArgument, message: String(localized: "Text is empty or contains invalid NUL characters.", bundle: L10n.bundle))
        case .tooLarge:
            return .failure(code: .invalidArgument, message: String(localized: "Text exceeds Winnel's capture size limit.", bundle: L10n.bundle))
        case .secretMatched:
            return .failure(code: .secretBlocked, message: String(localized: "Text matched an active privacy ignore rule and was not saved.", bundle: L10n.bundle))
        }
        var boundSecretConfig = currentSecretIgnoreConfiguration()
        var secretRev = boundSecretConfig.revision
        var secretRescans = 0
        while true {
            let secretConfig = currentSecretIgnoreConfiguration()
            boundSecretConfig = secretConfig
            secretRev = secretConfig.revision
            if secretConfig.isActive {
                let matched = (try? await detachedContent { secretConfig.matches(text) }) ?? true
                guard effectiveAutomationWriteAuthorized,
                      automationWriteGeneration == startWriteGen,
                      !isLibraryLocked, !editsLocked, !lifecycleSuspended, !shuttingDown, recoveryMessage == nil,
                      accessGeneration == startAccessGen,
                      suspensionGeneration == startSuspGen,
                      mutationAuthorizationGeneration == startMutGen else {
                    if isLibraryLocked {
                        return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before saving clips via automation.", bundle: L10n.bundle))
                    }
                    return .failure(code: .consentDisabled, message: String(localized: "Automation save was revoked before completing.", bundle: L10n.bundle))
                }
                if matched {
                    return .failure(code: .secretBlocked, message: String(localized: "Text matched an active privacy ignore rule and was not saved.", bundle: L10n.bundle))
                }
            }
            if currentSecretIgnoreConfiguration().revision == secretRev { break }
            secretRescans += 1
            guard secretRescans <= 2 else {
                return .failure(code: .secretBlocked, message: String(localized: "Privacy rules changed repeatedly while saving text. Try again.", bundle: L10n.bundle))
            }
        }
        let verifiedSecretRev = secretRev
        let verifiedSecretConfig = boundSecretConfig
        let source = SourceApplication(bundleIdentifier: "org.madeordinary.winnel.automation", name: "Local Automation", confidence: .established)
        let ids = queue?.retainedIDs ?? []
        do {
            let (snapshot, batchResult) = try await repository.insertExplicitBatch(
                [.external(payload: payload, source: source)],
                intoStackID: targetStackID,
                expectedStackExactName: expectedStackExactName,
                now: nil,
                sessionIDs: ids,
                additionalSecretIgnore: verifiedSecretConfig,
                isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return !self.isLibraryLocked
                            && !self.editsLocked
                            && !self.lifecycleSuspended
                            && !self.shuttingDown
                            && self.recoveryMessage == nil
                            && self.effectiveAutomationWriteAuthorized
                            && self.automationWriteGeneration == startWriteGen
                            && self.accessGeneration == startAccessGen
                            && self.suspensionGeneration == startSuspGen
                            && self.mutationAuthorizationGeneration == startMutGen
                            && self.currentSecretIgnoreConfiguration().revision == verifiedSecretRev
                    }
                }
            )
            apply(snapshot)
            if snapshot.warning {
                return .failure(code: .storageFailed, message: String(localized: "Clip saved, but cleanup failed.", bundle: L10n.bundle))
            }
            guard effectiveAutomationWriteAuthorized,
                  automationWriteGeneration == startWriteGen,
                  !isLibraryLocked, !editsLocked, !lifecycleSuspended, !shuttingDown, recoveryMessage == nil,
                  accessGeneration == startAccessGen,
                  suspensionGeneration == startSuspGen,
                  mutationAuthorizationGeneration == startMutGen else {
                // Persistence already succeeded; keep the clip ID private while warning the caller
                // that the save already committed so blind retries will not create duplicate clips.
                if isLibraryLocked {
                    return .failure(code: .libraryLocked, message: String(localized: "Clip was saved, but Winnel locked before the clip ID could be returned. Do not retry blindly to avoid duplicates.", bundle: L10n.bundle))
                }
                return .failure(code: .consentDisabled, message: String(localized: "Clip was saved, but automation access changed before the clip ID could be returned. Do not retry blindly to avoid duplicates.", bundle: L10n.bundle))
            }
            guard let savedID = batchResult.insertedItemIDs.first else {
                return .failure(code: .storageFailed, message: String(localized: "Clip could not be saved.", bundle: L10n.bundle))
            }
            return .success(savedID.uuidString)
        } catch DropShelfError.secretMatched {
            return .failure(code: .secretBlocked, message: String(localized: "Text matched an active privacy ignore rule and was not saved.", bundle: L10n.bundle))
        } catch DropShelfError.emptyEntry {
            return .failure(code: .invalidArgument, message: String(localized: "Text is empty or contains invalid NUL characters.", bundle: L10n.bundle))
        } catch LibraryError.captureTooLarge {
            return .failure(code: .invalidArgument, message: String(localized: "Text exceeds Winnel's capture size limit.", bundle: L10n.bundle))
        } catch LibraryError.missingStack {
            return .failure(code: .notFound, message: String(localized: "Target saved stack is no longer available or became ambiguous.", bundle: L10n.bundle))
        } catch VaultError.storageLimit, LibraryError.savedStorageFull, LibraryError.manifestTooLarge {
            return .failure(code: .storageFailed, message: String(localized: "Managed storage is full.", bundle: L10n.bundle))
        } catch let transition as RepositoryTransitionError {
            apply(transition.snapshot)
            if !(transition.cause is CancellationError) {
                fail(transition.cause, incompleteOperation: transition.incompleteOperation)
                return .failure(code: .storageFailed, message: String(localized: "Storage error while saving clip.", bundle: L10n.bundle))
            }
            return .failure(code: .consentDisabled, message: String(localized: "Automation save was revoked before completing.", bundle: L10n.bundle))
        } catch is CancellationError {
            if isLibraryLocked {
                return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before saving clips via automation.", bundle: L10n.bundle))
            }
            if currentSecretIgnoreConfiguration().revision != verifiedSecretRev {
                return .failure(code: .secretBlocked, message: String(localized: "Privacy rules changed before text could be saved. Try again.", bundle: L10n.bundle))
            }
            return .failure(code: .consentDisabled, message: String(localized: "Automation save was revoked before completing.", bundle: L10n.bundle))
        } catch {
            fail(error)
            return .failure(code: .storageFailed, message: String(localized: "Could not save clip.", bundle: L10n.bundle))
        }
    }

    func automationCopyLatestClip(invocation: AutomationInvocationSnapshot? = nil) async -> AutomationOutcome {
        let startClipboardGen = invocation?.clipboardGen ?? automationClipboardGeneration
        let startAccessGen = invocation?.accessGen ?? accessGeneration
        let startSuspGen = invocation?.suspensionGen ?? suspensionGeneration
        let startContentGen = invocation?.contentGen ?? contentGeneration
        let expectedWriteChangeCount = invocation?.sampledClipboardChangeCount ?? pasteboardService.changeCount
        guard (invocation?.clipboardAuthorizedAtReceipt ?? true),
              effectiveAutomationClipboardAuthorized,
              automationClipboardGeneration == startClipboardGen else {
            return .failure(code: .consentDisabled, message: String(localized: "Clipboard automation is turned off in Winnel Settings › Privacy.", bundle: L10n.bundle))
        }
        guard !(invocation?.lockedAtReceipt ?? false), !isLibraryLocked else {
            return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before copying via automation.", bundle: L10n.bundle))
        }
        guard (invocation?.libraryReadyAtReceipt ?? true),
              (invocation?.recoveryClearAtReceipt ?? true),
              !(invocation?.suspendedAtReceipt ?? false),
              !(invocation?.shuttingDownAtReceipt ?? false),
              libraryReady, !editsLocked, !lifecycleSuspended, !shuttingDown, recoveryMessage == nil,
              accessGeneration == startAccessGen, suspensionGeneration == startSuspGen, contentGeneration == startContentGen else {
            return .failure(code: .suspendedOrRecovery, message: String(localized: "Winnel cannot copy while suspended or in recovery.", bundle: L10n.bundle))
        }
        let eligibilityNow = nowProvider()
        guard let latest = indexCache.allSorted.first(where: { isOrdinarilyEligibleStrict($0, at: eligibilityNow, savedIDs: indexCache.savedIDs) }),
              let repository else {
            return .failure(code: .notFound, message: String(localized: "No clips available to copy.", bundle: L10n.bundle))
        }
        let expectedOccurrence = latest.occurrenceToken
        let token: Int
        let explicitCancelGen: Int
        var acquiredLocalSlot = false
        if let inv = invocation {
            guard inv.claimedClipboardAtReceipt, let receiptToken = inv.clipboardToken else {
                return .failure(code: .consentDisabled, message: String(localized: "Clipboard automation was not authorized when the command arrived.", bundle: L10n.bundle))
            }
            token = receiptToken
            explicitCancelGen = inv.explicitClipboardCancelGen
            guard ownsClipboard(token), explicitClipboardCancellationGeneration == explicitCancelGen else {
                return .failure(code: .consentDisabled, message: String(localized: "Automation copy was superseded before starting.", bundle: L10n.bundle))
            }
        } else {
            // Check rate limit & single-flight BEFORE claiming the clipboard so rejected calls
            // never cancel a foreground user copy or paste.
            switch WinnelAutomationBridge.shared.tryAcquireClipboardSlot() {
            case .acquired:
                acquiredLocalSlot = true
            case .inFlight:
                return .failure(code: .rateLimited, message: String(localized: "Another clipboard automation command is already in progress.", bundle: L10n.bundle))
            case .rateLimited:
                return .failure(code: .rateLimited, message: String(localized: "Clipboard automation rate limit exceeded (60 per minute).", bundle: L10n.bundle))
            }
            cancelPendingClipboardAction()
            token = claimClipboard()
            explicitCancelGen = explicitClipboardCancellationGeneration
        }
        defer {
            if acquiredLocalSlot { WinnelAutomationBridge.shared.releaseClipboardSlot() }
        }
        do {
            guard let payload = try await repository.payloadIfLive(
                latest.id,
                requireOrdinarilyEligible: true,
                isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        let live = self.state.items.first(where: { $0.id == latest.id })
                        return self.ownsClipboard(token)
                            && self.explicitClipboardCancellationGeneration == explicitCancelGen
                            && self.effectiveAutomationClipboardAuthorized
                            && self.automationClipboardGeneration == startClipboardGen
                            && self.accessGeneration == startAccessGen
                            && self.suspensionGeneration == startSuspGen
                            && self.contentGeneration == startContentGen
                            && live?.occurrenceToken == expectedOccurrence
                            && (live.map { self.isOrdinarilyEligibleStrict($0) } ?? false)
                            && !self.isLibraryLocked && !self.editsLocked && !self.lifecycleSuspended && !self.shuttingDown && self.recoveryMessage == nil
                    }
                }
            ) else {
                return .failure(code: .notFound, message: String(localized: "Latest clip is no longer available.", bundle: L10n.bundle))
            }
            guard let validatedPayload = try await detachedContent({ PasteboardService.ValidatedOutboundPayload(payload: payload) }) else {
                return .failure(code: .storageFailed, message: String(localized: "Could not write clip to clipboard.", bundle: L10n.bundle))
            }
            let liveBeforeWrite = state.items.first(where: { $0.id == latest.id })
            guard ownsClipboard(token),
                  explicitClipboardCancellationGeneration == explicitCancelGen,
                  effectiveAutomationClipboardAuthorized,
                  automationClipboardGeneration == startClipboardGen,
                  accessGeneration == startAccessGen,
                  suspensionGeneration == startSuspGen,
                  contentGeneration == startContentGen,
                  liveBeforeWrite?.occurrenceToken == expectedOccurrence,
                  (liveBeforeWrite.map { isOrdinarilyEligibleStrict($0) } ?? false),
                  !isLibraryLocked, !editsLocked, !lifecycleSuspended, !shuttingDown, recoveryMessage == nil else {
                if isLibraryLocked {
                    return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before copying via automation.", bundle: L10n.bundle))
                }
                if liveBeforeWrite == nil || liveBeforeWrite?.occurrenceToken != expectedOccurrence || !(liveBeforeWrite.map { isOrdinarilyEligibleStrict($0) } ?? false) {
                    return .failure(code: .notFound, message: String(localized: "Latest clip is no longer available.", bundle: L10n.bundle))
                }
                return .failure(code: .consentDisabled, message: String(localized: "Automation copy was revoked before writing clipboard.", bundle: L10n.bundle))
            }
            guard pasteboardService.changeCount == expectedWriteChangeCount else {
                return .failure(code: .unavailable, message: String(localized: "Clipboard changed before automation copy could complete.", bundle: L10n.bundle))
            }
            guard pasteboardService.writeIfChangeCountMatches(validatedPayload, expectedChangeCount: expectedWriteChangeCount) else {
                if pasteboardService.changeCount != expectedWriteChangeCount {
                    return .failure(code: .unavailable, message: String(localized: "Clipboard changed before automation copy could complete.", bundle: L10n.bundle))
                }
                return .failure(code: .storageFailed, message: String(localized: "Could not write clip to clipboard.", bundle: L10n.bundle))
            }
            markRecentlyCopied(latest.id)
            return .success(latest.id.uuidString)
        } catch is CancellationError {
            if isLibraryLocked {
                return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before copying via automation.", bundle: L10n.bundle))
            }
            return .failure(code: .consentDisabled, message: String(localized: "Automation copy was revoked before reading payload.", bundle: L10n.bundle))
        } catch {
            if Self.makesLibraryUnreadable(error) { fail(error) }
            return .failure(code: .storageFailed, message: String(localized: "Could not read latest clip payload.", bundle: L10n.bundle))
        }
    }

    func automationRunSnippet(named rawTitle: String, invocation: AutomationInvocationSnapshot? = nil) async -> AutomationOutcome {
        let startClipboardGen = invocation?.clipboardGen ?? automationClipboardGeneration
        let startAccessGen = invocation?.accessGen ?? accessGeneration
        let startSuspGen = invocation?.suspensionGen ?? suspensionGeneration
        let expectedWriteChangeCount = invocation?.sampledClipboardChangeCount ?? pasteboardService.changeCount
        guard (invocation?.clipboardAuthorizedAtReceipt ?? true),
              effectiveAutomationClipboardAuthorized,
              automationClipboardGeneration == startClipboardGen else {
            return .failure(code: .consentDisabled, message: String(localized: "Clipboard automation is turned off in Winnel Settings › Privacy.", bundle: L10n.bundle))
        }
        guard !(invocation?.lockedAtReceipt ?? false), !isLibraryLocked else {
            return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before running snippets via automation.", bundle: L10n.bundle))
        }
        guard (invocation?.libraryReadyAtReceipt ?? true),
              (invocation?.recoveryClearAtReceipt ?? true),
              !(invocation?.suspendedAtReceipt ?? false),
              !(invocation?.shuttingDownAtReceipt ?? false),
              libraryReady, !editsLocked, !lifecycleSuspended, !shuttingDown, recoveryMessage == nil,
              accessGeneration == startAccessGen, suspensionGeneration == startSuspGen else {
            return .failure(code: .suspendedOrRecovery, message: String(localized: "Winnel cannot run snippets while suspended or in recovery.", bundle: L10n.bundle))
        }
        guard rawTitle.utf8.count <= WinnelAutomationBridge.maxSnippetNameUTF8Bytes else {
            return .failure(code: .invalidArgument, message: String(localized: "Snippet title exceeds the 1,024-byte automation limit.", bundle: L10n.bundle))
        }
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(code: .invalidArgument, message: String(localized: "Expected a snippet title.", bundle: L10n.bundle))
        }
        let exactMatches = state.effectiveSnippets.filter { $0.title == trimmed }
        if exactMatches.count > 1 {
            return .failure(code: .invalidArgument, message: String(localized: "Multiple saved snippets share that exact title. Use a unique exact snippet title.", bundle: L10n.bundle))
        }
        guard let snippet = exactMatches.first, let repository else {
            return .failure(code: .notFound, message: String(localized: "No saved snippet with that exact title was found.", bundle: L10n.bundle))
        }
        guard let tokens = try? SnippetRenderer.tokenize(snippet.body) else {
            return .failure(code: .invalidArgument, message: String(localized: "Snippet template could not be parsed.", bundle: L10n.bundle))
        }
        if !SnippetRenderer.promptNames(in: tokens).isEmpty {
            return .failure(code: .interactivePromptUnsupported, message: String(localized: "Snippets with interactive {{prompt:...}} placeholders cannot run headlessly via automation.", bundle: L10n.bundle))
        }
        let needsClipboard = tokens.contains(.clipboard)
        // Use the receipt-time clipboard change count captured synchronously at the Apple Event
        // boundary (or synchronously here for direct callers) so a copy arriving between command
        // receipt and task execution can never be treated as the original input or overwritten.
        let sampledInvocationChangeCount: Int? = needsClipboard ? expectedWriteChangeCount : nil
        let token: Int
        let explicitCancelGen: Int
        var acquiredLocalSlot = false
        if let inv = invocation {
            guard inv.claimedClipboardAtReceipt, let receiptToken = inv.clipboardToken else {
                return .failure(code: .consentDisabled, message: String(localized: "Clipboard automation was not authorized when the command arrived.", bundle: L10n.bundle))
            }
            token = receiptToken
            explicitCancelGen = inv.explicitClipboardCancelGen
            guard ownsClipboard(token), explicitClipboardCancellationGeneration == explicitCancelGen else {
                return .failure(code: .consentDisabled, message: String(localized: "Automation snippet execution was superseded before starting.", bundle: L10n.bundle))
            }
        } else {
            switch WinnelAutomationBridge.shared.tryAcquireClipboardSlot() {
            case .acquired:
                acquiredLocalSlot = true
            case .inFlight:
                return .failure(code: .rateLimited, message: String(localized: "Another clipboard automation command is already in progress.", bundle: L10n.bundle))
            case .rateLimited:
                return .failure(code: .rateLimited, message: String(localized: "Clipboard automation rate limit exceeded (60 per minute).", bundle: L10n.bundle))
            }
            cancelPendingClipboardAction()
            token = claimClipboard()
            explicitCancelGen = explicitClipboardCancellationGeneration
        }
        defer {
            if acquiredLocalSlot { WinnelAutomationBridge.shared.releaseClipboardSlot() }
        }

        func isAuthorized() -> Bool {
            ownsClipboard(token)
                && explicitClipboardCancellationGeneration == explicitCancelGen
                && effectiveAutomationClipboardAuthorized
                && automationClipboardGeneration == startClipboardGen
                && accessGeneration == startAccessGen
                && suspensionGeneration == startSuspGen
                && !isLibraryLocked && !editsLocked && !lifecycleSuspended && !shuttingDown && recoveryMessage == nil
        }

        let initialLive = await repository.snippetMatchesInFIFO(
            snippet,
            requiringUniqueExactTitle: trimmed,
            isStillAuthorized: { [weak self] in
                await MainActor.run {
                    guard let self else { return false }
                    return self.ownsClipboard(token)
                        && self.explicitClipboardCancellationGeneration == explicitCancelGen
                        && self.effectiveAutomationClipboardAuthorized
                        && self.automationClipboardGeneration == startClipboardGen
                        && self.accessGeneration == startAccessGen
                        && self.suspensionGeneration == startSuspGen
                        && !self.isLibraryLocked && !self.editsLocked && !self.lifecycleSuspended && !self.shuttingDown && self.recoveryMessage == nil
                }
            }
        )
        guard isAuthorized() else {
            if isLibraryLocked {
                return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before running snippets via automation.", bundle: L10n.bundle))
            }
            return .failure(code: .consentDisabled, message: String(localized: "Automation snippet execution was revoked before starting.", bundle: L10n.bundle))
        }
        guard initialLive else {
            return .failure(code: .notFound, message: String(localized: "Snippet changed, became ambiguous, or was deleted before execution.", bundle: L10n.bundle))
        }

        let receiptExclusions = invocation?.excludedBundleIDsAtReceipt
            ?? state.settings.excludedBundleIdentifiers.union(enforcementSettings.excludedBundleIdentifiers)
        func effectiveSnippetExclusions() -> Set<String> {
            receiptExclusions
                .union(state.settings.excludedBundleIdentifiers)
                .union(enforcementSettings.excludedBundleIdentifiers)
        }
        var clipboardText: String? = nil
        var readChangeCount: Int? = nil
        var secretPolicyRevAtRead: UInt64 = currentSecretIgnoreConfiguration().revision
        if needsClipboard, let invocationChangeCount = sampledInvocationChangeCount {
            if monitor.hasPendingRead && monitor.state == .active {
                await monitor.waitForSettledProvenance(changeCount: invocationChangeCount)
            }
            guard isAuthorized() else {
                if isLibraryLocked {
                    return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before running snippets via automation.", bundle: L10n.bundle))
                }
                return .failure(code: .consentDisabled, message: String(localized: "Automation snippet execution was revoked before reading clipboard.", bundle: L10n.bundle))
            }
            guard pasteboardService.changeCount == invocationChangeCount else {
                return .failure(code: .unavailable, message: String(localized: "Clipboard changed before snippet could read it.", bundle: L10n.bundle))
            }
            guard monitor.permitsSnippetClipboard(changeCount: invocationChangeCount, currentExclusions: effectiveSnippetExclusions()) else {
                return .failure(code: .secretBlocked, message: String(localized: "Current clipboard cannot be inserted into {{clipboard}} under active privacy rules.", bundle: L10n.bundle))
            }
            let readResult = await monitor.readPlainTextForSnippet(
                expectedChangeCount: invocationChangeCount,
                maxUTF8Bytes: SnippetRenderer.defaultMaxOutputUTF8Bytes
            )
            guard isAuthorized() else {
                if isLibraryLocked {
                    return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before running snippets via automation.", bundle: L10n.bundle))
                }
                return .failure(code: .consentDisabled, message: String(localized: "Automation snippet execution was revoked while reading clipboard.", bundle: L10n.bundle))
            }
            switch readResult {
            case let .text(value, count):
                let secretConfig = currentSecretIgnoreConfiguration()
                let receiptSecret = invocation?.secretIgnoreAtReceipt
                secretPolicyRevAtRead = secretConfig.revision
                if secretConfig.isActive || (receiptSecret?.isActive == true) {
                    let matched = (try? await detachedContent {
                        (secretConfig.isActive && secretConfig.matches(value))
                            || (receiptSecret?.isActive == true && receiptSecret?.matches(value) == true)
                    }) ?? true
                    guard isAuthorized() else {
                        if isLibraryLocked {
                            return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before running snippets via automation.", bundle: L10n.bundle))
                        }
                        return .failure(code: .consentDisabled, message: String(localized: "Automation snippet execution was revoked before writing clipboard.", bundle: L10n.bundle))
                    }
                    if matched {
                        return .failure(code: .secretBlocked, message: String(localized: "Current clipboard matched a privacy ignore rule and could not be substituted into the snippet.", bundle: L10n.bundle))
                    }
                }
                clipboardText = value
                readChangeCount = count
            case .blockedMarker:
                return .failure(code: .secretBlocked, message: String(localized: "Current clipboard is marked private or self-written.", bundle: L10n.bundle))
            case .permissionDenied, .permissionRequired:
                refreshClipboardAccessStatus()
                return .failure(code: .unavailable, message: String(localized: "Clipboard access is unavailable for {{clipboard}}.", bundle: L10n.bundle))
            case .oversized, .changed, .unavailable:
                return .failure(code: .unavailable, message: String(localized: "Current clipboard plain text is unavailable for {{clipboard}}.", bundle: L10n.bundle))
            }
        }

        let capturedClipboard = clipboardText
        let now = Date()
        let renderedPayload: PasteboardService.ValidatedOutboundPayload?
        do {
            renderedPayload = try await detachedContent {
                let rendered = try SnippetRenderer.render(
                    tokens: tokens,
                    context: SnippetRenderContext(now: now, clipboardPlainText: capturedClipboard, promptValues: [:])
                )
                let built = ClipPayload(representations: [
                    PayloadRepresentation(type: "public.utf8-plain-text", data: Data(rendered.utf8))
                ])
                return PasteboardService.ValidatedOutboundPayload(payload: built)
            }
        } catch {
            return .failure(code: .invalidArgument, message: String(localized: "Snippet output exceeded the allowed size limit.", bundle: L10n.bundle))
        }
        guard isAuthorized() else {
            if isLibraryLocked {
                return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before running snippets via automation.", bundle: L10n.bundle))
            }
            return .failure(code: .consentDisabled, message: String(localized: "Automation snippet execution was revoked before writing clipboard.", bundle: L10n.bundle))
        }
        guard let validatedPayload = renderedPayload else {
            return .failure(code: .invalidArgument, message: String(localized: "Snippet output exceeded the allowed size limit.", bundle: L10n.bundle))
        }

        // Converge against any Secret Ignore Policy changes BEFORE the final authoritative FIFO
        // snippet check so ZERO suspension occurs between final validation and clipboard write.
        if needsClipboard, let text = clipboardText {
            var rescans = 0
            while currentSecretIgnoreConfiguration().revision != secretPolicyRevAtRead {
                guard rescans < 2 else {
                    return .failure(code: .secretBlocked, message: String(localized: "Privacy rules changed repeatedly while running snippet. Try again.", bundle: L10n.bundle))
                }
                rescans += 1
                let latestSecret = currentSecretIgnoreConfiguration()
                secretPolicyRevAtRead = latestSecret.revision
                if latestSecret.isActive {
                    let matched = (try? await detachedContent { latestSecret.matches(text) }) ?? true
                    guard isAuthorized() else {
                        if isLibraryLocked {
                            return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before running snippets via automation.", bundle: L10n.bundle))
                        }
                        return .failure(code: .consentDisabled, message: String(localized: "Automation snippet execution was revoked before writing clipboard.", bundle: L10n.bundle))
                    }
                    if matched {
                        return .failure(code: .secretBlocked, message: String(localized: "Current clipboard matched a privacy ignore rule and could not be substituted into the snippet.", bundle: L10n.bundle))
                    }
                }
            }
        }
        let verifiedSecretRev = secretPolicyRevAtRead

        let stillLive = await repository.snippetMatchesInFIFO(
            snippet,
            requiringUniqueExactTitle: trimmed,
            isStillAuthorized: { [weak self] in
                await MainActor.run {
                    guard let self else { return false }
                    return self.ownsClipboard(token)
                        && self.explicitClipboardCancellationGeneration == explicitCancelGen
                        && self.effectiveAutomationClipboardAuthorized
                        && self.automationClipboardGeneration == startClipboardGen
                        && self.accessGeneration == startAccessGen
                        && self.suspensionGeneration == startSuspGen
                        && (!needsClipboard || self.currentSecretIgnoreConfiguration().revision == verifiedSecretRev)
                        && !self.isLibraryLocked && !self.editsLocked && !self.lifecycleSuspended && !self.shuttingDown && self.recoveryMessage == nil
                }
            }
        )
        guard isAuthorized() else {
            if isLibraryLocked {
                return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before running snippets via automation.", bundle: L10n.bundle))
            }
            return .failure(code: .consentDisabled, message: String(localized: "Automation snippet execution was revoked before writing clipboard.", bundle: L10n.bundle))
        }
        guard !needsClipboard || currentSecretIgnoreConfiguration().revision == verifiedSecretRev else {
            return .failure(code: .secretBlocked, message: String(localized: "Privacy rules changed before snippet could write clipboard. Try again.", bundle: L10n.bundle))
        }
        guard stillLive else {
            return .failure(code: .notFound, message: String(localized: "Snippet changed, became ambiguous, or was deleted before execution.", bundle: L10n.bundle))
        }

        if let expectedWriteCount = readChangeCount {
            guard monitor.permitsSnippetClipboard(changeCount: expectedWriteCount, currentExclusions: effectiveSnippetExclusions()) else {
                return .failure(code: .secretBlocked, message: String(localized: "Current clipboard cannot be inserted into {{clipboard}} under active privacy rules.", bundle: L10n.bundle))
            }
            switch pasteboardService.writeIfUnchanged(validatedPayload, expectedChangeCount: expectedWriteCount, permissionOverride: monitor.currentPermissionStatus()) {
            case .written:
                return .success(snippet.id.uuidString)
            case .changed:
                return .failure(code: .unavailable, message: String(localized: "Clipboard changed before snippet could be copied.", bundle: L10n.bundle))
            case .blockedMarker:
                return .failure(code: .secretBlocked, message: String(localized: "Current clipboard is marked private or self-written.", bundle: L10n.bundle))
            case .permissionDenied, .permissionRequired:
                refreshClipboardAccessStatus()
                return .failure(code: .unavailable, message: String(localized: "Clipboard access is unavailable for {{clipboard}}.", bundle: L10n.bundle))
            case .writeFailed:
                return .failure(code: .storageFailed, message: String(localized: "Could not write rendered snippet to clipboard.", bundle: L10n.bundle))
            }
        } else {
            guard pasteboardService.changeCount == expectedWriteChangeCount else {
                return .failure(code: .unavailable, message: String(localized: "Clipboard changed before snippet could be copied.", bundle: L10n.bundle))
            }
            guard pasteboardService.writeIfChangeCountMatches(validatedPayload, expectedChangeCount: expectedWriteChangeCount) else {
                if pasteboardService.changeCount != expectedWriteChangeCount {
                    return .failure(code: .unavailable, message: String(localized: "Clipboard changed before snippet could be copied.", bundle: L10n.bundle))
                }
                return .failure(code: .storageFailed, message: String(localized: "Could not write rendered snippet to clipboard.", bundle: L10n.bundle))
            }
            return .success(snippet.id.uuidString)
        }
    }

    func automationSearchClips(query: String, limit rawLimit: Int, invocation: AutomationInvocationSnapshot? = nil) async -> AutomationOutcome {
        let startReadGen = invocation?.readGen ?? automationReadGeneration
        let startAccessGen = invocation?.accessGen ?? accessGeneration
        let startSuspGen = invocation?.suspensionGen ?? suspensionGeneration
        let startContentGen = invocation?.contentGen ?? contentGeneration
        guard (invocation?.readAuthorizedAtReceipt ?? true),
              effectiveAutomationReadAuthorized,
              automationReadGeneration == startReadGen else {
            return .failure(code: .consentDisabled, message: String(localized: "Read automation is turned off in Winnel Settings › Privacy.", bundle: L10n.bundle))
        }
        guard !(invocation?.lockedAtReceipt ?? false), !isLibraryLocked else {
            return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before searching via automation.", bundle: L10n.bundle))
        }
        guard (invocation?.libraryReadyAtReceipt ?? true),
              (invocation?.recoveryClearAtReceipt ?? true),
              !(invocation?.suspendedAtReceipt ?? false),
              !(invocation?.shuttingDownAtReceipt ?? false),
              libraryReady, !editsLocked, !lifecycleSuspended, !shuttingDown, recoveryMessage == nil,
              accessGeneration == startAccessGen, suspensionGeneration == startSuspGen, contentGeneration == startContentGen else {
            return .failure(code: .suspendedOrRecovery, message: String(localized: "Winnel cannot search while suspended or in recovery.", bundle: L10n.bundle))
        }
        guard query.utf8.count <= WinnelAutomationBridge.maxSearchQueryUTF8Bytes else {
            return .failure(code: .invalidArgument, message: String(localized: "Search query exceeds the 1,024-byte automation limit.", bundle: L10n.bundle))
        }
        guard !automationSearchInFlight else {
            return .failure(code: .rateLimited, message: String(localized: "Another automation search is already in progress.", bundle: L10n.bundle))
        }
        guard WinnelAutomationBridge.shared.checkAndRecordSearchRateLimit() else {
            return .failure(code: .rateLimited, message: String(localized: "Automation search rate limit exceeded (60 per minute).", bundle: L10n.bundle))
        }
        guard let repository else {
            return .failure(code: .unavailable, message: String(localized: "Winnel repository is unavailable.", bundle: L10n.bundle))
        }
        automationSearchInFlight = true
        defer { automationSearchInFlight = false }
        let limit = min(max(1, rawLimit), 50)
        do {
            let matches = try await repository.search(
                query,
                isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return self.effectiveAutomationReadAuthorized
                            && self.automationReadGeneration == startReadGen
                            && self.accessGeneration == startAccessGen
                            && self.suspensionGeneration == startSuspGen
                            && self.contentGeneration == startContentGen
                            && !self.isLibraryLocked && !self.editsLocked && !self.lifecycleSuspended && !self.shuttingDown && self.recoveryMessage == nil
                    }
                }
            )
            guard effectiveAutomationReadAuthorized,
                  automationReadGeneration == startReadGen,
                  accessGeneration == startAccessGen,
                  suspensionGeneration == startSuspGen,
                  contentGeneration == startContentGen,
                  !isLibraryLocked, !editsLocked, !lifecycleSuspended, !shuttingDown, recoveryMessage == nil else {
                if isLibraryLocked {
                    return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before searching via automation.", bundle: L10n.bundle))
                }
                return .failure(code: .consentDisabled, message: String(localized: "Automation search was revoked before returning results.", bundle: L10n.bundle))
            }
            struct ResultRow: Encodable {
                let id: String
                let kind: String
                let title: String?
                let preview: String
                let isPinned: Bool
                let copiedAt: String
            }
            let formatter = ISO8601DateFormatter()
            let projectNow = nowProvider()
            // Require the clip to still be live in `indexCache.itemsByID` with matching occurrence
            // and projected metadata (never falling back to an evicted clip or stale cached metadata
            // when the repository has newer edits not yet applied to `indexCache`).
            let eligibleMatches: [ClipboardItem] = matches.compactMap { match in
                guard let live = indexCache.itemsByID[match.id],
                      live.occurrenceToken == match.occurrenceToken,
                      live.title == match.title,
                      live.textPreview == match.textPreview,
                      live.isPinned == match.isPinned,
                      live.copiedAt == match.copiedAt,
                      live.kind == match.kind,
                      isOrdinarilyEligibleStrict(live, at: projectNow, savedIDs: indexCache.savedIDs) else {
                    return nil
                }
                return live
            }
            let rows = eligibleMatches.prefix(limit).map { item in
                ResultRow(
                    id: item.id.uuidString,
                    kind: item.kind.rawValue,
                    title: item.title,
                    preview: String(item.textPreview.prefix(240)),
                    isPinned: item.isPinned,
                    copiedAt: formatter.string(from: item.copiedAt)
                )
            }
            let data = try JSONEncoder().encode(rows)
            return .success(String(data: data, encoding: .utf8) ?? "[]")
        } catch is CancellationError {
            if isLibraryLocked {
                return .failure(code: .libraryLocked, message: String(localized: "Unlock Winnel before searching via automation.", bundle: L10n.bundle))
            }
            return .failure(code: .consentDisabled, message: String(localized: "Automation search was revoked before reading results.", bundle: L10n.bundle))
        } catch {
            if Self.makesLibraryUnreadable(error) { fail(error) }
            return .failure(code: .storageFailed, message: String(localized: "Search failed.", bundle: L10n.bundle))
        }
    }
}

/// Thread-safe delivery gate revoking in-flight outbound Drop Shelf drags immediately when
/// the shelf clears, an entry is removed/purged, or Winnel locks/sleeps/enters recovery.
final class DropShelfDragGate: @unchecked Sendable {
    static let shared = DropShelfDragGate()
    private final class HookBox: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable () -> Void)?
        var value: (@Sendable () -> Void)? {
            get { lock.withLock { handler } }
            set { lock.withLock { handler = newValue } }
        }
    }
    private static let testHookBox = HookBox()
    /// Optional thread-safe test hook invoked between external representation conversion and
    /// final authorization/delivery check in `DropShelfOutboundProviderBuilder`.
    static var beforeExternalCompletionHook: (@Sendable () -> Void)? {
        get { testHookBox.value }
        set { testHookBox.value = newValue }
    }
    static func invokeBeforeExternalCompletionHookIfInstalled() {
        testHookBox.value?()
    }
    private let lock = NSLock()
    private var authorized = false
    private var generation: UInt64 = 0
    private var nowProvider: @Sendable () -> Date = { Date() }
    /// Maps each authorized Drop Shelf entry ID to its optional retention expiry deadline
    /// (`nil` = saved or external entry with no time expiry; non-nil = unsaved recent deadline).
    private var entryDeadlines: [UUID: Date?] = [:]

    func setNowProviderForTesting(_ provider: (@Sendable () -> Date)?) {
        lock.withLock {
            self.nowProvider = provider ?? { Date() }
        }
    }

    func update(authorized: Bool, generation: UInt64, entryDeadlines: [UUID: Date?]) {
        lock.withLock {
            self.authorized = authorized
            self.generation = generation
            self.entryDeadlines = entryDeadlines
        }
    }

    func update(authorized: Bool, generation: UInt64, entryIDs: Set<UUID>) {
        var map: [UUID: Date?] = [:]
        for id in entryIDs { map[id] = .some(nil) }
        update(authorized: authorized, generation: generation, entryDeadlines: map)
    }

    private func isEntryLiveLocked(entryID: UUID, now: Date) -> Bool {
        guard authorized, let deadlineOpt = entryDeadlines[entryID] else { return false }
        if let deadline = deadlineOpt, now >= deadline { return false }
        return true
    }

    func isAuthorized(entryID: UUID, generation expectedGen: UInt64, now: Date? = nil) -> Bool {
        lock.withLock {
            let checkNow = now ?? nowProvider()
            return generation == expectedGen && isEntryLiveLocked(entryID: entryID, now: checkNow)
        }
    }

    func isEntryAuthorized(entryID: UUID, now: Date? = nil) -> Bool {
        lock.withLock {
            let checkNow = now ?? nowProvider()
            return isEntryLiveLocked(entryID: entryID, now: checkNow)
        }
    }

    /// Rechecks BOTH library access (including occurrence & live retention deadline for
    /// library-backed entries) and Drop Shelf entry authorization atomically right before
    /// delivering outbound drag bytes, passing empty `Data()` if revoked or expired.
    func deliverIfAuthorized(
        accessGeneration: UInt64,
        entryID: UUID,
        libraryItemID: UUID? = nil,
        libraryOccurrence: ItemOccurrence? = nil,
        data: Data,
        now: Date? = nil,
        completion: (Data?, Error?) -> Void
    ) {
        let payload: Data = lock.withLock {
            let checkNow = now ?? nowProvider()
            guard isEntryLiveLocked(entryID: entryID, now: checkNow) else { return Data() }
            if let libraryItemID {
                guard WinnelItemDragID.AccessGate.shared.isAuthorized(
                    for: accessGeneration,
                    itemID: libraryItemID,
                    occurrence: libraryOccurrence
                ) else {
                    return Data()
                }
            } else {
                guard WinnelItemDragID.AccessGate.shared.isAuthorized(for: accessGeneration) else {
                    return Data()
                }
            }
            return data
        }
        completion(payload, nil)
    }
}
