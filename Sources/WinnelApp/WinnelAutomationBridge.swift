import AppKit
import Carbon
import Foundation
import WinnelCore

/// Structured result for consent-gated local macOS Automation (.sdef / AppleScript) commands.
enum AutomationErrorCode: Int {
    case unavailable = 1001
    case consentDisabled = 1002
    case libraryLocked = 1003
    case suspendedOrRecovery = 1004
    case rateLimited = 1005
    case secretBlocked = 1006
    case invalidArgument = 1007
    case notFound = 1008
    case interactivePromptUnsupported = 1009
    case storageFailed = 1010
}

enum AutomationOutcome: Equatable, Sendable {
    case success(String)
    case failure(code: AutomationErrorCode, message: String)
}

/// Receipt-time authorization and clipboard invocation state captured synchronously on `@MainActor`
/// inside `WinnelAutomationBridge.execute` BEFORE scheduling asynchronous work, preventing any
/// window between Apple Event receipt and task start from sampling a newer user copy, inheriting
/// post-receipt authorization grants, or missing receipt-time lifecycle / secret-policy bounds.
struct AutomationInvocationSnapshot: Sendable {
    let sampledClipboardChangeCount: Int
    let clipboardToken: Int?
    let claimedClipboardAtReceipt: Bool
    let clipboardSlotAcquiredInBridge: Bool
    let explicitClipboardCancelGen: Int
    let controlAuthorizedAtReceipt: Bool
    let writeAuthorizedAtReceipt: Bool
    let clipboardAuthorizedAtReceipt: Bool
    let readAuthorizedAtReceipt: Bool
    let libraryReadyAtReceipt: Bool
    let recoveryClearAtReceipt: Bool
    let lockedAtReceipt: Bool
    let suspendedAtReceipt: Bool
    let shuttingDownAtReceipt: Bool
    let captureControlGen: Int
    let manualCaptureIntentGen: UInt64
    let captureStopPendingAtReceipt: Bool
    let excludedBundleIDsAtReceipt: Set<String>
    let controlGen: UInt64
    let writeGen: UInt64
    let clipboardGen: UInt64
    let readGen: UInt64
    let accessGen: UInt64
    let suspensionGen: Int
    let contentGen: Int
    let mutationGen: Int
    let captureResumeGen: Int
    let secretIgnoreAtReceipt: SecretIgnoreConfiguration
}

/// Process-local registry connecting Cocoa Scripting (`NSScriptCommand`) instances to the live
/// `@MainActor` `AppModel`. Commands capture receipt-time state synchronously on `@MainActor`,
/// suspend execution cleanly, enforce the four granular post-commit opt-in consent gates, and
/// resume with a structured result.
@MainActor
final class WinnelAutomationBridge {
    static let shared = WinnelAutomationBridge()

    weak var model: AppModel?
    /// Sliding 60-second monotonic uptime timestamps for `save text` rate limiting (max 30 calls/min).
    private var recentSaveTimestamps: [TimeInterval] = []
    static let maxSavesPerMinute = 30
    /// Sliding 60-second monotonic uptime timestamps for `search clips` rate limiting (max 60 calls/min) so a
    /// runaway script cannot starve foreground captures/copies by holding the repository FIFO.
    private var recentSearchTimestamps: [TimeInterval] = []
    static let maxSearchesPerMinute = 60
    /// Sliding 60-second monotonic uptime timestamps and single-flight guard for clipboard automation
    /// commands (`copy latest clip`, `run snippet`), checked BEFORE claiming the clipboard so rejected
    /// runaway calls never cancel foreground user copies or pastes.
    private var recentClipboardTimestamps: [TimeInterval] = []
    static let maxClipboardActionsPerMinute = 60
    nonisolated static let maxSnippetNameUTF8Bytes = 1_024
    nonisolated static let maxStackNameUTF8Bytes = 1_024
    private var clipboardActionInFlight = false
    static let maxSearchQueryUTF8Bytes = 1_024

    private init() {}

    func resetRateLimiterForTesting() {
        recentSaveTimestamps.removeAll()
        recentSearchTimestamps.removeAll()
        recentClipboardTimestamps.removeAll()
        clipboardActionInFlight = false
    }

    enum ClipboardSlotResult: Equatable {
        case acquired
        case inFlight
        case rateLimited
    }

