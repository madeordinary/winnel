import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import WinnelApp
import WinnelCore
import WinnelPlatform
import WinnelStorage

private final class MockDeviceAuthenticator: DeviceAuthenticating, @unchecked Sendable {
    private let lock = NSLock()
    var available = true
    var nextResult: DeviceAuthResult = .authenticated
    var authCalls = 0
    var cancelCalls = 0
    var beforeReturn: (@Sendable () async -> Void)?

    func canAuthenticate() -> Bool { lock.withLock { available } }
    func authenticate(reason: String) async -> DeviceAuthResult {
        let hook: (@Sendable () async -> Void)? = lock.withLock {
            authCalls += 1
            return beforeReturn
        }
        if let hook { await hook() }
        return lock.withLock { nextResult }
    }
    func cancelActiveAuthentication() {
        lock.withLock { cancelCalls += 1 }
    }
}

private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = true
    private var released = false
    private var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var enteredContinuation: CheckedContinuation<Void, Never>?

    init(armed: Bool = true) { self.armed = armed }

    func setArmed(_ value: Bool) {
        lock.withLock {
            armed = value
            if value {
                released = false
                entered = false
            }
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { cont in
            let alreadyEntered: Bool = lock.withLock {
                if entered { return true }
                enteredContinuation = cont
                return false
            }
            if alreadyEntered { cont.resume() }
        }
    }

    func waitIfArmed(onWait: () -> Void) async {
        let shouldWait: Bool = lock.withLock { armed && !released }
        guard shouldWait else { return }
        onWait()
        await withCheckedContinuation { cont in
            let enteredWaiter: CheckedContinuation<Void, Never>?
            let alreadyReleased: Bool
            (alreadyReleased, enteredWaiter) = lock.withLock {
                entered = true
                let ew = enteredContinuation
                enteredContinuation = nil
                if released { return (true, ew) }
                continuation = cont
                return (false, ew)
            }
            enteredWaiter?.resume()
            if alreadyReleased { cont.resume() }
        }
    }

    func release() {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            released = true
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume()
    }
}

private final class MockTextRecognizer: TextRecognizing, @unchecked Sendable {
    private let lock = NSLock()
    var responsesByLength: [Int: String?] = [:]
    var defaultResponse: String? = "Recognized Synthetic Text"
    var callCount = 0
    var onRecognize: (@Sendable (Data) async throws -> String?)?

    func recognizeText(from imageData: Data) async throws -> String? {
        try Task.checkCancellation()
        let customHook: (@Sendable (Data) async throws -> String?)? = lock.withLock {
            callCount += 1
            return onRecognize
        }
        if let customHook {
            return try await customHook(imageData)
        }
        return lock.withLock {
            if let mapped = responsesByLength[imageData.count] { return mapped }
            return defaultResponse
        }
    }
}

final class Wave2AppTests: XCTestCase {
    private var tempDirs: [URL] = []
    override func tearDown() {
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs.removeAll()
        WinnelItemDragID.AccessGate.shared.update(unlocked: true, generation: 1)
    }

