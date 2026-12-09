import SwiftUI
import AppKit

extension Notification.Name {
    static let winnelRecordedShortcut = Notification.Name("WinnelRecordedShortcut")
    static let winnelTestedShortcut = Notification.Name("WinnelTestedShortcut")
}

struct ShortcutTestHit: Equatable, Sendable {
    let action: ShortcutRegistry.Action
    let spec: ShortcutSpec
}

struct ShortcutSettingsView: View {
    @ObservedObject var model: AppModel
    @State private var mode: Mode = .idle
    @State private var monitor: Any?
    @StateObject private var windowRef = WindowRef()
    @State private var message = ""
    @State private var messageIsSuccess = false
    @State private var messageFromModelError: String?
    @State private var testedHit: ShortcutTestHit?
    @State private var testSessionReceivedHit = false
    @State private var pendingSwap: PendingSwap?

    private enum Field: Equatable { case palette, next }
    private enum Mode: Equatable { case idle, recording(Field), testing }
    private struct PendingSwap: Equatable {
        let targetField: Field
        let spec: ShortcutSpec
        let expectedOpen: ShortcutSpec
        let expectedNext: ShortcutSpec
    }

    @MainActor struct DisplayState: Equatable {
        let displayedOpen: ShortcutSpec
        let displayedNext: ShortcutSpec
        let attemptedOpen: ShortcutSpec
        let attemptedNext: ShortcutSpec
        var canSwap: Bool { displayedOpen != displayedNext }

        init(savedOpen: ShortcutSpec, savedNext: ShortcutSpec, activeOpen: ShortcutSpec?, activeNext: ShortcutSpec?) {
            let normalized = ShortcutRegistry.normalizedPair(palette: savedOpen, next: savedNext)
            attemptedOpen = normalized.palette
            attemptedNext = normalized.next
            displayedOpen = activeOpen ?? normalized.palette
            displayedNext = activeNext ?? normalized.next
        }
    }

    static func openIssueMessage(for issue: ShortcutRegistry.ActionIssue, display: DisplayState) -> String {
        switch issue {
        case .fallbackActive(let saved, let active):
            String(localized: "Your saved shortcut (\(saved.symbolDisplayName)) is used by macOS. Winnel is using \(active.symbolDisplayName) instead.", bundle: L10n.bundle)
        case .usedBySystem:
            String(localized: "Open shortcut (\(display.attemptedOpen.symbolDisplayName)) is used by macOS (System Settings → Keyboard → Keyboard Shortcuts). Choose another shortcut or change it in System Settings.", bundle: L10n.bundle)
        case .systemCheckUnavailable(let code):
            String(localized: "macOS shortcut check was unavailable (error \(Int(code))), so \(display.attemptedOpen.symbolDisplayName) was left unregistered. Choose another shortcut or recheck.", bundle: L10n.bundle)
        case .alreadyRegistered:
            String(localized: "Open shortcut (\(display.attemptedOpen.symbolDisplayName)) is already registered. Choose another combination.", bundle: L10n.bundle)
        case .deliveryUnavailable:
            String(localized: "Global shortcuts are unavailable. Open Winnel from its menu-bar icon instead.", bundle: L10n.bundle)
        case .registrationFailed(let code):
            String(localized: "Open shortcut could not be registered (error \(Int(code))). Choose another combination.", bundle: L10n.bundle)
        }
    }

    static func nextIssueMessage(for issue: ShortcutRegistry.ActionIssue, display: DisplayState) -> String? {
        switch issue {
        case .usedBySystem:
            String(localized: "Queue Next (\(display.attemptedNext.symbolDisplayName)) is used by macOS. Choose another combination.", bundle: L10n.bundle)
        case .alreadyRegistered:
            String(localized: "Queue Next (\(display.attemptedNext.symbolDisplayName)) is already registered. Choose another combination.", bundle: L10n.bundle)
        case .registrationFailed(let code):
            String(localized: "Queue Next could not be registered (error \(Int(code))).", bundle: L10n.bundle)
        case .systemCheckUnavailable, .deliveryUnavailable, .fallbackActive:
            nil
        }
    }

    enum RecordedEventValidation: Equatable {
        case globeRejected
        case disallowed
        case accepted(ShortcutSpec)
    }