    func tryAcquireClipboardSlot(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ClipboardSlotResult {
        guard !clipboardActionInFlight else { return .inFlight }
        let cutoff = now - 60
        recentClipboardTimestamps.removeAll { $0 < cutoff }
        guard recentClipboardTimestamps.count < Self.maxClipboardActionsPerMinute else { return .rateLimited }
        recentClipboardTimestamps.append(now)
        clipboardActionInFlight = true
        return .acquired
    }

    func releaseClipboardSlot() {
        clipboardActionInFlight = false
    }

    func checkAndRecordSaveRateLimit(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let cutoff = now - 60
        recentSaveTimestamps.removeAll { $0 < cutoff }
        guard recentSaveTimestamps.count < Self.maxSavesPerMinute else { return false }
        recentSaveTimestamps.append(now)
        return true
    }

    func checkAndRecordSearchRateLimit(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let cutoff = now - 60
        recentSearchTimestamps.removeAll { $0 < cutoff }
        guard recentSearchTimestamps.count < Self.maxSearchesPerMinute else { return false }
        recentSearchTimestamps.append(now)
        return true
    }

    /// Rejects Remote Apple Events (`kAERemoteProcess` / `eppc://` / legacy `'targ'`) so Winnel
    /// automation remains strictly local to this Mac even if macOS Remote Apple Events are enabled.
    nonisolated static func isRemoteAppleEvent(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event else { return false }
        if let sourceDesc = event.attributeDescriptor(forKeyword: AEKeyword(keyEventSourceAttr)),
           sourceDesc.int32Value == Int32(kAERemoteProcess) {
            return true
        }
        let addressAttrs = [AEKeyword(keyOriginalAddressAttr), AEKeyword(keyAddressAttr)]
        for attr in addressAttrs {
            guard let desc = event.attributeDescriptor(forKeyword: attr) else { continue }
            if desc.descriptorType == DescType(0x74617267) /* 'targ' / legacy typeTargetID */ {
                return true
            }
            if desc.descriptorType == DescType(typeApplicationURL) {
                let rawURL = String(data: desc.data, encoding: .utf8)
                    ?? desc.coerce(toDescriptorType: DescType(typeUTF8Text))?.stringValue
                    ?? desc.stringValue
                if let urlStr = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   urlStr.hasPrefix("eppc://") {
                    return true
                }
            }
        }
        return false
    }

    func execute(
        _ command: NSScriptCommand,
        claimsClipboard: Bool = false,
        preflightValidation: (@MainActor (AppModel) -> AutomationOutcome?)? = nil,
        action: @escaping @MainActor (AppModel, AutomationInvocationSnapshot) async -> AutomationOutcome
    ) {
        if Self.isRemoteAppleEvent(command.appleEvent) {
            command.scriptErrorNumber = AutomationErrorCode.unavailable.rawValue
            command.scriptErrorString = String(localized: "Remote Apple Events are not permitted by Winnel.", bundle: L10n.bundle)
            return
        }
        // Cocoa Scripting requires `suspendExecution()` synchronously before `performDefaultImplementation()` returns.
        command.suspendExecution()
        nonisolated(unsafe) let boxedCommand = command
        guard let model = self.model else {
            Task { @MainActor in
                boxedCommand.scriptErrorNumber = AutomationErrorCode.unavailable.rawValue
                boxedCommand.scriptErrorString = String(localized: "Winnel is not ready to accept automation commands.", bundle: L10n.bundle)
                boxedCommand.resumeExecution(withResult: nil)
            }
            return
        }
        // Run synchronous preflight validation (e.g. empty/missing/ambiguous/interactive snippet
        // or empty library) BEFORE claiming clipboard ownership or consuming a rate-limit slot so
        // invalid automation commands never cancel an in-flight foreground user copy.
        if claimsClipboard && model.isClipboardAutomationPreflightAuthorized,
           let preflightFailure = preflightValidation?(model) {
            Task { @MainActor in
                switch preflightFailure {
                case .success(let result):
                    boxedCommand.resumeExecution(withResult: result)
                case .failure(let code, let message):
                    boxedCommand.scriptErrorNumber = code.rawValue
                    boxedCommand.scriptErrorString = message
                    boxedCommand.resumeExecution(withResult: nil)
                }
            }
            return
        }
        var acquiredClipboardSlot = false
        if claimsClipboard && model.isClipboardAutomationPreflightAuthorized {
            switch tryAcquireClipboardSlot() {
            case .acquired:
                acquiredClipboardSlot = true
            case .inFlight:
                Task { @MainActor in
                    boxedCommand.scriptErrorNumber = AutomationErrorCode.rateLimited.rawValue
                    boxedCommand.scriptErrorString = String(localized: "Another clipboard automation command is already in progress.", bundle: L10n.bundle)
                    boxedCommand.resumeExecution(withResult: nil)
                }
                return
            case .rateLimited:
                Task { @MainActor in
                    boxedCommand.scriptErrorNumber = AutomationErrorCode.rateLimited.rawValue
                    boxedCommand.scriptErrorString = String(localized: "Clipboard automation rate limit exceeded (60 per minute).", bundle: L10n.bundle)
                    boxedCommand.resumeExecution(withResult: nil)
                }
                return
            }
        }
        // Capture receipt-time clipboard changeCount, clipboard ownership token (when applicable),
        // and all authorization/lifecycle generations synchronously BEFORE yielding to a Task.
        let invocation = model.captureAutomationInvocation(
            claimClipboard: claimsClipboard,
            clipboardSlotAcquiredInBridge: acquiredClipboardSlot
        )
        Task { @MainActor in
            defer {
                if acquiredClipboardSlot {
                    self.releaseClipboardSlot()
                }
            }
            let outcome = await action(model, invocation)
            switch outcome {
            case .success(let result):
                boxedCommand.resumeExecution(withResult: result)
            case .failure(let code, let message):
                boxedCommand.scriptErrorNumber = code.rawValue
                boxedCommand.scriptErrorString = message
                boxedCommand.resumeExecution(withResult: nil)
            }
        }
    }

    /// Convenience overload for tests that do not need the receipt-time snapshot directly.
    func execute(_ command: NSScriptCommand, action: @escaping @MainActor (AppModel) async -> AutomationOutcome) {
        execute(command, claimsClipboard: false) { model, _ in
            await action(model)
        }
    }
}

@objc(WinnelPauseCaptureCommand)
final class WinnelPauseCaptureCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        let minutes = (evaluatedArguments?["minutes"] as? NSNumber)?.intValue
        nonisolated(unsafe) let command = self
        MainActor.assumeIsolated {
            WinnelAutomationBridge.shared.execute(command) { model, invocation in
                await model.automationPauseCapture(minutes: minutes, invocation: invocation)
            }
        }
        return nil
    }
}

