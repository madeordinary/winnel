import XCTest
import AppKit
import CryptoKit
import ImageIO
import Carbon
import Security
@testable import WinnelApp
import WinnelStorage
import WinnelCore
import WinnelPlatform

final class AppModelTests: XCTestCase, @unchecked Sendable {
    @MainActor private func settle(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }
    @MainActor func testFixtureStartupDoesNotEnableCaptureOrReadContent() async throws {
        let model = AppModel(fixtureMode: true)
        await model.start()
        XCTAssertFalse(model.state.settings.captureEnabled)
        XCTAssertTrue(model.state.items.isEmpty)
        XCTAssertEqual(model.captureState, .disabled)
        XCTAssertEqual(model.usageBytes, 0)
        await model.shutdown()
    }
    @MainActor func testRapidEnableDisableDoesNotReactivateMonitor() async throws {
        let model = AppModel(fixtureMode: true)
        await model.start()
        model.enableCapture(); model.disableCapture()
        try await settle { model.status == "Capture is off." }
        XCTAssertFalse(model.state.settings.captureEnabled)
        XCTAssertEqual(model.captureState, .disabled)
        await model.shutdown()
    }
    @MainActor func testExplicitPauseWinsPendingResume() async throws {
        let model = AppModel(fixtureMode: true)
        await model.start(); model.enableCapture()
        try await settle { model.captureState == .active }
        model.resumeCapture(); model.pause(until: nil)
        try await settle { model.state.settings.capturePaused == true }
        XCTAssertEqual(model.captureState, .paused)
        XCTAssertTrue(model.state.settings.captureEnabled)
        await model.shutdown()
    }
    @MainActor func testSerialOnboardingUsesFinalChoices() async throws {
        let model = AppModel(fixtureMode: true)
        await model.start()
        model.finishOnboarding(capture: false, directPaste: false, launchAtLogin: false, updates: false)
        try await settle { model.state.settings.onboardingComplete }
        XCTAssertFalse(model.state.settings.captureEnabled)
        XCTAssertFalse(model.state.settings.updateChecksEnabled)
        XCTAssertEqual(model.captureState, .disabled)
        await model.shutdown()
    }
    /// The menu offers setup only once the library has loaded, until onboarding finishes, and
    /// never over storage recovery (whose default state also reads as "not onboarded").
    @MainActor func testSetupStaysReachableUntilOnboardingFinishes() async throws {
        let model = AppModel(fixtureMode: true)
        XCTAssertFalse(model.needsSetup)
        await model.start()
        XCTAssertTrue(model.needsSetup)
        model.finishOnboarding(capture: false, directPaste: false, launchAtLogin: false, updates: false)
        try await settle { model.state.settings.onboardingComplete }
        XCTAssertFalse(model.needsSetup)
        await model.shutdown()

        // A readable library in recovery (storage full) with setup unfinished: only the recovery guard applies.
        let full = AppModel(fixtureMode: true)
        await full.start()
        full.simulateFailure(VaultError.storageLimit)
        XCTAssertNotNil(full.recoveryMessage)
        XCTAssertTrue(full.libraryReady)
        XCTAssertFalse(full.state.settings.onboardingComplete)
        XCTAssertFalse(full.needsSetup)
        await full.shutdown()

        let recovering = AppModel(fixtureMode: true, fixtureRecovery: true)
        await recovering.start()
        XCTAssertNotNil(recovering.recoveryMessage)
        XCTAssertFalse(recovering.state.settings.onboardingComplete)
        XCTAssertFalse(recovering.needsSetup)
        await recovering.shutdown()
    }
    @MainActor func testOnboardingOptInCapturesOnlyNewPracticeCopiesBeforeCompletion() async throws {
        let board = NSPasteboard(name: .init("org.madeordinary.winnel.onboarding-test." + UUID().uuidString))
        defer { board.releaseGlobally() }
        board.clearContents(); board.setString("synthetic pre-opt-in copy", forType: .string)
        let model = AppModel(fixtureMode: true, pasteboard: board)
        await model.start()
        model.enableCapture()
        try await settle { model.captureState == .active }
        XCTAssertFalse(model.settings.onboardingComplete)
        XCTAssertFalse(model.settings.directPasteEnabled)
        XCTAssertFalse(model.settings.launchAtLogin)
        XCTAssertFalse(model.settings.updateChecksEnabled)
        model.monitor.poll(); model.monitor.poll()
        XCTAssertTrue(model.state.items.isEmpty)
        board.clearContents(); board.setString("synthetic new practice copy", forType: .string)
        model.monitor.poll(); model.monitor.poll()
        try await settle { model.state.items.count == 1 }
        XCTAssertEqual(model.state.items.first?.textPreview, "synthetic new practice copy")
        XCTAssertFalse(model.settings.onboardingComplete)
        model.finishOnboarding(capture: false, directPaste: false, launchAtLogin: false, updates: false)
        try await settle { model.settings.onboardingComplete }
        XCTAssertFalse(model.settings.captureEnabled)
        XCTAssertEqual(model.captureState, .disabled)
        await model.shutdown()
    }
    @MainActor func testFinishingOnboardingRevokesPendingPracticeCaptureEnable() async throws {
        let model = AppModel(fixtureMode: true)
        await model.start()
        model.enableCapture()
        model.finishOnboarding(capture: false, directPaste: false, launchAtLogin: false, updates: false)
        try await settle { model.settings.onboardingComplete }
        XCTAssertFalse(model.settings.captureEnabled)
        XCTAssertEqual(model.captureState, .disabled)
        await model.shutdown()
    }
    @MainActor func testFinishingOnboardingPreservesPracticePauseUntilExplicitResume() async throws {
        for deadline: Date? in [nil, Date().addingTimeInterval(300)] {
            let board = NSPasteboard(name: .init("org.madeordinary.winnel.onboarding-pause-test." + UUID().uuidString))
            defer { board.releaseGlobally() }
            let model = AppModel(fixtureMode: true, pasteboard: board)
            await model.start(); model.enableCapture()
            try await settle { model.captureState == .active }
            model.pause(until: deadline)
            model.finishOnboarding(capture: true, directPaste: false, launchAtLogin: false, updates: false)
            try await settle { model.settings.onboardingComplete }
            XCTAssertTrue(model.settings.captureEnabled)
            XCTAssertEqual(model.settings.capturePaused, true)
            XCTAssertEqual(model.settings.pauseUntil, deadline)
            XCTAssertEqual(model.captureState, .paused)
            board.clearContents(); board.setString("synthetic paused practice copy", forType: .string)
            model.monitor.poll(); model.monitor.poll()
            XCTAssertTrue(model.state.items.isEmpty)
            model.resumeCapture()
            try await settle { model.captureState == .active }
            model.monitor.poll(); model.monitor.poll()
            XCTAssertTrue(model.state.items.isEmpty)
            board.clearContents(); board.setString("synthetic resumed practice copy", forType: .string)
            model.monitor.poll(); model.monitor.poll()
            try await settle { model.state.items.count == 1 }
            XCTAssertEqual(model.state.items.first?.textPreview, "synthetic resumed practice copy")
            await model.shutdown()
        }
    }
    @MainActor func testShortcutDisplayUsesConfiguredModifiersAndKey() {
        let defaults = Settings()
        XCTAssertEqual(defaults.paletteShortcutKeyCode, 9)
        XCTAssertEqual(defaults.paletteShortcutModifiers, 2304)
        XCTAssertEqual(defaults.nextShortcutKeyCode, 45)
        XCTAssertEqual(defaults.nextShortcutModifiers, 2304)
        XCTAssertEqual(ShortcutSpec.palette, ShortcutSpec(keyCode: 9, modifiers: 2304))
        XCTAssertEqual(ShortcutSpec.next, ShortcutSpec(keyCode: 45, modifiers: 2304))
        XCTAssertEqual(ShortcutSpec.palette.displayName, "Option–Command–" + ShortcutSpec.keyLabel(9, modifiers: ShortcutSpec.palette.modifiers))
        XCTAssertEqual(ShortcutSpec.palette.symbolDisplayName, "⌥⌘" + ShortcutSpec.keyLabel(9, modifiers: ShortcutSpec.palette.modifiers))
        XCTAssertEqual(ShortcutSpec.palette.keycapTokens, ["⌥", "⌘", ShortcutSpec.keyLabel(9, modifiers: ShortcutSpec.palette.modifiers)])
        XCTAssertEqual(ShortcutSpec(keyCode: 49, modifiers: UInt32(controlKey | optionKey)).displayName, "Control–Option–Space")
        XCTAssertEqual(ShortcutSpec(keyCode: 49, modifiers: UInt32(controlKey | optionKey)).symbolDisplayName, "⌃⌥Space")
        // The letter follows the current keyboard layout; only the modifier order is fixed.
        XCTAssertEqual(ShortcutSpec.next.displayName, "Option–Command–" + ShortcutSpec.keyLabel(45, modifiers: ShortcutSpec.next.modifiers))
        XCTAssertEqual(ShortcutSpec.next.symbolDisplayName, "⌥⌘" + ShortcutSpec.keyLabel(45, modifiers: ShortcutSpec.next.modifiers))
        XCTAssertEqual(ShortcutSpec(keyCode: 99, modifiers: UInt32(cmdKey)).displayName, "Command–F3")
        XCTAssertNil(ShortcutSpec(keyCode: 99, modifiers: UInt32(cmdKey)).menuKeyEquivalent)
        XCTAssertEqual(ShortcutSpec(keyCode: 49, modifiers: UInt32(controlKey | cmdKey)).menuKeyEquivalent?.key, " ")
    }
}

/// Pauses the actual repository at a chosen await rather than relying on wall-clock races.
private actor OperationBarrier {
    private var armed = false
    private var entered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var calls = 0
    func arm() { armed = true; entered = false; calls = 0 }
    func intercept() async {
        calls += 1
        guard armed else { return }
        armed = false; entered = true
        for waiter in enteredWaiters { waiter.resume() }; enteredWaiters.removeAll()
        await withCheckedContinuation { releaseWaiter = $0 }
    }
    func waitUntilEntered() async { if entered { return }; await withCheckedContinuation { enteredWaiters.append($0) } }
    func release() { releaseWaiter?.resume(); releaseWaiter = nil }
    func invocationCount() -> Int { calls }
}

extension AppModelTests {
    @MainActor func testIdleQueueIsRemovedAtMaintenanceNextAndBackWithoutWritingClipboard() async throws {
        let (model, repo, item) = try await controlledModel()
        let payload = try await repo.payload(item.id)
        let oldDate = Date().addingTimeInterval(-PasteQueue.idleLimit - 1)
        let count = model.pasteboardService.changeCount
        for action in [0, 1, 2] {
            model.queue = .init(entries: [.init(item: item, payload: payload)], mode: .paste, now: oldDate)
            switch action {
            case 0: model.expireQueue()
            case 1: model.nextInQueue()
            default: model.backInQueue()
            }
            await model.waitForContentOperations()
            XCTAssertNil(model.queue)
            XCTAssertEqual(model.status, "Queue cancelled after five minutes without interaction.")
            XCTAssertEqual(model.pasteboardService.changeCount, count)
        }
        await model.shutdown()
    }

    @MainActor func testIdleExpirationRevokesScheduledQueueDispatchAndClearsAlreadyExpiredQueue() async throws {
        let (model, repo, item) = try await controlledModel()
        let payload = try await repo.payload(item.id)
        let now = Date()
        model.queue = .init(entries: [.init(item: item, payload: payload)], now: now)
        let count = model.pasteboardService.changeCount
        model.nextInQueue()
        // Expire before the scheduled main-actor dispatch gets its first turn.
        XCTAssertTrue(model.expireQueue(now: now.addingTimeInterval(PasteQueue.idleLimit + 1)))
        await model.waitForContentOperations()
        XCTAssertNil(model.queue)
        XCTAssertEqual(model.pasteboardService.changeCount, count)
        XCTAssertEqual(model.status, "Queue cancelled after five minutes without interaction.")

        model.queue = .init(entries: [.init(item: item, payload: payload)], now: now)
        model.queue?.interact(now: now.addingTimeInterval(PasteQueue.idleLimit + 1))
        XCTAssertEqual(model.queue?.cancellation, .idle)
        XCTAssertTrue(model.expireQueue(now: now))
        XCTAssertNil(model.queue)
        await model.shutdown()
    }

