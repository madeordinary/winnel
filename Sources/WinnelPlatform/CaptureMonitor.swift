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
    private var lastSettledProvenance: SettledClipboardProvenance?
    private var observers: [NSObjectProtocol] = []
    public init(service: PasteboardService = .init(), onCapture: @escaping (ClipPayload, SourceApplication) -> Void, onStateChange: @escaping (CaptureState) -> Void = { _ in }, onCaptureFailure: @escaping (CaptureSkipReason) -> Void = { _ in }, onCaptureSkipped: @escaping (CaptureSkipReason) -> Void = { _ in }, permissionStatus: (() -> ClipboardAccessStatus)? = nil, frontmostApplicationProvider: (() -> (bundleIdentifier: String?, name: String?))? = nil) {
        self.service = service; self.reader = PasteboardSnapshotReader(name: service.pasteboard.name.rawValue); self.onCapture = onCapture; self.onStateChange = onStateChange; self.onCaptureFailure = onCaptureFailure; self.onCaptureSkipped = onCaptureSkipped; self.permissionStatus = permissionStatus ?? { service.permissionStatus }; self.frontmostApplicationProvider = frontmostApplicationProvider ?? { let app = NSWorkspace.shared.frontmostApplication; return (app?.bundleIdentifier, app?.localizedName) }; lastCount = service.changeCount
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.suspend() } })
        }
        observers.append(DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.suspend() } })
    }
    public func enable() { resume() }
    public func resume() {
        generation += 1; readTask?.cancel()
        lastCount = service.changeCount
        pendingSource = nil; pendingPrevious = nil; pendingChangeEpoch = nil; pendingObservedBundleIDs.removeAll(); pendingObservedExcluded = false
        lastSettledProvenance = nil
        previousForeground = frontmostApplicationProvider().bundleIdentifier
        guard preflightPermission() else { return }
        idleTicks = 0; setState(.active); schedule()
    }
    public func pause() { generation += 1; readTask?.cancel(); pendingSource = nil; pendingPrevious = nil; pendingChangeEpoch = nil; pendingObservedBundleIDs.removeAll(); pendingObservedExcluded = false; lastSettledProvenance = nil; timer?.invalidate(); timer = nil; setState(.paused) }
    public func suspend() { generation += 1; readTask?.cancel(); pendingSource = nil; pendingPrevious = nil; pendingChangeEpoch = nil; pendingObservedBundleIDs.removeAll(); pendingObservedExcluded = false; lastSettledProvenance = nil; timer?.invalidate(); timer = nil; setState(.suspended) }
    public func stop() { generation += 1; readTask?.cancel(); pendingSource = nil; pendingPrevious = nil; pendingChangeEpoch = nil; pendingObservedBundleIDs.removeAll(); pendingObservedExcluded = false; lastSettledProvenance = nil; timer?.invalidate(); timer = nil; setState(.disabled) }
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
        switch permissionStatus() {
        case .denied: return .permissionDenied
        case .required: return .permissionRequired
        case .allowed: break
        }
        return await reader.readPlainTextForSnippet(expectedChangeCount: expectedChangeCount, maxUTF8Bytes: maxUTF8Bytes)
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
        let delay: TimeInterval = pendingSource != nil ? 0.15 : idleTicks > 30 || !(NSApp?.isActive ?? false) ? 1 : 0.25
        timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.poll() } }
    }
    /// A skip is reported only when no item now carries a blocked marker; unreadable item lists stay silent.
    static func mayReportSkip(on pasteboard: NSPasteboard) -> Bool {
        guard let items = pasteboard.pasteboardItems else { return false }
        return !items.contains { item in item.types.contains { CapturePolicy.blockedMarkers.contains($0.rawValue) } }
    }
    /// Lets callers and tests check whether a bounded read is pending or in flight.
    public var hasPendingRead: Bool { readInFlight || pendingSource != nil }
    /// Lets deterministic tests join a read already in flight instead of sleeping.
    public func waitForPendingRead() async { await readTask?.value }
    public func poll() {
        guard state == .active, preflightPermission() else { return }
        let app = frontmostApplicationProvider()
        let foreground = app.bundleIdentifier
        let oldForeground = previousForeground
        if oldForeground != foreground { generation += 1 }
        previousForeground = foreground
        let count = service.changeCount
        if count != lastCount {
            lastCount = count; idleTicks = 0
            lastSettledProvenance = nil
            pendingSource = SourceApplication(bundleIdentifier: foreground, name: app.name, confidence: foreground == nil ? .unknown : .inferred)
            pendingPrevious = oldForeground
            pendingChangeEpoch = generation
            pendingObservedBundleIDs = []
            if let fg = foreground, !fg.isEmpty { pendingObservedBundleIDs.insert(fg) }
            if let old = oldForeground, !old.isEmpty { pendingObservedBundleIDs.insert(old) }
            pendingObservedExcluded = exclusions.contains(foreground ?? "") || exclusions.contains(oldForeground ?? "")
        } else if let initialSource = pendingSource {
            if let fg = foreground, !fg.isEmpty { pendingObservedBundleIDs.insert(fg) }
            if exclusions.contains(foreground ?? "") { pendingObservedExcluded = true }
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
                    let result = await reader.read(policy: policy, source: source, excluded: excluded, previousForegroundID: previous, expectedChangeCount: count)
                    guard !Task.isCancelled, state == .active, generation == epoch, exclusions == excluded, service.changeCount == count,
                          frontmostApplicationProvider().bundleIdentifier == expectedForeground else { return }
                    let verified = hasConsistentKnownProvenance && !involved.isEmpty && involved.isDisjoint(with: excluded)
                    switch result {
                    case let .captured(payload, attribution):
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