@objc(WinnelResumeCaptureCommand)
final class WinnelResumeCaptureCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        nonisolated(unsafe) let command = self
        MainActor.assumeIsolated {
            WinnelAutomationBridge.shared.execute(command) { model, invocation in
                await model.automationResumeCapture(invocation: invocation)
            }
        }
        return nil
    }
}

@objc(WinnelSaveTextCommand)
final class WinnelSaveTextCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        if WinnelAutomationBridge.isRemoteAppleEvent(appleEvent) {
            scriptErrorNumber = AutomationErrorCode.unavailable.rawValue
            scriptErrorString = String(localized: "Remote Apple Events are not permitted by Winnel.", bundle: L10n.bundle)
            return nil
        }
        let text = directParameter as? String
        let stackName = evaluatedArguments?["stackName"] as? String
        if let stackName, stackName.utf8.count > WinnelAutomationBridge.maxStackNameUTF8Bytes {
            scriptErrorNumber = AutomationErrorCode.invalidArgument.rawValue
            scriptErrorString = String(localized: "Stack name exceeds the 1,024-byte automation limit.", bundle: L10n.bundle)
            return nil
        }
        nonisolated(unsafe) let command = self
        MainActor.assumeIsolated {
            WinnelAutomationBridge.shared.execute(command) { model, invocation in
                guard let text else {
                    return .failure(
                        code: .invalidArgument,
                        message: String(localized: "Expected text to save.", bundle: L10n.bundle)
                    )
                }
                return await model.automationSaveText(text, intoStackNamed: stackName, invocation: invocation)
            }
        }
        return nil
    }
}

@objc(WinnelCopyLatestClipCommand)
final class WinnelCopyLatestClipCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        nonisolated(unsafe) let command = self
        MainActor.assumeIsolated {
            WinnelAutomationBridge.shared.execute(
                command,
                claimsClipboard: true,
                preflightValidation: { model in
                    model.preflightAutomationCopyLatestClip()
                }
            ) { model, invocation in
                await model.automationCopyLatestClip(invocation: invocation)
            }
        }
        return nil
    }
}

@objc(WinnelRunSnippetCommand)
final class WinnelRunSnippetCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        // Reject remote Apple Events BEFORE argument bounds so remote callers always see the
        // remote-event refusal rather than an argument-validation error.
        if WinnelAutomationBridge.isRemoteAppleEvent(appleEvent) {
            scriptErrorNumber = AutomationErrorCode.unavailable.rawValue
            scriptErrorString = String(localized: "Remote Apple Events are not permitted by Winnel.", bundle: L10n.bundle)
            return nil
        }
        let title = directParameter as? String
        // Reject oversized snippet titles BEFORE trimming or entering `execute` so a looping script
        // cannot stall `@MainActor` with multi-megabyte strings or bypass clipboard rate limiting.
        if let title, title.utf8.count > WinnelAutomationBridge.maxSnippetNameUTF8Bytes {
            scriptErrorNumber = AutomationErrorCode.invalidArgument.rawValue
            scriptErrorString = String(localized: "Snippet title exceeds the 1,024-byte automation limit.", bundle: L10n.bundle)
            return nil
        }
        nonisolated(unsafe) let command = self
        MainActor.assumeIsolated {
            WinnelAutomationBridge.shared.execute(
                command,
                claimsClipboard: true,
                preflightValidation: { model in
                    model.preflightAutomationRunSnippet(named: title)
                }
            ) { model, invocation in
                guard let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .failure(
                        code: .invalidArgument,
                        message: String(localized: "Expected a snippet title.", bundle: L10n.bundle)
                    )
                }
                return await model.automationRunSnippet(named: title, invocation: invocation)
            }
        }
        return nil
    }
}

@objc(WinnelSearchClipsCommand)
final class WinnelSearchClipsCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        let query = (directParameter as? String) ?? ""
        let limit = (evaluatedArguments?["limit"] as? NSNumber)?.intValue ?? 10
        nonisolated(unsafe) let command = self
        MainActor.assumeIsolated {
            WinnelAutomationBridge.shared.execute(command) { model, invocation in
                await model.automationSearchClips(query: query, limit: limit, invocation: invocation)
            }
        }
        return nil
    }
}
