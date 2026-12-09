import AppKit
import Combine
import ImageIO
import ServiceManagement
import WinnelCore
import WinnelPlatform
import WinnelStorage

enum LibraryScope: Hashable { case recent, pinned, all, stack(UUID) }
/// Precomputed validated link action for the preview panel so SwiftUI body avoids parsing full URLs.
enum PreviewLinkAction: Equatable, Sendable { case browser, mail }
/// Why capture stopped. Only an unreadable library locks settings and library edits; a full or
/// partly cleaned-up library stays readable so the user can free space.
enum RecoveryKind: Equatable { case unreadable, storageFull, cleanupFailed, actionFailed }

/// Frozen `(id, copiedAt)` candidate snapshot for timed Clear Recent (15m / 1h) so simulation and
/// execution agree even if a new copy—or consecutive re-copy of the same UUID—arrives while open.
struct ClearRecentWindow: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let approvedItems: [UUID: Date]
}

private enum ShortcutSettingsError: Error, Equatable {
    case duplicatePair
}

@MainActor final class AppModel: ObservableObject {
    @Published var state = LibraryState()
    @Published var searchQuery = "" {
        didSet {
            guard searchQuery != oldValue else { return }
            reconcileVisibleSelection(allowedIDs: [], reset: true)
            searchResults = []
            autoSelectPending = true
            refreshSearch()
        }
    }
    @Published var libraryScope: LibraryScope = .recent { didSet { if libraryScope != oldValue { reconcileVisibleSelection() } } }
    @Published var kindFilter: ClipKind? { didSet { if kindFilter != oldValue { reconcileVisibleSelection() } } }
    @Published var sourceAppFilter: String? { didSet { if sourceAppFilter != oldValue { reconcileVisibleSelection() } } }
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
    @Published var selectedIDs: Set<UUID> = [] {
        didSet {
            if selectedIDs != oldValue {
                selectionRevision += 1
                cancelPendingClipboardAction()
                if let inspected = libraryInspectedItemID, selectedIDs != [inspected] {
                    libraryInspectedItemID = nil
                }
            }
        }
    }
    @Published var selectionOrder: [UUID] = []
    @Published var queue: PasteQueue? { didSet { scheduleQueueExpiry() } }
    @Published var status = String(localized: "Capture is off. Enable it when you are ready.", bundle: L10n.bundle)
    @Published var recoveryMessage: String? { didSet { if recoveryMessage == nil { recoveryKind = nil; recoveryDiagnostic = nil } } }
    @Published private(set) var recoveryKind: RecoveryKind?
    /// Safe operational failure code (vault case / Keychain OSStatus) shown in Recovery Details;
    /// never includes clipboard content, secrets or local paths.
    @Published private(set) var recoveryDiagnostic: String?
    /// True once a load validated the library or a confirmed reset emptied it.
    @Published private(set) var libraryReady = false
    /// Settings and library edits (and their side effects such as login items) are refused
    /// until the library is validated, and while it cannot be read.
    var editsLocked: Bool { recoveryKind == .unreadable || !libraryReady }
    /// Shortcut edits require an open, recovery-free library (including recoverable storage-limit states).
    var shortcutEditsAllowed: Bool { !editsLocked && recoveryMessage == nil }
    /// Setup can be reopened from the menu until it finishes. Before the library loads, and during
    /// recovery, the default state also reads as "not onboarded", so neither counts.
    var needsSetup: Bool { libraryReady && recoveryMessage == nil && !state.settings.onboardingComplete }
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
    @Published var librarySearchQuery = "" {
        didSet {
            guard librarySearchQuery != oldValue else { return }
            librarySearchMatchIDs = []
            refreshLibrarySearch()
        }
    }
    @Published private(set) var librarySearchMatchIDs: Set<UUID> = []
    private var librarySearchTask: Task<Void, Never>?
    /// Incremented each time the palette opens so its view can focus search.
    @Published private(set) var paletteOpenCount = 0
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
    private var retentionTimer: Timer?
    private var searchTask: Task<Void, Never>?
    private var captureTask: Task<Void, Never>?
    private var combinationGeneration = 0
    private var previewGeneration = 0
    private var captureControlGeneration = 0
    private var contentGeneration = 0
    private var selectionRevision = 0
    private var queueGeneration = 0
    private var queueDispatchPending = false
    /// Lock, sleep or user switch suspended capture and plaintext work. Views key the
    /// "Resume after lock or sleep" control on this flag rather than on the monitor state.
    @Published private(set) var lifecycleSuspended = false
    private var contentTasks: [UUID: Task<Void, Never>] = [:]
    private enum ContentOperationKind: Hashable { case preview, cardThumbnails, combination, queuePreparation, queueDispatch, clipboard, exportPreparation }
    private var contentSlots: [ContentOperationKind: (id: UUID, task: Task<Void, Never>)] = [:]
    private var clearClipboardCount: Int?
    private var appliedRevision = -1
    private var lastCommittedSettings = Settings()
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
    private var activeQueuePreparationStackID: UUID?
    private var activeQueuePreparationIDs: Set<UUID> = []
    private var exportGeneration = 0
    /// Every clipboard write claims a token when the user invokes it; an older pending write
    /// that finds a newer token never writes, dispatches, advances a queue or reports success.
    private var clipboardOwner = 0
    private func claimClipboard() -> Int { clipboardOwner += 1; return clipboardOwner }
    private func ownsClipboard(_ token: Int) -> Bool { token == clipboardOwner }
    private var queueExpiryTimer: Timer?
    lazy var monitor = CaptureMonitor(service: pasteboardService, onCapture: { [weak self] payload, source in
        self?.capture(payload, source: source)
    }, onStateChange: { [weak self] new in
        self?.captureState = new
        if new == .suspended {
            self?.lifecycleSuspended = true
            self?.captureControlGeneration += 1
            self?.invalidateContentOperations()
        }
    }, onCaptureFailure: { [weak self] reason in
        guard let self else { return }
        self.refreshClipboardAccessStatus()
        if reason == .permissionDenied { self.status = String(localized: "Capture paused: clipboard access is denied in macOS. Review access in Settings.", bundle: L10n.bundle) }
        else if reason == .permissionRequired { self.status = String(localized: "Capture paused: clipboard access needs your choice. Request access in Settings.", bundle: L10n.bundle) }
    }, onCaptureSkipped: { [weak self] reason in self?.captureSkipped(reason) })
    init(fixtureMode: Bool = false, repository: LibraryRepository? = nil, pasteboard: NSPasteboard? = nil, performanceFixture: PerformanceFixtureSeed? = nil, fixtureRecovery: Bool = false) {
        precondition(performanceFixture == nil || (fixtureMode && pasteboard?.name.rawValue.hasPrefix("org.madeordinary.winnel.performance.") == true), "Performance data requires its isolated named pasteboard")
        precondition(!fixtureRecovery || (fixtureMode && repository == nil && pasteboard == nil && performanceFixture == nil), "Recovery testing requires its generated temporary vault and named pasteboard")
        self.performanceFixture = performanceFixture
        self.fixtureMode = fixtureMode
        self.fixtureRecovery = fixtureRecovery
        self.repository = repository
        self.startupComplete = repository != nil
        self.libraryReady = repository != nil
        let fixtureBoard = fixtureRecovery ? "org.madeordinary.winnel.fixture.recovery." + UUID().uuidString : "org.madeordinary.winnel.fixture"
        pasteboardService = PasteboardService(pasteboard: pasteboard ?? (fixtureMode ? NSPasteboard(name: .init(fixtureBoard)) : .general))
        clipboardAccessStatus = pasteboardService.permissionStatus
    }
    var visibleItems: [ClipboardItem] {
        var items: [ClipboardItem]
        let hasQuery = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasQuery {
            if case .stack(let stackID) = libraryScope, let stack = state.stacks.first(where: { $0.id == stackID }) {
                let matched = Set(searchResults.map(\.id))
                items = stack.memberships.compactMap { m in matched.contains(m.itemID) ? state.items.first(where: { $0.id == m.itemID }) : nil }
            } else {
                items = searchResults
            }
        } else {
            switch libraryScope {
            case .recent: items = state.recentItems
            case .pinned: items = state.items.filter(\.isPinned).sorted { $0.copiedAt > $1.copiedAt }
            case .all: items = state.items.sorted { $0.copiedAt > $1.copiedAt }
            case .stack(let stackID):
                if let stack = state.stacks.first(where: { $0.id == stackID }) {
                    items = stackItems(stack)
                } else {
                    items = state.recentItems
                }
            }
        }
        if let kindFilter { items = items.filter { $0.kind == kindFilter } }
        if let sourceAppFilter { items = items.filter { $0.source.bundleIdentifier == sourceAppFilter } }
        return items
    }
    /// Distinct known source applications across the current library for the local App filter menu.
    var availableSourceApps: [(id: String, name: String)] {
        var byID: [String: String] = [:]
        for item in state.items {
            guard let id = item.source.bundleIdentifier, !id.isEmpty else { continue }
            if byID[id] == nil { byID[id] = item.source.name ?? id }
        }
        return byID.map { (id: $0.key, name: $0.value) }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
    var selectedItems: [ClipboardItem] {
        let ordered = selectionOrder.filter { selectedIDs.contains($0) }
        let rest = state.items.filter { selectedIDs.contains($0.id) && !ordered.contains($0.id) }.sorted { $0.copiedAt > $1.copiedAt }.map(\.id)
        return (ordered + rest).compactMap { id in state.items.first { $0.id == id } }
    }
    var accessibilityGranted: Bool { targetService.hasPermission }
    /// Direct paste stays unavailable until an app/version has observed compatibility evidence.
    var directPasteAvailable: Bool { !targetService.compatibilityRules.isEmpty }
    /// Return is labeled and performed as Copy while no destination supports direct paste.
    var effectiveDefaultAction: ItemAction { state.settings.defaultAction == .paste && directPasteAvailable ? .paste : .copy }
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
                let parent = support.appendingPathComponent("org.madeordinary.winnel", isDirectory: true)
                guard parent.deletingLastPathComponent().resolvingSymlinksInPath() == parent.deletingLastPathComponent().standardizedFileURL else { throw VaultError.unsafePath }
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                directory = parent.appendingPathComponent("vault", isDirectory: true)
                provider = KeychainVaultKeyProvider()
            }
            vaultDirectory = directory
            let repo = try LibraryRepository(directory: directory, provider: provider)
            repository = repo
            let snapshot = try await repo.load(now: Date())
            libraryReady = true
            apply(snapshot)
            onSettingsChanged?(state.settings)
            onUpdatePreference?(state.settings.updateChecksEnabled)
            if afterRecovery {
                // A retry never restarts capture on its own; the user resumes when ready.
                explicitPause = true; monitor.pause(); status = String(localized: "Storage reopened. Resume capture when ready.", bundle: L10n.bundle)
            } else {
                explicitPause = state.settings.capturePaused == true && state.settings.pauseUntil == nil
                resumeIfPermitted()
            }
        } catch {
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
    /// A deletion, recovery, lock or shutdown revokes every pending plaintext operation.
    private func invalidateContentOperations() {
        contentGeneration += 1; queueGeneration += 1; queueDispatchPending = false
        previewGeneration += 1; combinationGeneration += 1; combinationLoading = false
        exportGeneration += 1
        activeQueuePreparationStackID = nil; activeQueuePreparationIDs.removeAll()
        combinationToken = nil
        activeCombinationStackID = nil; activeCombinationItemIDs.removeAll(); activeCombinationOrderedItemIDs.removeAll()
        activeExportStackID = nil; activeExportItemIDs.removeAll()
        for task in contentTasks.values { task.cancel() }
        selectedIDs.removeAll(); selectionOrder.removeAll()
        queue?.cancel(); queue = nil
        previewPayload = nil; previewThumbnailData = nil; previewThumbnailFinished = false; previewLinkAction = nil; combinationPreview = ""
        clearCardThumbnails()
        copiedBadgeTask?.cancel(); lastCopiedItemID = nil
        searchTask?.cancel(); searchResults = []; autoSelectPending = false; previewTargetID = nil
        librarySearchTask?.cancel(); librarySearchMatchIDs = []
    }
    private func clearPreviewState() {
        previewGeneration += 1
        contentSlots[.preview]?.task.cancel()
        previewPayload = nil; previewThumbnailData = nil; previewThumbnailFinished = false; previewLinkAction = nil; previewTargetID = nil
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
    func waitForSettingsWrite() async { await settingsWriteTask?.value }
    func waitForCapture() async { await captureTask?.value }
    var queueExpiryDeadline: Date? { queueExpiryTimer?.isValid == true ? queueExpiryTimer?.fireDate : nil }
    /// Synthetic tests drive the recovery classification without corrupting a real vault.
    func simulateFailure(_ error: Error) {
        precondition(fixtureMode, "Simulated failures are for synthetic tests only")
        fail(error)
    }
    private func apply(_ snapshot: RepositorySnapshot) {
        guard snapshot.revision >= appliedRevision else { return }
        appliedRevision = snapshot.revision
        lastCommittedSettings = snapshot.state.settings
        state = snapshot.state; usageBytes = snapshot.usage
        if let pendingSettings {
            var overlaid = pendingSettings
            if !pendingSettingsTouchesCapture {
                overlaid.captureEnabled = snapshot.state.settings.captureEnabled
                overlaid.capturePaused = snapshot.state.settings.capturePaused
                overlaid.pauseUntil = snapshot.state.settings.pauseUntil
            }
            state.settings = overlaid
        }
        syncCapturePolicy()
        let liveIDs = Set(state.items.map(\.id))
        let liveStackIDs = Set(state.stacks.map(\.id))
        selectedIDs.formIntersection(liveIDs); selectionOrder.removeAll { !selectedIDs.contains($0) }
        pruneCardThumbnails(retaining: liveIDs)
        if let inspected = libraryInspectedItemID, !liveIDs.contains(inspected) {
            libraryInspectedItemID = nil
        }
        if let target = previewTargetID, (!liveIDs.contains(target) || (!selectedIDs.contains(target) && libraryInspectedItemID != target)) {
            clearPreviewState()
        } else if selectedIDs.isEmpty && libraryInspectedItemID == nil && (previewPayload != nil || previewThumbnailData != nil || previewTargetID != nil) {
            clearPreviewState()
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
        if let appID = sourceAppFilter, !state.items.contains(where: { $0.source.bundleIdentifier == appID }) {
            sourceAppFilter = nil
        }
        if snapshot.warning { fail(VaultError.garbageCollectionFailed) }
        refreshSearch()
        refreshLibrarySearch()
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
    private func syncCapturePolicy() {
        pasteboardService.policy.byteLimit = min(max(1, state.settings.captureByteLimit), CapturePolicy.maxByteLimit)
        pasteboardService.policy.skippedKinds = state.settings.effectiveSkippedCaptureKinds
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
    private func fail(_ error: Error) {
        captureControlGeneration += 1
        recoveryDiagnostic = Self.diagnosticText(for: error)
        if (error as? VaultError) == .storageLimit || (error as? LibraryError) == .savedStorageFull {
            recoveryKind = .storageFull
            recoveryMessage = String(localized: "The managed storage budget is full, including encrypted metadata and transaction space. Pins and stacks have been preserved. Open Settings to clear recent history or Saved Stacks to remove items you no longer need, then retry capture.", bundle: L10n.bundle)
        } else if (error as? VaultError) == .garbageCollectionFailed {
            recoveryKind = .cleanupFailed
            recoveryMessage = String(localized: "Your change was saved, but Winnel couldn't finish removing old encrypted files. Capture is paused. Retry to finish the cleanup.", bundle: L10n.bundle)
        } else {
            let unreadable = Self.makesLibraryUnreadable(error)
            recoveryKind = unreadable ? .unreadable : .actionFailed
            if unreadable { libraryReady = false }
            recoveryMessage = unreadable ? String(localized: "Encrypted storage is unavailable or needs recovery. Existing saved content has been preserved. Retry, export the encrypted recovery files, or explicitly reset app data.", bundle: L10n.bundle) : String(localized: "The action could not finish. Existing content is preserved. Check storage and try again.", bundle: L10n.bundle)
        }
        invalidateContentOperations()
        pendingSettings = nil
        pendingSettingsTouchesCapture = false
        pendingSettingsPausedMonitor = false
        shortcutValidationMessage = nil
        lastShortcutErrorMessage = nil
        lastShortcutStatus = nil
        activeCombinationStackID = nil
        activeExportStackID = nil
        state.settings = lastCommittedSettings
        syncCapturePolicy()
        if let onSettingsRollback { onSettingsRollback(state.settings) } else { onSettingsChanged?(state.settings) }
        monitor.pause()
        status = String(localized: "Capture paused: action or storage failed.", bundle: L10n.bundle)
    }
    /// Errors that mean the library can't be trusted as read: a sealed vault failure, a Keychain
    /// error, a refused write, or an authenticated manifest that doesn't decode.
    nonisolated static func makesLibraryUnreadable(_ error: Error) -> Bool {
        error is VaultError || error is KeychainVaultError || error is RepositoryWriteRefused || error is DecodingError
    }
    /// Stable, non-secret diagnostic string for Recovery Details; never includes local paths or user data.
    nonisolated static func diagnosticText(for error: Error) -> String {
        if let keychain = error as? KeychainVaultError { return keychain.diagnosticCode }
        if let vault = error as? VaultError { return vault.diagnosticCode }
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
    private func perform(_ change: @escaping @Sendable (inout LibraryState) throws -> Void, success: String? = nil) {
        guard !shuttingDown else { return }
        guard !editsLocked else { status = String(localized: "Edits are locked until Winnel can open your library.", bundle: L10n.bundle); return }
        Task {
            guard let repository else { status = String(localized: "Storage is not ready.", bundle: L10n.bundle); return }
            do { let snapshot = try await repository.mutate(change); apply(snapshot); if !snapshot.warning, let success { status = success } }
            catch { fail(error) }
        }
    }
    private func capture(_ payload: ClipPayload, source: SourceApplication) {
        guard state.settings.captureEnabled, recoveryMessage == nil, captureState == .active, !shuttingDown else { return }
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
                    await MainActor.run { guard let self else { return false }; return generation == self.captureControlGeneration && self.captureState == .active && !self.lifecycleSuspended && !self.shuttingDown && self.recoveryMessage == nil }
                })
                apply(snapshot)
                if !snapshot.warning, generation == captureControlGeneration, captureState == .active { status = String(localized: "Capture active.", bundle: L10n.bundle) }
            } catch let transition as RepositoryTransitionError {
                apply(transition.snapshot)
                if !(transition.cause is CancellationError) { fail(transition.cause) }
            } catch LibraryError.captureKindFiltered {
                if generation == captureControlGeneration, captureState == .active {
                    status = String(localized: "Last copy skipped by your capture type rules.", bundle: L10n.bundle)
                }
            } catch is CancellationError { }
            catch { fail(error) }
        }
    }
    private func refreshSearch() {
        searchTask?.cancel()
        let query = searchQuery
        guard !lifecycleSuspended, !shuttingDown, !editsLocked else { searchResults = []; autoSelectPending = false; return }
        guard !query.isEmpty, let repository else {
            searchResults = state.search(query)
            autoSelectFirstIfPending()
            return
        }
        searchTask = Task {
            do {
                let result = try await repository.search(query)
                guard !Task.isCancelled, searchQuery == query else { return }
                searchResults = result
                autoSelectFirstIfPending()
            }
            catch { guard !Task.isCancelled else { return }; fail(error) }
        }
    }
    private func refreshLibrarySearch() {
        librarySearchTask?.cancel()
        let query = librarySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !lifecycleSuspended, !shuttingDown, !editsLocked else {
            librarySearchMatchIDs = []
            return
        }
        guard let repository else {
            librarySearchMatchIDs = Set(state.search(query).map(\.id))
            return
        }
        librarySearchTask = Task {
            do {
                let result = try await repository.search(query)
                guard !Task.isCancelled, librarySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
                librarySearchMatchIDs = Set(result.map(\.id))
            } catch {
                guard !Task.isCancelled else { return }
                fail(error)
            }
        }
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
        selectedIDs = [first.id]; selectionOrder = [first.id]
        if palettePreviewDemandActive { loadPreview(first.id) }
    }
    /// Starts each palette session from the newest visible item. Pending selection-dependent
    /// work from the previous session is revoked even when the query is already empty;
    /// an established queue keeps its approved snapshot.
    func prepareForPaletteOpen() {
        palettePreviewVisible = false
        reconcileVisibleSelection(allowedIDs: [], reset: true)
        if searchQuery.isEmpty { autoSelectPending = true; refreshSearch() } else { searchQuery = "" }
        paletteOpenCount += 1
    }
    /// Brings an already open palette forward without touching its query or selection.
    func requestPaletteFocus() {
        if palettePreviewDemandActive, let first = selectedItems.first?.id, first != previewTargetID { loadPreview(first) }
        paletteOpenCount += 1
    }
    /// Arrow keys from the search field move a single selection through the visible results.
    func moveVisibleSelection(by offset: Int) {
        let items = visibleItems
        guard !items.isEmpty else { return }
        let current = selectedItems.first.flatMap { selected in items.firstIndex { $0.id == selected.id } }
        let index = current.map { min(max($0 + offset, 0), items.count - 1) } ?? (offset > 0 ? 0 : items.count - 1)
        let id = items[index].id
        guard selectedIDs != [id] else { return }
        let keepPreview = palettePreviewDemandActive
        reconcileVisibleSelection(allowedIDs: [], reset: true)
        selectedIDs = [id]; selectionOrder = [id]
        if keepPreview { loadPreview(id) }
    }
    private func reconcileVisibleSelection(allowedIDs: Set<UUID>? = nil, reset: Bool = false) {
        let previousFirst = selectedItems.first?.id
        let previousIDs = selectedIDs
        let hadPreviewDemand = previewDemandActive
        selectedIDs.formIntersection(allowedIDs ?? Set(visibleItems.map(\.id)))
        selectionOrder.removeAll { !selectedIDs.contains($0) }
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
        }
        guard reset || previousFirst != selectedItems.first?.id else { return }
        previewGeneration += 1
        contentSlots[.preview]?.task.cancel()
        previewPayload = nil; previewThumbnailData = nil; previewThumbnailFinished = false; previewLinkAction = nil; previewTargetID = nil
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
        guard recoveryMessage == nil else { status = String(localized: "Resolve storage recovery before enabling capture.", bundle: L10n.bundle); return }
        acknowledgeUserPresence()
        captureControlGeneration += 1
        let generation = captureControlGeneration
        Task {
            guard let repository else { return }
            do {
                apply(try await repository.mutate { $0.settings.captureEnabled = true; $0.settings.pauseUntil = nil; $0.settings.capturePaused = false })
                guard recoveryMessage == nil, generation == captureControlGeneration else { return }; explicitPause = false; resumeIfPermitted()
                if captureState == .active { status = String(localized: "Capture active. Earlier clipboard contents were not imported.", bundle: L10n.bundle) }
            } catch { fail(error) }
        }
    }
    func disableCapture() { captureControlGeneration += 1; monitor.stop(); perform({ $0.settings.captureEnabled = false; $0.settings.capturePaused = false }, success: String(localized: "Capture is off.", bundle: L10n.bundle)) }
    func pause(until: Date? = nil) {
        captureControlGeneration += 1; explicitPause = true; monitor.pause()
        perform({ $0.settings.pauseUntil = until; $0.settings.capturePaused = true }, success: until.map { String(localized: "Paused until \($0.formatted(date: .abbreviated, time: .shortened)).", bundle: L10n.bundle) } ?? String(localized: "Paused until you resume.", bundle: L10n.bundle))
    }
    func resumeCapture() {
        guard recoveryMessage == nil, state.settings.captureEnabled else { return }
        captureControlGeneration += 1; let generation = captureControlGeneration
        explicitPause = false
        Task {
            guard let repository else { return }
            do { apply(try await repository.mutate { $0.settings.pauseUntil = nil; $0.settings.capturePaused = false }); if generation == captureControlGeneration { resumeIfPermitted() } }
            catch { fail(error) }
        }
    }
    /// Only explicit controls call this. Timers and notifications use resumeCapture().
    func resumeCaptureFromUser() {
        guard recoveryMessage == nil, state.settings.captureEnabled else { return }
        acknowledgeUserPresence()
        resumeCapture()
    }
    /// Ends only a lock or sleep suspension whose wake or unlock notice was missed. The saved
    /// capture choice still applies: capture stays off, paused or timed-paused as the user left it.
    func endSuspensionFromUser() {
        guard recoveryMessage == nil, lifecycleSuspended || screenLocked else { return }
        acknowledgeUserPresence()
        let generation = captureControlGeneration
        Task { do { guard let repository else { return }; apply(try await repository.mutate { _ = $0.enforceRetention(now: Date()) }); if generation == captureControlGeneration { resumeIfPermitted() } } catch { fail(error) } }
    }
    var isLifecycleSuspended: Bool { lifecycleSuspended }
    /// A click on a Winnel control proves an active, unlocked session, so it may clear a
    /// suspension whose wake or unlock notification was missed.
    private func acknowledgeUserPresence() {
        guard lifecycleSuspended || screenLocked else { return }
        screenLocked = false; lifecycleSuspended = false
    }
    func captureSkipped(_ reason: CaptureSkipReason) {
        guard captureState == .active, recoveryMessage == nil else { return }
        switch reason {
        case .oversized: status = String(localized: "Last copy wasn't saved: together, its formats exceed Winnel's per-copy limit (\(WinnelStyle.captureLimitLabel(state.settings.captureByteLimit)) of data).", bundle: L10n.bundle)
        case .invalidImage:
            let policy = pasteboardService.policy
            status = String(localized: "Last copy wasn't saved: the image is unreadable, has several frames, or is larger than \(policy.dimensionLimit) pixels per side or \(policy.pixelLimit / 1_000_000) megapixels.", bundle: L10n.bundle)
        case .unsupported: status = String(localized: "Last copy wasn't saved: Winnel keeps one text, link or PNG, TIFF or JPEG image per copy, or file references.", bundle: L10n.bundle)
        case .filteredKind: status = String(localized: "Last copy skipped by your capture type rules.", bundle: L10n.bundle)
        default: break
        }
    }
    private func resumeIfPermitted() {
        syncCapturePolicy()
        monitor.exclusions = state.settings.excludedBundleIdentifiers
        guard !lifecycleSuspended else { monitor.suspend(); return }
        guard state.settings.captureEnabled, recoveryMessage == nil, !shuttingDown else { monitor.stop(); return }
        guard !explicitPause else { monitor.pause(); return }
        if state.settings.capturePaused == true && state.settings.pauseUntil == nil { monitor.pause(); status = String(localized: "Capture paused until you resume.", bundle: L10n.bundle) }
        else if let deadline = state.settings.pauseUntil, deadline > Date() { monitor.pause() }
        else { monitor.resume(); refreshClipboardAccessStatus(); if captureState == .active { status = String(localized: "Capture active.", bundle: L10n.bundle) } }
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
        settingsGeneration += 1; let settingsWrite = settingsGeneration
        // Withdrawing update consent takes effect at once, before the write commits.
        if !requested.updateChecksEnabled { onUpdatePreference?(false) }
        let baseline = state.settings
        var settings = requested
        settings.launchAtLogin = loginChoice(requested.launchAtLogin, previous: state.settings.launchAtLogin)
        let committedSettings = settings
        if settings.captureEnabled != baseline.captureEnabled || settings.capturePaused != baseline.capturePaused || settings.pauseUntil != baseline.pauseUntil {
            pendingSettingsTouchesCapture = true
        }
        pendingSettings = settings
        state.settings = settings
        syncCapturePolicy()
        let pauseMonitor = !isShortcutEdit || pendingSettingsPausedMonitor
        var generation: Int?
        if pauseMonitor {
            pendingSettingsPausedMonitor = true
            captureControlGeneration += 1
            generation = captureControlGeneration
            if lifecycleSuspended { monitor.suspend() } else { monitor.pause() }
        }
        settingsWriteTask = Task {
            guard let repository else { return }
            do {
                let snapshot = try await repository.mutate { state in
                    let previous = state.settings.retention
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
                    state.settings = merged
                    if previous != .ramOnly && state.settings.retention == .ramOnly { _ = state.clearRecent() }
                    _ = state.enforceRetention(now: Date())
                }
                if let beforeSettingsApply { await beforeSettingsApply() }
                if settingsWrite == settingsGeneration {
                    pendingSettings = nil
                    pendingSettingsTouchesCapture = false
                    pendingSettingsPausedMonitor = false
                    if snapshot.revision < appliedRevision {
                        state.settings = lastCommittedSettings
                        syncCapturePolicy()
                    }
                }
                apply(snapshot)
                // A newer write supersedes this one: only the latest may publish its effects.
                guard settingsWrite == settingsGeneration else { return }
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
            } catch is ShortcutSettingsError {
                guard settingsWrite == settingsGeneration else { return }
                pendingSettings = nil
                pendingSettingsTouchesCapture = false
                pendingSettingsPausedMonitor = false
                state.settings = lastCommittedSettings
                syncCapturePolicy()
                if let onSettingsRollback { onSettingsRollback(state.settings) } else { onSettingsChanged?(state.settings) }
                if let generation, generation == captureControlGeneration { resumeIfPermitted() }
                let conflictMessage = String(localized: "Open and Queue Next must use different shortcuts. Your previous shortcuts were kept.", bundle: L10n.bundle)
                recordShortcutStatus(conflictMessage)
                shortcutValidationMessage = conflictMessage
            } catch {
                // A superseded request's failure only matters if it shows the library is unreadable.
                if settingsWrite == settingsGeneration || Self.makesLibraryUnreadable(error) { fail(error) }
            }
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
        return result
    }
    func finishOnboarding(capture: Bool? = nil, directPaste: Bool, launchAtLogin: Bool, updates: Bool) {
        guard !editsLocked else { status = String(localized: "Resolve storage recovery before finishing onboarding.", bundle: L10n.bundle); return }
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
        } catch { fail(error) } }
    }
    func completeOnboarding() { perform({ $0.settings.onboardingComplete = true }, success: String(localized: "Ready. Capture starts when you enable it.", bundle: L10n.bundle)) }
    func requestAccessibility() {
        guard !fixtureRecovery else { status = String(localized: "Accessibility requests are disabled in this synthetic recovery fixture.", bundle: L10n.bundle); return }
        let granted = targetService.requestPermissionFromUserAction()
        status = granted ? String(localized: "Accessibility is available. Paste remains limited to validated apps.", bundle: L10n.bundle) : String(localized: "Accessibility has not been granted. Copy remains available.", bundle: L10n.bundle)
    }
    func capturePaletteTarget() { paletteTarget = targetService.captureTarget() }
    func loadPreview(_ id: UUID) {
        previewPayload = nil; previewThumbnailData = nil; previewThumbnailFinished = false; previewLinkAction = nil; previewGeneration += 1
        previewTargetID = nil
        let generation = previewGeneration
        let itemKind = state.items.first { $0.id == id }?.kind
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
                    let thumbnail = bytes.flatMap { CapturePolicy().thumbnail($0) }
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
                guard self.contentOperationIsCurrent(operation), self.previewGeneration == generation, self.selectedItems.first?.id == id else { return }
                self.previewThumbnailData = thumbnail; self.previewThumbnailFinished = true; self.previewLinkAction = linkAction; self.previewPayload = preview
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
    var canCopyPlainText: Bool { selectedItems.count == 1 && [.text, .richText, .url].contains(selectedItems[0].kind) }
    func canCopyPlainText(_ item: ClipboardItem) -> Bool { [.text, .richText, .url].contains(item.kind) }
    func cancelPendingClipboardAction() { contentSlots[.clipboard]?.task.cancel() }
    func copySelected(asPlainText: Bool = false) { useSelected(paste: false, plainText: asPlainText) }
    /// Palette command entry point (e.g. Shift-Return): reconciles against currently visible Palette
    /// results so a newly hidden item cannot be copied before SwiftUI updates.
    func copyVisibleSelected(asPlainText: Bool = false) {
        reconcilePaletteSelectionToVisible()
        let visibleIDs = Set(visibleItems.map(\.id))
        guard selectedItems.count == 1, let item = selectedItems.first, visibleIDs.contains(item.id) else { return }
        useSelected(paste: false, plainText: asPlainText)
    }
    func pasteSelected() { useSelected(paste: true) }
    /// Copies a specific item by explicit identity (used by Quick Copy ⌘1–9, card double-click,
    /// Library inspector, and transformed text copies). Never relies on truncated textPreview.
    func copyItem(_ id: UUID, asPlainText: Bool = false, transform: TextTransform? = nil, dismissPalette: Bool = true) {
        useItem(id, paste: false, plainText: asPlainText, transform: transform, requireSelectionMatch: false, dismissPalette: dismissPalette)
    }
    func pasteItem(_ id: UUID) {
        useItem(id, paste: true, plainText: false, transform: nil, requireSelectionMatch: false, dismissPalette: true)
    }
    func quickInvokeVisibleItem(at index: Int) {
        let items = visibleItems
        guard items.indices.contains(index) else { return }
        let id = items[index].id
        if effectiveDefaultAction == .paste { pasteItem(id) } else { copyItem(id) }
    }
    func copyColorFormat(_ id: UUID, format: ColorFormat, dismissPalette: Bool = false) {
        guard let item = state.items.first(where: { $0.id == id }), [.text, .richText].contains(item.kind) else { return }
        let token = claimClipboard()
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
    private func useSelected(paste: Bool, plainText: Bool = false) {
        guard selectedItems.count == 1, let item = selectedItems.first else { return }
        useItem(item.id, paste: paste, plainText: plainText, transform: nil, requireSelectionMatch: true, dismissPalette: true)
    }
    private func useItem(_ itemID: UUID, paste: Bool, plainText: Bool, transform: TextTransform?, requireSelectionMatch: Bool, dismissPalette: Bool) {
        guard let item = state.items.first(where: { $0.id == itemID }) else { return }
        let needsText = plainText || transform != nil
        guard !needsText || canCopyPlainText(item) else { status = String(localized: "Copy as Plain Text supports text and links.", bundle: L10n.bundle); return }
        let selection = selectionRevision
        let expected = paletteTarget
        let token = claimClipboard()
        runContentOperation(kind: .clipboard) { [self] operation in
            do {
                guard var payload = try await repository?.payloadIfLive(itemID) else { return }
                if needsText {
                    let original = payload
                    guard let converted = try await detachedContent({
                        guard original.fileReferences.isEmpty, let text = original.plainText else { return Optional<ClipPayload>.none }
                        let finalText = transform?.apply(text) ?? text
                        let result = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(finalText.utf8))])
                        guard let size = CapturePolicy().serializedSize(result), size <= PasteboardService.maxOutboundBytes else { return Optional<ClipPayload>.none }
                        return result
                    }) else {
                        if contentOperationIsCurrent(operation), (!requireSelectionMatch || selectionRevision == selection) {
                            status = String(localized: "This item has no supported plain-text representation.", bundle: L10n.bundle)
                        }
                        return
                    }
                    payload = converted
                }
                let selectionValid = !requireSelectionMatch || (selectionRevision == selection && selectedIDs == [itemID])
                guard contentOperationIsCurrent(operation), selectionValid, state.items.contains(where: { $0.id == itemID }), ownsClipboard(token) else { return }
                guard pasteboardService.write(payload) else { status = String(localized: "Clipboard write failed.", bundle: L10n.bundle); return }
                let writtenCount = pasteboardService.changeCount
                markRecentlyCopied(itemID)
                if dismissPalette { onDismissPalette?() }
                if paste, pasteboardService.changeCount != writtenCount { status = String(localized: "Clipboard changed. Paste canceled; copy the selected item again when ready.", bundle: L10n.bundle); return }
                if paste, state.settings.directPasteEnabled, let expected {
                    let result = await targetService.waitForModifiersThenDispatch(to: expected, isCurrent: { [self] in
                        contentOperationIsCurrent(operation) && ownsClipboard(token) && state.settings.directPasteEnabled && pasteboardService.changeCount == writtenCount
                    })
                    guard contentOperationIsCurrent(operation), ownsClipboard(token) else { return }
                    guard pasteboardService.changeCount == writtenCount else { status = String(localized: "Clipboard changed. Paste canceled; copy the selected item again when ready.", bundle: L10n.bundle); return }
                    status = result == .dispatched ? String(localized: "Paste request sent. Destination consumption is unconfirmed.", bundle: L10n.bundle) : String(localized: "Copied. Press Command-V in your destination.", bundle: L10n.bundle)
                    onFeedback?(result == .dispatched ? .pasteSent : .copied)
                } else {
                    status = paste ? String(localized: "Copied. Press Command-V in your destination.", bundle: L10n.bundle) : needsText ? String(localized: "Copied as plain text.", bundle: L10n.bundle) : String(localized: "Copied.", bundle: L10n.bundle)
                    onFeedback?(needsText ? .copiedPlain : .copied)
                }
            } catch { if contentOperationIsCurrent(operation) { fail(error) } }
        }
    }
    func togglePin(_ id: UUID) { perform({ state in guard let item = state.items.first(where: { $0.id == id }) else { return }; _ = try state.setPinned(id, !item.isPinned, now: Date()) }) }
    func createStack(name: String) {
        let ids = selectedItems.map(\.id)
        guard !shuttingDown else { return }
        guard !editsLocked else { status = String(localized: "Edits are locked until Winnel can open your library.", bundle: L10n.bundle); return }
        Task {
            guard let repository else { status = String(localized: "Storage is not ready.", bundle: L10n.bundle); return }
            do {
                let snapshot = try await repository.mutate { state in
                    guard ids.allSatisfy({ id in state.items.contains(where: { $0.id == id }) }) else {
                        throw StaleSelectionError.expired
                    }
                    _ = try state.createStack(name: name, itemIDs: ids)
                }
                apply(snapshot)
                if !snapshot.warning { status = String(localized: "Stack saved.", bundle: L10n.bundle) }
            } catch StaleSelectionError.expired {
                status = String(localized: "An item in this selection is no longer available.", bundle: L10n.bundle)
            } catch {
                fail(error)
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
        perform { _ = $0.deleteStack(id, now: Date()) }
    }
    func addToStack(_ id: UUID) { addItems(selectedItems.map(\.id), toStack: id) }
    func addItems(_ ids: [UUID], toStack id: UUID) {
        guard !ids.isEmpty else { return }
        perform({ state in
            guard let stack = state.stacks.first(where: { $0.id == id }) else { return }
            var members = stack.memberships
            for itemID in ids where state.items.contains(where: { $0.id == itemID }) && !members.contains(where: { $0.itemID == itemID }) {
                members.append(.init(itemID: itemID))
            }
            _ = try state.setMemberships(id, memberships: members, now: Date())
        }, success: String(localized: "Added to stack.", bundle: L10n.bundle))
    }
    func removeFromStack(_ id: UUID, itemID: UUID) { perform { state in guard let stack = state.stacks.first(where: { $0.id == id }) else { return }; _ = try state.setMemberships(id, memberships: stack.memberships.filter { $0.itemID != itemID }, now: Date()) } }
    func associateURL(stackID: UUID, itemID: UUID, url: String?) {
        if let url, !(URL(string: url)?.scheme.map { ["http", "https", "mailto"].contains($0.lowercased()) } ?? false) { status = String(localized: "Use an absolute HTTP, HTTPS or mailto URL.", bundle: L10n.bundle); return }
        perform { state in guard let stack = state.stacks.first(where: { $0.id == stackID }) else { return }; var members = stack.memberships; guard let index = members.firstIndex(where: { $0.itemID == itemID }) else { return }; members[index].associatedURL = url; _ = try state.setMemberships(stackID, memberships: members, now: Date()) }
    }
    func deleteEverywhere(_ id: UUID) { deleteEverywhere([id]) }
    func deleteEverywhere(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        invalidateContentOperations()
        perform({ state in for id in ids { state.deleteEverywhere(id) } }, success: ids.count == 1 ? String(localized: "Deleted from all app locations.", bundle: L10n.bundle) : String(localized: "Deleted \(ids.count) items from all app locations.", bundle: L10n.bundle))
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
    /// Mirrors the settings transaction: switching to RAM-only clears unsaved recent items first.
    func itemsRemovedByRetention(_ retention: Retention) -> Int {
        simulatedRemovals { state in
            let previous = state.settings.retention
            state.settings.retention = retention
            var removed = previous != .ramOnly && retention == .ramOnly ? state.clearRecent() : []
            removed.formUnion(state.enforceRetention(now: Date()))
            return removed
        }.count
    }
    func clearRecent() { invalidateContentOperations(); perform({ _ = $0.clearRecent() }, success: String(localized: "Recent history cleared. Saved items remain.", bundle: L10n.bundle)) }
    func makeClearRecentWindow(since cutoff: Date, title: String) -> ClearRecentWindow {
        let pairs = state.items.filter { $0.isRecent && $0.copiedAt >= cutoff }.map { ($0.id, $0.copiedAt) }
        return ClearRecentWindow(title: title, approvedItems: Dictionary(uniqueKeysWithValues: pairs))
    }
    func itemsRemovedByClearRecent(_ window: ClearRecentWindow) -> Int {
        simulatedRemovals { $0.clearRecent(matching: window.approvedItems) }.count
    }
    func clearRecent(_ window: ClearRecentWindow) {
        guard !window.approvedItems.isEmpty else { return }
        invalidateContentOperations()
        let items = window.approvedItems
        perform({ _ = $0.clearRecent(matching: items) }, success: String(localized: "Matching recent history cleared. Saved items remain.", bundle: L10n.bundle))
    }
    func resetStorageAfterConfirmation() { deleteAllData() }
    func deleteAllData() {
        captureControlGeneration += 1; invalidateContentOperations(); monitor.pause()
        Task { do {
            guard let repository else { status = String(localized: "The storage directory cannot safely be opened. Close other Winnel instances or restore directory access, then retry.", bundle: L10n.bundle); return }
            let resetSnapshot = try await repository.reset()
            libraryReady = true
            // Only an explicit reset of the generated fixture releases its RAM key.
            if let fixtureRecoverySeed { await fixtureRecoverySeed.keys.release() }
            recoveryMessage = nil; explicitPause = true
            apply(resetSnapshot)
            apply(try await repository.mutate { $0.settings.capturePaused = true })
            onSettingsChanged?(state.settings)
            onUpdatePreference?(effectiveUpdateChecksEnabled)
            status = String(localized: "All app content deleted. Capture is paused; resume when ready.", bundle: L10n.bundle)
        } catch { fail(error) } }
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
            guard contentOperationIsCurrent(operation), queueGeneration == generation, sourceValid(), !entries.isEmpty else { return }; queue = .init(entries: entries, mode: mode, now: Date()); status = mode == .paste ? String(localized: "Queue ready. Next validates your target and sends one paste request.", bundle: L10n.bundle) : String(localized: "Queue ready. Each Next copies one item; paste it with Command-V.", bundle: L10n.bundle)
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
        let mode = queue!.mode, position = queue!.position, generation = queueGeneration
        let target = mode == .paste ? targetService.captureTarget() : nil
        runContentOperation(kind: .queueDispatch) { [self] operation in
            guard !expireQueue(), !queueDispatchPending, queueGeneration == generation, queue?.current?.id == entry.id, queue?.position == position, ownsClipboard(token) else { return }
            queueDispatchPending = true
            defer { if queueGeneration == generation { queueDispatchPending = false } }
            guard pasteboardService.write(entry.payload) else { queue?.recordDispatch(success: false, now: Date()); status = String(localized: "Clipboard write failed. Queue did not advance.", bundle: L10n.bundle); return }
            let writtenCount = pasteboardService.changeCount
            if mode == .paste {
                guard state.settings.directPasteEnabled, let target else { queue?.recordDispatch(success: false, now: Date()); status = String(localized: "Copied for manual paste. Queue did not advance; switch to Copy Next or retry.", bundle: L10n.bundle); return }
                let result = await targetService.waitForModifiersThenDispatch(to: target, isCurrent: { [self] in
                    !expireQueue() && contentOperationIsCurrent(operation) && ownsClipboard(token) && queueGeneration == generation && queue?.position == position && queue?.current?.id == entry.id && queue?.mode == mode && state.settings.directPasteEnabled && pasteboardService.changeCount == writtenCount
                })
                guard !expireQueue(), contentOperationIsCurrent(operation), ownsClipboard(token), queueGeneration == generation, queue?.position == position, queue?.current?.id == entry.id else { return }
                guard result == .dispatched else {
                    queue?.recordDispatch(success: false, now: Date())
                    status = pasteboardService.changeCount == writtenCount ? String(localized: "Copied for manual paste. Queue did not advance; switch to Copy Next or retry.", bundle: L10n.bundle) : String(localized: "Clipboard changed. Queue did not advance; use Next to copy this item again.", bundle: L10n.bundle)
                    return
                }
                status = String(localized: "Paste request sent. Destination consumption is unconfirmed.", bundle: L10n.bundle)
            } else { status = String(localized: "Copied queue item. Press Command-V in your destination.", bundle: L10n.bundle) }
            queue?.recordDispatch(success: true, now: Date())
            if let queue { onFeedback?(queue.isComplete ? .queueFinished(queue.entries.count) : (mode == .paste ? .queuePasteSent(queue.position, queue.entries.count) : .queueStep(queue.position, queue.entries.count))) }
        }
    }
    func backInQueue() { guard !expireQueue() else { return }; queueGeneration += 1; queueDispatchPending = false; queue?.back(now: Date()) }
    func cancelQueue() { queueGeneration += 1; queueDispatchPending = false; queue?.cancel(); queue = nil }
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
    func copyCombination(token: UUID) {
        guard contentOperationIsCurrent(contentGeneration), combinationSourceIsValid(for: token) else { return }
        _ = claimClipboard()
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(combinationPreview.utf8))])
        let written = pasteboardService.write(payload)
        status = written ? String(localized: "Exact preview copied.", bundle: L10n.bundle) : String(localized: "Preview exceeds the clipboard limit.", bundle: L10n.bundle)
        if written { onFeedback?(.copied) }
    }
    func pasteCombination(token: UUID) {
        guard contentOperationIsCurrent(contentGeneration), combinationSourceIsValid(for: token) else { return }
        let expectedComboGen = combinationGeneration
        let clipboardToken = claimClipboard()
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(combinationPreview.utf8))])
        guard pasteboardService.write(payload) else { status = String(localized: "Preview exceeds the clipboard limit.", bundle: L10n.bundle); return }
        let writtenCount = pasteboardService.changeCount
        let target = paletteTarget; onDismissPalette?()
        runContentOperation(kind: .clipboard) { [self] operation in await Task.yield()
            let comboStillValid: () -> Bool = {
                self.combinationGeneration == expectedComboGen &&
                self.combinationSourceIsValid(for: token)
            }
            guard contentOperationIsCurrent(operation), ownsClipboard(clipboardToken), comboStillValid() else { return }
            guard pasteboardService.changeCount == writtenCount else { status = String(localized: "Clipboard changed. Paste canceled; copy the preview again when ready.", bundle: L10n.bundle); return }
            if state.settings.directPasteEnabled, let target {
                let result = await targetService.waitForModifiersThenDispatch(to: target, isCurrent: { [self] in
                    contentOperationIsCurrent(operation) && ownsClipboard(clipboardToken) && comboStillValid() && state.settings.directPasteEnabled && pasteboardService.changeCount == writtenCount
                })
                guard contentOperationIsCurrent(operation), ownsClipboard(clipboardToken), comboStillValid() else { return }
                guard pasteboardService.changeCount == writtenCount else { status = String(localized: "Clipboard changed. Paste canceled; copy the preview again when ready.", bundle: L10n.bundle); return }
                status = result == .dispatched ? String(localized: "Exact preview paste request sent. Consumption is unconfirmed.", bundle: L10n.bundle) : String(localized: "Exact preview copied. Press Command-V in your destination.", bundle: L10n.bundle)
                onFeedback?(result == .dispatched ? .pasteSent : .copied)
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
        stack.memberships.compactMap { membership in state.items.first { $0.id == membership.itemID } }
    }
    /// Synthetic diagnostics render Settings as for a loaded library.
    func markLibraryReadyForDiagnostics() { precondition(fixtureMode, "Diagnostics only"); libraryReady = true }
    func exportSelected() { exportSelection(format: .markdown, includeImages: false) }
    nonisolated private static func resolvingFileMetadata(_ payload: ClipPayload) -> ClipPayload {
        var result = payload
        result.fileReferences = payload.fileReferences.map(FileReferenceMetadata.resolve)
        return result
    }
    func exportSelection(format: ExportFormat, includeImages: Bool, stackID: UUID? = nil) {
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
                bytes += item.payloadByteCount; guard bytes <= LibraryRepository.ramBudget else { status = String(localized: "Export selection exceeds the 64 MiB preview limit.", bundle: L10n.bundle); return }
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
                return try ExportBuilder.make(entries: resolved, title: title, format: format, includeImages: includeImages)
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
                guard confirmation.runModal() == .alertFirstButtonReturn, contentOperationIsCurrent(operation), generation == exportGeneration, sourceValid() else { return }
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
        status = pasteboardService.clear(expectedChangeCount: count) ? String(localized: "System clipboard cleared.", bundle: L10n.bundle) : String(localized: "Clipboard changed; the newer copy was preserved.", bundle: L10n.bundle)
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
        invalidateContentOperations()
        Task { do {
            if let fixtureRecoverySeed { await fixtureRecoverySeed.keys.release() }
            guard let repository else { startupComplete = false; recoveryMessage = nil; await start(afterRecovery: true); return }
            let snapshot = try await repository.load(now: Date())
            libraryReady = true
            recoveryMessage = nil
            apply(snapshot)
            guard recoveryMessage == nil else { return }
            // Same callbacks as a successful startup: saved shortcuts return, capture stays paused.
            onSettingsChanged?(state.settings)
            onUpdatePreference?(effectiveUpdateChecksEnabled)
            explicitPause = true
            if state.settings.captureEnabled { monitor.pause() } else { monitor.stop() }
            status = String(localized: "Storage reopened. Resume capture when ready.", bundle: L10n.bundle)
        } catch { fail(error) } }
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
        lifecycleSuspended = true; captureControlGeneration += 1; invalidateContentOperations(); monitor.suspend()
    }
    func handleScreenUnlocked() { screenLocked = false; resumeAfterWake() }
    /// Wake and session activation never end a suspension while the screen is known to be locked.
    func resumeAfterWake() {
        guard !screenLocked, !screenLockProbe() else { return }
        lifecycleSuspended = false
        let generation = captureControlGeneration
        guard !editsLocked else { return }
        Task { do { guard let repository else { return }; apply(try await repository.mutate { _ = $0.enforceRetention(now: Date()) }); if generation == captureControlGeneration { resumeIfPermitted() } } catch { fail(error) } }
    }
    private func tick() {
        expireQueue()
        expireTimedPause()
        // Maintenance never tries to write a library that can't be read.
        guard !editsLocked else { return }
        let ids = queue?.retainedIDs ?? []
        perform { _ = $0.enforceRetention(now: Date(), sessionRetainedIDs: ids) }
    }
    func expireTimedPause(now: Date = Date()) {
        if let until = state.settings.pauseUntil, until <= now, recoveryMessage == nil { explicitPause = false; resumeCapture() }
    }
    func shutdown() async {
        captureControlGeneration += 1; shuttingDown = true; invalidateContentOperations(); monitor.stop(); retentionTimer?.invalidate(); queueExpiryTimer?.invalidate(); searchTask?.cancel(); librarySearchTask?.cancel()
        do { if let repository, !editsLocked { apply(try await repository.mutate { _ = $0.enforceRetention(now: Date(), endingSession: true) }) } } catch { fail(error) }
        if fixtureMode, let vaultDirectory { try? FileManager.default.removeItem(at: vaultDirectory) }
    }
}
