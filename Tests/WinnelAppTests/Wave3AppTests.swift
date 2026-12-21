import AppKit
import Carbon
import Foundation
import UniformTypeIdentifiers
import XCTest
import WinnelCore
import WinnelPlatform
import WinnelStorage
@testable import WinnelApp

private final class Wave3MockAuth: DeviceAuthenticating, @unchecked Sendable {
    var available = true
    var nextResult: DeviceAuthResult = .authenticated
    func canAuthenticate() -> Bool { available }
    func authenticate(reason: String) async -> DeviceAuthResult { nextResult }
    func cancelActiveAuthentication() {}
}

private final class Wave3Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var released = false
    private var entered = false
    private var cont: CheckedContinuation<Void, Never>?
    private var enteredConts: [UUID: CheckedContinuation<Bool, Never>] = [:]

    func setArmed(_ value: Bool) {
        let waiters: [CheckedContinuation<Bool, Never>] = lock.withLock {
            armed = value
            if value { released = false; entered = false }
            let list = Array(enteredConts.values)
            enteredConts.removeAll()
            return list
        }
        for w in waiters { w.resume(returning: false) }
    }

    func waitUntilEntered(timeout: Duration = .seconds(10)) async -> Bool {
        guard !Task.isCancelled else { return false }
        let waiterID = UUID()
        let timeoutTask = Task {
            try? await Task.sleep(for: timeout)
            let timedOut: CheckedContinuation<Bool, Never>? = self.lock.withLock {
                self.enteredConts.removeValue(forKey: waiterID)
            }
            timedOut?.resume(returning: false)
        }
        defer { timeoutTask.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                let immediate: Bool? = lock.withLock {
                    if entered { return true }
                    if released || Task.isCancelled { return false }
                    enteredConts[waiterID] = c
                    return nil
                }
                if let immediate { c.resume(returning: immediate) }
            }
        } onCancel: {
            let canceled: CheckedContinuation<Bool, Never>? = self.lock.withLock {
                self.enteredConts.removeValue(forKey: waiterID)
            }
            canceled?.resume(returning: false)
        }
    }

    func requireEntered(
        timeout: Duration = .seconds(10),
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let ok = await waitUntilEntered(timeout: timeout)
        if !ok {
            release()
            XCTFail("Timed out waiting for synchronization gate to be entered", file: file, line: line)
        }
    }

    func waitIfArmed() async {
        let shouldWait: Bool = lock.withLock { armed && !released }
        guard shouldWait else { return }
        await withCheckedContinuation { c in
            let (alreadyReleased, waiters, notifyEntered): (Bool, [CheckedContinuation<Bool, Never>], Bool) = lock.withLock {
                if released {
                    let list = Array(enteredConts.values)
                    enteredConts.removeAll()
                    return (true, list, entered)
                }
                entered = true
                let list = Array(enteredConts.values)
                enteredConts.removeAll()
                cont = c
                return (false, list, true)
            }
            for w in waiters { w.resume(returning: notifyEntered) }
            if alreadyReleased { c.resume() }
        }
    }

    func release() {
        let (c, waiters, wasEntered): (CheckedContinuation<Void, Never>?, [CheckedContinuation<Bool, Never>], Bool) = lock.withLock {
            released = true
            let x = cont
            cont = nil
            let list = Array(enteredConts.values)
            enteredConts.removeAll()
            return (x, list, entered)
        }
        for w in waiters { w.resume(returning: wasEntered) }
        c?.resume()
    }
}

private actor StaticTestVaultKeys: VaultKeyProvider {
    private let bytes: Data
    init(bytes: Data) { self.bytes = bytes }
    func key(createIfMissing: Bool) -> Data? { bytes }
}

/// Custom `NSItemProvider` subclass enforcing Apple's SwiftUI `.onDrop` callback lifetime contract:
/// `loadDataRepresentation` MUST be invoked synchronously while `callbackActive` is `true`!
private final class CallbackLifetimeItemProvider: NSItemProvider, @unchecked Sendable {
    private let stateLock = NSLock()
    private var callbackActive = false
    private var requestedCount = 0
    private var requestedWhileActive = false
    private let payloadData: Data
    private let typeID: String

    init(typeIdentifier: String, data: Data) {
        self.typeID = typeIdentifier
        self.payloadData = data
        super.init()
        self.registerDataRepresentation(forTypeIdentifier: typeIdentifier, visibility: .all) { [weak self] completion in
            guard let self else { completion(nil, nil); return nil }
            let ok: Bool = self.stateLock.withLock {
                self.requestedCount += 1
                if self.callbackActive {
                    self.requestedWhileActive = true
                    return true
                }
                return false
            }
            if ok {
                completion(self.payloadData, nil)
            } else {
                completion(nil, NSError(domain: "CallbackLifetime", code: 1))
            }
            return nil
        }
    }

    func setCallbackActive(_ active: Bool) {
        stateLock.withLock { callbackActive = active }
    }

    var wasRequestedDuringCallback: Bool {
        stateLock.withLock { requestedWhileActive }
    }

    var totalRequests: Int {
        stateLock.withLock { requestedCount }
    }
}

final class Wave3AppTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            WinnelAutomationBridge.shared.resetRateLimiterForTesting()
        }
    }

    override func tearDown() {
        AutomationRevocationJournal.testBeforeRenameHook = nil
        DropShelfDragGate.beforeExternalCompletionHook = nil
        MainActor.assumeIsolated {
            WinnelAutomationBridge.shared.resetRateLimiterForTesting()
        }
        for dir in tempDirs {
            AutomationRevocationJournal.clear(for: dir)
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("winnel-wave3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: - Smart Auto-Stack Rules inside FIFO & RAM-only Mode

    @MainActor func testSmartAutoStackRoutesBeforeEvictionRespectsRAMOnlyGateAndClearsOnDeleteAll() async throws {
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let repo = try LibraryRepository(directory: dir, provider: keys)
        _ = try await repo.load(now: Date())

        let setupSnap = try await repo.mutate { state in
            let createdID = try state.createStack(name: "GitHub", itemIDs: [])
            state.settings.recentLimit = 1
            state.settings.autoStackRules = [
                AutoStackRule(
                    name: "GH Links",
                    kind: .url,
                    urlHostSuffix: "github.com",
                    targetStackID: createdID,
                    autoTags: ["github", "dev"]
                )
            ]
        }
        let stackID = try XCTUnwrap(setupSnap.state.stacks.first?.id)

        // Capture a matching URL followed by a non-matching copy with recentLimit = 1.
        // The auto-stacked clip must survive count eviction and carry auto-tags!
        let ghPayload = ClipPayload(representations: [
            .init(type: "public.url", data: Data("https://github.com/madeordinary/winnel".utf8)),
            .init(type: "public.utf8-plain-text", data: Data("https://github.com/madeordinary/winnel".utf8))
        ])
        let s1 = try await repo.ingest(ghPayload, source: .init(), now: Date(), sessionIDs: [])
        let ghID = try XCTUnwrap(s1.state.lastUserCopyID)
        XCTAssertEqual(s1.state.stacks.first(where: { $0.id == stackID })?.memberships.map(\.itemID), [ghID])
        XCTAssertEqual(s1.state.items.first(where: { $0.id == ghID })?.effectiveTags, ["github", "dev"])

        let ordinary = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("ordinary".utf8))])
        let s2 = try await repo.ingest(ordinary, source: .init(), now: Date().addingTimeInterval(1), sessionIDs: [])
        XCTAssertTrue(s2.state.items.contains(where: { $0.id == ghID }), "Auto-stacked item must be protected from recentLimit eviction")

        // RAM-only mode: disabled by default (zero disk persistence, stays unstacked).
        _ = try await repo.mutate { state in
            state.settings.retention = .ramOnly
            state.settings.allowAutoStackInRAMOnly = false
        }
        let gh2 = ClipPayload(representations: [
            .init(type: "public.url", data: Data("https://docs.github.com/en".utf8)),
            .init(type: "public.utf8-plain-text", data: Data("https://docs.github.com/en".utf8))
        ])
        let ramSnap1 = try await repo.ingest(gh2, source: .init(), now: Date().addingTimeInterval(2), sessionIDs: [])
        let gh2ID = try XCTUnwrap(ramSnap1.state.lastUserCopyID)
        XCTAssertFalse(ramSnap1.state.savedIDs.contains(gh2ID), "Auto-stack rules must stay OFF in RAM-only mode unless allowAutoStackInRAMOnly is enabled")

        // Enable allowAutoStackInRAMOnly -> matching capture persists encrypted into target stack!
        _ = try await repo.mutate { state in
            state.settings.allowAutoStackInRAMOnly = true
        }
        let gh3 = ClipPayload(representations: [
            .init(type: "public.url", data: Data("https://gist.github.com/test".utf8)),
            .init(type: "public.utf8-plain-text", data: Data("https://gist.github.com/test".utf8))
        ])
        let ramSnap2 = try await repo.ingest(gh3, source: .init(), now: Date().addingTimeInterval(3), sessionIDs: [])
        let gh3ID = try XCTUnwrap(ramSnap2.state.lastUserCopyID)
        XCTAssertTrue(ramSnap2.state.savedIDs.contains(gh3ID), "Auto-stack in RAM-only mode persists matching item when explicitly allowed")
        XCTAssertTrue(ramSnap2.state.persistentSnapshot().items.contains(where: { $0.id == gh3ID }))

        // Delete All Data clears user-authored autoStackRules.
        let resetSnap = try await repo.reset(pausingCapture: true)
        XCTAssertNil(resetSnap.state.settings.autoStackRules)
    }

    // MARK: - Ephemeral Drop Shelf, Lifecycle Clears, Secret Rules & Atomic Batch Capacity

    @MainActor func testDropShelfClearsOnSleepWithoutVaultLockPurgesDeletedItemsAndRetainsOnStorageFull() async throws {
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let repo = try LibraryRepository(directory: dir, provider: keys)
        _ = try await repo.load(now: Date())
        let board = NSPasteboard(name: .init("org.madeordinary.winnel.w3shelf.\(UUID().uuidString)"))
        let auth = Wave3MockAuth()
        let model = AppModel(fixtureMode: true, repository: repo, pasteboard: board, deviceAuthenticator: auth)

        let p1 = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("existing clip".utf8))])
        let s1 = try await repo.ingest(p1, source: .init(), now: Date(), sessionIDs: [])
        let existingID = try XCTUnwrap(s1.state.lastUserCopyID)
        let stagingSnap = try await repo.mutate { state in
            _ = try state.createStack(name: "Staging", itemIDs: [])
            state.settings.enabledSecretIgnorePresets = [SecretIgnorePreset.awsAccessKeys.rawValue]
        }
        let stackID = try XCTUnwrap(stagingSnap.state.stacks.first?.id)
        model.retryStorage()
        for _ in 0..<200 where model.state.stacks.isEmpty { try await Task.sleep(for: .milliseconds(5)) }

        // Secret ignore rule blocks staging matching external payloads.
        let secretPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("AKIAIOSFODNN7EXAMPLE".utf8))])
        let secretBytes = try JSONEncoder().encode(secretPayload).count
        XCTAssertFalse(model.stageExternalPayloadToDropShelf(secretPayload, serializedByteCount: secretBytes))
        XCTAssertTrue(model.dropShelf.isEmpty)

        // Stage both an external payload and a library clip.
        let extPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("dropped note".utf8))])
        let extBytes = try JSONEncoder().encode(extPayload).count
        XCTAssertTrue(model.stageExternalPayloadToDropShelf(extPayload, serializedByteCount: extBytes, title: "Dropped"))
        model.stageLibraryItemsToDropShelf([existingID])
        XCTAssertEqual(model.dropShelf.entries.count, 2)

        let shelfGenBefore = model.dropShelfGeneration
        let extEntryID = try XCTUnwrap(model.dropShelf.entries.first?.id)
        XCTAssertTrue(DropShelfDragGate.shared.isAuthorized(entryID: extEntryID, generation: shelfGenBefore))

        // Deleting the library clip immediately purges ONLY its shelf reference while keeping external item.
        model.deleteEverywhere(existingID)
        await model.waitForPendingMutations()
        XCTAssertEqual(model.dropShelf.entries.count, 1)
        XCTAssertEqual(model.dropShelf.entries.first?.id, extEntryID)

        // Sleep / lifecycle suspension clears ALL shelf entries EVEN when vaultLockEnabled == false!
        XCTAssertFalse(model.state.settings.effectiveVaultLockEnabled)
        model.handleLifecycleSuspension(screenLocked: false)
        XCTAssertTrue(model.dropShelf.isEmpty, "Drop Shelf must clear ALL external & library entries on sleep even when vaultLockEnabled == false")
        XCTAssertFalse(DropShelfDragGate.shared.isAuthorized(entryID: extEntryID, generation: shelfGenBefore), "DropShelfDragGate must revoke in-flight drags on sleep")
        model.endSuspensionFromUser()

        // Re-stage and save atomically to stack; lastUserCopyID must remain unchanged.
        let freshCopy = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("latest copy".utf8))])
        let s2 = try await repo.ingest(freshCopy, source: .init(), now: Date().addingTimeInterval(2), sessionIDs: [])
        let latestCopyID = try XCTUnwrap(s2.state.lastUserCopyID)
        model.retryStorage()
        for _ in 0..<200 where model.state.lastUserCopyID != latestCopyID { try await Task.sleep(for: .milliseconds(5)) }

        XCTAssertTrue(model.stageExternalPayloadToDropShelf(extPayload, serializedByteCount: extBytes, title: "Dropped"))
        model.saveDropShelf(intoStackID: stackID)
        await model.waitForPendingMutations()
        XCTAssertTrue(model.dropShelf.isEmpty, "Successful save clears saved entries from Drop Shelf")
        XCTAssertEqual(model.state.stacks.first(where: { $0.id == stackID })?.memberships.count, 1)
        XCTAssertEqual(model.state.lastUserCopyID, latestCopyID, "Saving Drop Shelf must NEVER overwrite lastUserCopyID")

        // Insufficient disk capacity rejects cleanly while RETAINING Drop Shelf entries intact!
        let tightDir = try makeDirectory()
        let tightKeys = FixtureVaultKeys()
        let tightRepo = try LibraryRepository(
            directory: tightDir,
            provider: tightKeys,
            vaultLimits: VaultLimits(payloadBytes: 1024 * 1024, manifestBytes: 1024 * 1024, totalBytes: 2_000)
        )
        _ = try await tightRepo.load(now: Date())
        let tightModel = AppModel(
            fixtureMode: true,
            repository: tightRepo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3tight.\(UUID().uuidString)"))
        )
        let tightBeforeAccessGen = tightModel.accessGeneration
        tightModel.retryStorage()
        for _ in 0..<200 where tightModel.accessGeneration == tightBeforeAccessGen {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(tightModel.libraryReady)
        let largePayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(repeating: 0x41, count: 4_000))])
        let largeBytes = try JSONEncoder().encode(largePayload).count
        XCTAssertTrue(tightModel.stageExternalPayloadToDropShelf(largePayload, serializedByteCount: largeBytes, title: "Too Large For Disk"))
        tightModel.saveDropShelf(intoStackID: nil)
        await tightModel.waitForPendingMutations()
        XCTAssertEqual(tightModel.dropShelf.entries.count, 1, "Failed save due to storageLimit must RETAIN Drop Shelf items intact")
        XCTAssertTrue(
            tightModel.dropShelfFeedback?.localizedCaseInsensitiveContains("storage") == true
                || tightModel.dropShelfFeedback?.localizedCaseInsensitiveContains("capacity") == true,
            "Expected storage/capacity feedback, got \(String(describing: tightModel.dropShelfFeedback))"
        )
    }

    // MARK: - Copy as Code Block

    @MainActor func testCopyAsCodeBlockUsesFullPayloadWithAdaptiveFenceAndSelfWriteMarker() async throws {
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let repo = try LibraryRepository(directory: dir, provider: keys)
        _ = try await repo.load(now: Date())
        let board = NSPasteboard(name: .init("org.madeordinary.winnel.w3code.\(UUID().uuidString)"))
        let model = AppModel(fixtureMode: true, repository: repo, pasteboard: board)

        let body = "```swift\nlet value = 1\n```\n" + String(repeating: "a", count: 38_000)
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(body.utf8))])
        let snap = try await repo.ingest(payload, source: .init(), now: Date(), sessionIDs: [])
        let id = try XCTUnwrap(snap.state.lastUserCopyID)
        model.retryStorage()
        for _ in 0..<200 where model.state.items.isEmpty { try await Task.sleep(for: .milliseconds(5)) }

        model.copyAsCodeBlock(id)
        await model.waitForContentOperations()

        let written = try XCTUnwrap(board.string(forType: .string))
        XCTAssertTrue(written.hasPrefix("````"))
        XCTAssertTrue(written.hasSuffix("\n````"))
        XCTAssertTrue(written.contains(body), "Copy as Code Block must copy the FULL payload, never a 32 KiB preview excerpt")
        XCTAssertNotNil(board.data(forType: NSPasteboard.PasteboardType("com.madeordinary.winnel.own-write")))
    }

    // MARK: - Consent-Gated Local Automation (.sdef + WinnelAutomationBridge)

    @MainActor func testSDEFValidationAndFourGranularPostCommitAutomationConsentGates() async throws {
        // 1. Validate packaging/automation/Winnel.sdef XML and command class names.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sdefURL = repoRoot.appendingPathComponent("packaging/automation/Winnel.sdef")
        let sdefData = try Data(contentsOf: sdefURL)
        let doc = try XMLDocument(data: sdefData, options: [])
        let xmlString = doc.xmlString
        for className in [
            "WinnelPauseCaptureCommand",
            "WinnelResumeCaptureCommand",
            "WinnelSaveTextCommand",
            "WinnelCopyLatestClipCommand",
            "WinnelRunSnippetCommand",
            "WinnelSearchClipsCommand"
        ] {
            XCTAssertTrue(xmlString.contains(className), "Winnel.sdef must declare \(className)")
        }

        // 2. Set up live AppModel + gated repository to test post-commit consent, lock, rate limit & secrets.
        WinnelAutomationBridge.shared.resetRateLimiterForTesting()
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let gate = Wave3Gate()
        let repo = try LibraryRepository(directory: dir, provider: keys, beforeMutation: { await gate.waitIfArmed() })
        _ = try await repo.load(now: Date())
        let board = NSPasteboard(name: .init("org.madeordinary.winnel.w3auto.\(UUID().uuidString)"))
        let auth = Wave3MockAuth()
        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: board,
            monitorPermissionStatus: { .allowed },
            deviceAuthenticator: auth
        )
        let initialClip = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("searchable alpha clip".utf8))])
        let s1 = try await repo.ingest(initialClip, source: .init(), now: Date(), sessionIDs: [])
        let initialID = try XCTUnwrap(s1.state.lastUserCopyID)
        let autoSetupSnap = try await repo.mutate { state in
            _ = try state.createStack(name: "Inbox", itemIDs: [])
            state.settings.captureEnabled = true
            state.settings.onboardingComplete = true
            state.settings.enabledSecretIgnorePresets = [SecretIgnorePreset.awsAccessKeys.rawValue]
            let now = Date()
            state.snippets = [
                SavedSnippet(title: "Plain Greeting", body: "Hello from Winnel", createdAt: now),
                SavedSnippet(title: "Interactive Prompt", body: "Hi {{prompt:Name}}", createdAt: now)
            ]
        }
        let stackID = try XCTUnwrap(autoSetupSnap.state.stacks.first?.id)
        model.retryStorage()
        for _ in 0..<200 where model.state.stacks.isEmpty { try await Task.sleep(for: .milliseconds(5)) }

        // All 4 automation gates default to OFF -> every command fails closed with .consentDisabled!
        if case .failure(let code, _) = await model.automationPauseCapture(minutes: 15) {
            XCTAssertEqual(code, .consentDisabled)
        } else { XCTFail("pause capture must fail when automationControlEnabled is OFF") }
        if case .failure(let code, _) = await model.automationSaveText("hi", intoStackNamed: nil) {
            XCTAssertEqual(code, .consentDisabled)
        } else { XCTFail("save text must fail when automationWriteEnabled is OFF") }
        if case .failure(let code, _) = await model.automationCopyLatestClip() {
            XCTAssertEqual(code, .consentDisabled)
        } else { XCTFail("copy latest clip must fail when automationClipboardEnabled is OFF") }
        if case .failure(let code, _) = await model.automationSearchClips(query: "alpha", limit: 10) {
            XCTAssertEqual(code, .consentDisabled)
        } else { XCTFail("search clips must fail when automationReadEnabled is OFF") }

        // Post-commit activation: while enable write is held inside FIFO, automation MUST STILL be denied!
        gate.setArmed(true)
        model.updateSettings {
            $0.automationControlEnabled = true
            $0.automationWriteEnabled = true
            $0.automationClipboardEnabled = true
            $0.automationReadEnabled = true
        }
        await gate.requireEntered()
        if case .failure(let code, _) = await model.automationSearchClips(query: "alpha", limit: 10) {
            XCTAssertEqual(code, .consentDisabled, "Privilege-granting automation toggle must NOT activate before disk commit")
        } else { XCTFail("Uncommitted automation toggle must not authorize search") }
        gate.release()
        await model.waitForSettingsWrite()

        // After commit, all 4 authorized operations succeed!
        let searchOutcome = await model.automationSearchClips(query: "alpha", limit: 10)
        if case .success(let json) = searchOutcome {
            XCTAssertTrue(json.contains(initialID.uuidString))
        } else { XCTFail("Expected search success, got \(searchOutcome)") }

        // Secret ignore rule blocks automation save text!
        if case .failure(let code, _) = await model.automationSaveText("AKIAIOSFODNN7EXAMPLE", intoStackNamed: "Inbox") {
            XCTAssertEqual(code, .secretBlocked)
        } else { XCTFail("Secret text must be blocked by automation save text") }

        // Ordinary automation save text inserts into target stack without changing lastUserCopyID.
        let saveOutcome = await model.automationSaveText("automated note", intoStackNamed: "Inbox")
        if case .success(let savedUUID) = saveOutcome {
            XCTAssertNotNil(UUID(uuidString: savedUUID))
            XCTAssertEqual(model.state.stacks.first(where: { $0.id == stackID })?.memberships.count, 1)
            XCTAssertEqual(model.state.lastUserCopyID, initialID, "automationSaveText must NEVER overwrite lastUserCopyID")
        } else { XCTFail("Expected save success, got \(saveOutcome)") }

        // Copy latest clip & Run snippet (and reject interactive prompt snippet).
        if case .success = await model.automationCopyLatestClip() {
            XCTAssertNotNil(board.data(forType: NSPasteboard.PasteboardType("com.madeordinary.winnel.own-write")))
        } else { XCTFail("Expected copy latest clip success") }

        if case .success = await model.automationRunSnippet(named: "Plain Greeting") {
            XCTAssertEqual(board.string(forType: .string), "Hello from Winnel")
        } else { XCTFail("Expected run snippet success") }

        if case .failure(let code, _) = await model.automationRunSnippet(named: "Interactive Prompt") {
            XCTAssertEqual(code, .interactivePromptUnsupported)
        } else { XCTFail("Interactive prompt snippet must fail headlessly") }

        // Lock Winnel: pause capture STILL succeeds, while resume/save/copy/snippet/search ALL fail with .libraryLocked!
        let lockOK = await model.setVaultLockEnabled(true)
        XCTAssertTrue(lockOK)
        model.lockLibrary()
        XCTAssertTrue(model.isLibraryLocked)

        if case .success = await model.automationPauseCapture(minutes: 15) {
            // Allowed while locked!
        } else { XCTFail("pause capture must be allowed while locked when automationControlEnabled is ON") }
        if case .failure(let code, _) = await model.automationResumeCapture() { XCTAssertEqual(code, .libraryLocked) } else { XCTFail() }
        if case .failure(let code, _) = await model.automationSaveText("blocked", intoStackNamed: nil) { XCTAssertEqual(code, .libraryLocked) } else { XCTFail() }
        if case .failure(let code, _) = await model.automationCopyLatestClip() { XCTAssertEqual(code, .libraryLocked) } else { XCTFail() }
        if case .failure(let code, _) = await model.automationRunSnippet(named: "Plain Greeting") { XCTAssertEqual(code, .libraryLocked) } else { XCTFail() }
        if case .failure(let code, _) = await model.automationSearchClips(query: "alpha", limit: 10) { XCTAssertEqual(code, .libraryLocked) } else { XCTFail() }

        // Unlock & verify 30/min rate limit on save text (2 calls already recorded above:
        // 1 secret-blocked + 1 successful -> next 28 succeed, 31st fails with .rateLimited).
        await model.unlockLibrary()
        XCTAssertFalse(model.isLibraryLocked)
        for i in 0..<28 {
            let outcome = await model.automationSaveText("rate-\(i)", intoStackNamed: nil)
            guard case .success = outcome else { XCTFail("Call \(i + 3) should succeed: \(outcome)"); return }
        }
        if case .failure(let code, _) = await model.automationSaveText("rate-overflow", intoStackNamed: nil) {
            XCTAssertEqual(code, .rateLimited, "31st save text within 60 seconds must hit rate limit")
        } else { XCTFail("31st save text must fail with .rateLimited") }
    }

    // MARK: - R1 Regression: Live NSItemProvider RTF Secrets, In-Flight 64 MiB Budget, Overlapping Drops, Reorder & All-or-Nothing Stack Drops

    @MainActor func testLiveProviderRTFSecretsInFlightBudgetOverlappingDropsReorderAndAllOrNothingStackDrops() async throws {
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let repo = try LibraryRepository(directory: dir, provider: keys)
        _ = try await repo.load(now: Date())
        let board = NSPasteboard(name: .init("org.madeordinary.winnel.w3r1drop.\(UUID().uuidString)"))
        let model = AppModel(fixtureMode: true, repository: repo, pasteboard: board)

        let seedClip = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("original occurrence".utf8))])
        let s1 = try await repo.ingest(seedClip, source: .init(), now: Date(), sessionIDs: [])
        let seedID = try XCTUnwrap(s1.state.lastUserCopyID)
        let setupSnap = try await repo.mutate { state in
            _ = try state.createStack(name: "DropTarget", itemIDs: [])
            state.settings.enabledSecretIgnorePresets = [SecretIgnorePreset.awsAccessKeys.rawValue]
        }
        let stackID = try XCTUnwrap(setupSnap.state.stacks.first?.id)
        model.retryStorage()
        for _ in 0..<200 where model.state.stacks.isEmpty { try await Task.sleep(for: .milliseconds(5)) }

        // 1. RTF-only secret AND mixed (innocuous plain text + secret RTF) AND unsafe RTF are all blocked via real NSItemProvider!
        let rtfOnlySecret = NSItemProvider()
        let rtfSecretBytes = Data(#"{\rtf1\ansi AKIAIOSFODNN7EXAMPLE}"#.utf8)
        rtfOnlySecret.registerDataRepresentation(forTypeIdentifier: UTType.rtf.identifier, visibility: .all) { cb in
            cb(rtfSecretBytes, nil); return nil
        }
        model.handleDropShelfProviders([rtfOnlySecret])
        await model.waitForDropShelfLoads()
        XCTAssertTrue(model.dropShelf.isEmpty, "RTF-only secret drop must be blocked")

        let mixedSecret = NSItemProvider()
        mixedSecret.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data("totally harmless visible text".utf8), nil); return nil
        }
        mixedSecret.registerDataRepresentation(forTypeIdentifier: UTType.rtf.identifier, visibility: .all) { cb in
            cb(rtfSecretBytes, nil); return nil
        }
        model.handleDropShelfProviders([mixedSecret])
        await model.waitForDropShelfLoads()
        XCTAssertTrue(model.dropShelf.isEmpty, "Mixed innocuous text + secret RTF drop must be blocked")

        // FIFO defense-in-depth also blocks raw RTF secrets directly in `insertExplicitBatch`.
        let rawRTFSecretPayload = ClipPayload(representations: [
            .init(type: "public.utf8-plain-text", data: Data("innocuous".utf8)),
            .init(type: "public.rtf", data: rtfSecretBytes)
        ])
        do {
            _ = try await repo.insertExplicitBatch([.external(payload: rawRTFSecretPayload, source: .init())], intoStackID: stackID, now: Date())
            XCTFail("insertExplicitBatch must block secret inside public.rtf inside FIFO")
        } catch DropShelfError.secretMatched {
            // Expected!
        }

        let unsafeRTF = NSItemProvider()
        unsafeRTF.registerDataRepresentation(forTypeIdentifier: UTType.rtf.identifier, visibility: .all) { cb in
            cb(Data(#"{\rtf1\ansi {\object evil}}"#.utf8), nil); return nil
        }
        model.handleDropShelfProviders([unsafeRTF])
        await model.waitForDropShelfLoads()
        XCTAssertTrue(model.dropShelf.isEmpty, "Unsafe RTF with \\object must be rejected")

        // 2. Overlapping drops reserve real in-flight bytes and BOTH stage without dropping the slower one!
        let dropGate = Wave3Gate()
        dropGate.setArmed(true)
        let delayedProvider = NSItemProvider()
        delayedProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            Task {
                await dropGate.waitIfArmed()
                cb(Data("slow drop".utf8), nil)
            }
            return nil
        }
        let fastProvider = NSItemProvider()
        fastProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data("fast drop".utf8), nil); return nil
        }
        model.handleDropShelfProviders([delayedProvider])
        await dropGate.requireEntered()
        XCTAssertGreaterThan(model.dropShelf.reservedInFlightBytes, 0, "In-flight drop must reserve real byte budget")
        XCTAssertEqual(model.dropShelf.reservedInFlightCount, 1)

        // Drop a second provider while the first is suspended.
        model.handleDropShelfProviders([fastProvider])
        for _ in 0..<200 where model.dropShelf.entries.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.dropShelf.entries.count, 1)

        dropGate.release()
        await model.waitForDropShelfLoads()
        XCTAssertEqual(model.dropShelf.entries.count, 2, "Overlapping drop must NOT be discarded when another drop bumps shelf generation")
        XCTAssertEqual(model.dropShelf.reservedInFlightBytes, 0)
        XCTAssertEqual(model.dropShelf.reservedInFlightCount, 0)

        // 3. Own-process DropShelfReorderPayload reorders rows without view state, while external drops onto a row still stage.
        let firstID = model.dropShelf.entries[0].id
        let secondID = model.dropShelf.entries[1].id
        let reorderBytes = try JSONEncoder().encode(DropShelfReorderPayload(entryID: firstID, shelfGeneration: model.dropShelfGeneration))
        let reorderProvider = NSItemProvider()
        reorderProvider.registerDataRepresentation(forTypeIdentifier: DropShelfReorderPayload.contentType.identifier, visibility: .ownProcess) { cb in
            cb(reorderBytes, nil); return nil
        }
        model.handleDropShelfRowProviders([reorderProvider], targetEntryID: secondID)
        await model.waitForDropShelfLoads()
        XCTAssertEqual(model.dropShelf.entries.map(\.id), [secondID, firstID])

        let rowExternalProvider = NSItemProvider()
        rowExternalProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data("external dropped onto row".utf8), nil); return nil
        }
        model.handleDropShelfRowProviders([rowExternalProvider], targetEntryID: firstID)
        await model.waitForDropShelfLoads()
        XCTAssertEqual(model.dropShelf.entries.count, 3, "External drop onto a row must stage cleanly instead of being swallowed")

        // 4. Lifecycle clear cancels suspended provider loads so late bytes never enter the shelf!
        let cancelGate = Wave3Gate()
        cancelGate.setArmed(true)
        let canceledProvider = NSItemProvider()
        canceledProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            Task {
                await cancelGate.waitIfArmed()
                cb(Data("must not arrive after sleep".utf8), nil)
            }
            return nil
        }
        model.handleDropShelfProviders([canceledProvider])
        await cancelGate.requireEntered()
        model.clearDropShelfForLifecycle(hidePanel: true)
        cancelGate.release()
        await model.waitForDropShelfLoads()
        XCTAssertTrue(model.dropShelf.isEmpty, "Canceled in-flight drop must never stage after lifecycle clear")
        XCTAssertEqual(model.dropShelf.reservedInFlightBytes, 0)

        // 5. Internal drag carries exact occurrence token; re-copying the item invalidates a stale drag!
        let seedItem = try XCTUnwrap(model.state.items.first(where: { $0.id == seedID }))
        let staleDrag = model.dragPayload(for: seedItem)
        let staleDragBytes = try JSONEncoder().encode(staleDrag)
        // Re-copy identical text to bump occurrenceRevision.
        _ = try await repo.ingest(seedClip, source: .init(), now: Date().addingTimeInterval(5), sessionIDs: [])
        model.retryStorage()
        for _ in 0..<200 where model.state.items.first(where: { $0.id == seedID })?.occurrenceToken == seedItem.occurrenceToken {
            try await Task.sleep(for: .milliseconds(5))
        }
        let staleDragProvider = NSItemProvider()
        staleDragProvider.registerDataRepresentation(forTypeIdentifier: WinnelItemDragID.dragContentType.identifier, visibility: .ownProcess) { cb in
            cb(staleDragBytes, nil); return nil
        }
        model.handleDropShelfProviders([staleDragProvider])
        await model.waitForDropShelfLoads()
        XCTAssertTrue(model.dropShelf.isEmpty, "Stale occurrence internal drag must be rejected")

        // 6. Direct stack drop (`handleStackDropProviders`) is all-or-nothing: valid + oversized OR > 32 providers rejects the whole batch!
        let smallValid = NSItemProvider()
        smallValid.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data("valid member".utf8), nil); return nil
        }
        model.updateSettings { $0.captureByteLimit = 512 }
        await model.waitForSettingsWrite()

        let oversizedDrop = NSItemProvider()
        oversizedDrop.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data(repeating: 0x42, count: 2_048), nil); return nil
        }
        model.handleStackDropProviders([smallValid, oversizedDrop], intoStackID: stackID)
        await model.waitForDropShelfLoads()
        await model.waitForPendingMutations()
        XCTAssertEqual(model.state.stacks.first(where: { $0.id == stackID })?.memberships.count, 0, "Oversized item in batch must reject entire stack drop (no partial commit)")
        XCTAssertNil(model.recoveryMessage, "Rejected oversized drop must NOT enter recovery or pause capture")

        let thirtyThree = (0..<33).map { i -> NSItemProvider in
            let p = NSItemProvider()
            p.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
                cb(Data("item-\(i)".utf8), nil); return nil
            }
            return p
        }
        model.handleStackDropProviders(thirtyThree, intoStackID: stackID)
        await model.waitForDropShelfLoads()
        await model.waitForPendingMutations()
        XCTAssertEqual(model.state.stacks.first(where: { $0.id == stackID })?.memberships.count, 0, ">32 providers must reject entire stack drop")

        // 7. Lowering captureByteLimit after staging a shelf item rejects `saveDropShelf` cleanly WITHOUT pausing capture / entering recovery!
        model.updateSettings { $0.captureByteLimit = 8_192 }
        await model.waitForSettingsWrite()
        let mediumPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(repeating: 0x43, count: 2_000))])
        let mediumBytes = try JSONEncoder().encode(mediumPayload).count
        XCTAssertTrue(model.stageExternalPayloadToDropShelf(mediumPayload, serializedByteCount: mediumBytes))
        model.updateSettings { $0.captureByteLimit = 512 }
        await model.waitForSettingsWrite()
        model.saveDropShelf(intoStackID: stackID)
        await model.waitForPendingMutations()
        XCTAssertEqual(model.dropShelf.entries.count, 1, "captureTooLarge on saveDropShelf must retain shelf items")
        XCTAssertNil(model.recoveryMessage, "captureTooLarge on saveDropShelf must NOT enter storage recovery")
    }

    // MARK: - R1 Regression: Atomic Create & Save, Save-to-History Protection, Clear Recent Purge & Concurrent Shelf Saves

    @MainActor func testAtomicCreateAndSaveHistoryProtectionAndClearRecentShelfPurge() async throws {
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let repo = try LibraryRepository(directory: dir, provider: keys)
        _ = try await repo.load(now: Date())
        let board = NSPasteboard(name: .init("org.madeordinary.winnel.w3r1atomic.\(UUID().uuidString)"))
        let model = AppModel(fixtureMode: true, repository: repo, pasteboard: board)

        let p1 = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("pinned recent clip".utf8))])
        let s1 = try await repo.ingest(p1, source: .init(), now: Date(), sessionIDs: [])
        let pinnedID = try XCTUnwrap(s1.state.lastUserCopyID)
        _ = try await repo.mutate { state in
            _ = try state.setPinned(pinnedID, true, now: Date())
            state.settings.recentLimit = 1
        }
        model.retryStorage()
        for _ in 0..<200 where model.state.items.isEmpty { try await Task.sleep(for: .milliseconds(5)) }

        // 1. Pinned clip staged while `isRecent == true` MUST be purged when Clear Recent runs!
        model.stageLibraryItemsToDropShelf([pinnedID])
        XCTAssertEqual(model.dropShelf.entries.count, 1)
        let entryBeforeClear = try XCTUnwrap(model.dropShelf.entries.first?.id)
        let genBeforeClear = model.dropShelfGeneration
        XCTAssertTrue(DropShelfDragGate.shared.isAuthorized(entryID: entryBeforeClear, generation: genBeforeClear))

        model.clearRecent()
        await model.waitForPendingMutations()
        XCTAssertTrue(model.dropShelf.isEmpty, "Clear Recent must purge a pinned clip that was staged while recent")
        XCTAssertFalse(DropShelfDragGate.shared.isAuthorized(entryID: entryBeforeClear, generation: genBeforeClear))

        // Deliberately staging the surviving saved-only pinned clip AFTER Clear Recent works and stays staged!
        model.stageLibraryItemsToDropShelf([pinnedID])
        XCTAssertEqual(model.dropShelf.entries.count, 1)
        XCTAssertFalse(model.dropShelf.entries[0].stagedLibraryWasRecent)
        model.clearDropShelf()

        // 2. Save to History with `recentLimit = 1` + existing recent item + external item rejects atomically without deleting the original!
        let unsavedCopy = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("unsaved recent".utf8))])
        let s2 = try await repo.ingest(unsavedCopy, source: .init(), now: Date().addingTimeInterval(2), sessionIDs: [])
        let unsavedID = try XCTUnwrap(s2.state.lastUserCopyID)
        model.retryStorage()
        for _ in 0..<200 where model.state.lastUserCopyID != unsavedID { try await Task.sleep(for: .milliseconds(5)) }

        model.stageLibraryItemsToDropShelf([unsavedID])
        let ext = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("second recent".utf8))])
        let extBytes = try JSONEncoder().encode(ext).count
        XCTAssertTrue(model.stageExternalPayloadToDropShelf(ext, serializedByteCount: extBytes))
        XCTAssertEqual(model.dropShelf.entries.count, 2)

        model.saveDropShelf(intoStackID: nil)
        await model.waitForPendingMutations()
        XCTAssertEqual(model.dropShelf.entries.count, 2, "Rejected Save to History must retain staged entries")
        XCTAssertTrue(model.state.items.contains(where: { $0.id == unsavedID && $0.isRecent }), "Original staged recent clip must NOT be evicted")
        XCTAssertEqual(model.state.lastUserCopyID, unsavedID)

        // 3. Atomic Create & Save: when batch fails (e.g. secret rule added after staging), ZERO orphan stack is created!
        let secretCandidate = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("AKIAIOSFODNN7EXAMPLE".utf8))])
        let secretCandidateBytes = try JSONEncoder().encode(secretCandidate).count
        model.clearDropShelf()
        XCTAssertTrue(model.stageExternalPayloadToDropShelf(secretCandidate, serializedByteCount: secretCandidateBytes))
        model.updateSettings { $0.enabledSecretIgnorePresets = [SecretIgnorePreset.awsAccessKeys.rawValue] }
        await model.waitForSettingsWrite()

        let stackCountBefore = model.state.stacks.count
        model.saveDropShelfToNewStack(named: "ShouldNeverExist")
        await model.waitForPendingMutations()
        XCTAssertEqual(model.state.stacks.count, stackCountBefore, "Failed Create & Save must leave ZERO orphan stacks")
        XCTAssertEqual(model.dropShelf.entries.count, 1)

        // Atomic Create & Save succeeds in one transaction on valid shelf entries!
        model.clearDropShelf()
        XCTAssertTrue(model.stageExternalPayloadToDropShelf(ext, serializedByteCount: extBytes))
        model.saveDropShelfToNewStack(named: "AtomicBatchStack")
        await model.waitForPendingMutations()
        XCTAssertTrue(model.dropShelf.isEmpty)
        let created = try XCTUnwrap(model.state.stacks.first(where: { $0.name == "AtomicBatchStack" }))
        XCTAssertEqual(created.memberships.count, 1)

        // 4. Post-commit GC warning (`VaultError.garbageCollectionFailed`): manifest committed, so
        // `saveDropShelf` MUST still clear the committed shelf entries so retry cannot duplicate them!
        let gcDir = try makeDirectory()
        let gcKeys = FixtureVaultKeys()
        do {
            let setupRepo = try LibraryRepository(directory: gcDir, provider: gcKeys)
            _ = try await setupRepo.load(now: Date())
            _ = try await setupRepo.mutate { state in _ = try state.createStack(name: "GCStack", itemIDs: []) }
        }
        let gcRepo = try LibraryRepository(directory: gcDir, provider: gcKeys, vaultFailureInjector: { stage in
            if stage == .afterManifestRename { throw VaultError.garbageCollectionFailed }
        })
        let gcLoaded = try await gcRepo.load(now: Date())
        let gcStackID = try XCTUnwrap(gcLoaded.state.stacks.first?.id)
        let gcModel = AppModel(
            fixtureMode: true,
            repository: gcRepo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r1gc.\(UUID().uuidString)"))
        )
        gcModel.retryStorage()
        for _ in 0..<200 where gcModel.state.stacks.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(gcModel.stageExternalPayloadToDropShelf(ext, serializedByteCount: extBytes))
        gcModel.saveDropShelf(intoStackID: gcStackID)
        await gcModel.waitForPendingMutations()
        XCTAssertTrue(gcModel.dropShelf.isEmpty, "Committed shelf entries must clear even when post-commit GC warns")
        XCTAssertEqual(gcModel.recoveryKind, .cleanupFailed)
        XCTAssertEqual(gcModel.state.stacks.first(where: { $0.id == gcStackID })?.memberships.count, 1)
    }

    // MARK: - R1 Regression: Automation FIFO Revocation, OFF->ON Generations, writeIfUnchanged, Ambiguous Titles & Bridge Suspend/Resume

    @MainActor func testAutomationFIFORevocationOffOnGenerationClipboardSafetyAmbiguousTargetsAndBridge() async throws {
        WinnelAutomationBridge.shared.resetRateLimiterForTesting()
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let readGate = Wave3Gate()
        let mutationGate = Wave3Gate()
        let repo = try LibraryRepository(
            directory: dir,
            provider: keys,
            beforePayloadRead: { _ in await readGate.waitIfArmed() },
            beforeMutation: { await mutationGate.waitIfArmed() }
        )
        _ = try await repo.load(now: Date())
        let board = NSPasteboard(name: .init("org.madeordinary.winnel.w3r1auto.\(UUID().uuidString)"))
        let auth = Wave3MockAuth()
        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: board,
            monitorPermissionStatus: { .allowed },
            deviceAuthenticator: auth
        )

        // Seed long item (forces payload read during search) + duplicate stack names + duplicate snippet titles + clipboard snippet.
        let longClip = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data((String(repeating: "x", count: 3_000) + " ZETA_TOKEN").utf8))])
        _ = try await repo.ingest(longClip, source: .init(), now: Date(), sessionIDs: [])
        _ = try await repo.mutate { state in
            _ = try state.createStack(name: "DupStack", itemIDs: [])
            _ = try state.createStack(name: "DupStack", itemIDs: [])
            state.settings.captureEnabled = true
            state.settings.onboardingComplete = true
            state.settings.automationControlEnabled = true
            state.settings.automationWriteEnabled = true
            state.settings.automationClipboardEnabled = true
            state.settings.automationReadEnabled = true
            let now = Date()
            state.snippets = [
                SavedSnippet(title: "DupSnip", body: "one", createdAt: now),
                SavedSnippet(title: "DupSnip", body: "two", createdAt: now),
                SavedSnippet(title: "ClipEcho", body: "ECHO:{{clipboard}}", createdAt: now),
                SavedSnippet(title: "HelloAuto", body: "HI_AUTO", createdAt: now)
            ]
        }
        model.retryStorage()
        for _ in 0..<200 where model.state.stacks.count < 2 { try await Task.sleep(for: .milliseconds(5)) }

        // 1. Ambiguous duplicate stack name & snippet title MUST be rejected with .invalidArgument!
        if case .failure(let code, _) = await model.automationSaveText("hi", intoStackNamed: "DupStack") {
            XCTAssertEqual(code, .invalidArgument, "Duplicate stack name must fail with .invalidArgument instead of picking first")
        } else { XCTFail("Ambiguous stack name must fail") }

        if case .failure(let code, _) = await model.automationRunSnippet(named: "DupSnip") {
            XCTAssertEqual(code, .invalidArgument, "Duplicate snippet title must fail with .invalidArgument instead of picking first")
        } else { XCTFail("Ambiguous snippet title must fail") }

        // 2. Queued automation copy revoked by OFF -> ON toggle while awaiting payload read (per-capability generation)!
        readGate.setArmed(true)
        let copyTask = Task { @MainActor in
            await model.automationCopyLatestClip()
        }
        await readGate.requireEntered()
        // Toggle clipboard automation OFF and immediately back ON before releasing FIFO read!
        model.updateSettings { $0.automationClipboardEnabled = false }
        model.updateSettings { $0.automationClipboardEnabled = true }
        readGate.release()
        let copyOutcome = await copyTask.value
        await model.waitForSettingsWrite()
        if case .failure(let code, _) = copyOutcome {
            XCTAssertEqual(code, .consentDisabled, "OFF->ON consent toggle mid-FIFO must permanently revoke the older queued command")
        } else { XCTFail("Expected revoked older command, got \(copyOutcome)") }

        // 3. Queued automation search revoked by Library Lock while waiting on repository FIFO!
        let lockEnabled = await model.setVaultLockEnabled(true)
        XCTAssertTrue(lockEnabled)
        mutationGate.setArmed(true)
        let lockSearchBlocker = Task {
            _ = try? await repo.mutate { _ in }
        }
        await mutationGate.requireEntered()
        let searchTask = Task { @MainActor in
            await model.automationSearchClips(query: "ZETA_TOKEN", limit: 10)
        }
        for _ in 0..<200 where await repo.queuedTransactionCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let queuedBeforeLock = await repo.queuedTransactionCount
        XCTAssertGreaterThan(queuedBeforeLock, 0, "automationSearchClips must be deterministically queued on FIFO before locking")
        model.lockLibrary()
        mutationGate.release()
        await lockSearchBlocker.value
        let searchOutcome = await searchTask.value
        if case .failure(let code, _) = searchOutcome {
            XCTAssertEqual(code, .libraryLocked, "Locking mid-FIFO must revoke queued automation search before reading payloads")
        } else { XCTFail("Expected libraryLocked, got \(searchOutcome)") }
        await model.unlockLibrary()

        // 4. `automationRunSnippet` with `{{clipboard}}` succeeds when unchanged AND refuses to
        // overwrite a newer user copy via `writeIfUnchanged` when clipboard changes mid-execution!
        board.clearContents()
        board.setString("initial user value", forType: .string)
        if case .success = await model.automationRunSnippet(named: "ClipEcho") {
            XCTAssertEqual(board.string(forType: .string), "ECHO:initial user value")
        } else { XCTFail("Expected ClipEcho to succeed when clipboard is unchanged") }

        // Deterministic live race: a lazy NSPasteboardItemDataProvider supplies "first copy" and
        // schedules a newer user copy ("newer user copy") while `automationRunSnippet` is awaiting
        // detached render / second FIFO snippet validation, proving `writeIfUnchanged` preserves it!
        final class RacingClipboardProvider: NSObject, NSPasteboardItemDataProvider {
            let boardName: NSPasteboard.Name
            init(boardName: NSPasteboard.Name) { self.boardName = boardName }
            func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
                item.setData(Data("first copy".utf8), forType: type)
                let name = self.boardName
                DispatchQueue.main.async {
                    let targetBoard = NSPasteboard(name: name)
                    targetBoard.clearContents()
                    targetBoard.setString("newer user copy", forType: .string)
                }
            }
        }
        let racingProvider = RacingClipboardProvider(boardName: board.name)
        let racingItem = NSPasteboardItem()
        racingItem.setDataProvider(racingProvider, forTypes: [.string])
        board.clearContents()
        XCTAssertTrue(board.writeObjects([racingItem]))
        let raceOutcome = await model.automationRunSnippet(named: "ClipEcho")
        if case .failure(let code, _) = raceOutcome {
            XCTAssertEqual(code, .unavailable, "Changed clipboard mid-snippet must fail with .unavailable")
        } else { XCTFail("Expected snippet to refuse overwriting newer clipboard copy, got \(raceOutcome)") }
        XCTAssertEqual(board.string(forType: .string), "newer user copy", "Newer user copy must NEVER be overwritten by stale automation snippet")

        // 5. Drive `WinnelAutomationBridge.shared.execute` directly to verify synchronous suspendExecution + async resumeExecution!
        final class SpyScriptCommand: NSScriptCommand {
            var suspendedSynchronously = false
            var resumedResult: Any?
            var resumeContinuation: CheckedContinuation<Void, Never>?
            var didResume = false

            override func suspendExecution() {
                suspendedSynchronously = true
            }
            override func resumeExecution(withResult result: Any?) {
                resumedResult = result
                didResume = true
                resumeContinuation?.resume()
                resumeContinuation = nil
            }
            @MainActor func waitForResume() async {
                if didResume { return }
                await withCheckedContinuation { c in
                    if didResume { c.resume() } else { resumeContinuation = c }
                }
            }
        }
        let priorModel = WinnelAutomationBridge.shared.model
        defer { WinnelAutomationBridge.shared.model = priorModel }
        WinnelAutomationBridge.shared.model = model

        let okCmd = SpyScriptCommand()
        WinnelAutomationBridge.shared.execute(okCmd) { m in
            await m.automationRunSnippet(named: "HelloAuto")
        }
        XCTAssertTrue(okCmd.suspendedSynchronously, "execute() must call suspendExecution() synchronously before returning")
        await okCmd.waitForResume()
        XCTAssertNotNil(UUID(uuidString: (okCmd.resumedResult as? String) ?? ""), "Successful snippet command resumes with UUID string")
        XCTAssertEqual(okCmd.scriptErrorNumber, 0)

        let errCmd = SpyScriptCommand()
        WinnelAutomationBridge.shared.execute(errCmd) { m in
            await m.automationRunSnippet(named: "DoesNotExist")
        }
        XCTAssertTrue(errCmd.suspendedSynchronously)
        await errCmd.waitForResume()
        XCTAssertNil(errCmd.resumedResult)
        XCTAssertEqual(errCmd.scriptErrorNumber, AutomationErrorCode.notFound.rawValue)
    }

    // MARK: - R1 Regression: Auto-Stack Full Text, RAM-Only Dedup Promotion, Policy Withdrawal, Near-Full v4 OCR Preservation & Off-Actor Preview

    @MainActor func testAutoStackFullTextPolicyWithdrawalRAMDedupPromotionNearFullV4FallbackAndPreview() async throws {
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let gate = Wave3Gate()
        let repo = try LibraryRepository(directory: dir, provider: keys, beforeMutation: { await gate.waitIfArmed() })
        _ = try await repo.load(now: Date())
        let board = NSPasteboard(name: .init("org.madeordinary.winnel.w3r1auto2.\(UUID().uuidString)"))
        let model = AppModel(fixtureMode: true, repository: repo, pasteboard: board, monitorPermissionStatus: { .allowed })

        let setupSnap = try await repo.mutate { state in
            let sID = try state.createStack(name: "DeepMatches", itemIDs: [])
            state.settings.captureEnabled = true
            state.settings.onboardingComplete = true
            state.settings.autoStackRules = [
                AutoStackRule(name: "DeepText", kind: .text, textContains: "NEEDLE_AT_OFFSET_3500", targetStackID: sID, autoTags: ["deep"]),
                AutoStackRule(name: "GitHubOnly", kind: .url, urlHostSuffix: "github.com", targetStackID: sID)
            ]
        }
        let stackID = try XCTUnwrap(setupSnap.state.stacks.first?.id)

        // 1. Auto-stack matches full text past 2 KiB excerpt, and does NOT match companion-text-only URLs without public.url!
        let deepText = String(repeating: "a", count: 3_500) + " NEEDLE_AT_OFFSET_3500"
        let deepPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(deepText.utf8))])
        let deepSnap = try await repo.ingest(deepPayload, source: .init(), now: Date(), sessionIDs: [])
        let deepID = try XCTUnwrap(deepSnap.state.lastUserCopyID)
        XCTAssertTrue(deepSnap.state.stacks.first(where: { $0.id == stackID })?.memberships.contains(where: { $0.itemID == deepID }) == true, "Auto-stack must evaluate full searchableText beyond 2 KiB")

        let companionOnly = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("https://github.com/not-a-url-rep".utf8))])
        let compSnap = try await repo.ingest(companionOnly, source: .init(), now: Date().addingTimeInterval(1), sessionIDs: [])
        let compID = try XCTUnwrap(compSnap.state.lastUserCopyID)
        XCTAssertFalse(compSnap.state.stacks.first(where: { $0.id == stackID })?.memberships.contains(where: { $0.itemID == compID }) == true, "Host suffix rule must NOT match plain text without authoritative public.url")

        // 2. Near-full RAM-only dedup promotion accounts for newly persisted RAM payload bytes,
        // shedding disposable OCR on older pinned items so the promoted clip fits and persists!
        let promoDir = try makeDirectory()
        let promoKeys = FixtureVaultKeys()
        let promoNow = Date()
        let fillerOCR = String(repeating: "ocr-word ", count: 400).trimmingCharacters(in: .whitespaces) // ~3.6 KiB (< 4 KiB per-item cap)
        let fillerPayload1 = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("pinned-ocr-holder-1".utf8))])
        let fillerPayload2 = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("pinned-ocr-holder-2".utf8))])
        let fillerEncoded1 = try JSONEncoder().encode(fillerPayload1)
        let fillerEncoded2 = try JSONEncoder().encode(fillerPayload2)
        let promoStack = SavedStack(name: "PromoGH")
        let fillerItem1 = ClipboardItem(
            copiedAt: promoNow.addingTimeInterval(-120),
            kind: .text,
            textPreview: "pinned-ocr-holder-1",
            payloadByteCount: fillerEncoded1.count,
            fingerprint: fillerPayload1.fingerprint,
            isPinned: true,
            ocrText: fillerOCR
        )
        let fillerItem2 = ClipboardItem(
            copiedAt: promoNow.addingTimeInterval(-60),
            kind: .text,
            textPreview: "pinned-ocr-holder-2",
            payloadByteCount: fillerEncoded2.count,
            fingerprint: fillerPayload2.fingerprint,
            isPinned: true,
            ocrText: fillerOCR
        )
        var promoSettings = Settings()
        promoSettings.retention = .ramOnly
        promoSettings.allowAutoStackInRAMOnly = false
        promoSettings.autoStackRules = [AutoStackRule(name: "PromoRule", kind: .url, urlHostSuffix: "github.com", targetStackID: promoStack.id)]
        let promoInitialState = LibraryState(schemaVersion: LibraryState.currentSchemaVersion, items: [fillerItem1, fillerItem2], stacks: [promoStack], settings: promoSettings)
        let promoManifestWithOCR = try ManifestCodec.encode(promoInitialState)

        let ramClip = ClipPayload(representations: [
            .init(type: "public.url", data: Data("https://github.com/madeordinary/ram-dedup".utf8)),
            .init(type: "public.utf8-plain-text", data: Data((String(repeating: "r", count: 3_600) + " https://github.com/madeordinary/ram-dedup").utf8))
        ])
        let ramEncoded = try JSONEncoder().encode(ramClip)
        // Compute tight physical vault totalBytes:
        // - Fits initial commit + `mutate(allowAutoStackInRAMOnly = true)` WITH both OCR entries intact
        // - Does NOT fit persisting ramEncoded WITH both OCR entries intact
        // - DOES fit persisting ramEncoded AFTER shedding disposable OCR!
        let sealedManifestOCR = promoManifestWithOCR.count + EncryptedVault.sealOverhead
        let sealedFillers = (fillerEncoded1.count + EncryptedVault.sealOverhead) + (fillerEncoded2.count + EncryptedVault.sealOverhead)
        let sealedRamPayload = ramEncoded.count + EncryptedVault.sealOverhead
        let tightTotalBytes = (2 * sealedManifestOCR) + sealedFillers + 512
        XCTAssertGreaterThan((2 * sealedManifestOCR) + sealedFillers + sealedRamPayload, tightTotalBytes)
        let promoLimits = VaultLimits(payloadBytes: 64 * 1024, manifestBytes: 64 * 1024, totalBytes: tightTotalBytes)
        do {
            let vault = try EncryptedVault(directory: promoDir, keyProvider: promoKeys, limits: promoLimits)
            try await vault.commit(
                manifest: promoManifestWithOCR,
                newPayloads: [fillerItem1.id: fillerEncoded1, fillerItem2.id: fillerEncoded2],
                retaining: [fillerItem1.id, fillerItem2.id]
            )
        }
        let promoRepo = try LibraryRepository(directory: promoDir, provider: promoKeys, vaultLimits: promoLimits)
        _ = try await promoRepo.load(now: promoNow)
        let ram1 = try await promoRepo.ingest(ramClip, source: .init(), now: promoNow.addingTimeInterval(2), sessionIDs: [])
        let ramID = try XCTUnwrap(ram1.state.lastUserCopyID)
        XCTAssertFalse(ram1.state.persistentSnapshot().items.contains(where: { $0.id == ramID }), "RAM-only clip stays off disk while allowAutoStackInRAMOnly is false")

        let afterEnable = try await promoRepo.mutate { state in
            state.settings.allowAutoStackInRAMOnly = true
        }
        XCTAssertEqual(afterEnable.state.items.first(where: { $0.id == fillerItem1.id })?.ocrText, fillerItem1.ocrText, "OCR stays intact until the promoted RAM payload actually needs the space")
        // Re-copying the exact same clip deduplicates (`inserted == false`) AND promotes to saved stack + disk by shedding OCR!
        let ram2 = try await promoRepo.ingest(ramClip, source: .init(), now: promoNow.addingTimeInterval(3), sessionIDs: [])
        XCTAssertTrue(ram2.state.persistentSnapshot().items.contains(where: { $0.id == ramID }), "Dedup auto-stack promotion must persist RAM payload to disk")
        XCTAssertTrue(ram2.state.stacks.first(where: { $0.id == promoStack.id })?.memberships.contains(where: { $0.itemID == ramID }) == true)
        XCTAssertNil(ram2.state.items.first(where: { $0.id == fillerItem1.id })?.ocrText, "Tight-vault RAM dedup promotion must shed oldest disposable OCR to fit promoted payload")

        // 3. Withdrawing `allowAutoStackInRAMOnly` immediately revokes a pending capture queued behind FIFO!
        _ = try await repo.mutate { state in
            state.settings.retention = .ramOnly
            state.settings.allowAutoStackInRAMOnly = true
            state.settings.captureEnabled = true
            state.settings.capturePaused = true
            state.settings.onboardingComplete = true
        }
        model.retryStorage()
        for _ in 0..<200 where !model.state.settings.effectiveAllowAutoStackInRAMOnly {
            try await Task.sleep(for: .milliseconds(5))
        }
        model.resumeCaptureFromUser()
        await model.waitForSettingsWrite()
        for _ in 0..<200 where model.captureState != .active {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(model.captureState, .active, "Capture must actually be active before testing pending-capture withdrawal")
        // Hold FIFO with a gated mutation, trigger a matching capture, confirm it is ACTUALLY in flight,
        // then withdraw `allowAutoStackInRAMOnly` before releasing FIFO!
        gate.setArmed(true)
        let fifoBlocker = Task {
            _ = try? await repo.mutate { _ in }
        }
        await gate.requireEntered()
        board.clearContents()
        board.setString("https://github.com/madeordinary/must-not-persist", forType: .URL)
        board.setString("https://github.com/madeordinary/must-not-persist", forType: .string)
        for _ in 0..<400 where !model.isCaptureInFlightForTesting {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(model.isCaptureInFlightForTesting, "Matching capture must have entered pending repository ingest before consent withdrawal")
        model.updateSettings { $0.allowAutoStackInRAMOnly = false }
        gate.release()
        await fifoBlocker.value
        await model.waitForCapture()
        await model.waitForSettingsWrite()
        XCTAssertFalse(model.state.settings.effectiveAllowAutoStackInRAMOnly)
        XCTAssertFalse(
            model.state.persistentSnapshot().items.contains(where: { $0.textPreview.contains("must-not-persist") }),
            "Withdrawing allowAutoStackInRAMOnly while capture is awaiting FIFO must revoke persistence"
        )

        // 4. Near-full `WNLM\x04` manifest with persisted OCR and NO Wave 3 fields tries `WNLM\x04` framing BEFORE shedding OCR!
        let v4Dir = try makeDirectory()
        let v4Keys = FixtureVaultKeys()
        let now = Date()
        let imgPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("ocr-host".utf8))])
        let imgEncoded = try JSONEncoder().encode(imgPayload)
        let ocrItem = ClipboardItem(
            copiedAt: now,
            kind: .text,
            textPreview: "ocr-host",
            payloadByteCount: imgEncoded.count,
            fingerprint: imgPayload.fingerprint,
            isPinned: true,
            title: "TitleA",
            ocrText: "Preserved OCR text that should NOT be shed when v4 framing fits!"
        )
        let v4State = LibraryState(schemaVersion: 3, items: [ocrItem])
        let v4Bytes = try ManifestCodec.encode(v4State, formatVersion: ManifestCodec.binaryFormatVersionV4)
        let v5Bytes = try ManifestCodec.encode(LibraryState(schemaVersion: 4, items: [ocrItem]), formatVersion: ManifestCodec.binaryFormatVersion)
        XCTAssertGreaterThan(v5Bytes.count, v4Bytes.count, "v5 framing adds bytes over v4")

        // Cap manifestBytes to EXACT v4Bytes.count (< v5Bytes.count): v4 fits WITH OCR intact!
        let v4Limits = VaultLimits(payloadBytes: 64 * 1024, manifestBytes: v4Bytes.count, totalBytes: 256 * 1024)
        do {
            let vault = try EncryptedVault(directory: v4Dir, keyProvider: v4Keys, limits: v4Limits)
            try await vault.commit(manifest: v4Bytes, newPayloads: [ocrItem.id: imgEncoded], retaining: [ocrItem.id])
        }
        let v4Repo = try LibraryRepository(directory: v4Dir, provider: v4Keys, vaultLimits: v4Limits)
        _ = try await v4Repo.load(now: now)
        let editedSnap = try await v4Repo.mutate { state in
            try state.updateAnnotations(ocrItem.id, title: "TitleB", updateTitle: true, note: nil, tags: [])
        }
        XCTAssertEqual(editedSnap.state.schemaVersion, 3, "Near-full manifest without Wave 3 fields must fall back to WNLM\\x04 framing")
        XCTAssertEqual(editedSnap.state.items.first?.ocrText, ocrItem.ocrText, "Choosing eligible WNLM\\x04 framing first must preserve OCR text instead of discarding it")

        // 5. Off-MainActor preview precomputation enforces the 32 KiB post-escape ceiling on plain-text bidi floods too!
        let bidiPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(String(repeating: "\u{202E}", count: 5_000).utf8))])
        let bidiSnap = try await repo.ingest(bidiPayload, source: .init(), now: Date().addingTimeInterval(4), sessionIDs: [])
        let bidiID = try XCTUnwrap(bidiSnap.state.lastUserCopyID)
        model.retryStorage()
        for _ in 0..<200 where !model.state.items.contains(where: { $0.id == bidiID }) { try await Task.sleep(for: .milliseconds(5)) }
        model.libraryInspectedItemID = bidiID
        await model.waitForContentOperations()
        let precomputed = try XCTUnwrap(model.previewCodeHighlight)
        XCTAssertTrue(precomputed.isTruncated)
        XCTAssertLessThanOrEqual(precomputed.displayText.utf8.count, CodeHighlighter.maxDisplayUTF8Bytes)

        // Precomputing HTML preview also precomputes HTML source tokens off `@MainActor`!
        let htmlPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("<html><body><h1>Title</h1></body></html>".utf8))])
        let htmlSnap = try await repo.ingest(htmlPayload, source: .init(), now: Date().addingTimeInterval(5), sessionIDs: [])
        let htmlID = try XCTUnwrap(htmlSnap.state.lastUserCopyID)
        model.retryStorage()
        for _ in 0..<200 where !model.state.items.contains(where: { $0.id == htmlID }) { try await Task.sleep(for: .milliseconds(5)) }
        model.libraryInspectedItemID = htmlID
        await model.waitForContentOperations()
        XCTAssertTrue(model.previewSafeHTML?.isHTML == true)
        XCTAssertEqual(model.previewCodeHighlight?.language, .html, "HTML preview must precompute source highlight tokens off MainActor")
    }

    // MARK: - R2 Regression: Rich Text Hyperlink Fallback, Blocked Markers, Shelf-to-Stack Drag, Keyboard Reorder, Stalled Provider Cancel & Secret Rev Binding

    @MainActor func testR2RichTextHyperlinkFallbackBlockedMarkersShelfRowToStackDragKeyboardReorderAndStalledCancel() async throws {
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let gate = Wave3Gate()
        let repo = try LibraryRepository(directory: dir, provider: keys, beforeMutation: { await gate.waitIfArmed() })
        _ = try await repo.load(now: Date())
        let board = NSPasteboard(name: .init("org.madeordinary.winnel.w3r2drop.\(UUID().uuidString)"))
        let model = AppModel(fixtureMode: true, repository: repo, pasteboard: board)

        let setup = try await repo.mutate { state in
            _ = try state.createStack(name: "DirectPill", itemIDs: [])
            state.settings.enabledSecretIgnorePresets = [SecretIgnorePreset.awsAccessKeys.rawValue]
        }
        let stackID = try XCTUnwrap(setup.state.stacks.first?.id)
        model.retryStorage()
        for _ in 0..<200 where model.state.stacks.isEmpty { try await Task.sleep(for: .milliseconds(5)) }

        // 1. Claude H1: Rich text with hyperlink (`\field\fldinst`) + explicit plain text drops unsafe RTF and admits plain text!
        let richWithLink = NSItemProvider()
        richWithLink.registerDataRepresentation(forTypeIdentifier: UTType.rtf.identifier, visibility: .all) { cb in
            cb(Data(#"{\rtf1\ansi {\field{\*\fldinst HYPERLINK "https://example.com"}{\fldrslt Example}}}"#.utf8), nil)
            return nil
        }
        richWithLink.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data("Example".utf8), nil)
            return nil
        }
        model.handleDropShelfProviders([richWithLink])
        await model.waitForDropShelfLoads()
        XCTAssertEqual(model.dropShelf.entries.count, 1, "Rich text containing hyperlink + plain text must be admitted as plain text")
        XCTAssertEqual(model.dropShelf.entries.first?.externalPayload?.plainText, "Example")
        XCTAssertFalse(model.dropShelf.entries.first?.externalPayload?.representations.contains(where: { $0.type == "public.rtf" }) == true)

        // 2. Codex M5: Provider advertising ConcealedType marker is blocked BEFORE reading bytes, and undecodable UTF-8 is rejected!
        let concealed = NSItemProvider()
        concealed.registerDataRepresentation(forTypeIdentifier: "org.nspasteboard.ConcealedType", visibility: .all) { cb in
            cb(Data(), nil); return nil
        }
        concealed.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            XCTFail("Concealed provider bytes must NEVER be requested")
            cb(Data("secret password".utf8), nil); return nil
        }
        model.handleDropShelfProviders([concealed])
        await model.waitForDropShelfLoads()
        XCTAssertEqual(model.dropShelf.entries.count, 1, "Concealed provider must be rejected")
        XCTAssertNotNil(model.dropShelfFeedback, "Drop Shelf must expose scoped feedback for rejections")

        let invalidUTF8 = NSItemProvider()
        invalidUTF8.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data([0xFF, 0xFE, 0x80, 0x81]), nil); return nil
        }
        model.handleDropShelfProviders([invalidUTF8])
        await model.waitForDropShelfLoads()
        XCTAssertEqual(model.dropShelf.entries.count, 1, "Undecodable UTF-8 bytes must not be admitted")

        // 3. Codex M11: Keyboard/VoiceOver Move Up / Move Down reorders shelf entries!
        let secondText = NSItemProvider()
        secondText.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data("Second Entry".utf8), nil); return nil
        }
        model.handleDropShelfProviders([secondText])
        await model.waitForDropShelfLoads()
        XCTAssertEqual(model.dropShelf.entries.count, 2)
        let firstID = model.dropShelf.entries[0].id
        let secondID = model.dropShelf.entries[1].id
        model.moveDropShelfEntry(secondID, by: -1)
        XCTAssertEqual(model.dropShelf.entries.map(\.id), [secondID, firstID])
        model.moveDropShelfEntry(secondID, by: 1)
        XCTAssertEqual(model.dropShelf.entries.map(\.id), [firstID, secondID])

        // 4. Claude M1: Dragging a Drop Shelf row onto a Saved Stack pill resolves the shelf entry and commits it!
        let rowDragBytes = try JSONEncoder().encode(DropShelfReorderPayload(entryID: firstID, shelfGeneration: model.dropShelfGeneration))
        let rowDragProvider = NSItemProvider()
        rowDragProvider.registerDataRepresentation(forTypeIdentifier: DropShelfReorderPayload.contentType.identifier, visibility: .ownProcess) { cb in
            cb(rowDragBytes, nil); return nil
        }
        model.handleStackDropProviders([rowDragProvider], intoStackID: stackID)
        await model.waitForDropShelfLoads()
        await model.waitForPendingMutations()
        XCTAssertEqual(model.state.stacks.first(where: { $0.id == stackID })?.memberships.count, 1, "Dragging a Drop Shelf row onto a Saved Stack pill must save it to the stack")

        // 5. Codex M3: Stalled provider that NEVER calls completion cancels cleanly and releases reservation immediately!
        final class ProgressSpy: @unchecked Sendable {
            let lock = NSLock()
            var canceled = false
        }
        let spy = ProgressSpy()
        let installedGate = Wave3Gate()
        installedGate.setArmed(true)
        let stalledProvider = NSItemProvider()
        stalledProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { _ in
            let progress = Progress(totalUnitCount: 1)
            progress.cancellationHandler = { spy.lock.withLock { spy.canceled = true } }
            Task { await installedGate.waitIfArmed() }
            return progress // Intentionally never invokes completion!
        }
        model.handleDropShelfProviders([stalledProvider])
        await installedGate.requireEntered()
        installedGate.release()
        XCTAssertTrue(model.isDropShelfLoading, "Drop Shelf must expose pending-load state while providers are in flight")
        XCTAssertGreaterThan(model.dropShelf.reservedInFlightCount, 0)
        model.clearDropShelf()
        XCTAssertFalse(model.isDropShelfLoading)
        XCTAssertEqual(model.dropShelf.reservedInFlightCount, 0, "Clearing shelf must release stalled reservations immediately")
        XCTAssertEqual(model.dropShelf.reservedInFlightBytes, 0)
        await model.waitForDropShelfLoads()
        XCTAssertTrue(spy.lock.withLock { spy.canceled }, "Canceling a stalled drop must cancel the provider's Progress")

        // 6. Codex H5: Enabling a new Secret Ignore Rule while `saveDropShelf` waits on FIFO aborts the stale-policy commit!
        let sensitiveProvider = NSItemProvider()
        sensitiveProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data("INTERNAL_PROJECT_OMEGA_SECRET".utf8), nil); return nil
        }
        model.handleDropShelfProviders([sensitiveProvider])
        await model.waitForDropShelfLoads()
        XCTAssertEqual(model.dropShelf.entries.count, 1)

        gate.setArmed(true)
        let blocker = Task { _ = try? await repo.mutate { _ in } }
        await gate.requireEntered()
        model.saveDropShelf(intoStackID: stackID)
        // Enable a custom rule matching OMEGA before releasing FIFO!
        model.updateSettings {
            $0.customIgnoreRules = [ContentIgnoreRule(name: "Omega", pattern: "OMEGA_SECRET")]
        }
        gate.release()
        await blocker.value
        await model.waitForPendingMutations()
        await model.waitForSettingsWrite()
        XCTAssertEqual(model.dropShelf.entries.count, 1, "Save queued before new privacy rule must abort and keep shelf intact")
        XCTAssertFalse(model.state.items.contains(where: { $0.textPreview.contains("OMEGA_SECRET") }))
    }

    // MARK: - R2 Regression: Automation Capture-Stop Guard, Locked Pause Preservation, Late Clipboard Sample, OFF->ON Latch, Content Invalidation & Limits

    @MainActor func testR2AutomationCaptureStopLockPauseLateSampleOffOnLatchContentInvalidationAndLimits() async throws {
        WinnelAutomationBridge.shared.resetRateLimiterForTesting()
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let mutationGate = Wave3Gate()
        let repo = try LibraryRepository(directory: dir, provider: keys, beforeMutation: { await mutationGate.waitIfArmed() })
        _ = try await repo.load(now: Date())
        let board = NSPasteboard(name: .init("org.madeordinary.winnel.w3r2auto.\(UUID().uuidString)"))
        let auth = Wave3MockAuth()
        final class PermissionBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: ClipboardAccessStatus = .allowed
            func set(_ v: ClipboardAccessStatus) { lock.withLock { value = v } }
            func get() -> ClipboardAccessStatus { lock.withLock { value } }
        }
        let permBox = PermissionBox()
        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: board,
            monitorPermissionStatus: { permBox.get() },
            deviceAuthenticator: auth
        )

        let seed = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("searchable-r2-item".utf8))])
        _ = try await repo.ingest(seed, source: .init(), now: Date(), sessionIDs: [])
        _ = try await repo.mutate { state in
            state.settings.captureEnabled = true
            state.settings.capturePaused = true
            state.settings.onboardingComplete = true
            state.settings.automationControlEnabled = true
            state.settings.automationWriteEnabled = true
            state.settings.automationClipboardEnabled = true
            state.settings.automationReadEnabled = true
            state.snippets = [SavedSnippet(title: "ClipEchoR2", body: "R2:{{clipboard}}", createdAt: Date())]
        }
        model.retryStorage()
        for _ in 0..<200 where !model.effectiveAutomationControlAuthorized { try await Task.sleep(for: .milliseconds(5)) }
        model.resumeCaptureFromUser()
        await model.waitForSettingsWrite()
        for _ in 0..<200 where model.captureState != .active { try await Task.sleep(for: .milliseconds(5)) }

        // 1. Codex H1: Pending user Turn Off (`disableCapture()`) MUST NOT be overridden by `automationResumeCapture()`!
        mutationGate.setArmed(true)
        model.disableCapture()
        await mutationGate.requireEntered()
        if case .failure(let code, _) = await model.automationResumeCapture() {
            XCTAssertEqual(code, .invalidArgument, "automationResumeCapture must fail while user Turn Off is pending")
        } else { XCTFail("automationResumeCapture must not override pending disableCapture") }
        mutationGate.release()
        await model.waitForPendingMutations()
        XCTAssertFalse(model.state.settings.captureEnabled, "User's Turn Off must commit intact")

        // Re-enable capture cleanly for remaining checks.
        model.enableCapture()
        for _ in 0..<200 where !model.state.settings.captureEnabled || model.captureState != .active {
            try await Task.sleep(for: .milliseconds(5))
        }

        // 2. Claude L1: Revoking Capture Control consent mid-FIFO while `automationPauseCapture` is pending restores active capture!
        mutationGate.setArmed(true)
        let pauseTask = Task { @MainActor in
            await model.automationPauseCapture(minutes: 10)
        }
        await mutationGate.requireEntered()
        model.updateSettings { $0.automationControlEnabled = false }
        mutationGate.release()
        let revokedPause = await pauseTask.value
        await model.waitForSettingsWrite()
        if case .failure(let code, _) = revokedPause {
            XCTAssertEqual(code, .consentDisabled)
        } else { XCTFail("Revoked pause should fail with .consentDisabled") }
        XCTAssertEqual(model.captureState, .active, "Revoked automation pause must restore monitor instead of leaving capture stuck paused")

        // Re-enable Capture Control for H2 & L4.
        model.updateSettings { $0.automationControlEnabled = true }
        await model.waitForSettingsWrite()

        // 3. Codex H2: Timed `pause capture for minutes 1` while Library Lock is active MUST preserve indefinite pause & never shorten a longer deadline!
        let lockOK = await model.setVaultLockEnabled(true)
        XCTAssertTrue(lockOK)
        model.pause(until: nil) // Indefinite manual pause
        await model.waitForPendingMutations()
        model.lockLibrary()
        XCTAssertTrue(model.isLibraryLocked)
        if case .success = await model.automationPauseCapture(minutes: 1) {
            let snap = await repo.currentSnapshot()
            XCTAssertEqual(snap.state.settings.capturePaused, true, "Indefinite pause must remain capturePaused = true while locked")
            XCTAssertNil(snap.state.settings.pauseUntil, "Timed automation pause while locked must NEVER replace indefinite pause with an expiring timer")
        } else { XCTFail("Locked pause command should succeed while preserving indefinite pause") }
        await model.unlockLibrary()

        // Also verify locked timed pause never shortens an existing 30-minute deadline:
        let thirtyMin = Date().addingTimeInterval(30 * 60)
        model.pause(until: thirtyMin)
        await model.waitForPendingMutations()
        model.lockLibrary()
        _ = await model.automationPauseCapture(minutes: 1)
        let afterShortAttempt = await repo.currentSnapshot()
        XCTAssertGreaterThanOrEqual(afterShortAttempt.state.settings.pauseUntil?.timeIntervalSince1970 ?? 0, thirtyMin.timeIntervalSince1970 - 1, "Locked timed pause must NEVER shorten an existing deadline")
        await model.unlockLibrary()

        // 4. Codex L4 + R15 M4: `automationResumeCapture` reports `.unavailable` when clipboard
        //    permission is denied AND preserves the existing manual/timed pause on disk!
        let pauseBeforeDeniedResume = await repo.currentSnapshot().state.settings.pauseUntil
        XCTAssertNotNil(pauseBeforeDeniedResume, "Test precondition: 30-minute pause must be active before denied resume")
        permBox.set(.denied)
        if case .failure(let code, _) = await model.automationResumeCapture() {
            XCTAssertEqual(code, .unavailable, "automationResumeCapture must report .unavailable when monitor stays paused due to denied permission")
        } else { XCTFail("Expected .unavailable when permission is denied") }
        let afterDeniedResume = await repo.currentSnapshot().state.settings
        XCTAssertEqual(afterDeniedResume.pauseUntil, pauseBeforeDeniedResume, "R15 M4: Denied automationResumeCapture must preserve existing timed pause deadline")
        XCTAssertNotEqual(afterDeniedResume.capturePaused, false, "R15 M4: Denied automationResumeCapture must not clear pause state")
        permBox.set(.allowed)

        // 5. Codex H3: `automationRunSnippet` samples clipboard BEFORE initial FIFO await so a copy arriving during initial FIFO is NOT substituted/overwritten!
        board.clearContents()
        board.setString("ORIGINAL_A", forType: .string)
        mutationGate.setArmed(true)
        let snipBlocker = Task { _ = try? await repo.mutate { _ in } }
        await mutationGate.requireEntered()
        let lateSampleTask = Task { @MainActor in
            await model.automationRunSnippet(named: "ClipEchoR2")
        }
        for _ in 0..<200 where await repo.queuedTransactionCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let queuedForSnippet = await repo.queuedTransactionCount
        XCTAssertGreaterThan(queuedForSnippet, 0, "automationRunSnippet must be deterministically queued on FIFO")
        // User copies B while automationRunSnippet is queued behind initial FIFO check!
        board.clearContents()
        board.setString("NEWER_USER_B", forType: .string)
        mutationGate.release()
        await snipBlocker.value
        let lateSampleOutcome = await lateSampleTask.value
        if case .failure(let code, _) = lateSampleOutcome {
            XCTAssertEqual(code, .unavailable, "Snippet must fail with .unavailable when clipboard changes during initial FIFO wait")
        } else { XCTFail("Expected .unavailable, got \(lateSampleOutcome)") }
        XCTAssertEqual(board.string(forType: .string), "NEWER_USER_B", "Newer copy B must remain untouched on clipboard")

        // 6. Codex H4: OFF -> ON latch blocks BOTH older AND brand-new commands until affirmative ON actually commits!
        mutationGate.setArmed(true)
        model.updateSettings { $0.automationReadEnabled = false }
        await mutationGate.requireEntered()
        model.updateSettings { $0.automationReadEnabled = true }
        // Brand-new command submitted AFTER OFF -> ON while writes are still uncommitted MUST fail closed!
        if case .failure(let code, _) = await model.automationSearchClips(query: "searchable", limit: 5) {
            XCTAssertEqual(code, .consentDisabled, "Brand-new command during uncommitted OFF -> ON must stay denied until affirmative ON commits")
        } else { XCTFail("OFF -> ON must stay latched closed until affirmative write commits") }
        mutationGate.release()
        await model.waitForSettingsWrite()
        if case .success(let json) = await model.automationSearchClips(query: "searchable", limit: 5) {
            XCTAssertTrue(json.contains("searchable-r2-item"))
        } else { XCTFail("After affirmative ON commits, brand-new search must succeed") }

        // 7. Codex H6: Queued `automationSearchClips` is revoked by `clearRecent()` content invalidation!
        mutationGate.setArmed(true)
        let delBlocker = Task { _ = try? await repo.mutate { _ in } }
        await mutationGate.requireEntered()
        let searchBeforeDelete = Task { @MainActor in
            await model.automationSearchClips(query: "searchable", limit: 5)
        }
        for _ in 0..<200 where await repo.queuedTransactionCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let queuedBeforeDelete = await repo.queuedTransactionCount
        XCTAssertGreaterThan(queuedBeforeDelete, 0, "automationSearchClips must be deterministically queued on FIFO before Clear Recent")
        model.clearRecent() // Calls invalidateContentOperations() -> bumps contentGeneration immediately!
        mutationGate.release()
        await delBlocker.value
        let revokedSearch = await searchBeforeDelete.value
        await model.waitForPendingMutations()
        if case .failure(let code, _) = revokedSearch {
            XCTAssertEqual(code, .consentDisabled, "Queued automation search must be revoked when Clear Recent invalidates content operations")
        } else { XCTFail("Expected revoked search after Clear Recent, got \(revokedSearch)") }

        // 8. Codex L3 & Claude L2: Blank stack name fails with `.invalidArgument`; >1 KiB query fails; >60 searches/min rate-limits!
        if case .failure(let code, _) = await model.automationSaveText("blank stack check", intoStackNamed: "   ") {
            XCTAssertEqual(code, .invalidArgument, "Explicitly blank stack name must fail with .invalidArgument instead of saving to History")
        } else { XCTFail("Blank stack name must fail") }

        let hugeQuery = String(repeating: "q", count: 1_200)
        if case .failure(let code, _) = await model.automationSearchClips(query: hugeQuery, limit: 5) {
            XCTAssertEqual(code, .invalidArgument, "Query > 1 KiB must fail with .invalidArgument")
        } else { XCTFail("Oversized query must fail") }

        WinnelAutomationBridge.shared.resetRateLimiterForTesting()
        for i in 0..<60 {
            let res = await model.automationSearchClips(query: "q\(i)", limit: 1)
            guard case .success = res else { XCTFail("Search \(i + 1) should succeed, got \(res)"); return }
        }
        if case .failure(let code, _) = await model.automationSearchClips(query: "overflow", limit: 1) {
            XCTAssertEqual(code, .rateLimited, "61st search within 60s must fail with .rateLimited")
        } else { XCTFail("Expected .rateLimited on 61st search") }
    }

    // MARK: - R3 Regression: Inline Provider Completion, UTF-16 Encodings, Shelf-to-Stack Revocation, Bridge Receipt Sampling, Suspension Pause & Canceled Latch

    @MainActor func testR3InlineCompletionUTF16EncodingsShelfRevocationBridgeReceiptLatchCancelAndFIFOClock() async throws {
        // 1. Codex H1 / Claude M1: Synchronous inline completion AND early cancellation before attachProgress never hang!
        let inlineBytes = Data("inline-fast-result".utf8)
        let loadedInline = await ExternalDropPayloadLoader.loadData { finish in
            finish(inlineBytes) // Fires synchronously BEFORE loadData attaches Progress!
            return Progress(totalUnitCount: 1)
        }
        XCTAssertEqual(loadedInline, inlineBytes, "Synchronous inline provider completion must resume immediately without hanging")

        let canceledTask = Task { @MainActor in
            await ExternalDropPayloadLoader.loadData { _ in
                Progress(totalUnitCount: 1)
            }
        }
        canceledTask.cancel()
        let canceledResult = await canceledTask.value
        XCTAssertNil(canceledResult, "Pre-canceled loadData must settle cleanly with nil")

        // 2. Codex M6, M5, L1 + Claude L2, L3: Strict UTF-16/BOM encoding checks, padded URL input cap, and safe-RTF fallback when companion text is invalid!
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        final class MutableClock: @unchecked Sendable {
            private let lock = NSLock()
            private var current = Date()
            func get() -> Date { lock.withLock { current } }
            func set(_ date: Date) { lock.withLock { current = date } }
        }
        let testClock = MutableClock()
        let baseTime = Date()
        testClock.set(baseTime)
        let gate = Wave3Gate()
        let repo = try LibraryRepository(
            directory: dir,
            provider: keys,
            beforeMutation: { await gate.waitIfArmed() },
            clock: { testClock.get() }
        )
        _ = try await repo.load(now: baseTime)
        let board = NSPasteboard(name: .init("org.madeordinary.winnel.w3r3.\(UUID().uuidString)"))
        let auth = Wave3MockAuth()
        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: board,
            monitorPermissionStatus: { .allowed },
            deviceAuthenticator: auth
        )

        let setup = try await repo.mutate { state in
            _ = try state.createStack(name: "R3Stack", itemIDs: [])
            state.settings.captureEnabled = true
            state.settings.capturePaused = true
            state.settings.onboardingComplete = true
            state.settings.retention = .oneHour
            state.settings.enabledSecretIgnorePresets = [SecretIgnorePreset.awsAccessKeys.rawValue]
            state.settings.automationControlEnabled = true
            state.settings.automationWriteEnabled = true
            state.settings.automationClipboardEnabled = true
            state.settings.automationReadEnabled = true
            state.snippets = [SavedSnippet(title: "BridgeClip", body: "BR:{{clipboard}}", createdAt: baseTime)]
        }
        let stackID = try XCTUnwrap(setup.state.stacks.first?.id)
        model.retryStorage()
        for _ in 0..<200 where !model.effectiveAutomationReadAuthorized { try await Task.sleep(for: .milliseconds(5)) }

        // BOM-less UTF-16LE secret under generic UTType.plainText (embedded NULs) must be rejected!
        let bomlessUTF16Secret = try XCTUnwrap("AKIAIOSFODNN7EXAMPLE".data(using: .utf16LittleEndian))
        let bomlessProvider = NSItemProvider()
        bomlessProvider.registerDataRepresentation(forTypeIdentifier: UTType.plainText.identifier, visibility: .all) { cb in
            cb(bomlessUTF16Secret, nil); return nil
        }
        model.handleDropShelfProviders([bomlessProvider])
        await model.waitForDropShelfLoads()
        XCTAssertTrue(model.dropShelf.isEmpty, "BOM-less UTF-16LE with NULs under generic public.text must be rejected")

        // Explicit UTF-16LE with BOM secret under UTType.utf16ExternalPlainText must be caught by Secret Ignore Rules!
        var bomSecret = Data([0xFF, 0xFE])
        bomSecret.append(bomlessUTF16Secret)
        let bomSecretData = bomSecret
        let bomSecretProvider = NSItemProvider()
        bomSecretProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf16ExternalPlainText.identifier, visibility: .all) { cb in
            cb(bomSecretData, nil); return nil
        }
        model.handleDropShelfProviders([bomSecretProvider])
        await model.waitForDropShelfLoads()
        XCTAssertTrue(model.dropShelf.isEmpty, "UTF-16 with BOM matching secret rule must be blocked")

        // Valid UTF-16LE with BOM non-secret text is decoded cleanly into UTF-8!
        var bomOK = Data([0xFF, 0xFE])
        bomOK.append(try XCTUnwrap("Hello UTF-16!".data(using: .utf16LittleEndian)))
        let bomOKData = bomOK
        let bomOKProvider = NSItemProvider()
        bomOKProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf16ExternalPlainText.identifier, visibility: .all) { cb in
            cb(bomOKData, nil); return nil
        }
        model.handleDropShelfProviders([bomOKProvider])
        await model.waitForDropShelfLoads()
        XCTAssertEqual(model.dropShelf.entries.count, 1)
        XCTAssertEqual(model.dropShelf.entries.first?.externalPayload?.plainText, "Hello UTF-16!")
        model.clearDropShelf()

        // Safe RTF paired with invalid UTF-8 companion still derives clean searchable plain text from the safe RTF (Codex L1 / Claude L3)!
        let rtfWithBadCompanion = NSItemProvider()
        rtfWithBadCompanion.registerDataRepresentation(forTypeIdentifier: UTType.rtf.identifier, visibility: .all) { cb in
            cb(Data(#"{\rtf1\ansi Safe RTF Body}"#.utf8), nil); return nil
        }
        rtfWithBadCompanion.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data([0xFF, 0xFE, 0x80]), nil); return nil
        }
        model.handleDropShelfProviders([rtfWithBadCompanion])
        await model.waitForDropShelfLoads()
        XCTAssertEqual(model.dropShelf.entries.count, 1)
        XCTAssertEqual(model.dropShelf.entries.first?.externalPayload?.plainText?.trimmingCharacters(in: .whitespacesAndNewlines), "Safe RTF Body")

        // Codex M5: Padded URL data fitting raw byte ceiling but exceeding serialized JSON ceiling is rejected BEFORE parsing!
        model.updateSettings { $0.captureByteLimit = 256 }
        await model.waitForSettingsWrite()
        let paddedURL = Data((String(repeating: " ", count: 210) + "https://example.com").utf8) // ~229 raw bytes <= 256, but Base64 JSON > 340 bytes > 256!
        let paddedURLProvider = NSItemProvider()
        paddedURLProvider.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { cb in
            cb(paddedURL, nil); return nil
        }
        let paddedResult = await ExternalDropPayloadLoader.loadSingle(
            provider: paddedURLProvider,
            captureByteLimit: 256,
            maxAllowedBudgetBytes: 256,
            secretIgnore: .disabled
        )
        if case .rejectedTooLarge = paddedResult.kind {
            // Expected!
        } else { XCTFail("Padded URL exceeding serialized input ceiling must be rejectedTooLarge before parsing, got \(paddedResult.kind)") }
        model.updateSettings { $0.captureByteLimit = 20 * 1024 * 1024 }
        await model.waitForSettingsWrite()

        // 3. Codex H4 & M1: Removing a shelf entry while its shelf-to-stack drop waits on FIFO revokes the save,
        // AND `stackDropInFlight` stays active through the full repository transaction!
        let stagedID = try XCTUnwrap(model.dropShelf.entries.first?.id)
        let stagedGen = model.dropShelfGeneration
        let rowBytes = try JSONEncoder().encode(DropShelfReorderPayload(entryID: stagedID, shelfGeneration: stagedGen))
        let rowProvider = NSItemProvider()
        rowProvider.registerDataRepresentation(forTypeIdentifier: DropShelfReorderPayload.contentType.identifier, visibility: .ownProcess) { cb in
            cb(rowBytes, nil); return nil
        }
        gate.setArmed(true)
        let fifoBlocker = Task { _ = try? await repo.mutate { _ in } }
        await gate.requireEntered()
        model.handleStackDropProviders([rowProvider], intoStackID: stackID)
        for _ in 0..<200 where await repo.queuedTransactionCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        // Verify Codex M1: a second stack drop while the first's repository transaction is still in FIFO is rejected!
        let secondStackDrop = NSItemProvider()
        secondStackDrop.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data("blocked concurrent stack drop".utf8), nil); return nil
        }
        model.handleStackDropProviders([secondStackDrop], intoStackID: stackID)
        XCTAssertTrue(model.status.localizedCaseInsensitiveContains("already in progress"), "stackDropInFlight must remain held through repository transaction")

        // Verify Codex H4: removing the shelf entry while FIFO is held revokes the pending stack save!
        model.removeDropShelfEntry(stagedID)
        gate.release()
        await fifoBlocker.value
        await model.waitForDropShelfLoads()
        await model.waitForPendingMutations()
        XCTAssertEqual(model.state.stacks.first(where: { $0.id == stackID })?.memberships.count, 0, "Removing a staged shelf item mid-FIFO must revoke its pending stack save")

        // 4. Codex M7: Recency timestamp is resolved inside FIFO via clock; advancing clock past 1h retention while queued rejects `requireRecent: true`!
        let recentClip = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("soon-expiring".utf8))])
        let recentSnap = try await repo.ingest(recentClip, source: .init(), now: baseTime, sessionIDs: [])
        let recentID = try XCTUnwrap(recentSnap.state.lastUserCopyID)
        _ = try await repo.mutate { state in _ = try state.setPinned(recentID, true, now: baseTime) }
        let curSnap = await repo.currentSnapshot()
        let recentItem = try XCTUnwrap(curSnap.state.items.first(where: { $0.id == recentID }))
        // Advance clock past 1-hour retention BEFORE `insertExplicitBatch` acquires FIFO:
        testClock.set(baseTime.addingTimeInterval(3_700))
        do {
            _ = try await repo.insertExplicitBatch([.libraryOccurrence(recentItem.occurrenceToken, requireRecent: true)], intoStackID: nil, now: nil)
            XCTFail("requireRecent item that crossed retention deadline before FIFO must be rejected")
        } catch LibraryError.missingItem {
            // Expected!
        } catch DropShelfError.invalidLibraryReference {
            // Also acceptable!
        }
        testClock.set(baseTime)

        // 5. Codex H3: Bridge captures clipboard changeCount synchronously at Apple Event receipt BEFORE scheduled task yields!
        final class R3SpyCommand: NSScriptCommand {
            var didResume = false
            var resumedResult: Any?
            var cont: CheckedContinuation<Void, Never>?
            override func suspendExecution() {}
            override func resumeExecution(withResult result: Any?) {
                resumedResult = result
                didResume = true
                cont?.resume()
                cont = nil
            }
            @MainActor func waitForResume() async {
                if didResume { return }
                await withCheckedContinuation { c in
                    if didResume { c.resume() } else { cont = c }
                }
            }
        }
        let priorBridgeModel = WinnelAutomationBridge.shared.model
        defer { WinnelAutomationBridge.shared.model = priorBridgeModel }
        WinnelAutomationBridge.shared.model = model

        board.clearContents()
        board.setString("RECEIPT_A", forType: .string)
        let bridgeCmd = R3SpyCommand()
        WinnelAutomationBridge.shared.execute(bridgeCmd, claimsClipboard: true) { m, inv in
            await m.automationRunSnippet(named: "BridgeClip", invocation: inv)
        }
        // Immediately replace clipboard BEFORE yielding to the scheduled Task!
        board.clearContents()
        board.setString("AFTER_RECEIPT_B", forType: .string)
        await bridgeCmd.waitForResume()
        XCTAssertNil(bridgeCmd.resumedResult)
        XCTAssertEqual(bridgeCmd.scriptErrorNumber, AutomationErrorCode.unavailable.rawValue, "Bridge must sample clipboard at receipt time so immediate copy B is never overwritten")
        XCTAssertEqual(board.string(forType: .string), "AFTER_RECEIPT_B")

        // 6. Codex H2 & Claude L1: Screen lock / lifecycle suspension WITHOUT Library Lock blocks `automationPauseCapture` and preserves indefinite manual pause!
        model.pause(until: nil)
        await model.waitForPendingMutations()
        model.handleLifecycleSuspension(screenLocked: true)
        XCTAssertTrue(model.lifecycleSuspended)
        XCTAssertFalse(model.isLibraryLocked)
        if case .failure(let code, _) = await model.automationPauseCapture(minutes: 1) {
            XCTAssertEqual(code, .suspendedOrRecovery, "automationPauseCapture must fail closed while lifecycleSuspended")
        } else { XCTFail("Expected .suspendedOrRecovery while suspended") }
        let afterSuspPause = await repo.currentSnapshot()
        XCTAssertEqual(afterSuspPause.state.settings.capturePaused, true)
        XCTAssertNil(afterSuspPause.state.settings.pauseUntil, "Indefinite manual pause must stay intact during suspension")
        model.endSuspensionFromUser()

        // 7. Codex M3: Redundant `automationResumeCapture` when capture is ALREADY active is idempotent and does NOT kill an in-flight capture!
        model.resumeCaptureFromUser()
        for _ in 0..<200 where model.captureState != .active { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.captureState, .active)
        gate.setArmed(true)
        let capBlocker = Task { _ = try? await repo.mutate { _ in } }
        await gate.requireEntered()
        board.clearContents()
        board.setString("must-survive-redundant-resume", forType: .string)
        for _ in 0..<400 where !model.isCaptureInFlightForTesting { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(model.isCaptureInFlightForTesting)
        if case .success = await model.automationResumeCapture() {
            // Idempotent no-op!
        } else { XCTFail("Redundant resume on active capture should return idempotent success") }
        gate.release()
        await capBlocker.value
        await model.waitForCapture()
        XCTAssertTrue(model.state.items.contains(where: { $0.textPreview.contains("must-survive-redundant-resume") }), "Redundant automationResumeCapture must NOT discard an in-flight capture")

        // 8. Codex M4: Canceled OFF -> ON settings writes (canceled by Library Lock) keep automation consent LATCHED OFF until a new affirmative write commits!
        let lockReady = await model.setVaultLockEnabled(true)
        XCTAssertTrue(lockReady)
        gate.setArmed(true)
        model.updateSettings { $0.automationReadEnabled = false }
        await gate.requireEntered()
        model.updateSettings { $0.automationReadEnabled = true }
        // Lock cancels BOTH pending writes before either commits!
        model.lockLibrary()
        gate.release()
        await model.waitForSettingsWrite()
        await model.unlockLibrary()
        // Even though lastCommittedSettings still had automationReadEnabled == true, the canceled OFF->ON must remain LATCHED closed!
        XCTAssertFalse(model.automationReadDisplayEnabled, "Settings toggle must reflect latched-closed state after canceled OFF->ON")
        if case .failure(let code, _) = await model.automationSearchClips(query: "must-survive", limit: 5) {
            XCTAssertEqual(code, .consentDisabled, "Canceled OFF->ON must remain latched closed until a fresh affirmative ON write commits")
        } else { XCTFail("Expected latched consentDisabled after canceled OFF->ON") }
        // An unrelated setting edit must NOT accidentally clear the revocation latch or leave read enabled on disk!
        model.updateSettings { $0.showFloatingQueueCard = false }
        await model.waitForSettingsWrite()
        XCTAssertFalse(model.effectiveAutomationReadAuthorized, "Unrelated settings commit must keep revoked automation read latched closed")
        if case .failure(let code, _) = await model.automationSearchClips(query: "must-survive", limit: 5) {
            XCTAssertEqual(code, .consentDisabled)
        } else { XCTFail("Expected consentDisabled after unrelated settings write") }
        // Now commit a genuine affirmative ON transaction -> latch clears and search succeeds!
        model.updateSettings { $0.automationReadEnabled = true }
        await model.waitForSettingsWrite()
        let finalSearchOutcome = await model.automationSearchClips(query: "must-survive", limit: 5)
        if case .success(let json) = finalSearchOutcome {
            XCTAssertTrue(json.contains("must-survive-redundant-resume"))
        } else { XCTFail("Expected search success after fresh affirmative ON write commits, got \(finalSearchOutcome)") }
    }

    // MARK: - R4 Regression: Direct-Settings Latch, Receipt Grants, Unlocked Pause Monotonicity, Native UTF-16, Conditional Write, Rename-Stage Deadline & Cancellations

    @MainActor func testR4DirectSettingsLatchReceiptGrantUnlockedPauseNativeUTF16ConditionalWriteDeadlineAndCancel() async throws {
        // 1. Codex L1: Inline completion must NOT cancel the returned Progress!
        let inlineProgress = Progress(totalUnitCount: 1)
        let inlineResult = await ExternalDropPayloadLoader.loadData { finish in
            finish(Data("inline-ok".utf8))
            return inlineProgress
        }
        XCTAssertEqual(inlineResult, Data("inline-ok".utf8))
        XCTAssertFalse(inlineProgress.isCancelled, "Successful inline completion must NOT cancel its returned Progress")

        // 2. Codex M7: Exact serialized input budgeting preserves `public.utf16-external-plain-text` (+9 bytes vs native)!
        let extUTF16Payload = try XCTUnwrap(String(repeating: "A", count: 62).data(using: .utf16)) // 126 bytes (BOM + 124)
        let nativeSize = try XCTUnwrap(WinnelPlatform.CapturePolicy().serializedSize(
            ClipPayload(representations: [.init(type: "public.utf16-plain-text", data: extUTF16Payload)])
        ))
        let externalSize = try XCTUnwrap(WinnelPlatform.CapturePolicy().serializedSize(
            ClipPayload(representations: [.init(type: "public.utf16-external-plain-text", data: extUTF16Payload)])
        ))
        XCTAssertGreaterThan(externalSize, nativeSize)
        let extBoundaryProvider = NSItemProvider()
        extBoundaryProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf16ExternalPlainText.identifier, visibility: .all) { cb in
            cb(extUTF16Payload, nil); return nil
        }
        let boundaryDrop = await ExternalDropPayloadLoader.loadSingle(
            provider: extBoundaryProvider,
            captureByteLimit: nativeSize,
            maxAllowedBudgetBytes: nativeSize,
            secretIgnore: .disabled
        )
        if case .rejectedTooLarge = boundaryDrop.kind {
            // Expected: external UTI (+9 bytes) exceeds nativeSize ceiling before decoding!
        } else { XCTFail("Expected .rejectedTooLarge when external UTF-16 serialized input exceeds exact byte limit") }

        // 3. Codex H4: Native PasteboardSnapshotReader strictly decodes BOM UTF-16 `public.text` for Secret Ignore
        //    AND snippet reader rejects NUL-bearing UTF-8!
        let nativeBoardName = "org.madeordinary.winnel.w3r4native.\(UUID().uuidString)"
        let nativeBoard = NSPasteboard(name: .init(nativeBoardName))
        let nativeReader = PasteboardSnapshotReader(name: nativeBoardName)
        let secretConfig = SecretIgnoreConfiguration(presetIDs: [SecretIgnorePreset.awsAccessKeys.rawValue], customRules: [])
        let bomUTF16Secret = try XCTUnwrap("AKIAIOSFODNN7EXAMPLE".data(using: .utf16))
        nativeBoard.clearContents()
        nativeBoard.setData(bomUTF16Secret, forType: NSPasteboard.PasteboardType("public.text"))
        let nativeCap = await nativeReader.read(
            policy: WinnelPlatform.CapturePolicy(),
            source: .init(),
            excluded: [],
            previousForegroundID: nil,
            preflightPermission: .allowed,
            secretIgnore: secretConfig
        )
        if case .skipped(.secretRule) = nativeCap {
            // Expected: BOM-marked UTF-16 secret under `public.text` decoded & blocked by Secret Ignore!
        } else { XCTFail("Expected native capture to block BOM-marked UTF-16 secret under public.text, got \(nativeCap)") }

        nativeBoard.clearContents()
        nativeBoard.setData(Data("safe\0hidden".utf8), forType: .init("public.utf8-plain-text"))
        let nulSnippetRead = await nativeReader.readPlainTextForSnippet(
            expectedChangeCount: nativeBoard.changeCount,
            maxUTF8Bytes: 4_096,
            preflightPermission: .allowed
        )
        if case .unavailable = nulSnippetRead {
            // Expected: NUL-bearing UTF-8 rejected in snippet clipboard read!
        } else { XCTFail("Expected .unavailable for NUL-bearing UTF-8 in snippet reader, got \(nulSnippetRead)") }

        // 4. Codex M2: Advancing clock past retention deadline AT `.beforeManifestRename` aborts commit with `.invalidLibraryReference`!
        final class R4ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var now: Date
            private var advanceOnRename = false
            private var deadlineJump: TimeInterval = 0
            init(_ start: Date) { self.now = start }
            func current() -> Date { lock.withLock { now } }
            func armJumpOnRename(seconds: TimeInterval) { lock.withLock { advanceOnRename = true; deadlineJump = seconds } }
            func onStage(_ stage: VaultCommitStage) {
                lock.withLock {
                    if stage == .beforeManifestRename && advanceOnRename {
                        advanceOnRename = false
                        now = now.addingTimeInterval(deadlineJump)
                    }
                }
            }
        }
        let baseTime = Date(timeIntervalSince1970: 1_800_010_000)
        let renameClock = R4ClockBox(baseTime)
        let deadlineDir = try makeDirectory()
        let deadlineRepo = try LibraryRepository(
            directory: deadlineDir,
            provider: FixtureVaultKeys(),
            vaultFailureInjector: { stage in renameClock.onStage(stage) },
            clock: { renameClock.current() }
        )
        _ = try await deadlineRepo.load(now: baseTime)
        let dlSetup = try await deadlineRepo.mutate { state in
            state.settings.retention = .oneHour
            _ = try state.createStack(name: "DeadlineStack", itemIDs: [])
        }
        let dlStackID = try XCTUnwrap(dlSetup.state.stacks.first?.id)
        let dlClip = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("deadline-clip".utf8))])
        let dlIngest = try await deadlineRepo.ingest(dlClip, source: .init(), now: baseTime, sessionIDs: [])
        let dlItem = try XCTUnwrap(dlIngest.state.items.first)
        // Jump clock past 1-hour retention RIGHT AT `.beforeManifestRename`!
        renameClock.armJumpOnRename(seconds: 3_605)
        do {
            _ = try await deadlineRepo.insertExplicitBatch(
                [.libraryOccurrence(dlItem.occurrenceToken, requireRecent: true)],
                intoStackID: dlStackID,
                now: nil,
                sessionIDs: []
            )
            XCTFail("Expected .beforeManifestRename deadline crossing to abort insertExplicitBatch")
        } catch DropShelfError.invalidLibraryReference {
            // Expected!
        }
        let afterDeadlineAbort = await deadlineRepo.currentSnapshot()
        XCTAssertTrue(afterDeadlineAbort.state.stacks.first(where: { $0.id == dlStackID })?.memberships.isEmpty == true, "Aborted rename must not add expired clip to stack")

        // 5. Full AppModel R4 checks: direct full-Settings latch, retryStorage latch, receipt-time grants,
        //    unlocked pause monotonicity, suspension cancellation recovery, NUL save text, conditional write,
        //    shelf-copy removal revocation, per-entry stack drop, cancel load/stack drop, & FIFO Auto-Stack target check.
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let gate = Wave3Gate()
        let payloadGate = Wave3Gate()
        let repo = try LibraryRepository(
            directory: dir,
            provider: keys,
            beforePayloadRead: { _ in await payloadGate.waitIfArmed() },
            beforeMutation: { await gate.waitIfArmed() }
        )
        _ = try await repo.load(now: Date())
        let board = NSPasteboard(name: .init("org.madeordinary.winnel.w3r4app.\(UUID().uuidString)"))
        let auth = Wave3MockAuth()
        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: board,
            monitorPermissionStatus: { .allowed },
            deviceAuthenticator: auth
        )
        let setup = try await repo.mutate { state in
            _ = try state.createStack(name: "R4Stack", itemIDs: [])
            _ = try state.createStack(name: "DeleteMeStack", itemIDs: [])
            state.settings.captureEnabled = true
            state.settings.capturePaused = true
            state.settings.onboardingComplete = true
            state.settings.automationControlEnabled = true
            state.settings.automationWriteEnabled = true
            state.settings.automationClipboardEnabled = true
            state.settings.automationReadEnabled = true
            state.snippets = [SavedSnippet(title: "StaticR4", body: "STATIC_SNIPPET_R4", createdAt: Date())]
        }
        let r4StackID = try XCTUnwrap(setup.state.stacks.first(where: { $0.name == "R4Stack" })?.id)
        let deleteMeStackID = try XCTUnwrap(setup.state.stacks.first(where: { $0.name == "DeleteMeStack" })?.id)
        let seedClip = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("r4-latest-clip".utf8))])
        let seedSnap = try await repo.ingest(seedClip, source: .init(), now: Date(), sessionIDs: [])
        let seedID = try XCTUnwrap(seedSnap.state.lastUserCopyID)
        model.retryStorage()
        for _ in 0..<200 where !model.effectiveAutomationReadAuthorized || model.state.items.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }

        // 5a. Codex H1 + Claude M1 + Claude L1: Canceled OFF write stays latched across direct `updateSettings(fullSettings)` AND `retryStorage()`!
        let lockOK = await model.setVaultLockEnabled(true)
        XCTAssertTrue(lockOK)
        gate.setArmed(true)
        model.updateSettings { $0.automationReadEnabled = false }
        await gate.requireEntered()
        model.lockLibrary()
        gate.release()
        await model.waitForSettingsWrite()
        await model.unlockLibrary()
        XCTAssertFalse(model.effectiveAutomationReadAuthorized)
        // Direct full-Settings overload copying rolled-back `model.state.settings` (like SettingsView's old helpers):
        var copiedSettings = model.state.settings
        copiedSettings.updateChecksEnabled = false
        model.updateSettings(copiedSettings)
        await model.waitForSettingsWrite()
        XCTAssertFalse(model.effectiveAutomationReadAuthorized, "Direct updateSettings(fullSettings) must NOT clear a revoked automation latch")
        // `retryStorage()` must ALSO preserve the revocation latch (and since vault lock is enabled, re-unlock after reload)!
        let retryBeforeAccessGen = model.accessGeneration
        model.retryStorage()
        for _ in 0..<200 where model.accessGeneration == retryBeforeAccessGen { try await Task.sleep(for: .milliseconds(5)) }
        await model.unlockLibrary()
        XCTAssertFalse(model.isLibraryLocked)
        XCTAssertFalse(model.effectiveAutomationReadAuthorized, "retryStorage() must preserve revoked automation consent latch")
        if case .failure(let code, _) = await model.automationSearchClips(query: "r4-latest", limit: 5) {
            XCTAssertEqual(code, .consentDisabled)
        } else { XCTFail("Expected consentDisabled after direct full-Settings write and retryStorage") }

        // 5b. Codex H2 + Claude L3: Receipt-time snapshot captured while OFF MUST NOT inherit a subsequent ON grant!
        let staleReadInvocation = model.captureAutomationInvocation(claimClipboard: false)
        XCTAssertFalse(staleReadInvocation.readAuthorizedAtReceipt)
        model.updateSettings { $0.automationReadEnabled = true; $0.automationClipboardEnabled = false }
        await model.waitForSettingsWrite()
        XCTAssertTrue(model.effectiveAutomationReadAuthorized)
        if case .failure(let code, _) = await model.automationSearchClips(query: "r4-latest", limit: 5, invocation: staleReadInvocation) {
            XCTAssertEqual(code, .consentDisabled, "Invocation captured before Read was enabled must NOT inherit post-receipt grant")
        } else { XCTFail("Expected consentDisabled for stale pre-grant Read invocation") }

        let staleClipboardInvocation = model.captureAutomationInvocation(claimClipboard: true)
        XCTAssertNil(staleClipboardInvocation.clipboardToken)
        XCTAssertFalse(staleClipboardInvocation.claimedClipboardAtReceipt)
        model.updateSettings { $0.automationClipboardEnabled = true }
        await model.waitForSettingsWrite()
        if case .failure(let code, _) = await model.automationCopyLatestClip(invocation: staleClipboardInvocation) {
            XCTAssertEqual(code, .consentDisabled, "Invocation captured before Clipboard automation was enabled must NOT claim a fresh token or run")
        } else { XCTFail("Expected consentDisabled for stale pre-grant Clipboard invocation") }

        // 5c. Codex H3 + Claude L2: Unlocked manual indefinite pause & longer timed pause must NEVER be weakened by timed `automationPauseCapture`!
        model.pause(until: nil)
        await model.waitForPendingMutations()
        XCTAssertFalse(model.isLibraryLocked)
        if case .success = await model.automationPauseCapture(minutes: 1) {
            let afterUnlockedIndef = await repo.currentSnapshot()
            XCTAssertEqual(afterUnlockedIndef.state.settings.capturePaused, true)
            XCTAssertNil(afterUnlockedIndef.state.settings.pauseUntil, "Unlocked indefinite pause must NEVER be weakened into a 1-minute timed pause")
        } else { XCTFail("Expected monotonic success preserving indefinite pause") }

        let thirtyMin = Date().addingTimeInterval(30 * 60)
        model.pause(until: thirtyMin)
        await model.waitForPendingMutations()
        if case .success(let msg) = await model.automationPauseCapture(minutes: 1) {
            let afterUnlockedTimed = await repo.currentSnapshot()
            let persistedUntil = try XCTUnwrap(afterUnlockedTimed.state.settings.pauseUntil)
            XCTAssertGreaterThanOrEqual(persistedUntil.timeIntervalSince1970, thirtyMin.timeIntervalSince1970 - 1.0, "Unlocked 30-minute pause must NEVER be shortened to 1 minute")
            XCTAssertTrue(msg.contains("30") || msg.contains("29"), "Timed pause reply must reflect effective preserved deadline, got \(msg)")
        } else { XCTFail("Expected monotonic success preserving longer 30-minute pause") }

        // 5d. Codex M3: Lifecycle suspension during pending indefinite `automationPauseCapture` cancels with `.suspendedOrRecovery`
        //     and MUST NOT leave capture stuck paused after `endSuspensionFromUser()`!
        model.resumeCaptureFromUser()
        await model.waitForSettingsWrite()
        for _ in 0..<200 where model.captureState != .active { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.captureState, .active)
        gate.setArmed(true)
        let pendingPauseTask = Task { @MainActor in
            await model.automationPauseCapture(minutes: nil)
        }
        await gate.requireEntered()
        model.handleLifecycleSuspension(screenLocked: true)
        gate.release()
        let pauseResult = await pendingPauseTask.value
        if case .failure(let code, _) = pauseResult {
            XCTAssertEqual(code, .suspendedOrRecovery, "Suspension canceling pending automation pause must report .suspendedOrRecovery")
        } else { XCTFail("Expected .suspendedOrRecovery, got \(pauseResult)") }
        model.endSuspensionFromUser()
        for _ in 0..<200 where model.captureState != .active { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.captureState, .active, "Capture must resume cleanly after wake when pending indefinite pause was rejected by suspension")
        await model.unlockLibrary()
        XCTAssertFalse(model.isLibraryLocked)

        // 5e. Codex M4: NUL-bearing `automationSaveText` returns `.invalidArgument` WITHOUT pausing capture or entering recovery!
        let nulOutcome = await model.automationSaveText("hello\0world", intoStackNamed: nil)
        if case .failure(let code, _) = nulOutcome {
            XCTAssertEqual(code, .invalidArgument)
        } else { XCTFail("Expected .invalidArgument for NUL-bearing save text, got \(nulOutcome)") }
        XCTAssertNil(model.recoveryMessage, "Invalid automation text must NOT trigger recovery")
        XCTAssertEqual(model.captureState, .active, "Invalid automation text must NOT pause capture")

        // 5f. Codex M1: Write-only `automationCopyLatestClip` AND non-`{{clipboard}}` `automationRunSnippet` refuse to overwrite a newer external copy!
        board.clearContents()
        board.setString("initial-board", forType: .string)
        let copyInv = model.captureAutomationInvocation(claimClipboard: true)
        board.clearContents()
        board.setString("newer-user-copy", forType: .string)
        if case .failure(let code, _) = await model.automationCopyLatestClip(invocation: copyInv) {
            XCTAssertEqual(code, .unavailable, "copy latest clip must NOT overwrite a newer external clipboard copy")
        } else { XCTFail("Expected .unavailable when clipboard changed before copy latest clip") }
        XCTAssertEqual(board.string(forType: .string), "newer-user-copy")

        let snipInv = model.captureAutomationInvocation(claimClipboard: true)
        board.clearContents()
        board.setString("newer-user-copy-2", forType: .string)
        if case .failure(let code, _) = await model.automationRunSnippet(named: "StaticR4", invocation: snipInv) {
            XCTAssertEqual(code, .unavailable, "non-{{clipboard}} run snippet must NOT overwrite a newer external clipboard copy")
        } else { XCTFail("Expected .unavailable when clipboard changed before non-{{clipboard}} snippet") }
        XCTAssertEqual(board.string(forType: .string), "newer-user-copy-2")

        // 5g. Codex M6: Removing a shelf entry while its `copyDropShelfEntry` payload read is gated revokes clipboard publication!
        model.stageLibraryItemsToDropShelf([seedID])
        let stagedEntryID = try XCTUnwrap(model.dropShelf.entries.first?.id)
        board.clearContents()
        board.setString("sentinel-before-shelf-copy", forType: .string)
        payloadGate.setArmed(true)
        model.copyDropShelfEntry(stagedEntryID)
        await payloadGate.requireEntered()
        model.removeDropShelfEntry(stagedEntryID)
        payloadGate.release()
        await model.waitForContentOperations()
        XCTAssertEqual(board.string(forType: .string), "sentinel-before-shelf-copy", "Removing shelf entry must revoke its pending library-item copy")

        // 5h. Codex M5: `cancelDropShelfLoads()` preserves existing shelf entries; `cancelStackDropLoads()` unblocks a stalled direct stack drop!
        model.stageLibraryItemsToDropShelf([seedID])
        XCTAssertEqual(model.dropShelf.entries.count, 1)
        let stalledShelfProvider = NSItemProvider()
        stalledShelfProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { _ in Progress(totalUnitCount: 1) }
        model.handleDropShelfProviders([stalledShelfProvider])
        XCTAssertTrue(model.isDropShelfLoading)
        model.cancelDropShelfLoads()
        await model.waitForDropShelfLoads()
        XCTAssertFalse(model.isDropShelfLoading)
        XCTAssertEqual(model.dropShelf.entries.count, 1, "cancelDropShelfLoads() must keep already-staged shelf entries intact")

        let stalledStackProvider = NSItemProvider()
        stalledStackProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { _ in Progress(totalUnitCount: 1) }
        model.handleStackDropProviders([stalledStackProvider], intoStackID: r4StackID)
        XCTAssertTrue(model.isStackDropLoading)
        model.cancelStackDropLoads()
        await model.waitForDropShelfLoads()
        XCTAssertFalse(model.isStackDropLoading)
        // Subsequent stack drop succeeds cleanly after canceling the stalled one!
        let goodStackProvider = NSItemProvider()
        goodStackProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data("after-cancel-stack-drop".utf8), nil); return nil
        }
        model.handleStackDropProviders([goodStackProvider], intoStackID: r4StackID)
        await model.waitForDropShelfLoads()
        await model.waitForPendingMutations()
        XCTAssertTrue(model.state.items.contains(where: { $0.textPreview.contains("after-cancel-stack-drop") }), "Direct stack drop must work after canceling a stalled stack drop")

        // 5i. Claude L4: Staging an unrelated shelf entry while a shelf-row-to-stack drop is queued does NOT revoke the drop!
        let shelfEntryToDrop = try XCTUnwrap(model.dropShelf.entries.first)
        let reorderData = try JSONEncoder().encode(DropShelfReorderPayload(entryID: shelfEntryToDrop.id, shelfGeneration: model.dropShelfGeneration))
        let shelfDragProvider = NSItemProvider()
        shelfDragProvider.registerDataRepresentation(forTypeIdentifier: DropShelfReorderPayload.contentType.identifier, visibility: .ownProcess) { cb in
            cb(reorderData, nil); return nil
        }
        gate.setArmed(true)
        let shelfDragBlocker = Task { _ = try? await repo.mutate { _ in } }
        await gate.requireEntered()
        model.handleStackDropProviders([shelfDragProvider], intoStackID: r4StackID)
        for _ in 0..<200 where await repo.queuedTransactionCount < 1 { try await Task.sleep(for: .milliseconds(5)) }
        // Stage another unrelated item on the shelf (bumps shelfGeneration, leaves `shelfEntryToDrop` present):
        let extUnrelated = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("unrelated-shelf-item".utf8))])
        XCTAssertTrue(model.stageExternalPayloadToDropShelf(extUnrelated, serializedByteCount: try JSONEncoder().encode(extUnrelated).count))
        gate.release()
        await shelfDragBlocker.value
        await model.waitForDropShelfLoads()
        await model.waitForPendingMutations()
        XCTAssertTrue(
            model.state.stacks.first(where: { $0.id == r4StackID })?.memberships.contains(where: { $0.itemID == seedID }) == true,
            "Staging an unrelated shelf item must NOT cancel an in-flight drag of a still-present shelf entry"
        )

        // 5j. Codex L3: Deleting the target stack before a queued `addAutoStackRule` acquires FIFO rejects the orphaned rule inside FIFO!
        gate.setArmed(true)
        let deleteTask = Task {
            _ = try? await repo.mutate { state in
                _ = state.deleteStack(deleteMeStackID, now: Date())
            }
        }
        await gate.requireEntered()
        let orphanRule = AutoStackRule(name: "OrphanTarget", kind: .text, textContains: "orphan", targetStackID: deleteMeStackID)
        XCTAssertTrue(model.addAutoStackRule(orphanRule))
        for _ in 0..<200 where await repo.queuedTransactionCount < 1 { try await Task.sleep(for: .milliseconds(5)) }
        gate.release()
        await deleteTask.value
        await model.waitForSettingsWrite()
        let afterOrphan = await repo.currentSnapshot()
        XCTAssertFalse(
            afterOrphan.state.settings.effectiveAutoStackRules.contains(where: { $0.id == orphanRule.id }),
            "Auto-stack rule targeting a stack deleted earlier in FIFO must be rejected and rolled back"
        )
    }

    // MARK: - R5 Regression: Durable Revocation Restart, Delayed Resume, Receipt Exclusions, Canonical Copy, Two-Stage Expiry, Plain-Text Boundary, Provider-Entry Cancel & Remote AE

    @MainActor func testR5DurableRevocationRestartDelayedResumeExclusionsCanonicalCopyTwoStageExpiryProviderCancelAndParity() async throws {
        // 1. Codex M3: Generic UTType.plainText (`public.plain-text`, +6 bytes vs `public.text`) raw boundary admission!
        let bomPlainText = try XCTUnwrap(String(repeating: "B", count: 60).data(using: .utf16))
        let shortTypeSize = try XCTUnwrap(WinnelPlatform.CapturePolicy().serializedSize(
            ClipPayload(representations: [.init(type: "public.text", data: bomPlainText)])
        ))
        let actualTypeSize = try XCTUnwrap(WinnelPlatform.CapturePolicy().serializedSize(
            ClipPayload(representations: [.init(type: UTType.plainText.identifier, data: bomPlainText)])
        ))
        XCTAssertGreaterThan(actualTypeSize, shortTypeSize)
        let genericPlainProvider = NSItemProvider()
        genericPlainProvider.registerDataRepresentation(forTypeIdentifier: UTType.plainText.identifier, visibility: .all) { cb in
            cb(bomPlainText, nil); return nil
        }
        let genericBoundaryDrop = await ExternalDropPayloadLoader.loadSingle(
            provider: genericPlainProvider,
            captureByteLimit: shortTypeSize,
            maxAllowedBudgetBytes: shortTypeSize,
            secretIgnore: .disabled
        )
        if case .rejectedTooLarge = genericBoundaryDrop.kind {
            // Expected: actual `public.plain-text` serialized size exceeds `shortTypeSize`!
        } else { XCTFail("Expected .rejectedTooLarge when public.plain-text serialized size exceeds exact ceiling") }

        // 2. Codex H4: Distinct `public.utf8-plain-text` ("Primary") + `public.text` ("Secondary") preserves "Primary" on Original Copy
        //    AND still evaluates "Secondary" for Secret Ignore!
        let dualBoardName = "org.madeordinary.winnel.w3r5dual.\(UUID().uuidString)"
        let dualBoard = NSPasteboard(name: .init(dualBoardName))
        let dualReader = PasteboardSnapshotReader(name: dualBoardName)
        let dualItem = NSPasteboardItem()
        dualItem.setData(Data("Primary".utf8), forType: .init("public.utf8-plain-text"))
        dualItem.setData(Data("Secondary".utf8), forType: .init("public.text"))
        dualBoard.clearContents()
        XCTAssertTrue(dualBoard.writeObjects([dualItem]))
        let dualCap = await dualReader.read(
            policy: WinnelPlatform.CapturePolicy(),
            source: .init(),
            excluded: [],
            previousForegroundID: nil,
            preflightPermission: .allowed,
            secretIgnore: .disabled
        )
        guard case let .captured(dualPayload, _) = dualCap else {
            XCTFail("Expected dual flavor capture, got \(dualCap)")
            return
        }
        XCTAssertEqual(dualPayload.plainText, "Primary")
        let customSecret = SecretIgnoreConfiguration(presetIDs: [], customRules: [ContentIgnoreRule(name: "Sec", pattern: "Secondary")])
        XCTAssertTrue(customSecret.matches(payload: dualPayload), "Secret Ignore must still inspect companion public.text")
        let dualOutService = PasteboardService(pasteboard: dualBoard)
        XCTAssertTrue(dualOutService.write(dualPayload))
        XCTAssertEqual(dualBoard.string(forType: .init("public.utf8-plain-text")), "Primary", "Original Copy must NOT overwrite primary UTF-8 with secondary public.text")

        // 3. Codex H5 + M6: Direct internal drag of an UNSAVED clip enforces recency inside FIFO, AND a clock advance
        //    armed at `.beforeManifestRename` and triggered INSIDE the final vault `isStillAuthorized()` callback
        //    right before `renameat` aborts with `.invalidLibraryReference` without mutating manifest!
        final class R5ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var now: Date
            private var beforeRenameArmed = false
            private var sawBeforeRename = false
            private var advancedInsideFinalAuth = false
            init(_ start: Date) { self.now = start }
            func current() -> Date { lock.withLock { now } }
            func armBeforeRename() { lock.withLock { beforeRenameArmed = true } }
            func onStage(_ stage: VaultCommitStage) {
                lock.withLock {
                    if beforeRenameArmed && stage == .beforeManifestRename {
                        sawBeforeRename = true
                    }
                }
            }
            func advanceIfAfterBeforeRename(_ seconds: TimeInterval) {
                lock.withLock {
                    if sawBeforeRename && !advancedInsideFinalAuth {
                        advancedInsideFinalAuth = true
                        now = now.addingTimeInterval(seconds)
                    }
                }
            }
            var reachedBothCheckpoints: Bool { lock.withLock { sawBeforeRename && advancedInsideFinalAuth } }
        }
        let t0 = Date(timeIntervalSince1970: 1_800_020_000)
        let r5Clock = R5ClockBox(t0)
        let directDir = try makeDirectory()
        let directRepo = try LibraryRepository(
            directory: directDir,
            provider: FixtureVaultKeys(),
            vaultFailureInjector: { stage in r5Clock.onStage(stage) },
            clock: { r5Clock.current() }
        )
        _ = try await directRepo.load(now: t0)
        let directSetup = try await directRepo.mutate { state in
            state.settings.retention = .oneHour
            _ = try state.createStack(name: "DirectStack", itemIDs: [])
        }
        let directStackID = try XCTUnwrap(directSetup.state.stacks.first?.id)
        let unsavedClip = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("unsaved-direct-clip".utf8))])
        let unsavedIngest = try await directRepo.ingest(unsavedClip, source: .init(), now: t0, sessionIDs: [])
        let unsavedItem = try XCTUnwrap(unsavedIngest.state.items.first)
        let directManifestBefore = try Data(contentsOf: directDir.appendingPathComponent("manifest.sealed"))
        r5Clock.armBeforeRename()
        do {
            _ = try await directRepo.insertExplicitBatch(
                [.libraryOccurrence(unsavedItem.occurrenceToken, requireRecent: false)],
                intoStackID: directStackID,
                now: nil,
                sessionIDs: [],
                isStillAuthorized: {
                    // Advances ONLY inside the vault's final `isStillAuthorized()` AFTER `.beforeManifestRename`!
                    r5Clock.advanceIfAfterBeforeRename(3_610)
                    return true
                }
            )
            XCTFail("Expected unsaved direct drop expiring during final vault isStillAuthorized to abort before rename")
        } catch DropShelfError.invalidLibraryReference {
            // Expected!
        }
        XCTAssertTrue(r5Clock.reachedBothCheckpoints, "Clock advance must occur specifically inside the post-.beforeManifestRename final authorization")
        XCTAssertEqual(try Data(contentsOf: directDir.appendingPathComponent("manifest.sealed")), directManifestBefore)
        let afterDirectAbort = await directRepo.currentSnapshot()
        XCTAssertTrue(afterDirectAbort.state.stacks.first(where: { $0.id == directStackID })?.memberships.isEmpty == true)

        // 4. Codex M2 + M7 + Claude L1: Stage-2 expiry during two-stage OCR-shed fallback does NOT trigger storage recovery!
        final class Stage2ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var now: Date
            private var renameCount = 0
            private var armed = false
            init(_ start: Date) { self.now = start }
            func current() -> Date { lock.withLock { now } }
            func arm() { lock.withLock { armed = true; renameCount = 0 } }
            func onStage(_ stage: VaultCommitStage) {
                lock.withLock {
                    guard armed, stage == .beforeManifestRename else { return }
                    renameCount += 1
                    if renameCount == 2 {
                        // Stage 1 committed OCR shed; cross retention deadline right before Stage 2 rename!
                        now = now.addingTimeInterval(3_610)
                    }
                }
            }
            var seenRenames: Int { lock.withLock { renameCount } }
        }
        // Anchor relative to current wall time (Codex M7) so `retryStorage()` never sees the fixture pre-expired!
        let s2Time = Date()
        let s2Clock = Stage2ClockBox(s2Time)
        let s2Dir = try makeDirectory()
        let s2Keys = FixtureVaultKeys()
        let s2OCR = String(repeating: "ocr-word ", count: 400).trimmingCharacters(in: .whitespaces)
        let s2Filler1 = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("s2-filler-1".utf8))])
        let s2Filler2 = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("s2-filler-2".utf8))])
        let s2Enc1 = try JSONEncoder().encode(s2Filler1)
        let s2Enc2 = try JSONEncoder().encode(s2Filler2)
        let s2Item1 = ClipboardItem(copiedAt: s2Time.addingTimeInterval(-120), kind: .text, textPreview: "s2-filler-1", payloadByteCount: s2Enc1.count, fingerprint: s2Filler1.fingerprint, isPinned: true, ocrText: s2OCR)
        let s2Item2 = ClipboardItem(copiedAt: s2Time.addingTimeInterval(-60), kind: .text, textPreview: "s2-filler-2", payloadByteCount: s2Enc2.count, fingerprint: s2Filler2.fingerprint, isPinned: true, ocrText: s2OCR)
        let s2RecentPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("s2-recent-clip".utf8))])
        let s2RecentEnc = try JSONEncoder().encode(s2RecentPayload)
        let s2RecentItem = ClipboardItem(copiedAt: s2Time, kind: .text, textPreview: "s2-recent-clip", payloadByteCount: s2RecentEnc.count, fingerprint: s2RecentPayload.fingerprint, isPinned: false, isRecent: true)
        let s2Stack = SavedStack(name: "S2Stack")
        let s2State = LibraryState(
            items: [s2Item1, s2Item2, s2RecentItem],
            stacks: [s2Stack],
            settings: {
                var s = Settings()
                s.retention = .oneHour
                s.captureEnabled = true
                s.capturePaused = true
                s.onboardingComplete = true
                return s
            }()
        )
        let s2ManifestBytes = try ManifestCodec.encode(s2State.persistentSnapshot(), formatVersion: ManifestCodec.binaryFormatVersion)
        var s2NoOCRState = s2State
        s2NoOCRState.items[0].ocrText = nil
        s2NoOCRState.items[0].ocrStatus = nil
        s2NoOCRState.items[1].ocrText = nil
        s2NoOCRState.items[1].ocrStatus = nil
        let s2ManifestNoOCRBytes = try ManifestCodec.encode(s2NoOCRState.persistentSnapshot(), formatVersion: ManifestCodec.binaryFormatVersion)
        let s2Overhead = EncryptedVault.sealOverhead
        let s2NewPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(repeating: 0x5A, count: 4_500))])
        let s2NewEnc = try JSONEncoder().encode(s2NewPayload)
        // Set `totalBytes` strictly between two-stage Step 2 peak (`existing + 2*noOCR + newPayload`)
        // and one-step peak (`existing + withOCR + noOCR + newPayload`) so `insertExplicitBatch`
        // MUST use two-stage commit: Stage 1 sheds OCR (~7.2 KiB), Stage 2 writes `newPayload` + saves `s2RecentItem`!
        // Account for `s2NewItem`'s manifest entry (`textPreview`/`searchText` up to ~2.6 KiB) in Step 2:
        let s2NewItemStub = ClipboardItem(
            copiedAt: s2Time,
            kind: .text,
            textPreview: String(repeating: "Z", count: 512),
            searchText: String(repeating: "Z", count: 2_048),
            payloadByteCount: s2NewEnc.count,
            fingerprint: s2NewPayload.fingerprint
        )
        var s2Step2EstState = s2NoOCRState
        s2Step2EstState.items.append(s2NewItemStub)
        s2Step2EstState.stacks[0].memberships = [
            StackMembership(itemID: s2RecentItem.id),
            StackMembership(itemID: s2NewItemStub.id)
        ]
        let s2ManifestStep2Bytes = try ManifestCodec.encode(s2Step2EstState.persistentSnapshot(), formatVersion: ManifestCodec.binaryFormatVersion)
        let existingPayloadsDisk = s2Enc1.count + s2Overhead + s2Enc2.count + s2Overhead + s2RecentEnc.count + s2Overhead
        let s2ManifestWithOCRDisk = s2ManifestBytes.count + s2Overhead
        let s2ManifestNoOCRDisk = s2ManifestNoOCRBytes.count + s2Overhead
        let s2ManifestStep2Disk = s2ManifestStep2Bytes.count + s2Overhead
        let s2NewPayloadDisk = s2NewEnc.count + s2Overhead
        let s2TwoStagePeak = max(
            existingPayloadsDisk + s2ManifestWithOCRDisk + s2ManifestNoOCRDisk,
            max(
                existingPayloadsDisk + s2ManifestNoOCRDisk + s2ManifestStep2Disk + s2NewPayloadDisk,
                existingPayloadsDisk + (2 * s2ManifestStep2Disk) + s2NewPayloadDisk
            )
        )
        let s2OneStepPeak = existingPayloadsDisk + s2ManifestWithOCRDisk + s2ManifestStep2Disk + s2NewPayloadDisk
        XCTAssertLessThan(s2TwoStagePeak + 512, s2OneStepPeak)
        let s2TightTotal = s2TwoStagePeak + 512
        let s2Limits = VaultLimits(payloadBytes: 64 * 1024, manifestBytes: 64 * 1024, totalBytes: s2TightTotal)
        do {
            let seedLimits = VaultLimits(payloadBytes: 64 * 1024, manifestBytes: 64 * 1024, totalBytes: 1024 * 1024)
            let v = try EncryptedVault(directory: s2Dir, keyProvider: s2Keys, limits: seedLimits)
            try await v.commit(
                manifest: s2ManifestBytes,
                newPayloads: [s2Item1.id: s2Enc1, s2Item2.id: s2Enc2, s2RecentItem.id: s2RecentEnc],
                retaining: [s2Item1.id, s2Item2.id, s2RecentItem.id]
            )
        }
        let s2Repo = try LibraryRepository(
            directory: s2Dir,
            provider: s2Keys,
            vaultLimits: s2Limits,
            vaultFailureInjector: { stage in s2Clock.onStage(stage) },
            clock: { s2Clock.current() }
        )
        _ = try await s2Repo.load(now: s2Time)
        let s2Model = AppModel(
            fixtureMode: true,
            repository: s2Repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r5s2.\(UUID().uuidString)"))
        )
        let s2BeforeGen = s2Model.accessGeneration
        s2Model.retryStorage()
        for _ in 0..<200 where s2Model.accessGeneration == s2BeforeGen { try await Task.sleep(for: .milliseconds(5)) }
        s2Model.stageLibraryItemsToDropShelf([s2RecentItem.id])
        XCTAssertTrue(s2Model.stageExternalPayloadToDropShelf(s2NewPayload, serializedByteCount: s2NewEnc.count, title: "S2Ext"))
        XCTAssertEqual(s2Model.dropShelf.entries.count, 2, "Both shelf entries must be staged before save")
        s2Clock.arm()
        s2Model.saveDropShelf(intoStackID: s2Stack.id)
        await s2Model.waitForPendingMutations()
        XCTAssertEqual(s2Clock.seenRenames, 2, "Test must have reached Stage 2 rename in two-stage OCR-shed fallback")
        let s2AfterSnap = await s2Repo.currentSnapshot()
        XCTAssertTrue(s2AfterSnap.state.stacks.first(where: { $0.id == s2Stack.id })?.memberships.isEmpty == true, "Aborted Stage-2 batch must NOT add stack memberships")
        XCTAssertEqual(s2Model.dropShelf.entries.count, 2, "Aborted Stage-2 batch must retain staged Drop Shelf entries")
        XCTAssertTrue(s2Model.dropShelfFeedback?.localizedCaseInsensitiveContains("expired") == true, "Expected expiry feedback, got \(String(describing: s2Model.dropShelfFeedback))")
        XCTAssertNil(s2Model.recoveryMessage, "Normal Stage-2 retention expiry must NEVER trigger storage recovery")
        XCTAssertFalse(s2Model.isHardRecovery)

        // 5. Codex H1 + Claude L2: Durable revocation across quit-while-locked + fresh AppModel restart (ZERO intervening settings writes)!
        let restartDir = try makeDirectory()
        let restartKeys = FixtureVaultKeys()
        let restartAuth = Wave3MockAuth()
        do {
            let restartGate = Wave3Gate()
            let restartRepo1 = try LibraryRepository(directory: restartDir, provider: restartKeys, beforeMutation: { await restartGate.waitIfArmed() })
            _ = try await restartRepo1.load(now: Date())
            _ = try await restartRepo1.mutate { state in
                state.settings.captureEnabled = true
                state.settings.capturePaused = true
                state.settings.onboardingComplete = true
                state.settings.automationReadEnabled = true
                state.settings.vaultLockEnabled = true
            }
            let restartSeed = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("restart-secret-item".utf8))])
            _ = try await restartRepo1.ingest(restartSeed, source: .init(), now: Date(), sessionIDs: [])
            let model1 = AppModel(
                fixtureMode: true,
                repository: restartRepo1,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r5r1.\(UUID().uuidString)")),
                deviceAuthenticator: restartAuth
            )
            let m1Before = model1.accessGeneration
            model1.retryStorage()
            for _ in 0..<200 where model1.accessGeneration == m1Before { try await Task.sleep(for: .milliseconds(5)) }
            await model1.unlockLibrary()
            XCTAssertTrue(model1.effectiveAutomationReadAuthorized)
            // Request Read OFF, cancel via Library Lock BEFORE it commits, and DO NOT make any other settings edit or unlock!
            restartGate.setArmed(true)
            model1.updateSettings { $0.automationReadEnabled = false }
            await restartGate.requireEntered()
            model1.lockLibrary()
            restartGate.release()
            await model1.waitForSettingsWrite()
            // Disk STILL has `automationReadEnabled == true` because Lock canceled the OFF write:
            let diskBeforeQuit = await restartRepo1.currentSnapshot()
            XCTAssertTrue(diskBeforeQuit.state.settings.effectiveAutomationReadEnabled)
        }

        // Simulate full app quit + relaunch (first repository released its vault flock): fresh LibraryRepository + fresh AppModel!
        let restartRepo2 = try LibraryRepository(directory: restartDir, provider: restartKeys)
        let model2 = AppModel(
            fixtureMode: true,
            repository: restartRepo2,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r5r2.\(UUID().uuidString)")),
            deviceAuthenticator: restartAuth
        )
        let m2Before = model2.accessGeneration
        model2.retryStorage()
        for _ in 0..<200 where model2.accessGeneration == m2Before { try await Task.sleep(for: .milliseconds(5)) }
        await model2.unlockLibrary()
        await model2.waitForSettingsWrite()
        XCTAssertFalse(model2.effectiveAutomationReadAuthorized, "Fresh relaunched AppModel must keep canceled automation opt-out CLOSED")
        if case .failure(let code, _) = await model2.automationSearchClips(query: "restart-secret", limit: 5) {
            XCTAssertEqual(code, .consentDisabled)
        } else { XCTFail("Fresh relaunched AppModel must fail automationSearchClips with .consentDisabled") }
        let diskAfterReconcile = await restartRepo2.currentSnapshot()
        XCTAssertFalse(diskAfterReconcile.state.settings.effectiveAutomationReadEnabled, "Unlocking fresh model must reconcile pending opt-out to encrypted manifest on disk")

        // 6. Codex H2 (delayed automation Resume after pending manual Pause), H3 (receipt-time app exclusions on {{clipboard}} snippet),
        //    M4 (copyAsCodeBlock occurrence liveness), M8 (multi-provider shelf drop preserves initial secret policy),
        //    L2 (true provider-entry cancellation + late completion), Claude L4 (concurrent search serialization), Claude L5 (Remote AE)!
        let mainDir = try makeDirectory()
        let mainGate = Wave3Gate()
        let mainPayloadGate = Wave3Gate()
        let mainRepo = try LibraryRepository(
            directory: mainDir,
            provider: FixtureVaultKeys(),
            beforePayloadRead: { _ in await mainPayloadGate.waitIfArmed() },
            beforeMutation: { await mainGate.waitIfArmed() }
        )
        _ = try await mainRepo.load(now: Date())
        let mainBoard = NSPasteboard(name: .init("org.madeordinary.winnel.w3r5main.\(UUID().uuidString)"))
        let activeFrontBundle = "com.example.secretvault"
        let mainModel = AppModel(
            fixtureMode: true,
            repository: mainRepo,
            pasteboard: mainBoard,
            monitorPermissionStatus: { .allowed },
            monitorFrontmostApplicationProvider: {
                (activeFrontBundle, "SecretVault")
            }
        )
        let mainSetup = try await mainRepo.mutate { state in
            _ = try state.createStack(name: "R5MainStack", itemIDs: [])
            state.settings.captureEnabled = true
            state.settings.capturePaused = true
            state.settings.onboardingComplete = true
            state.settings.excludedBundleIdentifiers = ["com.example.secretvault"]
            state.settings.enabledSecretIgnorePresets = [SecretIgnorePreset.awsAccessKeys.rawValue]
            state.settings.automationControlEnabled = true
            state.settings.automationClipboardEnabled = true
            state.settings.automationReadEnabled = true
            state.snippets = [SavedSnippet(title: "ExclClip", body: "VAL:{{clipboard}}", createdAt: Date())]
        }
        let mainStackID = try XCTUnwrap(mainSetup.state.stacks.first?.id)
        let codeClip = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("let x = 42".utf8))])
        let codeSnap = try await mainRepo.ingest(codeClip, source: .init(), now: Date(), sessionIDs: [])
        let codeID = try XCTUnwrap(codeSnap.state.lastUserCopyID)
        let mbBefore = mainModel.accessGeneration
        mainModel.retryStorage()
        for _ in 0..<200 where mainModel.accessGeneration == mbBefore { try await Task.sleep(for: .milliseconds(5)) }
        mainModel.resumeCaptureFromUser()
        await mainModel.waitForSettingsWrite()
        for _ in 0..<200 where mainModel.captureState != .active { try await Task.sleep(for: .milliseconds(5)) }

        // 6a. Codex H2: Delayed automation Resume captured while manual Pause is pending MUST NOT override the manual Pause!
        mainGate.setArmed(true)
        mainModel.pause(until: nil)
        await mainGate.requireEntered()
        let resumeDuringManualPause = mainModel.captureAutomationInvocation(claimClipboard: false)
        XCTAssertTrue(resumeDuringManualPause.captureStopPendingAtReceipt)
        mainGate.release()
        await mainModel.waitForPendingMutations()
        XCTAssertEqual(mainModel.captureState, .paused)
        if case .failure(let code, _) = await mainModel.automationResumeCapture(invocation: resumeDuringManualPause) {
            XCTAssertEqual(code, .invalidArgument, "Delayed Resume captured while manual Pause was pending must be rejected")
        } else { XCTFail("Expected .invalidArgument for Resume captured during pending manual Pause") }
        XCTAssertEqual(mainModel.captureState, .paused, "Manual Pause must remain active")

        // 6b. Codex H3: `{{clipboard}}` snippet captured while app exclusion was active MUST NOT inherit removed exclusion!
        mainModel.resumeCaptureFromUser()
        await mainModel.waitForSettingsWrite()
        for _ in 0..<200 where mainModel.captureState != .active { try await Task.sleep(for: .milliseconds(5)) }
        mainBoard.clearContents()
        mainBoard.setString("from-excluded-app", forType: .string)
        // Let monitor observe the board change under excluded bundle:
        try await Task.sleep(for: .milliseconds(250))
        let exclSnipInv = mainModel.captureAutomationInvocation(claimClipboard: true)
        XCTAssertTrue(exclSnipInv.excludedBundleIDsAtReceipt.contains("com.example.secretvault"))
        // Now remove the exclusion BEFORE running the captured snippet invocation!
        mainModel.updateSettings { $0.excludedBundleIdentifiers.removeAll() }
        await mainModel.waitForSettingsWrite()
        if case .failure(let code, _) = await mainModel.automationRunSnippet(named: "ExclClip", invocation: exclSnipInv) {
            XCTAssertEqual(code, .secretBlocked, "Snippet invocation captured while exclusion was active must NOT inherit weakened exclusions")
        } else { XCTFail("Expected .secretBlocked under receipt-time exclusion set") }

        // 6c. Codex M4: `copyAsCodeBlock` checks occurrence liveness so a clip deleted while payload read is gated never publishes!
        mainBoard.clearContents()
        mainBoard.setString("sentinel-code-block", forType: .string)
        mainPayloadGate.setArmed(true)
        mainModel.copyAsCodeBlock(codeID)
        await mainPayloadGate.requireEntered()
        mainModel.deleteEverywhere([codeID])
        mainPayloadGate.release()
        await mainModel.waitForPendingMutations()
        await mainModel.waitForContentOperations()
        XCTAssertEqual(mainBoard.string(forType: .string), "sentinel-code-block", "Deleted clip must NOT publish via copyAsCodeBlock")

        // 6d. Codex M8: Multi-provider shelf drop preserves initial Secret Ignore Policy even when disabled while provider 1 is stalled!
        let p1Gate = Wave3Gate()
        let p1Provider = NSItemProvider()
        p1Provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            Task.detached {
                await p1Gate.waitIfArmed()
                cb(Data("innocuous-first".utf8), nil)
            }
            return Progress(totalUnitCount: 1)
        }
        let p2Provider = NSItemProvider()
        p2Provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data("AKIAIOSFODNN7EXAMPLE".utf8), nil)
            return nil
        }
        p1Gate.setArmed(true)
        mainModel.handleDropShelfProviders([p1Provider, p2Provider])
        await p1Gate.requireEntered()
        // Disable Secret Ignore while provider 1 is stalled:
        mainModel.updateSettings { $0.enabledSecretIgnorePresets = nil }
        await mainModel.waitForSettingsWrite()
        p1Gate.release()
        await mainModel.waitForDropShelfLoads()
        XCTAssertEqual(mainModel.dropShelf.entries.count, 1, "Provider 1 should stage, while Provider 2 matching initial Secret Ignore must be blocked")
        XCTAssertFalse(mainModel.dropShelf.entries.contains(where: { $0.title.contains("AKIA") }))

        // 6e. Codex L2: True provider-entry cancellation verifies Progress.isCancelled AND late completion publishes nothing!
        let shelfEnterGate = Wave3Gate()
        final class LateCompletionBox: @unchecked Sendable {
            private let lock = NSLock()
            private var cb: ((Data?, Error?) -> Void)?
            private var prog: Progress?
            func store(cb: @escaping (Data?, Error?) -> Void, prog: Progress) { lock.withLock { self.cb = cb; self.prog = prog } }
            func progressCancelled() -> Bool { lock.withLock { prog?.isCancelled ?? false } }
            func fireLate() {
                let fn = lock.withLock { let f = cb; cb = nil; return f }
                fn?(Data("late-should-never-publish".utf8), nil)
            }
        }
        let lateBox = LateCompletionBox()
        let realStalledProvider = NSItemProvider()
        realStalledProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            let p = Progress(totalUnitCount: 1)
            lateBox.store(cb: cb, prog: p)
            Task.detached { await shelfEnterGate.waitIfArmed() }
            return p
        }
        shelfEnterGate.setArmed(true)
        mainModel.handleStackDropProviders([realStalledProvider], intoStackID: mainStackID)
        await shelfEnterGate.requireEntered()
        mainModel.cancelStackDropLoads()
        await mainModel.waitForDropShelfLoads()
        XCTAssertTrue(lateBox.progressCancelled(), "Canceling active stalled provider must cancel its Progress")
        lateBox.fireLate()
        shelfEnterGate.release()
        await mainModel.waitForPendingMutations()
        XCTAssertFalse(mainModel.state.items.contains(where: { $0.textPreview.contains("late-should-never-publish") }))

        // 6f. Claude L4 + Codex L8: Concurrent `automationSearchClips` is serialized via `automationSearchInFlight` (.rateLimited),
        //     bounded with a non-deadlocking task timeout and guaranteed gate release!
        mainGate.setArmed(true)
        defer { mainGate.release() }
        let searchBlocker = Task { _ = try? await mainRepo.mutate { _ in } }
        await mainGate.requireEntered()
        let firstSearch = Task { @MainActor in
            await mainModel.automationSearchClips(query: "anything", limit: 5)
        }
        for _ in 0..<200 where await mainRepo.queuedTransactionCount < 1 { try await Task.sleep(for: .milliseconds(5)) }
        var secondOutcome: AutomationOutcome? = nil
        let secondSearch = Task { @MainActor in
            secondOutcome = await mainModel.automationSearchClips(query: "concurrent", limit: 5)
        }
        for _ in 0..<200 where secondOutcome == nil { try await Task.sleep(for: .milliseconds(5)) }
        // Assert prompt rejection WHILE the FIFO blocker is still held (Codex R7 L4)!
        if case .failure(let code, _) = secondOutcome {
            XCTAssertEqual(code, .rateLimited, "Concurrent automation search must be rejected promptly while FIFO blocker is held")
        } else { XCTFail("Expected prompt .rateLimited during FIFO contention, got \(String(describing: secondOutcome))") }
        mainGate.release()
        await searchBlocker.value
        _ = await firstSearch.value
        await secondSearch.value

        // 6g. Claude L5: Remote Apple Event (`eppc://`) is rejected by `WinnelAutomationBridge.isRemoteAppleEvent`!
        let eppcDesc = try XCTUnwrap(NSAppleEventDescriptor(descriptorType: DescType(typeApplicationURL), data: Data("eppc://remote-host.local/Winnel".utf8)))
        let remoteEvent = NSAppleEventDescriptor(eventClass: AEEventClass(0x574E4C41), eventID: AEEventID(0x53524348), targetDescriptor: eppcDesc, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        XCTAssertTrue(WinnelAutomationBridge.isRemoteAppleEvent(remoteEvent), "Remote Apple Events (eppc://) must be rejected")
        let localEvent = NSAppleEventDescriptor(eventClass: AEEventClass(0x574E4C41), eventID: AEEventID(0x53524348), targetDescriptor: .currentProcess(), returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        XCTAssertFalse(WinnelAutomationBridge.isRemoteAppleEvent(localEvent))
    }

    // MARK: - R6 Regression: OFF->ON->OFF Journal Durability, Delete All Data Revocation, Manual Pause Supersede, Tag Cap, Empty Shelf Hide & Routine Delete Drop Survival

    @MainActor func testR6JournalOffOnOffDeleteAllRevocationManualPauseSupersedeTagCapEmptyShelfHideAndRoutineDeleteDropSurvival() async throws {
        // 1. Codex H1: Gated OFF (A) -> ON (B) -> OFF (C, canceled by Lock) -> Quit -> Fresh Restart keeps Read OFF!
        let jDir = try makeDirectory()
        let jKeys = FixtureVaultKeys()
        let jAuth = Wave3MockAuth()
        // Clean seed with vaultLockEnabled + automationReadEnabled = true on disk:
        do {
            var seedSettings = Settings()
            seedSettings.captureEnabled = true
            seedSettings.capturePaused = true
            seedSettings.onboardingComplete = true
            seedSettings.automationReadEnabled = true
            seedSettings.vaultLockEnabled = true
            let seedClip = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("journal-off-on-off".utf8))])
            let seedEnc = try JSONEncoder().encode(seedClip)
            let seedItem = ClipboardItem(copiedAt: Date(), kind: .text, textPreview: "journal-off-on-off", payloadByteCount: seedEnc.count, fingerprint: seedClip.fingerprint)
            let seedState = LibraryState(items: [seedItem], settings: seedSettings)
            let v = try EncryptedVault(directory: jDir, keyProvider: jKeys)
            try await v.commit(
                manifest: try ManifestCodec.encode(seedState.persistentSnapshot()),
                newPayloads: [seedItem.id: seedEnc],
                retaining: [seedItem.id]
            )
        }
        do {
            final class ThreeWriteGate: @unchecked Sendable {
                private let lock = NSLock()
                private var active = false
                private var count = 0
                let gate1 = Wave3Gate()
                let gate3 = Wave3Gate()
                func arm() { lock.withLock { active = true; count = 0; gate1.setArmed(true); gate3.setArmed(true) } }
                func onMutation() async {
                    let idx: Int? = lock.withLock {
                        guard active else { return nil }
                        count += 1
                        return count
                    }
                    if idx == 1 { await gate1.waitIfArmed() }
                    else if idx == 3 { await gate3.waitIfArmed() }
                }
            }
            let twg = ThreeWriteGate()
            let repo1 = try LibraryRepository(directory: jDir, provider: jKeys, beforeMutation: { await twg.onMutation() })
            let model1 = AppModel(
                fixtureMode: true,
                repository: repo1,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r6j1.\(UUID().uuidString)")),
                deviceAuthenticator: jAuth
            )
            let b1 = model1.accessGeneration
            model1.retryStorage()
            for _ in 0..<200 where model1.accessGeneration == b1 { try await Task.sleep(for: .milliseconds(5)) }
            await model1.unlockLibrary()
            XCTAssertTrue(model1.effectiveAutomationReadAuthorized)

            // Queue OFF (A), ON (B), OFF (C):
            twg.arm()
            model1.updateSettings { $0.automationReadEnabled = false } // A (write 1)
            await twg.gate1.requireEntered()
            model1.updateSettings { $0.automationReadEnabled = true }  // B (write 2)
            model1.updateSettings { $0.automationReadEnabled = false } // C (write 3)
            // Release A (commits OFF) and B (commits ON); C pauses at gate3!
            twg.gate1.release()
            await twg.gate3.requireEntered()
            // Library Lock cancels C BEFORE C commits (so disk holds B's ON)!
            model1.lockLibrary()
            twg.gate3.release()
            await model1.waitForSettingsWrite()
            let diskAfterB = await repo1.currentSnapshot()
            XCTAssertTrue(diskAfterB.state.settings.effectiveAutomationReadEnabled, "Disk must still hold write B's ON after lock canceled C")
        }
        // Fresh restart on `jDir`: journal MUST STILL contain "read" (write A must NOT have erased write C's journal entry)!
        do {
            let repo2 = try LibraryRepository(directory: jDir, provider: jKeys)
            let model2 = AppModel(
                fixtureMode: true,
                repository: repo2,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r6j2.\(UUID().uuidString)")),
                deviceAuthenticator: jAuth
            )
            let b2 = model2.accessGeneration
            model2.retryStorage()
            for _ in 0..<200 where model2.accessGeneration == b2 { try await Task.sleep(for: .milliseconds(5)) }
            await model2.unlockLibrary()
            await model2.waitForSettingsWrite()
            XCTAssertFalse(model2.effectiveAutomationReadAuthorized, "Older OFF (A) must NEVER erase newer canceled OFF (C) from revocation journal")
            let reconciledDisk = await repo2.currentSnapshot()
            XCTAssertFalse(reconciledDisk.state.settings.effectiveAutomationReadEnabled, "Fresh model must reconcile canceled OFF (C) to disk")
        }

        // 2. Codex H2 + Claude M1: Delete All Data with pending Read OFF atomically persists Read OFF and stays OFF on fresh restart!
        let eraseDir = try makeDirectory()
        let eraseKeys = FixtureVaultKeys()
        do {
            let eraseGate = Wave3Gate()
            let eRepo1 = try LibraryRepository(directory: eraseDir, provider: eraseKeys, beforeMutation: { await eraseGate.waitIfArmed() })
            _ = try await eRepo1.load(now: Date())
            _ = try await eRepo1.mutate { state in
                state.settings.captureEnabled = true
                state.settings.capturePaused = true
                state.settings.onboardingComplete = true
                state.settings.automationReadEnabled = true
            }
            let eModel1 = AppModel(
                fixtureMode: true,
                repository: eRepo1,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r6e1.\(UUID().uuidString)"))
            )
            let eb1 = eModel1.accessGeneration
            eModel1.retryStorage()
            for _ in 0..<200 where eModel1.accessGeneration == eb1 { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(eModel1.effectiveAutomationReadAuthorized)

            eraseGate.setArmed(true)
            eModel1.updateSettings { $0.automationReadEnabled = false }
            await eraseGate.requireEntered()
            // Confirm Delete All Data BEFORE the OFF write commits!
            eModel1.deleteAllData()
            eraseGate.release()
            await eModel1.waitForSettingsWrite()
            await eModel1.waitForPendingMutations()

            XCTAssertFalse(eModel1.effectiveAutomationReadAuthorized, "Delete All Data must NOT reopen a pending automation opt-out")
            let snapAfterErase = await eRepo1.currentSnapshot()
            XCTAssertNil(snapAfterErase.state.settings.automationReadEnabled, "Reset manifest must atomically clear revoked automation flag")
        }
        do {
            let eRepo2 = try LibraryRepository(directory: eraseDir, provider: eraseKeys)
            let eModel2 = AppModel(
                fixtureMode: true,
                repository: eRepo2,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r6e2.\(UUID().uuidString)"))
            )
            let eb2 = eModel2.accessGeneration
            eModel2.retryStorage()
            for _ in 0..<200 where eModel2.accessGeneration == eb2 { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(eModel2.effectiveAutomationReadAuthorized, "Revoked automation opt-out must stay OFF after Delete All Data + fresh restart")
        }

        // 3. Codex M1 (delayed automation Pause superseded by newer manual timed Pause),
        //    Codex L1 (disabling empty Drop Shelf fires onHideDropShelf),
        //    Codex L5 (addAutoStackRule rejects > 4 distinct tags),
        //    Claude L1 (routine deleteEverywhere does NOT cancel unrelated in-flight Drop Shelf load),
        //    Codex L6 (explicit cancelStackDropLoads reports "Stack drop canceled." instead of privacy-rule error)!
        let uDir = try makeDirectory()
        let uGate = Wave3Gate()
        let uRepo = try LibraryRepository(directory: uDir, provider: FixtureVaultKeys(), beforeMutation: { await uGate.waitIfArmed() })
        _ = try await uRepo.load(now: Date())
        let uSetup = try await uRepo.mutate { state in
            _ = try state.createStack(name: "UStack", itemIDs: [])
            state.settings.captureEnabled = true
            state.settings.capturePaused = true
            state.settings.onboardingComplete = true
            state.settings.automationControlEnabled = true
        }
        let uStackID = try XCTUnwrap(uSetup.state.stacks.first?.id)
        let uClip = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("routine-delete-me".utf8))])
        let uIngest = try await uRepo.ingest(uClip, source: .init(), now: Date(), sessionIDs: [])
        let uClipID = try XCTUnwrap(uIngest.state.lastUserCopyID)
        let uModel = AppModel(
            fixtureMode: true,
            repository: uRepo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r6u.\(UUID().uuidString)")),
            monitorPermissionStatus: { .allowed }
        )
        let ub = uModel.accessGeneration
        uModel.retryStorage()
        for _ in 0..<200 where uModel.accessGeneration == ub { try await Task.sleep(for: .milliseconds(5)) }
        uModel.resumeCaptureFromUser()
        await uModel.waitForSettingsWrite()
        for _ in 0..<200 where uModel.captureState != .active { try await Task.sleep(for: .milliseconds(5)) }

        // 3a. Codex M1: Indefinite automation Pause captured BEFORE a newer manual 15-minute pause is rejected as superseded!
        let earlyAutoPauseInv = uModel.captureAutomationInvocation(claimClipboard: false)
        let fifteenMin = Date().addingTimeInterval(15 * 60)
        uModel.pause(until: fifteenMin)
        await uModel.waitForPendingMutations()
        if case .failure(let code, _) = await uModel.automationPauseCapture(minutes: nil, invocation: earlyAutoPauseInv) {
            XCTAssertEqual(code, .unavailable, "Delayed automation pause must be rejected when a newer manual pause occurred")
        } else { XCTFail("Expected .unavailable for delayed automation pause superseded by manual timed pause") }
        let snapAfterManualPause = await uRepo.currentSnapshot()
        XCTAssertNotNil(snapAfterManualPause.state.settings.pauseUntil, "Newer manual 15-minute pause deadline must stay intact")

        // 3b. Codex L5: `addAutoStackRule` rejects > 4 distinct tags with specific error feedback!
        let fiveTagRule = AutoStackRule(name: "FiveTags", kind: .text, targetStackID: uStackID, autoTags: ["a", "b", "c", "d", "e"])
        XCTAssertFalse(uModel.addAutoStackRule(fiveTagRule), "addAutoStackRule must reject > 4 distinct tags")
        XCTAssertTrue(uModel.status.contains("4"))

        // 3c. Claude L1: Routine `deleteEverywhere` MUST NOT cancel an unrelated in-flight Drop Shelf load!
        let shelfLoadGate = Wave3Gate()
        shelfLoadGate.setArmed(true)
        let slowDropProvider = NSItemProvider()
        slowDropProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            Task.detached {
                await shelfLoadGate.waitIfArmed()
                cb(Data("survives-routine-delete".utf8), nil)
            }
            return Progress(totalUnitCount: 1)
        }
        uModel.handleDropShelfProviders([slowDropProvider])
        await shelfLoadGate.requireEntered()
        uModel.deleteEverywhere([uClipID])
        await uModel.waitForPendingMutations()
        shelfLoadGate.release()
        await uModel.waitForDropShelfLoads()
        XCTAssertEqual(uModel.dropShelf.entries.count, 1, "Routine deleteEverywhere must NOT cancel unrelated in-flight Drop Shelf loads")
        uModel.clearDropShelf()
        XCTAssertTrue(uModel.dropShelf.isEmpty)

        // 3d. Codex L1: Disabling Drop Shelf when empty STILL invokes `onHideDropShelf`!
        var hidEmptyShelf = false
        uModel.onHideDropShelf = { hidEmptyShelf = true }
        uModel.updateSettings { $0.dropShelfEnabled = false }
        await uModel.waitForSettingsWrite()
        XCTAssertTrue(hidEmptyShelf, "Disabling an empty Drop Shelf must still hide its floating panel")

        // 3e. Codex L6: Explicitly canceling a stack drop waiting behind FIFO reports "Stack drop canceled." (NOT privacy-rule change)!
        uGate.setArmed(true)
        let stackBlocker = Task { _ = try? await uRepo.mutate { _ in } }
        await uGate.requireEntered()
        let queuedStackProvider = NSItemProvider()
        queuedStackProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data("queued-cancel-stack-item".utf8), nil); return nil
        }
        uModel.handleStackDropProviders([queuedStackProvider], intoStackID: uStackID)
        for _ in 0..<200 where await uRepo.queuedTransactionCount < 1 { try await Task.sleep(for: .milliseconds(5)) }
        uModel.cancelStackDropLoads()
        XCTAssertTrue(uModel.isStackDropLoading, "Busy state must remain accurate until canceled transaction settles")
        uGate.release()
        await stackBlocker.value
        await uModel.waitForDropShelfLoads()
        XCTAssertFalse(uModel.isStackDropLoading)
        XCTAssertEqual(uModel.status, "Stack drop canceled.")
    }

    // MARK: - R7 Isolated-Process Helper (Invoked via child `xcrun xctest` by `testR7...`)

    @MainActor func testR7IsolatedProcessJournalHelper() async throws {
        guard let vaultPath = ProcessInfo.processInfo.environment["WINNEL_R7_JOURNAL_VAULT_DIR"],
              let keyB64 = ProcessInfo.processInfo.environment["WINNEL_R7_JOURNAL_KEY_B64"],
              let keyData = Data(base64Encoded: keyB64) else {
            return
        }
        let mode = ProcessInfo.processInfo.environment["WINNEL_R7_JOURNAL_MODE"] ?? "standard"
        let dir = URL(fileURLWithPath: vaultPath, isDirectory: true)
        let keys = StaticTestVaultKeys(bytes: keyData)
        let auth = Wave3MockAuth(); auth.nextResult = .authenticated

        if mode == "r13_post_mutation_read_off" {
            // Codex R13 H1 / R14 M7: After post-unlink, post-rename, or Storage Retry dir-fsync
            // failure, a subsequent canceled OFF persisted via shutdown manifest fallback MUST keep
            // Read disabled across a fresh isolated OS process restart! Verify positive load & raw
            // manifest invariants BEFORE unlock reconciliation runs.
            let repo = try LibraryRepository(directory: dir, provider: keys)
            let model = AppModel(
                fixtureMode: true,
                repository: repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r13h1child.\(UUID().uuidString)")),
                deviceAuthenticator: auth
            )
            let before = model.accessGeneration
            model.retryStorage()
            for _ in 0..<400 where model.accessGeneration == before || !model.libraryReady {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(model.libraryReady, "M7: Isolated child must finish loading vault")
            XCTAssertNil(model.recoveryMessage, "M7: Isolated child must load cleanly without recovery")
            XCTAssertTrue(model.isLibraryLocked, "M7: Isolated child must start locked")
            let rawBeforeUnlock = (await repo.currentSnapshot()).state.settings
            XCTAssertTrue(rawBeforeUnlock.onboardingComplete, "M7: Seeded positive onboardingComplete invariant must be present in loaded manifest")
            XCTAssertFalse(rawBeforeUnlock.effectiveAutomationReadEnabled, "M7: Encrypted manifest itself must ALREADY have Read OFF before unlock reconciliation")
            await model.unlockLibrary()
            await model.waitForSettingsWrite()
            XCTAssertFalse(model.isLibraryLocked, "M7: Unlock must succeed")
            XCTAssertTrue(model.libraryReady && model.recoveryMessage == nil)
            XCTAssertTrue(model.state.settings.onboardingComplete, "M7: Unlocked state must carry seeded onboardingComplete invariant")
            XCTAssertFalse(model.effectiveAutomationReadAuthorized, "Post-mutation dir-sync failure followed by canceled OFF must keep Read OFF after restart")
            let outcome = await model.automationSearchClips(query: "", limit: 5)
            if case .failure(let code, _) = outcome {
                XCTAssertEqual(code, .consentDisabled)
            } else {
                XCTFail("Expected .consentDisabled for Read after R13 H1 restart, got \(outcome)")
            }
            let diskSnap = await repo.currentSnapshot()
            XCTAssertFalse(diskSnap.state.settings.effectiveAutomationReadEnabled)
            print("WINNEL_R13_H1_RESTART_OK")
            fflush(stdout)
            return
        }

        if mode == "locked_write_persistent_journal_fail" {
            // Codex R9 H1 / R14 M7: Persistent sibling-journal failure maintained through lock AND shutdown!
            // Shutdown must have persisted `automationWriteEnabled = nil` directly into the
            // encrypted manifest so restart stays OFF even with zero journal file on disk!
            XCTAssertFalse(FileManager.default.fileExists(atPath: AutomationRevocationJournal.journalURL(for: dir).path), "Expected zero journal file after persistent journal failure")
            XCTAssertEqual(AutomationRevocationJournal.load(for: dir), .loaded([]))
            let repo = try LibraryRepository(directory: dir, provider: keys)
            let model = AppModel(
                fixtureMode: true,
                repository: repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r9child.\(UUID().uuidString)")),
                deviceAuthenticator: auth
            )
            let before = model.accessGeneration
            model.retryStorage()
            for _ in 0..<400 where model.accessGeneration == before || !model.libraryReady {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(model.libraryReady, "M7: Isolated child must finish loading vault")
            XCTAssertNil(model.recoveryMessage, "M7: Isolated child must load cleanly without recovery")
            XCTAssertTrue(model.isLibraryLocked, "M7: Isolated child must start locked")
            let rawBeforeUnlock = (await repo.currentSnapshot()).state.settings
            XCTAssertTrue(rawBeforeUnlock.onboardingComplete, "M7: Seeded onboardingComplete invariant must be present in loaded manifest")
            XCTAssertFalse(rawBeforeUnlock.effectiveAutomationWriteEnabled, "M7: Encrypted manifest itself must ALREADY have Write OFF before unlock")
            await model.unlockLibrary()
            await model.waitForSettingsWrite()
            XCTAssertFalse(model.isLibraryLocked)
            XCTAssertTrue(model.state.settings.onboardingComplete)
            XCTAssertFalse(model.effectiveAutomationWriteAuthorized, "Shutdown manifest fallback MUST keep write automation OFF after restart")
            let saveOutcome = await model.automationSaveText("should-not-save-r9", intoStackNamed: nil)
            if case .failure(let code, _) = saveOutcome {
                XCTAssertEqual(code, .consentDisabled)
            } else {
                XCTFail("Expected .consentDisabled after persistent-journal-fail shutdown restart, got \(saveOutcome)")
            }
            let diskSnap = await repo.currentSnapshot()
            XCTAssertFalse(diskSnap.state.settings.effectiveAutomationWriteEnabled)
            print("WINNEL_R9_PERSISTENT_FAIL_OK")
            fflush(stdout)
            return
        }

        if mode == "locked_write" {
            // Codex R8 H1 / R14 M7: Failed journal write -> lock WITHOUT intervening settings change or unlock -> shutdown ->
            // isolated restart MUST still have `write` disabled via journal retry and reconcile OFF to disk!
            let repo = try LibraryRepository(directory: dir, provider: keys)
            let model = AppModel(
                fixtureMode: true,
                repository: repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r8child.\(UUID().uuidString)")),
                deviceAuthenticator: auth
            )
            let before = model.accessGeneration
            model.retryStorage()
            for _ in 0..<400 where model.accessGeneration == before || !model.libraryReady {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(model.libraryReady, "M7: Isolated child must finish loading vault")
            XCTAssertNil(model.recoveryMessage)
            XCTAssertTrue(model.isLibraryLocked)
            let rawBeforeUnlock = (await repo.currentSnapshot()).state.settings
            XCTAssertTrue(rawBeforeUnlock.onboardingComplete, "M7: Seeded onboardingComplete invariant must be present")
            await model.unlockLibrary()
            await model.waitForSettingsWrite()
            XCTAssertFalse(model.isLibraryLocked)
            XCTAssertTrue(model.state.settings.onboardingComplete)
            XCTAssertFalse(model.effectiveAutomationWriteAuthorized, "Failed-journal opt-out retried on lock/shutdown MUST stay OFF after restart")
            let saveOutcome = await model.automationSaveText("should-not-save", intoStackNamed: nil)
            if case .failure(let code, _) = saveOutcome {
                XCTAssertEqual(code, .consentDisabled)
            } else {
                XCTFail("Expected .consentDisabled for write after locked restart, got \(saveOutcome)")
            }
            let diskSnap = await repo.currentSnapshot()
            XCTAssertFalse(diskSnap.state.settings.effectiveAutomationWriteEnabled, "Encrypted manifest must reconcile write OFF on unlock")
            print("WINNEL_R8_LOCKED_RESTART_OK")
            fflush(stdout)
            return
        }

        // 1. Fresh OS process loads the vault whose manifest still has Read = ON on disk,
        //    while the atomic sibling journal records `"read"`!
        do {
            let repo = try LibraryRepository(directory: dir, provider: keys)
            let model = AppModel(
                fixtureMode: true,
                repository: repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r7child1.\(UUID().uuidString)")),
                deviceAuthenticator: auth
            )
            let before = model.accessGeneration
            model.retryStorage()
            for _ in 0..<400 where model.accessGeneration == before || !model.libraryReady {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(model.libraryReady)
            XCTAssertNil(model.recoveryMessage)
            XCTAssertTrue(model.isLibraryLocked)
            let rawBeforeUnlock = (await repo.currentSnapshot()).state.settings
            XCTAssertTrue(rawBeforeUnlock.onboardingComplete)
            XCTAssertTrue(rawBeforeUnlock.effectiveAutomationReadEnabled, "Standard mode expects manifest ON with sibling journal override before unlock")
            await model.unlockLibrary()
            await model.waitForSettingsWrite()
            XCTAssertFalse(model.isLibraryLocked)
            XCTAssertTrue(model.state.settings.onboardingComplete)

            XCTAssertFalse(model.effectiveAutomationReadAuthorized, "Isolated process MUST honor persisted revocation journal")
            let searchOutcome = await model.automationSearchClips(query: "", limit: 5)
            if case .failure(let code, _) = searchOutcome {
                XCTAssertEqual(code, .consentDisabled)
            } else {
                XCTFail("Isolated process must reject search clips while revoked, got \(searchOutcome)")
            }
            let diskAfterReconcile = await repo.currentSnapshot()
            XCTAssertFalse(diskAfterReconcile.state.settings.effectiveAutomationReadEnabled, "Isolated process must reconcile canceled OFF into encrypted manifest")

            // 2. Commit Control = ON and corrupt the on-disk journal before closing this repo so a
            //    second fresh model in this isolated process must FAIL CLOSED across all 4 capabilities!
            _ = try await repo.mutate { state in
                state.settings.automationControlEnabled = true
                state.settings.vaultLockEnabled = false
            }
        }
        let journalPath = AutomationRevocationJournal.journalURL(for: dir)
        try Data("not-valid-json{{{".utf8).write(to: journalPath, options: .atomic)
        do {
            let repoCorrupt = try LibraryRepository(directory: dir, provider: keys)
            let modelCorrupt = AppModel(
                fixtureMode: true,
                repository: repoCorrupt,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r7child2.\(UUID().uuidString)")),
                deviceAuthenticator: auth
            )
            let beforeCorrupt = modelCorrupt.accessGeneration
            modelCorrupt.retryStorage()
            for _ in 0..<200 where modelCorrupt.accessGeneration == beforeCorrupt { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(modelCorrupt.libraryReady, "Corrupted-journal second load must succeed in loading encrypted vault")
            XCTAssertNil(modelCorrupt.recoveryMessage, "Corrupted-journal second load must not enter storage recovery")
            XCTAssertTrue(modelCorrupt.state.settings.onboardingComplete, "Corrupted-journal second load must prove seeded positive onboardingComplete == true")
            XCTAssertFalse(modelCorrupt.effectiveAutomationControlAuthorized, "Corrupted journal must fail closed for Control")
            XCTAssertFalse(modelCorrupt.effectiveAutomationWriteAuthorized, "Corrupted journal must fail closed for Write")
            XCTAssertFalse(modelCorrupt.effectiveAutomationClipboardAuthorized, "Corrupted journal must fail closed for Clipboard")
            XCTAssertFalse(modelCorrupt.effectiveAutomationReadAuthorized, "Corrupted journal must fail closed for Read")
            await modelCorrupt.waitForSettingsWrite()
            let reconciledAfterCorrupt = await repoCorrupt.currentSnapshot()
            XCTAssertFalse(reconciledAfterCorrupt.state.settings.effectiveAutomationControlEnabled, "Corrupt journal reconciliation must disable committed ON capabilities")
        }
        print("WINNEL_R7_ISOLATED_JOURNAL_OK")
        fflush(stdout)
    }

    private func runIsolatedJournalProcess(
        vaultDir: URL,
        keyBytes: Data,
        mode: String = "standard",
        expectedMarker: String,
        timeoutSeconds: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let bundlePath = Bundle(for: Wave3AppTests.self).bundlePath
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", "WinnelAppTests.Wave3AppTests/testR7IsolatedProcessJournalHelper", bundlePath]
        var env = ProcessInfo.processInfo.environment
        env["WINNEL_R7_JOURNAL_VAULT_DIR"] = vaultDir.path
        env["WINNEL_R7_JOURNAL_KEY_B64"] = keyBytes.base64EncodedString()
        env["WINNEL_R7_JOURNAL_MODE"] = mode
        child.environment = env
        let pipe = Pipe()
        child.standardOutput = pipe
        child.standardError = pipe

        final class PipeOutputCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var buffer = Data()
            func append(_ chunk: Data) { lock.withLock { buffer.append(chunk) } }
            func text() -> String { lock.withLock { String(data: buffer, encoding: .utf8) ?? "" } }
        }
        let collector = PipeOutputCollector()
        let drainDone = DispatchSemaphore(value: 0)
        let exitDone = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in exitDone.signal() }
        try child.run()
        DispatchQueue.global().async {
            while true {
                let chunk = pipe.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                collector.append(chunk)
            }
            drainDone.signal()
        }
        let waited = exitDone.wait(timeout: .now() + timeoutSeconds)
        if waited == .timedOut {
            child.terminate()
            _ = exitDone.wait(timeout: .now() + 2)
            XCTFail("Isolated xctest child timed out after \(timeoutSeconds)s", file: file, line: line)
            return
        }
        _ = drainDone.wait(timeout: .now() + 5)
        let log = collector.text()
        XCTAssertEqual(child.terminationStatus, 0, "Isolated-process journal helper failed:\n\(log)", file: file, line: line)
        XCTAssertTrue(log.contains(expectedMarker), "Isolated helper did not emit positive completion sentinel '\(expectedMarker)':\n\(log)", file: file, line: line)
    }

    // MARK: - R7 Comprehensive Regressions (H1, H2, H3, M1-M5, L1-L4, Claude M1/L3/L4/N1)

    @MainActor func testR7SynchronousDropsDurableJournalOutboundRevocationEligibilityAndClipboardLimits() async throws {
        // 1. Codex H1: Synchronous `.onDrop` callback lifetime initiation & honest `Bool` refusals!
        let dir = try makeDirectory()
        let repoGate = Wave3Gate()
        let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys(), beforeMutation: { await repoGate.waitIfArmed() })
        _ = try await repo.load(now: Date())
        let setupSnap = try await repo.mutate { state in
            _ = try state.createStack(name: "Stack A", itemIDs: [])
            _ = try state.createStack(name: "Stack B", itemIDs: [])
            state.settings.onboardingComplete = true
            state.settings.captureEnabled = true
            state.settings.capturePaused = true
            state.settings.dropShelfEnabled = true
            state.settings.automationClipboardEnabled = true
            state.settings.automationReadEnabled = true
        }
        let stackA = setupSnap.state.stacks[0].id
        let stackB = setupSnap.state.stacks[1].id
        let modelAuth = Wave3MockAuth(); modelAuth.nextResult = .authenticated
        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r7.\(UUID().uuidString)")),
            monitorPermissionStatus: { .allowed },
            deviceAuthenticator: modelAuth
        )
        let bInit = model.accessGeneration
        model.retryStorage()
        for _ in 0..<200 where model.accessGeneration == bInit { try await Task.sleep(for: .milliseconds(5)) }

        // 1a. Drop Shelf synchronous initiation inside simulated `.onDrop` callback lifetime:
        let shelfProvider = CallbackLifetimeItemProvider(typeIdentifier: UTType.utf8PlainText.identifier, data: Data("sync-shelf-drop".utf8))
        shelfProvider.setCallbackActive(true)
        let shelfAccepted = model.handleDropShelfProviders([shelfProvider])
        shelfProvider.setCallbackActive(false)
        XCTAssertTrue(shelfAccepted, "Valid Drop Shelf drop must return true")
        XCTAssertTrue(shelfProvider.wasRequestedDuringCallback, "Drop Shelf MUST call loadDataRepresentation synchronously inside .onDrop")
        await model.waitForDropShelfLoads()
        XCTAssertEqual(model.dropShelf.entries.count, 1)
        model.clearDropShelf()

        // 1b. Stack drop synchronous initiation inside simulated `.onDrop` callback lifetime:
        let stackProvider = CallbackLifetimeItemProvider(typeIdentifier: UTType.utf8PlainText.identifier, data: Data("sync-stack-drop".utf8))
        stackProvider.setCallbackActive(true)
        let stackAccepted = model.handleStackDropProviders([stackProvider], intoStackID: stackA)
        stackProvider.setCallbackActive(false)
        XCTAssertTrue(stackAccepted, "Valid stack drop must return true")
        XCTAssertTrue(stackProvider.wasRequestedDuringCallback, "Stack drop MUST call loadDataRepresentation synchronously inside .onDrop")
        await model.waitForDropShelfLoads()
        XCTAssertEqual(model.stackDropFeedback, "Added dropped items to stack.")
        XCTAssertEqual(model.state.stacks.first(where: { $0.id == stackA })?.memberships.count, 1)

        // 1c. Synchronous refusals return `false` and request ZERO provider bytes:
        let blockedProvider = NSItemProvider()
        blockedProvider.registerDataRepresentation(forTypeIdentifier: "org.nspasteboard.ConcealedType", visibility: .all) { cb in cb(Data(), nil); return nil }
        blockedProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            XCTFail("Blocked privacy marker must NEVER request provider bytes")
            cb(Data("should-not-read".utf8), nil); return nil
        }
        XCTAssertFalse(model.handleDropShelfProviders([blockedProvider]), "Blocked privacy marker on Drop Shelf must return false synchronously")
        XCTAssertFalse(model.handleStackDropProviders([blockedProvider], intoStackID: stackA), "Blocked privacy marker on Stack Drop must return false synchronously")
        XCTAssertTrue(model.stackDropFeedback?.contains("privacy rule") == true, "Library/Palette stackDropFeedback must surface privacy refusal")

        let oversizedBatch = (0..<33).map { _ in CallbackLifetimeItemProvider(typeIdentifier: UTType.utf8PlainText.identifier, data: Data("x".utf8)) }
        XCTAssertFalse(model.handleStackDropProviders(oversizedBatch, intoStackID: stackA), ">32 providers on stack drop must return false synchronously")
        XCTAssertEqual(oversizedBatch[0].totalRequests, 0, "Refused >32 stack drop must not initiate provider loads")

        // 2. Codex H2: Atomic `fsync`/`F_FULLFSYNC` per-vault journal + interrupted persistence + isolated-process restart!
        let jDir = try makeDirectory()
        let fixedKeyBytes = Data((0..<32).map { UInt8(($0 * 7 + 13) & 0xFF) })
        do {
            let jKeys = StaticTestVaultKeys(bytes: fixedKeyBytes)
            let jAuth = Wave3MockAuth(); jAuth.nextResult = .authenticated
            let jGate = Wave3Gate()
            let jRepo = try LibraryRepository(directory: jDir, provider: jKeys, beforeMutation: { await jGate.waitIfArmed() })
            _ = try await jRepo.load(now: Date())
            _ = try await jRepo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.vaultLockEnabled = true
                state.settings.capturePaused = true
                state.settings.automationReadEnabled = true
                state.settings.automationWriteEnabled = true
            }
            let jModel = AppModel(
                fixtureMode: true,
                repository: jRepo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r7jparent.\(UUID().uuidString)")),
                deviceAuthenticator: jAuth
            )
            let jb = jModel.accessGeneration
            jModel.retryStorage()
            for _ in 0..<200 where jModel.accessGeneration == jb { try await Task.sleep(for: .milliseconds(5)) }
            await jModel.unlockLibrary()
            XCTAssertTrue(jModel.effectiveAutomationReadAuthorized)
            XCTAssertTrue(jModel.effectiveAutomationWriteAuthorized)

            // 2a. Persist `"read"` revocation durably to sibling file, cancel FIFO commit with lock, verify POSIX 0600 on disk:
            jGate.setArmed(true)
            jModel.updateSettings { $0.automationReadEnabled = false }
            let enteredJ = await jGate.waitUntilEntered()
            XCTAssertTrue(enteredJ)
            jModel.lockLibrary()
            jGate.release()
            await jModel.waitForSettingsWrite()

            let journalURL = AutomationRevocationJournal.journalURL(for: jDir)
            XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path), "Revocation journal file must exist on disk")
            XCTAssertNotEqual(journalURL.deletingLastPathComponent().standardizedFileURL, jDir.standardizedFileURL, "Journal must sit outside the sealed vault directory")
            let attrs = try FileManager.default.attributesOfItem(atPath: journalURL.path)
            let posixPerms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
            XCTAssertEqual(posixPerms & 0o777, 0o600, "Journal file must have 0600 permissions")
            let rawJournalData = try Data(contentsOf: journalURL)
            let decodedCaps = try JSONDecoder().decode([String].self, from: rawJournalData)
            XCTAssertEqual(decodedCaps, [AutomationRevocationJournal.read])

            // 2b. Interrupted persistence (`testBeforeRenameHook` returns false): existing `["read"]` file
            //     on disk stays intact, failed capability (`write`) stays disabled and refuses ON re-enable!
            await jModel.unlockLibrary()
            await jModel.waitForSettingsWrite()
            jModel.updateSettings {
                $0.automationReadEnabled = true
                $0.automationWriteEnabled = true
            }
            await jModel.waitForSettingsWrite()
            XCTAssertTrue(jModel.effectiveAutomationReadAuthorized)
            XCTAssertTrue(jModel.effectiveAutomationWriteAuthorized)

            jGate.setArmed(true)
            jModel.updateSettings { $0.automationReadEnabled = false }
            let enteredJ2 = await jGate.waitUntilEntered()
            XCTAssertTrue(enteredJ2)
            AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
            jModel.updateSettings { $0.automationWriteEnabled = false }
            AutomationRevocationJournal.testBeforeRenameHook = nil
            XCTAssertEqual(AutomationRevocationJournal.load(for: jDir), .loaded([AutomationRevocationJournal.read]))
            XCTAssertFalse(jModel.effectiveAutomationWriteAuthorized, "Capability with failed journal persistence must stay disabled")
            jModel.updateSettings { $0.automationWriteEnabled = true }
            XCTAssertFalse(jModel.effectiveAutomationWriteAuthorized, "Must refuse re-enabling capability while journal persistence failed")
            jModel.lockLibrary()
            jGate.release()
            await jModel.waitForSettingsWrite()

            // 2c. Re-stage clean `read` OFF canceled by lock, then close `jRepo` (releasing `flock`)
            //     before spawning a REAL isolated `xctest` child process!
            await jModel.unlockLibrary()
            await jModel.waitForSettingsWrite()
            jModel.updateSettings { $0.automationReadEnabled = true }
            await jModel.waitForSettingsWrite()
            jGate.setArmed(true)
            jModel.updateSettings { $0.automationReadEnabled = false }
            let enteredJ3 = await jGate.waitUntilEntered()
            XCTAssertTrue(enteredJ3)
            jModel.lockLibrary()
            jGate.release()
            await jModel.waitForSettingsWrite()
        }

        try runIsolatedJournalProcess(
            vaultDir: jDir,
            keyBytes: fixedKeyBytes,
            mode: "standard",
            expectedMarker: "WINNEL_R7_ISOLATED_JOURNAL_OK"
        )

        // Re-sync process-global AccessGate back to unlocked `model` after `jModel.lockLibrary()` above!
        let bResync = model.accessGeneration
        model.retryStorage()
        for _ in 0..<200 where model.accessGeneration == bResync { try await Task.sleep(for: .milliseconds(5)) }

        // 3. Codex H3 + Claude L3 + Claude N1: Outbound Drop Shelf drag rechecks gates AFTER conversion,
        //    registers `.fileURL` for file entries, and skips `.url` for disallowed URL schemes!
        let genericTextPayload = ClipPayload(representations: [.init(type: "public.text", data: Data("outbound-generic-secret".utf8))])
        XCTAssertTrue(model.stageExternalPayloadToDropShelf(genericTextPayload, serializedByteCount: 128))
        let genericEntry = try XCTUnwrap(model.dropShelf.entries.last)
        let outboundTextProvider = NSItemProvider()
        DropShelfOutboundProviderBuilder.attachExternalRepresentations(
            genericTextPayload,
            to: outboundTextProvider,
            entryID: genericEntry.id,
            accessGeneration: model.accessGeneration
        )
        // Pause right AFTER conversion, remove the shelf entry, then release -> must deliver 0 bytes!
        let convEntered = DispatchSemaphore(value: 0)
        let convRelease = DispatchSemaphore(value: 0)
        DropShelfDragGate.beforeExternalCompletionHook = {
            convEntered.signal()
            _ = convRelease.wait(timeout: .now() + 5)
        }
        final class SendableDataBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Data?
            func set(_ data: Data?) { lock.withLock { value = data } }
            func get() -> Data? { lock.withLock { value } }
        }
        let deliveredAfterRemove = expectation(description: "Outbound drag revoked after conversion")
        let deliveredBox = SendableDataBox()
        nonisolated(unsafe) let bgProvider = outboundTextProvider
        DispatchQueue.global().async {
            bgProvider.loadDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier) { data, _ in
                deliveredBox.set(data)
                deliveredAfterRemove.fulfill()
            }
        }
        XCTAssertEqual(convEntered.wait(timeout: .now() + 5), .success)
        model.removeDropShelfEntry(genericEntry.id)
        convRelease.signal()
        await fulfillment(of: [deliveredAfterRemove], timeout: 5)
        DropShelfDragGate.beforeExternalCompletionHook = nil
        XCTAssertEqual(deliveredBox.get(), Data(), "Revoking shelf entry between conversion and completion must deliver empty Data()")

        // Also verify real `model.lockLibrary()` between conversion and completion revokes outbound delivery:
        model.updateSettings { $0.vaultLockEnabled = true }
        await model.waitForSettingsWrite()
        XCTAssertTrue(model.stageExternalPayloadToDropShelf(genericTextPayload, serializedByteCount: 128))
        let lockEntry = try XCTUnwrap(model.dropShelf.entries.last)
        let lockOutProvider = NSItemProvider()
        DropShelfOutboundProviderBuilder.attachExternalRepresentations(
            genericTextPayload,
            to: lockOutProvider,
            entryID: lockEntry.id,
            accessGeneration: model.accessGeneration
        )
        let lockConvEntered = DispatchSemaphore(value: 0)
        let lockConvRelease = DispatchSemaphore(value: 0)
        DropShelfDragGate.beforeExternalCompletionHook = {
            lockConvEntered.signal()
            _ = lockConvRelease.wait(timeout: .now() + 5)
        }
        let deliveredAfterLock = expectation(description: "Outbound drag revoked by library lock after conversion")
        let lockDeliveredBox = SendableDataBox()
        nonisolated(unsafe) let bgLockProvider = lockOutProvider
        DispatchQueue.global().async {
            bgLockProvider.loadDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier) { data, _ in
                lockDeliveredBox.set(data)
                deliveredAfterLock.fulfill()
            }
        }
        XCTAssertEqual(lockConvEntered.wait(timeout: .now() + 5), .success)
        model.lockLibrary()
        lockConvRelease.signal()
        await fulfillment(of: [deliveredAfterLock], timeout: 5)
        DropShelfDragGate.beforeExternalCompletionHook = nil
        XCTAssertEqual(lockDeliveredBox.get(), Data(), "Locking library between conversion and completion must deliver empty Data()")
        await model.unlockLibrary()
        model.updateSettings { $0.vaultLockEnabled = false }
        await model.waitForSettingsWrite()

        // Claude L3: `.fileURL` registered for external file entry and revoked on removal/lock!
        let filePayload = ClipPayload(representations: [], fileReferences: [FileReference(urlString: "file:///tmp/winnel-r7-sample.txt", displayName: "winnel-r7-sample.txt", availability: .available)])
        XCTAssertTrue(model.stageExternalPayloadToDropShelf(filePayload, serializedByteCount: 128))
        let fileEntry = try XCTUnwrap(model.dropShelf.entries.last)
        let fileOutProvider = NSItemProvider()
        DropShelfOutboundProviderBuilder.attachExternalRepresentations(
            filePayload,
            to: fileOutProvider,
            entryID: fileEntry.id,
            accessGeneration: model.accessGeneration
        )
        XCTAssertTrue(fileOutProvider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier), "External file shelf entry must register UTType.fileURL for outbound drag")
        let fileDragExp = expectation(description: "File URL outbound drag")
        let fileDragBox = SendableDataBox()
        fileOutProvider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
            fileDragBox.set(data)
            fileDragExp.fulfill()
        }
        await fulfillment(of: [fileDragExp], timeout: 5)
        XCTAssertEqual(fileDragBox.get().flatMap { String(data: $0, encoding: .utf8) }, "file:///tmp/winnel-r7-sample.txt")
        model.clearDropShelf()

        // Claude N1: Disallowed URL scheme (`ssh://`) does NOT register `UTType.url`!
        let sshPayload = ClipPayload(representations: [
            .init(type: "public.url", data: Data("ssh://host.example/repo".utf8)),
            .init(type: "public.utf8-plain-text", data: Data("ssh://host.example/repo".utf8))
        ])
        let sshOutProvider = NSItemProvider()
        DropShelfOutboundProviderBuilder.attachExternalRepresentations(
            sshPayload,
            to: sshOutProvider,
            entryID: UUID(),
            accessGeneration: model.accessGeneration
        )
        XCTAssertFalse(sshOutProvider.hasItemConformingToTypeIdentifier(UTType.url.identifier), "Disallowed URL scheme must not register empty UTType.url flavor")

        // 4. Codex M1: Expired queue-only retained clip excluded from allSorted, search clips, copy latest clip, & Drop Shelf!
        let qDir = try makeDirectory()
        let qRepo = try LibraryRepository(directory: qDir, provider: FixtureVaultKeys())
        _ = try await qRepo.load(now: Date())
        let qPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("expired-queue-only-needle".utf8))])
        let qIngest = try await qRepo.ingest(qPayload, source: .init(), now: Date(), sessionIDs: [])
        let expiredQueueID = try XCTUnwrap(qIngest.state.lastUserCopyID)
        _ = try await qRepo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.retention = .oneDay
            state.settings.automationReadEnabled = true
            state.settings.automationClipboardEnabled = true
        }
        let qModel = AppModel(
            fixtureMode: true,
            repository: qRepo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r7queue.\(UUID().uuidString)"))
        )
        let qb = qModel.accessGeneration
        qModel.retryStorage()
        for _ in 0..<200 where qModel.accessGeneration == qb { try await Task.sleep(for: .milliseconds(5)) }
        let liveQueueItem = try XCTUnwrap(qModel.state.items.first(where: { $0.id == expiredQueueID }))
        // Hold item in an active Paste Queue, age it past retention so maintenance marks `isRecent = false`
        // while keeping it in `state.items` for the queue, then cancel the queue before the next tick!
        qModel.queue = PasteQueue(entries: [.init(item: liveQueueItem, payload: qPayload)], now: Date())
        _ = try await qRepo.mutate { state in
            if let idx = state.items.firstIndex(where: { $0.id == expiredQueueID }) {
                state.items[idx].copiedAt = Date().addingTimeInterval(-3 * 86_400)
            }
        }
        qModel.updateSettings { $0.recentLimit = 500 } // Triggers `enforceRetention(now: Date(), sessionRetainedIDs: retainedQueueIDs)` + `apply(snapshot)`!
        await qModel.waitForSettingsWrite()
        qModel.cancelQueue()
        XCTAssertTrue(qModel.state.items.contains(where: { $0.id == expiredQueueID && !$0.isRecent }), "Precondition: expired queue-only item still present in raw state.items")
        XCTAssertFalse(qModel.indexCache.allSorted.contains(where: { $0.id == expiredQueueID }), "allSorted must exclude expired queue-only retained items")
        let qSearch = await qModel.automationSearchClips(query: "expired-queue-only-needle", limit: 10)
        XCTAssertEqual(qSearch, .success("[]"), "automationSearchClips must exclude expired queue-only retained items")
        let qCopyLatest = await qModel.automationCopyLatestClip()
        if case .failure(let code, _) = qCopyLatest {
            XCTAssertEqual(code, .notFound, "automationCopyLatestClip must NOT copy an expired queue-only retained item")
        } else { XCTFail("Expected .notFound for expired queue-only item, got \(qCopyLatest)") }
        qModel.stageLibraryItemsToDropShelf([expiredQueueID])
        XCTAssertTrue(qModel.dropShelf.isEmpty, "Drop Shelf must refuse staging an expired queue-only retained item")
        // Re-sync process-global AccessGate back to `model` before continuing:
        let bResync2 = model.accessGeneration
        model.retryStorage()
        for _ in 0..<200 where model.accessGeneration == bResync2 { try await Task.sleep(for: .milliseconds(5)) }

        // 5. Codex M2: Optimistic privacy-rule relaxation blocked while settings write is pending & rolled back on failure!
        let secretRule = ContentIgnoreRule(name: "M2Rule", pattern: "TOPSECRET_M2", isEnabled: true)
        model.updateSettings { $0.customIgnoreRules = [secretRule] }
        await model.waitForSettingsWrite()

        repoGate.setArmed(true)
        model.updateSettings { $0.customIgnoreRules = nil } // Optimistic relaxation blocked behind FIFO!
        let enteredRepoM2 = await repoGate.waitUntilEntered()
        XCTAssertTrue(enteredRepoM2)
        let m2Provider = NSItemProvider()
        m2Provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data("leak TOPSECRET_M2 payload".utf8), nil); return nil
        }
        _ = model.handleDropShelfProviders([m2Provider])
        await model.waitForDropShelfLoads()
        XCTAssertTrue(model.dropShelf.isEmpty, "Uncommitted privacy-rule relaxation MUST NOT admit matching text onto Drop Shelf")
        // Simulate storage failure rolling back the pending relaxation:
        model.simulateFailure(VaultError.storageLimit)
        repoGate.release()
        await model.waitForSettingsWrite()
        XCTAssertTrue(model.dropShelf.isEmpty, "Shelf must remain empty after settings rollback")
        // Clear recoverable storage-full state cleanly for subsequent checks:
        let bClear = model.accessGeneration
        model.retryStorage()
        for _ in 0..<200 where model.accessGeneration == bClear { try await Task.sleep(for: .milliseconds(5)) }

        // 6. Codex M3: Mixed-provider secret filtering across image+text, URL+text, and multi-flavor text!
        let companionRule = ContentIgnoreRule(name: "CompanionRule", pattern: "COMPANION_SECRET", isEnabled: true)
        model.updateSettings { $0.customIgnoreRules = [companionRule] }
        await model.waitForSettingsWrite()

        // Valid tiny 1x1 PNG bytes:
        let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
        let validPNG = try XCTUnwrap(Data(base64Encoded: pngBase64))
        let mixedImageProvider = NSItemProvider()
        mixedImageProvider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { cb in
            cb(validPNG, nil); return nil
        }
        mixedImageProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data("contains COMPANION_SECRET text".utf8), nil); return nil
        }
        _ = model.handleDropShelfProviders([mixedImageProvider])
        await model.waitForDropShelfLoads()
        XCTAssertTrue(model.dropShelf.isEmpty, "Mixed image+text provider with secret text companion MUST be rejected")

        let mixedURLProvider = NSItemProvider()
        mixedURLProvider.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { cb in
            cb(Data("https://example.com/clean".utf8), nil); return nil
        }
        mixedURLProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data("hidden COMPANION_SECRET companion".utf8), nil); return nil
        }
        _ = model.handleDropShelfProviders([mixedURLProvider])
        await model.waitForDropShelfLoads()
        XCTAssertTrue(model.dropShelf.isEmpty, "Mixed URL+text provider with secret text companion MUST be rejected")

        let mixedTextFlavorProvider = NSItemProvider()
        mixedTextFlavorProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data("clean utf8 text".utf8), nil); return nil
        }
        mixedTextFlavorProvider.registerDataRepresentation(forTypeIdentifier: UTType.plainText.identifier, visibility: .all) { cb in
            cb(Data("secondary COMPANION_SECRET plain-text".utf8), nil); return nil
        }
        _ = model.handleDropShelfProviders([mixedTextFlavorProvider])
        await model.waitForDropShelfLoads()
        XCTAssertTrue(model.dropShelf.isEmpty, "Mixed text-flavor provider with secret secondary plain-text MUST be rejected")

        // 7. Codex M4: AutoStackRuleDraftState invalidates deleted target stack instead of silently redirecting!
        var draft = AutoStackRuleDraftState()
        draft.name = "Route to B"
        draft.targetStackID = stackB
        XCTAssertTrue(draft.canSubmit(liveStackIDs: [stackA, stackB], isSubmissionPending: false))
        draft.reconcileLiveStacks([stackA]) // stackB deleted!
        XCTAssertNil(draft.targetStackID, "Deleting chosen stackB must invalidate selection to nil (never redirect to stackA)")
        XCTAssertTrue(draft.targetDeletedNotice)
        XCTAssertNil(draft.resolvedTargetStackID(in: [stackA]))
        XCTAssertFalse(draft.canSubmit(liveStackIDs: [stackA], isSubmissionPending: false))
        draft.targetStackID = stackA
        XCTAssertEqual(draft.resolvedTargetStackID(in: [stackA]), stackA)
        draft.reset()
        XCTAssertNil(draft.targetStackID, "reset() must clear targetStackID")
        XCTAssertFalse(draft.targetDeletedNotice)

        // 8. Codex M5 + L1: Explicit cancellation DURING provider loading publishes `"Stack drop canceled."`
        //    into `model.stackDropFeedback`, while lifecycle lock clears `stackDropFeedback` without fake notice!
        let stallGate = Wave3Gate()
        stallGate.setArmed(true)
        let stalledStackProvider = NSItemProvider()
        stalledStackProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            let p = Progress(totalUnitCount: 1)
            Task.detached {
                await stallGate.waitIfArmed()
                cb(Data("late-canceled-stack".utf8), nil)
            }
            return p
        }
        XCTAssertTrue(model.handleStackDropProviders([stalledStackProvider], intoStackID: stackA))
        let enteredStall = await stallGate.waitUntilEntered()
        XCTAssertTrue(enteredStall)
        model.cancelStackDropLoads()
        stallGate.release()
        await model.waitForDropShelfLoads()
        XCTAssertEqual(model.stackDropFeedback, "Stack drop canceled.", "Explicit cancel during provider loading must report cancellation in stackDropFeedback")

        // 9. Claude L4: Clipboard automation single-flight & 60/min rate limit checked BEFORE claiming clipboard
        //    so rejected calls NEVER cancel an in-flight user copy!
        let cDir = try makeDirectory()
        let payloadGate = Wave3Gate()
        let cRepo = try LibraryRepository(directory: cDir, provider: FixtureVaultKeys(), beforePayloadRead: { _ in await payloadGate.waitIfArmed() })
        _ = try await cRepo.load(now: Date())
        let cIngest = try await cRepo.ingest(
            ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("user-copy-payload".utf8))]),
            source: .init(),
            now: Date(),
            sessionIDs: []
        )
        let cItemID = try XCTUnwrap(cIngest.state.lastUserCopyID)
        _ = try await cRepo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.automationClipboardEnabled = true
        }
        let cBoard = NSPasteboard(name: .init("org.madeordinary.winnel.r7clip.\(UUID().uuidString)"))
        let cModel = AppModel(fixtureMode: true, repository: cRepo, pasteboard: cBoard)
        let cbInit = cModel.accessGeneration
        cModel.retryStorage()
        for _ in 0..<200 where cModel.accessGeneration == cbInit { try await Task.sleep(for: .milliseconds(5)) }

        // Saturate the 60/min clipboard automation window cleanly:
        WinnelAutomationBridge.shared.resetRateLimiterForTesting()
        for _ in 0..<WinnelAutomationBridge.maxClipboardActionsPerMinute {
            XCTAssertEqual(WinnelAutomationBridge.shared.tryAcquireClipboardSlot(), .acquired)
            WinnelAutomationBridge.shared.releaseClipboardSlot()
        }
        // Start an in-flight user copy stalled on `payloadGate`:
        payloadGate.setArmed(true)
        cModel.copyItem(cItemID, dismissPalette: false)
        let enteredPayload = await payloadGate.waitUntilEntered()
        XCTAssertTrue(enteredPayload)
        // Rate-limited automation copy MUST fail with `.rateLimited` WITHOUT canceling the user's in-flight copy!
        let rateLimitedCopy = await cModel.automationCopyLatestClip()
        if case .failure(let code, _) = rateLimitedCopy {
            XCTAssertEqual(code, .rateLimited)
        } else { XCTFail("Expected .rateLimited on 61st clipboard automation call, got \(rateLimitedCopy)") }
        // Release user copy and verify it STILL succeeds cleanly!
        payloadGate.release()
        await cModel.waitForContentOperations()
        XCTAssertEqual(cBoard.string(forType: .string), "user-copy-payload", "Rate-limited automation call must NEVER cancel a foreground user copy")

        // Single-flight: while one automation clipboard action holds the slot, a second is rejected `.rateLimited`!
        WinnelAutomationBridge.shared.resetRateLimiterForTesting()
        XCTAssertEqual(WinnelAutomationBridge.shared.tryAcquireClipboardSlot(), .acquired)
        let overlapCopy = await cModel.automationCopyLatestClip()
        WinnelAutomationBridge.shared.releaseClipboardSlot()
        if case .failure(let code, _) = overlapCopy {
            XCTAssertEqual(code, .rateLimited)
        } else { XCTFail("Expected .rateLimited while another clipboard automation call is in flight, got \(overlapCopy)") }
    }

    // MARK: - R8 Comprehensive Regressions (Codex H1-H3, M1-M6, L1-L6 & Claude M1-M3, L1-L4)

    @MainActor func testR8LockedJournalRetryBatchRAMLedgerTerminalBoxCanonicalPresetsUnionCapRawBoundaryAndPreflight() async throws {
        // 1. Codex H1: Failed journal write -> lock WITHOUT intervening settings changes or unlock -> shutdown ->
        //    isolated restart verifies journal retry persisted `"write"` and write automation stays OFF!
        let h1Dir = try makeDirectory()
        let h1KeyBytes = Data((0..<32).map { UInt8(($0 * 11 + 5) & 0xFF) })
        do {
            let h1Gate = Wave3Gate()
            let h1Repo = try LibraryRepository(directory: h1Dir, provider: StaticTestVaultKeys(bytes: h1KeyBytes), beforeMutation: { await h1Gate.waitIfArmed() })
            _ = try await h1Repo.load(now: Date())
            _ = try await h1Repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.vaultLockEnabled = true
                state.settings.capturePaused = true
                state.settings.automationWriteEnabled = true
            }
            let h1Auth = Wave3MockAuth(); h1Auth.nextResult = .authenticated
            let h1Model = AppModel(
                fixtureMode: true,
                repository: h1Repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r8h1.\(UUID().uuidString)")),
                deviceAuthenticator: h1Auth
            )
            let b0 = h1Model.accessGeneration
            h1Model.retryStorage()
            for _ in 0..<200 where h1Model.accessGeneration == b0 { try await Task.sleep(for: .milliseconds(5)) }
            await h1Model.unlockLibrary()
            XCTAssertTrue(h1Model.effectiveAutomationWriteAuthorized)

            // Block FIFO and fail initial journal write:
            h1Gate.setArmed(true)
            AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
            h1Model.updateSettings { $0.automationWriteEnabled = false }
            AutomationRevocationJournal.testBeforeRenameHook = nil
            await h1Gate.requireEntered()
            // Directly lock WITHOUT any intervening settings changes or unlock, then quit while locked!
            h1Model.lockLibrary()
            h1Gate.release()
            await h1Model.waitForSettingsWrite()
            await h1Model.shutdown()
            // Confirm disk manifest STILL had write=ON (canceled by lock) while retry persisted `"write"` to journal!
            let diskAfterLockedQuit = await h1Repo.currentSnapshot()
            XCTAssertTrue(diskAfterLockedQuit.state.settings.effectiveAutomationWriteEnabled)
            XCTAssertEqual(AutomationRevocationJournal.load(for: h1Dir), .loaded([AutomationRevocationJournal.write]))
        }
        try runIsolatedJournalProcess(
            vaultDir: h1Dir,
            keyBytes: h1KeyBytes,
            mode: "locked_write",
            expectedMarker: "WINNEL_R8_LOCKED_RESTART_OK"
        )

        // 2. Codex M6: Failed journal removal on affirmative re-enable keeps capability latched OFF!
        let m6Dir = try makeDirectory()
        let m6Repo = try LibraryRepository(directory: m6Dir, provider: FixtureVaultKeys())
        _ = try await m6Repo.load(now: Date())
        _ = try await m6Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.automationReadEnabled = false
            state.settings.automationWriteEnabled = false
        }
        // Seed sibling journal with BOTH `"read"` and `"write"` so removing `"read"` performs an atomic rename of `["write"]`:
        XCTAssertTrue(AutomationRevocationJournal.add([AutomationRevocationJournal.read, AutomationRevocationJournal.write], for: m6Dir))
        let m6Model = AppModel(
            fixtureMode: true,
            repository: m6Repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r8m6.\(UUID().uuidString)"))
        )
        let mb0 = m6Model.accessGeneration
        m6Model.retryStorage()
        for _ in 0..<200 where m6Model.accessGeneration == mb0 { try await Task.sleep(for: .milliseconds(5)) }
        // Re-seed `["read", "write"]` in sibling journal after startup reconciliation so removing `"read"`
        // invokes atomic rename of `["write"]`, and fail that rename during affirmative re-enable:
        XCTAssertTrue(AutomationRevocationJournal.add([AutomationRevocationJournal.read, AutomationRevocationJournal.write], for: m6Dir))
        AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
        m6Model.updateSettings { $0.automationReadEnabled = true }
        await m6Model.waitForSettingsWrite()
        AutomationRevocationJournal.testBeforeRenameHook = nil
        XCTAssertFalse(m6Model.effectiveAutomationReadAuthorized, "Failed journal update during re-enable MUST keep capability latched OFF")
        XCTAssertTrue(m6Model.status.contains("journal"), "Must surface journal failure status, got: \(m6Model.status)")

        // 3. Codex H2 + Claude M2: Synchronized BatchRAMByteLedger bounds aggregate in-flight RAM strictly <= limit!
        let ledger = BatchRAMByteLedger(maxBytes: 100_000)
        var requests: [ExternalDropPayloadLoader.PendingDataRequest] = []
        let chunk30K = Data(repeating: 0x41, count: 30_000)
        let ledgerGroup = DispatchGroup()
        for _ in 0..<10 {
            ledgerGroup.enter()
            let p = NSItemProvider()
            p.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
                cb(chunk30K, nil)
                ledgerGroup.leave()
                return nil
            }
            requests.append(ExternalDropPayloadLoader.PendingDataRequest(
                provider: p,
                typeIdentifier: UTType.utf8PlainText.identifier,
                maxRawBytes: 50_000,
                batchLedger: ledger
            ))
        }
        // Wait for Foundation's async provider callbacks to finish buffering into the boxes:
        XCTAssertEqual(ledgerGroup.wait(timeout: .now() + 5), .success)
        for _ in 0..<200 where ledger.currentInFlightBytes < 90_000 { try await Task.sleep(for: .milliseconds(5)) }
        // Only 3 * 30_000 = 90_000 bytes fit within 100_000; remaining 7 must shed immediately as `.tooLarge`!
        XCTAssertLessThanOrEqual(ledger.currentInFlightBytes, 100_000)
        XCTAssertEqual(ledger.currentInFlightBytes, 90_000)
        var dataCount = 0
        var tooLargeCount = 0
        for req in requests {
            switch await req.value() {
            case .data: dataCount += 1
            case .tooLarge: tooLargeCount += 1
            case .empty: break
            }
            req.cancel()
        }
        XCTAssertEqual(dataCount, 3)
        XCTAssertEqual(tooLargeCount, 7)
        XCTAssertEqual(ledger.currentInFlightBytes, 0, "All ledger bytes must release cleanly once consumed/cancelled")

        // 4. Codex H3 + Claude M3: Deliver -> cancel -> await on PendingDataRequest NEVER strands continuation!
        let termLedger = BatchRAMByteLedger(maxBytes: 10_000)
        let termDelivered = DispatchSemaphore(value: 0)
        let termProvider = NSItemProvider()
        termProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data("delivered-before-cancel".utf8), nil)
            termDelivered.signal()
            return nil
        }
        let termReq = ExternalDropPayloadLoader.PendingDataRequest(
            provider: termProvider,
            typeIdentifier: UTType.utf8PlainText.identifier,
            maxRawBytes: 10_000,
            batchLedger: termLedger
        )
        XCTAssertEqual(termDelivered.wait(timeout: .now() + 5), .success)
        for _ in 0..<200 where termLedger.currentInFlightBytes == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertGreaterThan(termLedger.currentInFlightBytes, 0)
        termReq.cancel()
        XCTAssertEqual(termLedger.currentInFlightBytes, 0, "Canceling buffered request must release ledger bytes immediately")
        let termVal = await termReq.value()
        if case .empty = termVal {} else { XCTFail("Expected .empty after deliver->cancel->await, got \(termVal)") }

        // 5. Claude M1 (unrelated settings write with out-of-order presets must NOT bump secretPolicyRevision),
        //    Codex M2 / Claude L2 (32 committed rules + delete rule #0 + add rule #32 while pending enforces BOTH!),
        //    Codex M1 / Claude L3 (unpinned expired queue-only shelf item purged immediately by apply),
        //    Codex M3 (URL + exact `public.text` secret companion rejected),
        //    Codex M4 (exact raw serialized admission rejects mixed payload exceeding captureByteLimit before decode),
        //    Codex L1 (invalid/missing/interactive `run snippet` Apple Event does NOT cancel in-flight user copy),
        //    Codex L2 (shelf-row reorder with blocked marker returns false synchronously),
        //    Codex L4 / Claude L4 (`clearStackDropFeedback`, `prepareForPaletteOpen`, unrelated `status` clear)!
        let mainDir = try makeDirectory()
        let mainGate = Wave3Gate()
        let payloadGate = Wave3Gate()
        let mainRepo = try LibraryRepository(
            directory: mainDir,
            provider: FixtureVaultKeys(),
            beforePayloadRead: { _ in await payloadGate.waitIfArmed() },
            beforeMutation: { await mainGate.waitIfArmed() }
        )
        _ = try await mainRepo.load(now: Date())
        let mainSetup = try await mainRepo.mutate { state in
            _ = try state.createStack(name: "R8Stack", itemIDs: [])
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.dropShelfEnabled = true
            state.settings.retention = .oneDay
            state.settings.automationClipboardEnabled = true
            state.settings.automationReadEnabled = true
            // Deliberately out-of-order presets (insertion order != alphabetical order):
            state.settings.enabledSecretIgnorePresets = [
                SecretIgnorePreset.privateKeys.rawValue,
                SecretIgnorePreset.apiTokens.rawValue
            ]
            state.snippets = [
                SavedSnippet(title: "InteractiveOne", body: "Hello {{prompt:Name}}", createdAt: Date())
            ]
        }
        let r8StackID = try XCTUnwrap(mainSetup.state.stacks.first?.id)
        let mainBoard = NSPasteboard(name: .init("org.madeordinary.winnel.w3r8main.\(UUID().uuidString)"))
        let mainModel = AppModel(
            fixtureMode: true,
            repository: mainRepo,
            pasteboard: mainBoard,
            monitorPermissionStatus: { .allowed }
        )
        let initGen = mainModel.accessGeneration
        mainModel.retryStorage()
        for _ in 0..<200 where mainModel.accessGeneration == initGen { try await Task.sleep(for: .milliseconds(5)) }

        // 5a. Claude M1: Unrelated settings write (interfaceTextSize) must NOT bump secretPolicyRevision!
        let revBeforeUnrelated = mainModel.currentSecretIgnoreConfiguration().revision
        mainGate.setArmed(true)
        mainModel.updateSettings { $0.interfaceTextSize = .comfortable }
        await mainGate.requireEntered()
        XCTAssertEqual(mainModel.currentSecretIgnoreConfiguration().revision, revBeforeUnrelated, "Pending unrelated settings write must NOT bump secretPolicyRevision")
        mainGate.release()
        await mainModel.waitForSettingsWrite()
        XCTAssertEqual(mainModel.currentSecretIgnoreConfiguration().revision, revBeforeUnrelated, "Committed unrelated settings write must NOT bump secretPolicyRevision")

        // 5b. Codex M2 / Claude L2: 32 committed rules + delete rule #0 + add rule #32 while pending enforces BOTH!
        let rules32 = (0..<32).map { ContentIgnoreRule(name: "Rule\($0)", pattern: "SECRET_32_\(String(format: "%02d", $0))", isEnabled: true) }
        mainModel.updateSettings { $0.customIgnoreRules = rules32 }
        await mainModel.waitForSettingsWrite()
        var replaced32 = Array(rules32.dropFirst())
        replaced32.append(ContentIgnoreRule(name: "Rule32", pattern: "SECRET_32_32", isEnabled: true))
        mainGate.setArmed(true)
        mainModel.updateSettings { $0.customIgnoreRules = replaced32 }
        await mainGate.requireEntered()
        let pendingCfg = mainModel.currentSecretIgnoreConfiguration()
        XCTAssertTrue(pendingCfg.matches("contains SECRET_32_00"), "Deleted committed rule #0 MUST remain enforced while replacement is pending")
        XCTAssertTrue(pendingCfg.matches("contains SECRET_32_32"), "Added pending rule #32 MUST be enforced immediately")
        mainGate.release()
        await mainModel.waitForSettingsWrite()

        // 5c. Codex M3: URL + exact `"public.text"` companion containing secret is rejected!
        let urlAndExactPublicText = NSItemProvider()
        urlAndExactPublicText.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { cb in
            cb(Data("https://example.com/clean".utf8), nil); return nil
        }
        urlAndExactPublicText.registerDataRepresentation(forTypeIdentifier: "public.text", visibility: .all) { cb in
            cb(Data("leaked SECRET_32_32 in public.text".utf8), nil); return nil
        }
        _ = mainModel.handleDropShelfProviders([urlAndExactPublicText])
        await mainModel.waitForDropShelfLoads()
        XCTAssertTrue(mainModel.dropShelf.isEmpty, "URL + exact `public.text` secret companion must be rejected")

        // 5d. Codex M4: Exact off-main raw serialized admission rejects mixed representation payload exceeding limit BEFORE decode!
        let boundaryLimit = 1_024
        let primary3B = Data("abc".utf8)
        // Find exact raw companion length where Base64 raw serialized payload exceeds 1,024 by a few bytes
        // even though individual raw lengths are well under 1,024:
        let companionData = Data(repeating: 0x78, count: 720)
        let exactRawCheck = ClipPayload(representations: [
            .init(type: "public.utf8-plain-text", data: primary3B),
            .init(type: "public.plain-text", data: companionData)
        ])
        let exactBytes = try XCTUnwrap(CapturePolicy().serializedSize(exactRawCheck))
        XCTAssertGreaterThan(exactBytes, boundaryLimit, "Test precondition: exact raw JSON exceeds boundaryLimit")
        let boundaryProvider = NSItemProvider()
        boundaryProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(primary3B, nil); return nil
        }
        boundaryProvider.registerDataRepresentation(forTypeIdentifier: UTType.plainText.identifier, visibility: .all) { cb in
            cb(companionData, nil); return nil
        }
        let boundaryLoaded = await ExternalDropPayloadLoader.loadSingle(
            provider: boundaryProvider,
            captureByteLimit: boundaryLimit,
            maxAllowedBudgetBytes: boundaryLimit,
            secretIgnore: .disabled
        )
        if case .rejectedTooLarge = boundaryLoaded.kind {} else {
            XCTFail("Expected .rejectedTooLarge when exact acquired raw payload (\(exactBytes)B) exceeds \(boundaryLimit)B, got \(boundaryLoaded.kind)")
        }

        // 5e. Codex M1 / Claude L3: Unpinned expired queue-only shelf item is purged immediately by apply!
        let expPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("pinned-then-unpinned-expired".utf8))])
        let expIngest = try await mainRepo.ingest(expPayload, source: .init(), now: Date(), sessionIDs: [])
        let expID = try XCTUnwrap(expIngest.state.lastUserCopyID)
        _ = try await mainRepo.mutate { state in
            if let idx = state.items.firstIndex(where: { $0.id == expID }) {
                state.items[idx].isPinned = true
                state.items[idx].isRecent = false
                state.items[idx].copiedAt = Date().addingTimeInterval(-3 * 86_400)
            }
        }
        let re1 = mainModel.accessGeneration
        mainModel.retryStorage()
        for _ in 0..<200 where mainModel.accessGeneration == re1 { try await Task.sleep(for: .milliseconds(5)) }
        mainModel.stageLibraryItemsToDropShelf([expID])
        XCTAssertEqual(mainModel.dropShelf.entries.count, 1)
        let expLive = try XCTUnwrap(mainModel.state.items.first(where: { $0.id == expID }))
        mainModel.queue = PasteQueue(entries: [.init(item: expLive, payload: expPayload)], now: Date())
        mainModel.togglePin(expID)
        await mainModel.waitForPendingMutations()
        XCTAssertTrue(mainModel.dropShelf.isEmpty, "Unpinning an expired queue-retained shelf clip MUST immediately purge it from Drop Shelf")
        mainModel.cancelQueue()

        // 5f. Codex L1: Invalid/missing/interactive `run snippet` Apple Event via bridge does NOT cancel in-flight user copy!
        let copyPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("r8-user-copy-intact".utf8))])
        let copyIngest = try await mainRepo.ingest(copyPayload, source: .init(), now: Date(), sessionIDs: [])
        let copyID = try XCTUnwrap(copyIngest.state.lastUserCopyID)
        let re2 = mainModel.accessGeneration
        mainModel.retryStorage()
        for _ in 0..<200 where mainModel.accessGeneration == re2 { try await Task.sleep(for: .milliseconds(5)) }

        final class R8SpyCommand: NSScriptCommand {
            var didResume = false
            var cont: CheckedContinuation<Void, Never>?
            override func suspendExecution() {}
            override func resumeExecution(withResult result: Any?) {
                didResume = true
                cont?.resume()
                cont = nil
            }
            @MainActor func waitForResume() async {
                if didResume { return }
                await withCheckedContinuation { c in
                    if didResume { c.resume() } else { cont = c }
                }
            }
        }
        let priorBridge = WinnelAutomationBridge.shared.model
        defer { WinnelAutomationBridge.shared.model = priorBridge }
        WinnelAutomationBridge.shared.model = mainModel
        WinnelAutomationBridge.shared.resetRateLimiterForTesting()
        payloadGate.setArmed(true)
        mainModel.copyItem(copyID, dismissPalette: false)
        await payloadGate.requireEntered()

        // Fire missing & interactive snippet preflights through `WinnelAutomationBridge.shared.execute`:
        let missingCmd = R8SpyCommand()
        WinnelAutomationBridge.shared.execute(
            missingCmd,
            claimsClipboard: true,
            preflightValidation: { $0.preflightAutomationRunSnippet(named: "NoSuchSnippet") }
        ) { model, inv in
            await model.automationRunSnippet(named: "NoSuchSnippet", invocation: inv)
        }
        let interactiveCmd = R8SpyCommand()
        WinnelAutomationBridge.shared.execute(
            interactiveCmd,
            claimsClipboard: true,
            preflightValidation: { $0.preflightAutomationRunSnippet(named: "InteractiveOne") }
        ) { model, inv in
            await model.automationRunSnippet(named: "InteractiveOne", invocation: inv)
        }
        await missingCmd.waitForResume()
        await interactiveCmd.waitForResume()
        XCTAssertEqual(missingCmd.scriptErrorNumber, AutomationErrorCode.notFound.rawValue)
        XCTAssertEqual(interactiveCmd.scriptErrorNumber, AutomationErrorCode.interactivePromptUnsupported.rawValue)
        payloadGate.release()
        await mainModel.waitForContentOperations()
        XCTAssertEqual(mainBoard.string(forType: .string), "r8-user-copy-intact", "Invalid/interactive snippet Apple Events MUST NOT cancel foreground user copy")

        // 5g. Codex L2: Shelf-row reorder provider carrying a blocked marker returns false synchronously!
        let blockedReorder = NSItemProvider()
        blockedReorder.registerDataRepresentation(forTypeIdentifier: DropShelfReorderPayload.contentType.identifier, visibility: .ownProcess) { cb in
            cb(Data(), nil); return nil
        }
        blockedReorder.registerDataRepresentation(forTypeIdentifier: "org.nspasteboard.ConcealedType", visibility: .all) { cb in
            cb(Data(), nil); return nil
        }
        XCTAssertFalse(mainModel.handleDropShelfRowProviders([blockedReorder], targetEntryID: UUID()), "Reorder provider with blocked marker must return false synchronously")
        XCTAssertFalse(mainModel.isDropShelfLoading)

        // 5h. Codex L4 + Claude L4: `clearStackDropFeedback()` clears mirrored status; `prepareForPaletteOpen()` and unrelated `status` clear stale feedback!
        let blockedStack = NSItemProvider()
        blockedStack.registerDataRepresentation(forTypeIdentifier: "org.nspasteboard.ConcealedType", visibility: .all) { cb in cb(Data(), nil); return nil }
        XCTAssertFalse(mainModel.handleStackDropProviders([blockedStack], intoStackID: r8StackID))
        XCTAssertNotNil(mainModel.stackDropFeedback)
        mainModel.clearStackDropFeedback()
        XCTAssertNil(mainModel.stackDropFeedback)
        XCTAssertEqual(mainModel.status, "", "Dismissing stackDropFeedback must clear mirrored status too")

        XCTAssertFalse(mainModel.handleStackDropProviders([blockedStack], intoStackID: r8StackID))
        XCTAssertNotNil(mainModel.stackDropFeedback)
        mainModel.prepareForPaletteOpen()
        XCTAssertNil(mainModel.stackDropFeedback, "Reopening Palette must clear stale stackDropFeedback")

        XCTAssertFalse(mainModel.handleStackDropProviders([blockedStack], intoStackID: r8StackID))
        XCTAssertNotNil(mainModel.stackDropFeedback)
        mainModel.status = "Capture paused."
        XCTAssertNil(mainModel.stackDropFeedback, "Unrelated newer status must clear stale stackDropFeedback")
    }

    // MARK: - R9 Comprehensive Regressions (Codex H1-H2, M1-M6, L1-L4 & Claude M1, L1-L2, N2)

    @MainActor func testR9PersistentJournalFailAtomicLedgerTransferPublicTextDragExpiryCodeBlockSuspendRuleLimitAndProvenance() async throws {
        // 1a. Codex H1: Persistent sibling-journal failure maintained THROUGH updateSettings -> lockLibrary -> shutdown!
        //     Locked surface exposes `hasUnpersistedAutomationOptOut == true`, shutdown persists `write = nil`
        //     directly into the encrypted manifest (clearing the flag), and isolated child restart confirms write stays OFF!
        let h1Dir = try makeDirectory()
        let h1KeyBytes = Data((0..<32).map { UInt8(($0 * 17 + 3) & 0xFF) })
        do {
            let h1Gate = Wave3Gate()
            let h1Repo = try LibraryRepository(directory: h1Dir, provider: StaticTestVaultKeys(bytes: h1KeyBytes), beforeMutation: { await h1Gate.waitIfArmed() })
            _ = try await h1Repo.load(now: Date())
            _ = try await h1Repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.vaultLockEnabled = true
                state.settings.capturePaused = true
                state.settings.automationWriteEnabled = true
            }
            let h1Auth = Wave3MockAuth(); h1Auth.nextResult = .authenticated
            let h1Model = AppModel(
                fixtureMode: true,
                repository: h1Repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r9h1.\(UUID().uuidString)")),
                deviceAuthenticator: h1Auth
            )
            let b0 = h1Model.accessGeneration
            h1Model.retryStorage()
            for _ in 0..<200 where h1Model.accessGeneration == b0 { try await Task.sleep(for: .milliseconds(5)) }
            await h1Model.unlockLibrary()
            XCTAssertTrue(h1Model.effectiveAutomationWriteAuthorized)

            // Keep journal failure active continuously through opt-out, lock, AND shutdown!
            AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
            defer { AutomationRevocationJournal.testBeforeRenameHook = nil }

            h1Gate.setArmed(true)
            h1Model.updateSettings { $0.automationWriteEnabled = false }
            await h1Gate.requireEntered()
            XCTAssertTrue(h1Model.hasUnpersistedAutomationOptOut)
            h1Model.lockLibrary()
            h1Gate.release()
            await h1Model.waitForSettingsWrite()
            // While locked (before shutdown), locked surfaces see the dedicated content-free warning flag!
            XCTAssertTrue(h1Model.isLibraryLocked)
            XCTAssertTrue(h1Model.hasUnpersistedAutomationOptOut, "Locked model must expose hasUnpersistedAutomationOptOut while opt-out is unpersisted")
            XCTAssertTrue(h1Model.status.contains("could not be written"), "lockLibrary() must not clobber unpersisted opt-out warning, got: \(h1Model.status)")

            // Now shut down while journal STILL fails -> shutdown persists `write = nil` directly into manifest!
            await h1Model.shutdown()
            XCTAssertFalse(h1Model.hasUnpersistedAutomationOptOut, "Successful shutdown manifest fallback must clear hasUnpersistedAutomationOptOut")
            XCTAssertFalse(FileManager.default.fileExists(atPath: AutomationRevocationJournal.journalURL(for: h1Dir).path))
            XCTAssertEqual(AutomationRevocationJournal.load(for: h1Dir), .loaded([]))
            let diskAfterShutdown = await h1Repo.currentSnapshot()
            XCTAssertFalse(diskAfterShutdown.state.settings.effectiveAutomationWriteEnabled, "Encrypted manifest must have write disabled after shutdown fallback")
        }
        try runIsolatedJournalProcess(
            vaultDir: h1Dir,
            keyBytes: h1KeyBytes,
            mode: "locked_write_persistent_journal_fail",
            expectedMarker: "WINNEL_R9_PERSISTENT_FAIL_OK"
        )

        // 1b. Codex H1 (double failure): If BOTH journal AND shutdown vault commit fail, `hasUnpersistedAutomationOptOut`
        //     remains true so `AppDelegate.applicationShouldTerminate` can warn & allow Cancel Quit!
        final class FailShutdownVaultBox: @unchecked Sendable {
            private let lock = NSLock()
            private var shouldFail = false
            func arm() { lock.withLock { shouldFail = true } }
            func onStage(_ stage: VaultCommitStage) throws {
                if stage == .beforeManifestRename && lock.withLock({ shouldFail }) {
                    throw VaultError.storageLimit
                }
            }
        }
        let h1bDir = try makeDirectory()
        let failVault = FailShutdownVaultBox()
        let h1bGate = Wave3Gate()
        let h1bRepo = try LibraryRepository(
            directory: h1bDir,
            provider: FixtureVaultKeys(),
            vaultFailureInjector: { stage in try failVault.onStage(stage) },
            beforeMutation: { await h1bGate.waitIfArmed() }
        )
        _ = try await h1bRepo.load(now: Date())
        _ = try await h1bRepo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.vaultLockEnabled = true
            state.settings.capturePaused = true
            state.settings.automationWriteEnabled = true
        }
        let h1bAuth = Wave3MockAuth(); h1bAuth.nextResult = .authenticated
        let h1bModel = AppModel(
            fixtureMode: true,
            repository: h1bRepo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r9h1b.\(UUID().uuidString)")),
            deviceAuthenticator: h1bAuth
        )
        let b1b = h1bModel.accessGeneration
        h1bModel.retryStorage()
        for _ in 0..<200 where h1bModel.accessGeneration == b1b { try await Task.sleep(for: .milliseconds(5)) }
        await h1bModel.unlockLibrary()
        AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
        h1bGate.setArmed(true)
        h1bModel.updateSettings { $0.automationWriteEnabled = false }
        await h1bGate.requireEntered()
        h1bModel.lockLibrary()
        h1bGate.release()
        await h1bModel.waitForSettingsWrite()
        failVault.arm()
        await h1bModel.shutdown()
        AutomationRevocationJournal.testBeforeRenameHook = nil
        XCTAssertTrue(h1bModel.hasUnpersistedAutomationOptOut, "Double failure (journal + shutdown vault commit) must keep hasUnpersistedAutomationOptOut = true")
        h1bModel.cancelIncompleteShutdownForUserRetry()
        XCTAssertTrue(h1bModel.hasUnpersistedAutomationOptOut)
        await h1bModel.finalizeShutdownAfterUserConfirmedQuit()

        // 2. Codex H2 + Claude M1: Expanding UTF-16 ("一" -> 1.5x UTF-8 -> ~2x Base64 serialized) + stalled-provider batch
        //    on BOTH compact ledger invariant AND real 64 MiB Drop Shelf & Stack Drop paths!
        //    2a. Compact 64 KiB BatchRAMByteLedger exact expanding UTF-16 + stalled sibling ratio:
        let smallMax = 64 * 1024
        let smallLedger = BatchRAMByteLedger(maxBytes: smallMax)
        // 4,608 CJK "一" chars = 9,216 bytes UTF-16LE (~9 KiB) -> 13,824 bytes UTF-8 -> ~18.5 KiB serialized!
        let utf16Expanding9K = try XCTUnwrap(String(repeating: "一", count: 4_608).data(using: .utf16LittleEndian))
        XCTAssertEqual(utf16Expanding9K.count, 9_216)
        let sibling12K = Data(repeating: 0x42, count: 12 * 1024)
        let ledgerSyncGroup = DispatchGroup()
        var smallReqs: [ExternalDropPayloadLoader.SynchronousDropRequest] = []
        // 3 x 9 KiB UTF-16LE (27 KiB) + 1 stalled + 3 x 12 KiB (36 KiB) = 63 KiB raw <= 64 KiB!
        for _ in 0..<3 {
            ledgerSyncGroup.enter()
            let p = NSItemProvider()
            p.registerDataRepresentation(forTypeIdentifier: UTType.utf16PlainText.identifier, visibility: .all) { cb in
                cb(utf16Expanding9K, nil); ledgerSyncGroup.leave(); return nil
            }
            smallReqs.append(ExternalDropPayloadLoader.beginLoading(provider: p, maxRawEntryBytes: 24 * 1024, batchLedger: smallLedger))
        }
        let stallGateCompact = Wave3Gate()
        stallGateCompact.setArmed(true)
        let stalledCompactProvider = NSItemProvider()
        stalledCompactProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            let prog = Progress(totalUnitCount: 1)
            Task.detached {
                await stallGateCompact.waitIfArmed()
                cb(Data("late-stalled".utf8), nil)
            }
            return prog
        }
        smallReqs.append(ExternalDropPayloadLoader.beginLoading(provider: stalledCompactProvider, maxRawEntryBytes: 24 * 1024, batchLedger: smallLedger))
        for _ in 0..<3 {
            ledgerSyncGroup.enter()
            let p = NSItemProvider()
            p.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
                cb(sibling12K, nil); ledgerSyncGroup.leave(); return nil
            }
            smallReqs.append(ExternalDropPayloadLoader.beginLoading(provider: p, maxRawEntryBytes: 24 * 1024, batchLedger: smallLedger))
        }
        XCTAssertEqual(ledgerSyncGroup.wait(timeout: .now() + 5), .success)
        await stallGateCompact.requireEntered()
        for _ in 0..<200 where smallLedger.currentInFlightBytes < (3 * 9_216 + 3 * 12 * 1024) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertLessThanOrEqual(smallLedger.currentTotalAccountedBytes, smallMax)
        // Converting provider 0 expands 9 KiB -> ~18.5 KiB serialized; 54 KiB remaining + 18.5 KiB > 64 KiB -> MUST REJECT `.rejectedTooLarge`!
        let expanded0 = await ExternalDropPayloadLoader.finishLoading(
            smallReqs[0],
            captureByteLimit: 24 * 1024,
            maxAllowedBudgetBytes: 24 * 1024,
            secretIgnore: .disabled
        )
        if case .rejectedTooLarge = expanded0.kind {
            // Expected! Atomic tryExchange prevented exceeding 64 KiB!
        } else {
            XCTFail("Expected .rejectedTooLarge when expanding UTF-16 exceeds remaining ledger alongside buffered siblings, got \(expanded0.kind)")
        }
        XCTAssertLessThanOrEqual(smallLedger.currentTotalAccountedBytes, smallMax)
        // Cancel one 12 KiB sibling so provider 1 CAN fit after atomic exchange (~42 KiB + ~18.5 KiB <= 64 KiB)
        // and verify its returned `LedgerByteHold` stays charged in `smallLedger` until dropped!
        smallReqs[4].cancel()
        do {
            let expanded1 = await ExternalDropPayloadLoader.finishLoading(
                smallReqs[1],
                captureByteLimit: 24 * 1024,
                maxAllowedBudgetBytes: 24 * 1024,
                secretIgnore: .disabled
            )
            if case .external(_, let normBytes, _, _, let hold1) = expanded1.kind {
                XCTAssertGreaterThan(normBytes, utf16Expanding9K.count)
                XCTAssertLessThanOrEqual(smallLedger.currentTotalAccountedBytes, smallMax)
                XCTAssertLessThanOrEqual(smallLedger.peakTotalAccountedBytes, smallMax)
                // Remaining siblings are provider 2 (9,216 B) + providers 5 & 6 (2 x 12 KiB = 24,576 B) = 33,792 B.
                let expectedSiblingBytes = 9_216 + (2 * 12 * 1024)
                XCTAssertEqual(smallLedger.currentInFlightBytes, expectedSiblingBytes + normBytes, "Ledger must charge exact sibling raw bytes plus normalized hold")
                _ = hold1
            } else {
                XCTFail("Expected .external after freeing sibling budget, got \(expanded1.kind)")
            }
        }
        stallGateCompact.release()
        for r in smallReqs { r.cancel() }
        // Once `expanded1` & all requests leave scope/cancel, ledger returns to 0!
        XCTAssertEqual(smallLedger.currentInFlightBytes, 0)

        // 2b. Full AppModel setup for remaining R9 checks (2b 64 MiB Drop Shelf + Stack Drop staggered batches,
        //     M1, M2, M3, M4, M5, M6, L1, L2, L3, Claude L1)!
        let mainDir = try makeDirectory()
        let mainGate = Wave3Gate()
        let mainRepo = try LibraryRepository(
            directory: mainDir,
            provider: FixtureVaultKeys(),
            beforeMutation: { await mainGate.waitIfArmed() }
        )
        _ = try await mainRepo.load(now: Date())
        let mainSetup = try await mainRepo.mutate { state in
            _ = try state.createStack(name: "R9Stack", itemIDs: [])
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.dropShelfEnabled = true
            state.settings.retention = .oneDay
            state.settings.captureByteLimit = 20 * 1024 * 1024
            state.settings.automationReadEnabled = true
        }
        let r9StackID = try XCTUnwrap(mainSetup.state.stacks.first?.id)
        let mainBoard = NSPasteboard(name: .init("org.madeordinary.winnel.w3r9main.\(UUID().uuidString)"))
        let mainModel = AppModel(
            fixtureMode: true,
            repository: mainRepo,
            pasteboard: mainBoard,
            monitorPermissionStatus: { .allowed }
        )
        let g0 = mainModel.accessGeneration
        mainModel.retryStorage()
        for _ in 0..<200 where mainModel.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

        // 2b-i. Real 64 MiB AppModel Drop Shelf staggered expanding UTF-16 + stalled provider batch!
        //       3 x 9 MiB UTF-16LE ("一" -> ~18 MiB serialized each) + 1 stalled + 3 x 12 MiB raw = 63 MiB raw!
        let utf16_9MiB = try XCTUnwrap(String(repeating: "一", count: 4_718_592).data(using: .utf16LittleEndian)) // 9 MiB
        let raw_12MiB = Data(repeating: 0x41, count: 12 * 1024 * 1024)
        func makeExpanding7ProviderBatch(stallGate: Wave3Gate, nonStalledGroup: DispatchGroup) -> [NSItemProvider] {
            var list: [NSItemProvider] = []
            for _ in 0..<3 {
                nonStalledGroup.enter()
                let p = NSItemProvider()
                p.registerDataRepresentation(forTypeIdentifier: UTType.utf16PlainText.identifier, visibility: .all) { cb in
                    cb(utf16_9MiB, nil); nonStalledGroup.leave(); return nil
                }
                list.append(p)
            }
            let stalled = NSItemProvider()
            stalled.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
                let prog = Progress(totalUnitCount: 1)
                Task.detached {
                    await stallGate.waitIfArmed()
                    cb(Data("stalled-r9".utf8), nil)
                }
                return prog
            }
            list.append(stalled)
            for _ in 0..<3 {
                nonStalledGroup.enter()
                let p = NSItemProvider()
                p.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
                    cb(raw_12MiB, nil); nonStalledGroup.leave(); return nil
                }
                list.append(p)
            }
            return list
        }

        mainModel.resetDropShelfLedgerPeakForTesting()
        let shelfStall = Wave3Gate()
        shelfStall.setArmed(true)
        let shelfDeliverGroup = DispatchGroup()
        let shelf7 = makeExpanding7ProviderBatch(stallGate: shelfStall, nonStalledGroup: shelfDeliverGroup)
        XCTAssertTrue(mainModel.handleDropShelfProviders(shelf7))
        await shelfStall.requireEntered()
        XCTAssertEqual(shelfDeliverGroup.wait(timeout: .now() + 10), .success)
        // Aggregate committed + in-flight bytes AND recorded peak MUST stay strictly <= 64 MiB while stalled!
        XCTAssertLessThanOrEqual(mainModel.dropShelfLedgerCurrentTotalBytesForTesting, DropShelfState.maxTotalSerializedBytes)
        XCTAssertLessThanOrEqual(mainModel.dropShelfLedgerPeakBytesForTesting, DropShelfState.maxTotalSerializedBytes)
        shelfStall.release()
        await mainModel.waitForDropShelfLoads()
        XCTAssertGreaterThan(mainModel.dropShelfLedgerPeakBytesForTesting, 0)
        XCTAssertLessThanOrEqual(mainModel.dropShelfLedgerPeakBytesForTesting, DropShelfState.maxTotalSerializedBytes)
        XCTAssertEqual(mainModel.dropShelfLedgerCurrentTotalBytesForTesting, mainModel.dropShelf.totalCommittedBytes)
        mainModel.clearDropShelf()
        XCTAssertEqual(mainModel.dropShelfLedgerCurrentTotalBytesForTesting, 0)

        // 2b-ii. Real 64 MiB AppModel Stack Drop staggered expanding UTF-16 + stalled provider batch:
        //        Must reject the all-or-nothing batch as exceeding the 64 MiB limit (zero items saved)
        //        while keeping the stack ledger's exact peak strictly <= 64 MiB and releasing to 0!
        let stackStall = Wave3Gate()
        stackStall.setArmed(true)
        let stackDeliverGroup = DispatchGroup()
        let stack7 = makeExpanding7ProviderBatch(stallGate: stackStall, nonStalledGroup: stackDeliverGroup)
        let stackCountBefore = mainModel.state.stacks.first(where: { $0.id == r9StackID })?.memberships.count ?? 0
        XCTAssertTrue(mainModel.handleStackDropProviders(stack7, intoStackID: r9StackID))
        await stackStall.requireEntered()
        XCTAssertEqual(stackDeliverGroup.wait(timeout: .now() + 10), .success)
        let stackLedger = try XCTUnwrap(mainModel.lastStackDropBatchLedgerForTesting)
        XCTAssertLessThanOrEqual(stackLedger.peakTotalAccountedBytes, DropShelfState.maxTotalSerializedBytes)
        stackStall.release()
        await mainModel.waitForDropShelfLoads()
        XCTAssertGreaterThan(stackLedger.peakTotalAccountedBytes, 0)
        XCTAssertLessThanOrEqual(stackLedger.peakTotalAccountedBytes, DropShelfState.maxTotalSerializedBytes)
        XCTAssertEqual(stackLedger.currentInFlightBytes, 0, "All stack-drop ledger bytes must release on rejection")
        let stackCountAfter = mainModel.state.stacks.first(where: { $0.id == r9StackID })?.memberships.count ?? 0
        XCTAssertEqual(stackCountAfter, stackCountBefore, "Oversized expanding UTF-16 stack drop must reject all-or-nothing")
        XCTAssertTrue(mainModel.stackDropFeedback?.contains("64 MiB") == true, "Expected 64 MiB rejection feedback, got \(String(describing: mainModel.stackDropFeedback))")

        // 3. Codex M1: `ExternalDropPayloadLoader.acceptedDropTypes` includes `.text`; standalone exact `"public.text"`
        //    is admitted onto Drop Shelf while invalid `"public.rtf"` is still rejected!
        XCTAssertTrue(ExternalDropPayloadLoader.acceptedDropTypes.contains(.text), "SwiftUI drop routing MUST include .text so exact public.text providers reach .onDrop")
        let exactPublicTextProvider = NSItemProvider()
        exactPublicTextProvider.registerDataRepresentation(forTypeIdentifier: UTType.text.identifier, visibility: .all) { cb in
            cb(Data("exact-public-text-r9".utf8), nil); return nil
        }
        XCTAssertTrue(mainModel.handleDropShelfProviders([exactPublicTextProvider]))
        await mainModel.waitForDropShelfLoads()
        XCTAssertEqual(mainModel.dropShelf.entries.count, 1)
        XCTAssertTrue(mainModel.dropShelf.entries[0].title.contains("exact-public-text-r9"))
        mainModel.clearDropShelf()

        let badRTFProvider = NSItemProvider()
        badRTFProvider.registerDataRepresentation(forTypeIdentifier: UTType.rtf.identifier, visibility: .all) { cb in
            cb(Data("not valid rtf content".utf8), nil); return nil
        }
        XCTAssertTrue(mainModel.handleDropShelfProviders([badRTFProvider]))
        await mainModel.waitForDropShelfLoads()
        XCTAssertTrue(mainModel.dropShelf.isEmpty, "Invalid public.rtf must NOT slip through exact public.text handling")

        // 4. Codex L2 / Claude N2: Malformed preferred `public.utf8-plain-text` (NUL byte) + valid `public.utf16-plain-text`
        //    is admitted via valid UTF-16 fallback!
        let utf16FallbackBytes = try XCTUnwrap("fallback-utf16-ok-r9".data(using: .utf16LittleEndian))
        let multiFlavorFallback = NSItemProvider()
        multiFlavorFallback.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(Data("bad\0utf8".utf8), nil); return nil
        }
        multiFlavorFallback.registerDataRepresentation(forTypeIdentifier: UTType.utf16PlainText.identifier, visibility: .all) { cb in
            cb(utf16FallbackBytes, nil); return nil
        }
        XCTAssertTrue(mainModel.handleDropShelfProviders([multiFlavorFallback]))
        await mainModel.waitForDropShelfLoads()
        XCTAssertEqual(mainModel.dropShelf.entries.count, 1)
        XCTAssertTrue(mainModel.dropShelf.entries[0].title.contains("fallback-utf16-ok-r9"), "Valid UTF-16 must be selected when preferred UTF-8 is malformed")
        mainModel.clearDropShelf()

        // 5. Codex M2: Outbound Drop Shelf drag expires cleanly once `now` crosses unsaved recent retention deadline,
        //    and pinning the clip refreshes `DropShelfDragGate` so it no longer expires!
        mainModel.updateSettings { $0.retention = .oneHour }
        await mainModel.waitForSettingsWrite()
        let recentDragTime = Date()
        let recentDragPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("drag-deadline-r9".utf8))])
        let recentDragIngest = try await mainRepo.ingest(recentDragPayload, source: .init(), now: recentDragTime, sessionIDs: [])
        let recentDragItemID = try XCTUnwrap(recentDragIngest.state.lastUserCopyID)
        let g1 = mainModel.accessGeneration
        mainModel.retryStorage()
        for _ in 0..<200 where mainModel.accessGeneration == g1 { try await Task.sleep(for: .milliseconds(5)) }
        mainModel.stageLibraryItemsToDropShelf([recentDragItemID])
        let stagedDragEntry = try XCTUnwrap(mainModel.dropShelf.entries.first)
        var deliveredBeforeDeadline: Data?
        DropShelfDragGate.shared.deliverIfAuthorized(
            accessGeneration: mainModel.accessGeneration,
            entryID: stagedDragEntry.id,
            data: Data("drag-deadline-r9".utf8),
            now: recentDragTime.addingTimeInterval(300)
        ) { data, _ in deliveredBeforeDeadline = data }
        XCTAssertEqual(deliveredBeforeDeadline, Data("drag-deadline-r9".utf8))

        var deliveredPastDeadline: Data?
        DropShelfDragGate.shared.deliverIfAuthorized(
            accessGeneration: mainModel.accessGeneration,
            entryID: stagedDragEntry.id,
            data: Data("drag-deadline-r9".utf8),
            now: recentDragTime.addingTimeInterval(3_605)
        ) { data, _ in deliveredPastDeadline = data }
        XCTAssertEqual(deliveredPastDeadline, Data(), "Outbound Drop Shelf drag past retention deadline MUST deliver empty Data()")

        // Pinning refreshes DropShelfDragGate so saved item remains authorized past 1 hour:
        mainModel.togglePin(recentDragItemID)
        await mainModel.waitForPendingMutations()
        var deliveredAfterPin: Data?
        DropShelfDragGate.shared.deliverIfAuthorized(
            accessGeneration: mainModel.accessGeneration,
            entryID: stagedDragEntry.id,
            data: Data("drag-deadline-r9".utf8),
            now: recentDragTime.addingTimeInterval(3_605)
        ) { data, _ in deliveredAfterPin = data }
        XCTAssertEqual(deliveredAfterPin, Data("drag-deadline-r9".utf8))
        // Unpinning refreshes DropShelfDragGate back to the finite 1-hour deadline:
        mainModel.togglePin(recentDragItemID)
        await mainModel.waitForPendingMutations()
        var deliveredAfterUnpin: Data?
        DropShelfDragGate.shared.deliverIfAuthorized(
            accessGeneration: mainModel.accessGeneration,
            entryID: stagedDragEntry.id,
            data: Data("drag-deadline-r9".utf8),
            now: recentDragTime.addingTimeInterval(3_605)
        ) { data, _ in deliveredAfterUnpin = data }
        XCTAssertEqual(deliveredAfterUnpin, Data(), "Unpinning must immediately restore the retention deadline in DropShelfDragGate")
        mainModel.clearDropShelf()
        mainModel.updateSettings { $0.retention = .oneDay }
        await mainModel.waitForSettingsWrite()

        // 6. Codex M3: `copyAsCodeBlock(_:)` rejects an expired queue-retained clip!
        let expCodePayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("let expired = true".utf8))])
        let expCodeIngest = try await mainRepo.ingest(expCodePayload, source: .init(), now: Date(), sessionIDs: [])
        let expCodeID = try XCTUnwrap(expCodeIngest.state.lastUserCopyID)
        _ = try await mainRepo.mutate { state in
            if let idx = state.items.firstIndex(where: { $0.id == expCodeID }) {
                state.items[idx].isPinned = true
                state.items[idx].isRecent = false
                state.items[idx].copiedAt = Date().addingTimeInterval(-3 * 86_400)
            }
        }
        let g2 = mainModel.accessGeneration
        mainModel.retryStorage()
        for _ in 0..<200 where mainModel.accessGeneration == g2 { try await Task.sleep(for: .milliseconds(5)) }
        let expCodeLive = try XCTUnwrap(mainModel.state.items.first(where: { $0.id == expCodeID }))
        mainModel.queue = PasteQueue(entries: [.init(item: expCodeLive, payload: expCodePayload)], now: Date())
        mainModel.togglePin(expCodeID)
        await mainModel.waitForPendingMutations()
        // Clip is still in `state.items` solely because active queue retains it, but is NOT ordinarily eligible!
        XCTAssertTrue(mainModel.state.items.contains(where: { $0.id == expCodeID }))
        mainBoard.clearContents()
        mainBoard.setString("sentinel-codeblock-r9", forType: .string)
        mainModel.copyAsCodeBlock(expCodeID)
        await mainModel.waitForContentOperations()
        XCTAssertEqual(mainBoard.string(forType: .string), "sentinel-codeblock-r9", "copyAsCodeBlock must NEVER publish an expired queue-retained clip")
        XCTAssertEqual(mainModel.status, "That clip is no longer available.")
        mainModel.cancelQueue()

        // 7. Codex M4: Monitor-originated suspension (`model.monitor.suspend()`) with Library Lock DISABLED
        //    clears Drop Shelf and revokes DropShelfDragGate!
        XCTAssertFalse(mainModel.state.settings.effectiveVaultLockEnabled)
        let suspPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("clear-on-monitor-suspend".utf8))])
        XCTAssertTrue(mainModel.stageExternalPayloadToDropShelf(suspPayload, serializedByteCount: 128))
        let suspEntryID = try XCTUnwrap(mainModel.dropShelf.entries.first?.id)
        XCTAssertTrue(DropShelfDragGate.shared.isEntryAuthorized(entryID: suspEntryID))
        mainModel.monitor.suspend()
        for _ in 0..<200 where !mainModel.dropShelf.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(mainModel.dropShelf.isEmpty, "Monitor-originated suspension MUST clear Drop Shelf even with Library Lock disabled")
        XCTAssertFalse(DropShelfDragGate.shared.isEntryAuthorized(entryID: suspEntryID), "Monitor-originated suspension MUST revoke DropShelfDragGate")
        mainModel.endSuspensionFromUser()

        // 8. Codex M5: Merging a 31-rule baseline + 1 new rule against a 32-rule authoritative disk state returns
        //    `SettingsValidationError.autoStackRuleLimitExceeded` cleanly (NO VaultError.corruptData / NO recovery)!
        let base31Rules = (0..<31).map { AutoStackRule(name: "AR\($0)", kind: .text, textContains: "kw\($0)", targetStackID: r9StackID) }
        mainModel.updateSettings { $0.autoStackRules = base31Rules }
        await mainModel.waitForSettingsWrite()
        XCTAssertEqual(mainModel.state.settings.effectiveAutoStackRules.count, 31)
        // Directly advance authoritative disk state to 32 rules behind `mainModel`'s 31-rule baseline:
        let diskRule32 = AutoStackRule(name: "AR31Disk", kind: .text, textContains: "kw31disk", targetStackID: r9StackID)
        _ = try await mainRepo.mutate { state in
            var list = state.settings.effectiveAutoStackRules
            list.append(diskRule32)
            state.settings.autoStackRules = list
        }
        // Now add a 32nd rule from `mainModel` (optimistic count == 31 -> 32, authoritative merged == 33!):
        let overflowRule = AutoStackRule(name: "AR33Overflow", kind: .text, textContains: "kw33overflow", targetStackID: r9StackID)
        XCTAssertTrue(mainModel.addAutoStackRule(overflowRule))
        await mainModel.waitForSettingsWrite()
        XCTAssertNil(mainModel.recoveryMessage, "31-vs-32 auto-stack rule merge overflow must NEVER trigger storage recovery")
        XCTAssertFalse(mainModel.isHardRecovery)
        XCTAssertEqual(mainModel.status, "You can save up to 32 smart auto-stack rules.")
        let diskRulesAfterOverflow = (await mainRepo.currentSnapshot()).state.settings.effectiveAutoStackRules
        XCTAssertEqual(diskRulesAfterOverflow.count, 32)
        XCTAssertFalse(diskRulesAfterOverflow.contains(where: { $0.id == overflowRule.id }))
        // Clean up rules for subsequent checks:
        mainModel.updateSettings { $0.autoStackRules = [] }
        await mainModel.waitForSettingsWrite()

        // 9. Codex M6: Save to History of an aged-out 3-day-old pinned clip preserves original `copiedAt` & `isRecent = false`,
        //    creates a separate fresh History occurrence with `Drop Shelf` provenance, and immediately unpinning the
        //    original 3-day-old pinned clip evicts it per PRD!
        let threeDaysAgo = Date().addingTimeInterval(-3 * 86_400)
        let oldPinPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("three-day-old-pinned-r9".utf8))])
        let oldPinIngest = try await mainRepo.ingest(oldPinPayload, source: .init(), now: Date(), sessionIDs: [])
        let oldPinID = try XCTUnwrap(oldPinIngest.state.lastUserCopyID)
        _ = try await mainRepo.mutate { state in
            if let idx = state.items.firstIndex(where: { $0.id == oldPinID }) {
                state.items[idx].isPinned = true
                state.items[idx].isRecent = false
                state.items[idx].copiedAt = threeDaysAgo
                state.items[idx].occurrenceRevision = 0
            }
        }
        let g3 = mainModel.accessGeneration
        mainModel.retryStorage()
        for _ in 0..<200 where mainModel.accessGeneration == g3 { try await Task.sleep(for: .milliseconds(5)) }
        mainModel.stageLibraryItemsToDropShelf([oldPinID])
        XCTAssertEqual(mainModel.dropShelf.entries.count, 1)
        mainModel.saveDropShelf(intoStackID: nil)
        await mainModel.waitForPendingMutations()
        XCTAssertTrue(mainModel.dropShelf.isEmpty)
        let afterSaveToHistory = (await mainRepo.currentSnapshot()).state
        let preservedOriginal = try XCTUnwrap(afterSaveToHistory.items.first(where: { $0.id == oldPinID }))
        XCTAssertEqual(preservedOriginal.copiedAt.timeIntervalSince1970, threeDaysAgo.timeIntervalSince1970, accuracy: 0.001, "Original 3-day-old pinned item MUST keep its exact original copiedAt")
        XCTAssertFalse(preservedOriginal.isRecent, "Original aged-out pinned item MUST keep isRecent == false")
        XCTAssertEqual(preservedOriginal.occurrenceRevision, 0, "Original aged-out pinned item MUST keep its occurrenceRevision unchanged")
        let separateHistoryCopy = try XCTUnwrap(afterSaveToHistory.items.first(where: { $0.id != oldPinID && $0.textPreview.contains("three-day-old-pinned-r9") }))
        XCTAssertTrue(separateHistoryCopy.isRecent)
        XCTAssertFalse(separateHistoryCopy.isPinned)
        XCTAssertEqual(separateHistoryCopy.source.name, "Drop Shelf")
        // Immediately unpinning the original 3-day-old pinned clip MUST evict it per PRD, leaving the separate History copy!
        mainModel.togglePin(oldPinID)
        await mainModel.waitForPendingMutations()
        let afterUnpin = (await mainRepo.currentSnapshot()).state
        XCTAssertFalse(afterUnpin.items.contains(where: { $0.id == oldPinID }), "Unpinning 3-day-old clip after Save to History MUST immediately evict original")
        XCTAssertTrue(afterUnpin.items.contains(where: { $0.id == separateHistoryCopy.id }), "Separate Drop Shelf History occurrence must survive unpinning original")

        // 10. Claude L1: `automationSearchClips` strictly requires matches to be present in `indexCache.itemsByID`
        //     (zero stale `?? match` fallback when repository results diverge from live indexCache)!
        let searchDir = try makeDirectory()
        let searchRepo = try LibraryRepository(directory: searchDir, provider: FixtureVaultKeys())
        _ = try await searchRepo.load(now: Date())
        _ = try await searchRepo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.recentLimit = 2
            state.settings.automationReadEnabled = true
        }
        _ = try await searchRepo.ingest(
            ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("LIVE_IN_CACHE_R9".utf8))]),
            source: .init(),
            now: Date().addingTimeInterval(-30),
            sessionIDs: []
        )
        let searchModel = AppModel(
            fixtureMode: true,
            repository: searchRepo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r9search.\(UUID().uuidString)"))
        )
        let sg0 = searchModel.accessGeneration
        searchModel.retryStorage()
        for _ in 0..<200 where searchModel.accessGeneration == sg0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(searchModel.state.items.count, 1)

        // Directly ingest a clip into `searchRepo` WITHOUT applying it to `searchModel.indexCache`:
        // `repository.search("MISSING_FROM_CACHE_R9")` returns this match, while `indexCache.itemsByID[match.id]`
        // is `nil` (identical state to a clip absent from live `indexCache` after capture eviction)!
        _ = try await searchRepo.ingest(
            ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("MISSING_FROM_CACHE_R9".utf8))]),
            source: .init(),
            now: Date(),
            sessionIDs: []
        )
        let absentFromCacheSearch = await searchModel.automationSearchClips(query: "MISSING_FROM_CACHE_R9", limit: 10)
        if case .success(let jsonAbsent) = absentFromCacheSearch {
            XCTAssertEqual(jsonAbsent, "[]", "automationSearchClips must NOT fall back to stale match absent from indexCache.itemsByID")
        } else { XCTFail("Expected empty JSON array when match is absent from indexCache, got \(absentFromCacheSearch)") }
        // Once `searchModel` syncs with the repository, the clip IS in `indexCache.itemsByID` and appears cleanly:
        let sg1 = searchModel.accessGeneration
        searchModel.retryStorage()
        for _ in 0..<200 where searchModel.accessGeneration == sg1 { try await Task.sleep(for: .milliseconds(5)) }
        let syncedSearch = await searchModel.automationSearchClips(query: "MISSING_FROM_CACHE_R9", limit: 10)
        if case .success(let jsonSynced) = syncedSearch {
            XCTAssertTrue(jsonSynced.contains("MISSING_FROM_CACHE_R9"))
        } else { XCTFail("Expected match once present in indexCache, got \(syncedSearch)") }

        // 11. Codex L1: `prepareForPaletteOpen()` clears BOTH `stackDropFeedback` AND mirrored `status`,
        //     and `clearDropShelfFeedback()` clears BOTH `dropShelfFeedback` AND mirrored `status`!
        let blockedL1 = NSItemProvider()
        blockedL1.registerDataRepresentation(forTypeIdentifier: "org.nspasteboard.ConcealedType", visibility: .all) { cb in cb(Data(), nil); return nil }
        XCTAssertFalse(mainModel.handleStackDropProviders([blockedL1], intoStackID: r9StackID))
        XCTAssertNotNil(mainModel.stackDropFeedback)
        XCTAssertEqual(mainModel.status, mainModel.stackDropFeedback)
        mainModel.prepareForPaletteOpen()
        XCTAssertNil(mainModel.stackDropFeedback)
        XCTAssertEqual(mainModel.status, "", "prepareForPaletteOpen() MUST clear mirrored status alongside stackDropFeedback")

        XCTAssertFalse(mainModel.handleDropShelfProviders([blockedL1]))
        XCTAssertNotNil(mainModel.dropShelfFeedback)
        XCTAssertEqual(mainModel.status, mainModel.dropShelfFeedback)
        mainModel.clearDropShelfFeedback()
        XCTAssertNil(mainModel.dropShelfFeedback)
        XCTAssertEqual(mainModel.status, "", "clearDropShelfFeedback() MUST clear mirrored status alongside dropShelfFeedback")

        // 12. Codex L3: Named-pasteboard round-trip of generic-only `public.plain-text` publishes canonical
        //     `public.utf8-plain-text` on Original Copy!
        let l3BoardName = "org.madeordinary.winnel.w3r9l3.\(UUID().uuidString)"
        let l3Board = NSPasteboard(name: .init(l3BoardName))
        let l3Reader = PasteboardSnapshotReader(name: l3BoardName)
        let l3Item = NSPasteboardItem()
        l3Item.setData(Data("generic-roundtrip-r9".utf8), forType: .init("public.plain-text"))
        l3Board.clearContents()
        XCTAssertTrue(l3Board.writeObjects([l3Item]))
        let l3Cap = await l3Reader.read(
            policy: WinnelPlatform.CapturePolicy(),
            source: .init(),
            excluded: [],
            previousForegroundID: nil,
            preflightPermission: .allowed,
            secretIgnore: .disabled
        )
        guard case let .captured(l3Payload, _) = l3Cap else {
            XCTFail("Expected generic-only public.plain-text capture, got \(l3Cap)")
            return
        }
        let l3Out = PasteboardService(pasteboard: l3Board)
        XCTAssertTrue(l3Out.write(l3Payload))
        XCTAssertEqual(
            l3Board.string(forType: .init("public.utf8-plain-text")),
            "generic-roundtrip-r9",
            "Original Copy of generic-only plain text MUST publish canonical public.utf8-plain-text"
        )
    }

    // MARK: - R10 Comprehensive Regressions (Codex H1-H2, M1-M7, L1-L4 & Claude M1-M2, N1-N2)

    @MainActor func testR10CancelQuitTimersShortcutsRestoreBudgetSecretsAuthTruncationRecentPinAndCompanionLedger() async throws {
        // 1. Codex H1: Only explicit `.alertSecondButtonReturn` ("Quit Anyway") finalizes quit;
        //    `.alertFirstButtonReturn`, `.abort` (e.g. Library Lock `abortModal`), `.cancel`, `.stop` all cancel quit!
        XCTAssertTrue(AppDelegate.shouldFinalizeQuitAfterUnpersistedOptOut(response: .alertSecondButtonReturn))
        XCTAssertFalse(AppDelegate.shouldFinalizeQuitAfterUnpersistedOptOut(response: .alertFirstButtonReturn))
        XCTAssertFalse(AppDelegate.shouldFinalizeQuitAfterUnpersistedOptOut(response: .abort))
        XCTAssertFalse(AppDelegate.shouldFinalizeQuitAfterUnpersistedOptOut(response: .cancel))
        XCTAssertFalse(AppDelegate.shouldFinalizeQuitAfterUnpersistedOptOut(response: .stop))

        // 2. Codex M2 + Claude M2 + Codex R11 N2: `ShortcutRegistry.unregister()` preserves the
        //    installed Carbon event handler so Cancel Quit restores working global shortcut delivery.
        let registry = ShortcutRegistry()
        XCTAssertTrue(registry.hasActiveEventHandlerForTesting, "Carbon event handler must install on macOS test host before testing unregister preservation")
        registry.unregister()
        XCTAssertTrue(registry.hasActiveEventHandlerForTesting, "unregister() must preserve Carbon event handler for Cancel Quit recovery")
        registry.shutdown()
        XCTAssertFalse(registry.hasActiveEventHandlerForTesting, "shutdown() tears down Carbon event handler on confirmed quit")

        // 3. Codex M1 + Claude M1 + Codex L2: `shutdown()` clears `retentionTimer` so `cancelIncompleteShutdownForUserRetry()`
        //    recreates a LIVE valid timer; AND `hasUnpersistedAutomationOptOut` clears immediately after manifest commit!
        let r10Dir = try makeDirectory()
        final class ReadTrackerBox: @unchecked Sendable {
            private let lock = NSLock()
            private var ids: [UUID] = []
            private var gateTargetID: UUID?
            let gate = Wave3Gate()
            func reset() { lock.withLock { ids.removeAll(); gateTargetID = nil } }
            func armGate(for id: UUID) { lock.withLock { gateTargetID = id }; gate.setArmed(true) }
            func recordAndWaitIfNeeded(_ id: UUID) async {
                let shouldWait: Bool = lock.withLock {
                    ids.append(id)
                    return gateTargetID == id
                }
                if shouldWait { await gate.waitIfArmed() }
            }
            var recordedIDs: [UUID] { lock.withLock { ids } }
        }
        let readTracker = ReadTrackerBox()
        let r10Repo = try LibraryRepository(
            directory: r10Dir,
            provider: FixtureVaultKeys(),
            beforePayloadRead: { id in await readTracker.recordAndWaitIfNeeded(id) }
        )
        _ = try await r10Repo.load(now: Date())
        _ = try await r10Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.dropShelfEnabled = true
            state.settings.retention = .oneDay
            state.settings.captureByteLimit = 20 * 1024 * 1024
            state.settings.automationReadEnabled = true
        }
        let r10Model = AppModel(
            fixtureMode: true,
            repository: r10Repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r10.\(UUID().uuidString)")),
            monitorPermissionStatus: { .allowed }
        )
        let r10Gen = r10Model.accessGeneration
        r10Model.retryStorage()
        for _ in 0..<200 where r10Model.accessGeneration == r10Gen { try await Task.sleep(for: .milliseconds(5)) }

        // Codex L2: Initial journal write fails -> `hasUnpersistedAutomationOptOut == true`, then manifest OFF commits -> clears to `false`!
        AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
        r10Model.updateSettings { $0.automationReadEnabled = false }
        XCTAssertTrue(r10Model.hasUnpersistedAutomationOptOut)
        await r10Model.waitForSettingsWrite()
        AutomationRevocationJournal.testBeforeRenameHook = nil
        XCTAssertFalse(r10Model.hasUnpersistedAutomationOptOut, "Manifest OFF commit must immediately clear hasUnpersistedAutomationOptOut")

        // Codex M1 + Claude M1: Real `start()` arms `retentionTimer`, `shutdown()` invalidates & clears it,
        // and `cancelIncompleteShutdownForUserRetry()` recreates a LIVE valid timer!
        let timerModel = AppModel(fixtureMode: true)
        await timerModel.start()
        XCTAssertTrue(timerModel.retentionTimerIsValidForTesting, "start() must arm retentionTimer")
        await timerModel.shutdown()
        XCTAssertFalse(timerModel.retentionTimerIsValidForTesting, "shutdown() must invalidate retentionTimer")
        timerModel.cancelIncompleteShutdownForUserRetry()
        XCTAssertTrue(timerModel.retentionTimerIsValidForTesting, "Cancel Quit MUST restart a live retentionTimer")
        await timerModel.shutdown()
        await timerModel.finalizeShutdownAfterUserConfirmedQuit()

        // 4. Codex H2: Save to History of 4 aged-out ~17.3 MiB serialized clips (~69.3 MiB > 64 MiB)
        //    rejects atomically via zero-decryption preflight (`recordedIDs.isEmpty == true`) and preserves shelf!
        let raw13MiB = Data(repeating: 0x43, count: 13 * 1024 * 1024)
        let bigPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: raw13MiB)])
        let threeDaysAgo = Date().addingTimeInterval(-3 * 86_400)
        var agedBigIDs: [UUID] = []
        for idx in 0..<4 {
            let ing = try await r10Repo.ingest(bigPayload, source: .init(), now: Date(), sessionIDs: [])
            let id = try XCTUnwrap(ing.state.lastUserCopyID)
            agedBigIDs.append(id)
            _ = try await r10Repo.mutate { state in
                if let i = state.items.firstIndex(where: { $0.id == id }) {
                    state.items[i].isPinned = true
                    state.items[i].isRecent = false
                    state.items[i].copiedAt = threeDaysAgo.addingTimeInterval(TimeInterval(idx))
                }
            }
        }
        let gBig = r10Model.accessGeneration
        r10Model.retryStorage()
        for _ in 0..<200 where r10Model.accessGeneration == gBig { try await Task.sleep(for: .milliseconds(5)) }
        r10Model.stageLibraryItemsToDropShelf(agedBigIDs)
        XCTAssertEqual(r10Model.dropShelf.entries.count, 4)
        readTracker.reset()
        r10Model.saveDropShelf(intoStackID: nil)
        await r10Model.waitForPendingMutations()
        XCTAssertEqual(readTracker.recordedIDs, [], "Oversized >64 MiB Save to History preflight MUST reject with ZERO payload decryptions")
        XCTAssertEqual(r10Model.dropShelf.entries.count, 4, "Rejected Save to History must retain staged Drop Shelf entries")
        r10Model.clearDropShelf()
        // Delete big items so vault stays small for subsequent checks:
        let agedBigIDSet = Set(agedBigIDs)
        _ = try await r10Repo.mutate { state in state.deleteItems(agedBigIDSet) }

        // 5. Codex M3: Aged-out saved clip matching an active Secret Ignore Rule is rejected on Save to History!
        let legacySecretPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("old clip with LEGACY_SECRET_R10".utf8))])
        let legIng = try await r10Repo.ingest(legacySecretPayload, source: .init(), now: Date(), sessionIDs: [])
        let legID = try XCTUnwrap(legIng.state.lastUserCopyID)
        _ = try await r10Repo.mutate { state in
            if let i = state.items.firstIndex(where: { $0.id == legID }) {
                state.items[i].isPinned = true
                state.items[i].isRecent = false
                state.items[i].copiedAt = threeDaysAgo
            }
            state.settings.customIgnoreRules = [ContentIgnoreRule(name: "LegSec", pattern: "LEGACY_SECRET_R10", isEnabled: true)]
        }
        let gSec = r10Model.accessGeneration
        r10Model.retryStorage()
        for _ in 0..<200 where r10Model.accessGeneration == gSec { try await Task.sleep(for: .milliseconds(5)) }
        r10Model.stageLibraryItemsToDropShelf([legID])
        let countBeforeSecSave = r10Model.state.items.count
        r10Model.saveDropShelf(intoStackID: nil)
        await r10Model.waitForPendingMutations()
        XCTAssertEqual(r10Model.state.items.count, countBeforeSecSave, "Restored History copy matching Secret Ignore rule must NOT be created")
        XCTAssertEqual(r10Model.dropShelf.entries.count, 1, "Rejected secret batch must keep shelf intact")
        XCTAssertTrue(r10Model.dropShelfFeedback?.contains("privacy rule") == true, "Expected privacy-rule feedback, got \(String(describing: r10Model.dropShelfFeedback))")
        r10Model.clearDropShelf()
        _ = try await r10Repo.mutate { state in state.settings.customIgnoreRules = [] }

        // 6. Codex M4: Revoking authorization while gated on aged restoration read #1 stops before reading #2!
        let aged1Ing = try await r10Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("aged-restore-one-r10".utf8))]), source: .init(), now: Date(), sessionIDs: [])
        let aged2Ing = try await r10Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("aged-restore-two-r10".utf8))]), source: .init(), now: Date(), sessionIDs: [])
        let aged1ID = try XCTUnwrap(aged1Ing.state.lastUserCopyID)
        let aged2ID = try XCTUnwrap(aged2Ing.state.lastUserCopyID)
        _ = try await r10Repo.mutate { state in
            for id in [aged1ID, aged2ID] {
                if let i = state.items.firstIndex(where: { $0.id == id }) {
                    state.items[i].isPinned = true
                    state.items[i].isRecent = false
                    state.items[i].copiedAt = threeDaysAgo
                }
            }
        }
        let gM4 = r10Model.accessGeneration
        r10Model.retryStorage()
        for _ in 0..<200 where r10Model.accessGeneration == gM4 { try await Task.sleep(for: .milliseconds(5)) }
        r10Model.stageLibraryItemsToDropShelf([aged1ID, aged2ID])
        readTracker.reset()
        readTracker.armGate(for: aged1ID)
        r10Model.saveDropShelf(intoStackID: nil)
        await readTracker.gate.requireEntered()
        // Suspend Winnel while read #1 is gated -> revokes `isStillAuthorized` before read #2!
        r10Model.handleLifecycleSuspension(screenLocked: true)
        readTracker.gate.release()
        await r10Model.waitForPendingMutations()
        XCTAssertTrue(readTracker.recordedIDs.contains(aged1ID))
        XCTAssertFalse(readTracker.recordedIDs.contains(aged2ID), "Revoked restoration batch MUST stop before reading subsequent payloads")
        r10Model.endSuspensionFromUser()

        // 7. Codex M5: Restored aged History copy preserves `searchTextTruncated == true` for >2,048-byte CJK text
        //    so full-payload search still finds the trailing needle!
        let longCJKText = String(repeating: "一", count: 683) + " UNIQUE_R10_NEEDLE"
        let longCJKPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(longCJKText.utf8))])
        let cjkIng = try await r10Repo.ingest(longCJKPayload, source: .init(), now: Date(), sessionIDs: [])
        let cjkID = try XCTUnwrap(cjkIng.state.lastUserCopyID)
        _ = try await r10Repo.mutate { state in
            if let i = state.items.firstIndex(where: { $0.id == cjkID }) {
                state.items[i].isPinned = true
                state.items[i].isRecent = false
                state.items[i].copiedAt = threeDaysAgo
            }
        }
        let gM5 = r10Model.accessGeneration
        r10Model.retryStorage()
        for _ in 0..<200 where r10Model.accessGeneration == gM5 { try await Task.sleep(for: .milliseconds(5)) }
        r10Model.stageLibraryItemsToDropShelf([cjkID])
        r10Model.saveDropShelf(intoStackID: nil)
        await r10Model.waitForPendingMutations()
        let afterCJKRestore = (await r10Repo.currentSnapshot()).state
        let restoredCJK = try XCTUnwrap(afterCJKRestore.items.first(where: { $0.id != cjkID && $0.source.name == "Drop Shelf" && $0.fingerprint == longCJKPayload.fingerprint }))
        XCTAssertEqual(restoredCJK.searchTextTruncated, true, "Restored >2,048-byte CJK clip MUST preserve searchTextTruncated == true")
        let searchHits = try await r10Repo.search("UNIQUE_R10_NEEDLE")
        XCTAssertTrue(searchHits.contains(where: { $0.id == restoredCJK.id }), "Full-payload search MUST find trailing needle in restored History clip")

        // 8. Codex M6: Recently cleared pin (1 minute old under 24h retention) restores `isRecent = true`
        //    IN PLACE without creating a duplicate History item!
        let recentPinTime = Date().addingTimeInterval(-60)
        let recentPinPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("recently-cleared-pin-r10".utf8))])
        let rpIng = try await r10Repo.ingest(recentPinPayload, source: .init(), now: recentPinTime, sessionIDs: [])
        let rpID = try XCTUnwrap(rpIng.state.lastUserCopyID)
        _ = try await r10Repo.mutate { state in
            if let i = state.items.firstIndex(where: { $0.id == rpID }) {
                state.items[i].isPinned = true
                state.items[i].isRecent = false
            }
        }
        let gM6 = r10Model.accessGeneration
        r10Model.retryStorage()
        for _ in 0..<200 where r10Model.accessGeneration == gM6 { try await Task.sleep(for: .milliseconds(5)) }
        let itemsCountBeforeM6 = r10Model.state.items.count
        r10Model.stageLibraryItemsToDropShelf([rpID])
        r10Model.saveDropShelf(intoStackID: nil)
        await r10Model.waitForPendingMutations()
        let afterM6 = (await r10Repo.currentSnapshot()).state
        XCTAssertEqual(afterM6.items.count, itemsCountBeforeM6, "Recently cleared pin within retention MUST restore in place without duplicating")
        let restoredRP = try XCTUnwrap(afterM6.items.first(where: { $0.id == rpID }))
        XCTAssertTrue(restoredRP.isRecent)
        XCTAssertEqual(restoredRP.copiedAt.timeIntervalSince1970, recentPinTime.timeIntervalSince1970, accuracy: 0.001)

        // 9. Codex M7: Small URL + 9 KiB UTF-16LE CJK companion text (~13.5 KiB UTF-8) charges BOTH
        //    normalized payload bytes AND decoded companion UTF-8 bytes in `LedgerByteHold`!
        let m7Max = 20 * 1024
        let m7Ledger = BatchRAMByteLedger(maxBytes: m7Max)
        let companion9KUTF16 = try XCTUnwrap(String(repeating: "一", count: 4_608).data(using: .utf16LittleEndian)) // 9,216 B -> 13,824 B UTF-8!
        let m7SiblingData = Data(repeating: 0x55, count: 10 * 1024)
        let m7Group = DispatchGroup()
        m7Group.enter()
        let urlWithBigCompanion = NSItemProvider()
        urlWithBigCompanion.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { cb in
            cb(Data("https://example.com/r10".utf8), nil); return nil
        }
        urlWithBigCompanion.registerDataRepresentation(forTypeIdentifier: UTType.utf16PlainText.identifier, visibility: .all) { cb in
            cb(companion9KUTF16, nil); m7Group.leave(); return nil
        }
        m7Group.enter()
        let m7Sibling = NSItemProvider()
        m7Sibling.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { cb in
            cb(m7SiblingData, nil); m7Group.leave(); return nil
        }
        let reqURL = ExternalDropPayloadLoader.beginLoading(provider: urlWithBigCompanion, maxRawEntryBytes: m7Max, batchLedger: m7Ledger)
        let reqSib = ExternalDropPayloadLoader.beginLoading(provider: m7Sibling, maxRawEntryBytes: m7Max, batchLedger: m7Ledger)
        XCTAssertEqual(m7Group.wait(timeout: .now() + 5), .success)
        for _ in 0..<200 where m7Ledger.currentInFlightBytes < (10 * 1024 + 9_216) { try await Task.sleep(for: .milliseconds(5)) }
        // 10 KiB sibling + 13.8 KiB decoded companion > 20 KiB -> MUST reject `.rejectedTooLarge`!
        let rejectedCompanion = await ExternalDropPayloadLoader.finishLoading(reqURL, captureByteLimit: m7Max, maxAllowedBudgetBytes: m7Max, secretIgnore: .disabled)
        if case .rejectedTooLarge = rejectedCompanion.kind {
            // Expected: decoded companion UTF-8 bytes accounted atomically in tryExchange!
        } else {
            XCTFail("Expected .rejectedTooLarge when URL + decoded companion UTF-8 exceeds ledger alongside sibling, got \(rejectedCompanion.kind)")
        }
        XCTAssertLessThanOrEqual(m7Ledger.peakTotalAccountedBytes, m7Max)
        reqSib.cancel()
        XCTAssertEqual(m7Ledger.currentInFlightBytes, 0)

        // Now without the 10 KiB sibling, URL + 13.8 KiB companion fits cleanly, holds BOTH bytes, and shrinks atomically!
        let urlWithBigCompanion2 = NSItemProvider()
        urlWithBigCompanion2.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { cb in
            cb(Data("https://example.com/r10-fit".utf8), nil); return nil
        }
        urlWithBigCompanion2.registerDataRepresentation(forTypeIdentifier: UTType.utf16PlainText.identifier, visibility: .all) { cb in
            cb(companion9KUTF16, nil); return nil
        }
        let reqURL2 = ExternalDropPayloadLoader.beginLoading(provider: urlWithBigCompanion2, maxRawEntryBytes: m7Max, batchLedger: m7Ledger)
        do {
            let admittedURL = await ExternalDropPayloadLoader.finishLoading(reqURL2, captureByteLimit: m7Max, maxAllowedBudgetBytes: m7Max, secretIgnore: .disabled)
            if case .external(_, let normBytes, _, let companions, let hold) = admittedURL.kind {
                let compUTF8 = companions.reduce(0) { $0 + $1.utf8.count }
                XCTAssertEqual(compUTF8, 13_824)
                XCTAssertEqual(m7Ledger.currentInFlightBytes, normBytes + compUTF8, "LedgerHold MUST retain decoded companion UTF-8 bytes during privacy rechecks")
                m7Ledger.shrinkHold(hold, to: normBytes)
                XCTAssertEqual(m7Ledger.currentInFlightBytes, normBytes, "shrinkHold must atomically release companion UTF-8 bytes once privacy checks finish")
            } else {
                XCTFail("Expected .external with companion hold, got \(admittedURL.kind)")
            }
        }
        XCTAssertEqual(m7Ledger.currentInFlightBytes, 0)
    }

    // MARK: - R11 Comprehensive Regressions (Codex H1, M1-M6, L1-L4 & Claude M1, L1-L5)

    @MainActor func testR11UnlockedQuitLockShelfPreserveRAMStackBudgetInPlaceDeadlineOutboundCapSaveSingleFlightRollbackSmartColAndEmptyText() async throws {
        // 1. Codex H1: Unlocked library with `vaultLockEnabled = true` and double opt-out failure
        //    (journal + shutdown vault failure) MUST enter locked state BEFORE presenting quit alert!
        final class R11FailVaultBox: @unchecked Sendable {
            private let lock = NSLock()
            private var armed = false
            func arm() { lock.withLock { armed = true } }
            func disarm() { lock.withLock { armed = false } }
            func onStage(_ stage: VaultCommitStage) throws {
                if stage == .beforeManifestRename && lock.withLock({ armed }) {
                    throw VaultError.storageLimit
                }
            }
        }
        let h1Dir = try makeDirectory()
        let h1Fail = R11FailVaultBox()
        let h1Gate = Wave3Gate()
        let h1Repo = try LibraryRepository(
            directory: h1Dir,
            provider: FixtureVaultKeys(),
            vaultFailureInjector: { stage in try h1Fail.onStage(stage) },
            beforeMutation: { await h1Gate.waitIfArmed() }
        )
        _ = try await h1Repo.load(now: Date())
        _ = try await h1Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.vaultLockEnabled = true
            state.settings.vaultLockTimeoutMinutes = 1
            state.settings.capturePaused = true
            state.settings.automationWriteEnabled = true
        }
        let h1Auth = Wave3MockAuth(); h1Auth.nextResult = .authenticated
        let h1Model = AppModel(
            fixtureMode: true,
            repository: h1Repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r11h1.\(UUID().uuidString)")),
            deviceAuthenticator: h1Auth
        )
        let h1g0 = h1Model.accessGeneration
        h1Model.retryStorage()
        for _ in 0..<200 where h1Model.accessGeneration == h1g0 { try await Task.sleep(for: .milliseconds(5)) }
        await h1Model.unlockLibrary()
        XCTAssertFalse(h1Model.isLibraryLocked)
        // Fail BOTH journal AND vault write while UNLOCKED, then call `shutdown()`:
        AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
        h1Fail.arm()
        h1Model.updateSettings { $0.automationWriteEnabled = false }
        await h1Model.waitForSettingsWrite()
        XCTAssertFalse(h1Model.isLibraryLocked, "Library is still unlocked right before shutdown")
        await h1Model.shutdown()
        AutomationRevocationJournal.testBeforeRenameHook = nil
        h1Fail.disarm()
        XCTAssertTrue(h1Model.hasUnpersistedAutomationOptOut)
        XCTAssertTrue(h1Model.isLibraryLocked, "Unlocked library with Library Lock enabled MUST lock before presenting quit warning")
        await h1Model.finalizeShutdownAfterUserConfirmedQuit()

        // 2. Codex M1: With Library Lock DISABLED, Cancel Quit preserves staged external Drop Shelf entries
        //    and re-authorizes DropShelfDragGate, while confirmed quit clears them!
        let m1Dir = try makeDirectory()
        let m1Fail = R11FailVaultBox()
        let m1Repo = try LibraryRepository(
            directory: m1Dir,
            provider: FixtureVaultKeys(),
            vaultFailureInjector: { stage in try m1Fail.onStage(stage) }
        )
        _ = try await m1Repo.load(now: Date())
        _ = try await m1Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.vaultLockEnabled = false
            state.settings.capturePaused = true
            state.settings.dropShelfEnabled = true
            state.settings.automationWriteEnabled = true
        }
        let m1Model = AppModel(
            fixtureMode: true,
            repository: m1Repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r11m1.\(UUID().uuidString)"))
        )
        let m1g0 = m1Model.accessGeneration
        m1Model.retryStorage()
        for _ in 0..<200 where m1Model.accessGeneration == m1g0 { try await Task.sleep(for: .milliseconds(5)) }
        let extShelfPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("keep-on-cancel-quit-r11".utf8))])
        XCTAssertTrue(m1Model.stageExternalPayloadToDropShelf(extShelfPayload, serializedByteCount: 128))
        let keptEntryID = try XCTUnwrap(m1Model.dropShelf.entries.first?.id)
        XCTAssertTrue(DropShelfDragGate.shared.isEntryAuthorized(entryID: keptEntryID))

        AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
        m1Fail.arm()
        m1Model.updateSettings { $0.automationWriteEnabled = false }
        await m1Model.waitForSettingsWrite()
        await m1Model.shutdown()
        AutomationRevocationJournal.testBeforeRenameHook = nil
        m1Fail.disarm()
        XCTAssertTrue(m1Model.hasUnpersistedAutomationOptOut)
        XCTAssertEqual(m1Model.dropShelf.entries.count, 1, "Shutdown awaiting confirmation MUST NOT erase staged Drop Shelf entries prematurely")
        XCTAssertFalse(DropShelfDragGate.shared.isEntryAuthorized(entryID: keptEntryID), "Drag gate must stay revoked while quit confirmation is pending")
        m1Model.cancelIncompleteShutdownForUserRetry()
        XCTAssertEqual(m1Model.dropShelf.entries.count, 1, "Cancel Quit MUST preserve staged Drop Shelf entries")
        XCTAssertTrue(DropShelfDragGate.shared.isEntryAuthorized(entryID: keptEntryID), "Cancel Quit MUST restore DropShelfDragGate authorization")
        await m1Model.finalizeShutdownAfterUserConfirmedQuit()
        XCTAssertTrue(m1Model.dropShelf.isEmpty, "Confirmed quit MUST clear Drop Shelf")

        // 3. Codex M2: RAM-only stack promotion preflight charges deduplicated RAM references + external clip
        //    against the 64 MiB batch ceiling BEFORE encoding/promoting any RAM payload!
        final class R11ReadCountBox: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func bump() { lock.withLock { count += 1 } }
            func reset() { lock.withLock { count = 0 } }
            var total: Int { lock.withLock { count } }
        }
        let ramReadCount = R11ReadCountBox()
        let m2Dir = try makeDirectory()
        let m2Repo = try LibraryRepository(
            directory: m2Dir,
            provider: FixtureVaultKeys(),
            beforePayloadRead: { _ in ramReadCount.bump() }
        )
        _ = try await m2Repo.load(now: Date())
        let m2Setup = try await m2Repo.mutate { state in
            _ = try state.createStack(name: "PromoStack", itemIDs: [])
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.dropShelfEnabled = true
            state.settings.retention = .ramOnly
            state.settings.captureByteLimit = 20 * 1024 * 1024
        }
        let promoStackID = try XCTUnwrap(m2Setup.state.stacks.first?.id)
        var ramBigIDs: [UUID] = []
        for idx in 0..<3 {
            let distinctData = Data(repeating: UInt8(0x41 + idx), count: 13 * 1024 * 1024)
            let p = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: distinctData)])
            let ing = try await m2Repo.ingest(p, source: .init(), now: Date().addingTimeInterval(TimeInterval(idx)), sessionIDs: [])
            ramBigIDs.append(try XCTUnwrap(ing.state.lastUserCopyID))
        }
        let m2Model = AppModel(
            fixtureMode: true,
            repository: m2Repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r11m2.\(UUID().uuidString)"))
        )
        let m2g0 = m2Model.accessGeneration
        m2Model.retryStorage()
        for _ in 0..<200 where m2Model.accessGeneration == m2g0 { try await Task.sleep(for: .milliseconds(5)) }
        m2Model.stageLibraryItemsToDropShelf(ramBigIDs)
        let ext13Data = Data(repeating: 0x44, count: 13 * 1024 * 1024)
        let ext13Payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: ext13Data)])
        let ext13Serialized = try XCTUnwrap(CapturePolicy().serializedSize(ext13Payload))
        XCTAssertTrue(m2Model.stageExternalPayloadToDropShelf(ext13Payload, serializedByteCount: ext13Serialized))
        XCTAssertEqual(m2Model.dropShelf.entries.count, 4)
        ramReadCount.reset()
        m2Model.saveDropShelf(intoStackID: promoStackID)
        await m2Model.waitForPendingMutations()
        XCTAssertEqual(ramReadCount.total, 0, "Mixed RAM-promotion + external stack batch > 64 MiB must reject in preflight with ZERO reads")
        XCTAssertEqual(m2Model.dropShelf.entries.count, 4, "Rejected stack save must keep staged shelf entries intact")
        let m2After = await m2Repo.currentSnapshot()
        XCTAssertTrue(m2After.state.stacks.first(where: { $0.id == promoStackID })?.memberships.isEmpty == true)
        m2Model.clearDropShelf()

        // 4. Codex M3: In-place History restoration of a recently cleared pin crossing its retention
        //    deadline at `.beforeManifestRename` MUST abort with `.invalidLibraryReference`!
        final class R11ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var now: Date
            private var armed = false
            init(_ start: Date) { self.now = start }
            func current() -> Date { lock.withLock { now } }
            func arm() { lock.withLock { armed = true } }
            func onStage(_ stage: VaultCommitStage) {
                lock.withLock {
                    if armed && stage == .beforeManifestRename {
                        armed = false
                        now = now.addingTimeInterval(10)
                    }
                }
            }
        }
        let m3Now = Date(timeIntervalSince1970: 1_800_200_000)
        let m3Clock = R11ClockBox(m3Now)
        let m3Dir = try makeDirectory()
        let m3Repo = try LibraryRepository(
            directory: m3Dir,
            provider: FixtureVaultKeys(),
            vaultFailureInjector: { stage in m3Clock.onStage(stage) },
            clock: { m3Clock.current() }
        )
        _ = try await m3Repo.load(now: m3Now)
        _ = try await m3Repo.mutate { state in state.settings.retention = .oneHour }
        // Ingest clip 3,599 seconds ago (1 second before 1-hour deadline), pin it, and clear recent (`isRecent = false`):
        let m3ClipTime = m3Now.addingTimeInterval(-3_599)
        let m3Ing = try await m3Repo.ingest(
            ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("in-place-deadline-r11".utf8))]),
            source: .init(),
            now: m3ClipTime,
            sessionIDs: []
        )
        let m3ItemID = try XCTUnwrap(m3Ing.state.lastUserCopyID)
        let m3PinnedSnap = try await m3Repo.mutate { state in
            if let i = state.items.firstIndex(where: { $0.id == m3ItemID }) {
                state.items[i].isPinned = true
                state.items[i].isRecent = false
            }
        }
        let m3Token = try XCTUnwrap(m3PinnedSnap.state.items.first(where: { $0.id == m3ItemID })?.occurrenceToken)
        m3Clock.arm()
        do {
            _ = try await m3Repo.insertExplicitBatch(
                [.libraryOccurrence(m3Token, requireRecent: false)],
                intoStackID: nil,
                now: nil,
                sessionIDs: []
            )
            XCTFail("Expected in-place History restoration crossing retention deadline at rename to throw .invalidLibraryReference")
        } catch DropShelfError.invalidLibraryReference {
            // Expected!
        }
        let m3After = (await m3Repo.currentSnapshot()).state
        XCTAssertFalse(try XCTUnwrap(m3After.items.first(where: { $0.id == m3ItemID })).isRecent)

        // 5. Codex M4: 14 MiB generic-only `public.text` payload canonicalizes to `public.utf8-plain-text`
        //    WITHOUT doubling past `PasteboardService.maxOutboundBytes` (20 MiB)!
        let bigGeneric14MiB = Data(repeating: 0x45, count: 14 * 1024 * 1024)
        let bigGenericPayload = ClipPayload(representations: [.init(type: "public.text", data: bigGeneric14MiB)])
        let validatedBig = try XCTUnwrap(PasteboardService.ValidatedOutboundPayload(payload: bigGenericPayload))
        XCTAssertLessThanOrEqual(validatedBig.serializedByteCount, PasteboardService.maxOutboundBytes)
        XCTAssertEqual(validatedBig.payload.representations.map(\.type), ["public.utf8-plain-text"], "14 MiB generic text must replace rather than duplicate past 20 MiB")
        let m4Board = NSPasteboard(name: .init("org.madeordinary.winnel.w3r11m4.\(UUID().uuidString)"))
        let m4Service = PasteboardService(pasteboard: m4Board)
        XCTAssertTrue(m4Service.write(validatedBig))
        XCTAssertEqual(m4Board.data(forType: .init("public.utf8-plain-text"))?.count, bigGeneric14MiB.count)

        // 6. Codex M5 (single-flight `automationSaveText`), Claude L5 (snippet title > 1024B cap),
        //    Codex M6 (Drop Shelf uncommitted/failed enablement rollback), Codex L1 (Smart Collections
        //    exclude expired queue-only items), Codex L2 (no false opt-out warning on redundant retry failure),
        //    Claude L1 (failed affirmative journal removal does not raise false opt-out warning and retries `remove`),
        //    Codex L3 (empty UTF-8 & BOM-only UTF-16 skip to valid fallback)!
        let mainDir = try makeDirectory()
        let mainGate = Wave3Gate()
        let mainRepo = try LibraryRepository(
            directory: mainDir,
            provider: FixtureVaultKeys(),
            beforeMutation: { await mainGate.waitIfArmed() }
        )
        _ = try await mainRepo.load(now: Date())
        let mainSetup = try await mainRepo.mutate { state in
            _ = try state.createStack(name: "R11Stack", itemIDs: [])
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.dropShelfEnabled = false
            state.settings.vaultLockEnabled = false
            state.settings.retention = .oneDay
            state.settings.automationWriteEnabled = true
            state.settings.automationClipboardEnabled = true
            state.settings.automationReadEnabled = true
            state.snippets = [SavedSnippet(title: "ShortSnip", body: "SNIP_OK", createdAt: Date())]
            state.smartCollections = [SmartCollection(name: "AllText", query: "type:text", createdAt: Date())]
        }
        let mainSmartColID = try XCTUnwrap(mainSetup.state.smartCollections?.first?.id)
        let mainModel = AppModel(
            fixtureMode: true,
            repository: mainRepo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r11main.\(UUID().uuidString)")),
            monitorPermissionStatus: { .allowed }
        )
        let mg0 = mainModel.accessGeneration
        mainModel.retryStorage()
        for _ in 0..<200 where mainModel.accessGeneration == mg0 { try await Task.sleep(for: .milliseconds(5)) }

        // 6a. Codex M6: Starting disabled, optimistic enable while FIFO blocked does NOT enable Drop Shelf;
        //     once committed ON it enables cleanly!
        XCTAssertFalse(mainModel.effectiveDropShelfEnabled)
        mainGate.setArmed(true)
        mainModel.updateSettings { $0.dropShelfEnabled = nil }
        await mainGate.requireEntered()
        XCTAssertFalse(mainModel.effectiveDropShelfEnabled, "Uncommitted Drop Shelf enable must NOT activate Drop Shelf before commit")
        let dummyExt = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("nope".utf8))])
        XCTAssertFalse(mainModel.stageExternalPayloadToDropShelf(dummyExt, serializedByteCount: 64))
        mainGate.release()
        await mainModel.waitForSettingsWrite()
        XCTAssertTrue(mainModel.effectiveDropShelfEnabled)

        // 6b. Codex M5: Concurrent `automationSaveText` behind a blocked FIFO rejects 2nd call with `.rateLimited`!
        WinnelAutomationBridge.shared.resetRateLimiterForTesting()
        mainGate.setArmed(true)
        let blockerMut = Task { _ = try? await mainRepo.mutate { _ in } }
        await mainGate.requireEntered()
        let firstSaveTask = Task { @MainActor in
            await mainModel.automationSaveText("first-save-r11", intoStackNamed: nil)
        }
        // Let `firstSaveTask` acquire single-flight slot and queue on FIFO:
        for _ in 0..<200 where await mainRepo.queuedTransactionCount < 1 { try await Task.sleep(for: .milliseconds(5)) }
        let secondSaveOutcome = await mainModel.automationSaveText("second-save-r11", intoStackNamed: nil)
        if case .failure(let code, _) = secondSaveOutcome {
            XCTAssertEqual(code, .rateLimited, "Concurrent automation save must be rejected by single-flight guard")
        } else { XCTFail("Expected .rateLimited for concurrent automationSaveText, got \(secondSaveOutcome)") }
        mainGate.release()
        await blockerMut.value
        let firstSaveOutcome = await firstSaveTask.value
        if case .success = firstSaveOutcome {} else { XCTFail("Expected first save to succeed, got \(firstSaveOutcome)") }

        // 6c. Claude L5: Oversized snippet title (> 1024 B) rejected without echoing raw title!
        let hugeTitle = String(repeating: "S", count: 2_048)
        let preflightHuge = mainModel.preflightAutomationRunSnippet(named: hugeTitle)
        if case .failure(let code, let msg) = preflightHuge {
            XCTAssertEqual(code, .invalidArgument)
            XCTAssertLessThan(msg.count, 256, "Error message must not echo huge snippet title")
        } else { XCTFail("Expected .invalidArgument for oversized snippet title") }

        // 6d. Codex L1: Smart Collection immediately excludes an expired queue-only item even before async refresh finishes!
        let scPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("smart-col-expire-r11".utf8))])
        let scIng = try await mainRepo.ingest(scPayload, source: .init(), now: Date(), sessionIDs: [])
        let scItemID = try XCTUnwrap(scIng.state.lastUserCopyID)
        _ = try await mainRepo.mutate { state in
            if let i = state.items.firstIndex(where: { $0.id == scItemID }) {
                state.items[i].isPinned = true
                state.items[i].isRecent = false
                state.items[i].copiedAt = Date().addingTimeInterval(-3 * 86_400)
            }
        }
        let mg1 = mainModel.accessGeneration
        mainModel.retryStorage()
        for _ in 0..<200 where mainModel.accessGeneration == mg1 { try await Task.sleep(for: .milliseconds(5)) }
        for _ in 0..<200 where !mainModel.itemsForSmartCollection(mainSmartColID).contains(where: { $0.id == scItemID }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let scLive = try XCTUnwrap(mainModel.state.items.first(where: { $0.id == scItemID }))
        mainModel.queue = PasteQueue(entries: [.init(item: scLive, payload: scPayload)], now: Date())
        mainModel.togglePin(scItemID)
        await mainModel.waitForPendingMutations()
        // Even immediately after unpin (with clip still retained in `state.items` by active queue),
        // `itemsForSmartCollection` MUST NOT expose the expired queue-only entry!
        XCTAssertTrue(mainModel.state.items.contains(where: { $0.id == scItemID }))
        XCTAssertFalse(mainModel.itemsForSmartCollection(mainSmartColID).contains(where: { $0.id == scItemID }), "Smart Collections must exclude expired queue-only retained items")
        mainModel.cancelQueue()

        // 6e. Codex L2 + Claude L1:
        //     - L2: Successful initial journal write -> lock cancels manifest -> redundant retry failure MUST NOT raise `hasUnpersistedAutomationOptOut`!
        let l2Dir = try makeDirectory()
        let l2Gate = Wave3Gate()
        let l2Repo = try LibraryRepository(directory: l2Dir, provider: FixtureVaultKeys(), beforeMutation: { await l2Gate.waitIfArmed() })
        _ = try await l2Repo.load(now: Date())
        _ = try await l2Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.vaultLockEnabled = true
            state.settings.capturePaused = true
            state.settings.automationWriteEnabled = true
            state.settings.automationReadEnabled = false
        }
        let l2Auth = Wave3MockAuth(); l2Auth.nextResult = .authenticated
        let l2Model = AppModel(
            fixtureMode: true,
            repository: l2Repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r11l2.\(UUID().uuidString)")),
            deviceAuthenticator: l2Auth
        )
        let l2g0 = l2Model.accessGeneration
        l2Model.retryStorage()
        for _ in 0..<200 where l2Model.accessGeneration == l2g0 { try await Task.sleep(for: .milliseconds(5)) }
        await l2Model.unlockLibrary()
        l2Gate.setArmed(true)
        l2Model.updateSettings { $0.automationWriteEnabled = false } // Initial journal write SUCCEEDS!
        await l2Gate.requireEntered()
        // Now inject journal write failure BEFORE lock/shutdown: redundant retry must recognize `"write"` is ALREADY confirmed durable!
        AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
        l2Model.lockLibrary()
        l2Gate.release()
        await l2Model.waitForSettingsWrite()
        XCTAssertFalse(l2Model.hasUnpersistedAutomationOptOut, "Confirmed durable journal entry must NOT falsely raise hasUnpersistedAutomationOptOut on lock")
        AutomationRevocationJournal.testBeforeRenameHook = nil
        await l2Model.unlockLibrary()
        await l2Model.waitForSettingsWrite()

        //     - Claude L1: Failed journal removal on affirmative re-enable keeps `hasUnpersistedAutomationOptOut == false`,
        //       and reconciling once disk recovers retries `remove` cleanly and activates the committed ON capability!
        XCTAssertTrue(AutomationRevocationJournal.add([AutomationRevocationJournal.read, AutomationRevocationJournal.write], for: l2Dir))
        AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
        l2Model.updateSettings { $0.automationReadEnabled = true }
        await l2Model.waitForSettingsWrite()
        AutomationRevocationJournal.testBeforeRenameHook = nil
        XCTAssertFalse(l2Model.effectiveAutomationReadAuthorized)
        XCTAssertFalse(l2Model.hasUnpersistedAutomationOptOut, "Failed journal removal on re-enable must NOT show a false opt-out-not-saved warning")
        // Lock & unlock to trigger `reconcilePendingAutomationRevocationsIfPossible()` now that disk works:
        l2Model.lockLibrary()
        await l2Model.unlockLibrary()
        await l2Model.waitForSettingsWrite()
        XCTAssertTrue(l2Model.effectiveAutomationReadAuthorized, "Reconciliation must retry journal removal and activate committed ON capability")

        // 6f. Codex L3: Empty 0-byte `public.utf8-plain-text` and BOM-only `public.utf16-plain-text`
        //     fall through to valid fallback `public.text` in BOTH passive capture and Drop Shelf!
        let l3BoardName = "org.madeordinary.winnel.w3r11empty.\(UUID().uuidString)"
        let l3Board = NSPasteboard(name: .init(l3BoardName))
        let l3Reader = PasteboardSnapshotReader(name: l3BoardName)
        let emptyUTF8Item = NSPasteboardItem()
        emptyUTF8Item.setData(Data(), forType: .init("public.utf8-plain-text"))
        emptyUTF8Item.setData(Data("fallback-from-empty-utf8".utf8), forType: .init("public.text"))
        l3Board.clearContents()
        XCTAssertTrue(l3Board.writeObjects([emptyUTF8Item]))
        let emptyUTF8Cap = await l3Reader.read(
            policy: CapturePolicy(),
            source: .init(),
            excluded: [],
            previousForegroundID: nil,
            preflightPermission: .allowed,
            secretIgnore: .disabled
        )
        if case let .captured(capPayload, _) = emptyUTF8Cap {
            XCTAssertEqual(capPayload.plainText, "fallback-from-empty-utf8")
        } else { XCTFail("Expected fallback text when public.utf8-plain-text is 0 bytes, got \(emptyUTF8Cap)") }

        let bomOnlyProvider = NSItemProvider()
        bomOnlyProvider.registerDataRepresentation(forTypeIdentifier: UTType.utf16PlainText.identifier, visibility: .all) { cb in
            cb(Data([0xFF, 0xFE]), nil); return nil
        }
        bomOnlyProvider.registerDataRepresentation(forTypeIdentifier: UTType.text.identifier, visibility: .all) { cb in
            cb(Data("fallback-from-bom-only".utf8), nil); return nil
        }
        let bomOnlyDrop = await ExternalDropPayloadLoader.loadSingle(
            provider: bomOnlyProvider,
            captureByteLimit: 10_000,
            maxAllowedBudgetBytes: 10_000,
            secretIgnore: .disabled
        )
        if case .external(let dropPayload, _, _, _, _) = bomOnlyDrop.kind {
            XCTAssertEqual(dropPayload.plainText, "fallback-from-bom-only")
        } else { XCTFail("Expected fallback text when UTF-16 is BOM-only, got \(bomOnlyDrop.kind)") }
    }

    // MARK: - R12 Comprehensive Regressions (Codex H1, M1-M6, L1-L5 & Claude M1, L1-L3)

    @MainActor func testR12StaleRemovalOverrideUnrelatedEditOCRWithoutDropShelfSnippetEmptyFallbackOffMainOutboundShutdownObscureAndStackNameCap() async throws {
        // 1. Codex H1: Failed affirmative re-enable -> newer OFF while journal STILL fails -> lock cancels OFF ->
        //    journal recovers & unlock MUST NOT run stale removal retry or reopen automation Read!
        let h1Dir = try makeDirectory()
        let h1Gate = Wave3Gate()
        let h1Repo = try LibraryRepository(directory: h1Dir, provider: FixtureVaultKeys(), beforeMutation: { await h1Gate.waitIfArmed() })
        _ = try await h1Repo.load(now: Date())
        _ = try await h1Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.vaultLockEnabled = true
            state.settings.capturePaused = true
            state.settings.automationReadEnabled = false
        }
        let h1Auth = Wave3MockAuth(); h1Auth.nextResult = .authenticated
        let h1Model = AppModel(
            fixtureMode: true,
            repository: h1Repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r12h1.\(UUID().uuidString)")),
            deviceAuthenticator: h1Auth
        )
        let h1g0 = h1Model.accessGeneration
        XCTAssertTrue(AutomationRevocationJournal.add([AutomationRevocationJournal.read, AutomationRevocationJournal.write], for: h1Dir))
        h1Model.retryStorage()
        for _ in 0..<200 where h1Model.accessGeneration == h1g0 { try await Task.sleep(for: .milliseconds(5)) }
        await h1Model.unlockLibrary()
        await h1Model.waitForSettingsWrite()

        // Re-seed sibling journal with ["read", "write"] after startup cleanup (mirroring a persisted
        // opt-out awaiting removal) and fail removal during affirmative re-enable:
        XCTAssertTrue(AutomationRevocationJournal.add([AutomationRevocationJournal.read, AutomationRevocationJournal.write], for: h1Dir))
        AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
        h1Model.updateSettings { $0.automationReadEnabled = true }
        await h1Model.waitForSettingsWrite()
        XCTAssertFalse(h1Model.effectiveAutomationReadAuthorized)
        XCTAssertFalse(h1Model.hasUnpersistedAutomationOptOut)

        // Codex M3: An unrelated settings edit (`plainTextByDefault = true`) while journal removal is pending
        // MUST preserve committed `automationReadEnabled == true` on disk while keeping runtime closed!
        h1Model.updateSettings { $0.plainTextByDefault = true }
        await h1Model.waitForSettingsWrite()
        let afterUnrelatedDisk = (await h1Repo.currentSnapshot()).state.settings
        XCTAssertTrue(afterUnrelatedDisk.effectiveAutomationReadEnabled, "Unrelated settings edit MUST NOT undo a committed affirmative automation re-enable")
        XCTAssertFalse(h1Model.effectiveAutomationReadAuthorized, "Runtime access must stay closed while journal removal is still pending")

        // Codex H1: Now while journal STILL fails, toggle OFF while FIFO is blocked, then lock (canceling OFF)!
        h1Gate.setArmed(true)
        h1Model.updateSettings { $0.automationReadEnabled = false }
        await h1Gate.requireEntered()
        h1Model.lockLibrary()
        h1Gate.release()
        await h1Model.waitForSettingsWrite()
        // Restore journal I/O and unlock: stale removal retry MUST be invalidated and reconciliation MUST persist OFF!
        AutomationRevocationJournal.testBeforeRenameHook = nil
        await h1Model.unlockLibrary()
        await h1Model.waitForSettingsWrite()
        XCTAssertFalse(h1Model.effectiveAutomationReadAuthorized, "Newer OFF request MUST invalidate obsolete journal-removal retry")
        let afterH1Reconcile = (await h1Repo.currentSnapshot()).state.settings
        XCTAssertFalse(afterH1Reconcile.effectiveAutomationReadEnabled, "Encrypted manifest must reconcile OFF after newer opt-out")

        // 2. Codex M2: OCR Save Extracted Text as Clip MUST still succeed when Drop Shelf is DISABLED!
        let m2Dir = try makeDirectory()
        let m2Repo = try LibraryRepository(directory: m2Dir, provider: FixtureVaultKeys())
        _ = try await m2Repo.load(now: Date())
        _ = try await m2Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.dropShelfEnabled = false
        }
        // Valid 1x1 PNG + cached OCR text so `saveExtractedOCRTextAsClip` exercises the authorized `insertExplicit` path:
        let pngBytes = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="))
        let imgPayload = ClipPayload(representations: [.init(type: "public.png", data: pngBytes)])
        let imgIng = try await m2Repo.ingest(imgPayload, source: .init(), now: Date(), sessionIDs: [])
        let imgID = try XCTUnwrap(imgIng.state.lastUserCopyID)
        _ = try await m2Repo.mutate { state in
            if let i = state.items.firstIndex(where: { $0.id == imgID }) {
                state.items[i].ocrText = "OCR text with Drop Shelf disabled"
                state.items[i].ocrStatus = .completedWithText
            }
        }
        let m2Model = AppModel(
            fixtureMode: true,
            repository: m2Repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r12m2.\(UUID().uuidString)"))
        )
        let m2g0 = m2Model.accessGeneration
        m2Model.retryStorage()
        for _ in 0..<200 where m2Model.accessGeneration == m2g0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(m2Model.effectiveDropShelfEnabled)
        m2Model.saveExtractedOCRTextAsClip(
            "OCR text with Drop Shelf disabled",
            intoStackID: nil,
            requiringLiveSource: (id: imgID, fingerprint: imgPayload.fingerprint, occurrence: nil)
        )
        await m2Model.waitForPendingMutations()
        let afterOCRSave = (await m2Repo.currentSnapshot()).state
        XCTAssertTrue(
            afterOCRSave.items.contains(where: { $0.kind == .text && $0.textPreview.contains("OCR text with Drop Shelf disabled") }),
            "Disabling Drop Shelf MUST NOT block OCR Save Extracted Text as Clip"
        )

        // 3. Codex M4 + Claude L-3: Copy & Delete, Copy & Pin, and Queue Next (Copy) handle a 14 MiB
        //    generic-only `public.text` payload off `@MainActor` via canonical UTF-8 replacement (<= 20 MiB)!
        let m4Dir = try makeDirectory()
        let m4Repo = try LibraryRepository(directory: m4Dir, provider: FixtureVaultKeys())
        _ = try await m4Repo.load(now: Date())
        _ = try await m4Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.captureByteLimit = 20 * 1024 * 1024
        }
        let m4Board = NSPasteboard(name: .init("org.madeordinary.winnel.w3r12m4.\(UUID().uuidString)"))
        let m4Model = AppModel(fixtureMode: true, repository: m4Repo, pasteboard: m4Board)
        let big14 = Data(repeating: 0x4B, count: 14 * 1024 * 1024)
        let bigGeneric = ClipPayload(representations: [.init(type: "public.text", data: big14)])
        let bigIng1 = try await m4Repo.ingest(bigGeneric, source: .init(), now: Date(), sessionIDs: [])
        let bigID1 = try XCTUnwrap(bigIng1.state.lastUserCopyID)
        let m4g0 = m4Model.accessGeneration
        m4Model.retryStorage()
        for _ in 0..<200 where m4Model.accessGeneration == m4g0 { try await Task.sleep(for: .milliseconds(5)) }

        // 3a. Copy & Pin on 14 MiB generic text:
        m4Model.copyAndPinItem(bigID1, dismissPalette: false)
        await m4Model.waitForPendingMutations()
        await m4Model.waitForContentOperations()
        XCTAssertEqual(m4Board.data(forType: .init("public.utf8-plain-text"))?.count, big14.count, "Copy & Pin must publish canonical UTF-8 for 14 MiB generic text")

        // 3b. Queue Next (Copy) on 14 MiB generic text:
        let bigLive1 = try XCTUnwrap(m4Model.state.items.first(where: { $0.id == bigID1 }))
        m4Board.clearContents()
        m4Model.queue = PasteQueue(entries: [.init(item: bigLive1, payload: bigGeneric)], mode: .copy, now: Date())
        m4Model.nextInQueue()
        await m4Model.waitForContentOperations()
        XCTAssertEqual(m4Board.data(forType: .init("public.utf8-plain-text"))?.count, big14.count, "Queue Next must publish canonical UTF-8 for 14 MiB generic text")
        m4Model.cancelQueue()

        // 3c. Copy & Delete on 14 MiB generic text:
        let bigIng2 = try await m4Repo.ingest(ClipPayload(representations: [.init(type: "public.text", data: Data(repeating: 0x4C, count: 14 * 1024 * 1024))]), source: .init(), now: Date(), sessionIDs: [])
        let bigID2 = try XCTUnwrap(bigIng2.state.lastUserCopyID)
        let m4g1 = m4Model.accessGeneration
        m4Model.retryStorage()
        for _ in 0..<200 where m4Model.accessGeneration == m4g1 { try await Task.sleep(for: .milliseconds(5)) }
        m4Board.clearContents()
        m4Model.copyAndDeleteItem(bigID2, dismissPalette: false)
        await m4Model.waitForContentOperations()
        await m4Model.waitForPendingMutations()
        XCTAssertEqual(m4Board.data(forType: .init("public.utf8-plain-text"))?.count, big14.count, "Copy & Delete must publish canonical UTF-8 for 14 MiB generic text")
        XCTAssertFalse(m4Model.state.items.contains(where: { $0.id == bigID2 }))

        // 4. Codex M5: Snippet clipboard reader skips 0-byte `public.utf8-plain-text` and reads valid `public.text` fallback!
        let m5BoardName = "org.madeordinary.winnel.w3r12m5.\(UUID().uuidString)"
        let m5Board = NSPasteboard(name: .init(m5BoardName))
        let m5Reader = PasteboardSnapshotReader(name: m5BoardName)
        let emptyPrefItem = NSPasteboardItem()
        emptyPrefItem.setData(Data(), forType: .init("public.utf8-plain-text"))
        emptyPrefItem.setData(Data("snippet-fallback-r12".utf8), forType: .init("public.text"))
        m5Board.clearContents()
        XCTAssertTrue(m5Board.writeObjects([emptyPrefItem]))
        let snipRead = await m5Reader.readPlainTextForSnippet(
            expectedChangeCount: m5Board.changeCount,
            maxUTF8Bytes: 4_096,
            preflightPermission: .allowed
        )
        if case let .text(val, _) = snipRead {
            XCTAssertEqual(val, "snippet-fallback-r12", "Snippet reader must skip 0-byte UTF-8 and use valid public.text fallback")
        } else {
            XCTFail("Expected .text(\"snippet-fallback-r12\"), got \(snipRead)")
        }

        // 5. Codex M6 + Claude L-1: Synchronously obscure/redact content BEFORE awaiting a gated shutdown transaction
        //    when Library Lock is enabled, AND finalize cleanly (`returns false`) if `enterLockedState` journal retry succeeds!
        let m6Dir = try makeDirectory()
        let m6Gate = Wave3Gate()
        let m6Repo = try LibraryRepository(directory: m6Dir, provider: FixtureVaultKeys(), beforeMutation: { await m6Gate.waitIfArmed() })
        _ = try await m6Repo.load(now: Date())
        _ = try await m6Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.vaultLockEnabled = true
            state.settings.capturePaused = true
        }
        _ = try await m6Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("hide-before-shutdown-await".utf8))]), source: .init(), now: Date(), sessionIDs: [])
        let m6Auth = Wave3MockAuth(); m6Auth.nextResult = .authenticated
        let m6Model = AppModel(
            fixtureMode: true,
            repository: m6Repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r12m6.\(UUID().uuidString)")),
            deviceAuthenticator: m6Auth
        )
        var obscuredCount = 0
        m6Model.onObscureForShutdown = { obscuredCount += 1 }
        let m6g0 = m6Model.accessGeneration
        m6Model.retryStorage()
        for _ in 0..<200 where m6Model.accessGeneration == m6g0 { try await Task.sleep(for: .milliseconds(5)) }
        await m6Model.unlockLibrary()
        XCTAssertEqual(m6Model.state.items.count, 1)

        m6Gate.setArmed(true)
        let shutdownTask = Task { @MainActor in
            await m6Model.shutdown()
        }
        await m6Gate.requireEntered()
        // While shutdown's repository transaction is STILL blocked at `m6Gate`, UI MUST already be obscured & redacted!
        XCTAssertEqual(obscuredCount, 1, "shutdown() must synchronously call onObscureForShutdown before awaiting")
        XCTAssertTrue(m6Model.state.items.isEmpty, "shutdown() must synchronously redact @Published state before first await when Library Lock is enabled")
        m6Gate.release()
        await shutdownTask.value
        XCTAssertFalse(m6Model.shutdownNeedsQuitConfirmation)

        // 6. Codex L1: Oversized > 1024-byte `stackName` in `automationSaveText` rejected with constant message!
        let l1Dir = try makeDirectory()
        let l1Repo = try LibraryRepository(directory: l1Dir, provider: FixtureVaultKeys())
        _ = try await l1Repo.load(now: Date())
        _ = try await l1Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.automationWriteEnabled = true
        }
        let l1Model = AppModel(fixtureMode: true, repository: l1Repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r12l1.\(UUID().uuidString)")))
        let l1g0 = l1Model.accessGeneration
        l1Model.retryStorage()
        for _ in 0..<200 where l1Model.accessGeneration == l1g0 { try await Task.sleep(for: .milliseconds(5)) }
        let hugeStack = String(repeating: "X", count: 2_048)
        let hugeStackOutcome = await l1Model.automationSaveText("ok", intoStackNamed: hugeStack)
        if case .failure(let code, let msg) = hugeStackOutcome {
            XCTAssertEqual(code, .invalidArgument)
            XCTAssertLessThan(msg.count, 256, "Oversized stackName error must not echo raw input")
        } else {
            XCTFail("Expected .invalidArgument for >1024B stackName, got \(hugeStackOutcome)")
        }
    }

    // MARK: - R13 Comprehensive Regressions (Codex H1, M1–M7, L1–L3, N1–N2 + Claude L1/N1)

    @MainActor func testR13PostMutationDirSyncFailureReversedCompletionDisplayToggleAndShutdownRedaction() async throws {
        defer {
            AutomationRevocationJournal.testBeforeRenameHook = nil
            AutomationRevocationJournal.testSyncParentDirectoryHook = nil
        }

        // 1. Codex R13 H1 (BOTH post-unlink AND post-rename parent-dir fsync failures):
        //    Invalidating stale durability confirmation when removal fails AFTER filesystem mutation
        //    ensures a subsequent canceled OFF still sets `hasUnpersistedAutomationOptOut`, runs
        //    shutdown manifest fallback, and stays OFF across an isolated-process restart!
        for isPostRenameCase in [false, true] {
            // Codex H1's exact 5-step sequence (both post-unlink and post-rename dir-sync failures):
            // Step 1: Read ON -> OFF writes journal cleanly, manifest fails under recoverable vault failure -> Read stays ON in manifest & confirmed in journal!
            // Step 2: Re-enable Read while parent-dir fsync fails AFTER unlink (or rename) -> `.failedAfterMutation` invalidates confirmed!
            // Step 3: Unrelated edit retries removal while dir fsync still fails -> MUST NOT falsely accept already-empty/updated journal!
            // Step 4: Newer OFF fails journal write AND Library Lock cancels its manifest -> `hasUnpersistedAutomationOptOut == true`!
            // Step 5: Shutdown manifest fallback persists Read OFF -> isolated-process restart verifies Read stays OFF!
            let h1KeyBytes = Data((0..<32).map { UInt8(($0 + (isPostRenameCase ? 11 : 3)) & 0xFF) })
            let dir = try makeDirectory()
            final class H1FailBox: @unchecked Sendable {
                private let lock = NSLock()
                private var fail = false
                func set(_ v: Bool) { lock.withLock { fail = v } }
                var isFailing: Bool { lock.withLock { fail } }
            }
            let h1VaultFail = H1FailBox()
            do {
                let keys = StaticTestVaultKeys(bytes: h1KeyBytes)
                let gate = Wave3Gate()
                let repo = try LibraryRepository(
                    directory: dir,
                    provider: keys,
                    vaultFailureInjector: { _ in
                        if h1VaultFail.isFailing { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
                    },
                    beforeMutation: { await gate.waitIfArmed() }
                )
                _ = try await repo.load(now: Date())
                _ = try await repo.mutate { state in
                    state.settings.onboardingComplete = true
                    state.settings.vaultLockEnabled = true
                    state.settings.capturePaused = true
                    state.settings.automationReadEnabled = true
                    if isPostRenameCase { state.settings.automationWriteEnabled = true }
                }
                let auth = Wave3MockAuth(); auth.nextResult = .authenticated
                let model = AppModel(
                    fixtureMode: true,
                    repository: repo,
                    pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r13h1exact.\(UUID().uuidString)")),
                    deviceAuthenticator: auth
                )
                let g0 = model.accessGeneration
                model.retryStorage()
                for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
                await model.unlockLibrary()
                await model.waitForSettingsWrite()
                XCTAssertTrue(model.effectiveAutomationReadAuthorized)

                // Step 1: OFF writes sibling journal (succeeds -> confirmed!), while vault I/O fails manifest commit!
                h1VaultFail.set(true)
                model.updateSettings {
                    $0.automationReadEnabled = nil
                }
                await model.waitForSettingsWrite()
                h1VaultFail.set(false)
                if isPostRenameCase {
                    // Add a second capability (`"write"`) in the sibling journal so removing `"read"`
                    // in Step 2 rewrites `["read", "write"] -> ["write"]` via POSIX `rename` (rather
                    // than `unlink`) before parent-directory `fsync` fails!
                    XCTAssertTrue(AutomationRevocationJournal.add([AutomationRevocationJournal.write], for: dir))
                }
                XCTAssertEqual(
                    AutomationRevocationJournal.load(for: dir),
                    .loaded(isPostRenameCase ? [AutomationRevocationJournal.read, AutomationRevocationJournal.write] : [AutomationRevocationJournal.read])
                )
                XCTAssertFalse(model.hasUnpersistedAutomationOptOut, "Journal succeeded in Step 1 so opt-out is confirmed durable")
                // Clear recoverable `.actionFailed` banner by retrying? No — wait: vaultFailureInjector threw EIO which set recoveryMessage;
                // recover cleanly with `editsLocked == false` (note `.actionFailed` keeps `editsLocked == false`!).
                XCTAssertFalse(model.editsLocked)

                // Step 2: Re-enable Read while parent-directory fsync fails AFTER unlink (or rename)!
                AutomationRevocationJournal.testSyncParentDirectoryHook = { _ in false }
                model.updateSettings { $0.automationReadEnabled = true }
                await model.waitForSettingsWrite()
                XCTAssertFalse(model.effectiveAutomationReadAuthorized, "Post-mutation dir-sync failure must keep runtime closed")
                XCTAssertTrue(model.automationReadPendingJournalCleanup, "Must mark Read pending journal cleanup")
                XCTAssertTrue(model.automationReadDisplayEnabled, "M2: Display getter reflects saved ON preference")
                if isPostRenameCase {
                    XCTAssertEqual(AutomationRevocationJournal.load(for: dir), .loaded([AutomationRevocationJournal.write]))
                } else {
                    XCTAssertEqual(AutomationRevocationJournal.load(for: dir), .loaded([]))
                }

                // Step 3: Unrelated edit retries removal while dir-sync STILL fails -> MUST NOT accept empty/updated journal!
                model.updateSettings { $0.plainTextByDefault = true }
                await model.waitForSettingsWrite()
                XCTAssertFalse(model.effectiveAutomationReadAuthorized, "Already-empty / already-updated journal must NOT reconcile while dir-sync still fails")

                // Step 4: Newer OFF fails journal write AND Library Lock cancels its manifest write!
                AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
                gate.setArmed(true)
                model.updateSettings { $0.automationReadEnabled = nil }
                await gate.requireEntered()
                model.lockLibrary()
                gate.release()
                await model.waitForSettingsWrite()
                XCTAssertTrue(model.hasUnpersistedAutomationOptOut, "H1: Stale confirmation MUST be invalidated after post-mutation dir-sync failure (\(isPostRenameCase ? "post-rename" : "post-unlink"))")

                // Step 5: Shutdown persists Read OFF via authorized manifest fallback even while journal writes still fail!
                await model.shutdown()
                XCTAssertFalse(model.shutdownNeedsQuitConfirmation, "H1: Shutdown manifest fallback must persist Read OFF")
                AutomationRevocationJournal.testBeforeRenameHook = nil
                AutomationRevocationJournal.testSyncParentDirectoryHook = nil
            }
            // `repo` is now deallocated and vault flock is released -> run REAL isolated-process restart check!
            try runIsolatedJournalProcess(
                vaultDir: dir,
                keyBytes: h1KeyBytes,
                mode: "r13_post_mutation_read_off",
                expectedMarker: "WINNEL_R13_H1_RESTART_OK"
            )
        }

        // 2. Codex R13 M1 + M2 (and Claude R13 L1):
        //    (a) Reversed completion order using `beforeSettingsApply`: older OFF resuming AFTER newer ON's
        //        failed journal removal MUST NOT clear newer pending-removal generation or reopen runtime!
        //    (b) Switch-equivalent toggle OFF on pending-cleanup switch cancels activation cleanly!
        let m1Dir = try makeDirectory()
        let m1Repo = try LibraryRepository(directory: m1Dir, provider: FixtureVaultKeys())
        _ = try await m1Repo.load(now: Date())
        _ = try await m1Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.automationReadEnabled = true
        }
        let m1Model = AppModel(
            fixtureMode: true,
            repository: m1Repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r13m1.\(UUID().uuidString)"))
        )
        let m1g0 = m1Model.accessGeneration
        m1Model.retryStorage()
        for _ in 0..<200 where m1Model.accessGeneration == m1g0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(m1Model.effectiveAutomationReadAuthorized)

        let olderOffApplyGate = Wave3Gate()
        var applyHookCalls = 0
        m1Model.beforeSettingsApply = {
            applyHookCalls += 1
            if applyHookCalls == 1 {
                await olderOffApplyGate.waitIfArmed()
            }
        }
        // Issue older OFF (commits in FIFO, then suspends at `beforeSettingsApply`!)
        olderOffApplyGate.setArmed(true)
        m1Model.updateSettings { $0.automationReadEnabled = nil }
        await olderOffApplyGate.requireEntered()

        // While older OFF is suspended at `beforeSettingsApply`, fail journal removal (via dir-sync
        // failure so single-entry unlink removal fails too) and issue newer ON!
        AutomationRevocationJournal.testSyncParentDirectoryHook = { _ in false }
        m1Model.updateSettings { $0.automationReadEnabled = true }
        // Wait for newer ON to commit and finish `beforeSettingsApply` (call #2 passes immediately):
        for _ in 0..<200 where applyHookCalls < 2 || !m1Model.automationReadPendingJournalCleanup {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(m1Model.automationReadPendingJournalCleanup)
        XCTAssertTrue(m1Model.automationReadDisplayEnabled, "M2: Switch displays saved ON preference while cleanup is pending")
        XCTAssertFalse(m1Model.effectiveAutomationReadAuthorized, "M2: Runtime remains strictly denied until journal updates")

        // Now release older OFF from `beforeSettingsApply`: it MUST NOT wipe newer pending removal!
        olderOffApplyGate.release()
        await m1Model.waitForSettingsWrite()
        m1Model.beforeSettingsApply = nil
        XCTAssertFalse(m1Model.effectiveAutomationReadAuthorized, "M1: Older OFF resuming out of order MUST NOT reopen runtime Read authorization")
        XCTAssertTrue(m1Model.automationReadPendingJournalCleanup, "M1: Older OFF MUST NOT clear newer pending affirmative-removal generation")
        XCTAssertTrue(m1Model.automationReadDisplayEnabled)

        // Codex M2 / Claude L1: User toggles the ON switch OFF (switch-equivalent transition) -> cancels pending activation!
        XCTAssertTrue(m1Model.automationReadDisplayEnabled)
        let switchNextValue = !m1Model.automationReadDisplayEnabled
        XCTAssertFalse(switchNextValue)
        AutomationRevocationJournal.testSyncParentDirectoryHook = nil
        m1Model.updateSettings { $0.automationReadEnabled = switchNextValue ? true : nil }
        await m1Model.waitForSettingsWrite()
        XCTAssertFalse(m1Model.automationReadDisplayEnabled, "M2: Toggling OFF must immediately update display getter")
        XCTAssertFalse(m1Model.automationReadPendingJournalCleanup, "M2: Toggling OFF must cancel pending activation")
        XCTAssertFalse(m1Model.effectiveAutomationReadAuthorized)
        let m1DiskAfterCancel = (await m1Repo.currentSnapshot()).state.settings
        XCTAssertFalse(m1DiskAfterCancel.effectiveAutomationReadEnabled, "M2: Turning switch OFF must cancel saved ON preference on disk")

        // 3. Codex R13 M3: Shutdown cancellation rollback (`updateSettingsOnly(lastCommittedSettings)`)
        //    MUST NEVER republish private settings (Auto-Stack rules, custom ignore rules, excluded apps)
        //    after synchronous shutdown redaction while another shutdown operation remains gated!
        let m3Dir = try makeDirectory()
        let m3Gate = Wave3Gate()
        let m3Repo = try LibraryRepository(directory: m3Dir, provider: FixtureVaultKeys(), beforeMutation: { await m3Gate.waitIfArmed() })
        _ = try await m3Repo.load(now: Date())
        let m3StackSnap = try await m3Repo.mutate { state in
            let stackID = try state.createStack(name: "SecretProject", itemIDs: [])
            state.settings.onboardingComplete = true
            state.settings.vaultLockEnabled = true
            state.settings.retention = .ramOnly
            state.settings.capturePaused = true
            state.settings.excludedBundleIdentifiers = ["com.secret.vaultapp"]
            state.settings.customIgnoreRules = [
                ContentIgnoreRule(name: "SecretTokenRule", pattern: "PRIVATE_PREFIX_")
            ]
            state.settings.autoStackRules = [
                AutoStackRule(name: "SecretAutoRule", textContains: "confidential-project", targetStackID: stackID)
            ]
        }
        XCTAssertEqual(m3StackSnap.state.settings.effectiveAutoStackRules.count, 1)
        let m3Auth = Wave3MockAuth(); m3Auth.nextResult = .authenticated
        let m3Model = AppModel(
            fixtureMode: true,
            repository: m3Repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r13m3.\(UUID().uuidString)")),
            deviceAuthenticator: m3Auth
        )
        let m3g0 = m3Model.accessGeneration
        m3Model.retryStorage()
        for _ in 0..<200 where m3Model.accessGeneration == m3g0 { try await Task.sleep(for: .milliseconds(5)) }
        await m3Model.unlockLibrary()
        XCTAssertEqual(m3Model.state.settings.effectiveAutoStackRules.count, 1)

        var leakedPrivateSettingsAfterShutdown = false
        var observingShutdown = false
        let m3Sub = m3Model.$state.sink { published in
            guard observingShutdown else { return }
            if !published.settings.effectiveAutoStackRules.isEmpty
                || !published.settings.effectiveCustomIgnoreRules.isEmpty
                || !published.settings.excludedBundleIdentifiers.isEmpty {
                leakedPrivateSettingsAfterShutdown = true
            }
        }
        defer { m3Sub.cancel() }

        // Start a RAM-to-disk retention edit blocked in FIFO before authorization completes:
        m3Gate.setArmed(true)
        m3Model.updateSettings { $0.retention = .oneDay }
        await m3Gate.requireEntered()

        // Begin shutdown: synchronize explicitly on `onObscureForShutdown` (never relying on a
        // bare `Task.yield()`!) to observe synchronous shutdown redaction BEFORE releasing the
        // gated RAM-to-disk settings edit!
        var obscureEntered = false
        m3Model.onObscureForShutdown = { obscureEntered = true }
        observingShutdown = true
        let m3ShutdownTask = Task { @MainActor in await m3Model.shutdown() }
        for _ in 0..<200 where !obscureEntered { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(obscureEntered, "N1: shutdown() must synchronously signal onObscureForShutdown before awaiting")
        XCTAssertTrue(m3Model.state.settings.effectiveAutoStackRules.isEmpty)
        XCTAssertTrue(m3Model.state.settings.effectiveCustomIgnoreRules.isEmpty)
        XCTAssertTrue(m3Model.state.settings.excludedBundleIdentifiers.isEmpty)
        // Release the canceled RAM-to-disk settings edit (its `catch is CancellationError` calls `updateSettingsOnly(lastCommittedSettings)`!)
        m3Gate.release()
        await m3ShutdownTask.value
        XCTAssertFalse(leakedPrivateSettingsAfterShutdown, "M3: Rollback during shutdown MUST NEVER republish private settings after synchronous redaction")
        XCTAssertTrue(m3Model.state.settings.effectiveAutoStackRules.isEmpty)
        XCTAssertTrue(m3Model.state.settings.effectiveCustomIgnoreRules.isEmpty)
        XCTAssertTrue(m3Model.state.settings.excludedBundleIdentifiers.isEmpty)
    }

    @MainActor func testR13CopyPinEligibilityRevokedResumeQueueModeDragGateOffMainPasteOrderingAndPreAlertRecovery() async throws {
        defer {
            PasteboardService.ValidatedOutboundPayload.testSingleLineClassificationHook = nil
            AutomationRevocationJournal.testBeforeRenameHook = nil
            AutomationRevocationJournal.testSyncParentDirectoryHook = nil
        }

        // 1. Codex R13 M4 + M5 (strengthened per R14 L5 + L6):
        //    (a) Ordinary Copy & Copy & Delete MUST NOT publish an unsaved clip that expires during detached
        //        validation — driven purely by advancing a controllable clock (occurrence token UNCHANGED!),
        //        and Copy & Delete MUST preserve the source item!
        //    (b) Copy & Pin MUST NOT promote an expired unsaved clip in FIFO, AND MUST NOT publish an aged-out
        //        pinned clip that is unpinned and purged during detached validation (no swallowed barrier timeouts!).
        final class MutableClock: @unchecked Sendable {
            private let lock = NSLock()
            private var current: Date
            init(_ date: Date) { self.current = date }
            func now() -> Date { lock.withLock { current } }
            func set(_ date: Date) { lock.withLock { current = date } }
        }
        let baseNow = Date()
        let m4Dir = try makeDirectory()
        let m4Clock = MutableClock(baseNow)
        let m4Repo = try LibraryRepository(directory: m4Dir, provider: FixtureVaultKeys(), clock: { m4Clock.now() })
        _ = try await m4Repo.load(now: m4Clock.now())
        _ = try await m4Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.retention = .oneHour
        }
        let m4Board = NSPasteboard(name: .init("org.madeordinary.winnel.w3r13m4.\(UUID().uuidString)"))
        let m4Model = AppModel(
            fixtureMode: true,
            repository: m4Repo,
            pasteboard: m4Board,
            nowProvider: { m4Clock.now() }
        )

        // Seed unsaved clips copied at `baseNow - 3500s` (live at `baseNow`, expired at `baseNow + 200s` WITHOUT mutating `copiedAt`!):
        let nearlyExpired = baseNow.addingTimeInterval(-3500)
        let exp1 = try await m4Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("expiring-copy-1".utf8))]), source: .init(), now: nearlyExpired, sessionIDs: [])
        let expID1 = try XCTUnwrap(exp1.state.lastUserCopyID)
        let exp2 = try await m4Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("expiring-copy-del-2".utf8))]), source: .init(), now: nearlyExpired, sessionIDs: [])
        let expID2 = try XCTUnwrap(exp2.state.lastUserCopyID)
        let expiredUnsaved = try await m4Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("expired-pin-target".utf8))]), source: .init(), now: baseNow, sessionIDs: [])
        let expPinID = try XCTUnwrap(expiredUnsaved.state.lastUserCopyID)
        let agedPinnedIng = try await m4Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("aged-pinned-unpin-race".utf8))]), source: .init(), now: baseNow, sessionIDs: [])
        let agedPinnedID = try XCTUnwrap(agedPinnedIng.state.lastUserCopyID)
        _ = try await m4Repo.mutate { state in
            if let i = state.items.firstIndex(where: { $0.id == agedPinnedID }) {
                state.items[i].copiedAt = baseNow.addingTimeInterval(-7200)
                state.items[i].isPinned = true
            }
        }
        let m4g0 = m4Model.accessGeneration
        m4Model.retryStorage()
        for _ in 0..<200 where m4Model.accessGeneration == m4g0 { try await Task.sleep(for: .milliseconds(5)) }

        // 1a. M5: Copy & Pin refuses to promote an unsaved clip whose clock expires before FIFO commit!
        m4Clock.set(baseNow.addingTimeInterval(7200))
        m4Board.clearContents()
        m4Model.copyAndPinItem(expPinID, dismissPalette: false)
        await m4Model.waitForPendingMutations()
        await m4Model.waitForContentOperations()
        XCTAssertNil(m4Board.string(forType: .string), "M5: Copy & Pin must NOT write an expired unsaved clip")
        let afterExpPin = (await m4Repo.currentSnapshot()).state.items.first(where: { $0.id == expPinID })
        XCTAssertNotEqual(afterExpPin?.isPinned, true, "M5: Copy & Pin must NOT promote an expired unsaved clip into saved storage")
        m4Clock.set(baseNow)

        // Helper barrier inside off-main `ValidatedOutboundPayload` validation with explicit timeout failures (Codex R14 L6):
        final class ValidationBarrier: @unchecked Sendable {
            private let enteredGroup = DispatchGroup()
            private let releaseSem = DispatchSemaphore(value: 0)
            private let lock = NSLock()
            private var armed = false
            private var entered = false
            private var releaseTimedOut = false
            func arm() {
                lock.withLock {
                    armed = true
                    entered = false
                    releaseTimedOut = false
                    enteredGroup.enter()
                }
            }
            func onHook() {
                let shouldWait: Bool = lock.withLock {
                    guard armed, !entered else { return false }
                    entered = true
                    enteredGroup.leave()
                    return true
                }
                if shouldWait {
                    let waitRes = releaseSem.wait(timeout: .now() + 5)
                    if waitRes == .timedOut {
                        lock.withLock { releaseTimedOut = true }
                    }
                }
            }
            func waitUntilEntered(file: StaticString = #filePath, line: UInt = #line) async {
                let enteredOK: Bool = await withCheckedContinuation { cont in
                    DispatchQueue.global().async {
                        let res = self.enteredGroup.wait(timeout: .now() + 5)
                        cont.resume(returning: res == .success)
                    }
                }
                XCTAssertTrue(enteredOK, "ValidationBarrier timed out waiting for entry", file: file, line: line)
            }
            func release(file: StaticString = #filePath, line: UInt = #line) {
                let timedOut: Bool = lock.withLock {
                    armed = false
                    return releaseTimedOut
                }
                releaseSem.signal()
                XCTAssertFalse(timedOut, "ValidationBarrier timed out waiting for release (deadlock/swallowed timeout)", file: file, line: line)
            }
        }

        let barrier = ValidationBarrier()
        PasteboardService.ValidatedOutboundPayload.testSingleLineClassificationHook = { _ in barrier.onHook() }

        // 1b. M4 + R14 L5: Ordinary Copy freezes during detached validation while controllable clock crosses
        //     the 1-hour retention deadline with IDENTICAL `occurrenceToken` (zero mutation to `copiedAt`!)!
        let occBefore1 = try XCTUnwrap(m4Model.state.items.first(where: { $0.id == expID1 })?.occurrenceToken)
        m4Board.clearContents()
        barrier.arm()
        m4Model.copyItem(expID1, dismissPalette: false)
        await barrier.waitUntilEntered()
        m4Clock.set(baseNow.addingTimeInterval(200))
        XCTAssertEqual(m4Model.state.items.first(where: { $0.id == expID1 })?.occurrenceToken, occBefore1, "L5: Occurrence identity must stay identical while clock advances")
        barrier.release()
        await m4Model.waitForContentOperations()
        XCTAssertNil(m4Board.string(forType: .string), "M4: Ordinary Copy must NOT publish an unsaved clip that expired during detached validation")

        // 1c. M4 + R14 L5: Copy & Delete freezes during detached validation while controllable clock crosses
        //     the 1-hour retention deadline with IDENTICAL `occurrenceToken` — MUST NOT write clipboard AND MUST preserve source!
        m4Clock.set(baseNow)
        let occBefore2 = try XCTUnwrap(m4Model.state.items.first(where: { $0.id == expID2 })?.occurrenceToken)
        m4Board.clearContents()
        barrier.arm()
        m4Model.copyAndDeleteItem(expID2, dismissPalette: false)
        await barrier.waitUntilEntered()
        m4Clock.set(baseNow.addingTimeInterval(200))
        XCTAssertEqual(m4Model.state.items.first(where: { $0.id == expID2 })?.occurrenceToken, occBefore2, "L5: Occurrence identity must stay identical while clock advances")
        barrier.release()
        await m4Model.waitForContentOperations()
        await m4Model.waitForPendingMutations()
        XCTAssertNil(m4Board.string(forType: .string), "M4: Copy & Delete must NOT publish an unsaved clip that expired during detached validation")
        XCTAssertTrue(m4Model.state.items.contains(where: { $0.id == expID2 }), "L5: Rejected Copy & Delete must preserve the source item")

        // 1d. M5 + R14 L6: Copy & Pin on an aged-out pinned clip that gets unpinned & purged while detached
        //     validation is suspended — await unpin publication directly BEFORE releasing barrier (zero deadlock/timeout)!
        m4Clock.set(baseNow)
        m4Board.clearContents()
        barrier.arm()
        m4Model.copyAndPinItem(agedPinnedID, dismissPalette: false)
        await barrier.waitUntilEntered()
        m4Model.togglePin(agedPinnedID)
        for _ in 0..<200 where m4Model.state.items.contains(where: { $0.id == agedPinnedID }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(m4Model.state.items.contains(where: { $0.id == agedPinnedID }), "Aged-out clip should purge on unpin while Copy & Pin is stalled")
        barrier.release()
        await m4Model.waitForPendingMutations()
        await m4Model.waitForContentOperations()
        XCTAssertNil(m4Board.string(forType: .string), "M5: Copy & Pin must NOT publish an aged-out clip unpinned and purged during detached validation")
        XCTAssertNotEqual(m4Model.status, "Copied and pinned.", "M5: Must NOT report 'Copied and pinned.' for a purged item")
        PasteboardService.ValidatedOutboundPayload.testSingleLineClassificationHook = nil

        // 2. Codex R13 M6: Two independently gated FIFO operations:
        //    Capture-affecting settings edit temporarily pauses monitor -> automation Resume queues behind it ->
        //    settings settles -> Capture Control consent revoked before Resume authorizes -> monitor MUST stay `.active`!
        let m6Dir = try makeDirectory()
        let m6SettingsGate = Wave3Gate()
        let m6ResumeGate = Wave3Gate()
        final class MutationCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func next() -> Int { lock.withLock { count += 1; return count } }
            func reset() { lock.withLock { count = 0 } }
        }
        let m6Counter = MutationCounter()
        let m6Repo = try LibraryRepository(directory: m6Dir, provider: FixtureVaultKeys(), beforeMutation: {
            let idx = m6Counter.next()
            if idx == 1 { await m6SettingsGate.waitIfArmed() }
            if idx == 2 { await m6ResumeGate.waitIfArmed() }
        })
        _ = try await m6Repo.load(now: Date())
        let m6Setup = try await m6Repo.mutate { state in
            let sid = try state.createStack(name: "AutoTarget", itemIDs: [])
            state.settings.onboardingComplete = true
            state.settings.captureEnabled = true
            state.settings.capturePaused = false
            state.settings.automationControlEnabled = true
            state.settings.autoStackRules = [AutoStackRule(name: "Seed", textContains: "seed", targetStackID: sid)]
        }
        let m6StackID = try XCTUnwrap(m6Setup.state.stacks.first?.id)
        m6Counter.reset()
        let m6Model = AppModel(
            fixtureMode: true,
            repository: m6Repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r13m6.\(UUID().uuidString)")),
            monitorPermissionStatus: { .allowed }
        )
        let m6g0 = m6Model.accessGeneration
        m6Model.retryStorage()
        for _ in 0..<200 where m6Model.accessGeneration == m6g0 || !m6Model.status.contains("Storage reopened") {
            try await Task.sleep(for: .milliseconds(5))
        }
        m6Model.resumeCaptureFromUser()
        for _ in 0..<200 where m6Model.monitor.state != .active {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(m6Model.monitor.state, .active)

        m6Counter.reset()
        m6SettingsGate.setArmed(true)
        m6ResumeGate.setArmed(true)
        // Operation 1: Capture-affecting Auto-Stack rule edit temporarily pauses monitor:
        XCTAssertTrue(m6Model.addAutoStackRule(AutoStackRule(name: "Rule2", textContains: "needle2", targetStackID: m6StackID)))
        await m6SettingsGate.requireEntered()
        XCTAssertEqual(m6Model.monitor.state, .paused, "Settings edit should temporarily pause monitor")
        // Operation 2: Automation Resume queues behind Settings edit while monitor is temporarily paused:
        let resumeTask = Task { @MainActor in await m6Model.automationResumeCapture() }
        // Let settings edit finish and settle:
        m6SettingsGate.release()
        await m6ResumeGate.requireEntered()
        // Wait for settings edit to apply and settle while Resume is gated before its authorization check:
        await m6Model.waitForSettingsWrite()
        // Now revoke Capture Control consent BEFORE releasing Resume!
        m6Model.updateSettings { $0.automationControlEnabled = nil }
        m6ResumeGate.release()
        let resumeOutcome = await resumeTask.value
        await m6Model.waitForSettingsWrite()
        if case .failure(let code, _) = resumeOutcome {
            XCTAssertEqual(code, .consentDisabled, "Revoked automation Resume must fail with .consentDisabled")
        } else {
            XCTFail("Expected .consentDisabled for revoked automation Resume, got \(resumeOutcome)")
        }
        XCTAssertEqual(m6Model.monitor.state, .active, "M6: Revoked automation Resume MUST NOT leave an otherwise active capture monitor stuck paused")

        // 3. Codex R13 M7 + L2:
        //    (a) `setQueueMode` during stalled detached validation blocks obsolete dispatch in BOTH directions
        //        (Copy -> Paste AND Paste -> Copy)!
        //    (b) Large 14 MiB generic-only `public.text` Queue Paste executes `isSingleLineText` strictly off `@MainActor`!
        let m7Dir = try makeDirectory()
        let m7Repo = try LibraryRepository(directory: m7Dir, provider: FixtureVaultKeys())
        _ = try await m7Repo.load(now: Date())
        _ = try await m7Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.directPasteEnabled = true
            state.settings.captureByteLimit = 20 * 1024 * 1024
        }
        let m7Board = NSPasteboard(name: .init("org.madeordinary.winnel.w3r13m7.\(UUID().uuidString)"))
        let m7Model = AppModel(fixtureMode: true, repository: m7Repo, pasteboard: m7Board)
        let m7g0 = m7Model.accessGeneration
        m7Model.retryStorage()
        for _ in 0..<200 where m7Model.accessGeneration == m7g0 { try await Task.sleep(for: .milliseconds(5)) }

        let qPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("queue-mode-race".utf8))])
        let qItem = ClipboardItem(copiedAt: Date(), source: .init(), kind: .text, textPreview: "queue-mode-race", payloadByteCount: 64, fingerprint: qPayload.fingerprint)

        // 3a. Copy -> Paste during stalled validation:
        let m7BarrierA = ValidationBarrier()
        PasteboardService.ValidatedOutboundPayload.testSingleLineClassificationHook = { _ in m7BarrierA.onHook() }
        m7Board.clearContents()
        m7Model.queue = PasteQueue(entries: [.init(item: qItem, payload: qPayload)], mode: .copy, now: Date())
        m7BarrierA.arm()
        m7Model.nextInQueue()
        await m7BarrierA.waitUntilEntered()
        m7Model.setQueueMode(.paste)
        m7BarrierA.release()
        await m7Model.waitForContentOperations()
        XCTAssertNil(m7Board.string(forType: .string), "M7: Copy -> Paste mode change during validation must cancel obsolete Copy write")
        XCTAssertEqual(m7Model.queue?.position, 0, "M7: Queue must NOT advance under obsolete Copy mode")

        // 3b. Paste -> Copy during stalled validation:
        let m7BarrierB = ValidationBarrier()
        PasteboardService.ValidatedOutboundPayload.testSingleLineClassificationHook = { _ in m7BarrierB.onHook() }
        m7Board.clearContents()
        m7Model.queue = PasteQueue(entries: [.init(item: qItem, payload: qPayload)], mode: .paste, now: Date())
        m7BarrierB.arm()
        m7Model.nextInQueue()
        await m7BarrierB.waitUntilEntered()
        m7Model.setQueueMode(.copy)
        m7BarrierB.release()
        await m7Model.waitForContentOperations()
        XCTAssertNil(m7Board.string(forType: .string), "M7: Paste -> Copy mode change during validation must cancel obsolete Paste write")
        XCTAssertEqual(m7Model.queue?.position, 0, "M7: Queue must NOT advance under obsolete Paste mode")

        // 3c. L2: Large 14 MiB generic-only `public.text` Queue Paste verifies single-line classification runs OFF `@MainActor`!
        final class ThreadRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Bool] = []
            func record(_ isMain: Bool) { lock.withLock { values.append(isMain) } }
            func all() -> [Bool] { lock.withLock { values } }
        }
        let threadRecorder = ThreadRecorder()
        PasteboardService.ValidatedOutboundPayload.testSingleLineClassificationHook = { isMain in threadRecorder.record(isMain) }
        let big14Paste = Data(repeating: 0x50, count: 14 * 1024 * 1024)
        let bigGenericPaste = ClipPayload(representations: [.init(type: "public.text", data: big14Paste)])
        let bigPasteItem = ClipboardItem(copiedAt: Date(), source: .init(), kind: .text, textPreview: "big", payloadByteCount: big14Paste.count, fingerprint: bigGenericPaste.fingerprint)
        m7Board.clearContents()
        m7Model.queue = PasteQueue(entries: [.init(item: bigPasteItem, payload: bigGenericPaste)], mode: .paste, now: Date())
        m7Model.nextInQueue()
        await m7Model.waitForContentOperations()
        PasteboardService.ValidatedOutboundPayload.testSingleLineClassificationHook = nil
        let recordedThreads = threadRecorder.all()
        XCTAssertFalse(recordedThreads.isEmpty, "L2: Single-line classification must run during Queue Paste validation")
        XCTAssertTrue(recordedThreads.allSatisfy { $0 == false }, "L2: Single-line classification for 14 MiB Queue Paste must run strictly OFF @MainActor, saw \(recordedThreads)")
        XCTAssertEqual(m7Board.data(forType: .init("public.utf8-plain-text"))?.count, big14Paste.count, "L2: Large Queue Paste must publish canonical UTF-8 payload")
        m7Model.cancelQueue()

        // 4. Codex R13 L1 + R14 N1: Shutdown synchronously revokes outstanding ordinary drag providers BEFORE
        //    awaiting gated tasks; when shutdown pauses with genuine `shutdownNeedsQuitConfirmation == true`,
        //    Cancel Quit re-authorizes fresh drags while permanently keeping pre-shutdown drags revoked!
        let l1Dir = try makeDirectory()
        final class L1VaultFail: @unchecked Sendable {
            private let lock = NSLock()
            private var fail = false
            func set(_ v: Bool) { lock.withLock { fail = v } }
            var shouldFail: Bool { lock.withLock { fail } }
        }
        let l1Fail = L1VaultFail()
        let l1Gate = Wave3Gate()
        let l1Repo = try LibraryRepository(
            directory: l1Dir,
            provider: FixtureVaultKeys(),
            vaultFailureInjector: { _ in
                if l1Fail.shouldFail { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
            },
            beforeMutation: { await l1Gate.waitIfArmed() }
        )
        _ = try await l1Repo.load(now: Date())
        _ = try await l1Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.automationReadEnabled = true
        }
        _ = try await l1Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("drag-during-shutdown".utf8))]), source: .init(), now: Date(), sessionIDs: [])
        let l1Model = AppModel(fixtureMode: true, repository: l1Repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r13l1.\(UUID().uuidString)")))
        let l1g0 = l1Model.accessGeneration
        l1Model.retryStorage()
        for _ in 0..<200 where l1Model.accessGeneration == l1g0 { try await Task.sleep(for: .milliseconds(5)) }
        let l1Item = try XCTUnwrap(l1Model.state.items.first)
        let dragBeforeShutdown = l1Model.dragPayload(for: l1Item)
        XCTAssertFalse(dragBeforeShutdown.authorizedOutboundUTF8Data().isEmpty, "Drag payload authorized while unlocked")

        // Create a real unpersisted opt-out (both journal and vault fail) so shutdown genuinely yields
        // `shutdownNeedsQuitConfirmation == true` (unlocked, vaultLockEnabled == false)!
        AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
        l1Fail.set(true)
        l1Model.updateSettings { $0.automationReadEnabled = nil }
        await l1Model.waitForSettingsWrite()
        XCTAssertTrue(l1Model.hasUnpersistedAutomationOptOut)

        l1Gate.setArmed(true)
        let l1ShutdownTask = Task { @MainActor in await l1Model.shutdown() }
        await l1Gate.requireEntered()
        // While shutdown is STILL blocked at `l1Gate`, the pre-shutdown drag MUST ALREADY be revoked!
        XCTAssertTrue(dragBeforeShutdown.authorizedOutboundUTF8Data().isEmpty, "L1: Shutdown must synchronously revoke outstanding ordinary drag providers")
        XCTAssertFalse(dragBeforeShutdown.isValidLocalDrag)
        l1Gate.release()
        await l1ShutdownTask.value
        XCTAssertTrue(l1Model.shutdownNeedsQuitConfirmation, "N1: Cancel Quit must be exercised through a real pending-confirmation fixture")
        AutomationRevocationJournal.testBeforeRenameHook = nil
        l1Fail.set(false)
        // Cancel Quit when unlocked: fresh drag works, pre-shutdown drag stays permanently revoked!
        l1Model.cancelIncompleteShutdownForUserRetry()
        XCTAssertTrue(dragBeforeShutdown.authorizedOutboundUTF8Data().isEmpty, "L1: Pre-shutdown drag must stay revoked after Cancel Quit")
        let dragAfterCancel = l1Model.dragPayload(for: l1Item)
        XCTAssertFalse(dragAfterCancel.authorizedOutboundUTF8Data().isEmpty, "L1: Fresh drag after Cancel Quit must be authorized")

        // 5. Codex R13 L3: Two-item Drop Shelf batch `[A, B]` saved to History with identical `copiedAt`:
        //    `automationSearchClips(query: "", limit: 1)` AND `automationCopyLatestClip()` MUST agree on `B`!
        let l3Dir = try makeDirectory()
        let l3Repo = try LibraryRepository(directory: l3Dir, provider: FixtureVaultKeys())
        _ = try await l3Repo.load(now: Date())
        _ = try await l3Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.automationReadEnabled = true
            state.settings.automationClipboardEnabled = true
        }
        let l3Board = NSPasteboard(name: .init("org.madeordinary.winnel.w3r13l3.\(UUID().uuidString)"))
        let l3Model = AppModel(fixtureMode: true, repository: l3Repo, pasteboard: l3Board)
        let l3g0 = l3Model.accessGeneration
        l3Model.retryStorage()
        for _ in 0..<200 where l3Model.accessGeneration == l3g0 { try await Task.sleep(for: .milliseconds(5)) }
        let pA = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("batch-item-A".utf8))])
        let pB = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("batch-item-B".utf8))])
        XCTAssertTrue(l3Model.stageExternalPayloadToDropShelf(pA, serializedByteCount: try JSONEncoder().encode(pA).count, title: "A"))
        XCTAssertTrue(l3Model.stageExternalPayloadToDropShelf(pB, serializedByteCount: try JSONEncoder().encode(pB).count, title: "B"))
        l3Model.saveDropShelf(intoStackID: nil)
        await l3Model.waitForPendingMutations()
        let searchEmpty = await l3Model.automationSearchClips(query: "", limit: 1)
        let copyLatest = await l3Model.automationCopyLatestClip()
        guard case .success(let searchJSON) = searchEmpty,
              case .success(let copiedID) = copyLatest else {
            XCTFail("Expected both empty-query search and copy latest to succeed: \(searchEmpty) / \(copyLatest)")
            return
        }
        XCTAssertTrue(searchJSON.contains(copiedID), "L3: Empty-query automation search limit 1 and Copy Latest must return the exact same clip (B)")
        XCTAssertEqual(l3Board.string(forType: .string), "batch-item-B")

        // 6. Codex R13 N1: Dedicated pre-alert `enterLockedState` journal recovery regression!
        //    Unresolved Read opt-out -> earlier journal retries fail -> shutdown manifest fallback fails ->
        //    journal hook flips to succeeding specifically during pre-alert `enterLockedState` ->
        //    `shutdownNeedsQuitConfirmation == false`, journal persisted on disk with ["read"], and
        //    irreversible finalization runs cleanly!
        let n1Dir = try makeDirectory()
        final class CountingKeyProvider: VaultKeyProvider, @unchecked Sendable {
            private let inner = FixtureVaultKeys()
            private let lock = NSLock()
            private var clearCount = 0
            func clearCacheCalls() -> Int { lock.withLock { clearCount } }
            func key(createIfMissing: Bool) async throws -> Data? {
                await inner.key(createIfMissing: createIfMissing)
            }
            func clearCache() async {
                lock.withLock { clearCount += 1 }
                await inner.clearCache()
            }
        }
        final class VaultFailSwitch: @unchecked Sendable {
            private let lock = NSLock()
            private var fail = false
            func set(_ v: Bool) { lock.withLock { fail = v } }
            var shouldFail: Bool { lock.withLock { fail } }
        }
        let n1Keys = CountingKeyProvider()
        let n1VaultFail = VaultFailSwitch()
        let n1Gate = Wave3Gate()
        let n1Repo = try LibraryRepository(
            directory: n1Dir,
            provider: n1Keys,
            vaultFailureInjector: { _ in
                if n1VaultFail.shouldFail {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                }
            },
            beforeMutation: { await n1Gate.waitIfArmed() }
        )
        _ = try await n1Repo.load(now: Date())
        _ = try await n1Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.vaultLockEnabled = true
            state.settings.capturePaused = true
            state.settings.automationReadEnabled = true
        }
        let n1Auth = Wave3MockAuth(); n1Auth.nextResult = .authenticated
        let n1Model = AppModel(
            fixtureMode: true,
            repository: n1Repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r13n1.\(UUID().uuidString)")),
            deviceAuthenticator: n1Auth
        )
        let n1g0 = n1Model.accessGeneration
        n1Model.retryStorage()
        for _ in 0..<200 where n1Model.accessGeneration == n1g0 { try await Task.sleep(for: .milliseconds(5)) }
        await n1Model.unlockLibrary()
        await n1Model.waitForSettingsWrite()

        // Stage a Drop Shelf item so we can also prove irreversible finalization clears it!
        let finPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("finalize-check".utf8))])
        XCTAssertTrue(n1Model.stageExternalPayloadToDropShelf(
            finPayload,
            serializedByteCount: try JSONEncoder().encode(finPayload).count,
            title: "FinalizeCheck"
        ))
        XCTAssertEqual(n1Model.dropShelf.entries.count, 1)

        // Fail journal writes 1 (OFF request), 2 (shutdown pre-manifest retry), and 3 (shutdown post-manifest retry),
        // then SUCCEED on call 4 (specifically inside pre-alert `enterLockedState`!)!
        final class CallCountingJournalHook: @unchecked Sendable {
            private let lock = NSLock()
            private var calls = 0
            func shouldSucceed() -> Bool {
                lock.withLock {
                    calls += 1
                    return calls >= 4
                }
            }
            var count: Int { lock.withLock { calls } }
        }
        let n1Hook = CallCountingJournalHook()
        AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in n1Hook.shouldSucceed() }

        // Issue OFF while FIFO is blocked -> journal write #1 FAILS -> then fail vault commit so BOTH
        // the OFF write AND shutdown's manifest fallback fail while the model stays unlocked!
        n1Gate.setArmed(true)
        n1Model.updateSettings { $0.automationReadEnabled = nil }
        await n1Gate.requireEntered()
        n1VaultFail.set(true)
        n1Gate.release()
        await n1Model.waitForSettingsWrite()
        XCTAssertTrue(n1Model.hasUnpersistedAutomationOptOut, "N1: Opt-out must start unpersisted")
        XCTAssertFalse(n1Model.isLibraryLocked, "N1: Model must be unlocked entering shutdown so pre-alert enterLockedState runs")

        let clearCallsBeforeShutdown = n1Keys.clearCacheCalls()
        await n1Model.shutdown()
        AutomationRevocationJournal.testBeforeRenameHook = nil
        n1VaultFail.set(false)

        XCTAssertGreaterThanOrEqual(n1Hook.count, 4, "N1: Must reach pre-alert enterLockedState journal retry (attempt >= 4), got \(n1Hook.count)")
        XCTAssertTrue(n1Model.isLibraryLocked, "N1: Pre-alert enterLockedState must have engaged")
        XCTAssertFalse(n1Model.hasUnpersistedAutomationOptOut, "N1: Pre-alert journal recovery must clear unpersisted flag")
        XCTAssertFalse(n1Model.shutdownNeedsQuitConfirmation, "N1: Successful pre-alert journal recovery must eliminate quit confirmation")
        XCTAssertEqual(AutomationRevocationJournal.load(for: n1Dir), .loaded([AutomationRevocationJournal.read]), "N1: Pre-alert journal recovery must persist ['read'] on disk")
        XCTAssertGreaterThan(n1Keys.clearCacheCalls(), clearCallsBeforeShutdown, "N1: Irreversible finalization must clear cached vault key after pre-alert recovery succeeds")
    }

    // MARK: - R14 Comprehensive Regressions (Codex H1, M1–M6, L1, L2, L8 + Claude L1/L2/N4)

    @MainActor func testR14StorageRetryJournalPromotionOptimisticRetentionQueueComboDragSnippetAndIdleReconcile() async throws {
        defer {
            AutomationRevocationJournal.testBeforeRenameHook = nil
            AutomationRevocationJournal.testSyncParentDirectoryHook = nil
            PasteboardService.ValidatedOutboundPayload.testSingleLineClassificationHook = nil
            WinnelItemDragID.AccessGate.shared.setNowProviderForTesting(nil)
        }

        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Date
            init(_ d: Date) { self.value = d }
            func now() -> Date { lock.withLock { value } }
            func set(_ d: Date) { lock.withLock { value = d } }
        }
        final class BoolSwitch: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set(_ v: Bool) { lock.withLock { value = v } }
            var isOn: Bool { lock.withLock { value } }
        }
        final class IntCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func inc() { lock.withLock { count += 1 } }
            func value() -> Int { lock.withLock { count } }
        }

        // 1. Codex R14 H1: OFF renames journal cleanly, parent-directory fsync fails AND vault fails ->
        //    Storage Retry (`retryStorage()`) reloads vault (leaving library locked) -> MUST NOT falsely
        //    confirm undurable journal -> locked `shutdown()` persists Read OFF directly into encrypted
        //    manifest -> isolated-process restart verifies manifest itself is OFF before unlock!
        let h1Dir = try makeDirectory()
        let h1KeyBytes = Data((0..<32).map { UInt8(($0 + 23) & 0xFF) })
        do {
            let h1Fail = BoolSwitch()
            let h1Repo = try LibraryRepository(
                directory: h1Dir,
                provider: StaticTestVaultKeys(bytes: h1KeyBytes),
                vaultFailureInjector: { _ in
                    if h1Fail.isOn { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
                }
            )
            _ = try await h1Repo.load(now: Date())
            _ = try await h1Repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.vaultLockEnabled = true
                state.settings.capturePaused = true
                state.settings.automationReadEnabled = true
            }
            let h1Auth = Wave3MockAuth(); h1Auth.nextResult = .authenticated
            let h1Model = AppModel(
                fixtureMode: true,
                repository: h1Repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r14h1.\(UUID().uuidString)")),
                deviceAuthenticator: h1Auth
            )
            let g0 = h1Model.accessGeneration
            h1Model.retryStorage()
            for _ in 0..<200 where h1Model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
            await h1Model.unlockLibrary()
            await h1Model.waitForSettingsWrite()
            XCTAssertTrue(h1Model.effectiveAutomationReadAuthorized)

            // Step 2: OFF renames journal cleanly, then parent-dir fsync fails AND vault write fails!
            AutomationRevocationJournal.testSyncParentDirectoryHook = { _ in false }
            h1Fail.set(true)
            h1Model.updateSettings { $0.automationReadEnabled = nil }
            await h1Model.waitForSettingsWrite()
            h1Fail.set(false)
            XCTAssertEqual(AutomationRevocationJournal.load(for: h1Dir), .loaded([AutomationRevocationJournal.read]), "Journal file is visible on disk even though parent dir fsync failed")
            XCTAssertTrue(h1Model.hasUnpersistedAutomationOptOut, "H1: Dir-sync failure must leave opt-out unpersisted")

            // Step 3: Storage Retry reloads vault and leaves library locked — MUST preserve unpersisted flag!
            let g1 = h1Model.accessGeneration
            h1Model.retryStorage()
            for _ in 0..<200 where h1Model.accessGeneration == g1 { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(h1Model.isLibraryLocked, "H1: Storage Retry leaves vault-locked library locked")
            XCTAssertTrue(h1Model.hasUnpersistedAutomationOptOut, "H1: Same-process Storage Retry MUST NOT falsely confirm an undurable journal")

            // Step 4: Locked quit while dir-sync STILL fails -> shutdown MUST run manifest fallback and write Read OFF!
            await h1Model.shutdown()
            XCTAssertFalse(h1Model.shutdownNeedsQuitConfirmation, "H1: Shutdown manifest fallback must persist Read OFF")
            let manifestAfterShutdown = (await h1Repo.currentSnapshot()).state.settings
            XCTAssertFalse(manifestAfterShutdown.effectiveAutomationReadEnabled, "H1: Encrypted manifest itself must have Read OFF before restart")
            AutomationRevocationJournal.testSyncParentDirectoryHook = nil
        }
        try runIsolatedJournalProcess(
            vaultDir: h1Dir,
            keyBytes: h1KeyBytes,
            mode: "r13_post_mutation_read_off",
            expectedMarker: "WINNEL_R13_H1_RESTART_OK"
        )

        // 2. Codex R14 M1 + L1 + L8 (and Claude L1/N4):
        //    (a) Pre-mutation journal removal failure + Storage Retry MUST preserve committed ON preference
        //        (NOT reverse it to OFF!), and `retryAutomationJournalReconciliation()` recovers cleanly!
        //    (b) Ordinary settings edit when all capabilities are OFF performs ZERO dir-fsync calls!
        let m1Dir = try makeDirectory()
        let m1Repo = try LibraryRepository(directory: m1Dir, provider: FixtureVaultKeys())
        _ = try await m1Repo.load(now: Date())
        _ = try await m1Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
        }
        let m1Model = AppModel(
            fixtureMode: true,
            repository: m1Repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r14m1.\(UUID().uuidString)"))
        )
        let m1g0 = m1Model.accessGeneration
        m1Model.retryStorage()
        for _ in 0..<200 where m1Model.accessGeneration == m1g0 { try await Task.sleep(for: .milliseconds(5)) }

        // 2a. L8 / Claude L1: Ordinary settings edit with all 4 capabilities OFF triggers ZERO dir-fsync calls!
        let fsyncCounter = IntCounter()
        AutomationRevocationJournal.testSyncParentDirectoryHook = { _ in
            fsyncCounter.inc()
            return true
        }
        m1Model.updateSettings { $0.plainTextByDefault = true }
        await m1Model.waitForSettingsWrite()
        XCTAssertEqual(fsyncCounter.value(), 0, "L8: Ordinary settings edit with all automation OFF must perform zero journal dir-fsync calls")
        AutomationRevocationJournal.testSyncParentDirectoryHook = nil

        // 2b. M1 + L1: Seed journal `["read", "write"]` while Read is OFF, affirmatively re-enable Read
        //     with `testBeforeRenameHook = false` (fails BEFORE mutation so `"read"` stays in journal!),
        //     then run `retryStorage()` -> committed ON preference MUST NOT be reversed to OFF!
        XCTAssertTrue(AutomationRevocationJournal.add([AutomationRevocationJournal.read, AutomationRevocationJournal.write], for: m1Dir))
        let m1ModelB = AppModel(
            fixtureMode: true,
            repository: m1Repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r14m1b.\(UUID().uuidString)"))
        )
        let m1bg0 = m1ModelB.accessGeneration
        m1ModelB.retryStorage()
        for _ in 0..<200 where m1ModelB.accessGeneration == m1bg0 { try await Task.sleep(for: .milliseconds(5)) }
        await m1ModelB.waitForSettingsWrite()
        // Re-seed journal `["read", "write"]` and affirmatively re-enable Read while rename fails BEFORE mutation!
        XCTAssertTrue(AutomationRevocationJournal.add([AutomationRevocationJournal.read, AutomationRevocationJournal.write], for: m1Dir))
        _ = try await m1Repo.mutate { $0.settings.automationReadEnabled = true }
        let m1ModelC = AppModel(
            fixtureMode: true,
            repository: m1Repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.w3r14m1c.\(UUID().uuidString)"))
        )
        // Hydrated `confirmed = ["read","write"]`, `revokedAt = 0`; now fail rename before mutation and affirmatively enable Read!
        AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
        m1ModelC.updateSettings { $0.automationReadEnabled = true }
        await m1ModelC.waitForSettingsWrite()
        XCTAssertTrue(m1ModelC.automationReadPendingJournalCleanup, "M1: Pre-rename failure must leave Read pending journal cleanup")
        XCTAssertFalse(m1ModelC.effectiveAutomationReadAuthorized)

        // Now run `retryStorage()` while `"read"` is STILL in the on-disk journal!
        let m1cg0 = m1ModelC.accessGeneration
        m1ModelC.retryStorage()
        for _ in 0..<200 where m1ModelC.accessGeneration == m1cg0 { try await Task.sleep(for: .milliseconds(5)) }
        await m1ModelC.waitForSettingsWrite()
        let diskAfterRetry = (await m1Repo.currentSnapshot()).state.settings
        XCTAssertTrue(diskAfterRetry.effectiveAutomationReadEnabled, "M1: Storage Retry MUST NOT reverse committed ON preference to OFF")
        XCTAssertTrue(m1ModelC.automationReadPendingJournalCleanup, "M1: Pending affirmative-removal generation must survive Storage Retry")
        XCTAssertFalse(m1ModelC.effectiveAutomationReadAuthorized)

        // Clear transient failure and invoke `retryAutomationJournalReconciliation()` (L1 / Claude N4)!
        AutomationRevocationJournal.testBeforeRenameHook = nil
        m1ModelC.retryAutomationJournalReconciliation()
        XCTAssertFalse(m1ModelC.automationReadPendingJournalCleanup, "L1: Retry reconciliation must clear pending cleanup")
        XCTAssertTrue(m1ModelC.effectiveAutomationReadAuthorized, "L1: Read must activate once journal reconciliation succeeds")

        // 3. Codex R14 M2 + R15 Test Weakness #2: Copy & Pin, `pinItem`, `setPinned`, `createStack`,
        //    AND `addItems` MUST abort at `.beforeManifestRename` if the unsaved clip expires during save,
        //    with verified rename-hook invocation and reopened persistence check!
        let m2Base = Date()
        let m2Clock = ClockBox(m2Base)
        let m2AdvanceOnRename = BoolSwitch()
        let m2RenameHits = IntCounter()
        let m2Dir = try makeDirectory()
        let m2Keys = FixtureVaultKeys()
        let m2Repo = try LibraryRepository(
            directory: m2Dir,
            provider: m2Keys,
            vaultFailureInjector: { stage in
                if stage == .beforeManifestRename && m2AdvanceOnRename.isOn {
                    m2RenameHits.inc()
                    m2Clock.set(m2Base.addingTimeInterval(200))
                }
            },
            clock: { m2Clock.now() }
        )
        _ = try await m2Repo.load(now: m2Base)
        let m2TargetSnap = try await m2Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.retention = .oneHour
            _ = try state.createStack(name: "ExistingTarget", itemIDs: [])
        }
        let m2TargetStackID = try XCTUnwrap(m2TargetSnap.state.stacks.first(where: { $0.name == "ExistingTarget" })?.id)
        let m2Almost = m2Base.addingTimeInterval(-3500)
        let m2Ing1 = try await m2Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("m2-copy-pin".utf8))]), source: .init(), now: m2Almost, sessionIDs: [])
        let m2ID1 = try XCTUnwrap(m2Ing1.state.lastUserCopyID)
        let m2Ing2 = try await m2Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("m2-ord-pin".utf8))]), source: .init(), now: m2Almost, sessionIDs: [])
        let m2ID2 = try XCTUnwrap(m2Ing2.state.lastUserCopyID)
        let m2Ing3 = try await m2Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("m2-set-pinned".utf8))]), source: .init(), now: m2Almost, sessionIDs: [])
        let m2ID3 = try XCTUnwrap(m2Ing3.state.lastUserCopyID)
        let m2Ing4 = try await m2Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("m2-create-stack".utf8))]), source: .init(), now: m2Almost, sessionIDs: [])
        let m2ID4 = try XCTUnwrap(m2Ing4.state.lastUserCopyID)
        let m2Ing5 = try await m2Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("m2-add-items".utf8))]), source: .init(), now: m2Almost, sessionIDs: [])
        let m2ID5 = try XCTUnwrap(m2Ing5.state.lastUserCopyID)
        let m2Board = NSPasteboard(name: .init("org.madeordinary.winnel.w3r14m2.\(UUID().uuidString)"))
        let m2Model = AppModel(fixtureMode: true, repository: m2Repo, pasteboard: m2Board, nowProvider: { m2Clock.now() })
        let m2g0 = m2Model.accessGeneration
        m2Model.retryStorage()
        for _ in 0..<200 where m2Model.accessGeneration == m2g0 { try await Task.sleep(for: .milliseconds(5)) }

        // 3a. Copy & Pin expires right at `.beforeManifestRename`: MUST NOT promote or write clipboard!
        m2AdvanceOnRename.set(true)
        m2Board.clearContents()
        let hitsBefore1 = m2RenameHits.value()
        m2Model.copyAndPinItem(m2ID1, dismissPalette: false)
        await m2Model.waitForPendingMutations()
        await m2Model.waitForContentOperations()
        XCTAssertGreaterThan(m2RenameHits.value(), hitsBefore1, "M2: Copy & Pin must have exercised .beforeManifestRename hook")
        XCTAssertNil(m2Board.string(forType: .string), "M2: Copy & Pin must abort if clip expires before manifest rename")
        let m2Snap1 = await m2Repo.currentSnapshot()
        let m2Item1 = try XCTUnwrap(m2Snap1.state.items.first(where: { $0.id == m2ID1 }))
        XCTAssertFalse(m2Item1.isPinned, "M2: Expired clip must NOT be pinned on disk")

        // 3b. Ordinary `pinItem`, `setPinned`, `createStack`, and `addItems` expire right at `.beforeManifestRename`:
        m2Clock.set(m2Base)
        let hitsBefore2 = m2RenameHits.value()
        m2Model.pinItem(m2ID2)
        await m2Model.waitForPendingMutations()
        XCTAssertGreaterThan(m2RenameHits.value(), hitsBefore2, "M2: pinItem must exercise .beforeManifestRename hook")
        let m2Snap2 = await m2Repo.currentSnapshot()
        let m2Item2 = try XCTUnwrap(m2Snap2.state.items.first(where: { $0.id == m2ID2 }))
        XCTAssertFalse(m2Item2.isPinned, "M2: Ordinary pinItem must NOT promote clip that expires before manifest rename")

        m2Clock.set(m2Base)
        let hitsBefore3 = m2RenameHits.value()
        m2Model.setPinned(m2ID3, true)
        await m2Model.waitForPendingMutations()
        XCTAssertGreaterThan(m2RenameHits.value(), hitsBefore3, "M2: setPinned must exercise .beforeManifestRename hook")
        let m2Snap3 = await m2Repo.currentSnapshot()
        let m2Item3 = try XCTUnwrap(m2Snap3.state.items.first(where: { $0.id == m2ID3 }))
        XCTAssertFalse(m2Item3.isPinned, "M2: setPinned must NOT promote clip that expires before manifest rename")

        m2Clock.set(m2Base)
        let hitsBefore4 = m2RenameHits.value()
        m2Model.selectedIDs = [m2ID4]; m2Model.selectionOrder = [m2ID4]
        m2Model.createStack(name: "ExpiredPromoteStack")
        await m2Model.waitForPendingMutations()
        XCTAssertGreaterThan(m2RenameHits.value(), hitsBefore4, "M2: createStack must exercise .beforeManifestRename hook")
        let m2Snap4 = await m2Repo.currentSnapshot()
        XCTAssertFalse(m2Snap4.state.stacks.contains(where: { $0.name == "ExpiredPromoteStack" }), "M2: createStack must NOT promote expiring clip")

        m2Clock.set(m2Base)
        let hitsBefore5 = m2RenameHits.value()
        m2Model.addItems([m2ID5], toStack: m2TargetStackID)
        await m2Model.waitForPendingMutations()
        XCTAssertGreaterThan(m2RenameHits.value(), hitsBefore5, "M2: addItems must exercise .beforeManifestRename hook")
        let m2Snap5 = await m2Repo.currentSnapshot()
        let m2TargetAfter = try XCTUnwrap(m2Snap5.state.stacks.first(where: { $0.id == m2TargetStackID }))
        XCTAssertTrue(m2TargetAfter.memberships.isEmpty, "M2: addItems must NOT promote expiring clip into stack")
        m2AdvanceOnRename.set(false)
        // Verify persisted disk state by reloading at `m2Base` (proving none of the 5 promotions persisted on disk!):
        let m2Reloaded = try await m2Repo.load(now: m2Base)
        XCTAssertFalse(m2Reloaded.state.items.contains(where: { [m2ID1, m2ID2, m2ID3, m2ID4, m2ID5].contains($0.id) && $0.isPinned }))
        XCTAssertFalse(m2Reloaded.state.stacks.contains(where: { $0.name == "ExpiredPromoteStack" }))
        XCTAssertEqual(m2Reloaded.state.stacks.first(where: { $0.id == m2TargetStackID })?.memberships.count, 0)

        // 4. Codex R14 M3 + M4 + M5:
        //    (a) M3: Uncommitted optimistic retention (1h -> 7d) MUST NOT allow expired clip to be copied!
        //    (b) M4: Expired unsaved clip (before maintenance tick) MUST be rejected by `startQueue`,
        //        `prepareCombination` / `copyCombination`, AND `exportSelection`!
        //    (c) M5: Ordinary `WinnelItemDragID` revokes on expiry AND on lifecycle suspension without Library Lock!
        let m3Base = Date()
        let m3Clock = ClockBox(m3Base)
        let m3Dir = try makeDirectory()
        let m3Gate = Wave3Gate()
        let m3Repo = try LibraryRepository(
            directory: m3Dir,
            provider: FixtureVaultKeys(),
            beforeMutation: { await m3Gate.waitIfArmed() },
            clock: { m3Clock.now() }
        )
        _ = try await m3Repo.load(now: m3Base)
        _ = try await m3Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.retention = .oneHour
        }
        let m3Almost = m3Base.addingTimeInterval(-3500)
        let m3Ing = try await m3Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("optimistic-retention-clip".utf8))]), source: .init(), now: m3Almost, sessionIDs: [])
        let m3ID = try XCTUnwrap(m3Ing.state.lastUserCopyID)
        let m3Board = NSPasteboard(name: .init("org.madeordinary.winnel.w3r14m3.\(UUID().uuidString)"))
        let m3Model = AppModel(fixtureMode: true, repository: m3Repo, pasteboard: m3Board, nowProvider: { m3Clock.now() })
        let m3g0 = m3Model.accessGeneration
        m3Model.retryStorage()
        for _ in 0..<200 where m3Model.accessGeneration == m3g0 { try await Task.sleep(for: .milliseconds(5)) }

        // 4a. M3: Start Copy (stalled in validation), start optimistic 1h -> 7d retention edit (held in FIFO),
        //     advance clock past 1h deadline (occurrence UNCHANGED!) -> Copy MUST refuse!
        final class R14Barrier: @unchecked Sendable {
            private let enteredGroup = DispatchGroup()
            private let releaseSem = DispatchSemaphore(value: 0)
            private let lock = NSLock()
            private var armed = false
            private var entered = false
            private var releaseSucceeded = false
            func arm() { lock.withLock { armed = true; entered = false; releaseSucceeded = false; enteredGroup.enter() } }
            func hit() {
                let wait: Bool = lock.withLock {
                    guard armed, !entered else { return false }
                    entered = true; enteredGroup.leave(); return true
                }
                if wait {
                    let ok = releaseSem.wait(timeout: .now() + 5) == .success
                    lock.withLock { releaseSucceeded = ok }
                }
            }
            func assertReleasedCleanly() {
                XCTAssertTrue(lock.withLock { releaseSucceeded }, "R14Barrier release wait must NOT time out")
            }
            func waitEntered() async {
                let ok: Bool = await withCheckedContinuation { c in
                    DispatchQueue.global().async { c.resume(returning: self.enteredGroup.wait(timeout: .now() + 5) == .success) }
                }
                XCTAssertTrue(ok, "R14Barrier waitEntered timed out")
            }
            func release() { lock.withLock { armed = false }; releaseSem.signal() }
        }
        let m3Barrier = R14Barrier()
        PasteboardService.ValidatedOutboundPayload.testSingleLineClassificationHook = { _ in m3Barrier.hit() }
        let m3Occ = try XCTUnwrap(m3Model.state.items.first(where: { $0.id == m3ID })?.occurrenceToken)
        m3Board.clearContents()
        m3Barrier.arm()
        m3Model.copyItem(m3ID, dismissPalette: false)
        await m3Barrier.waitEntered()

        // Hold optimistic 7-day retention change before FIFO commit:
        m3Gate.setArmed(true)
        m3Model.updateSettings { $0.retention = .sevenDays }
        await m3Gate.requireEntered()
        XCTAssertEqual(m3Model.state.settings.retention, .sevenDays, "Optimistic retention is 7d while committed is still 1h")

        // Advance clock past committed 1h deadline without changing occurrence!
        m3Clock.set(m3Base.addingTimeInterval(200))
        XCTAssertEqual(m3Model.state.items.first(where: { $0.id == m3ID })?.occurrenceToken, m3Occ)
        m3Barrier.release()
        await m3Model.waitForContentOperations()
        m3Barrier.assertReleasedCleanly()
        XCTAssertNil(m3Board.string(forType: .string), "M3: Final eligibility check MUST NOT trust uncommitted longer retention (1h -> 7d)")
        PasteboardService.ValidatedOutboundPayload.testSingleLineClassificationHook = nil
        // Cancel/release pending 7d edit cleanly by switching back to 1h:
        m3Gate.release()
        await m3Model.waitForSettingsWrite()
        m3Model.updateSettings { $0.retention = .oneHour }
        await m3Model.waitForSettingsWrite()

        // 4b. M4: Expired unsaved clip rejected by `startQueue`, `prepareCombination` / `copyCombination`, AND `exportSelection`!
        //     (`m3Clock` is at `m3Base + 200`, so `m3ID` copied at `m3Base - 3500` is past 1h retention while still in `m3Model.state.items`!)
        //     Re-seed a fresh clip live at `m3Base` so we can also test already-prepared combination expiring before `copyCombination`!
        m3Clock.set(m3Base)
        let m4Ing = try await m3Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("combo-queue-export-exp".utf8))]), source: .init(), now: m3Almost, sessionIDs: [])
        let m4ExpID = try XCTUnwrap(m4Ing.state.lastUserCopyID)
        let m3g1 = m3Model.accessGeneration
        m3Model.retryStorage()
        for _ in 0..<200 where m3Model.accessGeneration == m3g1 { try await Task.sleep(for: .milliseconds(5)) }

        // Prepare combination WHILE live at `m3Base`, then advance clock past 1h deadline BEFORE `copyCombination`!
        m3Model.selectedIDs = [m4ExpID]
        m3Model.selectionOrder = [m4ExpID]
        let comboToken = m3Model.prepareCombination(format: .newline)
        await m3Model.waitForContentOperations()
        XCTAssertFalse(m3Model.combinationPreview.isEmpty)
        m3Clock.set(m3Base.addingTimeInterval(200))
        m3Board.clearContents()
        XCTAssertFalse(m3Model.copyCombination(token: comboToken), "M4: copyCombination must reject already-prepared combination whose source expired")
        XCTAssertNil(m3Board.string(forType: .string))

        // Start Queue on expired clip -> MUST NOT create queue!
        m3Model.startQueue(mode: .copy)
        await m3Model.waitForContentOperations()
        XCTAssertNil(m3Model.queue, "M4: startQueue must reject expired unsaved clip")

        // Export on expired clip -> MUST NOT write export file!
        let exportDest = try makeDirectory().appendingPathComponent("should-not-exist-export")
        m3Model.exportChooserOverride = { exportDest }
        m3Model.exportSelection(format: .markdown, includeImages: false)
        await m3Model.waitForContentOperations()
        XCTAssertFalse(FileManager.default.fileExists(atPath: exportDest.path), "M4: exportSelection must reject expired unsaved clip")

        // 4c. M5: Ordinary `WinnelItemDragID` revokes on expiry AND on lifecycle suspension without Library Lock!
        m3Clock.set(m3Base)
        WinnelItemDragID.AccessGate.shared.setNowProviderForTesting { m3Clock.now() }
        let m5Item = try XCTUnwrap(m3Model.state.items.first(where: { $0.id == m4ExpID }))
        let dragLive = m3Model.dragPayload(for: m5Item)
        XCTAssertFalse(dragLive.authorizedOutboundUTF8Data().isEmpty, "M5: Drag authorized while live and unlocked")
        // Advance clock past retention deadline -> drag immediately returns empty Data()!
        m3Clock.set(m3Base.addingTimeInterval(200))
        XCTAssertTrue(dragLive.authorizedOutboundUTF8Data().isEmpty, "M5: Ordinary drag must fail closed once unsaved clip expires")
        // Reset clock to live, test sleep/suspension WITHOUT Library Lock!
        m3Clock.set(m3Base)
        let dragBeforeSleep = m3Model.dragPayload(for: m5Item)
        XCTAssertFalse(dragBeforeSleep.authorizedOutboundUTF8Data().isEmpty)
        m3Model.handleLifecycleSuspension(screenLocked: false)
        XCTAssertTrue(dragBeforeSleep.authorizedOutboundUTF8Data().isEmpty, "M5: Ordinary drag must revoke on lifecycle suspension even without Library Lock")
        m3Model.screenLockProbe = { false }
        m3Model.resumeAfterWake()
        for _ in 0..<200 where m3Model.isLifecycleSuspended { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(dragBeforeSleep.authorizedOutboundUTF8Data().isEmpty, "M5: Pre-suspension drag must stay permanently revoked after wake")
        let dragAfterWake = m3Model.dragPayload(for: m5Item)
        XCTAssertFalse(dragAfterWake.authorizedOutboundUTF8Data().isEmpty, "M5: Fresh drag after wake must be authorized")
        // Codex R15 M1 + Claude R15 M1: Even after a no-op wake (unchanged revision), `liveItemsByID`
        // MUST remain populated so advancing the clock past the retention deadline denies `dragAfterWake`!
        m3Clock.set(m3Base.addingTimeInterval(200))
        XCTAssertTrue(dragAfterWake.authorizedOutboundUTF8Data().isEmpty, "R15 M1: Fresh drag after no-op wake must still fail closed past retention deadline")
        XCTAssertFalse(dragAfterWake.internalToken.isValidLocalDrag, "R15 N3: Internal drag token must also fail closed past retention deadline")
        m3Clock.set(m3Base)
        WinnelItemDragID.AccessGate.shared.setNowProviderForTesting(nil)

        // 5. Codex R14 M6 + Claude R15 L2: Deterministic UI `{{clipboard}}` snippet preserves
        //    invocation-time app exclusions EVEN when the exclusion removal commits to disk BEFORE
        //    the snippet reads the clipboard!
        let m6Dir = try makeDirectory()
        let m6ReadGate = Wave3Gate()
        let m6Repo = try LibraryRepository(directory: m6Dir, provider: FixtureVaultKeys(), beforePayloadRead: { _ in await m6ReadGate.waitIfArmed() })
        _ = try await m6Repo.load(now: Date())
        let m6ClipIng = try await m6Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("predecessor".utf8))]), source: .init(), now: Date(), sessionIDs: [])
        let m6ClipID = try XCTUnwrap(m6ClipIng.state.lastUserCopyID)
        let m6SnipID = UUID()
        _ = try await m6Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.excludedBundleIdentifiers = ["com.secret.excluded"]
            _ = try state.createSnippet(id: m6SnipID, title: "ClipSnip", body: "Val: {{clipboard}}", now: Date())
        }
        let m6Board = NSPasteboard(name: .init("org.madeordinary.winnel.w3r14m6.\(UUID().uuidString)"))
        m6Board.clearContents()
        m6Board.setString("unverified-secret-text", forType: .string)
        let m6Model = AppModel(
            fixtureMode: true,
            repository: m6Repo,
            pasteboard: m6Board,
            monitorPermissionStatus: { .allowed }
        )
        let m6g0 = m6Model.accessGeneration
        m6Model.retryStorage()
        for _ in 0..<200 where m6Model.accessGeneration == m6g0 { try await Task.sleep(for: .milliseconds(5)) }

        // Hold predecessor `copyItem` in `beforePayloadRead` AND queue `updateSettings` BEFORE
        // `copySnippet` reaches `snippetMatchesInFIFO`? Better: hold `copyItem` on `beforePayloadRead`,
        // enqueue `copySnippet` (which captures `invocationExclusions` synchronously AND queues behind
        // `copyItem` on the clipboard slot), enqueue `updateSettings` (which runs on repository FIFO
        // right after `copyItem` releases), wait for `updateSettings` to COMMIT FIRST while holding
        // `copySnippet`'s `beforePayloadRead`? Even cleaner: `copyItem` holds `beforePayloadRead` while
        // `updateSettings` is queued on FIFO ahead of `copySnippet`'s `snippetMatchesInFIFO` (because
        // `copySnippet` is blocked waiting on `copyItem`'s clipboard content slot!). Thus when we release
        // `m6ReadGate`, `updateSettings` commits `excludedBundleIdentifiers = []` to disk FIRST, and
        // `copySnippet` ONLY runs its FIFO check and `permitsSnippetClipboard` AFTER exclusions are empty!
        m6ReadGate.setArmed(true)
        m6Model.copyItem(m6ClipID, dismissPalette: false)
        await m6ReadGate.requireEntered()
        // Queue `updateSettings` on repository FIFO right behind `copyItem`'s read:
        m6Model.updateSettings { $0.excludedBundleIdentifiers = [] }
        for _ in 0..<200 where await m6Repo.queuedTransactionCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let m6QueuedCount = await m6Repo.queuedTransactionCount
        XCTAssertGreaterThan(m6QueuedCount, 0, "L2: Exclusion removal must be queued ahead of snippet FIFO check")
        // Invoke `copySnippet` while `lastCommittedSettings` STILL has `com.secret.excluded`!
        m6Model.copySnippet(m6SnipID, dismissPalette: false)
        m6ReadGate.release()
        await m6Model.waitForSettingsWrite()
        XCTAssertTrue(m6Model.state.settings.excludedBundleIdentifiers.isEmpty, "L2: Exclusion removal committed to disk")
        await m6Model.waitForContentOperations()
        XCTAssertEqual(m6Board.string(forType: .string), "unverified-secret-text", "M6/L2: Clipboard must remain completely untouched when invocation-time exclusion refuses {{clipboard}}")
        XCTAssertTrue(m6Model.status.contains("privacy rules"), "M6/L2: Expected privacy refusal status, got: \(m6Model.status)")

        // 6. Codex R14 L2: Saved-only clip (pinned + Clear Recent -> `isRecent == false`) MUST be returned
        //    by BOTH empty-query `automationSearchClips(query: "", limit: 1)` AND `automationCopyLatestClip()`!
        let l2Dir = try makeDirectory()
        let l2Repo = try LibraryRepository(directory: l2Dir, provider: FixtureVaultKeys())
        _ = try await l2Repo.load(now: Date())
        _ = try await l2Repo.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.capturePaused = true
            state.settings.automationReadEnabled = true
            state.settings.automationClipboardEnabled = true
        }
        let l2Ing = try await l2Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("saved-only-clip-l2".utf8))]), source: .init(), now: Date(), sessionIDs: [])
        let l2ID = try XCTUnwrap(l2Ing.state.lastUserCopyID)
        _ = try await l2Repo.mutate { state in
            _ = try state.setPinned(l2ID, true, now: Date())
            _ = state.clearRecent()
        }
        let l2Board = NSPasteboard(name: .init("org.madeordinary.winnel.w3r14l2.\(UUID().uuidString)"))
        let l2Model = AppModel(fixtureMode: true, repository: l2Repo, pasteboard: l2Board)
        let l2g0 = l2Model.accessGeneration
        l2Model.retryStorage()
        for _ in 0..<200 where l2Model.accessGeneration == l2g0 { try await Task.sleep(for: .milliseconds(5)) }
        let l2Search = await l2Model.automationSearchClips(query: "", limit: 1)
        let l2Copy = await l2Model.automationCopyLatestClip()
        guard case .success(let l2JSON) = l2Search, case .success(let l2CopiedID) = l2Copy else {
            XCTFail("L2: Expected saved-only empty search and Copy Latest to succeed: \(l2Search) / \(l2Copy)")
            return
        }
        XCTAssertEqual(l2CopiedID, l2ID.uuidString)
        XCTAssertTrue(l2JSON.contains(l2ID.uuidString), "L2: Empty automation search must return saved-only clip matching Copy Latest")
    }

    @MainActor func testR15ManifestDirSyncDurabilityDragWakeShelfExportResumeResetOCRAndRAM() async throws {
        defer {
            AutomationRevocationJournal.testBeforeRenameHook = nil
            AutomationRevocationJournal.testBeforeUnlinkHook = nil
            AutomationRevocationJournal.testSyncParentDirectoryHook = nil
            WinnelItemDragID.AccessGate.shared.setNowProviderForTesting(nil)
            DropShelfDragGate.shared.setNowProviderForTesting(nil)
        }

        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var current: Date
            init(_ start: Date) { self.current = start }
            func now() -> Date { lock.withLock { current } }
            func set(_ next: Date) { lock.withLock { current = next } }
        }
        final class StageSwitch: @unchecked Sendable {
            private let lock = NSLock()
            private var stage: VaultCommitStage?
            private var hits = 0
            func set(_ value: VaultCommitStage?) { lock.withLock { stage = value; hits = 0 } }
            func hitCount() -> Int { lock.withLock { hits } }
            func check(_ value: VaultCommitStage) throws {
                let fail: Bool = lock.withLock {
                    guard stage == value else { return false }
                    hits += 1
                    return true
                }
                if fail { throw VaultError.ioFailure }
            }
        }
        final class PermBox: @unchecked Sendable {
            private let lock = NSLock()
            private var status: ClipboardAccessStatus = .allowed
            func set(_ v: ClipboardAccessStatus) { lock.withLock { status = v } }
            func get() -> ClipboardAccessStatus { lock.withLock { status } }
        }
        final class HitCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func inc() { lock.withLock { count += 1 } }
            func value() -> Int { lock.withLock { count } }
        }

        // 1. Codex R15 H1:
        //    (a) `.afterManifestRename` on OFF settings edit MUST preserve the durable sibling journal
        //        on disk (NOT discard it!), and a subsequent durable commit cleans it up!
        //    (b) `.afterManifestRename` combined with sibling-journal failure keeps
        //        `hasUnpersistedAutomationOptOut == true`, and shutdown fallback hitting `.afterManifestRename`
        //        keeps `shutdownNeedsQuitConfirmation == true`!
        //    (c) `.beforeGarbageCollection` (AFTER directory `fsync` succeeded!) confirms manifest durability,
        //        allows journal cleanup, and completes shutdown without quit confirmation!
        do {
            let h1aDir = try makeDirectory()
            let h1aFault = StageSwitch()
            let h1aRepo = try LibraryRepository(
                directory: h1aDir,
                provider: FixtureVaultKeys(),
                vaultFailureInjector: { try h1aFault.check($0) }
            )
            _ = try await h1aRepo.load(now: Date())
            _ = try await h1aRepo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.automationReadEnabled = true
            }
            let h1aModel = AppModel(
                fixtureMode: true,
                repository: h1aRepo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r15h1a.\(UUID().uuidString)"))
            )
            let g0 = h1aModel.accessGeneration
            h1aModel.retryStorage()
            for _ in 0..<200 where h1aModel.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(h1aModel.effectiveAutomationReadAuthorized)

            // Disable Read while vault dir `fsync` (`.afterManifestRename`) fails, sibling journal succeeds:
            h1aFault.set(.afterManifestRename)
            h1aModel.updateSettings { $0.automationReadEnabled = nil }
            await h1aModel.waitForSettingsWrite()
            XCTAssertEqual(h1aModel.recoveryKind, .cleanupFailed)
            XCTAssertFalse(h1aModel.effectiveAutomationReadAuthorized)
            XCTAssertFalse(h1aModel.hasUnpersistedAutomationOptOut, "H1a: Sibling journal IS durable on disk")
            if case .loaded(let journalAfterUnsynced) = AutomationRevocationJournal.load(for: h1aDir) {
                XCTAssertTrue(journalAfterUnsynced.contains(AutomationRevocationJournal.read), "H1a: Durable opt-out journal MUST be preserved when manifest rename dir-fsync failed!")
            } else {
                XCTFail("H1a: Expected durable opt-out journal to remain readable on disk")
            }

            // Clear fault, retryStorage (which syncs vault directory + reconciles stale journal cleanly):
            h1aFault.set(nil)
            let g1 = h1aModel.accessGeneration
            h1aModel.retryStorage()
            for _ in 0..<200 where h1aModel.accessGeneration == g1 { try await Task.sleep(for: .milliseconds(5)) }
            await h1aModel.waitForSettingsWrite()
            XCTAssertNil(h1aModel.recoveryMessage)
            if case .loaded(let journalAfterDurable) = AutomationRevocationJournal.load(for: h1aDir) {
                XCTAssertFalse(journalAfterDurable.contains(AutomationRevocationJournal.read), "H1a: Once directory sync is confirmed, stale opt-out journal entry should be cleaned up")
            } else {
                XCTFail("H1a: Expected clean journal state after recovery")
            }
            await h1aModel.shutdown()
        }

        do {
            // H1b: BOTH sibling journal AND `.afterManifestRename` fail -> shutdown MUST require quit confirmation!
            let h1bDir = try makeDirectory()
            let h1bFault = StageSwitch()
            let h1bRepo = try LibraryRepository(
                directory: h1bDir,
                provider: FixtureVaultKeys(),
                vaultFailureInjector: { try h1bFault.check($0) }
            )
            _ = try await h1bRepo.load(now: Date())
            _ = try await h1bRepo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.automationReadEnabled = true
            }
            let h1bModel = AppModel(
                fixtureMode: true,
                repository: h1bRepo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r15h1b.\(UUID().uuidString)"))
            )
            let g0 = h1bModel.accessGeneration
            h1bModel.retryStorage()
            for _ in 0..<200 where h1bModel.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
            h1bFault.set(.afterManifestRename)
            h1bModel.updateSettings { $0.automationReadEnabled = nil }
            await h1bModel.waitForSettingsWrite()
            XCTAssertTrue(h1bModel.hasUnpersistedAutomationOptOut, "H1b: Neither journal nor manifest dir-sync confirmed -> must report unpersisted opt-out")

            // Shutdown while BOTH journal write AND `.afterManifestRename` still fail:
            await h1bModel.shutdown()
            XCTAssertTrue(h1bModel.shutdownNeedsQuitConfirmation, "H1b: Shutdown MUST keep quit confirmation armed when manifest directory sync fails")
            XCTAssertTrue(h1bModel.hasUnpersistedAutomationOptOut)
            h1bModel.cancelIncompleteShutdownForUserRetry()

            // H1c (Codex R16 L4 / Claude R16 L2): Force a REAL manifest commit during shutdown
            // (seeding an expired unsaved clip so `enforceRetention` rewrites `manifest.sealed`)
            // while failing ONLY `.beforeGarbageCollection` (AFTER vault-dir `fsync` succeeds!)
            // and positively assert `.beforeGarbageCollection` actually fired!
            h1bFault.set(nil)
            _ = try await h1bRepo.ingest(
                ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("h1c-expiring-clip".utf8))]),
                source: .init(),
                now: Date().addingTimeInterval(-30 * 24 * 3600),
                sessionIDs: []
            )
            h1bFault.set(.beforeGarbageCollection)
            await h1bModel.shutdown()
            XCTAssertGreaterThan(h1bFault.hitCount(), 0, "H1c: Shutdown MUST actually execute .beforeGarbageCollection on a real commit")
            XCTAssertFalse(h1bModel.shutdownNeedsQuitConfirmation, "H1c: Post-sync .beforeGarbageCollection must NOT falsely block shutdown after manifest dir-fsync succeeds")
            XCTAssertFalse(h1bModel.hasUnpersistedAutomationOptOut)
            h1bFault.set(nil)
            AutomationRevocationJournal.testBeforeRenameHook = nil
        }

        // 2. Codex R15 M1 + Claude R15 L1:
        //    (a) Monitor-originated suspension (without Library Lock) revokes `WinnelItemDragID.AccessGate`!
        //    (b) Missed wake -> `resumeCaptureFromUser()` reopens `AccessGate` so fresh drags work!
        do {
            let m1Dir = try makeDirectory()
            let m1Repo = try LibraryRepository(directory: m1Dir, provider: FixtureVaultKeys())
            _ = try await m1Repo.load(now: Date())
            _ = try await m1Repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.captureEnabled = true
                state.settings.capturePaused = false
            }
            let m1Ing = try await m1Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("monitor-susp-drag".utf8))]), source: .init(), now: Date(), sessionIDs: [])
            let m1ID = try XCTUnwrap(m1Ing.state.lastUserCopyID)
            let m1Model = AppModel(
                fixtureMode: true,
                repository: m1Repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r15m1.\(UUID().uuidString)")),
                monitorPermissionStatus: { .allowed }
            )
            let g0 = m1Model.accessGeneration
            m1Model.retryStorage()
            for _ in 0..<200 where m1Model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
            let item = try XCTUnwrap(m1Model.state.items.first(where: { $0.id == m1ID }))
            let drag1 = m1Model.dragPayload(for: item)
            XCTAssertFalse(drag1.authorizedOutboundUTF8Data().isEmpty)

            // Trigger monitor-originated suspension directly (Library Lock is OFF):
            m1Model.monitor.suspend()
            XCTAssertTrue(m1Model.isLifecycleSuspended)
            XCTAssertTrue(drag1.authorizedOutboundUTF8Data().isEmpty, "M1: Monitor-originated suspension must revoke ordinary drag gate even without Library Lock")
            XCTAssertFalse(drag1.internalToken.isValidLocalDrag, "N3: Internal drag token must also fail closed on monitor suspension")

            // Missed wake: user clicks Resume capture (`resumeCaptureFromUser()` -> `acknowledgeUserPresence()`):
            m1Model.resumeCaptureFromUser()
            await m1Model.waitForPendingMutations()
            XCTAssertFalse(m1Model.isLifecycleSuspended)
            XCTAssertTrue(drag1.authorizedOutboundUTF8Data().isEmpty, "Pre-suspension drag remains revoked after missed-wake resume")
            let drag2 = m1Model.dragPayload(for: item)
            XCTAssertFalse(drag2.authorizedOutboundUTF8Data().isEmpty, "Claude L1: Fresh drag after missed-wake resumeCaptureFromUser() must be authorized")
            await m1Model.shutdown()
        }

        // 3. Codex R15 M2: Restrictive pending retention edit (7d -> 1h held in FIFO) immediately
        //    revokes existing Drop Shelf library-backed provider delivery AND `saveDropShelf`!
        do {
            let m2Base = Date()
            let m2Clock = ClockBox(m2Base)
            let m2Gate = Wave3Gate()
            let m2Dir = try makeDirectory()
            let m2Repo = try LibraryRepository(
                directory: m2Dir,
                provider: FixtureVaultKeys(),
                beforeMutation: { await m2Gate.waitIfArmed() },
                clock: { m2Clock.now() }
            )
            _ = try await m2Repo.load(now: m2Base)
            _ = try await m2Repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.retention = .sevenDays
            }
            // Clip is 2 hours old (valid under 7d, expired under 1h):
            let twoHoursAgo = m2Base.addingTimeInterval(-2 * 3600)
            let m2Ing = try await m2Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("shelf-2h-clip".utf8))]), source: .init(), now: twoHoursAgo, sessionIDs: [])
            let m2ClipID = try XCTUnwrap(m2Ing.state.lastUserCopyID)
            let m2Model = AppModel(
                fixtureMode: true,
                repository: m2Repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r15m2.\(UUID().uuidString)")),
                nowProvider: { m2Clock.now() }
            )
            WinnelItemDragID.AccessGate.shared.setNowProviderForTesting { m2Clock.now() }
            DropShelfDragGate.shared.setNowProviderForTesting { m2Clock.now() }
            let g0 = m2Model.accessGeneration
            m2Model.retryStorage()
            for _ in 0..<200 where m2Model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            let clip = try XCTUnwrap(m2Model.state.items.first(where: { $0.id == m2ClipID }))
            m2Model.stageLibraryItemsToDropShelf([clip.id])
            let shelfEntry = try XCTUnwrap(m2Model.dropShelf.entries.first)
            let shelfGen = m2Model.accessGeneration
            var deliveredBefore: Data?
            DropShelfDragGate.shared.deliverIfAuthorized(
                accessGeneration: shelfGen,
                entryID: shelfEntry.id,
                libraryItemID: clip.id,
                libraryOccurrence: clip.occurrenceToken,
                data: Data("shelf-2h-clip".utf8)
            ) { data, _ in deliveredBefore = data }
            XCTAssertEqual(deliveredBefore, Data("shelf-2h-clip".utf8), "M2 precondition: shelf provider delivers under 7d retention")

            // Hold restrictive 7d -> 1h edit in FIFO:
            m2Gate.setArmed(true)
            m2Model.updateSettings { $0.retention = .oneHour }
            await m2Gate.requireEntered()
            var deliveredDuringPending: Data?
            DropShelfDragGate.shared.deliverIfAuthorized(
                accessGeneration: shelfGen,
                entryID: shelfEntry.id,
                libraryItemID: clip.id,
                libraryOccurrence: clip.occurrenceToken,
                data: Data("shelf-2h-clip".utf8)
            ) { data, _ in deliveredDuringPending = data }
            XCTAssertEqual(deliveredDuringPending, Data(), "M2: Restrictive pending 7d->1h edit must immediately block existing Drop Shelf provider delivery")

            // Attempting `saveDropShelf` while clip is ineligible under pending 1h retention MUST refuse!
            m2Model.saveDropShelf(intoStackID: nil, newStackName: "ShouldNotSaveExpired")
            XCTAssertFalse(m2Model.dropShelfSaving, "M2: saveDropShelf must reject ineligible library entry under restrictive pending retention")

            m2Gate.release()
            await m2Model.waitForSettingsWrite()
            let snapAfter = await m2Repo.currentSnapshot()
            XCTAssertFalse(snapAfter.state.stacks.contains(where: { $0.name == "ShouldNotSaveExpired" }))
            await m2Model.shutdown()
        }

        // 4. Codex R15 M3: Pre-publication authorization on BOTH `exportCombination` AND `exportSelection`
        //    discards staging cleanly and leaves ZERO files at destination when clip expires right before publish!
        do {
            let m3Base = Date()
            let m3Clock = ClockBox(m3Base)
            let m3Dir = try makeDirectory()
            let m3Repo = try LibraryRepository(directory: m3Dir, provider: FixtureVaultKeys(), clock: { m3Clock.now() })
            _ = try await m3Repo.load(now: m3Base)
            _ = try await m3Repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.retention = .oneHour
            }
            let m3Almost = m3Base.addingTimeInterval(-3500)
            let m3Ing = try await m3Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("pre-publish-expire".utf8))]), source: .init(), now: m3Almost, sessionIDs: [])
            let m3ID = try XCTUnwrap(m3Ing.state.lastUserCopyID)
            let m3Model = AppModel(
                fixtureMode: true,
                repository: m3Repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r15m3.\(UUID().uuidString)")),
                nowProvider: { m3Clock.now() }
            )
            let g0 = m3Model.accessGeneration
            m3Model.retryStorage()
            for _ in 0..<200 where m3Model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            m3Model.selectedIDs = [m3ID]; m3Model.selectionOrder = [m3ID]
            let comboToken = m3Model.prepareCombination(format: .newline)
            await m3Model.waitForContentOperations()
            XCTAssertFalse(m3Model.combinationPreview.isEmpty)

            let outDir = try makeDirectory()
            let comboDest = outDir.appendingPathComponent("combo.txt")
            let selDest = outDir.appendingPathComponent("selection-export")
            let publishHookHits = HitCounter()
            m3Model.beforeExportPublishForTesting = {
                publishHookHits.inc()
                m3Clock.set(m3Base.addingTimeInterval(200))
            }

            // 4a. `exportCombination` expires right before publish -> ZERO file at `comboDest` and ZERO leftover staging!
            m3Model.exportChooserOverride = { comboDest }
            m3Model.exportCombination(token: comboToken)
            await m3Model.waitForContentOperations()
            XCTAssertEqual(publishHookHits.value(), 1, "M3: exportCombination pre-publish hook must run")
            XCTAssertFalse(FileManager.default.fileExists(atPath: comboDest.path), "M3: Expired combination must NOT publish file to destination")
            XCTAssertTrue((try FileManager.default.contentsOfDirectory(atPath: outDir.path)).isEmpty, "M3: Staging file must be cleaned up")

            // 4b. `exportSelection` expires right before publish -> ZERO folder at `selDest` and ZERO leftover staging!
            m3Clock.set(m3Base)
            m3Model.exportChooserOverride = { selDest }
            m3Model.exportSelection(format: .markdown, includeImages: false)
            await m3Model.waitForContentOperations()
            XCTAssertEqual(publishHookHits.value(), 2, "M3: exportSelection pre-publish hook must run")
            XCTAssertFalse(FileManager.default.fileExists(atPath: selDest.path), "M3: Expired selection export must NOT publish folder to destination")
            XCTAssertTrue((try FileManager.default.contentsOfDirectory(atPath: outDir.path)).isEmpty, "M3: Export staging directory must be cleaned up")
            m3Model.beforeExportPublishForTesting = nil
            await m3Model.shutdown()
        }

        // 5. Codex R15 M4 (commit-time revocation) + M5 (`deleteAllData` pre-mutation & post-mutation
        //    journal removal failure) + idle `tick()` & `resumeAfterWake()` reconciliation!
        do {
            let m45Dir = try makeDirectory()
            let m45Gate = Wave3Gate()
            let m45Perm = PermBox()
            let m45Repo = try LibraryRepository(
                directory: m45Dir,
                provider: FixtureVaultKeys(),
                beforeMutation: { await m45Gate.waitIfArmed() }
            )
            _ = try await m45Repo.load(now: Date())
            let deadline30m = Date().addingTimeInterval(30 * 60)
            _ = try await m45Repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.captureEnabled = true
                state.settings.capturePaused = true
                state.settings.pauseUntil = deadline30m
                state.settings.automationControlEnabled = true
                state.settings.automationReadEnabled = true
            }
            let m45Model = AppModel(
                fixtureMode: true,
                repository: m45Repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r15m45.\(UUID().uuidString)")),
                monitorPermissionStatus: { m45Perm.get() }
            )
            let g0 = m45Model.accessGeneration
            m45Model.retryStorage()
            for _ in 0..<200 where m45Model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            // Set 30-minute timed pause AFTER `retryStorage()` (since recovery reopen intentionally
            // resets timed pause to indefinite pause):
            m45Model.pause(until: deadline30m)
            await m45Model.waitForPendingMutations()

            // 5a. M4: Queue `automationResumeCapture` while permission is `.allowed`, flip to `.denied`
            //     before commit -> returns `.unavailable` AND preserves `pauseUntil` on disk!
            m45Gate.setArmed(true)
            let resumeTask = Task { @MainActor in await m45Model.automationResumeCapture() }
            await m45Gate.requireEntered()
            m45Perm.set(.denied)
            m45Gate.release()
            let resumeResult = await resumeTask.value
            if case .failure(let code, _) = resumeResult {
                XCTAssertEqual(code, .unavailable, "M4: Permission revoked before commit must return .unavailable")
            } else { XCTFail("M4: Expected .unavailable, got \(resumeResult)") }
            let settingsAfterDenied = (await m45Repo.currentSnapshot()).state.settings
            XCTAssertEqual(settingsAfterDenied.pauseUntil, deadline30m, "M4: Commit-time denied Resume must preserve existing pauseUntil")
            XCTAssertEqual(settingsAfterDenied.capturePaused, true)
            m45Perm.set(.allowed)

            // 5b. M5: Pre-mutation AND post-mutation journal removal failure during `deleteAllData()` MUST
            //     preserve tracked cleanup so immediately re-enabling Read requires journal removal!
            for isPostMutation in [false, true] {
                m45Model.updateSettings { $0.automationReadEnabled = nil }
                await m45Model.waitForSettingsWrite()
                XCTAssertTrue(AutomationRevocationJournal.add([AutomationRevocationJournal.read], for: m45Dir))
                if isPostMutation {
                    AutomationRevocationJournal.testSyncParentDirectoryHook = { _ in false }
                } else {
                    AutomationRevocationJournal.testBeforeUnlinkHook = { _ in false }
                }
                m45Model.deleteAllData()
                await m45Model.waitForPendingMutations()
                // Immediately re-enable Read while journal removal STILL fails:
                m45Model.updateSettings { $0.automationReadEnabled = true }
                await m45Model.waitForSettingsWrite()
                XCTAssertTrue(m45Model.automationReadPendingJournalCleanup, "M5 (\(isPostMutation ? "post" : "pre")): Failed reset journal removal must stay tracked so immediate re-enable requires journal removal")
                XCTAssertFalse(m45Model.effectiveAutomationReadAuthorized, "M5: Read must stay unauthorized until journal removal succeeds")

                // Clear failure and prove ACTUAL idle `tick()` (for pre-mutation) and `resumeAfterWake()`
                // (for post-mutation) reconcile the pending journal cleanup cleanly! (Test Weakness #3)
                AutomationRevocationJournal.testBeforeUnlinkHook = nil
                AutomationRevocationJournal.testSyncParentDirectoryHook = nil
                if !isPostMutation {
                    m45Model.runMaintenanceTickForTesting()
                    await m45Model.waitForPendingMutations()
                } else {
                    m45Model.handleLifecycleSuspension(screenLocked: false)
                    m45Model.screenLockProbe = { false }
                    m45Model.resumeAfterWake()
                    for _ in 0..<200 where m45Model.isLifecycleSuspended { try await Task.sleep(for: .milliseconds(5)) }
                    await m45Model.waitForPendingMutations()
                }
                XCTAssertFalse(m45Model.automationReadPendingJournalCleanup, "Test Weakness #3: \(isPostMutation ? "resumeAfterWake" : "idle tick") must reconcile pending journal removal")
                XCTAssertTrue(m45Model.effectiveAutomationReadAuthorized, "Read must activate once reconciled")
            }
            await m45Model.shutdown()
        }

        // 6. Codex R15 M6: Explicit OCR + inspector preview reject expired / queue-only images!
        do {
            final class BlockingRecognizer: TextRecognizing, @unchecked Sendable {
                let gate = Wave3Gate()
                func recognizeText(from imageData: Data) async throws -> String? {
                    await gate.waitIfArmed()
                    return "SENSITIVE-EXPIRED-OCR-TEXT"
                }
            }
            let m6Base = Date()
            let m6Clock = ClockBox(m6Base)
            let recognizer = BlockingRecognizer()
            let m6Dir = try makeDirectory()
            let m6Repo = try LibraryRepository(directory: m6Dir, provider: FixtureVaultKeys(), clock: { m6Clock.now() })
            _ = try await m6Repo.load(now: m6Base)
            _ = try await m6Repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.retention = .oneHour
            }
            // Minimal valid 1x1 PNG:
            let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
            let pngData = try XCTUnwrap(Data(base64Encoded: pngBase64))
            let almostExp = m6Base.addingTimeInterval(-3500)
            let imgIng = try await m6Repo.ingest(ClipPayload(representations: [.init(type: "public.png", data: pngData)]), source: .init(), now: almostExp, sessionIDs: [])
            let imgID = try XCTUnwrap(imgIng.state.lastUserCopyID)
            let m6Board = NSPasteboard(name: .init("org.madeordinary.winnel.r15m6.\(UUID().uuidString)"))
            let m6Model = AppModel(
                fixtureMode: true,
                repository: m6Repo,
                pasteboard: m6Board,
                textRecognizer: recognizer,
                nowProvider: { m6Clock.now() }
            )
            let g0 = m6Model.accessGeneration
            m6Model.retryStorage()
            for _ in 0..<200 where m6Model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            // Start a queue retaining the image AND open inspector preview while still live:
            m6Model.selectedIDs = [imgID]; m6Model.selectionOrder = [imgID]
            m6Model.libraryInspectedItemID = imgID
            m6Model.startQueue(mode: .copy)
            await m6Model.waitForContentOperations()
            XCTAssertNotNil(m6Model.queue)
            m6Model.loadPreview(imgID)
            await m6Model.waitForContentOperations()
            XCTAssertNotNil(m6Model.previewPayload)

            // Start explicit OCR with copyToClipboard = true, stall inside recognizer, then advance
            // clock past 1h retention deadline (queue retains `imgID` with `isRecent == false` after tick!):
            m6Board.clearContents()
            recognizer.gate.setArmed(true)
            m6Model.extractTextFromImage(imgID, copyToClipboard: true)
            await recognizer.gate.requireEntered()
            m6Clock.set(m6Base.addingTimeInterval(200))
            recognizer.gate.release()
            await m6Model.waitForBackgroundOCR()
            XCTAssertNil(m6Model.explicitOCRResult, "M6: Expired image OCR must NEVER publish explicitOCRResult")
            XCTAssertNil(m6Board.string(forType: .string), "M6: Expired image OCR must NEVER write to clipboard")

            // Direct Save as Clip for expired image MUST also refuse:
            let itemCountBefore = m6Model.state.items.count
            m6Model.saveExtractedOCRTextFromImage(imgID)
            await m6Model.waitForBackgroundOCR()
            await m6Model.waitForPendingMutations()
            XCTAssertEqual(m6Model.state.items.count, itemCountBefore, "M6: Save as Clip must refuse expired image")

            // Running maintenance while queue retains `imgID` sets `isRecent = false` and prunes ordinary inspector preview!
            m6Model.runMaintenanceTickForTesting()
            await m6Model.waitForPendingMutations()
            XCTAssertNil(m6Model.previewPayload, "M6: Queue-only expired image must NOT keep ordinary inspector preview alive")
            XCTAssertNil(m6Model.libraryInspectedItemID)
            m6Model.loadPreview(imgID)
            await m6Model.waitForContentOperations()
            XCTAssertNil(m6Model.previewPayload, "M6: loadPreview must reject queue-only expired image")
            await m6Model.shutdown()
        }

        // 7. Codex R15 M7 + L1:
        //    (a) RAM-only capture with 60 MiB queue-retained clips + 5 MiB incoming copy MUST reject
        //        with `.savedStorageFull` (never silently evicting the incoming copy!).
        //    (b) Both `ingest` and `insertExplicit` in RAM-only mode use `LibraryState.isOlder` on equal timestamps!
        do {
            let m7Dir = try makeDirectory()
            let m7Repo = try LibraryRepository(directory: m7Dir, provider: FixtureVaultKeys())
            _ = try await m7Repo.load(now: Date())
            _ = try await m7Repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.retention = .ramOnly
                state.settings.captureByteLimit = 25 * 1024 * 1024
            }
            // Seed three 14 MiB raw (~18.7 MiB JSON-encoded) queue-retained clips (~56 MiB total,
            // leaving ~8 MiB under the 64 MiB RAM budget while each clip stays under 20 MiB capture limit):
            let chunk14MiB = Data(repeating: 0x41, count: 14 * 1024 * 1024)
            var retained: Set<UUID> = []
            for idx in 0..<3 {
                var data = chunk14MiB
                data.append(contentsOf: "-\(idx)".utf8)
                let snap = try await m7Repo.ingest(
                    ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: data)]),
                    source: .init(),
                    now: Date().addingTimeInterval(Double(idx)),
                    sessionIDs: retained
                )
                retained.insert(try XCTUnwrap(snap.state.lastUserCopyID))
            }
            // Capture an 8 MiB raw (~10.7 MiB JSON-encoded) incoming copy -> total ~66.7 MiB > 64 MiB; MUST throw `.savedStorageFull`!
            let incoming8MiB = Data(repeating: 0x42, count: 8 * 1024 * 1024)
            do {
                _ = try await m7Repo.ingest(
                    ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: incoming8MiB)]),
                    source: .init(),
                    now: Date().addingTimeInterval(10),
                    sessionIDs: retained
                )
                XCTFail("M7: Incoming 8 MiB raw (~10.7 MiB encoded) RAM copy exceeding budget with ~56 MiB queue-retained clips must throw .savedStorageFull, not silently evict itself")
            } catch let err as LibraryError {
                XCTAssertEqual(err, .savedStorageFull)
            }

            // L1: Equal-timestamp RAM eviction in BOTH `ingest` and `insertExplicit` evicts logically older item first!
            let l1Dir = try makeDirectory()
            let l1Repo = try LibraryRepository(directory: l1Dir, provider: FixtureVaultKeys())
            _ = try await l1Repo.load(now: Date())
            _ = try await l1Repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.retention = .ramOnly
                state.settings.captureByteLimit = 20 * 1024 * 1024
            }
            let sameT = Date()
            // Insert three 14 MiB raw (~18.7 MiB JSON-encoded -> ~56 MiB total) clips at the exact same timestamp,
            // setting `idA` (index 0) revision to 5, `idB` (index 1) revision to 1, `idC` (index 2) revision to 3:
            let blob14A = Data(repeating: 0x51, count: 14 * 1024 * 1024)
            let blob14B = Data(repeating: 0x52, count: 14 * 1024 * 1024)
            let blob14C = Data(repeating: 0x53, count: 14 * 1024 * 1024)
            let sA = try await l1Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: blob14A)]), source: .init(), now: sameT, sessionIDs: [])
            let idA = try XCTUnwrap(sA.state.lastUserCopyID)
            let sB = try await l1Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: blob14B)]), source: .init(), now: sameT, sessionIDs: [])
            let idB = try XCTUnwrap(sB.state.lastUserCopyID)
            let sC = try await l1Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: blob14C)]), source: .init(), now: sameT, sessionIDs: [])
            let idC = try XCTUnwrap(sC.state.lastUserCopyID)
            _ = try await l1Repo.mutate { state in
                if let idx = state.items.firstIndex(where: { $0.id == idA }) { state.items[idx].occurrenceRevision = 5 }
                if let idx = state.items.firstIndex(where: { $0.id == idB }) { state.items[idx].occurrenceRevision = 1 }
                if let idx = state.items.firstIndex(where: { $0.id == idC }) { state.items[idx].occurrenceRevision = 3 }
            }
            // Ingest a fourth 14 MiB raw (~18.7 MiB encoded -> total ~74.7 MiB > 64 MiB -> MUST evict logically older `idB`, keeping `idA` & `idC`!):
            let blob14D = Data(repeating: 0x54, count: 14 * 1024 * 1024)
            let sD = try await l1Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: blob14D)]), source: .init(), now: sameT, sessionIDs: [])
            let idD = try XCTUnwrap(sD.state.lastUserCopyID)
            XCTAssertTrue(sD.state.items.contains(where: { $0.id == idA }), "L1 (ingest): Higher-revision equal-timestamp item idA must survive RAM eviction")
            XCTAssertFalse(sD.state.items.contains(where: { $0.id == idB }), "L1 (ingest): Lower-revision equal-timestamp item idB must be evicted first")
            XCTAssertTrue(sD.state.items.contains(where: { $0.id == idC }))
            XCTAssertTrue(sD.state.items.contains(where: { $0.id == idD }))

            // Now repeat with `insertExplicit`: bump `idA` revision to 10 (still earlier in array than `idC` rev 3 & `idD` rev 1),
            // insert a 14 MiB raw (~18.7 MiB encoded) explicit clip -> MUST evict `idD` (lowest revision), keeping `idA`!
            _ = try await l1Repo.mutate { state in
                if let idx = state.items.firstIndex(where: { $0.id == idA }) { state.items[idx].occurrenceRevision = 10 }
                if let idx = state.items.firstIndex(where: { $0.id == idC }) { state.items[idx].occurrenceRevision = 3 }
                if let idx = state.items.firstIndex(where: { $0.id == idD }) { state.items[idx].occurrenceRevision = 1 }
                state.lastUserCopyID = idA
            }
            let blob14E = Data(repeating: 0x55, count: 14 * 1024 * 1024)
            let (sE, idE) = try await l1Repo.insertExplicit(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: blob14E)]), now: sameT, sessionIDs: [])
            XCTAssertTrue(sE.state.items.contains(where: { $0.id == idA }), "L1 (insertExplicit): Higher-revision / lastUserCopyID item idA must survive RAM eviction")
            XCTAssertFalse(sE.state.items.contains(where: { $0.id == idD }), "L1 (insertExplicit): Lowest-revision item idD must be evicted first")
            XCTAssertTrue(sE.state.items.contains(where: { $0.id == idE }))
        }

        // 8. Codex R15 M8: Deterministic UI `{{clipboard}}` snippet preserves invocation-time Secret Ignore
        //    Rules even when the rule is removed and committed before snippet reads clipboard!
        do {
            let m8Dir = try makeDirectory()
            let m8ReadGate = Wave3Gate()
            let m8Repo = try LibraryRepository(directory: m8Dir, provider: FixtureVaultKeys(), beforePayloadRead: { _ in await m8ReadGate.waitIfArmed() })
            _ = try await m8Repo.load(now: Date())
            let predIng = try await m8Repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("pred".utf8))]), source: .init(), now: Date(), sessionIDs: [])
            let predID = try XCTUnwrap(predIng.state.lastUserCopyID)
            let snipID = UUID()
            let rule = ContentIgnoreRule(name: "SecretToken", pattern: "TOPSECRET-TOKEN-R15", isEnabled: true)
            _ = try await m8Repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.customIgnoreRules = [rule]
                _ = try state.createSnippet(id: snipID, title: "SecretEcho", body: "Out: {{clipboard}}", now: Date())
            }
            let m8Board = NSPasteboard(name: .init("org.madeordinary.winnel.r15m8.\(UUID().uuidString)"))
            m8Board.clearContents()
            m8Board.setString("TOPSECRET-TOKEN-R15", forType: .string)
            let m8Model = AppModel(
                fixtureMode: true,
                repository: m8Repo,
                pasteboard: m8Board,
                monitorPermissionStatus: { .allowed }
            )
            let g0 = m8Model.accessGeneration
            m8Model.retryStorage()
            for _ in 0..<200 where m8Model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            m8ReadGate.setArmed(true)
            m8Model.copyItem(predID, dismissPalette: false)
            await m8ReadGate.requireEntered()
            // Queue rule removal on FIFO ahead of snippet's FIFO check:
            m8Model.updateSettings { $0.customIgnoreRules = nil }
            for _ in 0..<200 where await m8Repo.queuedTransactionCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
            // Invoke snippet WHILE `rule` is still active!
            m8Model.copySnippet(snipID, dismissPalette: false)
            m8ReadGate.release()
            await m8Model.waitForSettingsWrite()
            XCTAssertTrue(m8Model.state.settings.effectiveCustomIgnoreRules.isEmpty)
            await m8Model.waitForContentOperations()
            XCTAssertEqual(m8Board.string(forType: .string), "TOPSECRET-TOKEN-R15", "M8: UI snippet must preserve invocation-time Secret Ignore Rules and leave clipboard untouched")
            XCTAssertTrue(m8Model.status.contains("privacy rule"), "M8: Expected secret-rule refusal status, got: \(m8Model.status)")
            await m8Model.shutdown()
        }

        // 9. Codex R15 L2 (parsed-empty `""` in Palette/Library scopes), L3 (`addItems` missing stack/item),
        //    and L5 (`automationSearchClips` rejects stale cached title projection)!
        do {
            let lDir = try makeDirectory()
            let lRepo = try LibraryRepository(directory: lDir, provider: FixtureVaultKeys())
            _ = try await lRepo.load(now: Date())
            _ = try await lRepo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.automationReadEnabled = true
            }
            let unpinnedIng = try await lRepo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("unpinned-item".utf8))]), source: .init(), now: Date(), sessionIDs: [])
            let unpinnedID = try XCTUnwrap(unpinnedIng.state.lastUserCopyID)
            let pinnedIng = try await lRepo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("pinned-item-body".utf8))]), source: .init(), now: Date().addingTimeInterval(1), sessionIDs: [])
            let pinnedID = try XCTUnwrap(pinnedIng.state.lastUserCopyID)
            let stackSnap = try await lRepo.mutate { state in
                _ = try state.setPinned(pinnedID, true, now: Date())
                try state.updateAnnotations(pinnedID, title: "Before", updateTitle: true, note: nil, tags: nil)
                _ = try state.createStack(name: "WorkStack", itemIDs: [pinnedID])
            }
            let stackID = try XCTUnwrap(stackSnap.state.stacks.first(where: { $0.name == "WorkStack" })?.id)
            let lModel = AppModel(
                fixtureMode: true,
                repository: lRepo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r15l235.\(UUID().uuidString)"))
            )
            let g0 = lModel.accessGeneration
            lModel.retryStorage()
            for _ in 0..<200 where lModel.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            // L2: Entering `""` (parsed-empty) must NOT escape Pinned/Stack scope in Palette or blank Library!
            lModel.searchQuery = "\"\""
            lModel.librarySearchQuery = "\"\""
            XCTAssertFalse(lModel.hasActivePaletteSearchQuery)
            XCTAssertFalse(lModel.hasActiveLibrarySearchQuery)
            lModel.libraryScope = .pinned
            XCTAssertEqual(lModel.visibleItems.map(\.id), [pinnedID], "L2: Parsed-empty query in Pinned scope must NOT show unpinned clips")
            lModel.libraryScope = .stack(stackID)
            XCTAssertEqual(lModel.visibleItems.map(\.id), [pinnedID], "L2: Parsed-empty query in Stack scope must stay scoped to stack")
            lModel.libraryScope = .recent
            XCTAssertEqual(Set(lModel.visibleItems.map(\.id)), Set([unpinnedID, pinnedID]))
            lModel.libraryScope = .all
            XCTAssertEqual(Set(lModel.visibleItems.map(\.id)), Set([unpinnedID, pinnedID]))

            // L3: `addItems` with missing stack or missing source item MUST NOT report "Added to stack."!
            lModel.addItems([unpinnedID], toStack: UUID())
            await lModel.waitForPendingMutations()
            XCTAssertNotEqual(lModel.status, "Added to stack.", "L3: Missing destination stack must not report Added to stack")
            XCTAssertTrue(lModel.status.contains("no longer available"))

            lModel.addItems([UUID()], toStack: stackID)
            await lModel.waitForPendingMutations()
            XCTAssertNotEqual(lModel.status, "Added to stack.", "L3: Missing source item must not report Added to stack")
            XCTAssertTrue(lModel.status.contains("no longer available"))

            // L5: Update title directly on repository from "Before" to "After" WITHOUT applying snapshot:
            //     `automationSearchClips(query: "After")` must NOT project stale title "Before"!
            _ = try await lRepo.mutate { state in
                try state.updateAnnotations(pinnedID, title: "After", updateTitle: true, note: nil, tags: nil)
            }
            let staleSearch = await lModel.automationSearchClips(query: "After", limit: 10)
            if case .success(let jsonStale) = staleSearch {
                XCTAssertFalse(jsonStale.contains("\"Before\""), "L5: Automation search must NEVER project stale cached title 'Before'")
                XCTAssertEqual(jsonStale, "[]", "L5: Stale cache mismatch must reject projection until synced")
            } else { XCTFail("L5: Expected empty JSON array for stale cache, got \(staleSearch)") }
            // Once synced, searching "After" returns the authoritative "After" title cleanly:
            let g1 = lModel.accessGeneration
            lModel.retryStorage()
            for _ in 0..<200 where lModel.accessGeneration == g1 { try await Task.sleep(for: .milliseconds(5)) }
            let freshSearch = await lModel.automationSearchClips(query: "After", limit: 10)
            if case .success(let jsonFresh) = freshSearch {
                XCTAssertTrue(jsonFresh.contains("\"After\""), "L5: Synced automation search must return authoritative updated title 'After'")
            } else { XCTFail("L5: Expected synced search success, got \(freshSearch)") }
            await lModel.shutdown()
        }

        // 10. Codex R15 L6: Multi-item `payloadIfLive` with cached FIFO lookup tables validates a
        //     200-item selection inside a 2,000-item library cleanly in well under 2 seconds!
        do {
            let l6Dir = try makeDirectory()
            let l6Repo = try LibraryRepository(directory: l6Dir, provider: FixtureVaultKeys())
            _ = try await l6Repo.load(now: Date())
            var selectedOccurrences: [UUID: ItemOccurrence] = [:]
            var selectedIDs: [UUID] = []
            let now = Date()
            _ = try await l6Repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.retention = .ramOnly
                state.settings.recentLimit = 5000
                for idx in 0..<1_800 {
                    let item = ClipboardItem(copiedAt: now.addingTimeInterval(Double(idx) * 0.001), source: .init(), kind: .text, textPreview: "bg-\(idx)", payloadByteCount: 64, fingerprint: "bg-\(idx)")
                    state.items.append(item)
                }
            }
            for idx in 0..<200 {
                let snap = try await l6Repo.ingest(
                    ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("sel-\(idx)".utf8))]),
                    source: .init(),
                    now: now.addingTimeInterval(2.0 + Double(idx) * 0.001),
                    sessionIDs: []
                )
                let id = try XCTUnwrap(snap.state.lastUserCopyID)
                let item = try XCTUnwrap(snap.state.items.first(where: { $0.id == id }))
                selectedIDs.append(id)
                selectedOccurrences[id] = item.occurrenceToken
            }
            let start = ContinuousClock.now
            for id in selectedIDs {
                let payload = try await l6Repo.payloadIfLive(
                    id,
                    requiringOccurrence: selectedOccurrences[id],
                    requiringOccurrences: selectedOccurrences,
                    requireOrdinarilyEligible: true
                )
                XCTAssertNotNil(payload)
            }
            let elapsed = ContinuousClock.now - start
            XCTAssertLessThan(elapsed, .seconds(5), "L6: Cached FIFO lookup validation for 200 items in 2,000-item library should complete well under 5s (took \(elapsed))")
        }
    }

    @MainActor func testR16ManifestNoOpSupersededFreshStartExportShutdownPromotionResumeSnippetCombineCacheAndSearch() async throws {
        defer {
            AutomationRevocationJournal.testBeforeRenameHook = nil
            AutomationRevocationJournal.testBeforeUnlinkHook = nil
            AutomationRevocationJournal.testSyncParentDirectoryHook = nil
            WinnelItemDragID.AccessGate.shared.setNowProviderForTesting(nil)
            DropShelfDragGate.shared.setNowProviderForTesting(nil)
        }

        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var current: Date
            init(_ start: Date) { self.current = start }
            func now() -> Date { lock.withLock { current } }
            func set(_ next: Date) { lock.withLock { current = next } }
        }
        final class StageHook: @unchecked Sendable {
            private let lock = NSLock()
            private var handler: (@Sendable (VaultCommitStage) throws -> Void)?
            func set(_ h: (@Sendable (VaultCommitStage) throws -> Void)?) { lock.withLock { handler = h } }
            func run(_ stage: VaultCommitStage) throws {
                let h = lock.withLock { handler }
                try h?(stage)
            }
        }
        final class PermBox: @unchecked Sendable {
            private let lock = NSLock()
            private var status: ClipboardAccessStatus = .allowed
            func set(_ v: ClipboardAccessStatus) { lock.withLock { status = v } }
            func get() -> ClipboardAccessStatus { lock.withLock { status } }
        }

        // 1. Codex R16 H1 + Claude R16 H1: A no-op `updateSettings { _ in }` after `.afterManifestRename`
        //    MUST NOT report durable or delete the preserved opt-out journal entry, and when journal
        //    also failed it MUST NOT clear `hasUnpersistedAutomationOptOut` or shutdown confirmation!
        do {
            let dir = try makeDirectory()
            let hook = StageHook()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys(), vaultFailureInjector: { try hook.run($0) })
            _ = try await repo.load(now: Date())
            _ = try await repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.automationReadEnabled = true
            }
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r16h1.\(UUID().uuidString)")))
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            hook.set { if $0 == .afterManifestRename { throw VaultError.ioFailure } }
            model.updateSettings { $0.automationReadEnabled = nil }
            await model.waitForSettingsWrite()
            // Perform an ordinary NO-OP settings edit before Storage Retry:
            model.updateSettings { _ in }
            await model.waitForSettingsWrite()
            if case .loaded(let journalAfterNoOp) = AutomationRevocationJournal.load(for: dir) {
                XCTAssertTrue(journalAfterNoOp.contains(AutomationRevocationJournal.read), "H1: No-op settings edit MUST NOT delete preserved opt-out journal while manifest dir-sync is pending")
            } else { XCTFail("Expected durable journal entry to remain on disk") }

            // Also verify when sibling journal ALSO failed: no-op settings edit keeps `hasUnpersistedAutomationOptOut == true`!
            hook.set(nil)
            let g1 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g1 { try await Task.sleep(for: .milliseconds(5)) }
            model.updateSettings { $0.automationReadEnabled = true }
            await model.waitForSettingsWrite()
            AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
            hook.set { if $0 == .afterManifestRename { throw VaultError.ioFailure } }
            model.updateSettings { $0.automationReadEnabled = nil }
            await model.waitForSettingsWrite()
            XCTAssertTrue(model.hasUnpersistedAutomationOptOut)
            model.updateSettings { _ in }
            await model.waitForSettingsWrite()
            XCTAssertTrue(model.hasUnpersistedAutomationOptOut, "H1: No-op edit MUST NOT clear hasUnpersistedAutomationOptOut")
            await model.shutdown()
            XCTAssertTrue(model.shutdownNeedsQuitConfirmation, "H1: Shutdown MUST still require quit confirmation after no-op edit")
            hook.set(nil)
            AutomationRevocationJournal.testBeforeRenameHook = nil
        }

        // 2. Codex R16 H2: Superseded settings completion MUST NOT lose an unresolved OFF commit,
        //    and an obsolete earlier snapshot cannot clear a newer unconfirmed marker!
        do {
            let dir = try makeDirectory()
            let hook = StageHook()
            let mutGate = Wave3Gate()
            let repo = try LibraryRepository(
                directory: dir,
                provider: FixtureVaultKeys(),
                vaultFailureInjector: { try hook.run($0) },
                beforeMutation: { await mutGate.waitIfArmed() }
            )
            _ = try await repo.load(now: Date())
            _ = try await repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.automationReadEnabled = true
            }
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r16h2.\(UUID().uuidString)")))
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            // Fail journal AND hold Read OFF before commit, then submit a second edit advancing
            // `automationReadLatestMutationGen` while Read is provisionally OFF!
            AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
            hook.set { if $0 == .afterManifestRename { throw VaultError.ioFailure } }
            mutGate.setArmed(true)
            model.updateSettings { $0.automationReadEnabled = nil }
            await mutGate.requireEntered()
            // Second settings edit supersedes `settingsWrite` while Read stays provisionally OFF:
            model.updateSettings { $0.plainTextByDefault = true }
            mutGate.release()
            await model.waitForSettingsWrite()
            XCTAssertTrue(model.hasUnpersistedAutomationOptOut, "H2: Superseded OFF completion with failed manifest dir-sync MUST still record unpersisted opt-out")
            await model.shutdown()
            XCTAssertTrue(model.shutdownNeedsQuitConfirmation, "H2: Shutdown MUST require confirmation after superseded unconfirmed OFF commit")
            hook.set(nil)
            AutomationRevocationJournal.testBeforeRenameHook = nil

            // H2 inverse completion order: an older durable ON snapshot completing AFTER a newer
            // unconfirmed OFF snapshot was already applied MUST NOT discharge the newer unconfirmed marker!
            let dirInv = try makeDirectory()
            let hookInv = StageHook()
            let repoInv = try LibraryRepository(directory: dirInv, provider: FixtureVaultKeys(), vaultFailureInjector: { try hookInv.run($0) })
            _ = try await repoInv.load(now: Date())
            _ = try await repoInv.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.automationReadEnabled = true
            }
            let modelInv = AppModel(fixtureMode: true, repository: repoInv, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r16h2inv.\(UUID().uuidString)")))
            let gi0 = modelInv.accessGeneration
            modelInv.retryStorage()
            for _ in 0..<200 where modelInv.accessGeneration == gi0 { try await Task.sleep(for: .milliseconds(5)) }

            let invGate = Wave3Gate()
            let secondEnteredGate = Wave3Gate()
            var applyCount = 0
            modelInv.beforeSettingsApply = {
                applyCount += 1
                if applyCount == 1 {
                    await invGate.waitIfArmed()
                } else if applyCount == 2 {
                    secondEnteredGate.release()
                }
            }
            // Edit 1 (older durable ON): commits with Read ON, then pauses at `beforeSettingsApply`:
            invGate.setArmed(true)
            modelInv.updateSettings { $0.plainTextByDefault = true }
            await invGate.requireEntered()
            // Edit 2 (newer unconfirmed OFF, journal also fails): commits with `.afterManifestRename`
            // and runs `beforeSettingsApply` (#2, signals positive completion of #2's repository commit!):
            secondEnteredGate.setArmed(true)
            AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
            hookInv.set { if $0 == .afterManifestRename { throw VaultError.ioFailure } }
            modelInv.updateSettings { $0.automationReadEnabled = nil }
            // Wait positively for Edit 2 to reach `beforeSettingsApply` AND finish applying its snapshot:
            for _ in 0..<200 where applyCount < 2 || modelInv.state.settings.effectiveAutomationReadEnabled {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertGreaterThanOrEqual(applyCount, 2, "H2 inverse precondition: Edit 2 must have completed repository commit before releasing Edit 1")
            XCTAssertFalse(modelInv.state.settings.effectiveAutomationReadEnabled, "H2 inverse precondition: Edit 2's OFF snapshot must have applied before releasing Edit 1")
            XCTAssertTrue(modelInv.hasUnpersistedAutomationOptOut, "H2 inverse precondition: newer unconfirmed OFF set unpersisted flag")
            // Now release older durable ON completion (#1): it MUST NOT clear newer unconfirmed marker!
            invGate.release()
            await modelInv.waitForSettingsWrite()
            modelInv.beforeSettingsApply = nil
            XCTAssertTrue(modelInv.hasUnpersistedAutomationOptOut, "H2 inverse: Older durable ON completion resuming after newer unconfirmed OFF MUST NOT clear unpersisted marker")
            await modelInv.shutdown()
            XCTAssertTrue(modelInv.shutdownNeedsQuitConfirmation)
            hookInv.set(nil)
            AutomationRevocationJournal.testBeforeRenameHook = nil
        }

        // 3. Codex R16 H3: Fresh repository startup MUST NOT discard the only durable opt-out journal
        //    entry OR remove orphan payloads while vault-directory `fsync` is failing!
        do {
            let dir = try makeDirectory()
            let keys = FixtureVaultKeys()
            let hook1 = StageHook()
            var orphanName = ""
            do {
                let repo1 = try LibraryRepository(directory: dir, provider: keys, vaultFailureInjector: { try hook1.run($0) })
                _ = try await repo1.load(now: Date())
                _ = try await repo1.mutate { state in
                    state.settings.onboardingComplete = true
                    state.settings.capturePaused = true
                    state.settings.automationReadEnabled = true
                }
                let clipSnap = try await repo1.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("orphan-payload-h3".utf8))]), source: .init(), now: Date(), sessionIDs: [])
                let clipID = try XCTUnwrap(clipSnap.state.lastUserCopyID)
                orphanName = clipID.uuidString.lowercased() + ".sealed"
                let model1 = AppModel(fixtureMode: true, repository: repo1, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r16h3a.\(UUID().uuidString)")))
                let g0 = model1.accessGeneration
                model1.retryStorage()
                for _ in 0..<200 where model1.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

                // Delete clip AND turn Read OFF while `.afterManifestRename` fails (leaving both an
                // orphan `.sealed` payload AND a durable sibling journal entry for Read!):
                hook1.set { if $0 == .afterManifestRename { throw VaultError.ioFailure } }
                model1.updateSettings { $0.automationReadEnabled = nil }
                await model1.waitForSettingsWrite()
                _ = try? await repo1.mutate { $0.deleteEverywhere(clipID) }
                // Confirm journal exists and orphan payload exists on disk before relaunch:
                if case .loaded(let j1) = AutomationRevocationJournal.load(for: dir) {
                    XCTAssertTrue(j1.contains(AutomationRevocationJournal.read))
                } else { XCTFail("Expected journal before relaunch") }
                XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(orphanName).path), "H3 precondition: orphan payload exists when dir-sync failed before GC")
                await model1.shutdown()
            }
            // Fresh repository & AppModel on the SAME vault directory while dir-sync STILL fails:
            let hook2 = StageHook()
            hook2.set { if $0 == .afterManifestRename { throw VaultError.ioFailure } }
            let repo2 = try LibraryRepository(directory: dir, provider: keys, vaultFailureInjector: { try hook2.run($0) })
            let model2 = AppModel(fixtureMode: true, repository: repo2, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r16h3b.\(UUID().uuidString)")))
            let g2 = model2.accessGeneration
            model2.retryStorage()
            for _ in 0..<200 where model2.accessGeneration == g2 { try await Task.sleep(for: .milliseconds(5)) }
            await model2.waitForSettingsWrite()
            if case .loaded(let j2) = AutomationRevocationJournal.load(for: dir) {
                XCTAssertTrue(j2.contains(AutomationRevocationJournal.read), "H3: Fresh repository startup MUST NOT delete opt-out journal while vault dir-sync fails")
            } else { XCTFail("Expected preserved journal on fresh startup") }
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(orphanName).path), "H3: Fresh repository load() MUST defer orphan payload removal while vault dir-sync fails")
            // Once dir-sync recovers and Storage Retry runs, journal and orphan payload clean up cleanly:
            hook2.set(nil)
            let g3 = model2.accessGeneration
            model2.retryStorage()
            for _ in 0..<200 where model2.accessGeneration == g3 { try await Task.sleep(for: .milliseconds(5)) }
            await model2.waitForSettingsWrite()
            if case .loaded(let j3) = AutomationRevocationJournal.load(for: dir) {
                XCTAssertFalse(j3.contains(AutomationRevocationJournal.read), "H3: Once vault dir-sync succeeds, stale journal entry cleans up")
            } else { XCTFail("Expected clean journal after dir-sync recovery") }
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(orphanName).path), "H3: Once vault dir-sync succeeds, deferred orphan payload is removed")
            await model2.shutdown()
        }

        // 4. Codex R16 M1: `shutdown()` drains canceled export workers so ZERO plaintext staging
        //    artifacts remain on disk for BOTH `exportCombination` AND `exportSelection`!
        for isSelectionExport in [false, true] {
            let dir = try makeDirectory()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
            _ = try await repo.load(now: Date())
            _ = try await repo.mutate { $0.settings.onboardingComplete = true; $0.settings.capturePaused = true }
            let ing = try await repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("shutdown-staging-cleanup".utf8))]), source: .init(), now: Date(), sessionIDs: [])
            let clipID = try XCTUnwrap(ing.state.lastUserCopyID)
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r16m1.\(UUID().uuidString)")))
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
            model.selectedIDs = [clipID]; model.selectionOrder = [clipID]
            let outDir = try makeDirectory()
            let dest = outDir.appendingPathComponent(isSelectionExport ? "sel-export" : "combo.txt")
            model.exportChooserOverride = { dest }
            let exportGate = Wave3Gate()
            exportGate.setArmed(true)
            model.beforeExportPublishForTesting = { await exportGate.waitIfArmed() }
            if isSelectionExport {
                model.exportSelection(format: .markdown, includeImages: false)
            } else {
                let token = model.prepareCombination(format: .newline)
                await model.waitForContentOperations()
                model.exportCombination(token: token)
            }
            await exportGate.requireEntered()
            // Staging artifact exists right now; verify strict POSIX permissions (0600 file / 0700 dir)
            // and prove `shutdown()` stays blocked until the export worker finishes and cleans up!
            let filesWhileStaged = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
            XCTAssertFalse(filesWhileStaged.isEmpty, "M1 precondition: staging artifact must exist before shutdown")
            for name in filesWhileStaged {
                let attrs = try FileManager.default.attributesOfItem(atPath: outDir.appendingPathComponent(name).path)
                let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
                XCTAssertEqual(perms, isSelectionExport ? 0o700 : 0o600, "M1: Expected strict staging permissions")
            }
            var shutdownCompleted = false
            let shutTask = Task { @MainActor in
                await model.shutdown()
                shutdownCompleted = true
            }
            for _ in 0..<20 {
                await Task.yield()
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertFalse(shutdownCompleted, "M1: shutdown() MUST remain blocked draining the gated export worker")
            exportGate.release()
            await shutTask.value
            XCTAssertTrue(shutdownCompleted)
            let filesAfterShutdown = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
            XCTAssertTrue(filesAfterShutdown.isEmpty, "M1 (\(isSelectionExport ? "selection" : "combination")): shutdown() MUST drain export worker and leave zero staging or destination artifacts")
        }

        // 5. Codex R16 M2 (strengthened in R17 L2): Six INDEPENDENT FIFO transactions (one per promotion
        //    path) where restrictive `7d -> 1h` retention is introduced AFTER each promotion has ALREADY
        //    entered FIFO (`await mutGate.requireEntered()`) — proving EVERY path enforces pending retention!
        for pathIndex in 0..<6 {
            let base = Date()
            let twoHoursAgo = base.addingTimeInterval(-2 * 3600)
            let dir = try makeDirectory()
            let mutGate = Wave3Gate()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys(), beforeMutation: { await mutGate.waitIfArmed() })
            _ = try await repo.load(now: base)
            let targetSnap = try await repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.retention = .sevenDays
                _ = try state.createStack(name: "M2Target-\(pathIndex)", itemIDs: [])
            }
            let targetStackID = try XCTUnwrap(targetSnap.state.stacks.first(where: { $0.name == "M2Target-\(pathIndex)" })?.id)
            let s = try await repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("m2-pending-\(pathIndex)".utf8))]), source: .init(), now: twoHoursAgo, sessionIDs: [])
            let clipID = try XCTUnwrap(s.state.lastUserCopyID)
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r16m2.\(pathIndex).\(UUID().uuidString)")), nowProvider: { base })
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            mutGate.setArmed(true)
            switch pathIndex {
            case 0: model.copyAndPinItem(clipID, dismissPalette: false)
            case 1: model.pinItem(clipID)
            case 2: model.setPinned(clipID, true)
            case 3:
                model.selectedIDs = [clipID]; model.selectionOrder = [clipID]
                model.createStack(name: "ShouldNotCreateM2-\(pathIndex)")
            case 4: model.addItems([clipID], toStack: targetStackID)
            default:
                let occ = try XCTUnwrap(model.state.items.first(where: { $0.id == clipID })?.occurrenceToken)
                model.acceptExplicitBatch([.libraryOccurrence(occ, requireRecent: true)], intoStackID: targetStackID)
            }
            await mutGate.requireEntered()
            // Introduce restrictive 7d -> 1h retention AFTER this specific promotion owns FIFO:
            model.updateSettings { $0.retention = .oneHour }
            mutGate.release()
            await model.waitForPendingMutations()
            await model.waitForSettingsWrite()
            let snapAfter = await repo.currentSnapshot()
            XCTAssertFalse(snapAfter.state.items.contains(where: { $0.id == clipID && $0.isPinned }), "M2 path \(pathIndex): Restrictive pending 7d->1h retention must prevent pinning 2h-old clip")
            XCTAssertFalse(snapAfter.state.stacks.contains(where: { $0.name == "ShouldNotCreateM2-\(pathIndex)" }), "M2 path \(pathIndex): must not create stack")
            XCTAssertTrue(snapAfter.state.stacks.first(where: { $0.id == targetStackID })?.memberships.isEmpty == true, "M2 path \(pathIndex): must not add to stack")
            await model.shutdown()
        }

        // 6. Codex R16 M3: Permission flipping to `.denied` AFTER `.afterManifestRename` (without throwing)
        //    triggers compensating pause restoration in `automationResumeCapture()`, verified by reopening disk!
        do {
            let dir = try makeDirectory()
            let keys = FixtureVaultKeys()
            let perm = PermBox()
            let hook = StageHook()
            let repo = try LibraryRepository(directory: dir, provider: keys, vaultFailureInjector: { try hook.run($0) })
            _ = try await repo.load(now: Date())
            _ = try await repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.captureEnabled = true
                state.settings.capturePaused = true
                state.settings.automationControlEnabled = true
            }
            let model = AppModel(
                fixtureMode: true,
                repository: repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r16m3.\(UUID().uuidString)")),
                monitorPermissionStatus: { perm.get() }
            )
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            let deadline30m = Date().addingTimeInterval(30 * 60)
            model.pause(until: deadline30m)
            await model.waitForPendingMutations()
            // Flip permission to `.denied` right inside `.afterManifestRename` (WITHOUT throwing!):
            hook.set { stage in
                if stage == .afterManifestRename { perm.set(.denied) }
            }
            let res = await model.automationResumeCapture()
            hook.set(nil)
            if case .failure(let code, _) = res {
                XCTAssertEqual(code, .unavailable, "M3: Post-rename monitor activation failure must return .unavailable")
            } else { XCTFail("M3: Expected .unavailable, got \(res)") }
            // Reopen from disk to prove the compensating transaction durably restored the 30m pause!
            let reloaded = try await repo.load(now: Date())
            XCTAssertEqual(reloaded.state.settings.capturePaused, true, "M3: Compensating restore must preserve capturePaused == true on disk")
            XCTAssertEqual(reloaded.state.settings.pauseUntil?.timeIntervalSince1970 ?? 0, deadline30m.timeIntervalSince1970, accuracy: 1.0, "M3: Compensating restore must preserve original pauseUntil on disk")
            await model.shutdown()
        }

        // 7. Codex R16 M5 + L3 + L2 + M6:
        //    (a) M5 + L3: Queue-retained expired clip invalidates Combination preview AND card thumbnails
        //        on both no-op and full apply paths, and `requestCardThumbnail` refuses expired queue-only images!
        //    (b) L2 / Claude L1: Denied `dragPayload(for:)` returns `isValidLocalDrag == false`!
        //    (c) M6: `deleteAllData()` immediately clears `LibraryRepository` lookup cache (`lookupCacheCountForTesting == 0`)!
        do {
            let base = Date()
            let clock = ClockBox(base)
            let dir = try makeDirectory()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys(), clock: { clock.now() })
            _ = try await repo.load(now: base)
            _ = try await repo.mutate { $0.settings.onboardingComplete = true; $0.settings.capturePaused = true; $0.settings.retention = .oneHour }
            let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
            let pngData = try XCTUnwrap(Data(base64Encoded: pngBase64))
            let almostExp = base.addingTimeInterval(-3500)
            let imgIng = try await repo.ingest(ClipPayload(representations: [.init(type: "public.png", data: pngData)]), source: .init(), now: almostExp, sessionIDs: [])
            let imgID = try XCTUnwrap(imgIng.state.lastUserCopyID)
            let txtIng = try await repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("combo-expire-m5".utf8))]), source: .init(), now: almostExp, sessionIDs: [])
            let txtID = try XCTUnwrap(txtIng.state.lastUserCopyID)
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r16m5.\(UUID().uuidString)")), nowProvider: { clock.now() })
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            // Start queue retaining BOTH clips, prepare combination on txtID, load thumbnail on imgID:
            model.selectedIDs = [imgID, txtID]; model.selectionOrder = [imgID, txtID]
            model.startQueue(mode: .copy)
            await model.waitForContentOperations()
            XCTAssertNotNil(model.queue)
            model.selectedIDs = [txtID]; model.selectionOrder = [txtID]
            _ = model.prepareCombination(format: .newline)
            await model.waitForContentOperations()
            XCTAssertFalse(model.combinationPreview.isEmpty)
            model.requestCardThumbnail(imgID)
            await model.waitForContentOperations()
            XCTAssertNotNil(model.cardThumbnails[imgID])
            // Confirm repo lookup cache is populated right now (M6 precondition):
            let cacheBeforeDelete = await repo.lookupCacheCountForTesting
            XCTAssertGreaterThan(cacheBeforeDelete, 0, "M6 precondition: lookup cache populated")

            // Advance clock past 1h retention and run maintenance tick (queue retains both clips with `isRecent == false`!):
            clock.set(base.addingTimeInterval(200))
            model.runMaintenanceTickForTesting()
            await model.waitForPendingMutations()
            XCTAssertTrue(model.combinationPreview.isEmpty, "M5: Expired queue-retained clip must clear Combination preview")
            XCTAssertNil(model.cardThumbnails[imgID], "L3: Expired queue-retained image must be pruned from cardThumbnails")
            XCTAssertNotNil(model.queue, "M5: Independently authorized queue must stay alive")
            // Requesting thumbnail again for expired queue-only image must NOT repopulate cache:
            model.requestCardThumbnail(imgID)
            await model.waitForContentOperations()
            XCTAssertNil(model.cardThumbnails[imgID], "L3: requestCardThumbnail must refuse expired queue-only image")

            // L2 / Claude L1: Denied production `dragPayload(for:)` must produce invalid local drag token!
            let expiredItem = try XCTUnwrap(model.state.items.first(where: { $0.id == txtID }))
            let deniedDrag = model.dragPayload(for: expiredItem)
            XCTAssertFalse(deniedDrag.isValidLocalDrag, "L2: Denied production dragPayload must report isValidLocalDrag == false")
            XCTAssertFalse(deniedDrag.internalToken.isValidLocalDrag, "L2: Denied production internalToken must report isValidLocalDrag == false")
            XCTAssertTrue(deniedDrag.authorizedOutboundUTF8Data().isEmpty)

            // M6 (strengthened in R17 L2): Repopulate repo lookup cache IMMEDIATELY before `deleteAllData()`
            // (after maintenance tick) and prove `deleteAllData()` immediately releases it to 0!
            _ = try await repo.payloadIfLive(txtID, requireOrdinarilyEligible: false)
            let cacheRightBeforeDelete = await repo.lookupCacheCountForTesting
            XCTAssertGreaterThan(cacheRightBeforeDelete, 0, "M6 precondition: lookup cache must be populated immediately before Delete All Data")
            model.deleteAllData()
            await model.waitForPendingMutations()
            let cacheAfterDelete = await repo.lookupCacheCountForTesting
            XCTAssertEqual(cacheAfterDelete, 0, "M6: Delete All Data must immediately release cached ClipboardItem metadata")
            await model.shutdown()
        }

        // 8. Codex R16 L1: Equal-timestamp batch insertion tie-breaking matches identically between
        //    UI search (`AppModel.searchQuery`) and repository search (`LibraryRepository.search`)!
        do {
            let dir = try makeDirectory()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
            _ = try await repo.load(now: Date())
            _ = try await repo.mutate { $0.settings.onboardingComplete = true; $0.settings.capturePaused = true }
            let sameT = Date()
            let (_, batchRes) = try await repo.insertExplicitBatch(
                [
                    .external(payload: ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("batch-tie-first".utf8))]), source: .init()),
                    .external(payload: ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("batch-tie-second".utf8))]), source: .init())
                ],
                now: sameT
            )
            XCTAssertEqual(batchRes.insertedItemIDs.count, 2)
            let firstID = batchRes.insertedItemIDs[0]
            let secondID = batchRes.insertedItemIDs[1]
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r16l1.\(UUID().uuidString)")))
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            let repoMatches = try await repo.search("batch-tie")
            model.searchQuery = "batch-tie"
            await model.waitForFullTextHydration()
            XCTAssertEqual(repoMatches.map(\.id), [secondID, firstID], "L1: Repository search orders later batch insertion first on equal timestamp")
            XCTAssertEqual(model.visibleItems.map(\.id), repoMatches.map(\.id), "L1: UI search MUST match repository search order without reversing equal-timestamp ties")
            await model.shutdown()
        }

        // 9. Codex R16 M4: UI `copySnippet` bounded final privacy-policy rescan catches a matching
        //    Secret Ignore Rule added AFTER clipboard read and BEFORE final write (zero unchecked interval)!
        do {
            final class SyncBarrier: @unchecked Sendable {
                private let enteredGroup = DispatchGroup()
                private let releaseSem = DispatchSemaphore(value: 0)
                private let lock = NSLock()
                private var armed = false
                private var entered = false
                func arm() { lock.withLock { armed = true; entered = false; enteredGroup.enter() } }
                func hit() {
                    let wait: Bool = lock.withLock {
                        guard armed, !entered else { return false }
                        entered = true; enteredGroup.leave(); return true
                    }
                    if wait { _ = releaseSem.wait(timeout: .now() + 5) }
                }
                func waitEntered() async {
                    let ok: Bool = await withCheckedContinuation { c in
                        DispatchQueue.global().async { c.resume(returning: self.enteredGroup.wait(timeout: .now() + 5) == .success) }
                    }
                    XCTAssertTrue(ok, "M4 SyncBarrier waitEntered timed out")
                }
                func release() { lock.withLock { armed = false }; releaseSem.signal() }
            }
            let dir = try makeDirectory()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
            _ = try await repo.load(now: Date())
            let snipID = UUID()
            _ = try await repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                _ = try state.createSnippet(id: snipID, title: "DynSecret", body: "Val={{clipboard}}", now: Date())
            }
            let board = NSPasteboard(name: .init("org.madeordinary.winnel.r16m4.\(UUID().uuidString)"))
            board.clearContents()
            board.setString("DYNAMIC-SECRET-R16", forType: .string)
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: board, monitorPermissionStatus: { .allowed })
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            // Stall snippet AFTER clipboard read inside `ValidatedOutboundPayload` construction, then
            // add a matching Secret Ignore Rule while stalled -> bounded final rescan MUST catch it!
            let barrier = SyncBarrier()
            barrier.arm()
            PasteboardService.ValidatedOutboundPayload.testSingleLineClassificationHook = { _ in barrier.hit() }
            defer { PasteboardService.ValidatedOutboundPayload.testSingleLineClassificationHook = nil }
            model.copySnippet(snipID, dismissPalette: false)
            await barrier.waitEntered()
            // Add matching secret rule AFTER clipboard read succeeded:
            XCTAssertTrue(model.addCustomIgnoreRule(name: "DynBlock", pattern: "DYNAMIC-SECRET-R16"))
            barrier.release()
            await model.waitForSettingsWrite()
            await model.waitForContentOperations()
            XCTAssertEqual(board.string(forType: .string), "DYNAMIC-SECRET-R16", "M4: Rule added after read must block snippet write and leave clipboard untouched")
            XCTAssertTrue(model.status.contains("privacy rule"), "M4: Expected privacy refusal status, got: \(model.status)")
            await model.shutdown()
        }
    }

    /// Round 17 regressions covering Codex R17 H1–H4, M1–M6, L1, L2 + Claude R17 L1, L2, N1.
    @MainActor
    func testR17DurabilityCancelQuitResumeSmartColSearchOCRExportModalAndShelfTitle() async throws {
        final class StageHook: @unchecked Sendable {
            private let lock = NSLock()
            private var fn: (@Sendable (VaultCommitStage) throws -> Void)?
            func set(_ f: (@Sendable (VaultCommitStage) throws -> Void)?) { lock.withLock { fn = f } }
            func run(_ stage: VaultCommitStage) throws {
                let current = lock.withLock { fn }
                try current?(stage)
            }
        }
        final class PermBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: ClipboardAccessStatus = .allowed
            func set(_ v: ClipboardAccessStatus) { lock.withLock { value = v } }
            func get() -> ClipboardAccessStatus { lock.withLock { value } }
        }
        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var current: Date
            init(_ d: Date) { current = d }
            func set(_ d: Date) { lock.withLock { current = d } }
            func now() -> Date { lock.withLock { current } }
        }
        final class BoolFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set(_ v: Bool) { lock.withLock { value = v } }
            var isOn: Bool { lock.withLock { value } }
        }
        struct StaticOCR: TextRecognizing {
            let text: String?
            func recognizeText(from imageData: Data) async throws -> String? { text }
        }
        defer {
            AutomationRevocationJournal.testBeforeRenameHook = nil
            AutomationRevocationJournal.testBeforeUnlinkHook = nil
            AutomationRevocationJournal.testSyncParentDirectoryHook = nil
        }

        // 1. Codex R17 H1: Newer RAM-only snapshot carrying `manifestDirSyncPending == true` overtaking
        //    a delayed Read-OFF settings completion MUST NOT conceal the unconfirmed OFF or allow wake
        //    reconciliation to discard the sibling opt-out journal before vault dir-sync succeeds!
        do {
            let dir = try makeDirectory()
            let hook = StageHook()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys(), vaultFailureInjector: { try hook.run($0) })
            _ = try await repo.load(now: Date())
            _ = try await repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.captureEnabled = true
                state.settings.capturePaused = true
                state.settings.retention = .ramOnly
                state.settings.automationReadEnabled = true
            }
            let board = NSPasteboard(name: .init("org.madeordinary.winnel.r17h1.\(UUID().uuidString)"))
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: board, monitorPermissionStatus: { .allowed })
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            let applyGate = Wave3Gate()
            applyGate.setArmed(true)
            model.beforeSettingsApply = { await applyGate.waitIfArmed() }
            // Disable Read: journal succeeds, manifest dir-sync fails, settings completion pauses before apply:
            hook.set { if $0 == .afterManifestRename { throw VaultError.ioFailure } }
            model.updateSettings { $0.automationReadEnabled = nil }
            await applyGate.requireEntered()
            // A RAM-only capture now advances repository revision while Read is OFF and `manifestDirSyncPending == true`:
            let ramSnap = try await repo.ingest(
                ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("ram-overtake-h1".utf8))]),
                source: .init(),
                now: Date(),
                sessionIDs: []
            )
            XCTAssertTrue(ramSnap.manifestDirSyncPending, "H1 precondition: RAM-only snapshot carries pending manifest dir-sync")
            // Apply newer RAM-only snapshot through AppModel BEFORE releasing the delayed Read-OFF settings completion:
            model.runMaintenanceTickForTesting()
            for _ in 0..<200 where !model.state.items.contains(where: { $0.textPreview.contains("ram-overtake-h1") }) {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(model.state.items.contains(where: { $0.textPreview.contains("ram-overtake-h1") }), "H1 precondition (L1): Newer RAM-only snapshot MUST be adopted before releasing delayed Read-OFF completion")
            // Now release the delayed Read-OFF settings completion:
            applyGate.release()
            await model.waitForSettingsWrite()
            model.beforeSettingsApply = nil
            // Trigger wake reconciliation while vault dir-sync STILL fails: journal MUST be preserved!
            model.handleLifecycleSuspension(screenLocked: false)
            model.resumeAfterWake()
            for _ in 0..<200 where model.isLifecycleSuspended { try await Task.sleep(for: .milliseconds(5)) }
            await model.waitForPendingMutations()
            await model.waitForSettingsWrite()
            if case .loaded(let journalWhileFailing) = AutomationRevocationJournal.load(for: dir) {
                XCTAssertTrue(journalWhileFailing.contains(AutomationRevocationJournal.read), "H1: Wake reconciliation MUST preserve sibling journal while vault dir-sync fails")
            } else { XCTFail("H1: Expected preserved journal while vault dir-sync fails") }
            // Once vault dir-sync recovers, wake reconciliation confirms dir-sync and cleans up the journal!
            hook.set(nil)
            model.handleLifecycleSuspension(screenLocked: false)
            model.resumeAfterWake()
            for _ in 0..<200 where model.isLifecycleSuspended { try await Task.sleep(for: .milliseconds(5)) }
            await model.waitForPendingMutations()
            if case .loaded(let journalAfterRecovery) = AutomationRevocationJournal.load(for: dir) {
                XCTAssertFalse(journalAfterRecovery.contains(AutomationRevocationJournal.read), "H1: Once vault dir-sync succeeds, journal entry cleans up")
            } else { XCTFail("H1: Expected clean journal after vault dir-sync recovery") }
            await model.shutdown()
        }

        // 2. Codex R17 H2 + Claude R17 N1: Cancel Quit MUST preserve unsaved RAM-only items AND their
        //    actual payloads; confirmed quit MUST discard them; and if shutdown's explicit dir-sync
        //    succeeds after a GC+dir-sync warning, canceling quit must NOT show false dir-sync wording!
        do {
            let dir = try makeDirectory()
            let hook = StageHook()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys(), vaultFailureInjector: { try hook.run($0) })
            _ = try await repo.load(now: Date())
            _ = try await repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.retention = .ramOnly
                state.settings.automationReadEnabled = true
            }
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r17h2.\(UUID().uuidString)")))
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            let ing = try await repo.ingest(
                ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("preserve-ram-on-cancel-quit-h2".utf8))]),
                source: .init(),
                now: Date(),
                sessionIDs: []
            )
            let ramID = try XCTUnwrap(ing.state.lastUserCopyID)
            model.runMaintenanceTickForTesting()
            await model.waitForPendingMutations()
            XCTAssertTrue(model.state.items.contains(where: { $0.id == ramID }))

            // Fail BOTH journal AND manifest dir-sync on Read OFF, then attempt shutdown:
            AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
            hook.set { if $0 == .afterManifestRename { throw VaultError.ioFailure } }
            model.updateSettings { $0.automationReadEnabled = nil }
            await model.waitForSettingsWrite()
            XCTAssertTrue(model.hasUnpersistedAutomationOptOut)
            await model.shutdown()
            XCTAssertTrue(model.shutdownNeedsQuitConfirmation, "H2 precondition: shutdown requires quit confirmation")

            // User clicks Cancel Quit: unsaved RAM-only item AND its payload MUST survive intact!
            model.cancelIncompleteShutdownForUserRetry()
            XCTAssertTrue(model.state.items.contains(where: { $0.id == ramID }), "H2: Cancel Quit MUST preserve unsaved RAM-only items in UI state")
            let livePayloadAfterCancel = try await repo.payloadIfLive(ramID)
            XCTAssertEqual(livePayloadAfterCancel?.plainText, "preserve-ram-on-cancel-quit-h2", "H2: Cancel Quit MUST preserve actual volatile payload bytes")

            // User now clicks Quit Anyway (confirmed quit): RAM-only item & payload MUST be discarded!
            hook.set(nil)
            AutomationRevocationJournal.testBeforeRenameHook = nil
            await model.finalizeShutdownAfterUserConfirmedQuit()
            let payloadAfterConfirmedQuit = try await repo.payloadIfLive(ramID)
            XCTAssertNil(payloadAfterConfirmedQuit, "H2: Confirmed quit MUST discard volatile RAM-only payloads")
            let memIDsAfterConfirmedQuit = await repo.memoryPayloadIDs
            XCTAssertTrue(memIDsAfterConfirmedQuit.isEmpty)

            // Claude R17 N1 (strengthened in R18 L1): When shutdown's explicit `syncManifestDirectory()`
            // succeeds after a commit-stage `.afterManifestRename` failure (while another unrelated
            // obligation keeps quit confirmation open), canceling quit must NOT show false storage-directory
            // sync failure wording!
            let dirN1 = try makeDirectory()
            let hookN1 = StageHook()
            let firedOnceN1 = BoolFlag()
            let repoN1 = try LibraryRepository(directory: dirN1, provider: FixtureVaultKeys(), vaultFailureInjector: { try hookN1.run($0) })
            _ = try await repoN1.load(now: Date())
            _ = try await repoN1.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.automationReadEnabled = true
            }
            let modelN1 = AppModel(fixtureMode: true, repository: repoN1, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r17n1.\(UUID().uuidString)")))
            let gn0 = modelN1.accessGeneration
            modelN1.retryStorage()
            for _ in 0..<200 where modelN1.accessGeneration == gn0 { try await Task.sleep(for: .milliseconds(5)) }
            // Fail journal AND `.afterManifestRename` on Read OFF so `hasUnpersistedAutomationOptOut == true`,
            // then seed an already-aged clip directly into `repoN1` right BEFORE `shutdown()` so
            // `shutdown()`'s own mutate actually commits (hitting `firedOnceN1` at `.afterManifestRename`),
            // and `shutdown()`'s explicit `syncManifestDirectory()` immediately succeeds on retry!
            let baseN1 = Date()
            _ = try await repoN1.mutate { $0.settings.retention = .oneHour }
            AutomationRevocationJournal.testBeforeRenameHook = { _, _, _ in false }
            hookN1.set { stage in
                if stage == .afterManifestRename && !firedOnceN1.isOn {
                    firedOnceN1.set(true)
                    throw VaultError.ioFailure
                }
            }
            modelN1.updateSettings { $0.automationReadEnabled = nil }
            await modelN1.waitForSettingsWrite()
            hookN1.set(nil)
            _ = try await repoN1.ingest(
                ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("expire-on-shutdown-n1".utf8))]),
                source: .init(),
                now: baseN1.addingTimeInterval(-7200),
                sessionIDs: []
            )
            // Arm single-shot `.afterManifestRename` for shutdown's expiring-clip commit so
            // shutdown's explicit `syncManifestDirectory()` succeeds on retry and clears the dir-sync flag!
            firedOnceN1.set(false)
            hookN1.set { stage in
                if stage == .afterManifestRename && !firedOnceN1.isOn {
                    firedOnceN1.set(true)
                    throw VaultError.ioFailure
                }
            }
            modelN1.recoveryMessage = nil
            await modelN1.shutdown()
            XCTAssertFalse(modelN1.shutdownNeedsQuitConfirmation, "N1: Explicit shutdown dir-sync succeeded, clearing unpersisted opt-out")
            XCTAssertFalse(modelN1.recoveryMessage?.contains("storage directory") == true, "N1: Successful explicit dir-sync must NOT leave false storage-directory sync recovery wording, got: \(modelN1.recoveryMessage ?? "nil")")
            hookN1.set(nil)
            AutomationRevocationJournal.testBeforeRenameHook = nil
        }

        // 3. Codex R17 H3: Cold-start journal hydration MUST treat visible journal entries as
        //    immediately fail-closed revocations with UNCONFIRMED parent-dir durability until
        //    `syncDirectory` succeeds — locked quit MUST NOT skip manifest fallback or quit warning!
        do {
            let dir = try makeDirectory()
            let keys = FixtureVaultKeys()
            do {
                let seedRepo = try LibraryRepository(directory: dir, provider: keys)
                _ = try await seedRepo.load(now: Date())
                _ = try await seedRepo.mutate { state in
                    state.settings.onboardingComplete = true
                    state.settings.capturePaused = true
                    state.settings.vaultLockEnabled = true
                    state.settings.automationReadEnabled = true
                }
            }
            // Write visible sibling journal file (simulating rename succeeded while parent dir-sync failed earlier):
            XCTAssertTrue(AutomationRevocationJournal.add([AutomationRevocationJournal.read], for: dir))
            // Fresh locked process starts while BOTH journal parent dir-sync AND vault dir-sync fail:
            AutomationRevocationJournal.testSyncParentDirectoryHook = { _ in false }
            let hook = StageHook()
            hook.set { if $0 == .afterManifestRename { throw VaultError.ioFailure } }
            let freshRepo = try LibraryRepository(directory: dir, provider: keys, vaultFailureInjector: { try hook.run($0) })
            let freshModel = AppModel(
                fixtureMode: true,
                repository: freshRepo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r17h3.\(UUID().uuidString)")),
                deviceAuthenticator: Wave3MockAuth()
            )
            let g0 = freshModel.accessGeneration
            freshModel.retryStorage()
            for _ in 0..<200 where freshModel.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(freshModel.isLibraryLocked, "H3 precondition: starts locked")
            XCTAssertFalse(freshModel.effectiveAutomationReadAuthorized, "H3: Cold-loaded journal entry must be immediately fail-closed")
            XCTAssertTrue(freshModel.hasUnpersistedAutomationOptOut, "H3: Cold-loaded journal entry with failing parent dir-sync must NOT be treated as durably confirmed")
            await freshModel.shutdown()
            XCTAssertTrue(freshModel.shutdownNeedsQuitConfirmation, "H3: Locked quit MUST warn when neither journal parent dir-sync nor manifest fallback succeeded")
            // Now allow vault manifest dir-sync while journal parent dir-sync STILL fails:
            // locked quit MUST run manifest fallback, persist Read=OFF durably, and allow quit!
            freshModel.cancelIncompleteShutdownForUserRetry()
            hook.set(nil)
            await freshModel.shutdown()
            XCTAssertFalse(freshModel.shutdownNeedsQuitConfirmation, "H3: Locked quit succeeds once manifest fallback durably commits Read OFF")
            let rawManifest = try await freshRepo.load(now: Date())
            XCTAssertFalse(rawManifest.state.settings.effectiveAutomationReadEnabled, "H3: Manifest fallback on locked quit must commit Read OFF to disk")
            AutomationRevocationJournal.testSyncParentDirectoryHook = nil
        }

        // 4. Codex R17 H4 + Claude R17 L2: Failed compensating pause restoration in `automationResumeCapture()`
        //    MUST NOT silently swallow storage I/O errors or lose a timed pause, AND `snapshot.warning`
        //    post-commit returns MUST also run compensating pause restoration!
        do {
            // (a) Compensating restore throws `ioFailure`: must return `.storageFailed`, raise recovery, keep paused!
            let dirA = try makeDirectory()
            let permA = PermBox()
            let hookA = StageHook()
            let failNextBeforeRename = BoolFlag()
            let repoA = try LibraryRepository(directory: dirA, provider: FixtureVaultKeys(), vaultFailureInjector: { try hookA.run($0) })
            _ = try await repoA.load(now: Date())
            _ = try await repoA.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.captureEnabled = true
                state.settings.capturePaused = true
                state.settings.automationControlEnabled = true
            }
            let modelA = AppModel(
                fixtureMode: true,
                repository: repoA,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r17h4a.\(UUID().uuidString)")),
                monitorPermissionStatus: { permA.get() }
            )
            let ga0 = modelA.accessGeneration
            modelA.retryStorage()
            for _ in 0..<200 where modelA.accessGeneration == ga0 { try await Task.sleep(for: .milliseconds(5)) }
            let deadline30m = Date().addingTimeInterval(30 * 60)
            modelA.pause(until: deadline30m)
            await modelA.waitForPendingMutations()
            hookA.set { stage in
                if stage == .afterManifestRename && !failNextBeforeRename.isOn {
                    permA.set(.denied)
                    failNextBeforeRename.set(true)
                } else if stage == .beforeManifestRename && failNextBeforeRename.isOn {
                    throw VaultError.ioFailure
                }
            }
            let resA = await modelA.automationResumeCapture()
            hookA.set(nil)
            if case .failure(let code, _) = resA {
                XCTAssertEqual(code, .storageFailed, "H4/Claude L2: Failed compensating restore MUST return .storageFailed (not silently swallow via try?)")
            } else { XCTFail("H4: Expected .storageFailed, got \(resA)") }
            XCTAssertNotNil(modelA.recoveryMessage, "H4/Claude L2: Failed compensating restore must surface recovery")
            XCTAssertNotEqual(modelA.captureState, .active, "H4: Capture must remain conservatively paused after failed restore")
            await modelA.shutdown()

            // (b) `snapshot.warning == true` (`.afterManifestRename` dir-sync failure on first commit only):
            //     compensating restore runs and restores the 30-minute timed pause on disk!
            let dirB = try makeDirectory()
            let hookB = StageHook()
            let firedOnce = BoolFlag()
            let repoB = try LibraryRepository(directory: dirB, provider: FixtureVaultKeys(), vaultFailureInjector: { try hookB.run($0) })
            _ = try await repoB.load(now: Date())
            _ = try await repoB.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.captureEnabled = true
                state.settings.capturePaused = true
                state.settings.automationControlEnabled = true
            }
            let modelB = AppModel(
                fixtureMode: true,
                repository: repoB,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r17h4b.\(UUID().uuidString)")),
                monitorPermissionStatus: { .allowed }
            )
            let gb0 = modelB.accessGeneration
            modelB.retryStorage()
            for _ in 0..<200 where modelB.accessGeneration == gb0 { try await Task.sleep(for: .milliseconds(5)) }
            let deadlineB = Date().addingTimeInterval(30 * 60)
            modelB.pause(until: deadlineB)
            await modelB.waitForPendingMutations()
            hookB.set { stage in
                if stage == .afterManifestRename && !firedOnce.isOn {
                    firedOnce.set(true)
                    throw VaultError.ioFailure
                }
            }
            let resB = await modelB.automationResumeCapture()
            hookB.set(nil)
            if case .failure(let code, _) = resB {
                XCTAssertEqual(code, .storageFailed, "H4: snapshot.warning must return .storageFailed")
            } else { XCTFail("H4: Expected .storageFailed, got \(resB)") }
            let reloadedB = try await repoB.load(now: Date())
            XCTAssertEqual(reloadedB.state.settings.pauseUntil?.timeIntervalSince1970 ?? 0, deadlineB.timeIntervalSince1970, accuracy: 1.0, "H4: Compensating restore after snapshot.warning must restore timed pause on disk")
            await modelB.shutdown()
        }

        // 5. Codex R17 M1: Smart Collections MUST repopulate after wake AND unlock (never left empty
        //    by `reopenDragAccessGate()` incrementing `accessGeneration` after `apply()`!).
        do {
            let dir = try makeDirectory()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
            _ = try await repo.load(now: Date())
            let smartCol = SmartCollection(name: "SwiftLinks", query: "smartcol-m1-needle", createdAt: Date())
            _ = try await repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.vaultLockEnabled = true
                state.smartCollections = [smartCol]
            }
            _ = try await repo.ingest(
                ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("hello smartcol-m1-needle world".utf8))]),
                source: .init(),
                now: Date(),
                sessionIDs: []
            )
            let model = AppModel(
                fixtureMode: true,
                repository: repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r17m1.\(UUID().uuidString)")),
                deviceAuthenticator: Wave3MockAuth()
            )
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
            // Unlock from locked startup -> Smart Collection count MUST populate to 1!
            await model.unlockLibrary()
            for _ in 0..<200 where model.smartCollectionCounts[smartCol.id] != 1 { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(model.smartCollectionCounts[smartCol.id], 1, "M1: Smart Collection must populate after unlockLibrary()")
            // Disable vault lock so sleep does not re-lock, then sleep & wake -> Smart Collection MUST repopulate to 1!
            let disabledLock = await model.setVaultLockEnabled(false)
            XCTAssertTrue(disabledLock)
            model.handleLifecycleSuspension(screenLocked: false)
            XCTAssertTrue(model.smartCollectionCounts.isEmpty)
            model.resumeAfterWake()
            for _ in 0..<200 where model.smartCollectionCounts[smartCol.id] != 1 { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(model.smartCollectionCounts[smartCol.id], 1, "M1: Smart Collection must repopulate after resumeAfterWake()")
            await model.shutdown()
        }

        // 6. Codex R17 M2: Full-text UI search MUST NOT publish or cache a truncated clip that expires
        //    during suspended payload hydration, and queue-retained expired clips MUST be pruned from `fullTextIndex`!
        do {
            let base = Date()
            let clock = ClockBox(base)
            let readGate = Wave3Gate()
            let dir = try makeDirectory()
            let repo = try LibraryRepository(
                directory: dir,
                provider: FixtureVaultKeys(),
                beforePayloadRead: { _ in await readGate.waitIfArmed() },
                clock: { clock.now() }
            )
            _ = try await repo.load(now: base)
            _ = try await repo.mutate { $0.settings.onboardingComplete = true; $0.settings.capturePaused = true; $0.settings.retention = .oneHour }
            let longPayload = String(repeating: "a", count: 5_000) + " NEEDLE_R17_M2_TAIL"
            let almostExp = base.addingTimeInterval(-3500)
            let ing = try await repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(longPayload.utf8))]), source: .init(), now: almostExp, sessionIDs: [])
            let clipID = try XCTUnwrap(ing.state.lastUserCopyID)
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r17m2.\(UUID().uuidString)")), nowProvider: { clock.now() })
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            readGate.setArmed(true)
            model.searchQuery = "NEEDLE_R17_M2_TAIL"
            await readGate.requireEntered()
            // Advance clock past 1h retention while `payloadTextForSearch` is suspended:
            clock.set(base.addingTimeInterval(200))
            readGate.release()
            await model.waitForFullTextHydration()
            XCTAssertFalse(model.visibleItems.contains(where: { $0.id == clipID }), "M2: Clip expiring during full-text hydration MUST NOT publish in search results")
            XCTAssertEqual(model.fullTextCachedCount, 0, "M2: Expired clip MUST NOT enter fullTextIndex")

            // Also verify a queue-retained expired clip gets pruned out of `fullTextIndex`!
            let baseQ = base.addingTimeInterval(200)
            let qAlmostExp = baseQ.addingTimeInterval(-3500)
            let qPayload = String(repeating: "b", count: 5_000) + " QUEUE_FT_PRUNE_R17"
            let qIng = try await repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(qPayload.utf8))]), source: .init(), now: qAlmostExp, sessionIDs: [])
            let qClipID = try XCTUnwrap(qIng.state.lastUserCopyID)
            model.runMaintenanceTickForTesting()
            await model.waitForPendingMutations()
            model.selectedIDs = [qClipID]; model.selectionOrder = [qClipID]
            model.startQueue(mode: .copy)
            await model.waitForContentOperations()
            model.searchQuery = "QUEUE_FT_PRUNE_R17"
            await model.waitForFullTextHydration()
            XCTAssertEqual(model.fullTextCachedCount, 1, "M2 precondition: active queue clip cached in fullTextIndex before expiry")
            clock.set(baseQ.addingTimeInterval(200))
            model.runMaintenanceTickForTesting()
            await model.waitForPendingMutations()
            XCTAssertNotNil(model.queue, "M2 precondition: queue retains expired item")
            XCTAssertEqual(model.fullTextCachedCount, 0, "M2: Queue-retained expired clip MUST be pruned from fullTextIndex")
            XCTAssertFalse(model.visibleItems.contains(where: { $0.id == qClipID }), "M2: Queue-retained expired clip MUST be filtered from search results")
            await model.shutdown()
        }

        // 7. Codex R17 M3 + Claude R17 L1:
        //    (a) M3: Mixed OCR batch (1 saved persisted image + 1 unsaved session-only image): expiring
        //        the unsaved image during the persisted image's save MUST filter it from `sessionOnlyIDs`!
        //    (b) Claude L1: In `.cleanupFailed` (`manifestDirSyncPending == true`), `extractTextFromImage`
        //        on a RAM-only no-write image MUST publish `explicitOCRResult` (NOT wipe via spurious `fail`),
        //        and `currentSnapshot()` must set `manifestDirSyncPending == true`, `manifestDurabilityUnconfirmed == false`!
        do {
            let base = Date()
            let clock = ClockBox(base)
            let hook = StageHook()
            let dir = try makeDirectory()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys(), vaultFailureInjector: { try hook.run($0) }, clock: { clock.now() })
            _ = try await repo.load(now: base)
            _ = try await repo.mutate { $0.settings.onboardingComplete = true; $0.settings.capturePaused = true; $0.settings.retention = .oneHour }
            let pngData = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
            let savedIng = try await repo.ingest(ClipPayload(representations: [.init(type: "public.png", data: pngData)]), source: .init(), now: base, sessionIDs: [])
            let savedID = try XCTUnwrap(savedIng.state.lastUserCopyID)
            _ = try await repo.mutate { try $0.setPinned(savedID, true, now: base) }
            // Switch to RAM-only? No — keep 1h retention and make the second image exceed OCR budget?
            // Even cleaner: use RAM-only retention for mixed batch (savedID persists, unsavedID is session-only!),
            // wait: under `.ramOnly`, retention has no duration! Under `.oneHour`, fill OCR budget or use
            // `alreadyPersistedIDs` + `sessionOnlyIDs` — even better: `alreadyPersistedIDs` IS revalidated
            // by the exact same `filterFreshEligible`, AND we can force `sessionOnlyIDs` under `.oneHour`
            // by keeping a small `VaultLimits(manifestBytes: ...)` so only the saved image fits manifest!
            let smallDir = try makeDirectory()
            let smallClock = ClockBox(base)
            let smallHook = StageHook()
            let smallRepo = try LibraryRepository(
                directory: smallDir,
                provider: FixtureVaultKeys(),
                vaultLimits: VaultLimits(payloadBytes: 20 * 1024 * 1024, manifestBytes: 4_096, totalBytes: 256 * 1024 * 1024),
                vaultFailureInjector: { try smallHook.run($0) },
                clock: { smallClock.now() }
            )
            _ = try await smallRepo.load(now: base)
            _ = try await smallRepo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.retention = .oneHour
            }
            let s1 = try await smallRepo.ingest(ClipPayload(representations: [.init(type: "public.png", data: pngData)]), source: .init(), now: base, sessionIDs: [])
            let pID = try XCTUnwrap(s1.state.lastUserCopyID)
            _ = try await smallRepo.mutate { try $0.setPinned(pID, true, now: base) }
            // Different PNG bytes (different fingerprint) copied 3500s ago:
            let png2Data = pngData + Data([0x00])
            let s2 = try await smallRepo.ingest(ClipPayload(representations: [.init(type: "public.png", data: png2Data)]), source: .init(), now: base.addingTimeInterval(-3500), sessionIDs: [])
            let uID = try XCTUnwrap(s2.state.lastUserCopyID)
            let smallSnap = await smallRepo.currentSnapshot()
            let pItem = try XCTUnwrap(smallSnap.state.items.first(where: { $0.id == pID }))
            let uItem = try XCTUnwrap(smallSnap.state.items.first(where: { $0.id == uID }))
            // Saved image has small text (fits 3 KiB target budget -> persisted); unsaved image has 3.5 KiB text (exceeds 3 KiB -> sessionOnly!):
            let smallText = "saved-ocr-ok"
            let bigText = String(repeating: "X", count: 3_400)
            // Advance clock past `uItem`'s 1h deadline during `.beforeManifestRename` of `pItem`:
            smallHook.set { stage in
                if stage == .beforeManifestRename {
                    smallClock.set(base.addingTimeInterval(200))
                }
            }
            let batchRes = try await smallRepo.applyOCRBatch([
                OCRBatchUpdate(itemID: pID, fingerprint: pItem.fingerprint, occurrence: pItem.occurrenceToken, text: smallText, status: .completedWithText),
                OCRBatchUpdate(itemID: uID, fingerprint: uItem.fingerprint, occurrence: uItem.occurrenceToken, text: bigText, status: .completedWithText)
            ])
            smallHook.set(nil)
            XCTAssertEqual(batchRes?.persistedIDs, Set([pID]), "M3: Saved image OCR must persist")
            XCTAssertTrue(batchRes?.sessionOnlyIDs.isEmpty == true, "M3: Unsaved image expiring during mixed OCR batch save MUST be filtered out of sessionOnlyIDs")

            // Claude L1: RAM-only no-write OCR while `manifestDirSyncPending == true` MUST succeed and publish!
            _ = try await repo.mutate { $0.settings.retention = .ramOnly }
            hook.set { if $0 == .afterManifestRename { throw VaultError.ioFailure } }
            let ramImg = try await repo.ingest(ClipPayload(representations: [.init(type: "public.png", data: png2Data)]), source: .init(), now: base, sessionIDs: [])
            let ramImgID = try XCTUnwrap(ramImg.state.lastUserCopyID)
            // Trigger one manifest commit failing `.afterManifestRename` so `manifestDirSyncPending == true`:
            _ = try await repo.mutate { $0.settings.plainTextByDefault = true }
            let curSnap = await repo.currentSnapshot()
            XCTAssertTrue(curSnap.manifestDirSyncPending, "Claude L1: currentSnapshot carries manifestDirSyncPending")
            XCTAssertFalse(curSnap.manifestDurabilityUnconfirmed, "Claude L1: currentSnapshot must NOT re-emit manifestDurabilityUnconfirmed")
            XCTAssertFalse(curSnap.warning, "Claude L1: currentSnapshot must NOT re-emit warning")
            let ocrModel = AppModel(
                fixtureMode: true,
                repository: repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r17claudel1.\(UUID().uuidString)")),
                textRecognizer: StaticOCR(text: "RECOVERED_OCR_TEXT_L1")
            )
            let gl0 = ocrModel.accessGeneration
            ocrModel.retryStorage()
            for _ in 0..<200 where ocrModel.accessGeneration == gl0 { try await Task.sleep(for: .milliseconds(5)) }
            // Re-enter `.cleanupFailed` via failing dir-sync commit while keeping RAM image live:
            let ramImg2 = try await repo.ingest(ClipPayload(representations: [.init(type: "public.png", data: png2Data)]), source: .init(), now: base, sessionIDs: [])
            let ramImg2ID = try XCTUnwrap(ramImg2.state.lastUserCopyID)
            ocrModel.updateSettings { $0.plainTextByDefault = false }
            await ocrModel.waitForSettingsWrite()
            XCTAssertEqual(ocrModel.recoveryKind, RecoveryKind.cleanupFailed)
            ocrModel.extractTextFromImage(ramImg2ID, copyToClipboard: false)
            for _ in 0..<200 where ocrModel.explicitOCRResult == nil { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(ocrModel.explicitOCRResult?.text, "RECOVERED_OCR_TEXT_L1", "Claude L1: RAM-only OCR during .cleanupFailed must publish instead of re-invoking fail()")
            hook.set(nil)
            _ = ramImgID
            await ocrModel.shutdown()
        }

        // 8. Codex R17 M4: Fault-injected staging cleanup failure for BOTH Combination AND Selection
        //    exports MUST surface a content-free warning, track unresolved staging ownership, and
        //    remove the artifact automatically once permissions recover!
        for isSelectionExport in [false, true] {
            let dir = try makeDirectory()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
            _ = try await repo.load(now: Date())
            _ = try await repo.mutate { $0.settings.onboardingComplete = true; $0.settings.capturePaused = true }
            let secretMarker = "SENSITIVE_PAYLOAD_M4_\(UUID().uuidString)"
            let ing = try await repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(secretMarker.utf8))]), source: .init(), now: Date(), sessionIDs: [])
            let clipID = try XCTUnwrap(ing.state.lastUserCopyID)
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r17m4.\(UUID().uuidString)")))
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
            model.selectedIDs = [clipID]; model.selectionOrder = [clipID]
            let outDir = try makeDirectory()
            defer { _ = try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: outDir.path) }
            let dest = outDir.appendingPathComponent(isSelectionExport ? "sel-m4" : "combo-m4.txt")
            model.exportChooserOverride = { dest }
            let exportGate = Wave3Gate()
            exportGate.setArmed(true)
            model.beforeExportPublishForTesting = {
                // Make parent directory read-only AFTER staging was created so cleanup unlink fails with EACCES!
                _ = try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: outDir.path)
                await exportGate.waitIfArmed()
            }
            if isSelectionExport {
                model.exportSelection(format: .markdown, includeImages: false)
            } else {
                let token = model.prepareCombination(format: .newline)
                await model.waitForContentOperations()
                model.exportCombination(token: token)
            }
            await exportGate.requireEntered()
            // Cancel export by deleting the source item (revoking authorization!), let deletion finish,
            // then release gate so the staging cleanup warning is observed directly!
            model.deleteEverywhere(clipID)
            await model.waitForPendingMutations()
            exportGate.release()
            await model.waitForContentOperations()
            XCTAssertTrue(model.hasPendingExportStagingCleanup, "M4 (\(isSelectionExport ? "selection" : "combination")): Failed staging cleanup MUST be tracked")
            XCTAssertEqual(model.pendingExportStagingCleanupCountForTesting, 1)
            XCTAssertFalse(model.status.contains(secretMarker), "M4: Cleanup warning MUST be content-free")
            XCTAssertTrue(model.status.contains("staging"), "M4: Expected staging cleanup warning, got: \(model.status)")
            // Restore directory permissions and run maintenance tick -> staging artifact cleaned up!
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: outDir.path)
            model.runMaintenanceTickForTesting()
            await model.waitForPendingMutations()
            for _ in 0..<200 where model.hasPendingExportStagingCleanup { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(model.hasPendingExportStagingCleanup, "M4: Retry cleanup must clear pending flag once directory is writable")
            let remaining = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
            XCTAssertTrue(remaining.isEmpty, "M4: Staged artifact must be removed on retry")
            await model.shutdown()
        }

        // 9. Codex R17 M5 (strengthened in R18 L1): Real Selection export confirmation modal (`NSAlert.runModal()`)
        //    POSITIVELY opens first (`modalPresented == true`), then the clip reaches its retention deadline
        //    ONLY AFTER modal presentation -> `.common`-mode expiry timer fires in `.modalPanel` mode,
        //    clears preview, aborts modal, and writes zero files!
        do {
            let base = Date()
            let clock = ClockBox(base)
            let dir = try makeDirectory()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys(), clock: { clock.now() })
            _ = try await repo.load(now: base)
            _ = try await repo.mutate { $0.settings.onboardingComplete = true; $0.settings.capturePaused = true; $0.settings.retention = .oneHour }
            let expiringSoon = base.addingTimeInterval(-(3600 - 0.5))
            let ing = try await repo.ingest(
                ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("modal-expire-m5".utf8))]),
                source: .init(),
                now: expiringSoon,
                sessionIDs: []
            )
            let clipID = try XCTUnwrap(ing.state.lastUserCopyID)
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r17m5.\(UUID().uuidString)")), nowProvider: { clock.now() })
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
            model.selectedIDs = [clipID]; model.selectionOrder = [clipID]
            let outDir = try makeDirectory()
            let dest = outDir.appendingPathComponent("modal-should-abort")
            model.exportChooserOverride = { dest }
            _ = NSApplication.shared
            var modalActuallyPresented = false
            // Watchdog guarantees this modal test can never hang if timer plumbing regresses:
            let watchdog = Timer(timeInterval: 3.0, repeats: false) { _ in
                MainActor.assumeIsolated { model.dismissActiveExportModal(includeAnyActiveModal: true) }
            }
            RunLoop.main.add(watchdog, forMode: .common)
            defer { watchdog.invalidate() }
            model.onExportModalPresentedForTesting = {
                modalActuallyPresented = true
                // Advance controllable clock past 1h ONLY AFTER modal is positively running in `.modalPanel` mode!
                clock.set(base.addingTimeInterval(10))
            }
            model.runExportConfirmationModalInTests = true
            model.exportSelection(format: .markdown, includeImages: false)
            await model.waitForContentOperations()
            XCTAssertTrue(modalActuallyPresented, "M5/L1: Confirmation NSAlert MUST have positively opened in .modalPanel mode before expiry")
            XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path), "M5: Expired source clip MUST abort active confirmation modal and write zero files")
            await model.shutdown()
        }

        // 10. Codex R17 M6 + L2(H3 journal-only): Journal-only startup (already-OFF manifest, ZERO orphan
        //     payloads, sibling journal present) with failing vault dir-sync MUST enter recovery on
        //     `retryStorage()`, preserve the journal across `tick()`, and clean up once dir-sync recovers!
        do {
            let dir = try makeDirectory()
            let keys = FixtureVaultKeys()
            do {
                let seedRepo = try LibraryRepository(directory: dir, provider: keys)
                _ = try await seedRepo.load(now: Date())
                _ = try await seedRepo.mutate { state in
                    state.settings.onboardingComplete = true
                    state.settings.capturePaused = true
                    state.settings.automationReadEnabled = nil
                }
            }
            // Write sibling journal with ZERO orphan `.sealed` payloads in the vault!
            XCTAssertTrue(AutomationRevocationJournal.add([AutomationRevocationJournal.read], for: dir))
            let hook = StageHook()
            hook.set { if $0 == .afterManifestRename { throw VaultError.ioFailure } }
            let repo = try LibraryRepository(directory: dir, provider: keys, vaultFailureInjector: { try hook.run($0) })
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r17m6.\(UUID().uuidString)")))
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
            for _ in 0..<200 where model.recoveryMessage == nil { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(model.recoveryKind, .cleanupFailed, "M6: retryStorage() must surface manifestDirectorySyncFailed when startup vault dir-sync fails on journal-only vault")
            if case .loaded(let jStill) = AutomationRevocationJournal.load(for: dir) {
                XCTAssertTrue(jStill.contains(AutomationRevocationJournal.read), "M6/H3: Journal-only vault with failing dir-sync MUST preserve sibling journal")
            } else { XCTFail("M6: Expected journal preserved") }
            // Verify `retryAutomationJournalReconciliationAsync()` while dir-sync STILL fails does
            // NOT falsely claim success or discard the journal:
            await model.retryAutomationJournalReconciliationAsync()
            XCTAssertTrue(model.status.contains("Could not update"), "M6: Explicit retry must report failure while vault dir-sync still fails, got: \(model.status)")
            if case .loaded(let jStill2) = AutomationRevocationJournal.load(for: dir) {
                XCTAssertTrue(jStill2.contains(AutomationRevocationJournal.read), "M6: Journal must stay preserved after failed explicit retry")
            } else { XCTFail("M6: Expected journal preserved") }
            // Recover dir-sync and verify BOTH explicit `retryAutomationJournalReconciliationAsync()`
            // AND `retryStorage()` resolve vault dir-sync and clean up the journal cleanly!
            hook.set(nil)
            await model.retryAutomationJournalReconciliationAsync()
            XCTAssertTrue(model.status.contains("journal updated"), "M6: Explicit async retry must confirm vault dir-sync and report updated, got: \(model.status)")
            if case .loaded(let jClean) = AutomationRevocationJournal.load(for: dir) {
                XCTAssertFalse(jClean.contains(AutomationRevocationJournal.read), "M6: Journal cleans up once vault dir-sync succeeds via reconciliation")
            } else { XCTFail("M6: Expected clean journal after dir-sync recovery") }
            let g1 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g1 { try await Task.sleep(for: .milliseconds(5)) }
            for _ in 0..<200 where model.recoveryMessage != nil { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertNil(model.recoveryMessage, "M6: Recovery clears once vault dir-sync succeeds")
            await model.shutdown()
        }

        // 11. Codex R17 L1: Drop Shelf MUST refresh sanitized titles when a staged library clip's custom
        //     title is renamed or cleared (even though annotation edits preserve `occurrenceToken`)!
        do {
            let dir = try makeDirectory()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
            _ = try await repo.load(now: Date())
            _ = try await repo.mutate { $0.settings.onboardingComplete = true; $0.settings.capturePaused = true }
            let ing = try await repo.ingest(
                ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("Fallback Preview Body R17".utf8))]),
                source: .init(),
                now: Date(),
                sessionIDs: []
            )
            let clipID = try XCTUnwrap(ing.state.lastUserCopyID)
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r17l1.\(UUID().uuidString)")))
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            model.updateItemAnnotations(
                itemID: clipID,
                title: "Old Title R17",
                updateTitle: true,
                note: nil,
                rawTagInput: "",
                expectedTitle: nil,
                expectedNote: nil,
                expectedTags: nil
            )
            await model.waitForPendingMutations()
            model.stageLibraryItemsToDropShelf([clipID])
            XCTAssertEqual(model.dropShelf.entries.first?.title, "Old Title R17")
            // Rename custom title:
            model.updateItemAnnotations(
                itemID: clipID,
                title: "Renamed Title R17",
                updateTitle: true,
                note: nil,
                rawTagInput: "",
                expectedTitle: "Old Title R17",
                expectedNote: nil,
                expectedTags: nil
            )
            await model.waitForPendingMutations()
            XCTAssertEqual(model.dropShelf.entries.first?.title, "Renamed Title R17", "L1: Drop Shelf must refresh title when custom title is renamed")
            // Clear custom title:
            model.updateItemAnnotations(
                itemID: clipID,
                title: nil,
                updateTitle: true,
                note: nil,
                rawTagInput: "",
                expectedTitle: "Renamed Title R17",
                expectedNote: nil,
                expectedTags: nil
            )
            await model.waitForPendingMutations()
            XCTAssertEqual(model.dropShelf.entries.first?.title, "Fallback Preview Body R17", "L1: Drop Shelf must fall back to sanitized preview when custom title is cleared")
            await model.shutdown()
        }
    }

    /// Round 18 regressions covering Codex R18 H1–H5, M1–M5, L2 + Claude R18 M1, L1, N1.
    @MainActor
    func testR18LockedOffResumeLifecycleReopenStagingUnlockStaleTickWakeFilterAndBGOCR() async throws {
        final class StageHook: @unchecked Sendable {
            private let lock = NSLock()
            private var fn: (@Sendable (VaultCommitStage) throws -> Void)?
            func set(_ f: (@Sendable (VaultCommitStage) throws -> Void)?) { lock.withLock { fn = f } }
            func run(_ stage: VaultCommitStage) throws {
                let current = lock.withLock { fn }
                try current?(stage)
            }
        }
        final class PermBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: ClipboardAccessStatus = .allowed
            func set(_ v: ClipboardAccessStatus) { lock.withLock { value = v } }
            func get() -> ClipboardAccessStatus { lock.withLock { value } }
        }
        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var current: Date
            init(_ d: Date) { current = d }
            func set(_ d: Date) { lock.withLock { current = d } }
            func now() -> Date { lock.withLock { current } }
        }
        final class BoolFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set(_ v: Bool) { lock.withLock { value = v } }
            var isOn: Bool { lock.withLock { value } }
        }
        struct StaticOCR: TextRecognizing {
            let text: String?
            func recognizeText(from imageData: Data) async throws -> String? { text }
        }
        defer {
            AutomationRevocationJournal.testBeforeRenameHook = nil
            AutomationRevocationJournal.testBeforeUnlinkHook = nil
            AutomationRevocationJournal.testSyncParentDirectoryHook = nil
        }

        // 1. Codex R18 H1: Locked cold-start with ALREADY-OFF zero-orphan manifest AND sibling journal
        //    while BOTH journal parent dir-sync AND vault dir-sync fail MUST keep `hasUnpersistedAutomationOptOut == true`
        //    and require quit confirmation (never clearing trackers on a no-op shutdown!).
        do {
            let dir = try makeDirectory()
            let keys = FixtureVaultKeys()
            do {
                let seedRepo = try LibraryRepository(directory: dir, provider: keys)
                _ = try await seedRepo.load(now: Date())
                _ = try await seedRepo.mutate { state in
                    state.settings.onboardingComplete = true
                    state.settings.capturePaused = true
                    state.settings.vaultLockEnabled = true
                    state.settings.automationReadEnabled = nil
                }
            }
            XCTAssertTrue(AutomationRevocationJournal.add([AutomationRevocationJournal.read], for: dir))
            AutomationRevocationJournal.testSyncParentDirectoryHook = { _ in false }
            let hook = StageHook()
            hook.set { if $0 == .afterManifestRename { throw VaultError.ioFailure } }
            let repo = try LibraryRepository(directory: dir, provider: keys, vaultFailureInjector: { try hook.run($0) })
            let model = AppModel(
                fixtureMode: true,
                repository: repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r18h1.\(UUID().uuidString)")),
                deviceAuthenticator: Wave3MockAuth()
            )
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
            for _ in 0..<200 where !model.hasUnpersistedAutomationOptOut { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(model.isLibraryLocked, "H1 precondition: starts locked")
            XCTAssertTrue(model.hasUnpersistedAutomationOptOut, "H1: Locked already-OFF zero-orphan vault with failing journal & vault dir-sync must remain unpersisted")
            await model.shutdown()
            XCTAssertTrue(model.shutdownNeedsQuitConfirmation, "H1: Locked shutdown MUST require confirmation when neither journal nor vault dir-sync is confirmed")
            // Once vault dir-sync succeeds (even while journal parent dir-sync still fails), shutdown confirms durability:
            model.cancelIncompleteShutdownForUserRetry()
            hook.set(nil)
            await model.shutdown()
            XCTAssertFalse(model.shutdownNeedsQuitConfirmation, "H1: Locked shutdown succeeds once vault dir-sync confirms the already-OFF manifest")
            AutomationRevocationJournal.testSyncParentDirectoryHook = nil
        }

        // 2. Codex R18 H2 + Claude R18 M1: Sleep (`handleLifecycleSuspension`) occurring right after
        //    `.afterManifestRename` during `automationResumeCapture()` MUST NOT be mistaken for user
        //    intent — the original 30-minute timed pause MUST be restored on disk and stay paused after wake!
        do {
            let dir = try makeDirectory()
            let hook = StageHook()
            let triggeredSleep = BoolFlag()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys(), vaultFailureInjector: { try hook.run($0) })
            _ = try await repo.load(now: Date())
            _ = try await repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.captureEnabled = true
                state.settings.capturePaused = true
                state.settings.automationControlEnabled = true
            }
            let model = AppModel(
                fixtureMode: true,
                repository: repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r18h2.\(UUID().uuidString)")),
                monitorPermissionStatus: { .allowed }
            )
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
            let deadline30m = Date().addingTimeInterval(30 * 60)
            model.pause(until: deadline30m)
            await model.waitForPendingMutations()

            // Trigger sleep synchronously on MainActor right inside `.afterManifestRename` (after commit!):
            hook.set { stage in
                if stage == .afterManifestRename && !triggeredSleep.isOn {
                    triggeredSleep.set(true)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { model.handleLifecycleSuspension(screenLocked: false) }
                    }
                    Thread.sleep(forTimeInterval: 0.03)
                }
            }
            let res = await model.automationResumeCapture()
            hook.set(nil)
            if case .failure = res {} else { XCTFail("H2/Claude M1: Expected failure when sleep intervened, got \(res)") }
            // Wake back up and verify capture is NOT active and the 30-minute deadline is intact on disk!
            model.resumeAfterWake()
            await model.waitForPendingMutations()
            XCTAssertNotEqual(model.captureState, .active, "H2/Claude M1: Capture must NOT silently activate after wake when automation Resume failed during sleep")
            let diskAfterWake = try await repo.load(now: Date())
            XCTAssertEqual(diskAfterWake.state.settings.pauseUntil?.timeIntervalSince1970 ?? 0, deadline30m.timeIntervalSince1970, accuracy: 1.0, "H2/Claude M1: Timed pause deadline MUST be durably restored on disk across sleep")
            await model.shutdown()
        }

        // 3. Codex R18 H3: When compensating pause restoration throws `VaultError.ioFailure` (revoking
        //    writes), `hasUnpersistedPauseRestoration == true` MUST block silent quit, and after Cancel Quit
        //    + `retryStorage()`, reopening from disk MUST restore the original 30-minute deadline!
        do {
            let dir = try makeDirectory()
            let perm = PermBox()
            let hook = StageHook()
            let failNextBeforeRename = BoolFlag()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys(), vaultFailureInjector: { try hook.run($0) })
            _ = try await repo.load(now: Date())
            _ = try await repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.captureEnabled = true
                state.settings.capturePaused = true
                state.settings.automationControlEnabled = true
            }
            let model = AppModel(
                fixtureMode: true,
                repository: repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r18h3.\(UUID().uuidString)")),
                monitorPermissionStatus: { perm.get() }
            )
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
            let deadline30m = Date().addingTimeInterval(30 * 60)
            model.pause(until: deadline30m)
            await model.waitForPendingMutations()

            hook.set { stage in
                if stage == .afterManifestRename && !failNextBeforeRename.isOn {
                    perm.set(.denied)
                    failNextBeforeRename.set(true)
                } else if stage == .beforeManifestRename && failNextBeforeRename.isOn {
                    throw VaultError.ioFailure
                }
            }
            let res = await model.automationResumeCapture()
            if case .failure(let code, _) = res { XCTAssertEqual(code, .storageFailed) } else { XCTFail("Expected .storageFailed") }
            XCTAssertTrue(model.hasUnpersistedPauseRestoration, "H3: Unresolved pause restoration obligation must be retained")
            // Attempting quit while restoration is unpersisted MUST require quit confirmation!
            await model.shutdown()
            XCTAssertTrue(model.shutdownNeedsQuitConfirmation, "H3: Shutdown MUST refuse silent quit while protective pause restoration is unpersisted")
            // Cancel Quit, clear transient fault, run `retryStorage()`, and reopen fresh repository to verify deadline!
            model.cancelIncompleteShutdownForUserRetry()
            hook.set(nil)
            let g1 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g1 { try await Task.sleep(for: .milliseconds(5)) }
            for _ in 0..<200 where model.hasUnpersistedPauseRestoration { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(model.hasUnpersistedPauseRestoration, "H3: Storage Retry must fulfill pending pause restoration obligation")
            let reopened = try await repo.load(now: Date())
            XCTAssertEqual(reopened.state.settings.pauseUntil?.timeIntervalSince1970 ?? 0, deadline30m.timeIntervalSince1970, accuracy: 1.0, "H3: Reopened disk manifest MUST preserve original 30-minute pause deadline")
            await model.shutdown()
            XCTAssertFalse(model.shutdownNeedsQuitConfirmation)
        }

        // 4. Codex R18 H4 + Claude R18 L1: Inaccessible parent directory (`chmod 0000`, where `fileExists`
        //    returns `false`!) MUST still detect staging cleanup failure, persist through `shutdown()` by
        //    requiring quit confirmation, and clean up automatically after Cancel Quit + `chmod 0700`!
        for isSelectionExport in [false, true] {
            let dir = try makeDirectory()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
            _ = try await repo.load(now: Date())
            _ = try await repo.mutate { $0.settings.onboardingComplete = true; $0.settings.capturePaused = true }
            let ing = try await repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("inaccessible-staging-h4".utf8))]), source: .init(), now: Date(), sessionIDs: [])
            let clipID = try XCTUnwrap(ing.state.lastUserCopyID)
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r18h4.\(UUID().uuidString)")))
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
            model.selectedIDs = [clipID]; model.selectionOrder = [clipID]
            let outDir = try makeDirectory()
            defer { _ = try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: outDir.path) }
            let dest = outDir.appendingPathComponent(isSelectionExport ? "sel-h4" : "combo-h4.txt")
            model.exportChooserOverride = { dest }
            let exportGate = Wave3Gate()
            exportGate.setArmed(true)
            model.beforeExportPublishForTesting = {
                // `chmod 0000` removes BOTH write AND search permission (`fileExists` returns `false`!):
                _ = try? FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: outDir.path)
                await exportGate.waitIfArmed()
            }
            if isSelectionExport {
                model.exportSelection(format: .markdown, includeImages: false)
            } else {
                let token = model.prepareCombination(format: .newline)
                await model.waitForContentOperations()
                model.exportCombination(token: token)
            }
            await exportGate.requireEntered()
            model.deleteEverywhere(clipID)
            await model.waitForPendingMutations()
            exportGate.release()
            await model.waitForContentOperations()
            XCTAssertTrue(model.hasPendingExportStagingCleanup, "H4 (\(isSelectionExport ? "selection" : "combination")): chmod 0000 MUST NOT discard staging cleanup ownership")
            // Quit while STILL `chmod 0000` MUST require confirmation instead of abandoning plaintext staging!
            await model.shutdown()
            XCTAssertTrue(model.shutdownNeedsQuitConfirmation, "H4: Shutdown MUST require confirmation while plaintext export staging remains unresolved")
            // Cancel Quit, restore `chmod 0700`, retry cleanup -> staging removed, subsequent quit allowed!
            model.cancelIncompleteShutdownForUserRetry()
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: outDir.path)
            model.runMaintenanceTickForTesting()
            await model.waitForPendingMutations()
            XCTAssertFalse(model.hasPendingExportStagingCleanup)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outDir.path).isEmpty)
            await model.shutdown()
            XCTAssertFalse(model.shutdownNeedsQuitConfirmation)
        }

        // 5. Codex R18 H5: `unlockLibrary()` MUST arm `idleLockTimer` IMMEDIATELY when publishing
        //    unlocked state (BEFORE background cleanup awaits) AND revalidate lock/auth after awaits!
        do {
            let dir = try makeDirectory()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
            _ = try await repo.load(now: Date())
            _ = try await repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.captureEnabled = true
                state.settings.capturePaused = false
                state.settings.vaultLockEnabled = true
                state.settings.vaultLockTimeoutMinutes = 5
            }
            let model = AppModel(
                fixtureMode: true,
                repository: repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r18h5.\(UUID().uuidString)")),
                monitorPermissionStatus: { .allowed },
                deviceAuthenticator: Wave3MockAuth()
            )
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(model.isLibraryLocked)
            XCTAssertFalse(model.idleLockTimerIsValidForTesting)
            let unlockGate = Wave3Gate()
            unlockGate.setArmed(true)
            var timerArmedBeforeCleanup = false
            model.beforeUnlockCleanupForTesting = {
                await MainActor.run { timerArmedBeforeCleanup = model.idleLockTimerIsValidForTesting }
                await unlockGate.waitIfArmed()
            }
            let unlockTask = Task { @MainActor in await model.unlockLibrary() }
            await unlockGate.requireEntered()
            XCTAssertTrue(timerArmedBeforeCleanup, "H5: idleLockTimer MUST be armed immediately upon unlock BEFORE cleanup awaits")
            // Re-lock while stalled in cleanup -> post-await check must prevent resuming capture!
            model.lockLibrary()
            unlockGate.release()
            await unlockTask.value
            XCTAssertTrue(model.isLibraryLocked, "H5: Re-locking during unlock cleanup must hold locked")
            await model.shutdown()
        }

        // 6. Codex R18 M1 + Claude R18 N1: Stale unconfirmed settings completion releasing AFTER
        //    that exact revision was already positively synced MUST NOT re-mark pending or replay `.cleanupFailed`!
        do {
            let dir = try makeDirectory()
            let hook = StageHook()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys(), vaultFailureInjector: { try hook.run($0) })
            _ = try await repo.load(now: Date())
            _ = try await repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.automationReadEnabled = true
            }
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r18m1.\(UUID().uuidString)")))
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            let applyGate = Wave3Gate()
            applyGate.setArmed(true)
            model.beforeSettingsApply = { await applyGate.waitIfArmed() }
            hook.set { if $0 == .afterManifestRename { throw VaultError.ioFailure } }
            model.updateSettings { $0.automationReadEnabled = nil }
            await applyGate.requireEntered()
            // Apply a read-only/no-op tick snapshot at the SAME revision (exposing `manifestDirSyncPending == true`
            // without committing), clear the fault, and positively synchronize that exact revision BEFORE
            // releasing the stale delayed completion!
            model.runMaintenanceTickForTesting()
            await model.waitForPendingMutations()
            hook.set(nil)
            await model.retryAutomationJournalReconciliationAsync()
            // Release stale completion at the ALREADY-SYNCED revision: must NOT replay `.cleanupFailed`!
            applyGate.release()
            await model.waitForSettingsWrite()
            model.beforeSettingsApply = nil
            XCTAssertNil(model.recoveryMessage, "M1/Claude N1: Stale unconfirmed completion at already-synced revision MUST NOT replay .cleanupFailed")
            await model.shutdown()
        }

        // 7. Codex R18 M2: Startup vault dir-sync failure surfaced via `retryStorage()` (`.cleanupFailed`)
        //    MUST recover automatically through an actual idle `tick()` WITHOUT invoking Settings retry!
        do {
            let dir = try makeDirectory()
            let keys = FixtureVaultKeys()
            do {
                let seedRepo = try LibraryRepository(directory: dir, provider: keys)
                _ = try await seedRepo.load(now: Date())
                _ = try await seedRepo.mutate { state in
                    state.settings.onboardingComplete = true
                    state.settings.capturePaused = true
                    state.settings.automationReadEnabled = nil
                }
            }
            XCTAssertTrue(AutomationRevocationJournal.add([AutomationRevocationJournal.read], for: dir))
            let hook = StageHook()
            hook.set { if $0 == .afterManifestRename { throw VaultError.ioFailure } }
            let base = Date()
            let clock = ClockBox(base)
            let repo = try LibraryRepository(directory: dir, provider: keys, vaultFailureInjector: { try hook.run($0) })
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r18m2.\(UUID().uuidString)")), nowProvider: { clock.now() })
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
            for _ in 0..<200 where model.recoveryMessage == nil { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(model.recoveryKind, RecoveryKind.cleanupFailed)
            // Clear dir-sync fault, advance clock past backoff, and run ONLY idle `tick()` (NO Settings retry!):
            hook.set(nil)
            clock.set(base.addingTimeInterval(600))
            model.runMaintenanceTickForTesting()
            await model.waitForPendingMutations()
            if case .loaded(let jAfterTick) = AutomationRevocationJournal.load(for: dir) {
                XCTAssertFalse(jAfterTick.contains(AutomationRevocationJournal.read), "M2: Idle tick during .cleanupFailed MUST confirm vault dir-sync and clean up sibling journal")
            } else { XCTFail("M2: Expected clean journal after idle tick recovery") }
            await model.shutdown()
        }

        // 8. Codex R18 M3: Duplicate overlapping `resumeAfterWake()` notifications with delayed Smart
        //    Collections computation MUST NOT leave Smart Collections empty!
        do {
            let dir = try makeDirectory()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
            _ = try await repo.load(now: Date())
            let smartCol = SmartCollection(name: "WakeCoalesce", query: "dup-wake-m3", createdAt: Date())
            _ = try await repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.smartCollections = [smartCol]
            }
            _ = try await repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("payload dup-wake-m3 text".utf8))]), source: .init(), now: Date(), sessionIDs: [])
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r18m3.\(UUID().uuidString)")))
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
            for _ in 0..<200 where model.smartCollectionCounts[smartCol.id] != 1 { try await Task.sleep(for: .milliseconds(5)) }

            let scGate = Wave3Gate()
            scGate.setArmed(true)
            model.beforeSmartCollectionComputeForTesting = { await scGate.waitIfArmed() }
            model.handleLifecycleSuspension(screenLocked: false)
            XCTAssertTrue(model.smartCollectionCounts.isEmpty)
            // Fire TWO duplicate overlapping wake notifications back-to-back:
            model.resumeAfterWake()
            model.resumeAfterWake()
            await scGate.requireEntered()
            // Fire a THIRD wake while Smart Collection worker is actively computing:
            model.resumeAfterWake()
            scGate.release()
            await model.waitForPendingMutations()
            for _ in 0..<200 where model.smartCollectionCounts[smartCol.id] != 1 { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(model.smartCollectionCounts[smartCol.id], 1, "M3: Duplicate overlapping wake notifications must not leave Smart Collections empty")
            await model.shutdown()
        }

        // 9. Codex R18 M4: Pending retention reduction (7d -> 1h held in FIFO) IMMEDIATELY hides
        //    2h-old unsaved clip from `visibleItems` (empty query!) AND purges it from `dropShelf.entries`!
        do {
            let base = Date()
            let twoHoursAgo = base.addingTimeInterval(-2 * 3600)
            let mutGate = Wave3Gate()
            let dir = try makeDirectory()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys(), beforeMutation: { await mutGate.waitIfArmed() })
            _ = try await repo.load(now: base)
            _ = try await repo.mutate { $0.settings.onboardingComplete = true; $0.settings.capturePaused = true; $0.settings.retention = .sevenDays }
            let ing = try await repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("pending-hide-m4".utf8))]), source: .init(), now: twoHoursAgo, sessionIDs: [])
            let clipID = try XCTUnwrap(ing.state.lastUserCopyID)
            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r18m4.\(UUID().uuidString)")), nowProvider: { base })
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }
            model.stageLibraryItemsToDropShelf([clipID])
            XCTAssertTrue(model.visibleItems.contains(where: { $0.id == clipID }))
            XCTAssertEqual(model.dropShelf.entries.count, 1)

            // Hold 7d -> 1h reduction inside FIFO so it is PENDING (not yet committed!):
            mutGate.setArmed(true)
            model.updateSettings { $0.retention = .oneHour }
            await mutGate.requireEntered()
            // Even with empty search query, base `visibleItems` AND `dropShelf.entries` must immediately exclude clipID!
            XCTAssertFalse(model.visibleItems.contains(where: { $0.id == clipID }), "M4: Pending 7d->1h reduction must immediately hide 2h-old clip in base visibleItems")
            XCTAssertTrue(model.dropShelf.entries.isEmpty, "M4: Pending 7d->1h reduction must immediately purge 2h-old library entry from Drop Shelf")
            mutGate.release()
            await model.waitForSettingsWrite()
            await model.shutdown()
        }

        // 10. Codex R18 M5: Background Vision OCR on a 2h-old image under 7d retention MUST abort
        //     at `.beforeManifestRename` if restrictive 7d -> 1h retention becomes pending before rename!
        do {
            let base = Date()
            let twoHoursAgo = base.addingTimeInterval(-2 * 3600)
            let hook = StageHook()
            let dir = try makeDirectory()
            let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys(), vaultFailureInjector: { try hook.run($0) }, clock: { base })
            _ = try await repo.load(now: base)
            _ = try await repo.mutate { state in
                state.settings.onboardingComplete = true
                state.settings.capturePaused = true
                state.settings.retention = .sevenDays
                state.settings.automaticImageOCREnabled = false
            }
            let pngData = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
            let model = AppModel(
                fixtureMode: true,
                repository: repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r18m5.\(UUID().uuidString)")),
                textRecognizer: StaticOCR(text: "BG_OCR_SHOULD_ABORT_M5"),
                shouldDeferBackgroundOCR: { false },
                nowProvider: { base }
            )
            let g0 = model.accessGeneration
            model.retryStorage()
            for _ in 0..<200 where model.accessGeneration == g0 { try await Task.sleep(for: .milliseconds(5)) }

            let ocrRenameHit = BoolFlag()
            let pendingAppliedGate = Wave3Gate()
            // Enable automatic OCR while library has zero images, then seed a 2h-old image:
            model.updateSettings { $0.automaticImageOCREnabled = true }
            await model.waitForSettingsWrite()
            let png2 = pngData + Data([0x01])
            let img2Ing = try await repo.ingest(ClipPayload(representations: [.init(type: "public.png", data: png2)]), source: .init(), now: twoHoursAgo, sessionIDs: [])
            let img2ID = try XCTUnwrap(img2Ing.state.lastUserCopyID)
            hook.set { stage in
                if stage == .beforeManifestRename && !ocrRenameHit.isOn {
                    ocrRenameHit.set(true)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            model.updateSettings { (settings: inout Settings) in
                                settings.retention = .oneHour
                            }
                            pendingAppliedGate.release()
                        }
                    }
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
            // Trigger background OCR via `runMaintenanceTickForTesting()` so it picks up `img2ID`:
            model.runMaintenanceTickForTesting()
            await model.waitForPendingMutations()
            for _ in 0..<200 where !ocrRenameHit.isOn { try await Task.sleep(for: .milliseconds(5)) }
            await model.waitForSettingsWrite()
            hook.set(nil)
            XCTAssertTrue(ocrRenameHit.isOn, "M5 precondition: background OCR reached .beforeManifestRename")
            let finalDisk = try await repo.load(now: base)
            XCTAssertFalse(finalDisk.state.items.contains(where: { $0.id == img2ID && $0.ocrText != nil }), "M5: Background OCR MUST abort at .beforeManifestRename when restrictive 7d->1h retention becomes pending")
            await model.shutdown()
        }
    }
}
