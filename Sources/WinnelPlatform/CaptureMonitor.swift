import AppKit
import WinnelCore

public enum CaptureState: String, Sendable { case disabled, active, paused, suspended }

public struct SettledClipboardProvenance: Equatable, Sendable {
    public var changeCount: Int
    public var involvedBundleIdentifiers: Set<String>
    public var verifiedNonExcluded: Bool
}

@MainActor public final class CaptureMonitor {
    public private(set) var state: CaptureState = .disabled
    public var exclusions: Set<String> = []
    public var secretIgnore: SecretIgnoreConfiguration = .disabled
    public var onCapture: (ClipPayload, SourceApplication) -> Void
    public var onCaptureFailure: (CaptureSkipReason) -> Void
    /// Reports copies the user would expect to see but Winnel could not keep. Private markers stay silent.
    public var onCaptureSkipped: (CaptureSkipReason) -> Void
    public var onStateChange: (CaptureState) -> Void
    public var onIgnoreNextCopyChanged: ((Bool) -> Void)?
    public var onIgnoreNextCopyConsumed: (() -> Void)?
    public var onIgnoreNextCopyExpired: (() -> Void)?
    /// Internal test hook invoked between sampling `changeCount` and inspecting pasteboard metadata
    /// while Ignore Next Copy is armed, enabling deterministic race testing.
    public var beforeIgnoreNextCopyMetadataInspection: (() -> Void)?
    public private(set) var ignoreNextCopyActive = false
    public private(set) var ignoreNextCopyExpiresAt: Date?
    private let reader: PasteboardSnapshotReader
    private var generation = 0
    private var readInFlight = false
    private var readTask: Task<Void, Never>?
    private let permissionStatus: () -> ClipboardAccessStatus
    private let frontmostApplicationProvider: () -> (bundleIdentifier: String?, name: String?)
    private let service: PasteboardService
    private var timer: Timer?
    private var ignoreNextCopyTimer: Timer?
    private var ignoreNextCopyBaselineChangeCount: Int?
    private var ignoredChangeCount: Int?
    /// Separate change-count record for Secret Ignore Rule skips so they block `{{clipboard}}`
    /// even when app exclusions are empty, without consuming or re-arming Ignore Next Copy.
    private var deniedSecretChangeCount: Int?
    private var selfClearedChangeCount: Int?
    private var lastCount: Int
    private var previousForeground: String?
    private var idleTicks = 0
    private var pendingSource: SourceApplication?
    private var pendingPrevious: String?
    private var pendingChangeEpoch: Int?
    private var pendingObservedBundleIDs: Set<String> = []
    private var pendingObservedExcluded = false
    private var observedBundleIDsSinceLastPoll: Set<String> = []
    private var lastSettledProvenance: SettledClipboardProvenance?
    nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var distributedObservers: [NSObjectProtocol] = []
    public init(service: PasteboardService = .init(), onCapture: @escaping (ClipPayload, SourceApplication) -> Void, onStateChange: @escaping (CaptureState) -> Void = { _ in }, onCaptureFailure: @escaping (CaptureSkipReason) -> Void = { _ in }, onCaptureSkipped: @escaping (CaptureSkipReason) -> Void = { _ in }, permissionStatus: (() -> ClipboardAccessStatus)? = nil, frontmostApplicationProvider: (() -> (bundleIdentifier: String?, name: String?))? = nil) {
        self.service = service; self.reader = PasteboardSnapshotReader(name: service.pasteboard.name.rawValue); self.onCapture = onCapture; self.onStateChange = onStateChange; self.onCaptureFailure = onCaptureFailure; self.onCaptureSkipped = onCaptureSkipped; self.permissionStatus = permissionStatus ?? { service.permissionStatus }; self.frontmostApplicationProvider = frontmostApplicationProvider ?? { let app = NSWorkspace.shared.frontmostApplication; return (app?.bundleIdentifier, app?.localizedName) }; lastCount = service.changeCount
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.suspend() } })
        }
        // Track every app activation between polls so a brief App A -> Excluded App -> App A
        // transition cannot slip past exclusions between polling ticks.
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            let bundleID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            MainActor.assumeIsolated {
                self?.recordActivatedApplication(bundleIdentifier: bundleID)
            }
        })
        distributedObservers.append(DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.suspend() } })
    }
    deinit {
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        for observer in distributedObservers { DistributedNotificationCenter.default().removeObserver(observer) }
    }
    /// Exposed internally for deterministic tests verifying between-poll app-switch exclusion tracking.
    public func recordActivatedApplication(bundleIdentifier: String?) {
        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            observedBundleIDsSinceLastPoll.insert(bundleIdentifier)
            if pendingSource != nil {
                pendingObservedBundleIDs.insert(bundleIdentifier)
                if exclusions.contains(bundleIdentifier) { pendingObservedExcluded = true }
            }
            // If a read is already in flight and an excluded app (or different foreground app)
            // activates before it publishes, invalidate that in-flight read immediately.
            if readInFlight && (exclusions.contains(bundleIdentifier) || bundleIdentifier != previousForeground) {
                generation += 1
                readTask?.cancel()
            }
        }
        if state == .active, service.changeCount != lastCount || pendingSource != nil {
            idleTicks = 0
            poll()
        }
    }
    public func enable() { resume() }
    public func resume() {
        generation += 1; readTask?.cancel()
        _ = reconcileArmedIgnoreNextCopyChange(consumeOnQualifying: true, finalizePendingEmpty: true)
        clearArmedIgnoreNextCopyState(expired: false)
        // Retain an already-consumed `ignoredChangeCount` and `deniedSecretChangeCount` while the
        // pasteboard still holds that exact generation so `{{clipboard}}` cannot read it after pause/resume.
        if let ignored = ignoredChangeCount, service.changeCount != ignored {
            ignoredChangeCount = nil
        }
        if let denied = deniedSecretChangeCount, service.changeCount != denied {
            deniedSecretChangeCount = nil
        }
        lastCount = service.changeCount
        pendingSource = nil; pendingPrevious = nil; pendingChangeEpoch = nil; pendingObservedBundleIDs.removeAll(); pendingObservedExcluded = false
        observedBundleIDsSinceLastPoll.removeAll()
        lastSettledProvenance = nil
        previousForeground = frontmostApplicationProvider().bundleIdentifier
        guard preflightPermission() else { return }
        idleTicks = 0; setState(.active); schedule()
    }
    public func pause() {
        generation += 1; readTask?.cancel()
        _ = reconcileArmedIgnoreNextCopyChange(consumeOnQualifying: true, finalizePendingEmpty: true)
        clearArmedIgnoreNextCopyState(expired: false)
        pendingSource = nil; pendingPrevious = nil; pendingChangeEpoch = nil; pendingObservedBundleIDs.removeAll(); pendingObservedExcluded = false; observedBundleIDsSinceLastPoll.removeAll(); lastSettledProvenance = nil; timer?.invalidate(); timer = nil; setState(.paused)
    }
    public func suspend() {
        generation += 1; readTask?.cancel()
        _ = reconcileArmedIgnoreNextCopyChange(consumeOnQualifying: true, finalizePendingEmpty: true)
        clearArmedIgnoreNextCopyState(expired: false)
        pendingSource = nil; pendingPrevious = nil; pendingChangeEpoch = nil; pendingObservedBundleIDs.removeAll(); pendingObservedExcluded = false; observedBundleIDsSinceLastPoll.removeAll(); lastSettledProvenance = nil; timer?.invalidate(); timer = nil; setState(.suspended)
    }
    public func stop() {
        generation += 1; readTask?.cancel()
        _ = reconcileArmedIgnoreNextCopyChange(consumeOnQualifying: true, finalizePendingEmpty: true)
        clearArmedIgnoreNextCopyState(expired: false)
        pendingSource = nil; pendingPrevious = nil; pendingChangeEpoch = nil; pendingObservedBundleIDs.removeAll(); pendingObservedExcluded = false; observedBundleIDsSinceLastPoll.removeAll(); lastSettledProvenance = nil; timer?.invalidate(); timer = nil; setState(.disabled)
    }
    /// Records a clipboard clear initiated by Winnel itself (using the exact changeCount returned
    /// by `prepareForNewContents`) so it never consumes an armed Ignore Next Copy and never masks
    /// a racing external copy.
    public func recordOwnClipboardClear(changeCount: Int) {
        selfClearedChangeCount = changeCount
        if ignoreNextCopyActive {
            ignoreNextCopyBaselineChangeCount = changeCount
        }
    }
    /// Arms a one-shot skip against the current pasteboard change counter. Consumes the next
    /// qualifying external clipboard change BEFORE requesting any payload bytes, auto-expires
    /// after `expiresAfter` seconds, preserves any unpolled qualifying copy across pause/suspend/
    /// stop/expiry/re-arm, and blocks `{{clipboard}}` snippet substitution on the ignored generation.
    @discardableResult public func armIgnoreNextCopy(expiresAfter seconds: TimeInterval = 60, now: Date = Date()) -> Bool {
        guard state == .active, seconds > 0 else { return false }
        // Preserve any qualifying (or unresolved empty) external copy from a prior armed window before re-arming.
        if ignoreNextCopyActive {
            _ = reconcileArmedIgnoreNextCopyChange(consumeOnQualifying: true, finalizePendingEmpty: true)
        }
        ignoreNextCopyTimer?.invalidate()
        ignoreNextCopyBaselineChangeCount = service.changeCount
        ignoreNextCopyExpiresAt = now.addingTimeInterval(seconds)
        let wasActive = ignoreNextCopyActive
        ignoreNextCopyActive = true
        let expiryTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleIgnoreNextCopyExpiry() }
        }
        expiryTimer.tolerance = min(1.0, seconds * 0.1)
        ignoreNextCopyTimer = expiryTimer
        if !wasActive { onIgnoreNextCopyChanged?(true) }
        return true
    }
    private func handleIgnoreNextCopyExpiry() {
        // Consume any qualifying or unresolved-empty copy made inside the armed window before expiring.
        if reconcileArmedIgnoreNextCopyChange(consumeOnQualifying: true, finalizePendingEmpty: true, expiredOnEmptyFinalize: true) {
            return
        }
        clearArmedIgnoreNextCopyState(expired: true)
    }
    /// Disarms Ignore Next Copy. Reconciles any unpolled qualifying (or unresolved empty) copy
    /// that already arrived while armed before clearing state so an explicit Cancel cannot expose
    /// a protected copy. Returns `true` if a pending copy was consumed rather than simply canceled.
    @discardableResult public func disarmIgnoreNextCopy(expired: Bool = false) -> Bool {
        if ignoreNextCopyActive, reconcileArmedIgnoreNextCopyChange(consumeOnQualifying: true, finalizePendingEmpty: true) {
            return true
        }
        clearArmedIgnoreNextCopyState(expired: expired)
        return false
    }
    private func clearArmedIgnoreNextCopyState(expired: Bool) {
        ignoreNextCopyTimer?.invalidate()
        ignoreNextCopyTimer = nil
        ignoreNextCopyBaselineChangeCount = nil
        ignoreNextCopyExpiresAt = nil
        if ignoreNextCopyActive {
            ignoreNextCopyActive = false
            onIgnoreNextCopyChanged?(false)
            if expired { onIgnoreNextCopyExpired?() }
        }
    }
    private enum IgnoreQualification {
        case qualifying
        case nonQualifying
        case pendingEmpty
        case unstable
    }
    /// Metadata-only check (never requests provider bytes) with generation-stability rechecks
    /// before and after EVERY metadata inspection step (`pasteboardItems`, `$0.types`, and
    /// `hasBlockedMarker`) so a racing external copy or unreadable metadata can never advance
    /// the baseline prematurely or be associated with an older generation.
    private func evaluateIgnoreNextCopyQualification(for expectedCount: Int) -> IgnoreQualification {
        if selfClearedChangeCount == expectedCount { return .nonQualifying }
        beforeIgnoreNextCopyMetadataInspection?()
        guard service.changeCount == expectedCount else { return .unstable }
        guard let items = service.pasteboard.pasteboardItems else {
            // Unreadable nil item list is unresolved metadata, never confirmed non-qualifying.
            return .unstable
        }
        guard service.changeCount == expectedCount else { return .unstable }
        if items.isEmpty {
            // An external clear (e.g. password-manager auto-clear OR `clearContents()` right before
            // same-generation `writeObjects()`) stays `.pendingEmpty` during live polling so it
            // neither burns the one-shot arm nor allows `{{clipboard}}` until settled, and fails
            // closed if the user cancels/pauses/expires while still unresolved.
            return service.changeCount == expectedCount ? .pendingEmpty : .unstable
        }
        let hasAnyTypes = items.contains { !$0.types.isEmpty }
        guard service.changeCount == expectedCount else { return .unstable }
        guard hasAnyTypes else {
            return .unstable
        }
        let blocked = CapturePolicy.hasBlockedMarker(on: service.pasteboard, items: items)
        guard service.changeCount == expectedCount else { return .unstable }
        return blocked ? .nonQualifying : .qualifying
    }
    /// Reconciles any unpolled pasteboard generation that arrived while Ignore Next Copy is armed.
    /// Returns `true` if a qualifying (or persistently racing/unresolved) external change was
    /// consumed and recorded in `ignoredChangeCount`.
    @discardableResult private func reconcileArmedIgnoreNextCopyChange(consumeOnQualifying: Bool, finalizePendingEmpty: Bool, expiredOnEmptyFinalize: Bool = false) -> Bool {
        guard ignoreNextCopyActive, let baseline = ignoreNextCopyBaselineChangeCount else { return false }
        var attempts = 0
        while attempts < 3 {
            attempts += 1
            let count = service.changeCount
            guard count != baseline else { return false }
            switch evaluateIgnoreNextCopyQualification(for: count) {
            case .nonQualifying:
                // Recheck stability immediately before advancing baseline so a racing copy never
                // inherits a non-qualifying verdict.
                guard service.changeCount == count else { continue }
                lastCount = count
                ignoreNextCopyBaselineChangeCount = count
                lastSettledProvenance = nil
                pendingSource = nil; pendingPrevious = nil; pendingChangeEpoch = nil
                pendingObservedBundleIDs.removeAll(); pendingObservedExcluded = false
                return false
            case .pendingEmpty:
                guard service.changeCount == count else { continue }
                if finalizePendingEmpty {
                    // Lifecycle transition, Cancel, or expiry with an unresolved external clear:
                    // fail closed so a late same-generation write can never leak to {{clipboard}}.
                    lastCount = count
                    ignoredChangeCount = count
                    lastSettledProvenance = nil
                    pendingSource = nil; pendingPrevious = nil; pendingChangeEpoch = nil
                    pendingObservedBundleIDs.removeAll(); pendingObservedExcluded = false
                    clearArmedIgnoreNextCopyState(expired: expiredOnEmptyFinalize)
                    return true
                }
                // Keep Ignore Next Copy armed and keep `baseline` unchanged: `isIgnoredChangeCount`
                // continues blocking `{{clipboard}}` for `count`, ordinary capture skips `count`,
                // and a late write at `count` (or a real copy at `count + 1`) will consume normally.
                lastCount = count
                lastSettledProvenance = nil
                pendingSource = nil; pendingPrevious = nil; pendingChangeEpoch = nil
                pendingObservedBundleIDs.removeAll(); pendingObservedExcluded = false
                return false
            case .qualifying:
                // Consume the qualifying external change BEFORE requesting any payload bytes.
                lastCount = count
                ignoredChangeCount = count
                lastSettledProvenance = nil
                pendingSource = nil; pendingPrevious = nil; pendingChangeEpoch = nil
                pendingObservedBundleIDs.removeAll(); pendingObservedExcluded = false
                clearArmedIgnoreNextCopyState(expired: false)
                if consumeOnQualifying { onIgnoreNextCopyConsumed?() }
                return true
            case .unstable:
                continue
            }
        }
        // Fail closed if metadata stayed unreadable or raced across all retries: ignore the latest generation.
        let latest = service.changeCount
        lastCount = latest
        ignoredChangeCount = latest
        lastSettledProvenance = nil
        pendingSource = nil; pendingPrevious = nil; pendingChangeEpoch = nil
        pendingObservedBundleIDs.removeAll(); pendingObservedExcluded = false
        clearArmedIgnoreNextCopyState(expired: false)
        if consumeOnQualifying { onIgnoreNextCopyConsumed?() }
        return true
    }
    /// Returns true when `changeCount` was skipped by Ignore Next Copy (or arrived unpolled while armed).
    public func isIgnoredChangeCount(_ changeCount: Int) -> Bool {
        if ignoredChangeCount == changeCount { return true }
        if ignoreNextCopyActive, let baseline = ignoreNextCopyBaselineChangeCount, changeCount != baseline {
            return true
        }
        return false
    }
    /// Immediately polls when active (for example right before opening the palette) so a copy made
    /// milliseconds earlier is never missed.
    public func pollNow() {
        guard state == .active else { return }
        idleTicks = 0
        poll()
    }
    /// Returns the monitor's current clipboard permission status (respecting test-injected overrides).
    public func currentPermissionStatus() -> ClipboardAccessStatus { permissionStatus() }
    /// Returns whether `{{clipboard}}` snippet substitution is permitted for `changeCount`
    /// under `currentExclusions`. Always rejects generations skipped by Ignore Next Copy or
    /// Secret Ignore Rules (even when app exclusions are empty).
    public func permitsSnippetClipboard(changeCount: Int, currentExclusions: Set<String>) -> Bool {
        if isIgnoredChangeCount(changeCount) || deniedSecretChangeCount == changeCount { return false }
        if currentExclusions.isEmpty { return true }
        guard state == .active,
              let provenance = lastSettledProvenance,
              provenance.changeCount == changeCount,
              provenance.verifiedNonExcluded,
              !provenance.involvedBundleIdentifiers.isEmpty else { return false }
        return provenance.involvedBundleIdentifiers.isDisjoint(with: currentExclusions)
    }
    /// Reads explicit plain text for snippet `{{clipboard}}` substitution through the serialized
    /// pasteboard reader, honoring injected/OS clipboard permission gates before touching providers.
    public func readPlainTextForSnippet(expectedChangeCount: Int, maxUTF8Bytes: Int = SnippetRenderer.defaultMaxOutputUTF8Bytes) async -> SnippetClipboardReadResult {
        let status = permissionStatus()
        switch status {
        case .denied: return .permissionDenied
        case .required: return .permissionRequired
        case .allowed: break
        }
        return await reader.readPlainTextForSnippet(expectedChangeCount: expectedChangeCount, maxUTF8Bytes: maxUTF8Bytes, preflightPermission: status)
    }
    private func preflightPermission() -> Bool {
        switch permissionStatus() {
        case .allowed: return true
        case .denied: pause(); onCaptureFailure(.permissionDenied); return false
        case .required: pause(); onCaptureFailure(.permissionRequired); return false
        }
    }
    private func setState(_ new: CaptureState) { state = new; onStateChange(new) }
    private func schedule() {
        timer?.invalidate()
        // Winnel is an accessory menu-bar app, so NSApp.isActive is normally false while the user
        // copies in other apps. Poll adaptively by actual activity rather than foreground state.
        let delay: TimeInterval
        if pendingSource != nil {
            delay = 0.06
        } else if idleTicks <= 25 {
            delay = 0.12
        } else if idleTicks <= 65 {
            delay = 0.5
        } else {
            delay = 1.0
        }
        let next = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.poll() } }
        next.tolerance = pendingSource != nil ? 0.01 : delay * 0.2
        timer = next
    }
    /// A skip is reported only when no item now carries a blocked marker; unreadable item lists stay silent.
    static func mayReportSkip(on pasteboard: NSPasteboard) -> Bool {
        guard let items = pasteboard.pasteboardItems else { return false }
        return !CapturePolicy.hasBlockedMarker(on: pasteboard, items: items)
    }
    /// Lets callers and tests check whether a bounded read is pending or in flight.
    public var hasPendingRead: Bool { readInFlight || pendingSource != nil }
    /// Lets deterministic tests join a read already in flight instead of sleeping.
    public func waitForPendingRead() async { await readTask?.value }
    /// Bounded wait for the specific pasteboard change count to finish settling and reading
    /// (used by `{{clipboard}}` snippet expansion under active exclusions). Never awaits a
    /// potentially stalled provider unboundedly beyond its deadline.
    public func waitForSettledProvenance(changeCount: Int) async {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
        while state == .active && service.changeCount == changeCount && ContinuousClock.now < deadline {
            if !hasPendingRead { return }
            if Task.isCancelled { return }
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
        }
    }
    public func poll(now: Date = Date()) {
        guard state == .active, preflightPermission() else { return }
        let app = frontmostApplicationProvider()
        let foreground = app.bundleIdentifier
        let oldForeground = previousForeground
        let intervening = observedBundleIDsSinceLastPoll
        observedBundleIDsSinceLastPoll.removeAll()
        if oldForeground != foreground || !intervening.isEmpty { generation += 1 }
        previousForeground = foreground
        // Check any unpolled change against an armed Ignore Next Copy BEFORE checking expiry so a
        // copy made just before the 60s window elapsed can never leak into ordinary capture.
        if ignoreNextCopyActive {
            let expiringNow = ignoreNextCopyExpiresAt.map { now >= $0 } ?? false
            if reconcileArmedIgnoreNextCopyChange(consumeOnQualifying: true, finalizePendingEmpty: expiringNow, expiredOnEmptyFinalize: expiringNow) {
                idleTicks = 0
                schedule()
                return
            }
            if expiringNow {
                clearArmedIgnoreNextCopyState(expired: true)
            } else if let baseline = ignoreNextCopyBaselineChangeCount, service.changeCount != baseline {
                // Pending unresolved empty generation: stay armed and skip ordinary capture until settled.
                schedule()
                return
            }
        }
        let count = service.changeCount
        if count != lastCount {
            if ignoredChangeCount != count { ignoredChangeCount = nil }
            if deniedSecretChangeCount != count { deniedSecretChangeCount = nil }
            if selfClearedChangeCount != count { selfClearedChangeCount = nil }
            lastCount = count; idleTicks = 0
            lastSettledProvenance = nil
            pendingSource = SourceApplication(bundleIdentifier: foreground, name: app.name, confidence: foreground == nil ? .unknown : .inferred)
            pendingPrevious = oldForeground
            pendingChangeEpoch = generation
            pendingObservedBundleIDs = intervening
            if let fg = foreground, !fg.isEmpty { pendingObservedBundleIDs.insert(fg) }
            if let old = oldForeground, !old.isEmpty { pendingObservedBundleIDs.insert(old) }
            pendingObservedExcluded = exclusions.contains(foreground ?? "")
                || exclusions.contains(oldForeground ?? "")
                || !intervening.isDisjoint(with: exclusions)
        } else if let initialSource = pendingSource {
            if !intervening.isEmpty { pendingObservedBundleIDs.formUnion(intervening) }
            if let fg = foreground, !fg.isEmpty { pendingObservedBundleIDs.insert(fg) }
            if exclusions.contains(foreground ?? "") || !intervening.isDisjoint(with: exclusions) { pendingObservedExcluded = true }
            if !readInFlight {
                pendingSource = nil
                let observedEpoch = pendingChangeEpoch
                pendingChangeEpoch = nil
                let observedIDs = pendingObservedBundleIDs
                let observedExcluded = pendingObservedExcluded
                pendingObservedBundleIDs.removeAll()
                pendingObservedExcluded = false
                // Let advertised types settle for one bounded poll; recheck all markers in the
                // service as providers can add them without incrementing the change counter.
                let initialID = initialSource.bundleIdentifier.flatMap { $0.isEmpty ? nil : $0 }
                let settledID = foreground.flatMap { $0.isEmpty ? nil : $0 }
                let previousID = pendingPrevious.flatMap { $0.isEmpty ? nil : $0 }
                let hasConsistentKnownProvenance = observedEpoch == generation && initialID != nil && settledID != nil && initialID == settledID && previousID != nil
                let involved = Set([initialID, settledID, previousID].compactMap { $0 }).union(observedIDs)
                if observedExcluded || !involved.isDisjoint(with: exclusions) || exclusions.contains(initialSource.bundleIdentifier ?? "") || exclusions.contains(foreground ?? "") || exclusions.contains(pendingPrevious ?? "") {
                    lastSettledProvenance = SettledClipboardProvenance(changeCount: count, involvedBundleIdentifiers: involved, verifiedNonExcluded: false)
                    pendingPrevious = nil
                    schedule()
                    return
                }
                let source = (observedEpoch == generation && initialSource.bundleIdentifier == foreground) ? initialSource : SourceApplication()
                let epoch = generation
                let policy = service.policy
                let excluded = exclusions
                let secretConfig = secretIgnore
                let previous = pendingPrevious
                let expectedForeground = foreground
                readInFlight = true
                readTask = Task {
                    defer { readInFlight = false }
                    guard !Task.isCancelled, state == .active, generation == epoch else { return }
                    let currentPermission = permissionStatus()
                    guard currentPermission == .allowed else {
                        pause(); onCaptureFailure(currentPermission == .denied ? .permissionDenied : .permissionRequired)
                        return
                    }
                    let result = await reader.read(policy: policy, source: source, excluded: excluded, previousForegroundID: previous, expectedChangeCount: count, preflightPermission: currentPermission, secretIgnore: secretConfig)
                    guard !Task.isCancelled, state == .active, generation == epoch, exclusions == excluded,
                          secretIgnore.revision == secretConfig.revision, service.changeCount == count,
                          frontmostApplicationProvider().bundleIdentifier == expectedForeground else { return }
                    let postReadPermission = permissionStatus()
                    guard postReadPermission == .allowed else {
                        pause(); onCaptureFailure(postReadPermission == .denied ? .permissionDenied : .permissionRequired)
                        return
                    }
                    let verified = hasConsistentKnownProvenance && !involved.isEmpty && involved.isDisjoint(with: excluded)
                    switch result {
                    case let .captured(payload, attribution):
                        guard !CapturePolicy.hasBlockedMarker(on: service.pasteboard) else { return }
                        lastSettledProvenance = SettledClipboardProvenance(changeCount: count, involvedBundleIdentifiers: involved, verifiedNonExcluded: verified)
                        onCapture(payload, attribution)
                    case .skipped(.secretRule):
                        deniedSecretChangeCount = count
                        lastSettledProvenance = nil
                        if Self.mayReportSkip(on: service.pasteboard) {
                            onCaptureSkipped(.secretRule)
                        }
                    case .skipped(let reason) where reason == .permissionDenied || reason == .permissionRequired: pause(); onCaptureFailure(reason)
                    case .skipped(let reason) where [.oversized, .invalidImage, .unsupported, .filteredKind].contains(reason):
                        // Size and image checks run before the settled-marker recheck; a provider may
                        // have marked the copy concealed since. Such copies stay silent.
                        if Self.mayReportSkip(on: service.pasteboard) {
                            lastSettledProvenance = SettledClipboardProvenance(changeCount: count, involvedBundleIdentifiers: involved, verifiedNonExcluded: verified)
                            onCaptureSkipped(reason)
                        }
                    default: break
                    }
                }
                pendingPrevious = nil
            } else {
                idleTicks = min(idleTicks + 1, 100)
            }
        } else { idleTicks = min(idleTicks + 1, 100) }
        schedule()
    }
}

/// Window-server session state. The lock key is undocumented, so callers use it only as an
/// additional reason to stay suspended; its absence never proves the screen is unlocked.
public enum SessionLockState {
    public static func screenAppearsLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let onConsole = session[kCGSessionOnConsoleKey as String] as? Bool, !onConsole { return true }
        return (session["CGSSessionScreenIsLocked"] as? Bool) == true || (session["CGSSessionScreenIsLocked"] as? Int) == 1
    }
}
