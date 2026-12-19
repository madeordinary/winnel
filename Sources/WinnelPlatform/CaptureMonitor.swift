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
    public var onCapture: (ClipPayload, SourceApplication) -> Void
    public var onCaptureFailure: (CaptureSkipReason) -> Void
    /// Reports copies the user would expect to see but Winnel could not keep. Private markers stay silent.
    public var onCaptureSkipped: (CaptureSkipReason) -> Void
    public var onStateChange: (CaptureState) -> Void
    private let reader: PasteboardSnapshotReader
    private var generation = 0
    private var readInFlight = false
    private var readTask: Task<Void, Never>?
    private let permissionStatus: () -> ClipboardAccessStatus
    private let frontmostApplicationProvider: () -> (bundleIdentifier: String?, name: String?)
    private let service: PasteboardService
    private var timer: Timer?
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
        lastCount = service.changeCount
        pendingSource = nil; pendingPrevious = nil; pendingChangeEpoch = nil; pendingObservedBundleIDs.removeAll(); pendingObservedExcluded = false
        observedBundleIDsSinceLastPoll.removeAll()
        lastSettledProvenance = nil
        previousForeground = frontmostApplicationProvider().bundleIdentifier
        guard preflightPermission() else { return }
        idleTicks = 0; setState(.active); schedule()
    }
    public func pause() { generation += 1; readTask?.cancel(); pendingSource = nil; pendingPrevious = nil; pendingChangeEpoch = nil; pendingObservedBundleIDs.removeAll(); pendingObservedExcluded = false; observedBundleIDsSinceLastPoll.removeAll(); lastSettledProvenance = nil; timer?.invalidate(); timer = nil; setState(.paused) }
    public func suspend() { generation += 1; readTask?.cancel(); pendingSource = nil; pendingPrevious = nil; pendingChangeEpoch = nil; pendingObservedBundleIDs.removeAll(); pendingObservedExcluded = false; observedBundleIDsSinceLastPoll.removeAll(); lastSettledProvenance = nil; timer?.invalidate(); timer = nil; setState(.suspended) }
    public func stop() { generation += 1; readTask?.cancel(); pendingSource = nil; pendingPrevious = nil; pendingChangeEpoch = nil; pendingObservedBundleIDs.removeAll(); pendingObservedExcluded = false; observedBundleIDsSinceLastPoll.removeAll(); lastSettledProvenance = nil; timer?.invalidate(); timer = nil; setState(.disabled) }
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
    /// under `currentExclusions`. When exclusions are configured, requires settled, known,
    /// consistent non-excluded capture provenance for this exact pasteboard generation.
    public func permitsSnippetClipboard(changeCount: Int, currentExclusions: Set<String>) -> Bool {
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
    public func poll() {
        guard state == .active, preflightPermission() else { return }
        let app = frontmostApplicationProvider()
        let foreground = app.bundleIdentifier
        let oldForeground = previousForeground
        let intervening = observedBundleIDsSinceLastPoll
        observedBundleIDsSinceLastPoll.removeAll()
        if oldForeground != foreground || !intervening.isEmpty { generation += 1 }
        previousForeground = foreground
        let count = service.changeCount
        if count != lastCount {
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
                    let result = await reader.read(policy: policy, source: source, excluded: excluded, previousForegroundID: previous, expectedChangeCount: count, preflightPermission: currentPermission)
                    guard !Task.isCancelled, state == .active, generation == epoch, exclusions == excluded, service.changeCount == count,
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
