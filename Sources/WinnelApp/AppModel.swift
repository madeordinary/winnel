import AppKit
import Combine
import ImageIO
import ServiceManagement
import WinnelCore
import WinnelPlatform
import WinnelStorage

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
    case secretPresetLimitExceeded
    case collectionLimitExceeded
    case metadataLimitExceeded
}

/// Captures the full line-preserving explicit OCR result for an image clip so "Save as Clip"
/// preserves line breaks and communicates truncation accurately instead of re-saving the 4 KiB excerpt.
struct ExplicitOCRResult: Equatable, Sendable {
    let itemID: UUID
    let fingerprint: String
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
        let liveIDs = Set(indexCache.itemsByID.keys)
        fullTextIndex.prune(retaining: liveIDs)
        // Do not prune the content-free OCR attempt ledger against the empty redacted lock state;
        // plaintext OCR text is already wiped by `clearCachedTextOnly()`, and unlock prunes expired items.
        if !isLibraryLocked {
            let liveFingerprints = Dictionary(uniqueKeysWithValues: state.items.map { ($0.id, $0.fingerprint) })
            ocrCache.prune(retaining: liveFingerprints)
        }
        oversizedTruncatedIDs.formIntersection(liveIDs)
        if !attemptedSynthesizedDragOccurrences.isEmpty {
            let liveOccurrences = Set(state.items.map(\.occurrenceToken))
            attemptedSynthesizedDragOccurrences.formIntersection(liveOccurrences)
        }
    }

    private func updateSettingsOnly(_ settings: Settings) {
        suppressIndexCacheRebuild = true
        state.settings = isLibraryLocked ? Self.redactedPresentationState(from: enforcementSettings).settings : settings
        suppressIndexCacheRebuild = false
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
    @Published var status = String(localized: "Capture is off. Enable it when you are ready.", bundle: L10n.bundle)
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
    private var activeExportStackID: UUID?
    private var activeExportItemIDs: Set<UUID> = []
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
                deviceAuthenticator.cancelActiveAuthentication()
                authGeneration &+= 1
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
        shouldDeferBackgroundOCR: @escaping () -> Bool = { VisionTextRecognizer.shouldDeferBackgroundWork() }
    ) {
        precondition(performanceFixture == nil || (fixtureMode && pasteboard?.name.rawValue.hasPrefix("org.madeordinary.winnel.performance.") == true), "Performance data requires its isolated named pasteboard")
        precondition(!fixtureRecovery || (fixtureMode && repository == nil && pasteboard == nil && performanceFixture == nil), "Recovery testing requires its generated temporary vault and named pasteboard")
        self.fullTextIndex = fullTextIndex
        self.textRecognizer = textRecognizer
        self.deviceAuthenticator = deviceAuthenticator
        self.shouldDeferBackgroundOCR = shouldDeferBackgroundOCR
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
    }
    var visibleItems: [ClipboardItem] {
        guard !isLibraryLocked else { return [] }
        if libraryScope == .snippets { return [] }
        var items: [ClipboardItem]
        let hasQuery = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasQuery {
            if case .stack(let stackID) = libraryScope, let stackMembers = indexCache.stackItemsByStackID[stackID] {
                let matched = Set(searchResults.map(\.id))
                items = stackMembers.filter { matched.contains($0.id) }
            } else if case .smartCollection(let colID) = libraryScope {
                let colItems = itemsForSmartCollection(colID)
                let matched = Set(searchResults.map(\.id))
                items = colItems.filter { matched.contains($0.id) }
            } else {
                items = searchResults
            }
        } else {
            switch libraryScope {
            case .recent: items = indexCache.recentSorted
            case .pinned: items = indexCache.pinnedSorted
            case .all: items = indexCache.allSorted
            case .snippets: items = []
            case .stack(let stackID):
                items = indexCache.stackItemsByStackID[stackID] ?? indexCache.recentSorted
            case .smartCollection(let colID):
                items = itemsForSmartCollection(colID)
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
              !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return 0 }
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
        guard !isLibraryLocked else {
            return WinnelItemDragID(itemID: item.id, accessGeneration: 0, outboundUTF8: nil, outboundURLData: nil)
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
            let repo = try LibraryRepository(directory: directory, provider: provider)
            repository = repo
            let snapshot = try await repo.load(now: Date())
            libraryReady = true
            enforcementSettings = snapshot.state.settings
            explicitPause = afterRecovery || (enforcementSettings.capturePaused == true && enforcementSettings.pauseUntil == nil)
            if snapshot.state.settings.effectiveVaultLockEnabled {
                accessState = .locked
                isLibraryLocked = true
                accessGeneration &+= 1
                WinnelItemDragID.AccessGate.shared.update(unlocked: false, generation: accessGeneration)
            } else {
                accessState = .unlocked
                isLibraryLocked = false
                accessGeneration &+= 1
                WinnelItemDragID.AccessGate.shared.update(unlocked: true, generation: accessGeneration)
            }
            apply(snapshot)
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
            if !isLibraryLocked {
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
                accessGeneration &+= 1
                WinnelItemDragID.AccessGate.shared.update(unlocked: false, generation: accessGeneration)
            } else {
                accessState = .unlocked
                isLibraryLocked = false
                accessGeneration &+= 1
                WinnelItemDragID.AccessGate.shared.update(unlocked: true, generation: accessGeneration)
            }
            var presentationSnapshot = transition.snapshot
            _ = presentationSnapshot.state.enforceRetention(now: Date(), sessionRetainedIDs: [])
            apply(presentationSnapshot)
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
            retentionTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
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
        if !forShutdown {
            nonShutdownLifecycleGeneration += 1
        }
    }
    /// A deletion, recovery, lock or shutdown revokes every pending plaintext operation.
    /// - `clearOCRCache`: when `false` (ordinary single-clip/recent deletion), surviving session-only
    ///   images keep their cached OCR and `rebuildIndexCache()` prunes only deleted IDs.
    /// - `clearOCRAttempts`: when `true` (Reset / Delete All Data / Shutdown), also clears the
    ///   content-free attempt ledger; lock/sleep/fail preserve it so wake does not re-scan images.
    private func invalidateContentOperations(clearOCRCache: Bool = true, clearOCRAttempts: Bool = false) {
        contentGeneration += 1; queueGeneration += 1; queueDispatchPending = false
        previewGeneration += 1; combinationGeneration += 1; combinationLoading = false
        exportGeneration += 1
        activeQueuePreparationStackID = nil; activeQueuePreparationIDs.removeAll()
        combinationToken = nil
        activeCombinationStackID = nil; activeCombinationItemIDs.removeAll(); activeCombinationOrderedItemIDs.removeAll()
        activeExportStackID = nil; activeExportItemIDs.removeAll()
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
        previewPayload = nil; previewThumbnailData = nil; previewThumbnailImage = nil; previewThumbnailFinished = false; previewLinkAction = nil; previewOCRText = nil; explicitOCRResult = nil; combinationPreview = ""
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
        previewPayload = nil; previewThumbnailData = nil; previewThumbnailImage = nil; previewThumbnailFinished = false; previewLinkAction = nil; previewOCRText = nil; explicitOCRResult = nil; previewTargetID = nil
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
    // Joins tracked work during deterministic fixture verification without polling/sleeps.
    func waitForContentOperations() async {
        let tasks = Array(contentTasks.values)
        for task in tasks { await task.value }
    }
    func waitForPendingMutations() async {
        let tasks = Array(mutationTasks.values)
        for task in tasks { await task.value }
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
        return LibraryState(settings: safeSettings)
    }

    private func syncVaultLockHint(_ enabled: Bool) {
        guard !fixtureMode else { return }
        UserDefaults.standard.set(enabled, forKey: Self.vaultLockHintDefaultsKey)
    }

    private func apply(_ snapshot: RepositorySnapshot) {
        guard snapshot.revision >= appliedRevision else { return }
        // Keep authoritative enforcement settings updated even while UI is locked so background
        // capture, app exclusions, secret ignore rules, and retention stay exact.
        enforcementSettings = snapshot.state.settings
        lastCommittedSettings = snapshot.state.settings
        syncVaultLockHint(snapshot.state.settings.effectiveVaultLockEnabled)

        if isLibraryLocked {
            appliedRevision = snapshot.revision
            usageBytes = 0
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
            if snapshot.warning { fail(VaultError.garbageCollectionFailed) }
            return
        }

        // During capacity recovery (`recoveryKind == .storageFull`), keep expired recent items
        // hidden in UI even if a no-op mutation returns the authoritative disk snapshot.
        var presentationState = snapshot.state
        if recoveryKind == .storageFull {
            _ = presentationState.enforceRetention(now: Date(), sessionRetainedIDs: queue?.retainedIDs ?? [])
        }

        // Short-circuit idle no-op snapshots (such as the 30-second retention tick when nothing changed)
        // so mounted SwiftUI views and searches are not invalidated unnecessarily. If derived searches
        // were cleared by lock/recovery invalidation, still refresh them once searches are permitted.
        let canRefreshDerivedSearch = !lifecycleSuspended && !shuttingDown && !editsLocked
        if appliedRevision >= 0, snapshot.revision == appliedRevision, !snapshot.warning,
           pendingSettings == nil, presentationState == state, snapshot.usage == usageBytes {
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
        let nextSelected = selectedIDs.intersection(liveIDs)
        if nextSelected != selectedIDs { selectedIDs = nextSelected }
        let nextOrder = selectionOrder.filter { nextSelected.contains($0) }
        if nextOrder != selectionOrder { selectionOrder = nextOrder }
        pruneCardThumbnails(retaining: liveIDs)
        if let inspected = libraryInspectedItemID, !liveIDs.contains(inspected) {
            libraryInspectedItemID = nil
        }
        if let target = previewTargetID, (!liveIDs.contains(target) || (!selectedIDs.contains(target) && libraryInspectedItemID != target)) {
            clearPreviewState()
        } else if selectedIDs.isEmpty && libraryInspectedItemID == nil && (previewPayload != nil || previewThumbnailData != nil || previewTargetID != nil) {
            clearPreviewState()
        }
        if let explicit = explicitOCRResult,
           indexCache.itemsByID[explicit.itemID]?.fingerprint != explicit.fingerprint {
            explicitOCRResult = nil
        }
        if pendingSettings == nil && pendingSettingsWriteTasks.isEmpty {
            reconcileLaunchAtLoginToCommitted()
        }
        let queueStackGone = activeQueuePreparationStackID.map { !liveStackIDs.contains($0) } ?? false
        let queueItemGone = !activeQueuePreparationIDs.isEmpty && !activeQueuePreparationIDs.isSubset(of: liveIDs)
        if queueStackGone || queueItemGone {
            queueGeneration += 1
            activeQueuePreparationStackID = nil
            activeQueuePreparationIDs.removeAll()
            contentSlots[.queuePreparation]?.task.cancel()
        }
        let combineStackGone = activeCombinationStackID.map { !liveStackIDs.contains($0) } ?? false
        let combineItemGone = !activeCombinationItemIDs.isEmpty && !activeCombinationItemIDs.isSubset(of: liveIDs)
        if combineStackGone || combineItemGone {
            clearCombinationState()
        }
        let exportStackGone = activeExportStackID.map { !liveStackIDs.contains($0) } ?? false
        let exportItemGone = !activeExportItemIDs.isEmpty && !activeExportItemIDs.isSubset(of: liveIDs)
        if exportStackGone || exportItemGone {
            exportGeneration += 1
            activeExportStackID = nil
            activeExportItemIDs.removeAll()
            contentSlots[.exportPreparation]?.task.cancel()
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
        if snapshot.warning { fail(VaultError.garbageCollectionFailed) }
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
        let effective = isLibraryLocked ? enforcementSettings : state.settings
        let presets = effective.effectiveEnabledSecretIgnorePresetIDs
        let rules = effective.effectiveCustomIgnoreRules
        if presets != lastAppliedSecretPresetIDs || rules != lastAppliedCustomIgnoreRules {
            lastAppliedSecretPresetIDs = presets
            lastAppliedCustomIgnoreRules = rules
            secretPolicyRevision &+= 1
            cachedSecretIgnoreConfig = SecretIgnoreConfiguration(revision: secretPolicyRevision, presetIDs: presets, customRules: rules)
        }
        return cachedSecretIgnoreConfig
    }

    private func syncCapturePolicy() {
        let active = isLibraryLocked ? enforcementSettings : state.settings
        pasteboardService.policy.byteLimit = min(max(1, active.captureByteLimit), CapturePolicy.maxByteLimit)
        pasteboardService.policy.skippedKinds = active.effectiveSkippedCaptureKinds
        monitor.exclusions = active.excludedBundleIdentifiers
        monitor.secretIgnore = currentSecretIgnoreConfiguration()
        let allowlist = active.effectiveDirectPasteAllowlist.filter { !PasteTargetLists.isHardDenied($0) }
        targetService.configure(
            enabled: active.directPasteEnabled && !isLibraryLocked,
            mode: active.effectiveDirectPasteMode,
            allowlist: allowlist,
            denylist: active.effectiveDirectPasteDenylist
        )
        if !active.directPasteEnabled || isLibraryLocked {
            clearPaletteTarget(invalidate: true)
        }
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
        } else if (error as? VaultError) == .garbageCollectionFailed {
            recoveryKind = .cleanupFailed
            recoveryMessage = incompleteOperation
                ? String(localized: "Winnel reclaimed space, but couldn't finish removing old encrypted files. Your latest change wasn't saved yet and capture is paused. Retry to finish cleanup.", bundle: L10n.bundle)
                : String(localized: "Your change was saved, but Winnel couldn't finish removing old encrypted files. Capture is paused. Retry to finish the cleanup.", bundle: L10n.bundle)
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

        let itemsSnapshot = indexCache.allSorted
        let itemsByID = indexCache.itemsByID
        let stackNames = indexCache.stackNamesByItemID
        let savedIDs = indexCache.savedIDs
        let truncatedIDs = indexCache.truncatedItemIDs
        let cachedTextSnapshot = fullTextIndex.searchableTextByID
        let cachedOCRSnapshot = ocrCache.textByID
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
            // Step 1: Score all metadata + already-cached full texts + OCR text OFF the MainActor.
            let initialResult: ([UUID: SearchEngine.RankedMatch], [UUID]) = await Task.detached(priority: .userInitiated) {
                let matches = SearchEngine.rank(
                    prepared: prepared,
                    items: itemsSnapshot,
                    stackNamesByItemID: stackNames,
                    savedIDs: savedIDs,
                    fullTextByID: cachedTextSnapshot,
                    ocrTextByID: cachedOCRSnapshot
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
                let detailed = SearchEngine.sortRankedDetailed(Array(rankedByID.values))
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
                guard let item = itemsByID[id] else { continue }
                let textForItem: String?
                if self.fullTextIndex.isCached(id) {
                    self.fullTextIndex.touch(id)
                    textForItem = self.fullTextIndex.searchableTextByID[id]
                } else {
                    let fetched: (text: String?, plainText: String?, explicitURL: String?, revision: Int)?
                    do {
                        fetched = try await repo.payloadTextForSearch(id)
                    } catch is CancellationError {
                        return
                    } catch {
                        if self.contentOperationIsCurrent(startContentGen) { self.fail(error) }
                        return
                    }
                    guard isCurrentWorker() else { return }
                    guard let fetched else { continue }
                    textForItem = fetched.text
                    let stored = self.fullTextIndex.storeIfRoom(fetched.text, plainText: fetched.plainText, explicitURL: fetched.explicitURL, for: id)
                    if !stored && FullTextSearchIndex.estimatedMemoryBytes(for: fetched.text, plainText: fetched.plainText, explicitURL: fetched.explicitURL) > self.fullTextIndex.maxSingleEntryBytes {
                        self.oversizedTruncatedIDs.insert(id)
                    }
                }

                if let hydratedText = textForItem, !hydratedText.isEmpty {
                    let itemStacks = stackNames[id] ?? []
                    let itemOCR = cachedOCRSnapshot[id] ?? item.ocrText
                    let match: SearchEngine.RankedMatch? = await Task.detached(priority: .userInitiated) {
                        SearchEngine.rankItem(
                            item,
                            prepared: prepared,
                            itemStacks: itemStacks,
                            savedIDs: savedIDs,
                            hydratedText: hydratedText,
                            ocrText: itemOCR
                        )
                    }.value
                    guard isCurrentWorker() else { return }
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
        if trimmed.isEmpty {
            searchResults = indexCache.recentSorted
            paletteOCRMatchedIDs = []
            paletteSearchComplete = true
            autoSelectFirstIfPending()
            return
        }
        let parsed = SearchQuery.parse(trimmed)
        let needsFullText = parsed.needsFullPayloadText && !indexCache.truncatedItemIDs.isEmpty
        if !needsFullText {
            let detailed = SearchEngine.searchDetailed(
                parsed: parsed,
                items: indexCache.allSorted,
                stackNamesByItemID: indexCache.stackNamesByItemID,
                savedIDs: indexCache.savedIDs,
                ocrTextByID: ocrCache.textByID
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
            items: indexCache.allSorted,
            stackNamesByItemID: indexCache.stackNamesByItemID,
            savedIDs: indexCache.savedIDs,
            ocrTextByID: ocrCache.textByID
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
        let needsFullText = parsed.needsFullPayloadText && !indexCache.truncatedItemIDs.isEmpty
        if !needsFullText {
            let detailed = SearchEngine.searchDetailed(
                parsed: parsed,
                items: indexCache.allSorted,
                stackNamesByItemID: indexCache.stackNamesByItemID,
                savedIDs: indexCache.savedIDs,
                ocrTextByID: ocrCache.textByID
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
            items: indexCache.allSorted,
            stackNamesByItemID: indexCache.stackNamesByItemID,
            savedIDs: indexCache.savedIDs,
            ocrTextByID: ocrCache.textByID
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
                        && !self.fullTextIndex.isCached($0.id)
                        && !self.attemptedSynthesizedDragOccurrences.contains($0.occurrenceToken)
                }) else { return }
                let occurrence = nextItem.occurrenceToken
                self.attemptedSynthesizedDragOccurrences.insert(occurrence)
                do {
                    if let fetched = try await repository.payloadTextForSearch(nextItem.id) {
                        guard !Task.isCancelled,
                              self.contentOperationIsCurrent(startContentGen),
                              self.fullTextIndex.generation == indexGen,
                              !self.shuttingDown, !self.lifecycleSuspended else { return }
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
                if removed { self.invalidateContentOperations(clearOCRCache: false) }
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
                if removed { self.invalidateContentOperations(clearOCRCache: false) }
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
        previewGeneration += 1
        contentSlots[.preview]?.task.cancel()
        previewPayload = nil; previewThumbnailData = nil; previewThumbnailImage = nil; previewThumbnailFinished = false; previewLinkAction = nil; previewTargetID = nil
        if hadPreviewDemand, let next = selectedItems.first?.id { loadPreview(next) }
    }
    private func clearCombinationState() {
        combinationGeneration += 1
        combinationToken = nil
        activeCombinationStackID = nil
        activeCombinationItemIDs.removeAll()
        activeCombinationOrderedItemIDs.removeAll()
        combinationPreview = ""
        combinationLoading = false
        contentSlots[.combination]?.task.cancel()
    }
    func enableCapture() {
        guard !isLibraryLocked else { return }
        guard libraryReady, recoveryMessage == nil else { status = String(localized: "Resolve storage recovery before enabling capture.", bundle: L10n.bundle); return }
        acknowledgeUserPresence()
        captureControlGeneration += 1
        captureResumeGeneration += 1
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
        captureControlGeneration += 1
        let expectedResumeGen = captureResumeGeneration
        pendingCaptureStopCount += 1
        monitor.stop()
        perform(
            allowDuringSuspension: true,
            captureStopResumeGeneration: expectedResumeGen,
            onComplete: { [weak self] in self?.pendingCaptureStopCount = max(0, (self?.pendingCaptureStopCount ?? 1) - 1) },
            { $0.settings.captureEnabled = false; $0.settings.capturePaused = false; $0.settings.pauseUntil = nil },
            success: String(localized: "Capture is off.", bundle: L10n.bundle)
        )
    }
    func pause(until: Date? = nil) {
        guard !isLibraryLocked else { return }
        captureControlGeneration += 1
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
                apply(snapshot)
                resumeIfPermitted()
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
        if !isLibraryLocked { accessState = .unlocked }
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
        let active = isLibraryLocked ? enforcementSettings : state.settings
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
        guard !explicitPause else { monitor.pause(); return }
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
    func updateSettings(_ transform: (inout Settings) -> Void) {
        var settings = state.settings; transform(&settings); updateSettings(settings)
    }
    private func updateShortcutSettings(_ transform: (inout Settings) -> Void) {
        var settings = state.settings; transform(&settings); updateSettings(settings, isShortcutEdit: true)
    }
    private func loginChoice(_ enabled: Bool, previous: Bool) -> Bool {
        guard enabled != previous else { return enabled }
        guard !fixtureMode else { return false }
        do { if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }; return enabled }
        catch { status = String(localized: "Launch at login could not be changed. Use a packaged app and review macOS Login Items.", bundle: L10n.bundle); return previous }
    }
    func updateSettings(_ requested: Settings, isShortcutEdit: Bool = false) {
        guard !editsLocked else { status = String(localized: "Settings are locked until Winnel can open your library.", bundle: L10n.bundle); return }
        let baseline = state.settings
        let promotesRAM = (lastCommittedSettings.retention == .ramOnly || baseline.retention == .ramOnly) && requested.retention != .ramOnly
        if promotesRAM && (lifecycleSuspended || shuttingDown) {
            status = String(localized: "Resume after lock or sleep before switching from RAM-only retention.", bundle: L10n.bundle)
            return
        }
        settingsGeneration += 1; let settingsWrite = settingsGeneration
        let lifecycleGen = editorInvalidationGeneration
        // Withdrawing update consent takes effect at once, before the write commits.
        if !requested.updateChecksEnabled { onUpdatePreference?(false) }
        var settings = requested
        let previousLaunchAtLogin = state.settings.launchAtLogin
        settings.launchAtLogin = loginChoice(requested.launchAtLogin, previous: previousLaunchAtLogin)
        if settings.launchAtLogin != previousLaunchAtLogin {
            launchAtLoginAppliedValue = settings.launchAtLogin
        }
        let committedSettings = settings
        if settings.captureEnabled != baseline.captureEnabled || settings.capturePaused != baseline.capturePaused || settings.pauseUntil != baseline.pauseUntil {
            pendingSettingsTouchesCapture = true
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
            settings.effectiveCustomIgnoreRules != baseline.effectiveCustomIgnoreRules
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
            guard let self else { return }
            defer {
                self.pendingSettingsWriteTasks.removeValue(forKey: settingsTaskID)
                if self.pendingSettings == nil && self.pendingSettingsWriteTasks.isEmpty {
                    self.reconcileLaunchAtLoginToCommitted()
                }
            }
            guard let repository = self.repository else { return }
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
                    if merged.effectiveEnabledSecretIgnorePresetIDs.count > 64 {
                        throw SettingsValidationError.secretPresetLimitExceeded
                    }
                    if merged.excludedBundleIdentifiers.count > 4_096
                        || merged.effectiveDirectPasteAllowlist.count > 4_096
                        || merged.effectiveDirectPasteDenylist.count > 4_096 {
                        throw SettingsValidationError.collectionLimitExceeded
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
                if settingsWrite == settingsGeneration {
                    pendingSettings = nil
                    pendingSettingsTouchesCapture = false
                    pendingSettingsPausedMonitor = false
                    if snapshot.revision < appliedRevision {
                        updateSettingsOnly(lastCommittedSettings)
                        syncCapturePolicy()
                    }
                }
                apply(snapshot)
                // A newer write supersedes this one: only the latest may publish its effects.
                guard settingsWrite == settingsGeneration else { return }
                reconcileLaunchAtLoginToCommitted()
                onUpdatePreference?(state.settings.updateChecksEnabled)
                guard recoveryMessage == nil else { return }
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
                case .secretPresetLimitExceeded:
                    status = String(localized: "Too many secret ignore presets are configured.", bundle: L10n.bundle)
                case .collectionLimitExceeded:
                    status = String(localized: "That app list has reached Winnel's maximum limit of 4,096 entries.", bundle: L10n.bundle)
                case .metadataLimitExceeded:
                    status = String(localized: "That setting exceeds Winnel's encrypted metadata limit. Shorten notes, snippets, or custom rules first.", bundle: L10n.bundle)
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
        previewPayload = nil; previewThumbnailData = nil; previewThumbnailImage = nil; previewThumbnailFinished = false; previewLinkAction = nil; previewOCRText = nil; previewGeneration += 1
        previewTargetID = nil
        let generation = previewGeneration
        let targetItem = indexCache.itemsByID[id] ?? state.items.first { $0.id == id }
        let itemKind = targetItem?.kind
        let isImage = itemKind == .image
        let isURL = itemKind == .url
        let scheduledBefore = contentSlots[.preview]?.id
        runContentOperation(kind: .preview) { operation in
            // A load that ends without publishing releases the target so reselecting retries.
            defer { if self.previewGeneration == generation, self.previewPayload == nil, self.previewTargetID == id { self.previewTargetID = nil } }
            do {
                guard self.contentOperationIsCurrent(operation), self.previewGeneration == generation else { return }
                guard let payload = try await self.repository?.payloadIfLive(id) else { return }
                guard self.contentOperationIsCurrent(operation), self.previewGeneration == generation else { return }
                let (preview, thumbnail, linkAction) = try await self.detachedContent { () -> (ClipPayload, Data?, PreviewLinkAction?) in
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
                    return (preview, thumbnail, linkAction)
                }
                guard self.contentOperationIsCurrent(operation), self.previewGeneration == generation,
                      self.selectedItems.first?.id == id || self.libraryInspectedItemID == id else { return }
                let currentItem = self.indexCache.itemsByID[id] ?? self.state.items.first { $0.id == id }
                let resolvedOCR: String?
                if let currentItem, let explicit = self.explicitOCRResult,
                   explicit.itemID == id, explicit.fingerprint == currentItem.fingerprint {
                    resolvedOCR = explicit.text
                } else {
                    resolvedOCR = currentItem.flatMap { self.recognizedText(for: $0) }
                }
                self.previewThumbnailData = thumbnail
                self.previewThumbnailImage = thumbnail.flatMap { NSImage(data: $0) }
                self.previewThumbnailFinished = true; self.previewLinkAction = linkAction; self.previewOCRText = resolvedOCR; self.previewPayload = preview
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
    /// checked against live manifest membership inside the repository and again before publication.
    func requestCardThumbnail(_ id: UUID) {
        if cardThumbnails[id] != nil {
            cardThumbnailOrder.removeAll { $0 == id }
            cardThumbnailOrder.append(id)
            return
        }
        guard !pendingThumbnailSet.contains(id), inFlightThumbnailID != id,
              contentOperationIsCurrent(contentGeneration),
              state.items.first(where: { $0.id == id })?.kind == .image else { return }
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
                guard cardThumbnails[id] == nil, state.items.contains(where: { $0.id == id }) else { continue }
                inFlightThumbnailID = id
                defer { if inFlightThumbnailID == id { inFlightThumbnailID = nil } }
                do {
                    guard let payload = try await repository?.payloadIfLive(id) else { continue }
                    guard contentOperationIsCurrent(operation), state.items.contains(where: { $0.id == id }) else { continue }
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
                    guard contentOperationIsCurrent(operation), state.items.contains(where: { $0.id == id }),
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
        guard let item = indexCache.itemsByID[id] ?? state.items.first(where: { $0.id == id }) else {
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
                guard let liveItem = state.items.first(where: { $0.id == id }),
                      liveItem.occurrenceToken == occurrence else {
                    status = String(localized: "Item changed before Copy & Delete. Try again.", bundle: L10n.bundle)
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
                guard pasteboardService.write(payload) else {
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
        guard let item = state.items.first(where: { $0.id == id }), [.text, .richText].contains(item.kind) else { return }
        runContentOperation(kind: .clipboard) { [self] operation in
            do {
                guard let payload = try await repository?.payloadIfLive(id) else { return }
                let converted: ClipPayload? = try await detachedContent {
                    guard payload.fileReferences.isEmpty, let text = payload.plainText,
                          let color = ColorLiteral(hexLiteral: text) else { return nil }
                    let formatted = color.formatted(format)
                    return ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(formatted.utf8))])
                }
                guard contentOperationIsCurrent(operation), state.items.contains(where: { $0.id == id }), ownsClipboard(token) else { return }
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
        guard let item = state.items.first(where: { $0.id == id }), item.kind == .url else { return }
        runContentOperation(kind: .clipboard) { [self] operation in
            do {
                guard let payload = try await repository?.payloadIfLive(id) else { return }
                guard contentOperationIsCurrent(operation), state.items.contains(where: { $0.id == id }) else { return }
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
        case payload(ClipPayload)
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
    private func useItem(_ itemID: UUID, paste: Bool, plainText: Bool?, transform: TextTransform?, transformChain: SavedTransformChain? = nil, requireSelectionMatch: Bool, dismissPalette: Bool) {
        recordUserActivity()
        cancelPendingClipboardAction()
        let token = claimClipboard()
        guard !isLibraryLocked, let item = state.items.first(where: { $0.id == itemID }) else { return }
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
                guard var payload = try await repository?.payloadIfLive(itemID) else { return }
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
                        guard let size = CapturePolicy().serializedSize(result), size <= PasteboardService.maxOutboundBytes else { return .outboundTooLarge }
                        return .payload(result)
                    }
                    switch attempt {
                    case .payload(let converted):
                        payload = converted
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
                let selectionValid = !requireSelectionMatch || (selectionRevision == selection && selectedIDs == [itemID])
                guard contentOperationIsCurrent(operation), selectionValid, state.items.contains(where: { $0.id == itemID }), ownsClipboard(token) else { return }
                if paste {
                    guard let receipt = pasteboardService.writeReturningReceipt(payload) else {
                        let fits = (CapturePolicy().serializedSize(payload) ?? Int.max) <= PasteboardService.maxOutboundBytes
                        status = fits
                            ? String(localized: "Clipboard changed. Paste canceled; copy the selected item again when ready.", bundle: L10n.bundle)
                            : String(localized: "Clipboard write failed.", bundle: L10n.bundle)
                        return
                    }
                    markRecentlyCopied(itemID)
                    if dismissPalette { onDismissPalette?() }
                    guard pasteboardService.matchesWriteReceipt(receipt) else {
                        status = String(localized: "Clipboard changed. Paste canceled; copy the selected item again when ready.", bundle: L10n.bundle)
                        return
                    }
                    if state.settings.directPasteEnabled, let expected {
                        let isSingleLine = PastePolicy.isSingleLineTextPayload(payload)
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
                    guard pasteboardService.write(payload) else { status = String(localized: "Clipboard write failed.", bundle: L10n.bundle); return }
                    markRecentlyCopied(itemID)
                    if dismissPalette { onDismissPalette?() }
                    status = convertedToPlainText ? String(localized: "Copied as plain text.", bundle: L10n.bundle) : String(localized: "Copied.", bundle: L10n.bundle)
                    onFeedback?(convertedToPlainText ? .copiedPlain : .copied)
                }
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
        guard state.items.contains(where: { $0.id == id }) else {
            status = String(localized: "That item is no longer available.", bundle: L10n.bundle)
            return
        }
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
                let result = try await repository.pinAndLoadPayload(id, now: Date(), sessionRetainedIDs: retainedQueueIDs, isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return !self.shuttingDown && !self.lifecycleSuspended && !self.editsLocked && self.mutationAuthorizationGeneration == mutationGen
                    }
                })
                self.apply(result.snapshot)
                guard !self.shuttingDown, !self.lifecycleSuspended, self.contentOperationIsCurrent(opGen),
                      self.ownsClipboard(token), self.explicitClipboardCancellationGeneration == explicitCancelGen else {
                    if !result.snapshot.warning, !self.shuttingDown, !self.lifecycleSuspended, self.mutationAuthorizationGeneration == mutationGen {
                        self.status = String(localized: "Item pinned. Clipboard write was canceled or superseded.", bundle: L10n.bundle)
                    }
                    return
                }
                guard self.pasteboardService.write(result.payload) else {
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
        case payload(ClipPayload)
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
                    guard monitor.permitsSnippetClipboard(changeCount: expectedCount, currentExclusions: state.settings.excludedBundleIdentifiers) else {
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
                        // Always evaluate active Secret Ignore Rules directly on the actual clipboard text
                        // (covering paused, disabled, or not-yet-polled capture generations).
                        let secretConfig = currentSecretIgnoreConfiguration()
                        secretPolicyRevAtRead = secretConfig.revision
                        if secretConfig.isActive {
                            let matchedSecret = try await detachedContent { secretConfig.matches(text) }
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
                    guard let size = CapturePolicy().serializedSize(payload), size <= PasteboardService.maxOutboundBytes else {
                        return .outboundTooLarge
                    }
                    return .payload(payload)
                }
                guard contentOperationIsCurrent(operation), ownsClipboard(token), clipboardCancellationGeneration == cancelGen else { return }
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
                let payload: ClipPayload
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
                if let expectedWriteCount = readChangeCount {
                    let currentSecret = currentSecretIgnoreConfiguration()
                    if currentSecret.revision != secretPolicyRevAtRead {
                        if currentSecret.isActive, let text = clipboardText, currentSecret.matches(text) {
                            status = String(localized: "Current clipboard matched a privacy rule and was not inserted into {{clipboard}}.", bundle: L10n.bundle)
                            return
                        }
                    }
                    guard monitor.permitsSnippetClipboard(changeCount: expectedWriteCount, currentExclusions: state.settings.excludedBundleIdentifiers) else {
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
    /// Idempotently pins an item without ever unpinning if clicked twice or already pinned elsewhere,
    /// gated by lifecycle and edit authorization so lock/sleep/reset cannot promote RAM-only clips.
    func pinItem(_ id: UUID) {
        guard !shuttingDown, !lifecycleSuspended else { return }
        guard !editsLocked else {
            status = String(localized: "Edits are locked until Winnel can open your library.", bundle: L10n.bundle)
            return
        }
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
                        return !self.shuttingDown && !self.lifecycleSuspended && !self.editsLocked && self.mutationAuthorizationGeneration == mutationGen
                    }
                }) { state in
                    guard state.items.contains(where: { $0.id == id }) else { throw LibraryError.missingItem }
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
                        return !self.shuttingDown && !self.lifecycleSuspended && !self.editsLocked && self.mutationAuthorizationGeneration == mutationGen
                    }
                }) { state in
                    guard state.items.contains(where: { $0.id == id }) else { return }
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
        let ids = selectedItems.map(\.id)
        guard !shuttingDown, !lifecycleSuspended else { return }
        guard !editsLocked else { status = String(localized: "Edits are locked until Winnel can open your library.", bundle: L10n.bundle); return }
        let mutationGen = mutationAuthorizationGeneration
        trackMutationTask { [weak self] in
            guard let self else { return }
            guard let repository = self.repository else { self.status = String(localized: "Storage is not ready.", bundle: L10n.bundle); return }
            do {
                let snapshot = try await repository.mutate(isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return !self.shuttingDown && !self.lifecycleSuspended && !self.editsLocked && self.mutationAuthorizationGeneration == mutationGen
                    }
                }) { state in
                    guard ids.allSatisfy({ id in state.items.contains(where: { $0.id == id }) }) else {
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
                        return !self.shuttingDown && !self.lifecycleSuspended && !self.editsLocked && self.mutationAuthorizationGeneration == mutationGen
                    }
                }) { state in
                    guard let stack = state.stacks.first(where: { $0.id == id }) else { return }
                    var members = stack.memberships
                    for itemID in ids where state.items.contains(where: { $0.id == itemID }) && !members.contains(where: { $0.itemID == itemID }) {
                        members.append(.init(itemID: itemID))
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
        invalidateContentOperations(clearOCRCache: false)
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
    func clearRecent() { invalidateContentOperations(clearOCRCache: false); perform(confirmedRemoval: true, { _ = $0.clearRecent() }, success: String(localized: "Recent history cleared. Saved items remain.", bundle: L10n.bundle)) }
    func makeClearRecentWindow(since cutoff: Date, title: String) -> ClearRecentWindow {
        let occurrences = Set(state.items.filter { $0.isRecent && $0.copiedAt >= cutoff }.map(\.occurrenceToken))
        return ClearRecentWindow(title: title, approvedOccurrences: occurrences)
    }
    func itemsRemovedByClearRecent(_ window: ClearRecentWindow) -> Int {
        simulatedRemovals { $0.clearRecent(matching: window.approvedOccurrences) }.count
    }
    func clearRecent(_ window: ClearRecentWindow) {
        guard !window.approvedOccurrences.isEmpty else { return }
        invalidateContentOperations(clearOCRCache: false)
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
        captureControlGeneration += 1; explicitPause = true; invalidateOpenEditorsForLifecycle(); invalidateContentOperations(clearOCRAttempts: true); monitor.pause()
        let recoverySeed = fixtureRecoverySeed
        trackMutationTask(confirmedRemoval: true) { [weak self] in
            guard let self else { return }
            do {
                guard let repository = self.repository else { self.status = String(localized: "The storage directory cannot safely be opened. Close other Winnel instances or restore directory access, then retry.", bundle: L10n.bundle); return }
                let resetSnapshot = try await repository.reset(
                    pausingCapture: true,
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
                    self.accessGeneration &+= 1
                    WinnelItemDragID.AccessGate.shared.update(unlocked: true, generation: self.accessGeneration)
                }
                self.apply(resetSnapshot)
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
        let requiredIDs = Set(items.map(\.id))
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
                (stackID == nil || self.state.stacks.contains(where: { $0.id == stackID })) &&
                requiredIDs.isSubset(of: Set(self.state.items.map(\.id)))
            }
            do { guard let repository else { return }; var entries: [QueueEntry] = []; var bytes = 0
            for item in items {
                guard contentOperationIsCurrent(operation), queueGeneration == generation, sourceValid() else { return }
                bytes += item.payloadByteCount; guard bytes <= LibraryRepository.ramBudget else { status = String(localized: "Queue exceeds the 64 MiB session limit.", bundle: L10n.bundle); return }
                guard let payload = try await repository.payloadIfLive(item.id, requiringLive: requiredIDs, requiringStack: stackID) else {
                    if contentOperationIsCurrent(operation), queueGeneration == generation {
                        status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
                    }
                    return
                }
                guard contentOperationIsCurrent(operation), queueGeneration == generation, sourceValid() else { return }
                entries.append(.init(item: item, payload: payload))
            }
            guard contentOperationIsCurrent(operation), queueGeneration == generation, sourceValid(), !entries.isEmpty else { return }
            queueDispatchGeneration += 1; queueDispatchPending = false
            queue = .init(entries: entries, mode: mode, now: Date()); status = mode == .paste ? String(localized: "Queue ready. Next validates your target and sends one paste request.", bundle: L10n.bundle) : String(localized: "Queue ready. Each Next copies one item; paste it with Command-V.", bundle: L10n.bundle)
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
    func nextInQueue() {
        guard !expireQueue(), !queueDispatchPending, let entry = queue?.current else { return }
        let token = claimClipboard()
        let mode = queue!.mode, position = queue!.position, dispatchGen = queueDispatchGeneration
        if mode == .paste { syncCapturePolicy() }
        let target = mode == .paste ? targetService.captureTarget() : nil
        runContentOperation(kind: .queueDispatch) { [self] operation in
            guard !expireQueue(), !queueDispatchPending, queueDispatchGeneration == dispatchGen, queue?.current?.id == entry.id, queue?.position == position, ownsClipboard(token) else { return }
            queueDispatchPending = true
            defer { if queueDispatchGeneration == dispatchGen { queueDispatchPending = false } }
            if mode == .paste {
                guard let receipt = pasteboardService.writeReturningReceipt(entry.payload) else {
                    queue?.recordDispatch(success: false, now: Date())
                    status = String(localized: "Clipboard write failed. Queue did not advance.", bundle: L10n.bundle)
                    return
                }
                guard state.settings.directPasteEnabled, let target else { queue?.recordDispatch(success: false, now: Date()); status = String(localized: "Copied for manual paste. Queue did not advance; switch to Copy Next or retry.", bundle: L10n.bundle); return }
                let isSingleLine = PastePolicy.isSingleLineTextPayload(entry.payload)
                let result = await targetService.waitForModifiersThenDispatch(to: target, isSingleLineText: isSingleLine, isCurrent: { [self] in
                    !expireQueue() && contentOperationIsCurrent(operation) && ownsClipboard(token) && queueDispatchGeneration == dispatchGen && queue?.position == position && queue?.current?.id == entry.id && queue?.mode == mode && state.settings.directPasteEnabled && pasteboardService.matchesWriteReceipt(receipt)
                })
                guard !expireQueue(), contentOperationIsCurrent(operation), ownsClipboard(token), queueDispatchGeneration == dispatchGen, queue?.position == position, queue?.current?.id == entry.id else { return }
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
                guard pasteboardService.write(entry.payload) else { queue?.recordDispatch(success: false, now: Date()); status = String(localized: "Clipboard write failed. Queue did not advance.", bundle: L10n.bundle); return }
                status = String(localized: "Copied queue item. Press Command-V in your destination.", bundle: L10n.bundle)
            }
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
        guard items.count == orderedItemIDs.count else {
            combinationToken = nil; activeCombinationStackID = nil; activeCombinationItemIDs.removeAll(); activeCombinationOrderedItemIDs.removeAll()
            combinationLoading = false
            status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
            return token
        }
        let requiredIDs = Set(orderedItemIDs)
        combinationToken = token
        activeCombinationStackID = stackID
        activeCombinationItemIDs = requiredIDs
        activeCombinationOrderedItemIDs = orderedItemIDs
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
                    }
                }
            }
            let sourceValid: () -> Bool = {
                self.combinationToken == token &&
                !requiredIDs.isEmpty &&
                (stackID == nil || self.state.stacks.contains(where: { $0.id == stackID })) &&
                requiredIDs.isSubset(of: Set(self.state.items.map(\.id)))
            }
            do { guard let repository else { return }; var entries: [CombinationEntry] = []; var bytes = 0
            for item in items {
                guard contentOperationIsCurrent(operation), generation == combinationGeneration, sourceValid() else { return }
                bytes += item.payloadByteCount; guard bytes <= LibraryRepository.ramBudget else { status = String(localized: "Combination exceeds the 64 MiB preview limit.", bundle: L10n.bundle); return }
                guard let payload = try await repository.payloadIfLive(item.id, requiringLive: requiredIDs, requiringStack: stackID) else {
                    if contentOperationIsCurrent(operation), generation == combinationGeneration {
                        combinationPreview = ""
                        status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
                    }
                    return
                }
                guard contentOperationIsCurrent(operation), generation == combinationGeneration, sourceValid() else { return }
                entries.append(.init(item: item, payload: payload, associatedURL: stack?.memberships.first(where: { $0.itemID == item.id })?.associatedURL))
            }
            guard contentOperationIsCurrent(operation), generation == combinationGeneration, sourceValid() else { return }
            let capturedEntries = entries
            let preview = try await detachedContent { try Combination.preview(capturedEntries, format: format) }
            guard contentOperationIsCurrent(operation), generation == combinationGeneration, sourceValid() else { return }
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
              !activeCombinationItemIDs.isEmpty else { return false }
        if let stackID = activeCombinationStackID, !state.stacks.contains(where: { $0.id == stackID }) { return false }
        return activeCombinationItemIDs.isSubset(of: Set(state.items.map(\.id)))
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
                let isSingleLine = PastePolicy.isSingleLineTextPayload(payload)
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
        exportGeneration += 1; let generation = exportGeneration
        activeExportStackID = stackID
        activeExportItemIDs = requiredIDs
        runContentOperation(kind: .exportPreparation) { [self] operation in
            defer {
                if generation == exportGeneration {
                    activeExportStackID = nil
                    activeExportItemIDs.removeAll()
                }
            }
            let sourceValid: () -> Bool = {
                self.combinationGeneration == expectedComboGen &&
                self.combinationSourceIsValid(for: token)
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
            do {
                try await detachedContent {
                    let bytes = Data(preview.utf8)
                    try Task.checkCancellation()
                    try bytes.write(to: url, options: .atomic)
                }
                guard contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else { return }
                status = String(localized: "Combination exported.", bundle: L10n.bundle)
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
        let requiredIDs = Set(items.map(\.id))
        exportGeneration += 1; let generation = exportGeneration
        activeExportStackID = stackID
        activeExportItemIDs = requiredIDs
        runContentOperation(kind: .exportPreparation) { [self] operation in
            defer {
                if generation == exportGeneration {
                    activeExportStackID = nil
                    activeExportItemIDs.removeAll()
                }
            }
            let sourceValid: () -> Bool = {
                (stackID == nil || self.state.stacks.contains(where: { $0.id == stackID })) &&
                requiredIDs.isSubset(of: Set(self.state.items.map(\.id)))
            }
            do { guard let repository else { return }; var entries: [ExportEntry] = []; var bytes = 0
            for item in items {
                guard contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else { return }
                bytes += item.payloadByteCount + (includeAnnotations ? ((item.title?.utf8.count ?? 0) + (item.note?.utf8.count ?? 0) + item.effectiveTags.reduce(0, { $0 + $1.utf8.count + 4 })) : 0)
                guard bytes <= LibraryRepository.ramBudget else { status = String(localized: "Export selection exceeds the 64 MiB preview limit.", bundle: L10n.bundle); return }
                guard let payload = try await repository.payloadIfLive(item.id, requiringLive: requiredIDs, requiringStack: stackID) else {
                    if contentOperationIsCurrent(operation), generation == exportGeneration { status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle) }
                    return
                }
                guard contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else { return }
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
            if exportChooserOverride == nil {
                let confirmation = NSAlert(); confirmation.messageText = String(localized: "Export this preview?", bundle: L10n.bundle); confirmation.informativeText = String(localized: "Destination: \(url.path)\nAssets: \(document.assets.keys.sorted().joined(separator: ", "))", bundle: L10n.bundle)
                let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 360)); scroll.hasVerticalScroller = true
                let text = NSTextView(frame: scroll.bounds); text.isEditable = false; text.string = document.preview; text.font = .monospacedSystemFont(ofSize: 12, weight: .regular); text.isVerticallyResizable = true; text.textContainer?.widthTracksTextView = true
                scroll.documentView = text; confirmation.accessoryView = scroll
                confirmation.addButton(withTitle: String(localized: "Export", bundle: L10n.bundle)); confirmation.addButton(withTitle: String(localized: "Cancel", bundle: L10n.bundle))
                activeExportModalAlert = confirmation
                activeExportModalPreviewView = text
                let response = confirmation.runModal()
                text.string = ""
                if activeExportModalAlert === confirmation { activeExportModalAlert = nil }
                if activeExportModalPreviewView === text { activeExportModalPreviewView = nil }
                guard response == .alertFirstButtonReturn, contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else { return }
            }
            try await detachedContent { try ExportWriter.write(document: document, to: url) }
            guard contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else { return }; status = String(localized: "Selected content exported.", bundle: L10n.bundle)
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
            libraryReady = true
            recoveryMessage = nil
            explicitPause = true
            enforcementSettings = snapshot.state.settings
            if snapshot.state.settings.effectiveVaultLockEnabled {
                isLibraryLocked = true
                accessState = .locked
                accessGeneration &+= 1
                WinnelItemDragID.AccessGate.shared.update(unlocked: false, generation: accessGeneration)
            } else {
                isLibraryLocked = false
                accessState = lifecycleSuspended ? .suspended : .unlocked
                accessGeneration &+= 1
                WinnelItemDragID.AccessGate.shared.update(unlocked: true, generation: accessGeneration)
            }
            apply(snapshot)
            if isLibraryLocked { onLockStateChanged?(true) }
            guard recoveryMessage == nil else { return }
            // Same callbacks as a successful startup: saved shortcuts return, capture stays paused
            // indefinitely until the user explicitly resumes (persisting pause and clearing any stale timed deadline).
            if enforcementSettings.captureEnabled && (enforcementSettings.capturePaused != true || enforcementSettings.pauseUntil != nil) {
                let pausedSnapshot = try await repository.mutate { $0.settings.pauseUntil = nil; $0.settings.capturePaused = true }
                apply(pausedSnapshot)
                guard recoveryMessage == nil else { return }
            }
            onSettingsChanged?(enforcementSettings)
            onUpdatePreference?(effectiveUpdateChecksEnabled)
            explicitPause = true
            if enforcementSettings.captureEnabled { monitor.pause() } else { monitor.stop() }
            if !isLibraryLocked {
                status = String(localized: "Storage reopened. Resume capture when ready.", bundle: L10n.bundle)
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
                accessGeneration &+= 1
                WinnelItemDragID.AccessGate.shared.update(unlocked: false, generation: accessGeneration)
            } else {
                isLibraryLocked = false
                accessState = lifecycleSuspended ? .suspended : .unlocked
                accessGeneration &+= 1
                WinnelItemDragID.AccessGate.shared.update(unlocked: true, generation: accessGeneration)
            }
            var presentationSnapshot = transition.snapshot
            _ = presentationSnapshot.state.enforceRetention(now: Date(), sessionRetainedIDs: [])
            apply(presentationSnapshot)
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
        guard !editsLockedExcludingLock else { lifecycleSuspended = false; return }
        let ids = queue?.retainedIDs ?? []
        Task {
            do {
                guard let repository else { lifecycleSuspended = false; return }
                let snapshot = try await repository.mutate { _ = $0.enforceRetention(now: Date(), sessionRetainedIDs: ids) }
                guard wakeSuspension == suspensionGeneration, !screenLocked, !screenLockProbe(), !shuttingDown else { return }
                lifecycleSuspended = false
                if !isLibraryLocked { accessState = .unlocked }
                apply(snapshot)
                if generation == captureControlGeneration { resumeIfPermitted() }
                if !isLibraryLocked {
                    scheduleLegacyURLMetadataBackfillIfNeeded()
                    hydrateSynthesizedTextDragMetadataIfNeeded()
                    scheduleBackgroundOCRIfNeeded()
                    resetIdleLockTimer()
                }
            } catch {
                if wakeSuspension == suspensionGeneration { lifecycleSuspended = false }
                fail(error)
            }
        }
    }
    private func tick() {
        expireQueue()
        // Maintenance continues expiring old recent items even while Full Library Lock is active
        // (PRD §5), while keeping UI redacted via `apply(_:)`. Never touches the vault during
        // unreadable/storage-full recovery, macOS sleep/screen-lock, or shutdown.
        guard !editsLockedExcludingLock, recoveryMessage == nil, !lifecycleSuspended, !shuttingDown else { return }
        expireTimedPause()
        let ids = queue?.retainedIDs ?? []
        let repo = repository
        let mutGen = mutationAuthorizationGeneration
        trackMutationTask { [weak self] in
            guard let self, let repo else { return }
            do {
                let snapshot = try await repo.mutate(isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
                        return !self.editsLockedExcludingLock && !self.lifecycleSuspended && !self.shuttingDown && self.mutationAuthorizationGeneration == mutGen
                    }
                }) { _ = $0.enforceRetention(now: Date(), sessionRetainedIDs: ids) }
                self.apply(snapshot)
                if !self.isLibraryLocked { self.scheduleBackgroundOCRIfNeeded() }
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
        let inFlightHydration = synthesizedTextHydrationTask
        let inFlightBGOCR = backgroundOCRTask
        let inFlightManualOCR = manualOCRTask
        deviceAuthenticator.cancelActiveAuthentication()
        idleLockTimer?.invalidate(); idleLockTimer = nil
        captureControlGeneration += 1; shuttingDown = true; invalidateOpenEditorsForLifecycle(forShutdown: true); invalidateContentOperations(clearOCRAttempts: true); monitor.stop(); retentionTimer?.invalidate(); queueExpiryTimer?.invalidate(); searchTask?.cancel(); librarySearchTask?.cancel()
        await inFlightHydration?.value
        await inFlightBGOCR?.value
        await inFlightManualOCR?.value
        // Allow any already-confirmed non-RAM-promoting settings write (such as switching to
        // RAM-only retention to clear recent history) and confirmed removals (snippet deletes,
        // annotation clears, confirmed deletes) to complete before shutdown maintenance.
        await waitForSettingsWrite()
        let removals = Array(pendingConfirmedRemovalTasks.values)
        for task in removals { await task.value }
        do { if let repository, !editsLockedExcludingLock { apply(try await repository.mutate { _ = $0.enforceRetention(now: Date(), endingSession: true) }) } } catch { fail(error) }
        await repository?.clearCachedKey()
        if fixtureMode, let vaultDirectory { try? FileManager.default.removeItem(at: vaultDirectory) }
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
        let canceledPendingSettings = cancelPendingSettingsAndReconcileExternalEffects()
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
        if hadPendingOverlay {
            status = String(localized: "Winnel is locked. Unsaved settings changes were discarded.", bundle: L10n.bundle)
        }
        onLockStateChanged?(true)
    }

    /// Manually locks Winnel's UI behind Touch ID / Mac password (available whenever Library Lock is enabled).
    func lockLibrary() {
        guard libraryReady, enforcementSettings.effectiveVaultLockEnabled, !isLibraryLocked else { return }
        let hadPendingSettings = pendingSettings != nil
        enterLockedState(pausingCapture: true)
        if !hadPendingSettings {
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
            accessGeneration &+= 1
            WinnelItemDragID.AccessGate.shared.update(unlocked: true, generation: accessGeneration)
            apply(snapshot)
            onLockStateChanged?(false)
            resumeIfPermitted()
            scheduleLegacyURLMetadataBackfillIfNeeded()
            hydrateSynthesizedTextDragMetadataIfNeeded()
            scheduleBackgroundOCRIfNeeded()
            resetIdleLockTimer()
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
            apply(fallback)
            onLockStateChanged?(false)
            fail(error)
            // Classify readable (e.g. `.storageFull`) vs hard unreadable recovery consistently with `fail(_:)`.
            let hard = isHardRecovery || !libraryReady
            accessState = hard ? .unreadableRecovery : (lifecycleSuspended ? .suspended : .unlocked)
            accessGeneration &+= 1
            WinnelItemDragID.AccessGate.shared.update(unlocked: !hard, generation: accessGeneration)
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
              item.canRunOCR else { return }
        recordUserActivity()
        let fingerprint = item.fingerprint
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
                guard let imageData = try await repo.imageDataForOCR(itemID, expectedFingerprint: fingerprint) else { return }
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
                    text: normalizedSearch,
                    status: normalizedSearch != nil ? .completedWithText : .verifiedNoText
                )
                guard let result = try await repo.applyOCRBatch([update], isStillAuthorized: { [weak self] in
                    await MainActor.run {
                        guard let self else { return false }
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
                      liveItem.canRunOCR else {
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
                              self.contentOperationIsCurrent(startContentGen) else { return }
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
    /// `explicitOCRResult` when it matches `(itemID, fingerprint)`; otherwise runs fresh on-demand
    /// explicit extraction so "Save as Clip" never silently saves a flattened 4 KiB search excerpt.
    func saveExtractedOCRTextFromImage(_ itemID: UUID, intoStackID: UUID? = nil) {
        guard !editsLocked, !lifecycleSuspended, !shuttingDown,
              let item = indexCache.itemsByID[itemID] ?? state.items.first(where: { $0.id == itemID }),
              item.canRunOCR else { return }
        if let explicit = explicitOCRResult, explicit.itemID == itemID, explicit.fingerprint == item.fingerprint {
            saveExtractedOCRTextAsClip(
                explicit.text,
                intoStackID: intoStackID,
                alreadyTruncated: explicit.truncated,
                requiringLiveSource: (itemID, item.fingerprint)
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
                guard let imageData = try await repo.imageDataForOCR(itemID, expectedFingerprint: fingerprint) else { return }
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
                      liveAfterOCR.canRunOCR else {
                    self.status = String(localized: "That item is no longer available.", bundle: L10n.bundle)
                    return
                }
                self.explicitOCRResult = ExplicitOCRResult(itemID: itemID, fingerprint: fingerprint, text: extracted.text, truncated: extracted.truncated)
                if self.previewTargetID == itemID { self.previewOCRText = extracted.text }
                self.saveExtractedOCRTextAsClip(
                    extracted.text,
                    intoStackID: intoStackID,
                    alreadyTruncated: extracted.truncated,
                    requiringLiveSource: (itemID, fingerprint)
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
    /// revision inside the repository FIFO authorization boundary before persisting.
    func saveExtractedOCRTextAsClip(
        _ rawText: String,
        intoStackID: UUID? = nil,
        alreadyTruncated: Bool = false,
        requiringLiveSource: (id: UUID, fingerprint: String)? = nil
    ) {
        guard !editsLocked, let normalized = ClipboardAnnotationPolicy.normalizeExplicitOCRText(rawText), let repository else { return }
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
            var pendingRawTextByID: [UUID: (fingerprint: String, rawText: String?, normalizedText: String?)] = [:]
            var lastFlushTime = ContinuousClock.now

            @MainActor func flushBatch() async {
                guard !pendingBatch.isEmpty else { return }
                let initialBatch = pendingBatch
                let rawMap = pendingRawTextByID
                pendingBatch.removeAll(keepingCapacity: true)
                pendingRawTextByID.removeAll(keepingCapacity: true)
                lastFlushTime = ContinuousClock.now

                // Re-evaluate privacy rules across the entire batch immediately before persistence
                // so a rule added mid-batch can never leak previously buffered OCR results.
                let flushConfig = self.currentSecretIgnoreConfiguration()
                let flushPolicyRev = flushConfig.revision
                var filteredBatch: [OCRBatchUpdate] = []
                filteredBatch.reserveCapacity(initialBatch.count)
                for entry in initialBatch {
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
                    if let result = try await repo.applyOCRBatch(filteredBatch, isStillAuthorized: { [weak self] in
                        await MainActor.run {
                            guard let self else { return false }
                            return !self.isLibraryLocked
                                && !self.lifecycleSuspended
                                && !self.shuttingDown
                                && self.accessGeneration == startAccessGen
                                && self.suspensionGeneration == startSuspensionGen
                                && self.effectiveAutomaticImageOCREnabledForWork
                                && self.currentSecretIgnoreConfiguration().revision == flushPolicyRev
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
                        for id in result.sessionOnlyIDs {
                            guard let info = rawMap[id],
                                  let live = self.indexCache.itemsByID[id] ?? self.state.items.first(where: { $0.id == id }),
                                  live.fingerprint == info.fingerprint,
                                  live.canRunOCR else { continue }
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
                    imageData = try await repo.imageDataForOCR(item.id, expectedFingerprint: item.fingerprint)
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
                    text: normalized,
                    status: normalized != nil ? .completedWithText : .verifiedNoText
                ))
                pendingRawTextByID[item.id] = (item.fingerprint, recognized, normalized)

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
        let liveItems = orderedIDs.compactMap { indexCache.itemsByID[$0] }
        if smartCollectionResolvedGeneration == indexCacheGeneration && smartCollectionResolvedOCRRevision == ocrCache.revision {
            return liveItems
        }
        // While an asynchronous refresh is in flight after a state/OCR change, keep already-matching
        // items visible (avoiding selection flicker) while immediately filtering out any item that
        // no longer matches live metadata/OCR (e.g. unpinned item in an `is:pinned` collection).
        guard let collection = state.effectiveSmartCollections.first(where: { $0.id == id }) else { return [] }
        let parsed = SearchQuery.parse(collection.query)
        guard !parsed.isEmpty, !parsed.hasImpossibleFilter else { return [] }
        let prepared = SearchEngine.prepare(parsed: parsed)
        let stackNames = indexCache.stackNamesByItemID
        let savedIDs = indexCache.savedIDs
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
        let itemsSnapshot = indexCache.allSorted
        let stackNames = indexCache.stackNamesByItemID
        let savedIDs = indexCache.savedIDs
        let ocrSnapshot = ocrCache.textByID

        smartCollectionRefreshTask = Task { [weak self] in
            defer {
                if let self, self.smartCollectionWorkerID == workerID {
                    self.smartCollectionRefreshTask = nil
                }
            }
            let detached = Task.detached(priority: .utility) { () -> ([UUID: [UUID]], [UUID: Int]) in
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
                        ocrTextByID: ocrSnapshot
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
}