    @MainActor private func controlledModel(payloadGate: OperationBarrier? = nil, mutationGate: OperationBarrier? = nil, payload supplied: ClipPayload? = nil) async throws -> (AppModel, LibraryRepository, ClipboardItem) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("winnel-controller-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let repo = try LibraryRepository(directory: url, provider: FixtureVaultKeys(), beforePayloadRead: { _ in await payloadGate?.intercept() }, beforeMutation: { await mutationGate?.intercept() })
        let payload = supplied ?? ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("synthetic protected content".utf8))])
        let snapshot = try await repo.ingest(payload, source: .init(), now: Date(), sessionIDs: [])
        let item = try XCTUnwrap(snapshot.state.items.first)
        let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.controller-test." + UUID().uuidString)))
        model.state = snapshot.state; model.selectedIDs = [item.id]; model.selectionOrder = [item.id]
        model.screenLockProbe = { false }
        return (model, repo, item)
    }
    @MainActor func testDeleteAllRevokesPendingQueueAndPlaintextCaches() async throws {
        let gate = OperationBarrier(), (model, repo, item) = try await controlledModel(payloadGate: gate)
        model.previewPayload = .init(representations: [.init(type: "public.utf8-plain-text", data: Data("old preview".utf8))])
        model.combinationPreview = "old combination"
        await gate.arm(); model.startQueue(); await gate.waitUntilEntered()
        model.deleteAllData()
        XCTAssertNil(model.queue); XCTAssertNil(model.previewPayload); XCTAssertTrue(model.combinationPreview.isEmpty)
        await gate.release(); await model.waitForContentOperations()
        try await settle { model.state.items.isEmpty }
        XCTAssertNil(model.queue)
        let remaining = try await repo.mutate { _ in }
        XCTAssertFalse(remaining.state.items.contains { $0.id == item.id })
        await model.shutdown()
    }
    @MainActor func testDeleteEverywhereRevokesPendingPreviewAndCombination() async throws {
        let gate = OperationBarrier(), (model, _, item) = try await controlledModel(payloadGate: gate)
        await gate.arm(); model.loadPreview(item.id); await gate.waitUntilEntered()
        model.prepareCombination(format: .newline)
        model.deleteEverywhere(item.id)
        await gate.release(); await model.waitForContentOperations()
        try await settle { model.state.items.isEmpty }
        XCTAssertNil(model.previewPayload); XCTAssertTrue(model.combinationPreview.isEmpty)
        await model.shutdown()
    }
    @MainActor func testLockRevokesPendingCopyWithoutChangingNewerFixtureClipboard() async throws {
        let gate = OperationBarrier(), (model, _, _) = try await controlledModel(payloadGate: gate)
        let approved = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("new synthetic user copy".utf8))])
        XCTAssertTrue(model.pasteboardService.write(approved))
        let count = model.pasteboardService.changeCount
        await gate.arm(); model.copySelected(); await gate.waitUntilEntered()
        model.handleLifecycleSuspension()
        XCTAssertTrue(model.selectedIDs.isEmpty); XCTAssertTrue(model.selectionOrder.isEmpty)
        await gate.release(); await model.waitForContentOperations()
        XCTAssertEqual(model.pasteboardService.changeCount, count)
        XCTAssertEqual(model.pasteboardService.pasteboard.string(forType: .string), "new synthetic user copy")
        XCTAssertEqual(model.captureState, .suspended)
        await model.shutdown()
    }
    @MainActor func testCancelQueueAndRecoveryRevokePendingLoads() async throws {
        let gate = OperationBarrier(), (model, _, _) = try await controlledModel(payloadGate: gate)
        await gate.arm(); model.startQueue(); await gate.waitUntilEntered(); model.cancelQueue()
        await gate.release(); await model.waitForContentOperations(); XCTAssertNil(model.queue)
        await gate.arm(); model.prepareCombination(format: .newline); await gate.waitUntilEntered()
        model.retryStorage()
        XCTAssertTrue(model.selectedIDs.isEmpty); XCTAssertTrue(model.selectionOrder.isEmpty)
        await gate.release(); await model.waitForContentOperations()
        XCTAssertTrue(model.combinationPreview.isEmpty)
        try await settle { model.status == "Storage reopened. Resume capture when ready." }
        await model.shutdown()
    }
    @MainActor func testShutdownRevokesPendingQueue() async throws {
        let gate = OperationBarrier(), (model, _, _) = try await controlledModel(payloadGate: gate)
        await gate.arm(); model.startQueue(); await gate.waitUntilEntered()
        let shutdown = Task { await model.shutdown() }
        try await settle { model.isShuttingDown }
        await gate.release(); await shutdown.value; await model.waitForContentOperations()
        XCTAssertNil(model.queue); XCTAssertNil(model.previewPayload); XCTAssertTrue(model.combinationPreview.isEmpty)
    }
    @MainActor func testRapidSettingsMergeRetainsBothChoicesAndFinalToggle() async throws {
        let gate = OperationBarrier(), (model, repo, _) = try await controlledModel(mutationGate: gate)
        await gate.arm()
        var first = model.state.settings; first.retention = .sevenDays; first.updateChecksEnabled = true
        model.updateSettings(first)
        await gate.waitUntilEntered()
        var second = model.state.settings; second.excludedBundleIdentifiers = ["synthetic.excluded"]; second.updateChecksEnabled = false
        model.updateSettings(second)
        await gate.release()
        try await settle { model.state.settings.excludedBundleIdentifiers == ["synthetic.excluded"] }
        let snapshot = try await repo.mutate { _ in }
        XCTAssertEqual(snapshot.state.settings.retention, .sevenDays)
        XCTAssertEqual(snapshot.state.settings.excludedBundleIdentifiers, ["synthetic.excluded"])
        XCTAssertFalse(snapshot.state.settings.updateChecksEnabled)
        await model.shutdown()
    }
    @MainActor func testSettingsAndResumeCannotEnableCaptureWhileSuspended() async throws {
        let (model, _, _) = try await controlledModel()
        model.enableCapture(); try await settle { model.captureState == .active }
        model.handleLifecycleSuspension()
        var settings = model.state.settings; settings.retention = .sevenDays
        model.updateSettings(settings); model.resumeCapture()
        try await settle { model.state.settings.retention == .sevenDays }
        XCTAssertEqual(model.captureState, .suspended)
        model.resumeAfterWake(); try await settle { model.captureState == .active }
        await model.shutdown()
    }
    @MainActor func testPausedCaptureWaitingForRepositoryNeverCommits() async throws {
        let gate = OperationBarrier(), (model, repo, _) = try await controlledModel(mutationGate: gate)
        model.enableCapture(); try await settle { model.captureState == .active }
        await gate.arm()
        let blocker = Task { try await repo.mutate { _ in } }
        await gate.waitUntilEntered()
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("must not persist after pause".utf8))])
        model.monitor.onCapture(payload, .init())
        let deadline = Date().addingTimeInterval(5)
        while await repo.queuedTransactionCount == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let queued = await repo.queuedTransactionCount
        XCTAssertGreaterThan(queued, 0, "The capture must reach the blocked repository transaction before pause")
        model.pause(until: nil)
        await gate.release(); _ = try await blocker.value
        try await settle { model.state.settings.capturePaused == true }
        let snapshot = try await repo.mutate { _ in }
        XCTAssertEqual(snapshot.state.items.count, 1)
        XCTAssertFalse(snapshot.state.items.contains { $0.textPreview == "must not persist after pause" })
        XCTAssertEqual(model.captureState, .paused)
        XCTAssertNotEqual(model.status, "Capture active.")
        await model.shutdown()
    }

    @MainActor func testCaptureBackpressureKeepsOnePendingCopyThenAcceptsLaterCopy() async throws {
        let gate = OperationBarrier(), (model, repo, _) = try await controlledModel(mutationGate: gate)
        model.enableCapture(); try await settle { model.captureState == .active }
        await gate.arm()
        let blocker = Task { try await repo.mutate { _ in } }
        await gate.waitUntilEntered()
        let first = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(("first retained synthetic copy " + String(repeating: "a", count: 1_000_000)).utf8))])
        model.monitor.onCapture(first, .init())
        let deadline = Date().addingTimeInterval(5)
        while await repo.queuedTransactionCount == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        for index in 0..<10 {
            let skipped = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(("skipped synthetic copy \(index) " + String(repeating: "b", count: 1_000_000)).utf8))])
            model.monitor.onCapture(skipped, .init())
        }
        let queued = await repo.queuedTransactionCount
        XCTAssertEqual(queued, 1, "Capture backpressure must not queue another retained payload")
        XCTAssertEqual(model.status, "Skipped a clipboard change while the previous capture is saving.")
        await gate.release(); _ = try await blocker.value
        try await settle { model.state.items.contains { $0.fingerprint == first.fingerprint } }
        let committed = try await repo.mutate { _ in }
        XCTAssertEqual(committed.state.items.count, 2)
        XCTAssertFalse(committed.state.items.contains { $0.textPreview.hasPrefix("skipped synthetic copy") })
        let firstItem = try XCTUnwrap(committed.state.items.first { $0.fingerprint == first.fingerprint })
        let stored = try await repo.payload(firstItem.id)
        XCTAssertEqual(stored, first)
        let later = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("later accepted synthetic copy".utf8))])
        model.monitor.onCapture(later, .init())
        try await settle { model.state.items.contains { $0.fingerprint == later.fingerprint } }
        let finished = try await repo.mutate { _ in }
        XCTAssertEqual(finished.state.items.count, 3)
        XCTAssertEqual(finished.state.lastUserCopyID, finished.state.items.first { $0.fingerprint == later.fingerprint }?.id)
        XCTAssertLessThanOrEqual(firstItem.copiedAt, try XCTUnwrap(finished.state.items.first { $0.fingerprint == later.fingerprint }).copiedAt)
        XCTAssertEqual(model.captureState, .active)
        await model.shutdown()
    }

    @MainActor func testSelectedPasteCancelsWhenClipboardChangesDuringDismissal() async throws {
        let (model, _, _) = try await controlledModel()
        let board = model.pasteboardService.pasteboard
        model.onDismissPalette = { board.clearContents(); board.setString("newer synthetic copy", forType: .string) }
        model.pasteSelected()
        await model.waitForContentOperations()
        XCTAssertEqual(board.string(forType: .string), "newer synthetic copy")
        XCTAssertTrue(model.status.hasPrefix("Clipboard changed. Paste canceled"))
        await model.shutdown()
    }
    @MainActor func testCombinedPasteCancelsWhenClipboardChangesDuringDismissal() async throws {
        let (model, _, _) = try await controlledModel()
        let board = model.pasteboardService.pasteboard
        let token = model.prepareCombination(format: .newline)
        await model.waitForContentOperations()
        XCTAssertFalse(model.combinationPreview.isEmpty)
        model.onDismissPalette = { board.clearContents(); board.setString("newer synthetic copy", forType: .string) }
        model.pasteCombination(token: token)
        await model.waitForContentOperations()
        XCTAssertEqual(board.string(forType: .string), "newer synthetic copy")
        XCTAssertTrue(model.status.hasPrefix("Clipboard changed. Paste canceled"))
        await model.shutdown()
    }

    @MainActor private func addSecondSelection(_ model: AppModel, repo: LibraryRepository, first: ClipboardItem) async throws {
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("second synthetic item".utf8))])
        let snapshot = try await repo.ingest(payload, source: .init(), now: Date(), sessionIDs: [])
        let second = try XCTUnwrap(snapshot.state.items.first { $0.id != first.id })
        model.state = snapshot.state
        model.selectedIDs = [first.id, second.id]; model.selectionOrder = [first.id, second.id]
    }

    @MainActor func testClearRecentPreservesSavedMembershipButClearsSelectionUntilDeliberateReselect() async throws {
        let (model, repo, item) = try await controlledModel()
        let saved = try await repo.mutate {
            _ = try $0.setPinned(item.id, true, now: Date())
            _ = try $0.createStack(name: "synthetic saved selection", itemIDs: [item.id])
        }
        model.state = saved.state
        model.loadPreview(item.id); await model.waitForContentOperations()
        XCTAssertNotNil(model.previewPayload)
        XCTAssertTrue(model.previewThumbnailFinished)
        model.combinationPreview = "synthetic cached combination"
        model.clearRecent()
        XCTAssertTrue(model.selectedIDs.isEmpty); XCTAssertTrue(model.selectionOrder.isEmpty)
        XCTAssertNil(model.previewPayload); XCTAssertNil(model.previewThumbnailData)
        XCTAssertFalse(model.previewThumbnailFinished); XCTAssertTrue(model.combinationPreview.isEmpty)
        try await settle { model.state.recentItems.isEmpty }
        XCTAssertEqual(model.state.items.map(\.id), [item.id])
        XCTAssertTrue(model.state.items[0].isPinned)
        XCTAssertEqual(model.state.stacks.first?.memberships.map(\.itemID), [item.id])
        model.selectedIDs = [item.id]; model.selectionOrder = [item.id]
        model.loadPreview(item.id); await model.waitForContentOperations()
        XCTAssertEqual(model.previewPayload?.plainText, "synthetic protected content")
        await model.shutdown()
    }

    @MainActor func testDeletingUnrelatedItemRevokesSelectionAndCachedPreview() async throws {
        let (model, repo, selected) = try await controlledModel()
        try await addSecondSelection(model, repo: repo, first: selected)
        let unrelated = try XCTUnwrap(model.state.items.first { $0.id != selected.id })
        model.selectedIDs = [selected.id]; model.selectionOrder = [selected.id]
        model.loadPreview(selected.id); await model.waitForContentOperations()
        XCTAssertNotNil(model.previewPayload)
        model.deleteEverywhere(unrelated.id)
        XCTAssertTrue(model.selectedIDs.isEmpty); XCTAssertTrue(model.selectionOrder.isEmpty)
        XCTAssertNil(model.previewPayload); XCTAssertFalse(model.previewThumbnailFinished)
        try await settle { model.state.items.count == 1 }
        XCTAssertEqual(model.state.items.first?.id, selected.id)
        XCTAssertTrue(model.selectedItems.isEmpty)
        await model.shutdown()
    }

    @MainActor func testRepeatedCombinationRequestsOnlyLoadLatestSelectionAfterBlockedPredecessor() async throws {
        let gate = OperationBarrier(), (model, repo, first) = try await controlledModel(payloadGate: gate)
        try await addSecondSelection(model, repo: repo, first: first)
        await gate.arm(); model.prepareCombination(format: .newline); await gate.waitUntilEntered()
        for _ in 0..<10 { model.prepareCombination(format: .bullets) }
        model.prepareCombination(format: .numbered)
        await gate.release(); await model.waitForContentOperations()
        let reads = await gate.invocationCount()
        XCTAssertEqual(reads, 3, "One canceled in-flight read plus only the latest two-item selection")
        XCTAssertEqual(model.combinationPreview, "1. synthetic protected content\n2. second synthetic item")
        XCTAssertEqual(model.combinationFormat, .numbered)
        await model.shutdown()
    }

    @MainActor func testRepeatedPreviewRequestsDoNotQueueObsoletePayloadLoads() async throws {
        let gate = OperationBarrier(), (model, _, item) = try await controlledModel(payloadGate: gate)
        await gate.arm(); model.loadPreview(item.id); await gate.waitUntilEntered()
        for _ in 0..<10 { model.loadPreview(item.id) }
        await gate.release(); await model.waitForContentOperations()
        let reads = await gate.invocationCount()
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(model.previewPayload?.plainText, "synthetic protected content")
        await model.shutdown()
    }

    @MainActor func testRepeatedQueuePreparationOnlyLoadsLatestModeAndSelection() async throws {
        let gate = OperationBarrier(), (model, repo, first) = try await controlledModel(payloadGate: gate)
        try await addSecondSelection(model, repo: repo, first: first)
        await gate.arm(); model.startQueue(mode: .copy); await gate.waitUntilEntered()
        for _ in 0..<10 { model.startQueue(mode: .copy) }
        model.startQueue(mode: .paste)
        await gate.release(); await model.waitForContentOperations()
        let reads = await gate.invocationCount()
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(model.queue?.mode, .paste)
        XCTAssertEqual(model.queue?.entries.map(\.item.id), model.selectionOrder)
        await model.shutdown()
    }

    @MainActor func testSuspensionStopsRepeatedExportPreparationBeforeAnyChooserOrLaterRead() async throws {
        let gate = OperationBarrier(), (model, repo, first) = try await controlledModel(payloadGate: gate)
        try await addSecondSelection(model, repo: repo, first: first)
        await gate.arm(); model.exportSelection(format: .markdown, includeImages: false); await gate.waitUntilEntered()
        for _ in 0..<10 { model.exportSelection(format: .json, includeImages: false) }
        model.handleLifecycleSuspension()
        let status = model.status
        await gate.release(); await model.waitForContentOperations()
        let reads = await gate.invocationCount()
        XCTAssertEqual(reads, 1, "No canceled export may read the next item or reach a chooser")
        XCTAssertEqual(model.status, status)
        XCTAssertEqual(model.captureState, .suspended)
        await model.shutdown()
    }

    @MainActor private func addImageSelection(_ model: AppModel, repo: LibraryRepository, valid: Bool = true) async throws -> ClipboardItem {
        let bytes: Data
        if valid {
            let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 320, bitsPerComponent: 8, bytesPerRow: 640 * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(red: 0.8, green: 0.2, blue: 0.1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 640, height: 320))
            let image = try XCTUnwrap(context.makeImage())
            let output = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            bytes = output as Data
        } else { bytes = Data("synthetic invalid image".utf8) }
        let payload = ClipPayload(representations: [.init(type: "public.png", data: bytes)])
        let snapshot = try await repo.ingest(payload, source: .init(), now: Date(), sessionIDs: [])
        let image = try XCTUnwrap(snapshot.state.items.first { $0.kind == .image })
        model.state = snapshot.state; model.selectedIDs = [image.id]; model.selectionOrder = [image.id]
        return image
    }

    @MainActor func testImagePreviewPublishesBoundedThumbnailAndClearsItWhenLocked() async throws {
        let gate = OperationBarrier(), (model, repo, _) = try await controlledModel(payloadGate: gate)
        let image = try await addImageSelection(model, repo: repo)
        model.loadPreview(image.id); await model.waitForContentOperations()
        let bytes = try XCTUnwrap(model.previewThumbnailData)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        let thumbnail = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(thumbnail.width, 512); XCTAssertEqual(thumbnail.height, 256)
        XCTAssertNotNil(model.previewThumbnailImage)
        XCTAssertTrue(model.previewThumbnailFinished)
        XCTAssertNotNil(model.previewPayload)
        await gate.arm(); model.loadPreview(image.id); await gate.waitUntilEntered()
        XCTAssertNil(model.previewThumbnailData); XCTAssertNil(model.previewThumbnailImage); XCTAssertFalse(model.previewThumbnailFinished)
        model.handleLifecycleSuspension()
        await gate.release(); await model.waitForContentOperations()
        XCTAssertNil(model.previewThumbnailData); XCTAssertNil(model.previewThumbnailImage); XCTAssertNil(model.previewPayload)
        XCTAssertFalse(model.previewThumbnailFinished)
        await model.shutdown()
    }

    @MainActor func testNewSelectionSupersedesRepeatedImageLoadsWithoutPublishingStaleThumbnail() async throws {
        let gate = OperationBarrier(), (model, repo, text) = try await controlledModel(payloadGate: gate)
        let image = try await addImageSelection(model, repo: repo)
        await gate.arm(); model.loadPreview(image.id); await gate.waitUntilEntered()
        for _ in 0..<10 { model.loadPreview(image.id) }
        model.selectedIDs = [text.id]; model.selectionOrder = [text.id]; model.loadPreview(text.id)
        await gate.release(); await model.waitForContentOperations()
        let reads = await gate.invocationCount()
        XCTAssertEqual(reads, 2, "Canceled image requests must not load more payloads before the latest text selection")
        XCTAssertEqual(model.previewPayload?.plainText, "synthetic protected content")
        XCTAssertNil(model.previewThumbnailData); XCTAssertTrue(model.previewThumbnailFinished)
        await model.shutdown()
    }

    @MainActor func testDeletingImageRevokesPendingThumbnailPublication() async throws {
        let gate = OperationBarrier(), (model, repo, _) = try await controlledModel(payloadGate: gate)
        let image = try await addImageSelection(model, repo: repo)
        await gate.arm(); model.loadPreview(image.id); await gate.waitUntilEntered()
        model.deleteEverywhere(image.id)
        await gate.release(); await model.waitForContentOperations()
        try await settle { !model.state.items.contains { $0.id == image.id } }
        XCTAssertNil(model.previewThumbnailData); XCTAssertNil(model.previewPayload)
        XCTAssertFalse(model.previewThumbnailFinished)
        await model.shutdown()
    }

    @MainActor func testInvalidImageFinishesWithUnavailableThumbnailRatherThanStaleImage() async throws {
        let (model, repo, _) = try await controlledModel()
        let image = try await addImageSelection(model, repo: repo, valid: false)
        model.loadPreview(image.id); await model.waitForContentOperations()
        XCTAssertTrue(model.previewThumbnailFinished)
        XCTAssertNil(model.previewThumbnailData)
        XCTAssertEqual(model.previewPayload?.representations.first?.data, Data("synthetic invalid image".utf8))
        await model.shutdown()
    }

    @MainActor func testScopeChangeRevokesHiddenSelectionWithoutCancellingQueue() async throws {
        let (model, _, item) = try await controlledModel()
        model.state.items[0].isPinned = true
        model.state.items[0].isRecent = false
        model.libraryScope = .pinned
        model.loadPreview(item.id); await model.waitForContentOperations()
        let payload = try XCTUnwrap(model.previewPayload)
        model.queue = .init(entries: [.init(item: item, payload: payload)], now: Date())
        model.combinationPreview = "old hidden synthetic combination"
        model.libraryScope = .recent
        XCTAssertTrue(model.combinationPreview.isEmpty)
        XCTAssertTrue(model.visibleItems.isEmpty)
        XCTAssertTrue(model.selectedIDs.isEmpty); XCTAssertTrue(model.selectionOrder.isEmpty)
        XCTAssertNil(model.previewPayload); XCTAssertNil(model.previewThumbnailData)
        XCTAssertEqual(model.queue?.entries.first?.item.id, item.id)
        let count = model.pasteboardService.changeCount
        model.copySelected(); await model.waitForContentOperations()
        XCTAssertEqual(model.pasteboardService.changeCount, count)
        await model.shutdown()
    }
    @MainActor func testScopeChangePreservesVisibleOrderAndLoadsSurvivingPreview() async throws {
        let (model, repo, first) = try await controlledModel()
        let nextPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("second synthetic scope item".utf8))])
        let snapshot = try await repo.ingest(nextPayload, source: .init(), now: Date(), sessionIDs: [])
        let next = try XCTUnwrap(snapshot.state.items.first { $0.id != first.id })
        model.state = snapshot.state
        model.state.items[model.state.items.firstIndex { $0.id == next.id }!].isPinned = true
        model.selectedIDs = [first.id, next.id]; model.selectionOrder = [first.id, next.id]
        model.loadPreview(first.id); await model.waitForContentOperations()
        model.libraryScope = .pinned
        await model.waitForContentOperations()
        XCTAssertEqual(model.selectionOrder, [next.id]); XCTAssertEqual(model.selectedIDs, [next.id])
        XCTAssertEqual(model.previewPayload, nextPayload)
        model.libraryScope = .all
        XCTAssertEqual(model.selectionOrder, [next.id]); XCTAssertEqual(model.previewPayload, nextPayload)
        await model.shutdown()
    }

    @MainActor func testQueryChangeRevokesHiddenSelectionButRoutineRefreshPreservesSavedSelection() async throws {
        let (model, repo, item) = try await controlledModel()
        let saved = try await repo.mutate { state in
            state.items[0].isPinned = true
            _ = state.clearRecent()
        }
        model.state = saved.state
        XCTAssertTrue(model.visibleItems.isEmpty)
        model.selectedIDs = [item.id]; model.selectionOrder = [item.id]
        // A routine settings transaction refreshes search without changing the user's filter.
        let refreshed = expectation(description: "Routine settings snapshot applied")
        model.onSettingsChanged = { _ in refreshed.fulfill() }
        model.updateSettings { $0.directPasteEnabled = false }
        await fulfillment(of: [refreshed], timeout: 3)
        XCTAssertEqual(model.selectedIDs, [item.id])
        XCTAssertTrue(model.visibleItems.isEmpty)
        model.loadPreview(item.id); await model.waitForContentOperations()
        model.searchQuery = "no matching synthetic text"
        XCTAssertTrue(model.selectedIDs.isEmpty); XCTAssertNil(model.previewPayload)
        XCTAssertTrue(model.selectionOrder.isEmpty)
        _ = try await repo.load(now: Date())
        await model.shutdown()
    }

    @MainActor func testScopeChangeCancelsCopyWaitingForHiddenPayload() async throws {
        let gate = OperationBarrier()
        let (model, _, item) = try await controlledModel(payloadGate: gate)
        model.state.items[0].isPinned = true; model.state.items[0].isRecent = false
        model.libraryScope = .pinned
        let count = model.pasteboardService.changeCount
        await gate.arm(); model.copySelected(); await gate.waitUntilEntered()
        model.libraryScope = .recent
        await gate.release(); await model.waitForContentOperations()
        XCTAssertTrue(model.selectedIDs.isEmpty)
        XCTAssertEqual(model.pasteboardService.changeCount, count)
        XCTAssertNil(model.previewPayload)
        XCTAssertFalse(model.state.items.isEmpty)
        XCTAssertEqual(model.state.items.first?.id, item.id)
        await model.shutdown()
    }

    @MainActor func testChangedQueryStartsFreshSelectionForMatchBeyondMetadataAndSameQueryPreservesReselection() async throws {
        let (model, repo, _) = try await controlledModel()
        let text = String(repeating: "synthetic prefix ", count: 2_000) + " tailneedle"
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(text.utf8))])
        let snapshot = try await repo.ingest(payload, source: .init(), now: Date(), sessionIDs: [])
        let item = try XCTUnwrap(snapshot.state.items.first { !$0.searchText.contains("tailneedle") && $0.textPreview.hasPrefix("synthetic prefix") })
        model.state = snapshot.state
        model.selectedIDs = [item.id]; model.selectionOrder = [item.id]
        model.loadPreview(item.id); await model.waitForContentOperations()
        model.queue = .init(entries: [.init(item: item, payload: payload)], now: Date())
        model.searchQuery = "tailneedle"
        XCTAssertTrue(model.selectedIDs.isEmpty); XCTAssertTrue(model.selectionOrder.isEmpty)
        XCTAssertNil(model.previewPayload)
        try await settle { model.visibleItems.contains { $0.id == item.id } }
        // The fresh selection is the first authoritative match, chosen only after results publish.
        try await settle { model.selectedIDs == [item.id] }
        XCTAssertEqual(model.selectionOrder, [item.id])
        model.selectedIDs = [item.id]; model.selectionOrder = [item.id]
        model.loadPreview(item.id); await model.waitForContentOperations()
        model.searchQuery = "tailneedle"
        XCTAssertEqual(model.selectedIDs, [item.id]); XCTAssertEqual(model.selectionOrder, [item.id])
        XCTAssertEqual(model.previewPayload, payload)
        XCTAssertEqual(model.queue?.entries.first?.item.id, item.id)
        await model.shutdown()
    }

    @MainActor func testTypeFilterRevokesPendingHiddenCopyAndPreservesQueue() async throws {
        let gate = OperationBarrier()
        let (model, _, item) = try await controlledModel(payloadGate: gate)
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("synthetic queue".utf8))])
        model.queue = .init(entries: [.init(item: item, payload: payload)], now: Date())
        model.combinationPreview = "old combination"
        let count = model.pasteboardService.changeCount
        await gate.arm(); model.copySelected(); await gate.waitUntilEntered()
        model.kindFilter = .image
        await gate.release(); await model.waitForContentOperations()
        XCTAssertTrue(model.visibleItems.isEmpty)
        XCTAssertTrue(model.selectedIDs.isEmpty); XCTAssertTrue(model.selectionOrder.isEmpty)
        XCTAssertNil(model.previewPayload); XCTAssertTrue(model.combinationPreview.isEmpty)
        XCTAssertEqual(model.pasteboardService.changeCount, count)
        XCTAssertEqual(model.queue?.entries.first?.item.id, item.id)
        model.kindFilter = nil
        XCTAssertTrue(model.visibleItems.contains { $0.id == item.id })
        XCTAssertTrue(model.selectedIDs.isEmpty)
        await model.shutdown()
    }

    @MainActor func testTypeFilterNarrowsPayloadSearchAndKeepsMatchingSelection() async throws {
        let (model, repo, first) = try await controlledModel()
        let url = ClipPayload(representations: [.init(type: "public.url", data: Data("https://example.com/synthetic".utf8))])
        let snapshot = try await repo.ingest(url, source: .init(), now: Date(), sessionIDs: [])
        model.state = snapshot.state
        let link = try XCTUnwrap(model.state.items.first { $0.kind == .url })
        model.kindFilter = .url
        model.searchQuery = "synthetic"
        try await settle { model.visibleItems.contains { $0.id == link.id } }
        XCTAssertEqual(model.visibleItems.map(\.id), [link.id])
        model.selectedIDs = [link.id]; model.selectionOrder = [link.id]
        model.loadPreview(link.id); await model.waitForContentOperations()
        model.kindFilter = nil
        XCTAssertEqual(model.selectedIDs, [link.id]); XCTAssertEqual(model.selectionOrder, [link.id])
        XCTAssertEqual(model.previewPayload, url)
        model.kindFilter = .text
        XCTAssertFalse(model.visibleItems.contains { $0.id == link.id })
        XCTAssertTrue(model.visibleItems.contains { $0.id == first.id })
        XCTAssertTrue(model.selectedIDs.isEmpty); XCTAssertNil(model.previewPayload)
        await model.shutdown()
    }

}