    private func makeDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("winnel-wave2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeSyntheticTextPNG(text: String, width: Int = 520, height: Int = 140) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw XCTSkip("Could not create CGContext")
        }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 42),
            .foregroundColor: NSColor.black
        ]
        (text as NSString).draw(at: NSPoint(x: 24, y: 44), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = ctx.makeImage() else { throw XCTSkip("No CGImage") }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            throw XCTSkip("No PNG destination")
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    func testRealOnDeviceVisionRecognizesSyntheticTextPNG() async throws {
        let png = try makeSyntheticTextPNG(text: "WINNEL OCR 2026")
        let recognizer = VisionTextRecognizer()
        let text = try await recognizer.recognizeText(from: png)
        let recognized = try XCTUnwrap(text, "Apple Vision should recognize bold high-contrast text on-device")
        XCTAssertTrue(recognized.uppercased().contains("WINNEL"), "Expected 'WINNEL' in recognized text: \(recognized)")
    }

    @MainActor func testFullLibraryLockRedactsUIBlocksWakeBypassAndKeepsBackgroundCaptureActive() async throws {
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let board = NSPasteboard(name: .init("org.madeordinary.winnel.wave2-lock.\(UUID().uuidString)"))
        let auth = MockDeviceAuthenticator()

        // Seed vault with vaultLockEnabled = true, captureEnabled = true, and pauseCaptureWhileLocked = false.
        let now = Date()
        let seedPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("Top Secret Memo".utf8))])
        let seedEncoded = try JSONEncoder().encode(seedPayload)
        let seedItem = ClipboardItem(copiedAt: now, kind: .text, textPreview: "Top Secret Memo", payloadByteCount: seedEncoded.count, fingerprint: seedPayload.fingerprint)
        var settings = Settings()
        settings.onboardingComplete = true
        settings.captureEnabled = true
        settings.vaultLockEnabled = true
        settings.vaultLockTimeoutMinutes = 15
        settings.pauseCaptureWhileLocked = false
        let seedState = LibraryState(items: [seedItem], settings: settings, lastUserCopyID: seedItem.id)
        do {
            let vault = try EncryptedVault(directory: dir, keyProvider: keys)
            try await vault.commit(manifest: try ManifestCodec.encode(seedState), newPayloads: [seedItem.id: seedEncoded], retaining: [seedItem.id])
        }

        board.clearContents()
        board.setString("baseline", forType: .string)
        let repo = try LibraryRepository(directory: dir, provider: keys)
        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: board,
            monitorPermissionStatus: { .allowed },
            monitorFrontmostApplicationProvider: { ("com.apple.Notes", "Notes") },
            deviceAuthenticator: auth
        )
        // Cold-bootstrap through retryStorage (same private lock bootstrap gate as start()).
        model.retryStorage()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(model.isLibraryLocked, "Vault with vaultLockEnabled must bootstrap locked before exposing any items")
        XCTAssertTrue(model.state.items.isEmpty, "Cold-locked presentation state must expose zero items")

        // Unlock, verify drag gate, then re-lock and verify redaction, wake immunity, and locked background capture!
        auth.nextResult = .authenticated
        await model.unlockLibrary()
        XCTAssertFalse(model.isLibraryLocked)
        XCTAssertEqual(model.state.items.count, 1)
        model.resumeCaptureFromUser()
        await model.waitForPendingMutations()
        XCTAssertEqual(model.captureState, .active)

        // Create drag payload BEFORE locking; verify delivery fails closed AFTER locking!
        let dragBeforeLock = model.dragPayload(for: seedItem)
        XCTAssertEqual(String(data: dragBeforeLock.authorizedOutboundUTF8Data(), encoding: .utf8), "Top Secret Memo")

        model.lockLibrary()
        XCTAssertTrue(model.isLibraryLocked)
        XCTAssertEqual(model.accessState, .locked)
        XCTAssertTrue(model.state.items.isEmpty, "Locked presentation state must expose zero items")
        XCTAssertNil(model.lastCapturedItem, "Locked state must hide lastCapturedItem")
        XCTAssertTrue(model.editsLocked, "Locked state must block settings/library edits")
        XCTAssertTrue(dragBeforeLock.authorizedOutboundUTF8Data().isEmpty, "Pre-lock outbound drag must fail closed once locked")
        XCTAssertFalse(dragBeforeLock.isValidLocalDrag, "Pre-lock internal drag must fail closed once locked")

        // Deliver a real synthetic pasteboard copy WHILE locked: must encrypt silently without exposing UI items!
        board.clearContents()
        board.setString("Captured While Locked", forType: .string)
        model.monitor.poll()
        model.monitor.poll()
        await model.monitor.waitForPendingRead()
        await model.waitForCapture()
        XCTAssertTrue(model.state.items.isEmpty, "Background capture while locked must NEVER publish content to UI")
        let lockedDiskSnap = await repo.currentSnapshot()
        XCTAssertTrue(lockedDiskSnap.state.items.contains(where: { $0.textPreview == "Captured While Locked" }), "Background capture while locked must encrypt into vault")

        // Wake and user-presence controls must NEVER bypass Touch ID lock.
        model.handleLifecycleSuspension(screenLocked: true)
        model.handleScreenUnlocked()
        model.endSuspensionFromUser()
        XCTAssertTrue(model.isLibraryLocked, "Wake or endSuspensionFromUser must never bypass Library Lock")

        // Canceled auth must stay strictly locked.
        auth.nextResult = .canceled
        await model.unlockLibrary()
        XCTAssertTrue(model.isLibraryLocked)
        XCTAssertTrue(model.state.items.isEmpty)

        // Successful auth unlocks and publishes the authoritative library including the clip captured while locked!
        auth.nextResult = .authenticated
        await model.unlockLibrary()
        XCTAssertFalse(model.isLibraryLocked)
        XCTAssertEqual(model.accessState, .unlocked)
        XCTAssertEqual(model.state.items.count, 2)
        XCTAssertTrue(model.state.items.contains(where: { $0.textPreview == "Captured While Locked" }))
    }

    @MainActor func testSetVaultLockRefusesWhenDeviceCannotAuthenticate() async throws {
        let dir = try makeDirectory()
        let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
        _ = try await repo.load(now: Date())
        let auth = MockDeviceAuthenticator()
        auth.available = false
        let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.noauth.\(UUID().uuidString)")), deviceAuthenticator: auth)
        let result = await model.setVaultLockEnabled(true)
        XCTAssertFalse(result)
        XCTAssertFalse(model.state.settings.effectiveVaultLockEnabled)
    }

    @MainActor func testBackgroundOCRBatchesRespectsRAMOnlyAndSecretRulesAndSearchBadges() async throws {
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let repo = try LibraryRepository(directory: dir, provider: keys)
        _ = try await repo.load(now: Date())
        let png1 = try makeSyntheticTextPNG(text: "Receipt 1", width: 220, height: 80)
        let png2 = try makeSyntheticTextPNG(text: "Secret", width: 240, height: 80)
        let mockOCR = MockTextRecognizer()
        mockOCR.responsesByLength[png1.count] = "Receipt Number 88421"
        mockOCR.responsesByLength[png2.count] = "AKIAIOSFODNN7EXAMPLE"

        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.ocr.\(UUID().uuidString)")),
            textRecognizer: mockOCR,
            shouldDeferBackgroundOCR: { false }
        )
        model.updateSettings {
            $0.onboardingComplete = true
            $0.automaticImageOCREnabled = true
            $0.enabledSecretIgnorePresets = [SecretIgnorePreset.awsAccessKeys.rawValue]
        }
        await model.waitForSettingsWrite()

        let now = Date()
        let p1 = ClipPayload(representations: [.init(type: "public.png", data: png1)])
        let p2 = ClipPayload(representations: [.init(type: "public.png", data: png2)])
        let s1 = try await repo.ingest(p1, source: .init(), now: now, sessionIDs: [])
        let img1ID = try XCTUnwrap(s1.state.lastUserCopyID)
        let s2 = try await repo.ingest(p2, source: .init(), now: now.addingTimeInterval(1), sessionIDs: [])
        let img2ID = try XCTUnwrap(s2.state.lastUserCopyID)

        // Trigger apply via repository reload + background OCR.
        model.retryStorage()
        try await Task.sleep(for: .milliseconds(80))
        await model.waitForBackgroundOCR()

        let img1 = try XCTUnwrap(model.state.items.first(where: { $0.id == img1ID }))
        let img2 = try XCTUnwrap(model.state.items.first(where: { $0.id == img2ID }))
        XCTAssertEqual(img1.ocrText, "Receipt Number 88421")
        XCTAssertEqual(img1.ocrStatus, .completedWithText)
        // Screenshot containing AWS key must NOT persist OCR text!
        XCTAssertNil(img2.ocrText, "OCR text matching a secret rule must never be persisted")

        // Search must find img1 and mark it in paletteOCRMatchedIDs.
        model.searchQuery = "88421"
        await model.waitForFullTextHydration()
        XCTAssertEqual(model.visibleItems.map(\.id), [img1ID])
        XCTAssertTrue(model.paletteOCRMatchedIDs.contains(img1ID))

        // Saving extracted text as clip must use insertExplicit and preserve lastUserCopyID!
        let priorLastUserCopy = model.state.lastUserCopyID
        model.saveExtractedOCRTextAsClip("Receipt Number 88421")
        await model.waitForPendingMutations()
        XCTAssertEqual(model.state.lastUserCopyID, priorLastUserCopy, "Saving OCR text as clip must not overwrite lastUserCopyID")
        XCTAssertTrue(model.state.items.contains(where: { $0.kind == .text && $0.textPreview == "Receipt Number 88421" }))
    }

    @MainActor func testSecretRuleSkipsCaptureAndBlocksSnippetClipboardEvenWithEmptyExclusions() async throws {
        let dir = try makeDirectory()
        let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
        _ = try await repo.load(now: Date())
        let board = NSPasteboard(name: .init("org.madeordinary.winnel.secret.\(UUID().uuidString)"))
        board.clearContents()
        board.setString("initial clean", forType: .string)

        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: board,
            monitorPermissionStatus: { .allowed },
            monitorFrontmostApplicationProvider: { ("com.apple.Notes", "Notes") }
        )
        model.updateSettings {
            $0.onboardingComplete = true
            $0.captureEnabled = true
            $0.excludedBundleIdentifiers = []
            $0.enabledSecretIgnorePresets = [SecretIgnorePreset.awsAccessKeys.rawValue]
        }
        await model.waitForSettingsWrite()

        // Create a snippet referencing {{clipboard}}.
        model.createSnippet(title: "Echo", body: "Val={{clipboard}}") { _ in }
        await model.waitForPendingMutations()
        let snippet = try XCTUnwrap(model.state.effectiveSnippets.first)

        // Pause capture and copy an AWS key — even while paused, direct {{clipboard}} evaluation MUST block it!
        model.pause()
        await model.waitForPendingMutations()
        board.clearContents()
        board.setString("AKIAIOSFODNN7EXAMPLE", forType: .string)
        let beforeCount = board.changeCount

        model.copySnippet(snippet, surface: .palette)
        await model.waitForContentOperations()
        XCTAssertEqual(board.changeCount, beforeCount, "Snippet {{clipboard}} must block secret text even when capture is paused and exclusions are empty")

        // Resume capture and copy a fresh secret: monitor must skip it with .secretRule and keep vault clean.
        model.resumeCaptureFromUser()
        await model.waitForPendingMutations()
        board.clearContents()
        board.setString("AKIAIOSFODNN7EXAMPLE", forType: .string)
        model.monitor.poll()
        model.monitor.poll()
        await model.monitor.waitForPendingRead()
        await model.waitForCapture()
        XCTAssertFalse(model.state.items.contains(where: { $0.searchText.contains("AKIAIOSFODNN7EXAMPLE") }))
        XCTAssertFalse(model.monitor.permitsSnippetClipboard(changeCount: board.changeCount, currentExclusions: []))
    }

    func testNearFullShrinkingFallsBackToV3AndShedsDisposableOCRBeforeFailingEdits() async throws {
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let now = Date()
        let p = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("hello".utf8))])
        let encoded = try JSONEncoder().encode(p)
        let img = ClipboardItem(
            copiedAt: now.addingTimeInterval(-20),
            kind: .image,
            textPreview: "PNG",
            payloadByteCount: encoded.count,
            fingerprint: p.fingerprint,
            isPinned: true,
            hasEmbeddedImage: true,
            ocrText: String(repeating: "ocr-word ", count: 200),
            ocrStatus: .completedWithText
        )
        let state = LibraryState(items: [img])
        let manifest = try ManifestCodec.encode(state)
        // Tight manifest cap that accommodates the item without OCR, forcing OCR shedding on a user note edit!
        let tightLimits = VaultLimits(payloadBytes: 64 * 1024, manifestBytes: manifest.count + 20, totalBytes: 256 * 1024)
        do {
            let vault = try EncryptedVault(directory: dir, keyProvider: keys, limits: tightLimits)
            try await vault.commit(manifest: manifest, newPayloads: [img.id: encoded], retaining: [img.id])
        }

        let repo = try LibraryRepository(directory: dir, provider: keys, vaultLimits: tightLimits)
        _ = try await repo.load(now: now)
        let edited = try await repo.mutate {
            try $0.updateAnnotations(img.id, title: "My Important Diagram", updateTitle: true, note: String(repeating: "note ", count: 40), tags: ["diagram"])
        }
        let updatedItem = try XCTUnwrap(edited.state.items.first)
        XCTAssertEqual(updatedItem.title, "My Important Diagram")
        XCTAssertNil(updatedItem.ocrText, "Disposable persisted OCR must be shed before rejecting a user edit")
    }

    // MARK: - Wave 2 R1 Regression Tests (H1-H5, M1-M10, Claude M1-M6/L1-L6)

    func testPhysicalCapacityCaptureShedsDisposableOCRBeforeEvictingRecentHistory() async throws {
        // Codex H1: when physical storage is exhausted, capture MUST shed disposable OCR before
        // evicting unrelated recent history so all three user items fit.
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let now = Date()
        let imgPayload = ClipPayload(representations: [.init(type: "public.png", data: Data(repeating: 0x41, count: 1_500))])
        let imgEncoded = try JSONEncoder().encode(imgPayload)
        let recentPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("Recent clip".utf8))])
        let recentEncoded = try JSONEncoder().encode(recentPayload)
        let incomingText = String(repeating: "C", count: 1_500)
        let incomingPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(incomingText.utf8))])
        let incomingEncoded = try JSONEncoder().encode(incomingPayload)

        let pinnedImg = ClipboardItem(
            copiedAt: now.addingTimeInterval(-30),
            kind: .image,
            textPreview: "PNG",
            payloadByteCount: imgEncoded.count,
            fingerprint: imgPayload.fingerprint,
            isPinned: true,
            isRecent: true,
            hasEmbeddedImage: true,
            ocrText: String(repeating: "disposable-ocr-text-", count: 120), // ~2,400 B disposable OCR
            ocrStatus: .completedWithText
        )
        let olderRecent = ClipboardItem(
            copiedAt: now.addingTimeInterval(-20),
            kind: .text,
            textPreview: "Recent clip",
            payloadByteCount: recentEncoded.count,
            fingerprint: recentPayload.fingerprint,
            isPinned: false,
            isRecent: true
        )
        let initialState = LibraryState(items: [pinnedImg, olderRecent], lastUserCopyID: olderRecent.id)
        let initialManifest = try ManifestCodec.encode(initialState)
        var shedState = initialState
        _ = shedState.shedDisposableOCR(targetBytesToFree: Int.max)
        let incomingItem = ClipboardItem(
            copiedAt: now,
            kind: .text,
            textPreview: incomingText,
            searchText: incomingText,
            payloadByteCount: incomingEncoded.count,
            fingerprint: incomingPayload.fingerprint,
            singleLineDirectPasteEligible: true,
            plainTextSingleLineDirectPasteEligible: true,
            hasEmbeddedImage: false,
            searchTextSynthesized: false
        )
        var afterShedState = shedState
        afterShedState.items.append(incomingItem)
        let afterShedManifest = try ManifestCodec.encode(afterShedState)
        var unshedAfterState = initialState
        unshedAfterState.items.append(incomingItem)
        let unshedAfterManifest = try ManifestCodec.encode(unshedAfterState)
        let overhead = EncryptedVault.sealOverhead
        // Compute exact tight totalBytes:
        // - Too small for unshed staging (initialDisk + unshedAfterManifestSealed + incomingSealed)
        // - Large enough for shed staging (initialDisk + afterShedManifestSealed + incomingSealed) AND retained!
        let initialDisk = (initialManifest.count + overhead) + (imgEncoded.count + overhead) + (recentEncoded.count + overhead)
        let incomingSealed = incomingEncoded.count + overhead
        let shedStaging = initialDisk + (afterShedManifest.count + overhead) + incomingSealed
        let shedRetained = (imgEncoded.count + overhead) + (recentEncoded.count + overhead) + incomingSealed + 2 * (afterShedManifest.count + overhead)
        let unshedStaging = initialDisk + (unshedAfterManifest.count + overhead) + incomingSealed
        let tightTotal = max(shedStaging, shedRetained) + 256
        XCTAssertLessThan(tightTotal, unshedStaging, "Test setup must fail unshed staging and pass shed staging")

        let limits = VaultLimits(payloadBytes: 64 * 1024, manifestBytes: 64 * 1024, totalBytes: tightTotal)
        do {
            let vault = try EncryptedVault(directory: dir, keyProvider: keys, limits: limits)
            try await vault.commit(
                manifest: initialManifest,
                newPayloads: [pinnedImg.id: imgEncoded, olderRecent.id: recentEncoded],
                retaining: [pinnedImg.id, olderRecent.id]
            )
        }

        let repo = try LibraryRepository(directory: dir, provider: keys, vaultLimits: limits)
        _ = try await repo.load(now: now)
        let after = try await repo.ingest(incomingPayload, source: .init(), now: now, sessionIDs: [])
        XCTAssertEqual(after.state.items.count, 3, "All 3 user items must fit once disposable OCR is shed")
        XCTAssertTrue(after.state.items.contains(where: { $0.id == olderRecent.id }), "Recent history must NOT be evicted while disposable OCR exists")
        XCTAssertNil(after.state.items.first(where: { $0.id == pinnedImg.id })?.ocrText, "Disposable OCR should have been shed")
    }

    @MainActor func testDeleteAllDataViaAppModelErasesCustomPrivacyRulesAcrossReopen() async throws {
        // Codex H2: AppModel.deleteAllData() must erase customIgnoreRules across disk reopen.
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        do {
            let repo = try LibraryRepository(directory: dir, provider: keys)
            _ = try await repo.load(now: Date())
            let model = AppModel(
                fixtureMode: true,
                repository: repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.reset.\(UUID().uuidString)"))
            )
            XCTAssertTrue(model.addCustomIgnoreRule(name: "Internal Secret", pattern: "corp-secret-xyz"))
            await model.waitForSettingsWrite()
            XCTAssertEqual(model.state.settings.effectiveCustomIgnoreRules.count, 1)

            model.deleteAllData()
            await model.waitForPendingMutations()
            XCTAssertTrue(model.state.settings.effectiveCustomIgnoreRules.isEmpty)
        }

        // Reopen a brand-new repository from the same vault directory (after flock release).
        let reopened = try LibraryRepository(directory: dir, provider: keys)
        let snap = try await reopened.load(now: Date())
        XCTAssertNil(snap.state.settings.customIgnoreRules, "Custom ignore rules must remain erased after reopen")
    }

    @MainActor func testManualOCRReleasesHandleAndRescansCapturesArrivingDuringBackgroundOCR() async throws {
        // Codex H3 + Claude M2/L2: completing manual OCR must clear manualOCRTask so background OCR
        // resumes, and captures arriving mid-pass must be rescanned automatically.
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let repo = try LibraryRepository(directory: dir, provider: keys)
        _ = try await repo.load(now: Date())
        let png1 = try makeSyntheticTextPNG(text: "Image 1", width: 200, height: 70)
        let png2 = try makeSyntheticTextPNG(text: "Image 2", width: 220, height: 70)
        let png3 = try makeSyntheticTextPNG(text: "Image 3", width: 240, height: 70)

        let p1 = ClipPayload(representations: [.init(type: "public.png", data: png1)])
        let p2 = ClipPayload(representations: [.init(type: "public.png", data: png2)])
        let p3 = ClipPayload(representations: [.init(type: "public.png", data: png3)])

        let now = Date()
        let s1 = try await repo.ingest(p1, source: .init(), now: now, sessionIDs: [])
        let img1ID = try XCTUnwrap(s1.state.lastUserCopyID)
        let s2 = try await repo.ingest(p2, source: .init(), now: now.addingTimeInterval(1), sessionIDs: [])
        let img2ID = try XCTUnwrap(s2.state.lastUserCopyID)

        let img2Started = expectation(description: "Background OCR started on img2")
        let img2Gate = AsyncGate(armed: true)
        let mockOCR = MockTextRecognizer()
        mockOCR.onRecognize = { data in
            if data.count == png1.count { return "Manual First" }
            if data.count == png2.count {
                await img2Gate.waitIfArmed { img2Started.fulfill() }
                return "Background Second"
            }
            if data.count == png3.count { return "Arrived Third" }
            return nil
        }

        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.h3.\(UUID().uuidString)")),
            textRecognizer: mockOCR,
            shouldDeferBackgroundOCR: { false }
        )
        model.retryStorage()
        try await Task.sleep(for: .milliseconds(50))

        // 1. Run manual OCR on img1 (auto OCR is still off).
        model.extractTextFromImage(img1ID, copyToClipboard: false)
        await model.waitForBackgroundOCR()
        XCTAssertEqual(model.state.items.first(where: { $0.id == img1ID })?.ocrText, "Manual First")

        // 2. Enable automatic background OCR — must NOT be stalled by prior manual OCR!
        model.updateSettings { $0.automaticImageOCREnabled = true }
        await model.waitForSettingsWrite()
        await fulfillment(of: [img2Started], timeout: 3.0)

        // 3. While img2 is actively being recognized, ingest img3 and reload snapshot.
        let s3 = try await repo.ingest(p3, source: .init(), now: now.addingTimeInterval(2), sessionIDs: [])
        let img3ID = try XCTUnwrap(s3.state.lastUserCopyID)
        // Trigger an apply/reschedule while backgroundOCRTask is running.
        model.updateSettings { $0.onboardingComplete = true }
        await model.waitForSettingsWrite()
        img2Gate.release()

        await model.waitForBackgroundOCR()
        XCTAssertEqual(model.state.items.first(where: { $0.id == img2ID })?.ocrText, "Background Second")
        XCTAssertEqual(model.state.items.first(where: { $0.id == img3ID })?.ocrText, "Arrived Third", "Capture arriving during background OCR pass must be automatically rescanned")
    }

    @MainActor func testOversizedSettingsAndCollectionLimitsFailLocallyWithoutRevokingWrites() async throws {
        // Codex H4 + M10: rule/preset/metadata/collection ceiling errors must roll back locally
        // without throwing VaultError.corruptData or pausing capture.
        let dir = try makeDirectory()
        let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
        _ = try await repo.load(now: Date())
        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.h4.\(UUID().uuidString)"))
        )

        // Seed 32 custom rules in repository, then try a 33rd via updateSettings (bypassing UI guard).
        let thirtyTwoRules = (0..<ContentIgnoreRule.maxRules).map {
            ContentIgnoreRule(name: "Rule \($0)", pattern: "pat-\($0)", isEnabled: true)
        }
        model.updateSettings { $0.customIgnoreRules = thirtyTwoRules }
        await model.waitForSettingsWrite()
        XCTAssertEqual(model.state.settings.effectiveCustomIgnoreRules.count, 32)

        model.updateSettings {
            var rules = $0.effectiveCustomIgnoreRules
            rules.append(ContentIgnoreRule(name: "Rule 33", pattern: "pat-33", isEnabled: true))
            $0.customIgnoreRules = rules
        }
        await model.waitForSettingsWrite()
        XCTAssertEqual(model.state.settings.effectiveCustomIgnoreRules.count, 32, "33rd rule must roll back cleanly")
        XCTAssertNil(model.recoveryMessage, "Rule overflow must NOT enter storage recovery")
        let writableAfterRules = await repo.isWritable
        XCTAssertTrue(writableAfterRules, "Rule overflow must NOT revoke repository writes")

        // Seed 50 Smart Collections, then attempt a 51st via AppModel.
        _ = try await repo.mutate { state in
            for i in 0..<ClipboardAnnotationPolicy.maxSmartCollections {
                _ = try state.saveSmartCollection(name: "Col \(i)", query: "type:text", now: Date())
            }
        }
        model.retryStorage()
        try await Task.sleep(for: .milliseconds(50))
        model.saveSmartCollection(name: "Col 51", query: "type:url")
        await model.waitForPendingMutations()
        XCTAssertNil(model.recoveryMessage, "51st Smart Collection must be handled locally without recovery")
        XCTAssertEqual(model.state.effectiveSmartCollections.count, 50)
    }

    @MainActor func testManualOCRCanceledByDismissalSkipsClipboardAndPreservesMultilineText() async throws {
        // Codex H5 + M7: line-preserving explicit copy up to 64 KiB, and palette dismissal cancels clipboard write.
        let dir = try makeDirectory()
        let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
        _ = try await repo.load(now: Date())
        let board = NSPasteboard(name: .init("org.madeordinary.winnel.h5.\(UUID().uuidString)"))
        board.clearContents()
        board.setString("baseline", forType: .string)

        let png = try makeSyntheticTextPNG(text: "Lines", width: 220, height: 80)
        let payload = ClipPayload(representations: [.init(type: "public.png", data: png)])
        let snap = try await repo.ingest(payload, source: .init(), now: Date(), sessionIDs: [])
        let itemID = try XCTUnwrap(snap.state.lastUserCopyID)

        let started = expectation(description: "Manual OCR started")
        let ocrGate = AsyncGate(armed: true)
        let mockOCR = MockTextRecognizer()
        mockOCR.onRecognize = { _ in
            await ocrGate.waitIfArmed { started.fulfill() }
            return "First Line\nSecond Line\nThird Line"
        }

        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: board,
            textRecognizer: mockOCR,
            shouldDeferBackgroundOCR: { true }
        )
        model.retryStorage()
        try await Task.sleep(for: .milliseconds(50))

        // 1. Start Copy Text from Image, then simulate palette dismissal via cancelPendingClipboardAction().
        let countBefore = board.changeCount
        model.extractTextFromImage(itemID, copyToClipboard: true)
        await fulfillment(of: [started], timeout: 3.0)
        model.cancelPendingClipboardAction()
        ocrGate.release()
        await model.waitForBackgroundOCR()
        XCTAssertEqual(board.changeCount, countBefore, "Canceled manual OCR must NOT write to clipboard")
        // Snapshot still adopted the compact search excerpt cleanly!
        XCTAssertEqual(model.state.items.first(where: { $0.id == itemID })?.ocrText, "First Line Second Line Third Line")

        // 2. Now run uncanceled Copy Text from Image and verify multi-line preservation!
        ocrGate.setArmed(false)
        model.extractTextFromImage(itemID, copyToClipboard: true)
        await model.waitForBackgroundOCR()
        XCTAssertEqual(board.string(forType: .string), "First Line\nSecond Line\nThird Line")
    }

    func testTrueV3ShrinkingFallbackOnRawManifestCeiling() async throws {
        // Codex M1: shrinking an existing v3 vault with zero Wave 2 fields at exact v3 manifest ceiling
        // must fall back to `WNLM\x03` (`schemaVersion = 2`) and reopen cleanly.
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let now = Date()
        let p = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("hello".utf8))])
        let encoded = try JSONEncoder().encode(p)
        let item = ClipboardItem(
            copiedAt: now,
            kind: .text,
            textPreview: "hello",
            payloadByteCount: encoded.count,
            fingerprint: p.fingerprint,
            isPinned: true,
            title: "Longer Title!"
        )
        let v3State = LibraryState(schemaVersion: 2, items: [item])
        let v3Bytes = try ManifestCodec.encode(v3State, formatVersion: ManifestCodec.binaryFormatVersionV3)
        let v4State = LibraryState(schemaVersion: 3, items: [item])
        let v4Bytes = try ManifestCodec.encode(v4State, formatVersion: ManifestCodec.binaryFormatVersionV4)
        XCTAssertGreaterThan(v4Bytes.count, v3Bytes.count, "v4 adds optional-field framing bytes over v3")

        // Ceiling equals exact v3Bytes.count: v4 fails, shortened v3 fits!
        let limits = VaultLimits(payloadBytes: 64 * 1024, manifestBytes: v3Bytes.count, totalBytes: 256 * 1024)
        do {
            let vault = try EncryptedVault(directory: dir, keyProvider: keys, limits: limits)
            try await vault.commit(manifest: v3Bytes, newPayloads: [item.id: encoded], retaining: [item.id])
        }

        do {
            let repo = try LibraryRepository(directory: dir, provider: keys, vaultLimits: limits)
            _ = try await repo.load(now: now)
            let shrunk = try await repo.mutate {
                try $0.updateAnnotations(item.id, title: "Short Title", updateTitle: true, note: nil, tags: [])
            }
            XCTAssertEqual(shrunk.state.schemaVersion, 2, "Published schemaVersion must match committed WNLM\\x03 bytes")
            XCTAssertEqual(shrunk.state.items.first?.title, "Short Title")
        }

        let reopened = try LibraryRepository(directory: dir, provider: keys, vaultLimits: limits)
        let reloaded = try await reopened.load(now: now)
        XCTAssertEqual(reloaded.state.items.first?.title, "Short Title")
        XCTAssertEqual(reloaded.state.schemaVersion, 2)
    }

    @MainActor func testRAMOnlyOCRStaysInOCRCacheAndSessionOnlyOverflowRefreshesSearch() async throws {
        // Codex M3 + M4 + Claude M5/L3:
        // 1. OCRCache.store(nil) keeps attempt ledger.
        let cache = OCRCache()
        let idA = UUID()
        cache.store(nil, for: idA, fingerprint: "fp-nil")
        XCTAssertTrue(cache.hasAttempted(id: idA, fingerprint: "fp-nil"), "store(nil) must retain session attempt record")

        // 2. RAM-only image OCR lives strictly in OCRCache (not LibraryState.items) and refreshes search + Smart Collections.
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let repo = try LibraryRepository(directory: dir, provider: keys)
        _ = try await repo.load(now: Date())
        let png = try makeSyntheticTextPNG(text: "RAM Invoice", width: 220, height: 80)
        let mockOCR = MockTextRecognizer()
        mockOCR.defaultResponse = "RAMOnlySecretTerm991"

        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.ramocr.\(UUID().uuidString)")),
            textRecognizer: mockOCR,
            shouldDeferBackgroundOCR: { false }
        )
        model.updateSettings {
            $0.retention = .ramOnly
            $0.automaticImageOCREnabled = true
        }
        await model.waitForSettingsWrite()
        model.saveSmartCollection(name: "OCR Hits", query: "has:ocr")
        await model.waitForPendingMutations()
        let colID = try XCTUnwrap(model.state.effectiveSmartCollections.first?.id)

        // Ingest unsaved RAM-only image and reload snapshot into AppModel.
        let payload = ClipPayload(representations: [.init(type: "public.png", data: png)])
        let ingested = try await repo.ingest(payload, source: .init(), now: Date(), sessionIDs: [])
        let imgID = try XCTUnwrap(ingested.state.lastUserCopyID)
        model.retryStorage()
        try await Task.sleep(for: .milliseconds(50))
        await model.waitForBackgroundOCR()

        let item = try XCTUnwrap(model.state.items.first(where: { $0.id == imgID }))
        XCTAssertNil(item.ocrText, "RAM-only unsaved item must NOT store ocrText in LibraryState.items")
        XCTAssertNil(item.ocrStatus, "RAM-only unsaved item must NOT mark ocrStatus in LibraryState.items")
        XCTAssertEqual(model.recognizedText(for: item), "RAMOnlySecretTerm991")

        // Active search & Smart Collections must pick up session-only OCR immediately!
        model.searchQuery = "RAMOnlySecretTerm991"
        await model.waitForFullTextHydration()
        XCTAssertEqual(model.visibleItems.map(\.id), [imgID])
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.itemsForSmartCollection(colID).map(\.id), [imgID])
    }

    @MainActor func testSmartCollectionNeverLeaksGlobalSearchWhilePendingAndFiltersDeletedItemsLive() async throws {
        // Codex M5: unresolved Smart Collection returns [] (never global search results), and deleted
        // items disappear immediately via live index resolution.
        let dir = try makeDirectory()
        let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
        _ = try await repo.load(now: Date())
        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.sc.\(UUID().uuidString)"))
        )
        let p = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("alpha needle".utf8))])
        let snap = try await repo.ingest(p, source: .init(), now: Date(), sessionIDs: [])
        let itemID = try XCTUnwrap(snap.state.lastUserCopyID)
        model.retryStorage()
        try await Task.sleep(for: .milliseconds(50))

        // Select a nonexistent/pending smart collection ID while searching "needle".
        let pendingID = UUID()
        model.libraryScope = .smartCollection(pendingID)
        model.searchQuery = "needle"
        await model.waitForFullTextHydration()
        XCTAssertTrue(model.visibleItems.isEmpty, "Unresolved Smart Collection must NEVER leak global search results")

        // Create real Smart Collection, let it resolve, then delete item and verify instant live filtering.
        model.saveSmartCollection(name: "Text Needle", query: "needle")
        await model.waitForPendingMutations()
        let realColID = try XCTUnwrap(model.state.effectiveSmartCollections.first?.id)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(model.itemsForSmartCollection(realColID).map(\.id), [itemID])

        model.deleteEverywhere(itemID)
        await model.waitForPendingMutations()
        XCTAssertTrue(model.itemsForSmartCollection(realColID).isEmpty, "Deleted items must vanish immediately from Smart Collection")
    }

    @MainActor func testLockPreservesShortcutsRedactsOnFailAndUnlocksIntoRecoveryWhenVaultUnreadable() async throws {
        // Claude M1, M4, L1 + Codex M9:
        // 1. Custom shortcuts & placement survive locked redaction; sensitive rules stay redacted even on fail().
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let repo = try LibraryRepository(directory: dir, provider: keys)
        _ = try await repo.load(now: Date())
        let auth = MockDeviceAuthenticator()
        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.lockfix.\(UUID().uuidString)")),
            deviceAuthenticator: auth
        )
        model.updateSettings {
            $0.paletteShortcutKeyCode = 8 // C
            $0.paletteShortcutModifiers = 768
            $0.openPaletteAtPointer = true
            $0.excludedBundleIdentifiers = ["com.secret.app"]
            $0.customIgnoreRules = [ContentIgnoreRule(name: "Secret", pattern: "top-secret", isEnabled: true)]
        }
        await model.waitForSettingsWrite()
        let lockOK = await model.setVaultLockEnabled(true)
        XCTAssertTrue(lockOK)

        model.lockLibrary()
        XCTAssertTrue(model.isLibraryLocked)
        XCTAssertEqual(model.state.settings.paletteShortcutKeyCode, 8, "Custom shortcut must survive locked presentation")
        XCTAssertEqual(model.state.settings.openPaletteAtPointer, true)
        XCTAssertTrue(model.state.settings.excludedBundleIdentifiers.isEmpty, "Exclusions must remain redacted while locked")
        XCTAssertNil(model.state.settings.customIgnoreRules, "Custom rules must remain redacted while locked")

        // Trigger a failure while locked — published state must STILL remain redacted!
        model.simulateFailure(VaultError.storageLimit)
        XCTAssertTrue(model.state.settings.excludedBundleIdentifiers.isEmpty, "fail() while locked must NEVER unredact exclusions")
        XCTAssertNil(model.state.settings.customIgnoreRules, "fail() while locked must NEVER unredact custom rules")

        // Seed an expired recent item (48h old under 24h retention) directly into disk state
        // so it exists immediately before unlock and must be trimmed in memory on recovery unlock.
        let expiredPayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("expired secret".utf8))])
        let oldNow = Date().addingTimeInterval(-48 * 3600)
        _ = try await repo.ingest(expiredPayload, source: .init(), now: oldNow, sessionIDs: [])
        let beforeRecoverySnap = await repo.currentSnapshot()
        XCTAssertEqual(beforeRecoverySnap.state.items.count, 1, "Expired item must be seeded in repo before recovery unlock")

        // 2. Corrupt vault behind the scenes so repository write fails on unlock; unlock MUST expose RecoveryView instead of stranding user behind lock!
        let manifestURL = dir.appendingPathComponent("manifest.sealed")
        try Data("corrupted-bytes".utf8).write(to: manifestURL)
        _ = try? await repo.load(now: Date()) // Revokes writeAuthorization cleanly.
        auth.nextResult = .authenticated
        await model.unlockLibrary()
        XCTAssertFalse(model.isLibraryLocked, "Authenticated unlock on unreadable vault must unlock into Recovery instead of stranding user")
        XCTAssertTrue(model.isHardRecovery)
        XCTAssertTrue(model.state.items.isEmpty, "Expired items must stay trimmed in memory when unlocking into recovery")
    }

    @MainActor func testBackgroundOCRSurfacesUnreadablePayloadCorruptionThroughRecovery() async throws {
        // Codex M6: enable automatic OCR FIRST under deferral so settings commit does not touch
        // the deleted payload; then delete the payload and verify OCR's own payload read triggers recovery.
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        final class ReadTracker: @unchecked Sendable {
            private let lock = NSLock()
            var readIDs: [UUID] = []
            func record(_ id: UUID) { lock.withLock { readIDs.append(id) } }
            func snapshot() -> [UUID] { lock.withLock { readIDs } }
        }
        let tracker = ReadTracker()
        let repo = try LibraryRepository(
            directory: dir,
            provider: keys,
            beforePayloadRead: { id in tracker.record(id) }
        )
        _ = try await repo.load(now: Date())
        let png = try makeSyntheticTextPNG(text: "Corrupt Me", width: 200, height: 70)
        let payload = ClipPayload(representations: [.init(type: "public.png", data: png)])
        let snap = try await repo.ingest(payload, source: .init(), now: Date(), sessionIDs: [])
        let imgID = try XCTUnwrap(snap.state.lastUserCopyID)

        var deferOCR = true
        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.m6.\(UUID().uuidString)")),
            textRecognizer: MockTextRecognizer(),
            shouldDeferBackgroundOCR: { deferOCR }
        )
        model.retryStorage()
        try await Task.sleep(for: .milliseconds(50))
        model.updateSettings { $0.automaticImageOCREnabled = true }
        await model.waitForSettingsWrite()
        XCTAssertNil(model.recoveryMessage, "Settings commit must succeed while OCR is deferred")

        // NOW delete the sealed payload file on disk and release deferral so background OCR reads it.
        let payloadFile = dir.appendingPathComponent("\(imgID.uuidString.lowercased()).sealed")
        try FileManager.default.removeItem(at: payloadFile)
        deferOCR = false
        model.scheduleBackgroundOCRIfNeeded()
        await model.waitForBackgroundOCR()

        XCTAssertTrue(tracker.snapshot().contains(imgID), "Background OCR payload-read path must have executed")
        XCTAssertEqual(model.recoveryKind, .unreadable, "Missing/corrupt payload during background OCR must surface recovery instead of silently revoking writes")
    }

    // MARK: - Wave 2 R2 Regression Tests (Codex H1-H6, M9, M12 + Claude M2/M3)

    @MainActor func testLockedRecoveryRefusesEraseWhenAuthenticationUnavailable() async throws {
        // Codex H1: locked recovery MUST fail closed when device authentication is unavailable.
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let repo = try LibraryRepository(directory: dir, provider: keys)
        _ = try await repo.load(now: Date())
        let auth = MockDeviceAuthenticator()
        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.h1lock.\(UUID().uuidString)")),
            deviceAuthenticator: auth
        )
        let p = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("keep me".utf8))])
        _ = try await repo.ingest(p, source: .init(), now: Date(), sessionIDs: [])
        model.retryStorage()
        try await Task.sleep(for: .milliseconds(50))

        let enabled = await model.setVaultLockEnabled(true)
        XCTAssertTrue(enabled)
        model.lockLibrary()
        XCTAssertTrue(model.isLibraryLocked)

        // Device auth becomes unavailable: resetStorageAfterConfirmation MUST refuse deletion!
        auth.available = false
        model.resetStorageAfterConfirmation()
        await model.waitForPendingMutations()
        let snap = await repo.currentSnapshot()
        XCTAssertEqual(snap.state.items.count, 1, "Locked erase must fail closed when device auth is unavailable")
        XCTAssertTrue(model.isLibraryLocked)
    }

    @MainActor func testLockPreservesIgnoreNextCopyAndPendingPauseRequest() async throws {
        // Codex H3 & H4:
        // 1. With pauseCaptureWhileLocked == false, locking/unlocking must NOT disarm Ignore Next Copy.
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let mutationGate = AsyncGate(armed: false)
        let repo = try LibraryRepository(
            directory: dir,
            provider: keys,
            beforeMutation: { await mutationGate.waitIfArmed {} }
        )
        _ = try await repo.load(now: Date())
        let auth = MockDeviceAuthenticator()
        let board = NSPasteboard(name: .init("org.madeordinary.winnel.h3h4.\(UUID().uuidString)"))
        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: board,
            monitorPermissionStatus: { .allowed },
            deviceAuthenticator: auth
        )
        model.updateSettings {
            $0.onboardingComplete = true
            $0.captureEnabled = true
            $0.pauseCaptureWhileLocked = false
        }
        await model.waitForSettingsWrite()
        let lockOK = await model.setVaultLockEnabled(true)
        XCTAssertTrue(lockOK)
        model.resumeCaptureFromUser()
        await model.waitForPendingMutations()
        XCTAssertEqual(model.captureState, .active)

        model.armIgnoreNextCopy(expiresAfter: 60)
        XCTAssertTrue(model.ignoreNextCopyActive)

        model.lockLibrary()
        XCTAssertTrue(model.isLibraryLocked)
        XCTAssertTrue(model.ignoreNextCopyActive, "Locking with background capture active must NOT disarm Ignore Next Copy")
        XCTAssertEqual(model.captureState, .active)

        await model.unlockLibrary()
        XCTAssertFalse(model.isLibraryLocked)
        XCTAssertTrue(model.ignoreNextCopyActive, "Unlocking with background capture active must NOT disarm Ignore Next Copy")

        // 2. Pending Pause request must survive Library Lock and NOT restart monitor while committing.
        mutationGate.setArmed(true)
        model.pause(until: Date().addingTimeInterval(900))
        XCTAssertEqual(model.captureState, .paused)
        model.lockLibrary()
        XCTAssertEqual(model.captureState, .paused, "Locking must NOT resume capture while a Pause commit is pending")
        mutationGate.release()
        await model.waitForPendingMutations()
        let snap = await repo.currentSnapshot()
        XCTAssertEqual(snap.state.settings.capturePaused, true, "Pending Pause must commit across Library Lock")
        XCTAssertEqual(model.captureState, .paused)
    }

    @MainActor func testOCRRevalidatesPrivacyRulesMidBatchAndPreservesAttemptLedgerAcrossLock() async throws {
        // Codex H5 + Claude M3:
        // 1. Adding a custom ignore rule while background OCR is mid-batch must block previously buffered matching text!
        // Because `allSorted` orders newest-first, give `img1` the NEWER timestamp so `img1` is recognized FIRST
        // and buffered before `img2` starts and suspends on the gate.
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let repo = try LibraryRepository(directory: dir, provider: keys)
        _ = try await repo.load(now: Date())
        let png1 = try makeSyntheticTextPNG(text: "First", width: 200, height: 70)
        let png2 = try makeSyntheticTextPNG(text: "Second", width: 220, height: 70)
        let now = Date()
        let s2 = try await repo.ingest(ClipPayload(representations: [.init(type: "public.png", data: png2)]), source: .init(), now: now, sessionIDs: [])
        let img2ID = try XCTUnwrap(s2.state.lastUserCopyID)
        let s1 = try await repo.ingest(ClipPayload(representations: [.init(type: "public.png", data: png1)]), source: .init(), now: now.addingTimeInterval(1), sessionIDs: [])
        let img1ID = try XCTUnwrap(s1.state.lastUserCopyID)

        final class OrderTracker: @unchecked Sendable {
            private let lock = NSLock()
            var seenLengths: [Int] = []
            func append(_ len: Int) { lock.withLock { seenLengths.append(len) } }
            func snapshot() -> [Int] { lock.withLock { seenLengths } }
        }
        let orderTracker = OrderTracker()
        let secondStarted = expectation(description: "Second image entered OCR")
        let gate = AsyncGate(armed: true)
        let mockOCR = MockTextRecognizer()
        mockOCR.onRecognize = { data in
            orderTracker.append(data.count)
            if data.count == png1.count { return "safe-until-rule-added-xyz" }
            if data.count == png2.count {
                await gate.waitIfArmed { secondStarted.fulfill() }
                return "ordinary second image"
            }
            return nil
        }

        let auth = MockDeviceAuthenticator()
        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.h5ocr.\(UUID().uuidString)")),
            textRecognizer: mockOCR,
            deviceAuthenticator: auth,
            shouldDeferBackgroundOCR: { false }
        )
        model.retryStorage()
        try await Task.sleep(for: .milliseconds(50))
        let lockEnabled = await model.setVaultLockEnabled(true)
        XCTAssertTrue(lockEnabled)
        model.updateSettings { $0.automaticImageOCREnabled = true }
        await model.waitForSettingsWrite()

        await fulfillment(of: [secondStarted], timeout: 3.0)
        XCTAssertEqual(orderTracker.snapshot(), [png1.count, png2.count], "img1 must be recognized and buffered BEFORE img2 pauses")
        // Add custom rule matching img1's ALREADY-BUFFERED text while img2 is recognizing!
        XCTAssertTrue(model.addCustomIgnoreRule(name: "Late Rule", pattern: "safe-until-rule-added-xyz"))
        await model.waitForSettingsWrite()
        gate.release()
        await model.waitForBackgroundOCR()

        XCTAssertNil(model.state.items.first(where: { $0.id == img1ID })?.ocrText, "Late privacy rule must prevent buffered matching OCR text from persisting")
        XCTAssertEqual(model.state.items.first(where: { $0.id == img2ID })?.ocrText, "ordinary second image")

        // 2. Lock and unlock: img1's session-attempted record must SURVIVE lock so wake/unlock does NOT re-OCR img1!
        let callsBeforeLock = mockOCR.callCount
        model.lockLibrary()
        await model.unlockLibrary()
        await model.waitForBackgroundOCR()
        XCTAssertEqual(mockOCR.callCount, callsBeforeLock, "Unlocking must NOT re-scan already attempted images")
    }

    @MainActor func testMixedOCRBatchRefreshesSmartCollectionsAndSingleDeletePreservesSurvivingSessionOCR() async throws {
        // Codex #4, #5 + Claude M1:
        // In RAM-only mode with 1 pinned image (durable OCR) + 1 unsaved image (session-only OCR) + 1 unrelated text clip:
        // - Mixed batch persists pinned image AND caches unsaved image, refreshing Smart Collection (`has:ocr`) to contain BOTH!
        // - Deleting the unrelated text clip preserves the surviving unsaved image's session OCR!
        let dir = try makeDirectory()
        let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
        _ = try await repo.load(now: Date())
        let pngPinned = try makeSyntheticTextPNG(text: "PinnedDoc", width: 200, height: 70)
        let pngRAM = try makeSyntheticTextPNG(text: "RAMDoc", width: 230, height: 70)
        let mockOCR = MockTextRecognizer()
        mockOCR.responsesByLength[pngPinned.count] = "PinnedTokenAlpha"
        mockOCR.responsesByLength[pngRAM.count] = "SessionTokenBeta"

        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.mixedocr.\(UUID().uuidString)")),
            textRecognizer: mockOCR,
            shouldDeferBackgroundOCR: { false }
        )
        model.updateSettings {
            $0.retention = .ramOnly
            $0.automaticImageOCREnabled = true
        }
        await model.waitForSettingsWrite()
        model.saveSmartCollection(name: "All OCR", query: "has:ocr")
        await model.waitForPendingMutations()
        let colID = try XCTUnwrap(model.state.effectiveSmartCollections.first?.id)

        let now = Date()
        let sPinned = try await repo.ingest(ClipPayload(representations: [.init(type: "public.png", data: pngPinned)]), source: .init(), now: now, sessionIDs: [])
        let pinnedID = try XCTUnwrap(sPinned.state.lastUserCopyID)
        _ = try await repo.mutate { _ = try $0.setPinned(pinnedID, true, now: now) }
        let sRAM = try await repo.ingest(ClipPayload(representations: [.init(type: "public.png", data: pngRAM)]), source: .init(), now: now.addingTimeInterval(1), sessionIDs: [])
        let ramID = try XCTUnwrap(sRAM.state.lastUserCopyID)
        let sTxt = try await repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("throwaway".utf8))]), source: .init(), now: now.addingTimeInterval(2), sessionIDs: [])
        let txtID = try XCTUnwrap(sTxt.state.lastUserCopyID)

        model.retryStorage()
        try await Task.sleep(for: .milliseconds(60))
        await model.waitForBackgroundOCR()
        try await Task.sleep(for: .milliseconds(80))

        let matchedIDs = Set(model.itemsForSmartCollection(colID).map(\.id))
        XCTAssertEqual(matchedIDs, [pinnedID, ramID], "Mixed durable + session-only OCR batch must resolve Smart Collection to include both items")

        // Delete the unrelated text clip: surviving RAM-only image must keep its session-only OCR!
        model.deleteEverywhere(txtID)
        await model.waitForPendingMutations()
        try await Task.sleep(for: .milliseconds(80))
        let ramItem = try XCTUnwrap(model.state.items.first(where: { $0.id == ramID }))
        XCTAssertEqual(model.recognizedText(for: ramItem), "SessionTokenBeta", "Deleting an unrelated clip must preserve surviving session OCR")
    }

    func testManifestEvictionUsesV3FallbackToAvoidExtraHistoryVictim() async throws {
        // Codex H6: eviction probes must evaluate eligible v3 framing so a capture that fits in v3
        // after evicting 1 victim does NOT evict a 2nd victim due to v4's +8 framing bytes.
        let dir = try makeDirectory()
        let keys = FixtureVaultKeys()
        let now = Date()
        let p1 = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("clip-one-111".utf8))])
        let p2 = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("clip-two-222".utf8))])
        let p3 = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("clip-thr-333".utf8))])
        let e1 = try JSONEncoder().encode(p1)
        let e2 = try JSONEncoder().encode(p2)
        let e3 = try JSONEncoder().encode(p3)

        let item1 = ClipboardItem(copiedAt: now.addingTimeInterval(-20), kind: .text, textPreview: "clip-one-111", searchText: "clip-one-111", payloadByteCount: e1.count, fingerprint: p1.fingerprint, singleLineDirectPasteEligible: true, plainTextSingleLineDirectPasteEligible: true, hasEmbeddedImage: false, searchTextSynthesized: false)
        let item2 = ClipboardItem(copiedAt: now.addingTimeInterval(-10), kind: .text, textPreview: "clip-two-222", searchText: "clip-two-222", payloadByteCount: e2.count, fingerprint: p2.fingerprint, singleLineDirectPasteEligible: true, plainTextSingleLineDirectPasteEligible: true, hasEmbeddedImage: false, searchTextSynthesized: false)
        let item3 = ClipboardItem(copiedAt: now, kind: .text, textPreview: "clip-thr-333", searchText: "clip-thr-333", payloadByteCount: e3.count, fingerprint: p3.fingerprint, singleLineDirectPasteEligible: true, plainTextSingleLineDirectPasteEligible: true, hasEmbeddedImage: false, searchTextSynthesized: false)

        let initialV3 = LibraryState(schemaVersion: 2, items: [item1, item2], lastUserCopyID: item2.id)
        let initialV3Bytes = try ManifestCodec.encode(initialV3, formatVersion: ManifestCodec.binaryFormatVersionV3)
        let oneVictimV3 = LibraryState(schemaVersion: 2, items: [item2, item3], lastUserCopyID: item3.id)
        let oneVictimV3Bytes = try ManifestCodec.encode(oneVictimV3, formatVersion: ManifestCodec.binaryFormatVersionV3)
        let oneVictimV4Bytes = try ManifestCodec.encode(LibraryState(schemaVersion: 3, items: [item2, item3], lastUserCopyID: item3.id), formatVersion: ManifestCodec.binaryFormatVersionV4)
        XCTAssertGreaterThan(oneVictimV4Bytes.count, oneVictimV3Bytes.count)

        // Manifest cap fits exactly 2 items in v3 (1 victim evicted), but NOT 2 items in v4 and NOT 3 items!
        let manifestCap = max(initialV3Bytes.count, oneVictimV3Bytes.count)
        XCTAssertLessThan(manifestCap, oneVictimV4Bytes.count)
        let limits = VaultLimits(payloadBytes: 64 * 1024, manifestBytes: manifestCap, totalBytes: 256 * 1024)
        do {
            let vault = try EncryptedVault(directory: dir, keyProvider: keys, limits: limits)
            try await vault.commit(manifest: initialV3Bytes, newPayloads: [item1.id: e1, item2.id: e2], retaining: [item1.id, item2.id])
        }

        let repo = try LibraryRepository(directory: dir, provider: keys, vaultLimits: limits)
        _ = try await repo.load(now: now)
        let after = try await repo.ingest(p3, source: .init(), now: now, sessionIDs: [])
        XCTAssertEqual(after.state.items.count, 2, "Eligible v3 eviction probe must evict only 1 victim instead of 2")
        XCTAssertTrue(after.state.items.contains(where: { $0.id == item2.id }))
        XCTAssertEqual(after.state.schemaVersion, 2)
    }

    @MainActor func testUnlockRecoversFromMissedScreenUnlockAndValidatesLargeCollectionCeilingsLocally() async throws {
        // Codex M9 + M12:
        let dir = try makeDirectory()
        let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
        _ = try await repo.load(now: Date())
        let auth = MockDeviceAuthenticator()
        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.m9m12.\(UUID().uuidString)")),
            deviceAuthenticator: auth
        )
        model.screenLockProbe = { false }
        let lockOK = await model.setVaultLockEnabled(true)
        XCTAssertTrue(lockOK)

        // Simulate macOS screen lock followed by a MISSED com.apple.screenIsUnlocked notification.
        model.handleLifecycleSuspension(screenLocked: true)
        XCTAssertTrue(model.isLibraryLocked)
        await model.unlockLibrary()
        XCTAssertFalse(model.isLibraryLocked, "Unlock button must recover from missed screen-unlock notice after live auth")
        XCTAssertGreaterThanOrEqual(auth.authCalls, 2)

        // Codex M12: > 4,096 excluded bundle IDs must fail locally without revoking repository writes.
        let tooManyBundles = Set((0..<4_097).map { "com.example.app\($0)" })
        model.updateSettings { $0.excludedBundleIdentifiers = tooManyBundles }
        await model.waitForSettingsWrite()
        XCTAssertNil(model.recoveryMessage, "Oversized exclusion list must be rejected locally without recovery")
        let writable = await repo.isWritable
        XCTAssertTrue(writable, "Oversized exclusion list must NOT revoke repository writes")
    }

    @MainActor func testConfirmedDeleteAllDataDrainsAcrossShutdownAndManualLockRevokesQueuedErase() async throws {
        // Codex R4 #2, #3, #4:
        // 1. Confirmed Delete All Data queued behind another FIFO mutation drains across shutdown()!
        let dir1 = try makeDirectory()
        let keys1 = FixtureVaultKeys()
        do {
            let gate = AsyncGate(armed: true)
            let repo = try LibraryRepository(
                directory: dir1,
                provider: keys1,
                beforeMutation: { await gate.waitIfArmed {} }
            )
            _ = try await repo.load(now: Date())
            _ = try await repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("erase on quit".utf8))]), source: .init(), now: Date(), sessionIDs: [])
            let model = AppModel(
                fixtureMode: true,
                repository: repo,
                pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r4quit.\(UUID().uuidString)"))
            )
            model.retryStorage()
            try await Task.sleep(for: .milliseconds(50))
            // Queue an ordinary mutation held at `beforeMutation`, then confirm Delete All Data and quit!
            model.updateSettings { $0.onboardingComplete = true }
            model.deleteAllData()
            let shutdownTask = Task { await model.shutdown() }
            try await Task.sleep(for: .milliseconds(40))
            gate.release()
            await shutdownTask.value
        }
        let reopened1 = try LibraryRepository(directory: dir1, provider: keys1)
        let afterQuit = try await reopened1.load(now: Date())
        XCTAssertTrue(afterQuit.state.items.isEmpty, "Confirmed Delete All Data must complete across shutdown instead of canceling")

        // 2. Manual lock while unlocked Delete All Data is queued revokes the erase and preserves lock!
        let dir2 = try makeDirectory()
        let keys2 = FixtureVaultKeys()
        let gate2 = AsyncGate(armed: false)
        let repo2 = try LibraryRepository(
            directory: dir2,
            provider: keys2,
            beforeMutation: { await gate2.waitIfArmed {} }
        )
        _ = try await repo2.load(now: Date())
        _ = try await repo2.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("keep locked".utf8))]), source: .init(), now: Date(), sessionIDs: [])
        let auth = MockDeviceAuthenticator()
        let model2 = AppModel(
            fixtureMode: true,
            repository: repo2,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r4lock.\(UUID().uuidString)")),
            deviceAuthenticator: auth
        )
        model2.retryStorage()
        try await Task.sleep(for: .milliseconds(50))
        let enabled = await model2.setVaultLockEnabled(true)
        XCTAssertTrue(enabled)

        gate2.setArmed(true)
        model2.updateSettings { $0.onboardingComplete = true }
        model2.deleteAllData()
        model2.lockLibrary()
        XCTAssertTrue(model2.isLibraryLocked)
        gate2.release()
        await model2.waitForPendingMutations()
        XCTAssertTrue(model2.isLibraryLocked, "Queued unlocked erase must NOT clear a newer manual lock")
        let snap2 = await repo2.currentSnapshot()
        XCTAssertEqual(snap2.state.items.count, 1, "Manual lock arriving before reset begins must revoke deletion")
    }

    @MainActor func testR5QueuedEraseRecoveryRevocationLockedRetryPauseOCRSuspensionAndShortcutRollback() async throws {
        // 1. Codex R5 #1: a queued unlocked erase is revoked if a newer recovery failure occurs before reset runs.
        let dir1 = try makeDirectory()
        let keys1 = FixtureVaultKeys()
        let gate1 = AsyncGate(armed: false)
        let repo1 = try LibraryRepository(
            directory: dir1,
            provider: keys1,
            beforeMutation: { await gate1.waitIfArmed {} }
        )
        _ = try await repo1.load(now: Date())
        _ = try await repo1.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("survive recovery".utf8))]), source: .init(), now: Date(), sessionIDs: [])
        let model1 = AppModel(
            fixtureMode: true,
            repository: repo1,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r5rec.\(UUID().uuidString)"))
        )
        model1.retryStorage()
        try await Task.sleep(for: .milliseconds(50))
        gate1.setArmed(true)
        model1.updateSettings { $0.onboardingComplete = true }
        await gate1.waitUntilEntered()
        model1.deleteAllData()
        for _ in 0..<200 where await repo1.queuedTransactionCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let queued1 = await repo1.queuedTransactionCount
        XCTAssertGreaterThan(queued1, 0, "Delete All Data must be queued in repository FIFO before failure fires")
        model1.simulateFailure(VaultError.ioFailure)
        gate1.release()
        await model1.waitForPendingMutations()
        let snap1 = await repo1.currentSnapshot()
        XCTAssertEqual(snap1.state.items.count, 1, "Newer recovery failure must revoke a queued unlocked erase")

        // 2. Codex R5 #2: locked storage recovery with pauseCaptureWhileLocked == false MUST NOT
        // restart clipboard polling before the indefinite pause commits.
        let dir2 = try makeDirectory()
        let keys2 = FixtureVaultKeys()
        let gate2 = AsyncGate(armed: false)
        let repo2 = try LibraryRepository(
            directory: dir2,
            provider: keys2,
            beforeMutation: { await gate2.waitIfArmed {} }
        )
        _ = try await repo2.load(now: Date())
        _ = try await repo2.mutate { state in
            state.settings.onboardingComplete = true
            state.settings.captureEnabled = true
            state.settings.capturePaused = false
            state.settings.vaultLockEnabled = true
            state.settings.pauseCaptureWhileLocked = false
        }
        let model2 = AppModel(
            fixtureMode: true,
            repository: repo2,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r5retry.\(UUID().uuidString)")),
            monitorPermissionStatus: { .allowed }
        )
        model2.simulateFailure(VaultError.ioFailure)
        gate2.setArmed(true)
        model2.retryStorage()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(model2.isLibraryLocked)
        XCTAssertNotEqual(model2.captureState, .active, "Locked recovery must NOT resume polling before indefinite pause commits")
        gate2.release()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model2.captureState, .paused)

        // 3. Codex R5 #3: queued OCR Save as Clip is revoked by suspension even if the user resumes before FIFO runs.
        let dir3 = try makeDirectory()
        let keys3 = FixtureVaultKeys()
        let gate3 = AsyncGate(armed: false)
        let repo3 = try LibraryRepository(
            directory: dir3,
            provider: keys3,
            beforeMutation: { await gate3.waitIfArmed {} }
        )
        _ = try await repo3.load(now: Date())
        let model3 = AppModel(
            fixtureMode: true,
            repository: repo3,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r5ocr.\(UUID().uuidString)"))
        )
        model3.retryStorage()
        try await Task.sleep(for: .milliseconds(50))
        gate3.setArmed(true)
        model3.updateSettings { $0.onboardingComplete = true }
        await gate3.waitUntilEntered()
        model3.saveExtractedOCRTextAsClip("stale ocr text after suspension")
        for _ in 0..<200 where await repo3.queuedTransactionCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let queued3 = await repo3.queuedTransactionCount
        XCTAssertGreaterThan(queued3, 0, "OCR Save as Clip must be queued in repository FIFO before suspension fires")
        model3.handleLifecycleSuspension(screenLocked: false)
        model3.endSuspensionFromUser()
        gate3.release()
        await model3.waitForPendingMutations()
        let snap3 = await repo3.currentSnapshot()
        XCTAssertTrue(snap3.state.items.isEmpty, "Queued OCR Save as Clip must be revoked across suspension even after user resumes")

        // 4. Codex R5 #4: locking while a provisional shortcut write is pending triggers onSettingsRollback.
        let dir4 = try makeDirectory()
        let keys4 = FixtureVaultKeys()
        let gate4 = AsyncGate(armed: false)
        let repo4 = try LibraryRepository(
            directory: dir4,
            provider: keys4,
            beforeMutation: { await gate4.waitIfArmed {} }
        )
        _ = try await repo4.load(now: Date())
        let auth4 = MockDeviceAuthenticator()
        let model4 = AppModel(
            fixtureMode: true,
            repository: repo4,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r5key.\(UUID().uuidString)")),
            deviceAuthenticator: auth4
        )
        model4.retryStorage()
        try await Task.sleep(for: .milliseconds(50))
        let lockEnabled = await model4.setVaultLockEnabled(true)
        XCTAssertTrue(lockEnabled)
        var rollbackCount = 0
        model4.onApplyOpenShortcut = { _ in true }
        model4.onSettingsRollback = { _ in rollbackCount += 1 }
        gate4.setArmed(true)
        let provisional = ShortcutSpec(keyCode: 8, modifiers: 2304) // ⌥⌘C
        XCTAssertTrue(model4.applyOpenShortcut(provisional))
        model4.lockLibrary()
        XCTAssertGreaterThanOrEqual(rollbackCount, 1, "Locking while a provisional shortcut write is pending must invoke onSettingsRollback")
        gate4.release()
        await model4.waitForSettingsWrite()

        // 5. Codex R6/R7 #1: retryStorage capacity recovery hides expired recent history in UI
        // AND keeps expired history hidden across subsequent no-op mutations while preserving
        // authoritative `diskState` in the repository so edits remain unlocked.
        let dir5 = try makeDirectory()
        let keys5 = FixtureVaultKeys()
        let now5 = Date()
        let expired5 = ClipboardItem(
            copiedAt: now5.addingTimeInterval(-48 * 3600),
            kind: .text,
            textPreview: "expired-secret",
            searchText: "expired-secret",
            payloadByteCount: 64,
            fingerprint: "fp-expired-r6",
            isPinned: false,
            isRecent: true
        )
        let saved5 = ClipboardItem(
            copiedAt: now5,
            kind: .text,
            textPreview: "pinned-item",
            searchText: "pinned-item",
            payloadByteCount: 64,
            fingerprint: "fp-saved-r6",
            isPinned: true,
            isRecent: true
        )
        let pExpired5 = try JSONEncoder().encode(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("expired-secret".utf8))]))
        let pSaved5 = try JSONEncoder().encode(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("pinned-item".utf8))]))
        let v3State = LibraryState(schemaVersion: 2, items: [expired5, saved5], stacks: [], settings: Settings())
        let v3Manifest = try ManifestCodec.encode(v3State, formatVersion: ManifestCodec.binaryFormatVersionV3)
        let currentDiskUsage: Int
        do {
            let writerVault = try EncryptedVault(directory: dir5, keyProvider: keys5)
            _ = try await writerVault.commit(
                manifest: v3Manifest,
                newPayloads: [expired5.id: pExpired5, saved5.id: pSaved5],
                retaining: [expired5.id, saved5.id]
            )
            currentDiskUsage = try await writerVault.usageBytes()
        }
        // Set `totalBytes` equal to current disk usage so reading succeeds, while staging the
        // startup retention rewrite exceeds capacity and surfaces `RepositoryTransitionError(.storageLimit)`.
        let tightRepo5 = try LibraryRepository(
            directory: dir5,
            provider: keys5,
            vaultLimits: VaultLimits(payloadBytes: 20 * 1024 * 1024, manifestBytes: 32 * 1024 * 1024, totalBytes: currentDiskUsage)
        )
        let model5 = AppModel(
            fixtureMode: true,
            repository: tightRepo5,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.r6cap.\(UUID().uuidString)"))
        )
        model5.retryStorage()
        for _ in 0..<200 where model5.recoveryKind == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(model5.recoveryKind, .storageFull)
        XCTAssertEqual(model5.state.items.map(\.id), [saved5.id], "Expired recent item must NEVER be exposed in UI on retry capacity recovery")
        // Saving unchanged annotations returns the same-revision repository snapshot; expired history must stay hidden!
        var annotationSucceeded = false
        model5.updateItemAnnotations(
            itemID: saved5.id,
            title: nil,
            note: nil,
            rawTagInput: "",
            expectedNote: saved5.note,
            expectedTags: saved5.tags,
            onResult: { result in
                if case .success = result { annotationSucceeded = true }
            }
        )
        await model5.waitForPendingMutations()
        XCTAssertTrue(annotationSucceeded, "Unchanged annotation save during capacity recovery must succeed without conflict")
        XCTAssertEqual(model5.state.items.map(\.id), [saved5.id], "No-op mutation during capacity recovery must NOT re-expose expired history")
        let repo5Snap = await tightRepo5.currentSnapshot()
        XCTAssertEqual(repo5Snap.state.items.count, 2, "Repository retains authoritative diskState for subsequent cleanup")
    }
}