    static func validateRecordedEvent(_ event: NSEvent, isAllowed: (ShortcutSpec) -> Bool) -> RecordedEventValidation {
        guard let spec = ShortcutSpec(event: event) else { return .globeRejected }
        guard isAllowed(spec) else { return .disallowed }
        return .accepted(spec)
    }

    static func visibleTestedHit(_ hit: ShortcutTestHit?, activeOpen: ShortcutSpec?, activeNext: ShortcutSpec?) -> ShortcutTestHit? {
        guard let hit else { return nil }
        switch hit.action {
        case .palette: return activeOpen == hit.spec ? hit : nil
        case .next: return activeNext == hit.spec ? hit : nil
        }
    }

    private var activeTestedHit: ShortcutTestHit? {
        Self.visibleTestedHit(testedHit, activeOpen: model.activePaletteSpec, activeNext: model.activeNextSpec)
    }

    private var savedOpen: ShortcutSpec { model.savedPaletteShortcut }
    private var savedNext: ShortcutSpec { model.savedNextShortcut }
    private var displayState: DisplayState {
        DisplayState(
            savedOpen: savedOpen,
            savedNext: savedNext,
            activeOpen: model.activePaletteSpec,
            activeNext: model.activeNextSpec
        )
    }
    private var displayedOpen: ShortcutSpec { displayState.displayedOpen }
    private var displayedNext: ShortcutSpec { displayState.displayedNext }
    private var isLegacyFallbackActive: Bool {
        if case .fallbackActive = model.paletteShortcutIssue { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let issue = model.paletteShortcutIssue {
                issueBanner(for: issue)
            }
            if let nextIssue = model.nextShortcutIssue, nextIssue != .deliveryUnavailable {
                nextIssueBanner(for: nextIssue)
            }
            row(
                String(localized: "Open palette", bundle: L10n.bundle),
                field: .palette,
                shortcut: displayedOpen,
                advisory: displayedOpen.advisoryNote
            )
            presetStrip
            row(
                String(localized: "Queue Next", bundle: L10n.bundle),
                field: .next,
                shortcut: displayedNext,
                advisory: displayedNext.advisoryNote
            )
            if case .recording = mode {
                HStack(spacing: 8) {
                    Text(String(localized: "Press a shortcut with Command or Control. Escape cancels.", bundle: L10n.bundle))
                        .font(.callout)
                    Spacer()
                    Button(String(localized: "Cancel", bundle: L10n.bundle)) { stopSession() }
                        .controlSize(.small)
                }
            } else if mode == .testing {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Label(testingPrompt, systemImage: "keyboard")
                            .font(.callout)
                        Spacer()
                        Button(String(localized: "Done", bundle: L10n.bundle)) { stopSession() }
                            .controlSize(.small)
                    }
                    if let hit = activeTestedHit {
                        Label(testSuccessText(hit), systemImage: "checkmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(.green)
                            .accessibilityLabel(testSuccessSpoken(hit))
                    }
                }
            }
            if let swap = pendingSwap {
                HStack(spacing: 8) {
                    Text(swapPrompt(swap))
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(String(localized: "Swap Open & Next", bundle: L10n.bundle)) { performSwap(swap) }
                        .controlSize(.small)
                        .disabled(!model.shortcutEditsAllowed)
                    Button(String(localized: "Cancel", bundle: L10n.bundle)) { pendingSwap = nil }
                        .controlSize(.small)
                }
                .padding(8)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            HStack(spacing: 10) {
                Button(mode == .testing ? String(localized: "Stop testing", bundle: L10n.bundle) : String(localized: "Test shortcuts", bundle: L10n.bundle)) {
                    if mode == .testing { stopSession() } else { startTesting() }
                }
                .disabled(!model.shortcutEditsAllowed || (model.activePaletteSpec == nil && model.activeNextSpec == nil))
                Button(String(localized: "Reset to defaults", bundle: L10n.bundle)) {
                    resetToDefaults()
                }
                .disabled(!model.shortcutEditsAllowed)
            }
            Text(String(localized: "Next is active only while a queue has an item ready. Normal Command-V stays unchanged. macOS cannot detect every third-party shortcut conflict; use Test shortcuts to verify delivery.", bundle: L10n.bundle))
                .font(.caption).foregroundStyle(.secondary)
            if !message.isEmpty {
                HStack(spacing: 6) {
                    if messageIsSuccess {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
                    }
                    Text(message).font(.callout)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(String(localized: "Shortcut status: \(message)", bundle: L10n.bundle))
            }
        }
        .background(SettingsWindowAccessor(windowRef: windowRef))
        .onAppear { model.refreshSystemHotKeys() }
        .onDisappear { stopSession() }
        .onChange(of: model.lifecycleSuspended) { _, suspended in if suspended { stopSession() } }
        .onChange(of: model.recoveryMessage) { _, msg in
            if msg != nil {
                stopSession()
                pendingSwap = nil
                testedHit = nil
                testSessionReceivedHit = false
                message = ""
                messageIsSuccess = false
            }
        }
        .onChange(of: model.shortcutValidationMessage) { previous, validation in
            if let validation, !validation.isEmpty {
                pendingSwap = nil
                setStatus(validation, success: false)
            } else if let previous, message == previous {
                message = ""
                messageIsSuccess = false
            }
        }
        .onChange(of: model.lastShortcutErrorMessage) { _, latest in
            if let tracked = messageFromModelError, message == tracked, latest != tracked {
                message = ""
                messageIsSuccess = false
                messageFromModelError = nil
            }
        }
        .onChange(of: model.savedPaletteShortcut) { _, _ in pruneStaleSwap() }
        .onChange(of: model.savedNextShortcut) { _, _ in pruneStaleSwap() }
        .onChange(of: model.activePaletteSpec) { _, _ in pruneStaleSwap(); pruneStaleTestState() }
        .onChange(of: model.activeNextSpec) { _, _ in pruneStaleSwap(); pruneStaleTestState() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            handleFocusLoss()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            guard let window = notification.object as? NSWindow, window === windowRef.window else { return }
            handleFocusLoss()
        }
        .onReceive(NotificationCenter.default.publisher(for: .winnelRecordedShortcut)) { notification in
            if let spec = notification.object as? ShortcutSpec { acceptRecorded(spec) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .winnelTestedShortcut)) { notification in
            guard mode == .testing, let hit = notification.object as? ShortcutTestHit else { return }
            testedHit = hit
            testSessionReceivedHit = true
            message = ""
            messageIsSuccess = false
            announce(testSuccessSpoken(hit))
        }
    }

    @ViewBuilder private func issueBanner(for issue: ShortcutRegistry.ActionIssue) -> some View {
        let display = displayState
        let bannerText = Self.openIssueMessage(for: issue, display: display)
        switch issue {
        case .fallbackActive(let saved, let active):
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                Text(bannerText)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(String(localized: "Your saved shortcut, \(saved.displayName), is used by macOS. Winnel is using \(active.displayName) instead.", bundle: L10n.bundle))
                Spacer(minLength: 6)
                Button(String(localized: "Save \(active.symbolDisplayName)", bundle: L10n.bundle)) {
                    applyOpen(active)
                }
                .controlSize(.small)
                .accessibilityLabel(String(localized: "Save \(active.displayName) as Open shortcut", bundle: L10n.bundle))
                .disabled(!model.shortcutEditsAllowed)
            }
            .padding(10)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        case .usedBySystem, .systemCheckUnavailable:
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                Text(bannerText)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                Button(String(localized: "Recheck", bundle: L10n.bundle)) {
                    stopSession()
                    model.refreshSystemHotKeys()
                }
                .controlSize(.small)
            }
            .padding(10)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        case .alreadyRegistered, .deliveryUnavailable, .registrationFailed:
            Label(bannerText, systemImage: "exclamationmark.triangle.fill")
                .font(.callout).foregroundStyle(.orange)
        }
    }

    @ViewBuilder private func nextIssueBanner(for issue: ShortcutRegistry.ActionIssue) -> some View {
        if let bannerText = Self.nextIssueMessage(for: issue, display: displayState) {
            Label(bannerText, systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    private var presetStrip: some View {
        HStack(spacing: 6) {
            Text(String(localized: "Presets", bundle: L10n.bundle))
                .font(.caption).foregroundStyle(.secondary)
            ForEach(ShortcutSpec.openPresets, id: \.self) { preset in
                let takenBySystem = model.systemHotKeys.contains(preset)
                let isSelected = !isLegacyFallbackActive && savedOpen == preset && model.activePaletteSpec == preset
                let label = preset == .palette
                    ? String(localized: "\(preset.symbolDisplayName) (Default)", bundle: L10n.bundle)
                    : preset.symbolDisplayName
                Button(label) {
                    applyOpen(preset)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .tint(isSelected ? WinnelStyle.accent : nil)
                .disabled(takenBySystem || !model.shortcutEditsAllowed)
                .help(takenBySystem
                      ? String(localized: "Used by macOS (System Settings → Keyboard → Keyboard Shortcuts)", bundle: L10n.bundle)
                      : (preset.advisoryNote ?? preset.displayName))
                .accessibilityLabel(preset == .palette
                                    ? String(localized: "\(preset.displayName), Default", bundle: L10n.bundle)
                                    : preset.displayName)
                .accessibilityHint(takenBySystem
                                   ? String(localized: "Unavailable because this shortcut is used by macOS.", bundle: L10n.bundle)
                                   : String(localized: "Set as Open palette shortcut.", bundle: L10n.bundle))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }

    private func row(_ title: String, field: Field, shortcut: ShortcutSpec, advisory: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                Spacer()
                let isRecordingThis = mode == .recording(field)
                Button(isRecordingThis ? String(localized: "Recording…", bundle: L10n.bundle) : shortcut.symbolDisplayName) {
                    if isRecordingThis { stopSession() } else { startRecording(field) }
                }
                .disabled(!model.shortcutEditsAllowed)
                .accessibilityLabel(String(localized: "Record \(title) shortcut", bundle: L10n.bundle))
                .accessibilityValue(isRecordingThis ? String(localized: "Recording", bundle: L10n.bundle) : shortcut.displayName)
                .accessibilityHint(String(localized: "Activate, then press a key combination. Escape cancels.", bundle: L10n.bundle))
            }
            if let advisory {
                Text(advisory).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    static func testingPrompt(activeOpen: ShortcutSpec?, activeNext: ShortcutSpec?, queueReady: Bool) -> String {
        switch (activeOpen, activeNext) {
        case let (open?, next?):
            String(localized: "Press \(open.symbolDisplayName) (Open) or \(next.symbolDisplayName) (Queue Next) now. Escape cancels.", bundle: L10n.bundle)
        case let (open?, nil):
            if queueReady {
                String(localized: "Press \(open.symbolDisplayName) now to verify delivery. Queue Next is currently unavailable. Escape cancels.", bundle: L10n.bundle)
            } else {
                String(localized: "Press \(open.symbolDisplayName) now to verify delivery. Start a queue to test Queue Next. Escape cancels.", bundle: L10n.bundle)
            }
        case let (nil, next?):
            String(localized: "Press \(next.symbolDisplayName) now to verify Queue Next delivery. Escape cancels.", bundle: L10n.bundle)
        case (nil, nil):
            String(localized: "No global shortcut is registered right now.", bundle: L10n.bundle)
        }
    }

    private var testingPrompt: String {
        Self.testingPrompt(
            activeOpen: model.activePaletteSpec,
            activeNext: model.activeNextSpec,
            queueReady: model.queue?.current != nil && !model.lifecycleSuspended
        )
    }

    private func testSuccessText(_ hit: ShortcutTestHit) -> String {
        switch hit.action {
        case .palette:
            String(localized: "\(hit.spec.symbolDisplayName) reached Winnel — Open palette works.", bundle: L10n.bundle)
        case .next:
            String(localized: "\(hit.spec.symbolDisplayName) reached Winnel — Queue Next works.", bundle: L10n.bundle)
        }
    }

    private func testSuccessSpoken(_ hit: ShortcutTestHit) -> String {
        switch hit.action {
        case .palette:
            String(localized: "\(hit.spec.displayName) reached Winnel. Open palette works.", bundle: L10n.bundle)
        case .next:
            String(localized: "\(hit.spec.displayName) reached Winnel. Queue Next works.", bundle: L10n.bundle)
        }
    }

    private func swapPrompt(_ swap: PendingSwap) -> String {
        let otherName = swap.targetField == .palette
            ? String(localized: "Queue Next", bundle: L10n.bundle)
            : String(localized: "Open palette", bundle: L10n.bundle)
        return String(localized: "\(swap.spec.symbolDisplayName) is already used for \(otherName).", bundle: L10n.bundle)
    }

    private func startRecording(_ field: Field) {
        stopSession()
        pendingSwap = nil
        testedHit = nil
        testSessionReceivedHit = false
        message = ""
        messageIsSuccess = false
        mode = .recording(field)
        model.setShortcutMode(.recording)
        installMonitor()
        announce(String(localized: "Recording shortcut. Press a combination with Command or Control, or Escape to cancel.", bundle: L10n.bundle))
    }

    private func startTesting() {
        stopSession()
        pendingSwap = nil
        testedHit = nil
        testSessionReceivedHit = false
        message = ""
        messageIsSuccess = false
        mode = .testing
        model.setShortcutMode(.testing)
        installMonitor()
        announce(String(localized: "Testing shortcuts. Press your registered shortcut now, or Escape to cancel.", bundle: L10n.bundle))
    }

    private func installMonitor() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let consume = MainActor.assumeIsolated {
                guard mode != .idle, event.window === windowRef.window || (windowRef.window == nil && event.window === NSApp.keyWindow) else { return false }
                if (event.window?.firstResponder as? NSTextView)?.hasMarkedText() == true { return false }
                if event.keyCode == 53 { stopSession(); return true }
                if event.keyCode == 48 { stopSession(); return false }
                guard case .recording = mode else { return false }
                switch Self.validateRecordedEvent(event, isAllowed: { $0.isAllowed }) {
                case .globeRejected:
                    setStatus(String(localized: "Globe/Fn combinations with letter keys cannot be used. Choose Command or Control with a standard key.", bundle: L10n.bundle), success: false)
                    return true
                case .disallowed:
                    setStatus(String(localized: "Choose Command or Control with a non-navigation key. Common editing and system shortcuts are reserved.", bundle: L10n.bundle), success: false)
                    return true
                case .accepted(let spec):
                    acceptRecorded(spec)
                    return true
                }
            }
            return consume ? nil : event
        }
    }

    private func acceptRecorded(_ spec: ShortcutSpec) {
        guard case .recording(let field) = mode else { return }
        guard spec.isAllowed else {
            setStatus(String(localized: "That shortcut is reserved.", bundle: L10n.bundle), success: false)
            return
        }
        stopSession()
        switch field {
        case .palette: applyOpen(spec)
        case .next: applyNext(spec)
        }
    }

    private func applyOpen(_ spec: ShortcutSpec) {
        stopSession()
        pendingSwap = nil
        if spec == displayedNext {
            if displayState.canSwap {
                pendingSwap = PendingSwap(targetField: .palette, spec: spec, expectedOpen: displayedOpen, expectedNext: displayedNext)
                announce(String(localized: "\(spec.displayName) is already used for Queue Next. Choose Swap Open and Next to exchange them.", bundle: L10n.bundle))
            } else {
                setStatus(
                    String(localized: "\(spec.symbolDisplayName) is already used for Queue Next. Choose a different Open shortcut.", bundle: L10n.bundle),
                    spoken: String(localized: "\(spec.displayName) is already used for Queue Next. Choose a different Open shortcut.", bundle: L10n.bundle),
                    success: false
                )
            }
            return
        }
        if model.applyOpenShortcut(spec) {
            setStatus(String(localized: "Open shortcut set to \(spec.symbolDisplayName).", bundle: L10n.bundle),
                      spoken: String(localized: "Open shortcut set to \(spec.displayName).", bundle: L10n.bundle),
                      success: true)
        } else {
            setStatus(model.status, success: false, fromModelError: model.lastShortcutErrorMessage == model.status)
        }
    }

    private func applyNext(_ spec: ShortcutSpec) {
        stopSession()
        pendingSwap = nil
        if !isLegacyFallbackActive, spec == displayedOpen {
            if displayState.canSwap {
                pendingSwap = PendingSwap(targetField: .next, spec: spec, expectedOpen: displayedOpen, expectedNext: displayedNext)
                announce(String(localized: "\(spec.displayName) is already used for Open palette. Choose Swap Open and Next to exchange them.", bundle: L10n.bundle))
            } else {
                setStatus(
                    String(localized: "\(spec.symbolDisplayName) is already used for Open palette. Choose a different Queue Next shortcut.", bundle: L10n.bundle),
                    spoken: String(localized: "\(spec.displayName) is already used for Open palette. Choose a different Queue Next shortcut.", bundle: L10n.bundle),
                    success: false
                )
            }
            return
        }
        // Editing Next alone never overwrites a saved legacy Open binding; configureNext reconciles
        // any newly released legacy fallback once before rejecting an active Open collision.
        if model.applyNextShortcut(spec) {
            setStatus(String(localized: "Queue Next shortcut set to \(spec.symbolDisplayName).", bundle: L10n.bundle),
                      spoken: String(localized: "Queue Next shortcut set to \(spec.displayName).", bundle: L10n.bundle),
                      success: true)
        } else {
            setStatus(model.status, success: false, fromModelError: model.lastShortcutErrorMessage == model.status)
        }
    }

    private func performSwap(_ swap: PendingSwap) {
        pendingSwap = nil
        guard swap.expectedOpen == displayedOpen, swap.expectedNext == displayedNext, swap.expectedOpen != swap.expectedNext else {
            setStatus(String(localized: "Shortcuts changed before swapping. Try again.", bundle: L10n.bundle), success: false)
            return
        }
        let newOpen: ShortcutSpec
        let newNext: ShortcutSpec
        switch swap.targetField {
        case .palette:
            newOpen = swap.spec
            newNext = swap.expectedOpen
        case .next:
            newOpen = swap.expectedNext
            newNext = swap.spec
        }
        if model.applyShortcuts(palette: newOpen, next: newNext) {
            setStatus(String(localized: "Swapped shortcuts: Open is \(newOpen.symbolDisplayName), Queue Next is \(newNext.symbolDisplayName).", bundle: L10n.bundle),
                      spoken: String(localized: "Swapped shortcuts. Open is \(newOpen.displayName), Queue Next is \(newNext.displayName).", bundle: L10n.bundle),
                      success: true)
        } else {
            setStatus(model.status, success: false, fromModelError: model.lastShortcutErrorMessage == model.status)
        }
    }

    private func resetToDefaults() {
        stopSession()
        pendingSwap = nil
        if model.applyShortcuts(palette: .palette, next: .next) {
            setStatus(String(localized: "Reset to defaults: Open is \(ShortcutSpec.palette.symbolDisplayName), Queue Next is \(ShortcutSpec.next.symbolDisplayName).", bundle: L10n.bundle),
                      spoken: String(localized: "Reset to defaults. Open is \(ShortcutSpec.palette.displayName), Queue Next is \(ShortcutSpec.next.displayName).", bundle: L10n.bundle),
                      success: true)
        } else {
            setStatus(model.status, success: false, fromModelError: model.lastShortcutErrorMessage == model.status)
        }
    }

    private func pruneStaleSwap() {
        if let swap = pendingSwap, swap.expectedOpen != displayedOpen || swap.expectedNext != displayedNext {
            pendingSwap = nil
        }
    }

    private func pruneStaleTestState() {
        if testedHit != nil, activeTestedHit == nil {
            testedHit = nil
        }
        if mode == .testing, model.activePaletteSpec == nil, model.activeNextSpec == nil {
            stopSession()
        }
    }

    private func handleFocusLoss() {
        guard mode != .idle else { return }
        let wasUnansweredTest = (mode == .testing && !testSessionReceivedHit)
        stopSession()
        if wasUnansweredTest {
            setStatus(String(localized: "Test ended — no shortcut received.", bundle: L10n.bundle), success: false)
        }
    }

    private func stopSession() {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        if mode != .idle {
            mode = .idle
            testSessionReceivedHit = false
            model.setShortcutMode(.active)
        }
    }

    private func setStatus(_ text: String, spoken: String? = nil, success: Bool, fromModelError: Bool = false) {
        message = text
        messageIsSuccess = success
        messageFromModelError = fromModelError ? text : nil
        announce(spoken ?? text)
    }

    private func announce(_ text: String) {
        guard !text.isEmpty else { return }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: text,
            .priority: NSAccessibilityPriorityLevel.high.rawValue
        ])
    }
}

private final class WindowRef: ObservableObject {
    weak var window: NSWindow?
}

private struct SettingsWindowAccessor: NSViewRepresentable {
    let windowRef: WindowRef
    func makeNSView(context: Context) -> NSView {
        let view = ObserverView()
        view.windowRef = windowRef
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        if let observer = nsView as? ObserverView {
            observer.windowRef = windowRef
            windowRef.window = observer.window
        }
    }
    private final class ObserverView: NSView {
        weak var windowRef: WindowRef?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            windowRef?.window = window
        }
    }
}