extension AppModelTests {
    @MainActor private func addTextItem(_ text: String, to model: AppModel, repo: LibraryRepository, copiedAt: Date = Date()) async throws -> ClipboardItem {
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(text.utf8))])
        let snapshot = try await repo.ingest(payload, source: .init(), now: copiedAt, sessionIDs: [])
        model.state = snapshot.state
        return try XCTUnwrap(snapshot.state.items.first { $0.fingerprint == payload.fingerprint })
    }

    @MainActor func testChangedQueryKeepsSelectionTheUserChoseBeforeResultsArrive() async throws {
        let (model, repo, first) = try await controlledModel()
        let second = try await addTextItem("synthetic second entry", to: model, repo: repo)
        model.searchQuery = "synthetic"
        XCTAssertTrue(model.selectedIDs.isEmpty)
        // The user picks a row before the payload search publishes.
        model.selectedIDs = [first.id]; model.selectionOrder = [first.id]
        try await settle { model.visibleItems.count == 2 }
        XCTAssertEqual(model.selectedIDs, [first.id])
        model.searchQuery = "second entry"
        try await settle { model.selectedIDs == [second.id] }
        await model.waitForContentOperations()
        await model.shutdown()
    }

    @MainActor func testPaletteOpenRevokesPendingCopyAndSelectsNewestWithEmptyQuery() async throws {
        let gate = OperationBarrier()
        let (model, repo, first) = try await controlledModel(payloadGate: gate)
        let newest = try await addTextItem("synthetic newest entry", to: model, repo: repo, copiedAt: Date().addingTimeInterval(5))
        model.selectedIDs = [first.id]; model.selectionOrder = [first.id]
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("synthetic queue".utf8))])
        model.queue = .init(entries: [.init(item: first, payload: payload)], now: Date())
        let count = model.pasteboardService.changeCount
        XCTAssertTrue(model.searchQuery.isEmpty)
        await gate.arm(); model.copySelected(); await gate.waitUntilEntered()
        let opened = model.paletteOpenCount
        model.prepareForPaletteOpen()
        XCTAssertEqual(model.selectedIDs, [newest.id]); XCTAssertEqual(model.selectionOrder, [newest.id])
        XCTAssertEqual(model.paletteOpenCount, opened + 1)
        await gate.release(); await model.waitForContentOperations()
        XCTAssertEqual(model.pasteboardService.changeCount, count, "The previous session's pending copy must not publish")
        XCTAssertEqual(model.queue?.entries.first?.item.id, first.id)
        model.searchQuery = "protected"
        try await settle { model.selectedIDs == [first.id] }
        model.prepareForPaletteOpen()
        XCTAssertTrue(model.searchQuery.isEmpty)
        XCTAssertEqual(model.selectedIDs, [newest.id])
        await model.waitForContentOperations()
        await model.shutdown()
    }

    @MainActor func testArrowSelectionMovesWithinVisibleResultsAndStopsAtEnds() async throws {
        let (model, repo, first) = try await controlledModel()
        let newest = try await addTextItem("synthetic newer entry", to: model, repo: repo, copiedAt: Date().addingTimeInterval(5))
        model.selectedIDs = []; model.selectionOrder = []
        XCTAssertEqual(model.visibleItems.map(\.id), [newest.id, first.id])
        model.moveVisibleSelection(by: 1); XCTAssertEqual(model.selectedIDs, [newest.id])
        model.moveVisibleSelection(by: 1); XCTAssertEqual(model.selectedIDs, [first.id]); XCTAssertEqual(model.selectionOrder, [first.id])
        model.moveVisibleSelection(by: 1); XCTAssertEqual(model.selectedIDs, [first.id])
        model.moveVisibleSelection(by: -1); XCTAssertEqual(model.selectedIDs, [newest.id])
        model.moveVisibleSelection(by: -1); XCTAssertEqual(model.selectedIDs, [newest.id])
        await model.waitForContentOperations()
        await model.shutdown()
    }

    @MainActor func testWakeWhileLockedWaitsForUnlockAndOnlyUserResumeEndsMissedSuspension() async throws {
        let (model, repo, _) = try await controlledModel()
        model.enableCapture(); try await settle { model.captureState == .active }
        model.handleLifecycleSuspension(screenLocked: true)
        model.resumeAfterWake()
        XCTAssertTrue(model.isLifecycleSuspended, "Waking to the lock screen must not end the suspension")
        // Automatic resume (timed pause expiry) runs its repository transaction, then must stay suspended.
        model.resumeCapture()
        _ = try await repo.mutate { _ in }
        await Task.yield()
        XCTAssertEqual(model.captureState, .suspended, "Automatic resume must not end a lock suspension")
        XCTAssertTrue(model.isLifecycleSuspended)
        model.handleScreenUnlocked(); try await settle { model.captureState == .active }
        // A sleep whose wake notification is missed stays suspended until the user acts.
        model.handleLifecycleSuspension()
        model.screenLockProbe = { true }
        model.resumeAfterWake()
        XCTAssertTrue(model.isLifecycleSuspended, "A locked session state keeps capture suspended")
        model.resumeCaptureFromUser(); try await settle { model.captureState == .active }
        await model.shutdown()
    }

    @MainActor func testMultiDeleteRemovesEverySelectedItem() async throws {
        let (model, repo, first) = try await controlledModel()
        try await addSecondSelection(model, repo: repo, first: first)
        let ids = model.selectedItems.map(\.id)
        XCTAssertEqual(ids.count, 2)
        model.deleteEverywhere(ids)
        XCTAssertTrue(model.selectedIDs.isEmpty)
        try await settle { model.state.items.isEmpty }
        XCTAssertEqual(model.status, "Deleted 2 items from all app locations.")
        await model.shutdown()
    }

    @MainActor func testRemovalPreviewsMatchTheRealLibraryMutations() async throws {
        let (model, repo, recent) = try await controlledModel()
        // Older than the default 24-hour recent window.
        let old = try await addTextItem("synthetic two-day-old entry", to: model, repo: repo, copiedAt: Date().addingTimeInterval(-172_800))
        var state = model.state
        _ = try state.setPinned(old.id, true, now: Date()); _ = try state.setPinned(recent.id, true, now: Date())
        let stackID = try state.createStack(name: "synthetic stack", itemIDs: [old.id])
        model.state = state
        XCTAssertFalse(model.unpinWouldRemove(recent.id))
        XCTAssertFalse(model.unpinWouldRemove(old.id), "The stack still holds the old item")
        XCTAssertFalse(model.stackRemovalWouldRemove(stackID: stackID, itemID: old.id), "The pin still holds the old item")
        _ = try state.setPinned(old.id, false, now: Date()); model.state = state
        XCTAssertTrue(model.stackRemovalWouldRemove(stackID: stackID, itemID: old.id))
        XCTAssertEqual(model.itemsRemovedByDeletingStack(stackID), 1)
        _ = try state.setPinned(old.id, true, now: Date()); _ = state.deleteStack(stackID, now: Date()); model.state = state
        XCTAssertTrue(model.unpinWouldRemove(old.id))
        _ = try state.setPinned(recent.id, false, now: Date()); model.state = state
        XCTAssertEqual(model.itemsRemovedByRetention(.sevenDays), 0)
        XCTAssertEqual(model.itemsRemovedByRetention(.ramOnly), 1, "RAM-only clears unsaved recent items")
        XCTAssertEqual(model.state.items.count, 2, "Previews never change the published state")
        await model.shutdown()
    }

    @MainActor func testSkippedCopyReasonsAreReportedOnlyWhileCapturing() async throws {
        let (model, _, _) = try await controlledModel()
        let initial = model.status
        model.captureSkipped(.oversized)
        XCTAssertEqual(model.status, initial, "Nothing is reported while capture is off")
        model.enableCapture(); try await settle { model.captureState == .active }
        model.captureSkipped(.marker)
        XCTAssertFalse(model.status.hasPrefix("Last copy wasn't saved"), "Concealed and transient copies stay silent")
        model.captureSkipped(.oversized)
        XCTAssertEqual(model.status, "Last copy wasn't saved: together, its formats exceed Winnel's per-copy limit (\(WinnelStyle.captureLimitLabel(model.state.settings.captureByteLimit)) of data).")
        model.captureSkipped(.unsupported)
        XCTAssertTrue(model.status.hasPrefix("Last copy wasn't saved: Winnel keeps one"))
        model.captureSkipped(.invalidImage)
        XCTAssertEqual(model.status, "Last copy wasn't saved: the image is unreadable, has several frames, or is larger than \(8192.formatted()) pixels per side or 32 megapixels.")
        await model.shutdown()
    }

    @MainActor func testReturnCopiesUntilDirectPasteIsOptedInAndConfigured() async throws {
        let (model, _, _) = try await controlledModel()
        // Default: directPasteEnabled is false, mode is strictAllowlist, allowlist & rules are empty.
        XCTAssertFalse(model.state.settings.directPasteEnabled)
        XCTAssertEqual(model.state.settings.defaultAction, .copy)
        XCTAssertEqual(model.state.settings.effectiveDirectPasteMode, .strictAllowlist)
        model.updateSettings { $0.defaultAction = .paste }
        await model.waitForSettingsWrite()
        XCTAssertFalse(model.directPasteAvailable)
        XCTAssertEqual(model.effectiveDefaultAction, .copy)

        // Enabling directPasteEnabled without any allowlist/rule in strictAllowlist stays unavailable.
        model.updateSettings { $0.directPasteEnabled = true }
        await model.waitForSettingsWrite()
        XCTAssertFalse(model.directPasteAvailable)
        XCTAssertEqual(model.effectiveDefaultAction, .copy)

        // Adding hard-denied terminals/password managers/Winnel is rejected.
        XCTAssertFalse(model.addDirectPasteAllowlistBundle("com.apple.Terminal"))
        XCTAssertFalse(model.addDirectPasteAllowlistBundle("com.apple.Passwords"))
        XCTAssertFalse(model.addDirectPasteAllowlistBundle("org.madeordinary.winnel"))
        XCTAssertFalse(model.directPasteAvailable)

        // Adding a verified compatibility rule enables Direct Paste.
        model.targetService.compatibilityRules = [.init(bundleIdentifier: "synthetic.editor", role: "AXTextArea", testedAppVersion: "1", testedAppBuild: "1")]
        XCTAssertTrue(model.directPasteAvailable)
        XCTAssertEqual(model.effectiveDefaultAction, .paste)

        // Removing compatibility rule and adding a user Tier 2 allowlist entry enables Direct Paste,
        // while moving it to directPasteDenylist removes it without altering capture exclusions.
        model.targetService.compatibilityRules = []
        XCTAssertFalse(model.directPasteAvailable)
        XCTAssertTrue(model.addDirectPasteAllowlistBundle("com.apple.TextEdit"))
        await model.waitForSettingsWrite()
        XCTAssertTrue(model.directPasteAvailable)
        XCTAssertTrue(model.state.settings.excludedBundleIdentifiers.isEmpty)
        XCTAssertTrue(model.addDirectPasteDenylistBundle("com.apple.TextEdit"))
        await model.waitForSettingsWrite()
        XCTAssertFalse(model.directPasteAvailable)
        XCTAssertTrue(model.state.settings.effectiveDirectPasteDenylist.contains("com.apple.TextEdit"))
        XCTAssertTrue(model.state.settings.excludedBundleIdentifiers.isEmpty, "Direct Paste denylist must stay separate from Capture exclusions")

        // Opting into Tier 1 Safe Targets enables Direct Paste even with empty allowlist.
        model.updateSettings { $0.directPasteMode = .safeTargets }
        await model.waitForSettingsWrite()
        XCTAssertTrue(model.directPasteAvailable)
        XCTAssertEqual(model.effectiveDefaultAction, .paste)
        await model.shutdown()
    }

    @MainActor func testImageItemsAreNamedByFormatAndSize() async throws {
        let (model, repo, _) = try await controlledModel()
        let image = try await addImageSelection(model, repo: repo)
        XCTAssertEqual(image.textPreview, "PNG image · 640 × 320")
        let invalidPayload = ClipPayload(representations: [.init(type: "public.png", data: Data("synthetic invalid image".utf8))])
        let snapshot = try await repo.ingest(invalidPayload, source: .init(), now: Date(), sessionIDs: [])
        XCTAssertEqual(snapshot.state.items.first { $0.fingerprint == invalidPayload.fingerprint }?.textPreview, "PNG image")
        await model.shutdown()
    }
}

extension AppModelTests {
    @MainActor func testLockRevokesPendingAutoSelectionSoUnlockLoadsNothing() async throws {
        let (model, _, _) = try await controlledModel()
        model.selectedIDs = []; model.selectionOrder = []
        model.searchQuery = "synthetic"
        // Lock before the payload search can publish its results.
        model.handleLifecycleSuspension(screenLocked: true)
        model.handleScreenUnlocked()
        try await settle { !model.visibleItems.isEmpty }
        await model.waitForContentOperations()
        XCTAssertTrue(model.selectedIDs.isEmpty, "Unlock must not complete a selection requested before the lock")
        XCTAssertNil(model.previewPayload)
        await model.shutdown()
    }

    @MainActor func testUserResumeEndsMissedSuspensionWhileCaptureIsOff() async throws {
        let (model, _, item) = try await controlledModel()
        model.handleLifecycleSuspension()
        model.screenLockProbe = { true }
        model.resumeAfterWake()
        XCTAssertTrue(model.isLifecycleSuspended)
        model.endSuspensionFromUser()
        XCTAssertFalse(model.isLifecycleSuspended)
        try await settle { model.captureState == .disabled }
        XCTAssertFalse(model.state.settings.captureEnabled, "Ending a suspension never turns capture on")
        model.selectedIDs = [item.id]; model.selectionOrder = [item.id]
        model.loadPreview(item.id); await model.waitForContentOperations()
        XCTAssertEqual(model.previewPayload?.plainText, "synthetic protected content")
        await model.shutdown()
    }

    @MainActor func testRAMOnlyRemovalPreviewIncludesTheMemoryBudgetTrim() async throws {
        let (model, _, _) = try await controlledModel()
        var state = model.state
        state.settings.retention = .ramOnly
        let now = Date()
        let old = ClipboardItem(copiedAt: now.addingTimeInterval(-600), kind: .image, textPreview: "PNG image", payloadByteCount: 10 * 1024 * 1024, fingerprint: "synthetic-old-pinned", isPinned: true)
        let filler = ClipboardItem(copiedAt: now, kind: .text, textPreview: "synthetic filler", payloadByteCount: 60 * 1024 * 1024, fingerprint: "synthetic-filler")
        state.items = [old, filler]
        model.state = state
        XCTAssertTrue(model.unpinWouldRemove(old.id), "Unpinning would push RAM-only history over its memory budget")
        await model.shutdown()
    }

    @MainActor func testMonitorSkipReachesTheStatusThroughTheRealCallback() async throws {
        let (model, _, _) = try await controlledModel()
        model.enableCapture(); try await settle { model.captureState == .active }
        let board = model.pasteboardService.pasteboard
        board.clearContents(); XCTAssertTrue(board.writeObjects(["synthetic first" as NSString, "synthetic second" as NSString]))
        model.monitor.poll(); model.monitor.poll()
        try await settle { model.status.hasPrefix("Last copy wasn't saved: Winnel keeps one") }
        await model.shutdown()
    }
}

extension AppModelTests {
    @MainActor func testEndingAMissedSuspensionKeepsTheUsersPause() async throws {
        let (model, _, _) = try await controlledModel()
        model.enableCapture(); try await settle { model.captureState == .active }
        model.pause(until: nil); try await settle { model.state.settings.capturePaused == true }
        model.handleLifecycleSuspension(screenLocked: true)
        XCTAssertEqual(model.captureState, .suspended)
        model.endSuspensionFromUser()
        XCTAssertFalse(model.isLifecycleSuspended)
        try await settle { model.captureState == .paused }
        XCTAssertEqual(model.state.settings.capturePaused, true, "Ending the suspension must not cancel the user's pause")
        await model.shutdown()
    }

    @MainActor func testPreviewTargetIsReleasedWhenALoadIsRefusedOrDiscarded() async throws {
        let gate = OperationBarrier()
        let (model, _, item) = try await controlledModel(payloadGate: gate)
        // A load whose selection is cleared before it publishes releases its target.
        await gate.arm(); model.loadPreview(item.id); await gate.waitUntilEntered()
        XCTAssertEqual(model.previewTargetID, item.id)
        model.selectedIDs = []
        await gate.release(); await model.waitForContentOperations()
        XCTAssertNil(model.previewPayload)
        XCTAssertNil(model.previewTargetID, "Reselecting the item must be able to load it again")
        model.selectedIDs = [item.id]; model.selectionOrder = [item.id]
        model.loadPreview(item.id); await model.waitForContentOperations()
        XCTAssertEqual(model.previewPayload?.plainText, "synthetic protected content")
        XCTAssertEqual(model.previewTargetID, item.id)
        // A load refused during a suspension never claims the target.
        model.handleLifecycleSuspension()
        model.loadPreview(item.id)
        XCTAssertNil(model.previewTargetID)
        await model.shutdown()
    }
}

extension AppModelTests {
    @MainActor func testPlainTextCopyUsesCompleteStoredTextAndLeavesRichOriginalUnchanged() async throws {
        let text = String(repeating: "Synthetic café 🐈 % text\n", count: 5_000)
        let rich = Data("{\\rtf1 synthetic}".utf8)
        let original = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(text.utf8)), .init(type: "public.rtf", data: rich)])
        let (model, repo, item) = try await controlledModel(payload: original)
        defer { model.pasteboardService.pasteboard.releaseGlobally() }
        var dismissed = 0; model.onDismissPalette = { dismissed += 1 }
        model.copySelected(asPlainText: true); await model.waitForContentOperations()
        XCTAssertEqual(model.pasteboardService.pasteboard.string(forType: .string), text)
        XCTAssertNil(model.pasteboardService.pasteboard.data(forType: .rtf))
        XCTAssertNotNil(model.pasteboardService.pasteboard.data(forType: PasteboardService.ownMarker))
        XCTAssertEqual(model.status, "Copied as plain text.")
        XCTAssertEqual(dismissed, 1)
        let stored = try await repo.payload(item.id)
        XCTAssertEqual(stored, original)
        XCTAssertEqual(model.state.items.first?.copiedAt, item.copiedAt)
        model.copySelected(); await model.waitForContentOperations()
        XCTAssertEqual(model.pasteboardService.pasteboard.data(forType: .rtf), rich)
        await model.shutdown()
    }
    @MainActor func testPlainTextCopyPreservesURLBytesAndDoesNotAdvanceQueue() async throws {
        let text = "https://example.invalid/path?q=100%25#synthetic"
        let (model, repo, item) = try await controlledModel(payload: .init(representations: [.init(type: "public.url", data: Data(text.utf8))]))
        let payload = try await repo.payload(item.id)
        model.queue = .init(entries: [.init(item: item, payload: payload)], now: Date())
        model.copySelected(asPlainText: true); await model.waitForContentOperations()
        XCTAssertEqual(model.pasteboardService.pasteboard.string(forType: .string), text)
        XCTAssertNil(model.pasteboardService.pasteboard.data(forType: .URL))
        XCTAssertEqual(model.queue?.position, 0)
        await model.shutdown()
    }
    @MainActor func testPlainTextCopyRejectsUnsupportedAndMultipleSelectionWithoutWriting() async throws {
        let (model, _, item) = try await controlledModel()
        let before = model.pasteboardService.changeCount
        for kind: ClipKind in [.image, .files] {
            model.state.items[0].kind = kind
            XCTAssertFalse(model.canCopyPlainText)
            model.copySelected(asPlainText: true); await model.waitForContentOperations()
            XCTAssertEqual(model.pasteboardService.changeCount, before)
        }
        model.state.items[0].kind = .text
        var second = item; second.id = UUID(); model.state.items.append(second)
        model.selectedIDs = [item.id, second.id]
        model.copySelected(asPlainText: true); model.copySelected(); await model.waitForContentOperations()
        XCTAssertEqual(model.pasteboardService.changeCount, before)
        await model.shutdown()
    }
    @MainActor func testPendingPlainTextCopyIsRevokedBySelectionRoundTripDismissalAndLock() async throws {
        for reason in 0..<3 {
            let gate = OperationBarrier(), (model, _, item) = try await controlledModel(payloadGate: gate)
            let before = model.pasteboardService.changeCount
            await gate.arm(); model.copySelected(asPlainText: true); await gate.waitUntilEntered()
            switch reason {
            case 0: model.selectedIDs = []; model.selectedIDs = [item.id]
            case 1: model.cancelPendingClipboardAction()
            default: model.handleLifecycleSuspension()
            }
            await gate.release(); await model.waitForContentOperations()
            XCTAssertEqual(model.pasteboardService.changeCount, before)
            await model.shutdown()
        }
    }
}

extension AppModelTests {
    @MainActor func testTimedPauseBoundaryResumesWithoutImportingCopiesMadeDuringPause() async throws {
        let (model, _, _) = try await controlledModel()
        model.enableCapture(); try await settle { model.captureState == .active }
        let deadline = Date().addingTimeInterval(3600)
        model.pause(until: deadline); try await settle { model.settings.pauseUntil == deadline }
        let board = model.pasteboardService.pasteboard
        board.clearContents(); board.setString("synthetic copy during pause", forType: .string)
        model.expireTimedPause(now: deadline.addingTimeInterval(-1))
        XCTAssertEqual(model.captureState, .paused)
        model.expireTimedPause(now: deadline)
        try await settle { model.captureState == .active && model.settings.pauseUntil == nil }
        model.monitor.poll(); model.monitor.poll()
        // Keep the paused copy on the board until any read and capture it started have settled.
        await model.monitor.waitForPendingRead(); await model.waitForCapture()
        XCTAssertFalse(model.state.items.contains { $0.textPreview == "synthetic copy during pause" })
        board.clearContents(); board.setString("synthetic copy after resume", forType: .string)
        model.monitor.poll(); model.monitor.poll()
        try await settle { model.state.items.contains { $0.textPreview == "synthetic copy after resume" } }
        await model.shutdown()
    }
    @MainActor func testShortcutRegistrationFailureDoesNotSaveDraftAndSuccessSurvivesReopen() async throws {
        let (model, repo, _) = try await controlledModel()
        let custom = ShortcutSpec(keyCode: 40, modifiers: UInt32(cmdKey | controlKey))
        model.onApplyShortcuts = { _, _ in false }
        XCTAssertFalse(model.applyShortcuts(palette: custom, next: .next))
        XCTAssertEqual(model.settings.paletteShortcutKeyCode, ShortcutSpec.palette.keyCode)
        model.onApplyShortcuts = { _, _ in true }
        XCTAssertTrue(model.applyShortcuts(palette: custom, next: .next))
        try await settle { model.settings.paletteShortcutKeyCode == custom.keyCode }
        await model.waitForSettingsWrite()
        let saved = try await repo.load(now: Date())
        XCTAssertEqual(saved.state.settings.paletteShortcutKeyCode, custom.keyCode)
        XCTAssertEqual(saved.state.settings.paletteShortcutModifiers, custom.modifiers)
        await model.shutdown()
    }
    @MainActor func testNextOnlyShortcutEditPreservesSavedLegacyOpenAndGatesLockedEdits() async throws {
        let (model, repo, _) = try await controlledModel()
        // Seed legacy ⇧⌘Space Open in repository settings.
        _ = try await repo.mutate {
            $0.settings.paletteShortcutKeyCode = ShortcutSpec.legacyPalette.keyCode
            $0.settings.paletteShortcutModifiers = ShortcutSpec.legacyPalette.modifiers
            $0.settings.nextShortcutKeyCode = 45
            $0.settings.nextShortcutModifiers = UInt32(cmdKey | shiftKey)
        }
        model.state = try await repo.load(now: Date()).state
        let newNext = ShortcutSpec(keyCode: 37, modifiers: UInt32(controlKey | cmdKey))
        model.onApplyNextShortcut = { $0 == newNext }
        XCTAssertTrue(model.applyNextShortcut(newNext))
        await model.waitForSettingsWrite()
        let saved = try await repo.load(now: Date())
        XCTAssertEqual(saved.state.settings.paletteShortcutKeyCode, ShortcutSpec.legacyPalette.keyCode)
        XCTAssertEqual(saved.state.settings.paletteShortcutModifiers, ShortcutSpec.legacyPalette.modifiers)
        XCTAssertEqual(saved.state.settings.nextShortcutKeyCode, newNext.keyCode)
        XCTAssertEqual(saved.state.settings.nextShortcutModifiers, newNext.modifiers)

        // Recoverable storage failures (e.g. storage limit) keep editsLocked false for freeing space,
        // while shortcutEditsAllowed disables shortcut controls to match applyOpenShortcut's rejection.
        var called = false
        model.onApplyOpenShortcut = { _ in called = true; return true }
        model.simulateFailure(VaultError.storageLimit)
        XCTAssertFalse(model.editsLocked)
        XCTAssertFalse(model.shortcutEditsAllowed)
        XCTAssertFalse(model.applyOpenShortcut(.controlCommandV))
        XCTAssertFalse(called)

        // When storage is unreadable (editsLocked), shortcut callbacks are also never invoked.
        model.simulateFailure(VaultError.keyUnavailable)
        XCTAssertTrue(model.editsLocked)
        XCTAssertFalse(model.shortcutEditsAllowed)
        XCTAssertFalse(model.applyOpenShortcut(.controlCommandV))
        XCTAssertFalse(called)
        await model.shutdown()
    }
    @MainActor func testShortcutModifierChangeMergesKeyCodeAndModifiersAtomically() async throws {
        // Direct regression for scalar-by-scalar merge corruption:
        // Repository still holds (9, ⌃⌘); optimistic baseline held (40, ⌃⌘) from an earlier unsaved edit;
        // requested changes only modifiers to (40, ⌥⌘). Atomic merge must write BOTH 40 and ⌥⌘.
        var current = Settings()
        current.paletteShortcutKeyCode = 9
        current.paletteShortcutModifiers = UInt32(controlKey | cmdKey)
        var baseline = current
        baseline.paletteShortcutKeyCode = 40
        baseline.paletteShortcutModifiers = UInt32(controlKey | cmdKey)
        var requested = baseline
        requested.paletteShortcutModifiers = UInt32(optionKey | cmdKey)
        let merged = AppModel.mergeSettings(requested: requested, baseline: baseline, current: current)
        XCTAssertEqual(merged.paletteShortcutKeyCode, 40)
        XCTAssertEqual(merged.paletteShortcutModifiers, UInt32(optionKey | cmdKey))

        // End-to-end queued writes also preserve the full latest shortcut pair.
        let gate = OperationBarrier()
        let (model, repo, _) = try await controlledModel(mutationGate: gate)
        model.onApplyOpenShortcut = { _ in true }
        await gate.arm()
        let first = ShortcutSpec(keyCode: 40, modifiers: UInt32(controlKey | cmdKey))
        let second = ShortcutSpec(keyCode: 40, modifiers: UInt32(optionKey | cmdKey))
        XCTAssertTrue(model.applyOpenShortcut(first))
        await gate.waitUntilEntered()
        XCTAssertTrue(model.applyOpenShortcut(second))
        await gate.release()
        await model.waitForSettingsWrite()
        let saved = try await repo.load(now: Date())
        XCTAssertEqual(saved.state.settings.paletteShortcutKeyCode, second.keyCode)
        XCTAssertEqual(saved.state.settings.paletteShortcutModifiers, second.modifiers)
        await model.shutdown()
    }
    @MainActor func testFailedShortcutPersistenceRevokesProvisionalRegistryAndReconcilesOnRetry() async throws {
        @MainActor final class RegistryProbeBackend: HotKeyBackend {
            var registered: [UInt32: ShortcutSpec] = [:]
            var systemSnapshot: SystemHotKeySnapshot = .available([])
            func register(_ shortcut: ShortcutSpec, id: UInt32) -> HotKeyRegistrationResult {
                guard !registered.values.contains(shortcut) else { return .alreadyRegistered }
                registered[id] = shortcut
                return .registered
            }
            func unregister(id: UInt32) { registered.removeValue(forKey: id) }
            func systemHotKeys() -> SystemHotKeySnapshot { systemSnapshot }
        }
        actor ToggleKeys: VaultKeyProvider {
            private let bytes = Data(repeating: 0x42, count: 32)
            private var available = true
            func key(createIfMissing: Bool) -> Data? { available ? bytes : nil }
            func setAvailable(_ value: Bool) { available = value }
        }
        final class CommitFaultBox: @unchecked Sendable {
            private let lock = NSLock()
            private var stage: VaultCommitStage?
            func set(_ next: VaultCommitStage?) { lock.lock(); stage = next; lock.unlock() }
            func check(_ current: VaultCommitStage) throws {
                lock.lock(); let target = stage; lock.unlock()
                if target == current { throw VaultError.ioFailure }
            }
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("winnel-shortcut-fail-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let keys = ToggleKeys()
        let faults = CommitFaultBox()
        let repo = try LibraryRepository(directory: url, provider: keys, vaultFailureInjector: { try faults.check($0) })
        let committed = ShortcutSpec(keyCode: 40, modifiers: UInt32(controlKey | cmdKey))
        let initial = try await repo.load(now: Date())
        let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.shortcut-fail." + UUID().uuidString)))
        model.state = initial.state
        let backend = RegistryProbeBackend()
        let registry = ShortcutRegistry(backend: backend)
        model.onApplyOpenShortcut = { spec in registry.configureOpen(spec, savedNext: model.savedNextShortcut) }
        model.onSettingsChanged = { settings in
            guard model.libraryReady else { return }
            let open = ShortcutSpec(keyCode: settings.paletteShortcutKeyCode, modifiers: settings.paletteShortcutModifiers)
            let next = ShortcutSpec(keyCode: settings.nextShortcutKeyCode, modifiers: settings.nextShortcutModifiers)
            _ = registry.restore(palette: open, next: next)
        }
        model.onSettingsRollback = { settings in
            guard model.libraryReady else {
                registry.unregister()
                return
            }
            let open = ShortcutSpec(keyCode: settings.paletteShortcutKeyCode, modifiers: settings.paletteShortcutModifiers)
            let next = ShortcutSpec(keyCode: settings.nextShortcutKeyCode, modifiers: settings.nextShortcutModifiers)
            _ = registry.restore(palette: open, next: next, revokeProvisionalOnFailure: true)
        }

        // Persist committed Open through AppModel so lastCommittedSettings matches disk.
        XCTAssertTrue(model.applyOpenShortcut(committed))
        await model.waitForSettingsWrite()
        XCTAssertEqual(registry.activePalette, committed)

        // Now macOS claims committed Open, leaving Open unregistered before the user tries a replacement.
        backend.systemSnapshot = .available([committed])
        XCTAssertFalse(registry.restore(palette: committed, next: .next))
        XCTAssertNil(registry.activePalette)

        // Withhold key so saving a working replacement fails; rollback must revoke the provisional binding.
        await keys.setAvailable(false)
        XCTAssertTrue(model.applyOpenShortcut(.controlCommandV))
        XCTAssertEqual(registry.activePalette, .controlCommandV)
        await model.waitForSettingsWrite()
        XCTAssertEqual(model.recoveryKind, .unreadable)
        XCTAssertTrue(model.editsLocked)
        XCTAssertEqual(model.settings.paletteShortcutKeyCode, committed.keyCode)
        XCTAssertNil(registry.activePalette, "Provisional unsaved binding must not survive a failed save")
        XCTAssertTrue(backend.registered.isEmpty)

        // Release macOS conflict and key, then retry: committed binding restores cleanly.
        backend.systemSnapshot = .available([])
        await keys.setAvailable(true)
        model.retryStorage()
        try await settle { model.recoveryMessage == nil && registry.activePalette == committed }
        XCTAssertFalse(model.editsLocked)
        XCTAssertEqual(registry.activePalette, committed)

        // Losing the key while running (with committed Open still free and an active search) must mark
        // libraryReady false BEFORE rollback so Open is unregistered; a clean retry must restore both
        // Open and the retained search results without requiring the query to change.
        let searchablePayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("alpha searchable clip".utf8))])
        let ingested = try await repo.ingest(searchablePayload, source: .init(), now: Date(), sessionIDs: [])
        model.state = ingested.state
        model.searchQuery = "alpha"
        try await settle { model.visibleItems.count == 1 }

        await keys.setAvailable(false)
        model.createStack(name: "Triggers key loss")
        try await settle { model.recoveryKind == .unreadable }
        XCTAssertFalse(model.libraryReady)
        XCTAssertNil(registry.activePalette, "Open shortcut must be unregistered when a running library becomes unreadable")
        XCTAssertTrue(backend.registered.isEmpty)
        XCTAssertTrue(model.visibleItems.isEmpty)

        await keys.setAvailable(true)
        model.retryStorage()
        try await settle { model.recoveryMessage == nil && registry.activePalette == committed && model.visibleItems.count == 1 }
        XCTAssertTrue(model.libraryReady)
        XCTAssertEqual(registry.activePalette, committed)

        // Retry after runtime key loss when load() succeeds with a cleanup warning: library must still
        // unlock (libraryReady = true, editsLocked = false), restore Open, and keep retained search results.
        faults.set(.beforeGarbageCollection)
        model.createStack(name: "Leaves cleanup pending")
        try await settle { model.recoveryKind == .cleanupFailed }
        await keys.setAvailable(false)
        model.createStack(name: "Triggers second key loss")
        try await settle { model.recoveryKind == .unreadable }
        XCTAssertFalse(model.libraryReady)
        XCTAssertNil(registry.activePalette)

        await keys.setAvailable(true)
        model.retryStorage()
        try await settle { model.recoveryKind == .cleanupFailed && model.libraryReady && registry.activePalette == committed && model.visibleItems.count == 1 }
        XCTAssertFalse(model.editsLocked, "Readable cleanup-warning retry must not leave the library locked")
        XCTAssertEqual(registry.activePalette, committed)
        faults.set(nil)
        model.retryStorage()
        try await settle { model.recoveryMessage == nil && model.visibleItems.count == 1 }

        registry.shutdown()
        await model.shutdown()
    }
    @MainActor func testOnboardingFinishPreservesCaptureDisabledAfterSettingsRoundTrip() async throws {
        let gate = OperationBarrier()
        let (model, repo, _) = try await controlledModel(mutationGate: gate)
        _ = try await repo.mutate { $0.settings.onboardingComplete = false; $0.settings.captureEnabled = false }
        model.state = try await repo.load(now: Date()).state
        // User turns capture on in Step 2.
        model.enableCapture()
        try await settle { model.state.settings.captureEnabled }

        // User turns capture off in Settings, and clicks Get Started while disableCapture's write is still in flight.
        await gate.arm()
        model.disableCapture()
        await gate.waitUntilEntered()
        XCTAssertTrue(model.state.settings.captureEnabled, "Precondition: disable write has not finished yet")
        model.finishOnboarding(capture: nil, directPaste: false, launchAtLogin: false, updates: false)
        await gate.release()

        try await settle { model.state.settings.onboardingComplete }
        XCTAssertFalse(model.state.settings.captureEnabled)
        XCTAssertEqual(model.captureState, .disabled)
        let saved = try await repo.load(now: Date())
        XCTAssertFalse(saved.state.settings.captureEnabled)
        await model.shutdown()
    }
    @MainActor func testDuplicateMergedShortcutPairIsRejectedInsideRepositoryTransactionAndRolledBack() async throws {
        // Simulate a failed Open change leaving repository at default ⌥⌘V while optimistic state moved Open to ⌃⌘V,
        // followed by assigning Next = ⌥⌘V: repository transaction must reject persisting duplicate (⌥⌘V, ⌥⌘V)
        // as shortcut validation without canceling an active queue, pausing capture, or entering storage recovery.
        let (model, repo, item) = try await controlledModel()
        _ = try await repo.mutate { $0.settings.captureEnabled = true; $0.settings.capturePaused = false }
        model.state = try await repo.load(now: Date()).state
        model.enableCapture()
        try await settle { model.captureState == .active }
        let payload = try await repo.payload(item.id)
        model.queue = .init(entries: [.init(item: item, payload: payload)], now: Date())
        var rolledBack: Settings?
        model.onSettingsRollback = { rolledBack = $0 }
        model.onApplyNextShortcut = { _ in true }

        // Force optimistic state's Open to ⌃⌘V without writing to repository (mimicking a failed Open write).
        model.state.settings.paletteShortcutKeyCode = ShortcutSpec.controlCommandV.keyCode
        model.state.settings.paletteShortcutModifiers = ShortcutSpec.controlCommandV.modifiers

        // Assigning Next = ⌥⌘V passes UI comparison against optimistic Open (⌃⌘V),
        // but merges against repository's committed Open (⌥⌘V) and must be rejected inside the transaction.
        XCTAssertTrue(model.applyNextShortcut(.palette))
        await model.waitForSettingsWrite()

        XCTAssertNotNil(rolledBack)
        XCTAssertNil(model.recoveryMessage)
        XCTAssertNil(model.recoveryKind)
        XCTAssertNotNil(model.queue, "Shortcut validation conflict must not cancel an active queue")
        XCTAssertEqual(model.captureState, .active, "Shortcut validation conflict must not pause active capture")
        XCTAssertNotNil(model.shortcutValidationMessage)
        XCTAssertEqual(model.status, model.shortcutValidationMessage)
        let persistedAfterConflict = try await repo.load(now: Date()).state.settings
        XCTAssertEqual(persistedAfterConflict.paletteShortcutKeyCode, ShortcutSpec.palette.keyCode)
        XCTAssertEqual(persistedAfterConflict.paletteShortcutModifiers, ShortcutSpec.palette.modifiers)
        XCTAssertEqual(persistedAfterConflict.nextShortcutKeyCode, ShortcutSpec.next.keyCode)
        XCTAssertEqual(persistedAfterConflict.nextShortcutModifiers, ShortcutSpec.next.modifiers)
        // A subsequent valid shortcut edit clears both the validation message and matching footer status.
        let validNext = ShortcutSpec(keyCode: 40, modifiers: UInt32(controlKey | cmdKey))
        XCTAssertTrue(model.applyNextShortcut(validNext))
        await model.waitForSettingsWrite()
        XCTAssertNil(model.shortcutValidationMessage)
        XCTAssertTrue(model.status.isEmpty)
        let persisted = try await repo.load(now: Date()).state.settings
        XCTAssertEqual(persisted.paletteShortcutKeyCode, ShortcutSpec.palette.keyCode)
        XCTAssertEqual(persisted.paletteShortcutModifiers, ShortcutSpec.palette.modifiers)
        XCTAssertEqual(persisted.nextShortcutKeyCode, validNext.keyCode)
        XCTAssertEqual(persisted.nextShortcutModifiers, validNext.modifiers)
        await model.shutdown()
    }
    @MainActor func testShortcutOnlySaveKeepsCaptureActiveAndCapturesCopiesMadeDuringWrite() async throws {
        let gate = OperationBarrier()
        let (model, repo, _) = try await controlledModel(mutationGate: gate)
        _ = try await repo.mutate { $0.settings.captureEnabled = true; $0.settings.capturePaused = false }
        model.state = try await repo.load(now: Date()).state
        model.enableCapture()
        try await settle { model.captureState == .active }
        model.onApplyOpenShortcut = { _ in true }
        let board = model.pasteboardService.pasteboard
        model.monitor.poll()

        // Hold a shortcut-only write in repository.mutate and make a clipboard copy before it finishes.
        await gate.arm()
        XCTAssertTrue(model.applyOpenShortcut(.controlCommandV))
        await gate.waitUntilEntered()
        XCTAssertEqual(model.captureState, .active, "Shortcut-only save must not pause capture")
        board.clearContents()
        board.setString("copied during shortcut save", forType: .string)
        model.monitor.poll()
        await gate.release()
        await model.waitForSettingsWrite()
        model.monitor.poll()
        await model.waitForCapture()
        try await settle { model.state.items.contains(where: { $0.textPreview == "copied during shortcut save" }) }

        // UI-only settings edits keep capture active without pausing.
        await gate.arm()
        model.updateSettings { $0.openPaletteAtPointer = true }
        await gate.waitUntilEntered()
        XCTAssertEqual(model.captureState, .active, "UI-only settings save must not pause capture")
        await gate.release()
        await model.waitForSettingsWrite()
        XCTAssertEqual(model.captureState, .active)

        // If a capture-affecting settings edit paused capture and a shortcut-only edit supersedes it, capture still resumes.
        await gate.arm()
        model.updateSettings { $0.retention = .sevenDays }
        await gate.waitUntilEntered()
        XCTAssertEqual(model.captureState, .paused)
        XCTAssertTrue(model.applyOpenShortcut(.palette))
        await gate.release()
        await model.waitForSettingsWrite()
        XCTAssertEqual(model.captureState, .active)

        await model.shutdown()
    }
    @MainActor func testEraseLibraryDoesNotEnableUpdateChecksBeforeConsentCommits() async throws {
        let gate = OperationBarrier()
        let (model, _, _) = try await controlledModel(mutationGate: gate)
        var updatePrefs: [Bool] = []
        model.onUpdatePreference = { updatePrefs.append($0) }

        await gate.arm()
        model.deleteAllData()
        await gate.waitUntilEntered()
        // Optimistically toggle update checks while Erase Library's final write is still in flight.
        model.updateSettings { $0.updateChecksEnabled = true }
        await gate.release()
        try await settle { updatePrefs.count >= 2 }
        await model.waitForSettingsWrite()

        XCTAssertEqual(updatePrefs.first, false, "Erase Library must report committed consent (false), never an uncommitted pending toggle")
        XCTAssertEqual(updatePrefs.last, true)
        await model.shutdown()
    }
    @MainActor func testReselectingOpenAndLegacyNextReclaimAttemptRegistrationOnlyOnce() async throws {
        @MainActor final class CountingHotKeyBackend: HotKeyBackend {
            var registered: [UInt32: ShortcutSpec] = [:]
            var reject: Set<ShortcutSpec> = []
            var snapshot: SystemHotKeySnapshot = .available([])
            var attempts: [ShortcutSpec] = []
            func register(_ shortcut: ShortcutSpec, id: UInt32) -> HotKeyRegistrationResult {
                attempts.append(shortcut)
                guard !reject.contains(shortcut), !registered.values.contains(shortcut) else { return .alreadyRegistered }
                registered[id] = shortcut
                return .registered
            }
            func unregister(id: UInt32) { registered.removeValue(forKey: id) }
            func systemHotKeys() -> SystemHotKeySnapshot { snapshot }
        }
        let gate = OperationBarrier()
        let (model, repo, _) = try await controlledModel(mutationGate: gate)
        let backend = CountingHotKeyBackend()
        let registry = ShortcutRegistry(backend: backend)
        var refreshCount = 0
        var reconcileCount = 0
        var lastRevokeFlag: Bool?
        let reconcile: (Bool) -> Void = { revoke in
            reconcileCount += 1
            lastRevokeFlag = revoke
            _ = registry.restore(palette: model.savedPaletteShortcut, next: model.savedNextShortcut, nextEnabled: false, revokeProvisionalOnFailure: revoke)
        }
        model.onRefreshSystemHotKeys = { refreshCount += 1; reconcile(false) }
        model.onApplyOpenShortcut = { spec in registry.configureOpen(spec, savedNext: model.savedNextShortcut) }
        model.onApplyNextShortcut = { spec in registry.configureNext(spec, savedOpen: model.savedPaletteShortcut) }
        model.onSettingsChanged = { _ in
            AppDelegate.handleSettingsChange(model: model, reconcileShortcuts: reconcile, refreshHUD: {})
        }

        // Case 1: macOS releases ⌥⌘V while Carbon still rejects it; Open action attempts registration once without extra refresh.
        // Recording a Carbon registration error in model.status must also be cleared by a subsequent successful shortcut edit.
        model.onApplyOpenShortcut = { spec in
            let applied = registry.configureOpen(spec, savedNext: model.savedNextShortcut)
            if registry.nextIssue == nil { model.clearShortcutStatusIfMatching(action: .next) }
            if let error = registry.error { model.recordShortcutStatus(error, action: registry.errorAction) }
            return applied
        }
        backend.snapshot = .available([.palette])
        XCTAssertFalse(registry.restore(palette: .palette, next: .next))
        XCTAssertEqual(registry.paletteIssue, .usedBySystem)
        backend.snapshot = .available([])
        backend.reject = [.palette]
        let beforeOpen = backend.attempts.count
        XCTAssertFalse(model.applyOpenShortcut(.palette))
        await model.waitForSettingsWrite()
        XCTAssertEqual(refreshCount, 0)
        XCTAssertEqual(backend.attempts.count, beforeOpen + 1)
        XCTAssertFalse(model.status.isEmpty)
        XCTAssertTrue(model.applyOpenShortcut(.controlCommandV))
        await model.waitForSettingsWrite()
        XCTAssertTrue(model.status.isEmpty, "Successful shortcut edit must clear a matching prior registration error in model.status")
        // Queue Next failure during active legacy Open fallback tags errorAction == .next so queue cancel clears it.
        backend.snapshot = .available([.legacyPalette])
        backend.reject = [.next]
        XCTAssertFalse(registry.restore(palette: .legacyPalette, next: .next, nextEnabled: true))
        XCTAssertEqual(registry.paletteIssue, .fallbackActive(saved: .legacyPalette, active: .palette))
        XCTAssertEqual(registry.errorAction, .next)
        if let error = registry.error { model.recordShortcutStatus(error, action: registry.errorAction) }
        XCTAssertFalse(model.status.isEmpty)
        XCTAssertTrue(registry.setNextEnabled(false))
        model.clearShortcutStatusIfMatching(action: .next)
        XCTAssertTrue(model.status.isEmpty)
        // An Open edit that reclaims a previously macOS-claimed Next clears the matching Next status.
        backend.reject = []
        backend.snapshot = .available([.next])
        XCTAssertFalse(registry.restore(palette: .controlCommandV, next: .next, nextEnabled: true))
        XCTAssertEqual(registry.nextIssue, .usedBySystem)
        if let error = registry.error { model.recordShortcutStatus(error, action: registry.errorAction) }
        XCTAssertFalse(model.status.isEmpty)
        backend.snapshot = .available([])
        XCTAssertTrue(model.applyOpenShortcut(.palette))
        await model.waitForSettingsWrite()
        XCTAssertEqual(registry.activeNext, .next)
        XCTAssertNil(registry.nextIssue)
        XCTAssertTrue(model.status.isEmpty)
        XCTAssertTrue(registry.setNextEnabled(false))
        model.status = "Capture active."
        model.clearShortcutStatusIfMatching(action: .next)
        XCTAssertEqual(model.status, "Capture active.")

        // Case 2: ⌥⌘V active as legacy ⇧⌘Space fallback; macOS releases ⇧⌘Space while another app owns ⇧⌘Space in Carbon.
        // Recording ⌥⌘V for Next via applyNextShortcut + production handleSettingsChange reconciles once (1 attempt for ⇧⌘Space, 1 probe for ⌥⌘V).
        _ = try await repo.mutate {
            $0.settings.paletteShortcutKeyCode = ShortcutSpec.legacyPalette.keyCode
            $0.settings.paletteShortcutModifiers = ShortcutSpec.legacyPalette.modifiers
            $0.settings.nextShortcutKeyCode = ShortcutSpec.next.keyCode
            $0.settings.nextShortcutModifiers = ShortcutSpec.next.modifiers
        }
        model.state = try await repo.load(now: Date()).state
        backend.reject = []
        backend.snapshot = .available([.legacyPalette])
        XCTAssertTrue(registry.restore(palette: .legacyPalette, next: .next))
        XCTAssertEqual(registry.activePalette, .palette)
        XCTAssertEqual(registry.paletteIssue, .fallbackActive(saved: .legacyPalette, active: .palette))

        backend.snapshot = .available([])
        backend.reject = [.legacyPalette]
        backend.attempts.removeAll()
        reconcileCount = 0
        XCTAssertTrue(model.applyNextShortcut(.palette))
        await model.waitForSettingsWrite()
        XCTAssertEqual(refreshCount, 0)
        XCTAssertEqual(reconcileCount, 0)
        XCTAssertEqual(backend.attempts.filter { $0 == .legacyPalette }.count, 1)
        XCTAssertEqual(backend.attempts.filter { $0 == .palette }.count, 1)
        XCTAssertNil(registry.activePalette)
        XCTAssertEqual(registry.paletteIssue, .alreadyRegistered)

        // Subsequent setNextEnabled(false) must not retry ⇧⌘Space while .alreadyRegistered is set.
        let attemptsAfterNext = backend.attempts.count
        XCTAssertTrue(registry.setNextEnabled(false))
        XCTAssertEqual(backend.attempts.count, attemptsAfterNext)

        // Case 3: When macOS claims ⇧⌘Space and saved Next is ⌥⌘V, Open starts unavailable; moving Next to ⌥⌘N
        // immediately activates the newly eligible ⌥⌘V fallback and survives the committed save callback.
        backend.reject = []
        backend.snapshot = .available([.legacyPalette])
        XCTAssertFalse(registry.restore(palette: .legacyPalette, next: .palette))
        XCTAssertNil(registry.activePalette)
        XCTAssertEqual(registry.paletteIssue, .usedBySystem)
        reconcileCount = 0
        XCTAssertTrue(model.applyNextShortcut(.next))
        await model.waitForSettingsWrite()
        XCTAssertEqual(reconcileCount, 0)
        XCTAssertEqual(registry.activePalette, .palette)
        XCTAssertEqual(registry.paletteIssue, .fallbackActive(saved: .legacyPalette, active: .palette))

        // Case 4: An unrelated settings edit superseding a pending shortcut write still triggers ordinary reconciliation.
        reconcileCount = 0
        lastRevokeFlag = nil
        await gate.arm()
        XCTAssertTrue(model.applyOpenShortcut(.controlCommandV))
        await gate.waitUntilEntered()
        model.updateSettings { $0.openPaletteAtPointer = true }
        await gate.release()
        await model.waitForSettingsWrite()
        XCTAssertEqual(reconcileCount, 1, "Unrelated winning settings write must not inherit shortcut-edit restore suppression")
        XCTAssertEqual(lastRevokeFlag, false)

        // Case 5: A superseded Open edit that fails with a non-unreadable error must not remain live after
        // a subsequent Next-only write commits with the repository's older Open shortcut.
        let altNext = ShortcutSpec(keyCode: 40, modifiers: UInt32(controlKey | cmdKey))
        _ = try await repo.mutate {
            $0.settings.paletteShortcutKeyCode = ShortcutSpec.palette.keyCode
            $0.settings.paletteShortcutModifiers = ShortcutSpec.palette.modifiers
            $0.settings.nextShortcutKeyCode = ShortcutSpec.next.keyCode
            $0.settings.nextShortcutModifiers = ShortcutSpec.next.modifiers
        }
        model.state = try await repo.load(now: Date()).state
        backend.reject = []
        backend.snapshot = .available([])
        XCTAssertTrue(registry.restore(palette: .palette, next: .next))
        // Seed disk Next = ⌃⌘V while model still holds ⌥⌘N so the superseded Open = ⌃⌘V write fails with duplicatePair (non-unreadable).
        _ = try await repo.mutate {
            $0.settings.nextShortcutKeyCode = ShortcutSpec.controlCommandV.keyCode
            $0.settings.nextShortcutModifiers = ShortcutSpec.controlCommandV.modifiers
        }
        reconcileCount = 0
        lastRevokeFlag = nil
        await gate.arm()
        XCTAssertTrue(model.applyOpenShortcut(.controlCommandV))
        XCTAssertEqual(registry.activePalette, .controlCommandV)
        await gate.waitUntilEntered()
        // Reject restoring ⌥⌘V as well, proving provisional ⌃⌘V is revoked even if restoring committed Open fails.
        backend.reject = [.palette]
        XCTAssertTrue(model.applyNextShortcut(altNext))
        await gate.release()
        await model.waitForSettingsWrite()
        XCTAssertEqual(reconcileCount, 1, "Committed shortcut mismatch must force reconciliation even for a shortcut-only winning write")
        XCTAssertEqual(lastRevokeFlag, true, "Provisional unsaved Open binding must be revoked if restoring committed Open fails")
        XCTAssertEqual(model.savedPaletteShortcut, .palette)
        XCTAssertEqual(model.savedNextShortcut, altNext)
        XCTAssertNil(registry.activePalette, "Failed superseded provisional Open must not stay registered")
        XCTAssertEqual(registry.paletteIssue, .alreadyRegistered)

        // Case 5b: Same superseded failed Open + succeeding Next-only save, but a newer repository revision
        // reaches apply() first while pendingSettings is still overlaid; clearing pendingSettings must
        // restore authoritative lastCommittedSettings and still detect the mismatch and revoke provisional Open.
        let altNext2 = ShortcutSpec(keyCode: 37, modifiers: UInt32(controlKey | cmdKey))
        _ = try await repo.mutate {
            $0.settings.paletteShortcutKeyCode = ShortcutSpec.palette.keyCode
            $0.settings.paletteShortcutModifiers = ShortcutSpec.palette.modifiers
            $0.settings.nextShortcutKeyCode = ShortcutSpec.next.keyCode
            $0.settings.nextShortcutModifiers = ShortcutSpec.next.modifiers
        }
        model.state = try await repo.load(now: Date()).state
        backend.reject = []
        backend.snapshot = .available([])
        XCTAssertTrue(registry.restore(palette: .palette, next: .next))
        _ = try await repo.mutate {
            $0.settings.nextShortcutKeyCode = ShortcutSpec.controlCommandV.keyCode
            $0.settings.nextShortcutModifiers = ShortcutSpec.controlCommandV.modifiers
        }
        reconcileCount = 0
        lastRevokeFlag = nil
        var sawOverlayAfterNewerRevision = false
        model.beforeSettingsApply = {
            model.beforeSettingsApply = nil
            model.createStack(name: "Newer revision")
            try? await self.settle { model.state.stacks.contains(where: { $0.name == "Newer revision" }) }
            sawOverlayAfterNewerRevision = model.savedPaletteShortcut == .controlCommandV
        }
        await gate.arm()
        XCTAssertTrue(model.applyOpenShortcut(.controlCommandV))
        XCTAssertEqual(registry.activePalette, .controlCommandV)
        await gate.waitUntilEntered()
        backend.reject = [.palette]
        XCTAssertTrue(model.applyNextShortcut(altNext2))
        await gate.release()
        await model.waitForSettingsWrite()
        XCTAssertTrue(sawOverlayAfterNewerRevision, "Precondition: newer revision applied while optimistic pendingSettings overlay was active")
        XCTAssertEqual(reconcileCount, 1, "Out-of-order newer revision must not mask a committed shortcut mismatch")
        XCTAssertEqual(lastRevokeFlag, true, "Provisional unsaved Open binding must be revoked after out-of-order newer revision")
        XCTAssertEqual(model.savedPaletteShortcut, .palette)
        XCTAssertEqual(model.savedNextShortcut, altNext2)
        XCTAssertNil(registry.activePalette)
        XCTAssertEqual(registry.paletteIssue, .alreadyRegistered)

        registry.shutdown()
        await model.shutdown()
    }
}

extension AppModelTests {
    @MainActor func testNextAfterPendingCopyKeepsTheNewerClipboardWrite() async throws {
        let gate = OperationBarrier(), (model, repo, item) = try await controlledModel(payloadGate: gate)
        let queued = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("synthetic queue item".utf8))])
        let snapshot = try await repo.ingest(queued, source: .init(), now: Date(), sessionIDs: [])
        model.state = snapshot.state
        let queuedItem = try XCTUnwrap(snapshot.state.items.first { $0.id != item.id })
        model.queue = .init(entries: [.init(item: queuedItem, payload: queued)], now: Date())
        await gate.arm(); model.copySelected(); await gate.waitUntilEntered()
        model.nextInQueue()
        try await settle { model.pasteboardService.pasteboard.string(forType: .string) == "synthetic queue item" }
        await gate.release(); await model.waitForContentOperations()
        // The older Copy finished reading but no longer owns the clipboard.
        XCTAssertEqual(model.pasteboardService.pasteboard.string(forType: .string), "synthetic queue item")
        await model.shutdown()
    }

    @MainActor func testQueueExpiryIsScheduledAtItsIdleDeadline() async throws {
        let (model, repo, item) = try await controlledModel()
        let payload = try await repo.payload(item.id)
        let now = Date()
        model.queue = .init(entries: [.init(item: item, payload: payload)], now: now)
        let deadline = try XCTUnwrap(model.queueExpiryDeadline)
        XCTAssertEqual(deadline.timeIntervalSince1970, now.addingTimeInterval(PasteQueue.idleLimit).timeIntervalSince1970, accuracy: 0.01)
        let later = now.addingTimeInterval(30)
        model.queue?.interact(now: later)
        XCTAssertEqual(try XCTUnwrap(model.queueExpiryDeadline).timeIntervalSince1970, later.addingTimeInterval(PasteQueue.idleLimit).timeIntervalSince1970, accuracy: 0.01)
        model.cancelQueue()
        XCTAssertNil(model.queueExpiryDeadline)
        await model.shutdown()
    }

    @MainActor func testFullLibraryKeepsEditsButUnreadableLibraryLocksThem() async throws {
        let (model, _, _) = try await controlledModel()
        model.simulateFailure(VaultError.storageLimit)
        XCTAssertEqual(model.recoveryKind, .storageFull)
        XCTAssertFalse(model.editsLocked)
        model.simulateFailure(VaultError.garbageCollectionFailed)
        XCTAssertEqual(model.recoveryKind, .cleanupFailed)
        XCTAssertFalse(model.editsLocked)
        model.simulateFailure(RepositoryWriteRefused())
        XCTAssertEqual(model.recoveryKind, .unreadable)
        XCTAssertTrue(model.editsLocked)
        model.updateSettings { $0.updateChecksEnabled = true }
        XCTAssertEqual(model.status, "Settings are locked until Winnel can open your library.")
        model.recoveryMessage = nil
        XCTAssertNil(model.recoveryKind)
        await model.shutdown()
    }

    @MainActor func testSupersededSettingsWriteDoesNotReconfigureShortcuts() async throws {
        let gate = OperationBarrier(), (model, _, _) = try await controlledModel(mutationGate: gate)
        var reported: [UInt32] = []
        model.onSettingsChanged = { reported.append($0.paletteShortcutKeyCode) }
        await gate.arm()
        model.updateSettings { $0.paletteShortcutKeyCode = 40 }
        await gate.waitUntilEntered()
        model.updateSettings { $0.paletteShortcutKeyCode = 37 }
        await gate.release()
        await model.waitForSettingsWrite()
        try await settle { model.state.settings.paletteShortcutKeyCode == 37 }
        XCTAssertEqual(reported, [37])
        await model.shutdown()
    }
}

extension AppModelTests {
    @MainActor func testCopyAndQueueStepsReportFeedbackWithoutContent() async throws {
        let (model, repo, item) = try await controlledModel()
        var events: [CopyFeedback] = []
        model.onFeedback = { events.append($0) }
        model.copySelected()
        await model.waitForContentOperations()
        XCTAssertEqual(events, [.copied])
        let payload = try await repo.payload(item.id)
        model.queue = .init(entries: [.init(item: item, payload: payload), .init(item: item, payload: payload)], now: Date())
        model.nextInQueue(); await model.waitForContentOperations()
        model.nextInQueue(); await model.waitForContentOperations()
        XCTAssertEqual(events, [.copied, .queueStep(1, 2), .queueFinished(2)])
        // The pop-up text names the action only, never the copied content.
        for event in events { XCTAssertFalse(FeedbackHUD.content(event).detail.contains("synthetic protected content")) }
        await model.shutdown()
    }

    @MainActor func testFixtureModeNeverReachesTheUpdater() async throws {
        let (model, _, _) = try await controlledModel()
        var asked = false
        model.onCheckForUpdates = { asked = true }
        model.checkForUpdates()
        XCTAssertFalse(asked)
        XCTAssertEqual(model.status, "Update checks are disabled in fixture mode.")
        await model.shutdown()
    }
}

extension AppModelTests {
    @MainActor func testWithdrawingUpdateConsentAppliesBeforeTheWriteCommits() async throws {
        let gate = OperationBarrier(), (model, _, _) = try await controlledModel(mutationGate: gate)
        var preferences: [Bool] = []
        model.onUpdatePreference = { preferences.append($0) }
        model.updateSettings { $0.updateChecksEnabled = true }
        XCTAssertEqual(preferences, [], "Consent applies only once committed")
        await model.waitForSettingsWrite()
        XCTAssertEqual(preferences, [true])
        await gate.arm()
        model.updateSettings { $0.updateChecksEnabled = false }
        await gate.waitUntilEntered()
        XCTAssertEqual(preferences, [true, false], "Withdrawal applies before the write commits")
        await gate.release(); await model.waitForSettingsWrite()
        XCTAssertEqual(preferences.last, false)
        await model.shutdown()
    }

    @MainActor func testStackCombinationUsesTheStackNotTheCurrentSelection() async throws {
        let (model, repo, item) = try await controlledModel()
        let stacked = try await repo.mutate { _ = try $0.createStack(name: "Synthetic stack", itemIDs: [item.id]) }
        let other = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("unrelated synthetic clip".utf8))])
        let snapshot = try await repo.ingest(other, source: .init(), now: Date(), sessionIDs: [])
        model.state = snapshot.state
        let otherItem = try XCTUnwrap(snapshot.state.items.first { $0.id != item.id })
        model.selectedIDs = [otherItem.id]; model.selectionOrder = [otherItem.id]
        model.prepareCombination(format: .newline, stackID: try XCTUnwrap(stacked.state.stacks.first).id)
        await model.waitForContentOperations()
        XCTAssertTrue(model.combinationPreview.contains("synthetic protected content"))
        XCTAssertFalse(model.combinationPreview.contains("unrelated synthetic clip"))
        await model.shutdown()
    }

    @MainActor func testUpdaterIsNeverStartedWithoutConsentOrInFixtures() {
        let fixture = Updater(available: false)
        fixture.apply(automaticChecks: true); fixture.checkNow()
        XCTAssertFalse(fixture.hasStarted)
        let production = Updater(available: true)
        production.apply(automaticChecks: false)
        XCTAssertFalse(production.hasStarted)
    }

    @MainActor func testRecoveryDiagnosticsAttributeExactKeychainStatusAndClearOnRetry() async throws {
        let (model, _, _) = try await controlledModel()
        model.simulateFailure(KeychainVaultError(operation: "read", status: errSecInteractionNotAllowed))
        XCTAssertEqual(model.recoveryKind, .unreadable)
        XCTAssertTrue(model.editsLocked)
        XCTAssertEqual(model.recoveryDiagnostic, "vault.keychain.read (OSStatus -25308) (interaction disallowed)")

        // A missing-key VaultError never carries a stale Keychain status from a prior error.
        model.simulateFailure(VaultError.keyUnavailable)
        XCTAssertEqual(model.recoveryDiagnostic, "vault.keyUnavailable")

        model.retryStorage()
        try await settle { model.recoveryMessage == nil }
        XCTAssertNil(model.recoveryDiagnostic)
        XCTAssertFalse(model.editsLocked)
        await model.shutdown()
    }

    private func syntheticPNGData(red: CGFloat = 0.1, green: CGFloat = 0.5, blue: CGFloat = 0.9) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 32 * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        let image = try XCTUnwrap(context.makeImage())
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    @MainActor func testCardThumbnailCacheHandlesEvictionWithoutRevokingWritesAndClearsOnLock() async throws {
        let gate = OperationBarrier()
        let png = try syntheticPNGData()
        let imgPayload = ClipPayload(representations: [.init(type: "public.png", data: png)])
        let (model, repo, imageItem) = try await controlledModel(payloadGate: gate, payload: imgPayload)

        // Normal lazy card thumbnail load populates bounded RAM cache.
        model.requestCardThumbnail(imageItem.id)
        await model.waitForContentOperations()
        XCTAssertNotNil(model.cardThumbnails[imageItem.id])

        // Lock clears RAM thumbnail cache immediately.
        model.handleLifecycleSuspension(screenLocked: true)
        XCTAssertTrue(model.cardThumbnails.isEmpty)
        model.handleScreenUnlocked()
        try await settle { !model.isLifecycleSuspended }

        // Delete item while a thumbnail read is blocked: must not reinsert or revoke repository writes.
        await gate.arm()
        model.requestCardThumbnail(imageItem.id)
        await gate.waitUntilEntered()
        model.deleteEverywhere(imageItem.id)
        await gate.release()
        await model.waitForContentOperations()
        XCTAssertTrue(model.cardThumbnails.isEmpty)
        XCTAssertNil(model.recoveryMessage)
        let writable = await repo.isWritable
        XCTAssertTrue(writable)
        await model.shutdown()
    }

    @MainActor func testTransformedCopyColorCopyAndSafeOpenLinkUseCompleteAuthoritativePayload() async throws {
        let rich = ClipPayload(representations: [
            .init(type: "public.utf8-plain-text", data: Data("  hello winnel  ".utf8)),
            .init(type: "public.rtf", data: Data("{\\rtf1 hello winnel}".utf8))
        ])
        let (model, repo, textItem) = try await controlledModel(payload: rich)
        defer { model.pasteboardService.pasteboard.releaseGlobally() }

        model.copyItem(textItem.id, transform: .uppercase)
        await model.waitForContentOperations()
        XCTAssertEqual(model.pasteboardService.pasteboard.string(forType: .string), "  HELLO WINNEL  ")
        // Original payload stays untouched in encrypted storage.
        let stored = try await repo.payload(textItem.id)
        XCTAssertEqual(stored.plainText, "  hello winnel  ")

        // Color format copy writes formatted RGB from authoritative payload.
        let colorPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("#0080FF".utf8))])
        let colorSnap = try await repo.ingest(colorPayload, source: .init(), now: Date(), sessionIDs: [])
        model.state = colorSnap.state
        let colorItem = try XCTUnwrap(colorSnap.state.items.first { $0.textPreview == "#0080FF" })
        model.copyColorFormat(colorItem.id, format: .rgb)
        await model.waitForContentOperations()
        XCTAssertEqual(model.pasteboardService.pasteboard.string(forType: .string), "rgb(0, 128, 255)")

        // Open Link uses explicit public.url rather than companion plain-text title.
        let linkPayload = ClipPayload(representations: [
            .init(type: "public.utf8-plain-text", data: Data("Companion Title Not URL".utf8)),
            .init(type: "public.url", data: Data("https://example.invalid/complete-url".utf8))
        ])
        let linkSnap = try await repo.ingest(linkPayload, source: .init(), now: Date(), sessionIDs: [])
        model.state = linkSnap.state
        let linkItem = try XCTUnwrap(linkSnap.state.items.first { $0.kind == .url })
        var opened: [URL] = []
        model.openURLHandler = { opened.append($0); return true }
        model.openLinkItem(linkItem.id)
        await model.waitForContentOperations()
        XCTAssertEqual(opened.map(\.absoluteString), ["https://example.invalid/complete-url"])
        await model.shutdown()
    }

    @MainActor func testStackScopeFallbackDeletedStackCombineSafetySourceAppFilterAndTimedClear() async throws {
        let (model, repo, first) = try await controlledModel()
        let secondSnap = try await repo.ingest(
            ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("second clip".utf8))]),
            source: .init(bundleIdentifier: "com.example.browser", name: "Browser", confidence: .inferred),
            now: Date(), sessionIDs: []
        )
        model.state = secondSnap.state
        let second = try XCTUnwrap(secondSnap.state.items.first { $0.id != first.id })
        let stackSnap = try await repo.mutate { _ = try $0.createStack(name: "Research", itemIDs: [second.id, first.id]) }
        model.state = stackSnap.state
        let stackID = try XCTUnwrap(stackSnap.state.stacks.first?.id)

        // Stack scope preserves membership order; sourceAppFilter narrows cleanly.
        model.libraryScope = .stack(stackID)
        XCTAssertEqual(model.visibleItems.map(\.id), [second.id, first.id])
        model.sourceAppFilter = "com.example.browser"
        XCTAssertEqual(model.visibleItems.map(\.id), [second.id])
        model.sourceAppFilter = nil

        // Deleting a stack falls back from .stack(id) to .recent and refuses stale stackID combine.
        model.deleteStack(stackID)
        try await settle { model.state.stacks.isEmpty }
        XCTAssertEqual(model.libraryScope, .recent)
        model.selectedIDs = [first.id]; model.selectionOrder = [first.id]
        model.prepareCombination(format: .newline, stackID: stackID)
        await model.waitForContentOperations()
        XCTAssertTrue(model.combinationPreview.isEmpty, "Deleted stack must not silently combine shared selection")

        // Timed clear window freezes (id, copiedAt) so both new copies and consecutive identical re-copies survive.
        let window = model.makeClearRecentWindow(since: Date().addingTimeInterval(-600), title: "Clear")
        XCTAssertGreaterThan(model.itemsRemovedByClearRecent(window), 0)
        // Re-copy the exact same text as `first` (after making `first` the lastUserCopyID) to trigger UUID reuse + newer copiedAt.
        let recopySnap = try await repo.mutate { state in
            state.lastUserCopyID = first.id
            let duplicate = ClipboardItem(copiedAt: Date().addingTimeInterval(5), kind: first.kind, textPreview: first.textPreview, searchText: first.searchText, payloadByteCount: first.payloadByteCount, fingerprint: first.fingerprint)
            _ = try state.ingest(duplicate, now: Date().addingTimeInterval(5))
        }
        model.state = recopySnap.state
        let arrivedLater = try await repo.ingest(
            ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("arrived during confirm".utf8))]),
            source: .init(), now: Date().addingTimeInterval(6), sessionIDs: []
        )
        model.state = arrivedLater.state
        let newer = try XCTUnwrap(arrivedLater.state.items.first { $0.textPreview == "arrived during confirm" })
        model.clearRecent(window)
        try await settle { !model.state.items.contains(where: { $0.id == second.id }) }
        XCTAssertTrue(model.state.items.contains(where: { $0.id == first.id && $0.isRecent }), "Consecutive identical re-copy must survive frozen clear confirmation")
        XCTAssertTrue(model.state.items.contains(where: { $0.id == newer.id }))
        await model.shutdown()
    }

    @MainActor func testOverlappingSettingsWritesPreserveIndependentSkippedKindsAndExclusions() async throws {
        let gate = OperationBarrier()
        let (model, repo, _) = try await controlledModel(mutationGate: gate)

        await gate.arm()
        // Write 1: disable images (blocks at repository mutation gate).
        model.updateSettings { settings in
            var skipped = settings.effectiveSkippedCaptureKinds
            skipped.insert(.image)
            settings.skippedCaptureKinds = skipped
        }
        await gate.waitUntilEntered()

        // Write 2: disable links while Write 1 is blocked.
        model.updateSettings { settings in
            var skipped = settings.effectiveSkippedCaptureKinds
            skipped.insert(.url)
            settings.skippedCaptureKinds = skipped
        }
        // Release Write 1; while Write 2 is still in flight, issue Write 3 disabling files + adding exclusion.
        await gate.release()
        model.updateSettings { settings in
            var skipped = settings.effectiveSkippedCaptureKinds
            skipped.insert(.files)
            settings.skippedCaptureKinds = skipped
            settings.excludedBundleIdentifiers.insert("com.example.one")
        }
        model.updateSettings { settings in
            settings.excludedBundleIdentifiers.insert("com.example.two")
        }
        await model.waitForSettingsWrite()
        let committed = try await repo.mutate { _ in }
        XCTAssertEqual(committed.state.settings.effectiveSkippedCaptureKinds, [.image, .url, .files])
        XCTAssertEqual(model.state.settings.effectiveSkippedCaptureKinds, [.image, .url, .files])
        XCTAssertTrue(committed.state.settings.excludedBundleIdentifiers.contains("com.example.one"))
        XCTAssertTrue(committed.state.settings.excludedBundleIdentifiers.contains("com.example.two"))
        await model.shutdown()
    }

    @MainActor func testRetentionClearsStalePreviewAndLibraryInspectorDoesNotDrivePaletteEagerReads() async throws {
        let (model, repo, first) = try await controlledModel()
        let second = try await addTextItem("second item for arrow check", to: model, repo: repo, copiedAt: Date().addingTimeInterval(5))

        // Load preview for `first`, then expire `first` via retention inside repository mutation
        // (without deleteEverywhere's invalidateContentOperations) so `apply(_:)` itself must clear RAM preview.
        model.palettePreviewVisible = true
        model.selectedIDs = [first.id]; model.selectionOrder = [first.id]
        model.loadPreview(first.id)
        await model.waitForContentOperations()
        XCTAssertNotNil(model.previewPayload)
        XCTAssertEqual(model.previewTargetID, first.id)

        _ = try await repo.mutate { state in
            if let idx = state.items.firstIndex(where: { $0.id == first.id }) {
                state.items[idx].copiedAt = Date().addingTimeInterval(-3 * 3600)
            }
        }
        model.updateSettings { $0.retention = .oneHour }
        await model.waitForSettingsWrite()
        try await settle { !model.state.items.contains(where: { $0.id == first.id }) }
        XCTAssertNil(model.previewPayload, "Retention expiry via apply() must clear full previewPayload from RAM")
        XCTAssertNil(model.previewThumbnailData)
        XCTAssertNil(model.previewTargetID)

        // With Palette preview closed and Library inspecting `second`, Palette arrow move to `third` must NOT eagerly read `third`.
        let third = try await addTextItem("third item never eagerly read", to: model, repo: repo, copiedAt: Date().addingTimeInterval(10))
        model.palettePreviewVisible = false
        model.selectedIDs = [second.id]; model.selectionOrder = [second.id]
        model.libraryInspectedItemID = second.id
        await model.waitForContentOperations()
        XCTAssertEqual(model.previewTargetID, second.id)

        model.moveVisibleSelection(by: -1) // moves from `second` to `third`
        await model.waitForContentOperations()
        XCTAssertEqual(model.selectedIDs, [third.id])
        XCTAssertNil(model.libraryInspectedItemID, "Diverging palette selection clears Library inspected item")
        XCTAssertNil(model.previewPayload, "Closed palette preview must not eagerly load payloads when arrows move")

        // Unpinning a still-recent item while viewing Pinned + reconciling hides it and cancels pending copy.
        model.togglePin(third.id)
        try await settle { model.state.items.first(where: { $0.id == third.id })?.isPinned == true }
        model.libraryScope = .pinned
        model.selectedIDs = [third.id]; model.selectionOrder = [third.id]
        model.togglePin(third.id)
        try await settle { model.state.items.first(where: { $0.id == third.id })?.isPinned == false }
        model.reconcilePaletteSelectionToVisible()
        XCTAssertTrue(model.selectedIDs.isEmpty)
        XCTAssertNil(model.previewPayload)
        await model.shutdown()
    }

    @MainActor func testStaleCardActionsAfterRetentionDoNotRevokeWritesAndMalformedURLRefusesOpen() async throws {
        let mutationGate = OperationBarrier()
        let colorPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("#336699".utf8))])
        let (model, repo, colorItem) = try await controlledModel(mutationGate: mutationGate, payload: colorPayload)
        defer { model.pasteboardService.pasteboard.releaseGlobally() }

        let beforeCount = model.pasteboardService.changeCount
        // Retention/deletion wins the repository FIFO ahead of a queued stale Color Copy read.
        await mutationGate.arm()
        let deletion = Task { try await repo.mutate { $0.deleteEverywhere(colorItem.id) } }
        await mutationGate.waitUntilEntered()
        model.copyColorFormat(colorItem.id, format: .hex)
        let deadline = Date().addingTimeInterval(5)
        while await repo.queuedTransactionCount == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let queued = await repo.queuedTransactionCount
        XCTAssertGreaterThan(queued, 0, "Color copy read must queue behind the in-flight deletion in FIFO")
        await mutationGate.release()
        _ = try await deletion.value
        await model.waitForContentOperations()
        XCTAssertEqual(model.pasteboardService.changeCount, beforeCount)
        XCTAssertNil(model.recoveryMessage)
        let writableAfterColor = await repo.isWritable
        XCTAssertTrue(writableAfterColor, "Stale color copy after retention must not put healthy vault into recovery")

        // Malformed public.url with URL-shaped companion plain text must NOT invoke openURLHandler.
        let malformedLink = ClipPayload(representations: [
            .init(type: "public.url", data: Data([0xFF, 0xFE])),
            .init(type: "public.utf8-plain-text", data: Data("https://example.invalid/should-not-open".utf8))
        ])
        let snap = try await repo.ingest(malformedLink, source: .init(), now: Date(), sessionIDs: [])
        model.state = snap.state
        let linkItem = try XCTUnwrap(snap.state.items.first { $0.kind == .url })
        var opened: [URL] = []
        model.openURLHandler = { opened.append($0); return true }
        model.openLinkItem(linkItem.id)
        await model.waitForContentOperations()
        XCTAssertTrue(opened.isEmpty, "Open Link must require a decodable public.url representation")
        await model.shutdown()
    }

    @MainActor func testStackDeletedMidCombineRevokesPreviewAndKeychainFailureEntersRecovery() async throws {
        let gate = OperationBarrier()
        let (model, repo, first) = try await controlledModel(payloadGate: gate)
        let second = try await addTextItem("second stack clip", to: model, repo: repo, copiedAt: Date().addingTimeInterval(2))
        let stackSnap = try await repo.mutate { _ = try $0.createStack(name: "Notes", itemIDs: [first.id, second.id]) }
        model.state = stackSnap.state
        let stackID = try XCTUnwrap(stackSnap.state.stacks.first?.id)

        // Delete stack while Combine is suspended on payload read; members stay alive as recent items.
        await gate.arm()
        model.prepareCombination(format: .newline, stackID: stackID)
        await gate.waitUntilEntered()
        model.deleteStack(stackID)
        await gate.release()
        try await settle { model.state.stacks.isEmpty }
        await model.waitForContentOperations()
        XCTAssertTrue(model.combinationPreview.isEmpty, "Deleting a stack mid-Combine must revoke preview publication")
        XCTAssertEqual(model.state.items.count, 2, "Recent members remained alive while stack disappeared")
        await model.shutdown()

        // Keychain failure during Combine must route through fail(error) with exact diagnostic code.
        final class ToggleKeyProvider: VaultKeyProvider, @unchecked Sendable {
            private let inner = FixtureVaultKeys()
            private let lock = NSLock()
            private var failReads = false
            func setFailReads(_ flag: Bool) { lock.lock(); failReads = flag; lock.unlock() }
            func key(createIfMissing: Bool) async throws -> Data? {
                let fail = lock.withLock { failReads }
                if fail { throw KeychainVaultError(operation: "read", status: errSecInteractionNotAllowed) }
                return await inner.key(createIfMissing: createIfMissing)
            }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("winnel-combine-keychain-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let keys = ToggleKeyProvider()
        let vaultRepo = try LibraryRepository(directory: dir, provider: keys)
        let p = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("encrypted combine clip".utf8))])
        let s = try await vaultRepo.ingest(p, source: .init(), now: Date(), sessionIDs: [])
        let item = try XCTUnwrap(s.state.items.first)
        let failingModel = AppModel(fixtureMode: true, repository: vaultRepo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.combine-kc." + UUID().uuidString)))
        defer { failingModel.pasteboardService.pasteboard.releaseGlobally() }
        failingModel.state = s.state
        failingModel.selectedIDs = [item.id]; failingModel.selectionOrder = [item.id]
        keys.setFailReads(true)
        failingModel.prepareCombination(format: .newline)
        await failingModel.waitForContentOperations()
        XCTAssertEqual(failingModel.recoveryKind, .unreadable)
        XCTAssertEqual(failingModel.recoveryDiagnostic, "vault.keychain.read (OSStatus -25308) (interaction disallowed)")
        XCTAssertTrue(failingModel.editsLocked)
        await failingModel.shutdown()
    }

    @MainActor func testNonmemberStackDropIsHarmlessAndCardThumbnailLRUEvictionAndLibrarySearchWork() async throws {
        let (model, repo, first) = try await controlledModel()
        let second = try await addTextItem("stack member B", to: model, repo: repo, copiedAt: Date().addingTimeInterval(2))
        let outsider = try await addTextItem("not in stack", to: model, repo: repo, copiedAt: Date().addingTimeInterval(3))
        let stackSnap = try await repo.mutate { _ = try $0.createStack(name: "Clips", itemIDs: [first.id, second.id]) }
        model.state = stackSnap.state
        let stackID = try XCTUnwrap(stackSnap.state.stacks.first?.id)

        // Nonmember drop must not trigger recovery or pause capture.
        model.moveStackItem(stackID: stackID, itemID: outsider.id, toTargetID: first.id)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(model.recoveryMessage)
        XCTAssertEqual(model.state.stacks.first?.memberships.map(\.itemID), [first.id, second.id])

        // Relative FIFO reorder works cleanly.
        model.moveStackItem(stackID: stackID, itemID: second.id, by: -1)
        try await settle { model.state.stacks.first?.memberships.map(\.itemID) == [second.id, first.id] }

        // Local drag nonce rejects foreign tokens.
        XCTAssertTrue(WinnelItemDragID(itemID: first.id).isValidLocalDrag)
        XCTAssertFalse(WinnelItemDragID(itemID: first.id, token: UUID()).isValidLocalDrag)

        // Authoritative Library search finds terms beyond the 16,384-character searchText prefix.
        let longText = String(repeating: "library prefix ", count: 2_000) + " librarytailneedle"
        let longSnap = try await repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(longText.utf8))]), source: .init(), now: Date().addingTimeInterval(4), sessionIDs: [])
        model.state = longSnap.state
        let longItem = try XCTUnwrap(longSnap.state.items.first { !$0.searchText.contains("librarytailneedle") && $0.textPreview.hasPrefix("library prefix") })
        model.librarySearchQuery = "librarytailneedle"
        try await settle { model.librarySearchMatchIDs.contains(longItem.id) }

        // Card thumbnail cache enforces maxCardThumbnails (24) with LRU recency refresh.
        var imageIDs: [UUID] = []
        for idx in 0..<(AppModel.maxCardThumbnails + 2) {
            let png = try syntheticPNGData(red: CGFloat(idx % 10) / 10.0, green: CGFloat((idx / 10) % 10) / 10.0, blue: CGFloat((idx * 7) % 255) / 255.0)
            let snap = try await repo.ingest(ClipPayload(representations: [.init(type: "public.png", data: png)]), source: .init(), now: Date().addingTimeInterval(Double(10 + idx)), sessionIDs: [])
            model.state = snap.state
            let added = try XCTUnwrap(snap.state.items.first { $0.kind == .image && !imageIDs.contains($0.id) })
            imageIDs.append(added.id)
        }
        for id in imageIDs.prefix(AppModel.maxCardThumbnails) {
            model.requestCardThumbnail(id)
        }
        await model.waitForContentOperations()
        XCTAssertEqual(model.cardThumbnails.count, AppModel.maxCardThumbnails)
        // Touch the very first image to refresh its LRU recency before loading two more images.
        let refreshedID = imageIDs[0]
        let victimID = imageIDs[1]
        model.requestCardThumbnail(refreshedID)
        model.requestCardThumbnail(imageIDs[AppModel.maxCardThumbnails])
        await model.waitForContentOperations()
        XCTAssertEqual(model.cardThumbnails.count, AppModel.maxCardThumbnails)
        XCTAssertNotNil(model.cardThumbnails[refreshedID], "Recently hit thumbnail must survive LRU eviction")
        XCTAssertNil(model.cardThumbnails[victimID], "Least recently used thumbnail must be evicted")
        await model.shutdown()
    }

    @MainActor func testRetentionBetweenMultiItemReadsRevokesQueueAndCombine() async throws {
        let gate = OperationBarrier()
        let (model, repo, first) = try await controlledModel(payloadGate: gate)
        let second = try await addTextItem("second recent item", to: model, repo: repo, copiedAt: Date().addingTimeInterval(2))
        // Age `first` past 1 hour so switching retention to .oneHour expires `first` while keeping `second`.
        let aged = try await repo.mutate { state in
            if let idx = state.items.firstIndex(where: { $0.id == first.id }) {
                state.items[idx].copiedAt = Date().addingTimeInterval(-3 * 3600)
            }
        }
        model.state = aged.state
        model.selectedIDs = [first.id, second.id]
        model.selectionOrder = [first.id, second.id]

        // Read `first` (blocked at payloadGate), queue retention behind it in FIFO before `second` is read.
        await gate.arm()
        model.prepareCombination(format: .newline)
        await gate.waitUntilEntered()
        model.updateSettings { $0.retention = .oneHour }
        let deadline = Date().addingTimeInterval(5)
        while await repo.queuedTransactionCount == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let queued = await repo.queuedTransactionCount
        XCTAssertGreaterThan(queued, 0, "Retention update must queue between first and second reads")
        await gate.release()
        await model.waitForSettingsWrite()
        try await settle { !model.state.items.contains(where: { $0.id == first.id }) }
        await model.waitForContentOperations()
        XCTAssertTrue(model.combinationPreview.isEmpty, "Expired item already read must never publish in Combination")

        // Repeat the same two-item interleaving for startQueue (restore 7d retention first so `second` starts live).
        model.updateSettings { $0.retention = .sevenDays }
        await model.waitForSettingsWrite()
        let third = try await addTextItem("third recent item", to: model, repo: repo, copiedAt: Date().addingTimeInterval(5))
        let agedSecond = try await repo.mutate { state in
            if let idx = state.items.firstIndex(where: { $0.id == second.id }) {
                state.items[idx].copiedAt = Date().addingTimeInterval(-3 * 3600)
            }
        }
        model.state = agedSecond.state
        model.selectedIDs = [second.id, third.id]
        model.selectionOrder = [second.id, third.id]
        await gate.arm()
        model.startQueue(mode: .copy)
        await gate.waitUntilEntered()
        model.updateSettings { $0.retention = .oneHour }
        let deadline2 = Date().addingTimeInterval(5)
        while await repo.queuedTransactionCount == 0, Date() < deadline2 { try await Task.sleep(for: .milliseconds(10)) }
        await gate.release()
        await model.waitForSettingsWrite()
        try await settle { !model.state.items.contains(where: { $0.id == second.id }) }
        await model.waitForContentOperations()
        XCTAssertNil(model.queue, "Expired item already read must never publish in Queue")
        // Delayed-snapshot FIFO test: retention deletes `fourth` directly in repository between read 1
        // and read 2 BEFORE AppModel.apply(_:) ever runs on MainActor; payloadIfLive(requiringLive:) must still reject!
        let fourth = try await addTextItem("fourth recent item", to: model, repo: repo, copiedAt: Date().addingTimeInterval(8))
        let fifth = try await addTextItem("fifth recent item", to: model, repo: repo, copiedAt: Date().addingTimeInterval(9))
        model.selectedIDs = [fourth.id, fifth.id]
        model.selectionOrder = [fourth.id, fifth.id]
        await gate.arm()
        model.startQueue(mode: .copy)
        await gate.waitUntilEntered()
        // Delete `fourth` directly on `repo` WITHOUT applying snapshot to `model.state`.
        let directDeletion = Task { try await repo.mutate { $0.deleteEverywhere(fourth.id) } }
        let deadline3 = Date().addingTimeInterval(5)
        while await repo.queuedTransactionCount == 0, Date() < deadline3 { try await Task.sleep(for: .milliseconds(10)) }
        let queued3 = await repo.queuedTransactionCount
        XCTAssertGreaterThan(queued3, 0, "Direct item deletion must queue behind read 1 before releasing barrier")
        await gate.release()
        _ = try await directDeletion.value
        await model.waitForContentOperations()
        XCTAssertNil(model.queue, "Repository FIFO required-ID validation must reject Queue even before apply() updates AppModel.state")
        // Delayed-snapshot FIFO test: deleting a stack directly in repository between read 1 and read 2
        // while keeping both members live AND withholding AppModel.apply(_:) must still abort Library Start Queue & Combine!
        let sixth = try await addTextItem("sixth stack item", to: model, repo: repo, copiedAt: Date().addingTimeInterval(10))
        let seventh = try await addTextItem("seventh stack item", to: model, repo: repo, copiedAt: Date().addingTimeInterval(11))
        let stackSnap = try await repo.mutate { _ = try $0.createStack(name: "QueueStack", itemIDs: [sixth.id, seventh.id]) }
        model.state = stackSnap.state
        let qStackID = try XCTUnwrap(stackSnap.state.stacks.first?.id)
        await gate.arm()
        model.startQueue(mode: .copy, stackID: qStackID)
        await gate.waitUntilEntered()
        // Delete stack directly on repo (members remain live as recent items!) WITHOUT applying snapshot to model.
        let deleteStackDirect = Task { try await repo.mutate { _ = $0.deleteStack(qStackID, now: Date()) } }
        let deadline4 = Date().addingTimeInterval(5)
        while await repo.queuedTransactionCount == 0, Date() < deadline4 { try await Task.sleep(for: .milliseconds(10)) }
        let queued4 = await repo.queuedTransactionCount
        XCTAssertGreaterThan(queued4, 0, "Direct stack deletion must be queued behind read 1 before releasing barrier")
        await gate.release()
        _ = try await deleteStackDirect.value
        await model.waitForContentOperations()
        XCTAssertNil(model.queue, "Deleting stack between reads while keeping members live and withholding snapshot must reject Library Start Queue")

        // Same delayed-snapshot FIFO test for Combine: delete first item directly on repo between reads without apply().
        model.selectedIDs = [sixth.id, seventh.id]
        model.selectionOrder = [sixth.id, seventh.id]
        await gate.arm()
        model.prepareCombination(format: .newline)
        await gate.waitUntilEntered()
        let deleteCombineDirect = Task { try await repo.mutate { $0.deleteEverywhere(sixth.id) } }
        let deadline5 = Date().addingTimeInterval(5)
        while await repo.queuedTransactionCount == 0, Date() < deadline5 { try await Task.sleep(for: .milliseconds(10)) }
        let queued5 = await repo.queuedTransactionCount
        XCTAssertGreaterThan(queued5, 0, "Direct item deletion must be queued behind read 1 before releasing barrier")
        await gate.release()
        _ = try await deleteCombineDirect.value
        await model.waitForContentOperations()
        XCTAssertTrue(model.combinationPreview.isEmpty, "Delayed-snapshot item deletion between Combine reads must reject publication inside FIFO")
        XCTAssertNil(model.recoveryMessage)
        await model.shutdown()
    }

    @MainActor func testStaleCreateStackDoesNotPauseCaptureWhileEmptyStackStillSaves() async throws {
        let mutationGate = OperationBarrier()
        let (model, repo, item) = try await controlledModel(mutationGate: mutationGate)
        model.enableCapture()
        try await settle { model.captureState == .active }

        model.selectedIDs = [item.id]; model.selectionOrder = [item.id]
        await mutationGate.arm()
        let deletion = Task { try await repo.mutate { $0.deleteEverywhere(item.id) } }
        await mutationGate.waitUntilEntered()
        model.createStack(name: "Stale Selection Stack")
        let deadline = Date().addingTimeInterval(5)
        while await repo.queuedTransactionCount == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        await mutationGate.release()
        _ = try await deletion.value
        try await settle { model.status == "An item in this selection is no longer available." }
        XCTAssertTrue(model.state.stacks.isEmpty)
        XCTAssertNil(model.recoveryMessage)
        XCTAssertEqual(model.captureState, .active)

        // Intentional empty stack creation from Library still succeeds normally.
        model.selectedIDs = []; model.selectionOrder = []
        model.createStack(name: "Empty Intentional Stack")
        try await settle { model.state.stacks.contains(where: { $0.name == "Empty Intentional Stack" }) }
        XCTAssertEqual(model.status, "Stack saved.")
        await model.shutdown()
    }

    @MainActor func testCombineTokenPreventsCrossSheetHijackAndDeferredPasteAfterDeletion() async throws {
        let (model, repo, first) = try await controlledModel()
        defer { model.pasteboardService.pasteboard.releaseGlobally() }
        let second = try await addTextItem("palette other clip", to: model, repo: repo, copiedAt: Date().addingTimeInterval(2))
        let stackSnap = try await repo.mutate { _ = try $0.createStack(name: "Library Stack", itemIDs: [first.id]) }
        model.state = stackSnap.state
        let stackID = try XCTUnwrap(stackSnap.state.stacks.first?.id)

        // Library sheet prepares tokenA for the stack; Palette then prepares tokenB for `second`.
        let tokenA = model.prepareCombination(format: .newline, stackID: stackID)
        await model.waitForContentOperations()
        XCTAssertEqual(model.combinationToken, tokenA)

        model.selectedIDs = [second.id]; model.selectionOrder = [second.id]
        let tokenB = model.prepareCombination(format: .newline)
        await model.waitForContentOperations()
        XCTAssertEqual(model.combinationToken, tokenB)

        // Stale Library sheet tokenA must be refused for Copy and Export.
        let countBefore = model.pasteboardService.changeCount
        var chooserCalled = false
        model.exportChooserOverride = { chooserCalled = true; return nil }
        model.copyCombination(token: tokenA)
        model.exportCombination(token: tokenA)
        await model.waitForContentOperations()
        XCTAssertEqual(model.pasteboardService.changeCount, countBefore)
        XCTAssertFalse(chooserCalled)

        // Superseded sheet A cannot hijack Sheet B through the Format picker.
        let rejectedFormat = model.updateCombinationFormat(.bullets, token: tokenA)
        XCTAssertNil(rejectedFormat)
        XCTAssertEqual(model.combinationToken, tokenB)
        XCTAssertEqual(model.combinationFormat, .newline)
        XCTAssertEqual(model.combinationPreview, "palette other clip")

        // Active sheet B changing format reuses its original ordered source IDs even after shared selection changes.
        model.selectedIDs = [first.id]; model.selectionOrder = [first.id]
        let tokenB2 = try XCTUnwrap(model.updateCombinationFormat(.bullets, token: tokenB))
        await model.waitForContentOperations()
        XCTAssertEqual(model.combinationToken, tokenB2)
        XCTAssertEqual(model.combinationPreview, "- palette other clip")

        // Current tokenB2 succeeds.
        model.copyCombination(token: tokenB2)
        XCTAssertEqual(model.pasteboardService.pasteboard.string(forType: .string), "- palette other clip")

        // Switching to an incompatible format (Markdown Links on plain text without URL) empties preview
        // while preserving the active token so the user can switch back to Newline in the same sheet.
        let tokenMarkdown = try XCTUnwrap(model.updateCombinationFormat(.markdownLinks, token: tokenB2))
        await model.waitForContentOperations()
        XCTAssertTrue(model.combinationPreview.isEmpty)
        XCTAssertEqual(model.combinationToken, tokenMarkdown, "Recoverable format mismatch must preserve active sheet token")
        // Copy/Export stay refused while preview is empty; superseded tokenA stays rejected.
        let countAfterBullets = model.pasteboardService.changeCount
        model.copyCombination(token: tokenMarkdown)
        XCTAssertEqual(model.pasteboardService.changeCount, countAfterBullets)
        XCTAssertNil(model.updateCombinationFormat(.newline, token: tokenA))
        // Returning to Newline in the same sheet succeeds with the original ordered source IDs.
        let tokenBack = try XCTUnwrap(model.updateCombinationFormat(.newline, token: tokenMarkdown))
        await model.waitForContentOperations()
        XCTAssertEqual(model.combinationToken, tokenBack)
        XCTAssertEqual(model.combinationPreview, "palette other clip")

        // Deferred pasteCombination must abort after Task.yield() if its stack is deleted during dismissal.
        let tokenC = model.prepareCombination(format: .newline, stackID: stackID)
        await model.waitForContentOperations()
        model.status = "before paste"
        model.onDismissPalette = { model.deleteStack(stackID) }
        model.pasteCombination(token: tokenC)
        await model.waitForContentOperations()
        try await settle { model.state.stacks.isEmpty }
        XCTAssertNotEqual(model.status, "Exact preview copied. Press Command-V in your destination.", "Deferred paste must not complete after source stack deletion")
        await model.shutdown()
    }

    @MainActor func testStalePinAfterRetentionDoesNotPauseCapture() async throws {
        let mutationGate = OperationBarrier()
        let (model, repo, item) = try await controlledModel(mutationGate: mutationGate)
        model.enableCapture()
        try await settle { model.captureState == .active }

        await mutationGate.arm()
        let deletion = Task { try await repo.mutate { $0.deleteEverywhere(item.id) } }
        await mutationGate.waitUntilEntered()
        model.togglePin(item.id)
        let deadline = Date().addingTimeInterval(5)
        while await repo.queuedTransactionCount == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        await mutationGate.release()
        _ = try await deletion.value
        try await settle { model.state.items.isEmpty }
        XCTAssertNil(model.recoveryMessage)
        XCTAssertEqual(model.captureState, .active)
        let writable = await repo.isWritable
        XCTAssertTrue(writable)
        await model.shutdown()
    }

    @MainActor func testPreparedCombineClearsOnStackDeletionAndPaletteReconcilePreservesLibraryStackCombine() async throws {
        let (model, repo, first) = try await controlledModel()
        defer { model.pasteboardService.pasteboard.releaseGlobally() }
        let second = try await addTextItem("unpinned stack member", to: model, repo: repo, copiedAt: Date().addingTimeInterval(2))
        let stackSnap = try await repo.mutate { _ = try $0.createStack(name: "Brief", itemIDs: [first.id, second.id]) }
        model.state = stackSnap.state
        let stackID = try XCTUnwrap(stackSnap.state.stacks.first?.id)

        // Prepare Library stack Combine (unpinned members).
        let stackToken = model.prepareCombination(format: .newline, stackID: stackID)
        await model.waitForContentOperations()
        XCTAssertFalse(model.combinationPreview.isEmpty)

        // Switching Palette to Pinned and reconciling Palette selection must NOT clobber Library's stack Combine.
        model.libraryScope = .pinned
        model.selectedIDs = [first.id]; model.selectionOrder = [first.id]
        let countBefore = model.pasteboardService.changeCount
        model.copyVisibleSelected(asPlainText: true)
        await model.waitForContentOperations()
        XCTAssertEqual(model.pasteboardService.changeCount, countBefore, "Shift-Return must refuse hidden item")
        XCTAssertTrue(model.selectedIDs.isEmpty)
        XCTAssertFalse(model.combinationPreview.isEmpty, "Palette reconciliation must preserve Library-owned stack Combine")

        // Deleting the stack AFTER Combine already published must clear cached plaintext and block Copy/Export.
        var chooserCalled = false
        model.exportChooserOverride = { chooserCalled = true; return nil }
        model.deleteStack(stackID)
        try await settle { model.state.stacks.isEmpty }
        XCTAssertTrue(model.combinationPreview.isEmpty)
        model.copyCombination(token: stackToken)
        model.exportCombination(token: stackToken)
        await model.waitForContentOperations()
        XCTAssertEqual(model.pasteboardService.changeCount, countBefore)
        XCTAssertFalse(chooserCalled)
        await model.shutdown()
    }

    @MainActor func testExportStackDeletionStopsBeforeChooserAndKeychainFailureEntersRecovery() async throws {
        let gate = OperationBarrier()
        let (model, repo, first) = try await controlledModel(payloadGate: gate)
        let second = try await addTextItem("second export clip", to: model, repo: repo, copiedAt: Date().addingTimeInterval(2))
        let stackSnap = try await repo.mutate { _ = try $0.createStack(name: "Exportable", itemIDs: [first.id, second.id]) }
        model.state = stackSnap.state
        let stackID = try XCTUnwrap(stackSnap.state.stacks.first?.id)

        var chooserCalled = false
        model.exportChooserOverride = { chooserCalled = true; return nil }
        await gate.arm()
        model.exportSelection(format: .markdown, includeImages: false, stackID: stackID)
        await gate.waitUntilEntered()
        model.deleteStack(stackID)
        await gate.release()
        try await settle { model.state.stacks.isEmpty }
        await model.waitForContentOperations()
        XCTAssertFalse(chooserCalled, "Deleting a stack mid-Export must stop before presenting the save chooser")
        await model.shutdown()

        // Keychain failure during Export must route through fail(error) with exact diagnostic code.
        final class ExportToggleKeyProvider: VaultKeyProvider, @unchecked Sendable {
            private let inner = FixtureVaultKeys()
            private let lock = NSLock()
            private var failReads = false
            func setFailReads(_ flag: Bool) { lock.lock(); failReads = flag; lock.unlock() }
            func key(createIfMissing: Bool) async throws -> Data? {
                let fail = lock.withLock { failReads }
                if fail { throw KeychainVaultError(operation: "read", status: errSecInteractionNotAllowed) }
                return await inner.key(createIfMissing: createIfMissing)
            }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("winnel-export-keychain-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let keys = ExportToggleKeyProvider()
        let vaultRepo = try LibraryRepository(directory: dir, provider: keys)
        let p = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("encrypted export clip".utf8))])
        let s = try await vaultRepo.ingest(p, source: .init(), now: Date(), sessionIDs: [])
        let item = try XCTUnwrap(s.state.items.first)
        let failingModel = AppModel(fixtureMode: true, repository: vaultRepo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.export-kc." + UUID().uuidString)))
        defer { failingModel.pasteboardService.pasteboard.releaseGlobally() }
        var failingChooserCalled = false
        failingModel.exportChooserOverride = { failingChooserCalled = true; return nil }
        failingModel.state = s.state
        failingModel.selectedIDs = [item.id]; failingModel.selectionOrder = [item.id]
        keys.setFailReads(true)
        failingModel.exportSelection(format: .markdown, includeImages: false)
        await failingModel.waitForContentOperations()
        XCTAssertFalse(failingChooserCalled)
        XCTAssertEqual(failingModel.recoveryKind, .unreadable)
        XCTAssertEqual(failingModel.recoveryDiagnostic, "vault.keychain.read (OSStatus -25308) (interaction disallowed)")
        XCTAssertTrue(failingModel.editsLocked)
        await failingModel.shutdown()
    }

    @MainActor func testPhase1RegressionsPauseUntilQueueDeadlockInstantSearchQuickInvokeAndPartialReset() async throws {
        let gate = OperationBarrier()
        let (model, repo, first) = try await controlledModel(payloadGate: gate)
        defer { model.pasteboardService.pasteboard.releaseGlobally() }

        // H13: typing searchQuery immediately populates visibleItems synchronously without blanking,
        // and invokePrimaryPaletteAction acts on the first match right away even while autoSelectPending is true.
        let second = try await addTextItem("unique-instant-match", to: model, repo: repo, copiedAt: Date().addingTimeInterval(2))
        model.searchQuery = "unique-instant"
        XCTAssertEqual(model.visibleItems.map(\.id), [second.id], "In-memory search must update visibleItems synchronously")
        model.invokePrimaryPaletteAction()
        await model.waitForContentOperations()
        XCTAssertEqual(model.pasteboardService.pasteboard.string(forType: .string), "unique-instant-match")
        model.searchQuery = ""
        try await settle { model.visibleItems.count == 2 }

        // M5: Cmd+1..9 uses displayedPaletteItemIDs snapshot even if live order shifts.
        model.recordDisplayedPaletteItems([first, second])
        model.quickInvokeVisibleItem(at: 0)
        await model.waitForContentOperations()
        XCTAssertEqual(model.pasteboardService.pasteboard.string(forType: .string), "synthetic protected content")

        // H7: changing selection (bumping queueGeneration) mid-dispatch must NOT deadlock queueDispatchPending,
        // and deleting a queued item reconciles active queue instead of keeping stale entries.
        let p1 = try await repo.payload(first.id)
        let p2 = try await repo.payload(second.id)
        model.queue = PasteQueue(entries: [.init(item: first, payload: p1), .init(item: second, payload: p2)], now: Date())
        model.nextInQueue()
        model.selectedIDs = [second.id]; model.selectionOrder = [second.id] // bumps queueGeneration
        await model.waitForContentOperations()
        XCTAssertEqual(model.queue?.position, 1)
        model.nextInQueue()
        await model.waitForContentOperations()
        XCTAssertEqual(model.queue?.position, 2, "Second nextInQueue must not deadlock after selection change")

        model.queue = PasteQueue(entries: [.init(item: first, payload: p1), .init(item: second, payload: p2)], now: Date())
        let snap = try await repo.mutate { $0.deleteEverywhere(first.id) }
        model.state = snap.state
        // Deleting a queued item via repository update must cancel the active queue in apply().
        let deletedQueue = PasteQueue(entries: [.init(item: first, payload: p1), .init(item: second, payload: p2)], now: Date())
        model.queue = deletedQueue
        model.deleteEverywhere(second.id)
        try await settle { !model.state.items.contains(where: { $0.id == second.id }) }
        XCTAssertNil(model.queue, "Deleting a queued item must cancel the active queue")

        // H1: deleteAllData clears stale pauseUntil so timed-pause expiry can NEVER auto-resume capture.
        model.enableCapture(); try await settle { model.captureState == .active }
        model.pause(until: Date().addingTimeInterval(600))
        try await settle { model.state.settings.pauseUntil != nil }
        model.deleteAllData()
        try await settle { model.state.items.isEmpty && model.state.settings.capturePaused == true && model.state.settings.pauseUntil == nil }
        model.expireTimedPause(now: Date().addingTimeInterval(3_600))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.captureState, .paused, "Cleared pauseUntil after Erase Library must never auto-resume")

        // H4: partialReset recovery state locks edits and exposes truthful diagnostic code.
        XCTAssertEqual(AppModel.diagnosticText(for: VaultError.partialReset), "vault.partialReset")
        XCTAssertTrue(AppModel.makesLibraryUnreadable(VaultError.partialReset))

        // Codex M4 / Claude M-2: same-revision wake after suspension still refreshes active Library search.
        let wakeItem = try await addTextItem("wake-search-target", to: model, repo: repo, copiedAt: Date().addingTimeInterval(5))
        model.librarySearchQuery = "wake-search"
        try await settle { model.librarySearchMatchIDs == [wakeItem.id] }
        model.handleLifecycleSuspension(screenLocked: true)
        XCTAssertTrue(model.librarySearchMatchIDs.isEmpty)
        model.handleScreenUnlocked()
        try await settle { !model.isLifecycleSuspended && model.librarySearchMatchIDs == [wakeItem.id] }
        XCTAssertEqual(model.librarySearchMatchIDs, [wakeItem.id])

        // Codex H9: Quick Copy refuses a stale displayedPaletteItemIDs entry that is no longer visible under active filters.
        model.recordDisplayedPaletteItems([wakeItem])
        model.kindFilter = .image
        XCTAssertTrue(model.visibleItems.isEmpty)
        let beforeQuick = model.pasteboardService.changeCount
        model.quickInvokeVisibleItem(at: 0)
        await model.waitForContentOperations()
        XCTAssertEqual(model.pasteboardService.changeCount, beforeQuick, "Cmd+1 must never invoke a filtered-out invisible item")
        model.kindFilter = nil

        // Codex H2/R2: disableCapture drains on shutdown AND survives immediate lock suspension.
        model.enableCapture(); try await settle { model.captureState == .active }
        model.disableCapture()
        model.handleLifecycleSuspension(screenLocked: true)
        await model.shutdown()
        let afterShutdown = try await repo.mutate { _ in }
        XCTAssertFalse(afterShutdown.state.settings.captureEnabled, "Disable Capture must persist through lock and immediate shutdown")
    }
}
