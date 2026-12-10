import XCTest
import AppKit
@testable import WinnelApp
import WinnelCore
import WinnelPlatform
import WinnelStorage

private enum BarrierTimeoutError: Error { case timedOut }

private actor Wave1KeyBarrier: VaultKeyProvider {
    private let bytes = Data(repeating: 0x42, count: 32)
    private var remainingSkips: Int? = nil
    private var blocked = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func arm(skipping: Int = 0) {
        remainingSkips = skipping
        blocked = false
    }
    func waitUntilBlocked(timeoutSeconds: TimeInterval = 5) async throws {
        if blocked { return }
        let entered = Task { await waitForEntry() }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !blocked && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        entered.cancel()
        if !blocked { throw BarrierTimeoutError.timedOut }
    }
    private func waitForEntry() async {
        if blocked { return }
        await withCheckedContinuation { enteredWaiter = $0 }
    }
    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
    func key(createIfMissing: Bool) async -> Data? {
        if let skips = remainingSkips {
            if skips > 0 {
                remainingSkips = skips - 1
                return bytes
            }
            remainingSkips = nil
            blocked = true
            enteredWaiter?.resume()
            enteredWaiter = nil
            await withCheckedContinuation { releaseWaiter = $0 }
        }
        return bytes
    }
}

private actor CountingWave1Keys: VaultKeyProvider {
    private let bytes = Data(repeating: 0x5A, count: 32)
    private var requests = 0
    func reset() { requests = 0 }
    func count() -> Int { requests }
    func key(createIfMissing: Bool) async -> Data? {
        requests += 1
        return bytes
    }
}

private actor PayloadReadHold {
    private var armed = false
    private var entered = false
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    func arm() { armed = true; entered = false }
    func intercept(_ id: UUID) async {
        guard armed else { return }
        armed = false
        entered = true
        await withCheckedContinuation { releaseWaiter = $0 }
    }
    func waitUntilEntered(timeoutSeconds: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !entered && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        if !entered { throw BarrierTimeoutError.timedOut }
    }
    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private final class ProbeProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let value: String
    var requestCount: Int { lock.withLock { count } }
    init(_ value: String) { self.value = value }
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        lock.withLock { count += 1 }
        item.setData(Data(value.utf8), forType: type)
    }
}

final class Wave1AppModelTests: XCTestCase, @unchecked Sendable {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("winnel-wave1-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    @MainActor private func tempBoard() -> NSPasteboard {
        let name = NSPasteboard.Name("org.madeordinary.winnel.wave1." + UUID().uuidString)
        let board = NSPasteboard(name: name)
        addTeardownBlock {
            let release = { NSPasteboard(name: name).releaseGlobally() }
            if Thread.isMainThread { release() } else { DispatchQueue.main.sync(execute: release) }
        }
        return board
    }

    private func textPayload(_ value: String) -> ClipPayload {
        ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(value.utf8))])
    }

    @MainActor func testCopyAndPinIdempotentRAMPromotionSupersededAndDismissedCancellation() async throws {
        let dir = try tempDir()
        let board = tempBoard()
        let barrier = Wave1KeyBarrier()
        let repo = try LibraryRepository(directory: dir, provider: barrier)
        _ = try await repo.load(now: Date())
        _ = try await repo.mutate { $0.settings.retention = .ramOnly }
        let snap1 = try await repo.ingest(textPayload("First RAM clip"), source: .init(), now: Date(), sessionIDs: [])
        let firstID = try XCTUnwrap(snap1.state.items.first?.id)
        let snap2 = try await repo.ingest(textPayload("Second RAM clip"), source: .init(), now: Date().addingTimeInterval(1), sessionIDs: [])
        let secondID = try XCTUnwrap(snap2.state.items.first(where: { $0.id != firstID })?.id)
        let snap3 = try await repo.ingest(textPayload("Third RAM clip"), source: .init(), now: Date().addingTimeInterval(2), sessionIDs: [])
        let thirdID = try XCTUnwrap(snap3.state.items.first(where: { $0.id != firstID && $0.id != secondID })?.id)

        let model = AppModel(fixtureMode: true, repository: repo, pasteboard: board)
        var feedbacks: [CopyFeedback] = []
        model.onFeedback = { feedbacks.append($0) }
        model.state = snap3.state

        // 1. Copy & Pin promotes RAM-only item to disk and writes clipboard.
        model.copyAndPinItem(firstID, dismissPalette: false)
        await model.waitForPendingMutations()
        XCTAssertTrue(model.state.items.first(where: { $0.id == firstID })?.isPinned == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(firstID.uuidString.lowercased() + ".sealed").path))
        XCTAssertEqual(board.string(forType: .string), "First RAM clip")
        XCTAssertEqual(feedbacks.count, 1)

        // 2. Copy & Pin on an already-pinned item is idempotent (never unpins).
        board.clearContents()
        board.setString("other clipboard", forType: .string)
        model.copyAndPinItem(firstID, dismissPalette: false)
        await model.waitForPendingMutations()
        XCTAssertTrue(model.state.items.first(where: { $0.id == firstID })?.isPinned == true)
        XCTAssertEqual(board.string(forType: .string), "First RAM clip")

        // 3. Newer copy supersedes clipboard ownership while Copy & Pin is blocked on commit key access:
        //    committed pin MUST be adopted into UI, while stale clipboard write and HUD are suppressed.
        feedbacks.removeAll()
        await barrier.arm(skipping: 0) // RAM item payload is in memory, so key() fires inside vault.commit!
        model.copyAndPinItem(secondID, dismissPalette: false)
        try await barrier.waitUntilBlocked()
        model.copyItem(firstID, dismissPalette: false)
        await barrier.release()
        await model.waitForPendingMutations()
        await model.waitForContentOperations()

        XCTAssertTrue(model.state.items.first(where: { $0.id == secondID })?.isPinned == true, "Committed pin must be adopted even when clipboard ownership was superseded")
        XCTAssertEqual(board.string(forType: .string), "First RAM clip", "Superseded Copy & Pin must never overwrite newer copy")
        XCTAssertEqual(feedbacks.count, 1, "Only the winning copy should emit Copied HUD")

        // 4. Palette dismissal (cancelPendingClipboardAction) with NO subsequent Winnel copy revokes write + HUD,
        //    while still adopting the committed pin into UI state.
        feedbacks.removeAll()
        board.clearContents()
        board.setString("user external clipboard", forType: .string)
        await barrier.arm(skipping: 0)
        model.copyAndPinItem(thirdID, dismissPalette: true)
        try await barrier.waitUntilBlocked()
        model.cancelPendingClipboardAction()
        await barrier.release()
        await model.waitForPendingMutations()

        XCTAssertTrue(model.state.items.first(where: { $0.id == thirdID })?.isPinned == true, "Committed pin must still be adopted after palette dismissal")
        XCTAssertEqual(board.string(forType: .string), "user external clipboard", "Dismissed Copy & Pin must never overwrite clipboard")
        XCTAssertTrue(feedbacks.isEmpty, "Dismissed Copy & Pin must not emit Copied HUD")
        await model.shutdown()
    }

    @MainActor func testCopyAndPinAndPinItemLifecycleSuspendDuringCommitAbortsBeforeRename() async throws {
        let dir = try tempDir()
        let board = tempBoard()
        board.clearContents()
        board.setString("untouched clipboard", forType: .string)
        let barrier = Wave1KeyBarrier()
        let itemID: UUID
        let beforeManifest: Data
        do {
            let repo = try LibraryRepository(directory: dir, provider: barrier)
            _ = try await repo.load(now: Date())
            let snap = try await repo.ingest(textPayload("Clip to pin"), source: .init(), now: Date(), sessionIDs: [])
            itemID = try XCTUnwrap(snap.state.items.first?.id)
            beforeManifest = try Data(contentsOf: dir.appendingPathComponent("manifest.sealed"))

            let model = AppModel(fixtureMode: true, repository: repo, pasteboard: board)
            var feedbacks: [CopyFeedback] = []
            model.onFeedback = { feedbacks.append($0) }
            model.state = snap.state

            // Skip the first key() call (inside payloadUnlocked) so the barrier suspends INSIDE vault.commit!
            await barrier.arm(skipping: 1)
            model.copyAndPinItem(itemID, dismissPalette: false)
            try await barrier.waitUntilBlocked()
            model.handleLifecycleSuspension(screenLocked: true)
            await barrier.release()
            await model.waitForPendingMutations()

            XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("manifest.sealed")), beforeManifest, "Suspended Copy & Pin must leave manifest.sealed untouched")
            XCTAssertEqual(board.string(forType: .string), "untouched clipboard")
            XCTAssertTrue(feedbacks.isEmpty)
            await model.shutdown()
        }
        // Reopen a fresh repository on disk to confirm isPinned remained false persistently.
        do {
            let freshRepo = try LibraryRepository(directory: dir, provider: barrier)
            let loaded = try await freshRepo.load(now: Date())
            let reopenedItem = try XCTUnwrap(loaded.state.items.first(where: { $0.id == itemID }))
            XCTAssertFalse(reopenedItem.isPinned)
        }

        // Also verify ALL RAM-to-disk promotion paths (pinItem, togglePin, createStack, addItems,
        // and updateSettings .ramOnly -> .oneDay) abort cleanly on lock without persisting RAM clips.
        enum RAMPromotionPath: String, CaseIterable {
            case pinItem, togglePin, createStack, addItems, switchRetention
        }
        for path in RAMPromotionPath.allCases {
            let ramDir = try tempDir()
            let ramBarrier = Wave1KeyBarrier()
            let ramID: UUID
            let existingStackID: UUID?
            let beforeRamManifest: Data
            do {
                let ramRepo = try LibraryRepository(directory: ramDir, provider: ramBarrier)
                _ = try await ramRepo.load(now: Date())
                if path == .addItems {
                    let withStack = try await ramRepo.mutate { state in
                        state.settings.retention = .ramOnly
                        _ = try state.createStack(name: "Existing", itemIDs: [])
                    }
                    existingStackID = withStack.state.stacks.first?.id
                } else {
                    _ = try await ramRepo.mutate { $0.settings.retention = .ramOnly }
                    existingStackID = nil
                }
                let ramModel = AppModel(fixtureMode: true, repository: ramRepo, pasteboard: board)
                // Seed lastCommittedSettings through AppModel's real settings commit path.
                ramModel.updateSettings { $0.retention = .ramOnly }
                await ramModel.waitForSettingsWrite()
                let ramSnap = try await ramRepo.ingest(textPayload("RAM-only secret clip"), source: .init(), now: Date(), sessionIDs: [])
                ramID = try XCTUnwrap(ramSnap.state.items.first?.id)
                _ = try await ramRepo.mutate { try $0.updateAnnotations(ramID, note: "RAM secret note", tags: ["secret"]) }
                let annotatedRamState = try await ramRepo.mutate { _ in }.state
                beforeRamManifest = try Data(contentsOf: ramDir.appendingPathComponent("manifest.sealed"))
                ramModel.state = annotatedRamState

                await ramBarrier.arm(skipping: 0) // RAM item has no disk read; key() fires inside vault.commit
                switch path {
                case .pinItem:
                    ramModel.pinItem(ramID)
                case .togglePin:
                    ramModel.togglePin(ramID)
                case .createStack:
                    ramModel.selectedIDs = [ramID]
                    ramModel.selectionOrder = [ramID]
                    ramModel.createStack(name: "Should Not Commit")
                case .addItems:
                    ramModel.addItems([ramID], toStack: try XCTUnwrap(existingStackID))
                case .switchRetention:
                    ramModel.updateSettings { $0.retention = .oneDay }
                }
                try await ramBarrier.waitUntilBlocked()
                ramModel.handleLifecycleSuspension(screenLocked: true)
                await ramBarrier.release()
                await ramModel.waitForPendingMutations()
                await ramModel.waitForSettingsWrite()

                XCTAssertFalse(ramModel.state.items.first(where: { $0.id == ramID })?.isPinned == true, path.rawValue)
                if path == .switchRetention {
                    XCTAssertEqual(ramModel.state.settings.retention, .ramOnly, "Suspended RAM->persistent switch must roll back")
                }
                XCTAssertEqual(try Data(contentsOf: ramDir.appendingPathComponent("manifest.sealed")), beforeRamManifest, path.rawValue)
                XCTAssertFalse(FileManager.default.fileExists(atPath: ramDir.appendingPathComponent(ramID.uuidString.lowercased() + ".sealed").path), "Locked \(path.rawValue) must never persist a RAM-only payload to disk")
                await ramModel.shutdown()
            }
            let reopenedRam = try LibraryRepository(directory: ramDir, provider: ramBarrier)
            let loadedRam = try await reopenedRam.load(now: Date())
            XCTAssertTrue(loadedRam.state.items.isEmpty, "Unsaved RAM-only item must not appear on disk after suspended \(path.rawValue)")
            XCTAssertEqual(loadedRam.state.settings.retention, .ramOnly, path.rawValue)
        }

        // Conversely, quitting while a CONFIRMED switch to RAM-only (history reduction) awaits the key
        // must let that reduction commit before shutdown maintenance so recent clips are not resurrected,
        // AND subsequent queued `.oneDay` / `.sevenDays` edits must NOT bypass shutdown revocation!
        let reduceDir = try tempDir()
        let reduceBarrier = Wave1KeyBarrier()
        do {
            let reduceRepo = try LibraryRepository(directory: reduceDir, provider: reduceBarrier)
            _ = try await reduceRepo.load(now: Date())
            let persistedRecent = try await reduceRepo.ingest(textPayload("Must be removed on RAM-only switch"), source: .init(), now: Date(), sessionIDs: [])
            XCTAssertEqual(persistedRecent.state.items.count, 1)

            let reduceModel = AppModel(fixtureMode: true, repository: reduceRepo, pasteboard: board)
            reduceModel.updateSettings { $0.retention = .oneDay }
            await reduceModel.waitForSettingsWrite()
            reduceModel.state = persistedRecent.state

            await reduceBarrier.arm(skipping: 0)
            reduceModel.updateSettings { $0.retention = .ramOnly }
            try await reduceBarrier.waitUntilBlocked()
            // Queue `.oneDay` then `.sevenDays` behind the blocked `.ramOnly` write; `.sevenDays` sees
            // `.oneDay` in UI and lastCommittedSettings, so only authoritative FIFO commit classification
            // catches that it promotes from the newly committed `.ramOnly` state!
            reduceModel.updateSettings { $0.retention = .oneDay }
            reduceModel.updateSettings { $0.retention = .sevenDays }
            let shutdownTask = Task { await reduceModel.shutdown() }
            let shutdownDeadline = Date().addingTimeInterval(5)
            while !reduceModel.isShuttingDown && Date() < shutdownDeadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(reduceModel.isShuttingDown)
            await reduceBarrier.release()
            await shutdownTask.value
        }
        let reopenedReduced = try LibraryRepository(directory: reduceDir, provider: reduceBarrier)
        let loadedReduced = try await reopenedReduced.load(now: Date())
        XCTAssertEqual(loadedReduced.state.settings.retention, .ramOnly, "Confirmed switch to RAM-only must finish before shutdown and reject queued RAM->persistent promotions")
        XCTAssertTrue(loadedReduced.state.items.isEmpty, "Quitting during confirmed switch to RAM-only must not resurrect recent clips")

        // Confirmed snippet delete awaiting the vault key must also finish during shutdown instead of leaving deleted content on disk.
        let deleteDir = try tempDir()
        let deleteBarrier = Wave1KeyBarrier()
        let sensitiveSnippetID = UUID()
        do {
            let deleteRepo = try LibraryRepository(directory: deleteDir, provider: deleteBarrier)
            _ = try await deleteRepo.load(now: Date())
            let seeded = try await deleteRepo.mutate { state in
                _ = try state.createSnippet(id: sensitiveSnippetID, title: "Sensitive", body: "Remove on quit", now: Date())
            }
            let snippetUpdatedAt = try XCTUnwrap(seeded.state.effectiveSnippets.first?.updatedAt)
            let deleteModel = AppModel(fixtureMode: true, repository: deleteRepo, pasteboard: board)
            deleteModel.state = seeded.state

            await deleteBarrier.arm(skipping: 0)
            deleteModel.deleteSnippet(sensitiveSnippetID, expectedUpdatedAt: snippetUpdatedAt)
            try await deleteBarrier.waitUntilBlocked()
            let shutdownTask = Task { await deleteModel.shutdown() }
            let shutdownDeadline = Date().addingTimeInterval(5)
            while !deleteModel.isShuttingDown && Date() < shutdownDeadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(deleteModel.isShuttingDown)
            await deleteBarrier.release()
            await shutdownTask.value
        }
        let reopenedDelete = try LibraryRepository(directory: deleteDir, provider: deleteBarrier)
        let loadedDelete = try await reopenedDelete.load(now: Date())
        XCTAssertTrue(loadedDelete.state.effectiveSnippets.isEmpty, "Confirmed snippet delete must complete before shutdown")
    }

    @MainActor func testCopyAndPinPostRenameGCWarningAdoptsPinWithoutFalseCopiedHUD() async throws {
        let board = tempBoard()
        board.clearContents()
        board.setString("before gc warning", forType: .string)
        let injector: @Sendable (VaultCommitStage) throws -> Void = { stage in
            if stage == .afterManifestRename { throw VaultError.garbageCollectionFailed }
        }
        let fixedKeys = Wave1KeyBarrier()
        let dir = try tempDir()
        do {
            let setupRepo = try LibraryRepository(directory: dir, provider: fixedKeys)
            _ = try await setupRepo.load(now: Date())
            _ = try await setupRepo.ingest(textPayload("GC pin clip"), source: .init(), now: Date(), sessionIDs: [])
        }
        let repoWithInjector = try LibraryRepository(directory: dir, provider: fixedKeys, vaultFailureInjector: injector)
        let loaded = try await repoWithInjector.load(now: Date())
        let targetID = try XCTUnwrap(loaded.state.items.first?.id)

        let model = AppModel(fixtureMode: true, repository: repoWithInjector, pasteboard: board)
        var feedbacks: [CopyFeedback] = []
        model.onFeedback = { feedbacks.append($0) }
        model.state = loaded.state

        model.copyAndPinItem(targetID, dismissPalette: false)
        await model.waitForPendingMutations()

        XCTAssertTrue(model.state.items.first(where: { $0.id == targetID })?.isPinned == true, "Committed pin must be adopted after post-rename GC warning")
        XCTAssertEqual(model.recoveryKind, .cleanupFailed)
        XCTAssertTrue(feedbacks.isEmpty, "Post-rename GC warning must not emit a misleading Copied HUD")
        await model.shutdown()
    }

    @MainActor func testSnippetClipboardPrivacyZeroReadsPredecessorHoldRaceAndStaleVersionChecks() async throws {
        let dir = try tempDir()
        let board = tempBoard()
        let hold = PayloadReadHold()
        let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys(), beforePayloadRead: { id in
            await hold.intercept(id)
        })
        _ = try await repo.load(now: Date())

        var permission: ClipboardAccessStatus = .denied
        var currentApp: (bundleIdentifier: String?, name: String?) = ("com.example.notes", "Notes")
        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: board,
            monitorPermissionStatus: { permission },
            monitorFrontmostApplicationProvider: { currentApp }
        )
        let now = Date(timeIntervalSince1970: 1_765_320_600)
        let plainSnippetID = UUID()
        let literalOnlySnippetID = UUID()
        let clipSnippetID = UUID()
        let holdClipSnap = try await repo.ingest(textPayload("Held clip payload"), source: .init(), now: now, sessionIDs: [])
        let holdClipID = try XCTUnwrap(holdClipSnap.state.items.first?.id)
        let seeded = try await repo.mutate { state in
            state.settings.excludedBundleIdentifiers = ["com.example.secretvault"]
            _ = try state.createSnippet(id: plainSnippetID, title: "No Clip", body: "Date {{date}}", now: now)
            _ = try state.createSnippet(id: literalOnlySnippetID, title: "Literal Only", body: "Literal {{{clipboard}", now: now)
            _ = try state.createSnippet(id: clipSnippetID, title: "With Clip", body: "Quote: {{clipboard}}", now: now)
        }
        model.state = seeded.state

        // 1. Snippet WITHOUT {{clipboard}} AND literal-only malformed brace snippet make ZERO provider reads.
        for snippetID in [plainSnippetID, literalOnlySnippetID] {
            let provider = ProbeProvider("sensitive provider text")
            let item = NSPasteboardItem()
            XCTAssertTrue(item.setDataProvider(provider, forTypes: [.string]))
            board.clearContents()
            XCTAssertTrue(board.writeObjects([item]))

            model.copySnippet(snippetID, now: now, dismissPalette: false)
            await model.waitForContentOperations()
            XCTAssertEqual(provider.requestCount, 0)
            XCTAssertNotNil(board.data(forType: PasteboardService.ownMarker))
            withExtendedLifetime(provider) {}
        }

        // 2. Snippet WITH {{clipboard}} while capture is off + exclusions active -> refused with ZERO provider reads.
        let provider2 = ProbeProvider("unverified text")
        let item2 = NSPasteboardItem()
        XCTAssertTrue(item2.setDataProvider(provider2, forTypes: [.string]))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([item2]))
        permission = .allowed
        model.copySnippet(clipSnippetID, now: now, dismissPalette: false)
        await model.waitForContentOperations()
        XCTAssertEqual(provider2.requestCount, 0, "Unverified clipboard with exclusions active must decline before calling provider")
        XCTAssertTrue(model.status.contains("{{clipboard}}"))

        // 3. Enable capture, settle a non-excluded copy, switch frontmost to Winnel -> {{clipboard}} succeeds!
        model.monitor.exclusions = ["com.example.secretvault"]
        model.monitor.enable()
        currentApp = ("com.example.notes", "Notes")
        board.clearContents()
        board.setString("Verified user clip", forType: .string)
        model.monitor.poll()
        model.monitor.poll()
        await model.monitor.waitForPendingRead()

        currentApp = ("org.madeordinary.winnel", "Winnel")
        model.copySnippet(clipSnippetID, now: now, dismissPalette: false)
        await model.waitForContentOperations()
        XCTAssertEqual(board.string(forType: .string), "Quote: Verified user clip")
        XCTAssertNotNil(board.data(forType: PasteboardService.ownMarker))

        // 4. Predecessor clipboard op held: user invokes copySnippet, then an external copy changes the board
        //    BEFORE the predecessor finishes -> snippet MUST NOT consume or overwrite the newer external copy!
        let noExclusions = try await repo.mutate { $0.settings.excludedBundleIdentifiers = [] }
        model.state = noExclusions.state
        board.clearContents()
        board.setString("Clipboard at invocation", forType: .string)
        await hold.arm()
        model.copyItem(holdClipID, dismissPalette: false)
        try await hold.waitUntilEntered()
        // Queue copySnippet behind the held predecessor (captures invocation changeCount synchronously).
        model.copySnippet(clipSnippetID, now: now, dismissPalette: false)
        // External copy arrives while predecessor is still held.
        board.clearContents()
        board.setString("Newer external copy", forType: .string)
        await hold.release()
        await model.waitForContentOperations()
        XCTAssertEqual(board.string(forType: .string), "Newer external copy", "External copy arriving during predecessor wait must neither be consumed nor overwritten")

        // 5. Stale snippet delete with mismatched expectedUpdatedAt is refused cleanly.
        let beforeUpdate = try XCTUnwrap(model.state.effectiveSnippets.first(where: { $0.id == clipSnippetID }))
        model.updateSnippet(id: clipSnippetID, title: "Updated Clip", body: "Plain now", expectedUpdatedAt: beforeUpdate.updatedAt)
        await model.waitForPendingMutations()
        model.deleteSnippet(clipSnippetID, expectedUpdatedAt: beforeUpdate.updatedAt)
        await model.waitForPendingMutations()
        XCTAssertEqual(model.state.effectiveSnippets.first(where: { $0.id == clipSnippetID })?.title, "Updated Clip", "Stale deletion confirmation must not delete a newly edited snippet")

        // 6. Stale displayed SavedSnippet snapshot — via direct call, Palette Return, AND Palette ⌘1 —
        //    is refused before reading {{clipboard}} AND revokes earlier pending clipboard & Queue Next writes.
        let staleLiteralSnippet = try XCTUnwrap(model.state.effectiveSnippets.first(where: { $0.id == plainSnippetID }))
        let otherDisplayedSnippet = try XCTUnwrap(model.state.effectiveSnippets.first(where: { $0.id == literalOnlySnippetID }))
        model.libraryScope = .snippets
        model.selectedSnippetID = staleLiteralSnippet.id
        model.recordDisplayedPaletteSnippets([staleLiteralSnippet, otherDisplayedSnippet], selectedID: staleLiteralSnippet.id)

        let mutatedWithClipboard = try await repo.mutate { state in
            _ = try state.updateSnippet(plainSnippetID, title: "Now Clips", body: "Leak: {{clipboard}}", now: now.addingTimeInterval(20), expectedUpdatedAt: staleLiteralSnippet.updatedAt)
        }
        model.state = mutatedWithClipboard.state
        permission = .allowed

        // 6a. Direct stale snippet revokes BOTH an earlier held clip copy AND a queued Queue Next dispatch.
        board.clearContents()
        board.setString("external-before-stale", forType: .string)
        await hold.arm()
        model.copyItem(holdClipID, dismissPalette: false)
        try await hold.waitUntilEntered()
        model.copySnippet(staleLiteralSnippet, now: now, dismissPalette: false)
        await hold.release()
        await model.waitForContentOperations()
        XCTAssertEqual(board.string(forType: .string), "external-before-stale", "Rejecting a stale snippet must revoke any earlier pending clipboard copy")

        let holdItemMeta = try XCTUnwrap(model.state.items.first(where: { $0.id == holdClipID }))
        model.queue = PasteQueue(entries: [.init(item: holdItemMeta, payload: textPayload("Queue should not run"))], mode: .copy, now: Date())
        board.clearContents()
        board.setString("external-before-queue", forType: .string)
        model.nextInQueue()
        model.copySnippet(staleLiteralSnippet, now: now, dismissPalette: false)
        await model.waitForContentOperations()
        XCTAssertEqual(model.queue?.position, 0, "Rejecting a stale snippet must claim clipboard ownership and stop pending Queue Next from advancing")
        XCTAssertEqual(board.string(forType: .string), "external-before-queue", "Pending Queue Next must not overwrite clipboard after stale snippet rejection")
        // Stale Copy & Pin and stale Copy Transformed both claim ownership and revoke a pending Queue Next dispatch.
        model.nextInQueue()
        model.copyAndPinItem(UUID(), dismissPalette: false)
        await model.waitForContentOperations()
        XCTAssertEqual(model.queue?.position, 0, "Stale Copy & Pin must claim clipboard ownership and stop pending Queue Next from advancing")
        XCTAssertEqual(board.string(forType: .string), "external-before-queue")
        model.nextInQueue()
        model.copyItem(UUID(), transform: .uppercase, dismissPalette: false)
        await model.waitForContentOperations()
        XCTAssertEqual(model.queue?.position, 0, "Stale Copy Transformed must claim clipboard ownership and stop pending Queue Next from advancing")
        XCTAssertEqual(board.string(forType: .string), "external-before-queue")
        // Empty selection Return and out-of-range ⌘1–9 in clip scope also revoke a pending Queue Next dispatch.
        model.libraryScope = .recent
        model.selectedIDs = []
        model.nextInQueue()
        model.copySelected()
        await model.waitForContentOperations()
        XCTAssertEqual(model.queue?.position, 0, "Empty-selection copySelected must revoke pending Queue Next")
        model.nextInQueue()
        model.quickInvokeVisibleItem(at: 99)
        await model.waitForContentOperations()
        XCTAssertEqual(model.queue?.position, 0, "Out-of-range quickInvokeVisibleItem must revoke pending Queue Next")
        model.libraryScope = .snippets
        model.cancelQueue()

        // 6b. Palette Return and ⌘1 both bind to displayedPaletteSnippets and refuse the newly edited version with 0 provider reads.
        let staleProvider = ProbeProvider("must not be read via stale keyboard shortcut")
        let staleItem = NSPasteboardItem()
        XCTAssertTrue(staleItem.setDataProvider(staleProvider, forTypes: [.string]))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([staleItem]))
        model.invokePrimaryPaletteAction()
        await model.waitForContentOperations()
        model.quickInvokeVisibleItem(at: 0)
        await model.waitForContentOperations()
        XCTAssertEqual(staleProvider.requestCount, 0, "Stale Palette Return and ⌘1 must be refused before reading clipboard")
        XCTAssertNil(board.data(forType: PasteboardService.ownMarker))

        // 6c. If the highlighted snippet disappears and live selection shifts to a surviving {{clipboard}}
        //     snippet BEFORE SwiftUI redraws, Return MUST reject the mismatched selection with 0 provider reads.
        let liveWithClip = try XCTUnwrap(model.state.effectiveSnippets.first(where: { $0.id == plainSnippetID }))
        let liveOther = try XCTUnwrap(model.state.effectiveSnippets.first(where: { $0.id == literalOnlySnippetID }))
        model.selectedSnippetID = liveOther.id
        model.recordDisplayedPaletteSnippets([liveOther, liveWithClip], selectedID: liveOther.id)
        // Simulate apply() shifting live selection to `liveWithClip` before redraw while displayed still highlights `liveOther`.
        model.selectedSnippetID = liveWithClip.id
        let shiftProvider = ProbeProvider("must not be read on shifted selection")
        let shiftItem = NSPasteboardItem()
        XCTAssertTrue(shiftItem.setDataProvider(shiftProvider, forTypes: [.string]))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([shiftItem]))
        model.invokePrimaryPaletteAction()
        await model.waitForContentOperations()
        XCTAssertEqual(shiftProvider.requestCount, 0, "Return must refuse when live selectedSnippetID disagrees with displayedPaletteSelectedSnippetID")
        XCTAssertNil(board.data(forType: PasteboardService.ownMarker))

        // 6d. Reordering in live state before SwiftUI redraws still binds ⌘1 to the displayed slot 0 snippet, not the reordered one.
        let currentOther = try XCTUnwrap(model.state.effectiveSnippets.first(where: { $0.id == literalOnlySnippetID }))
        let currentClip = try XCTUnwrap(model.state.effectiveSnippets.first(where: { $0.id == clipSnippetID }))
        model.recordDisplayedPaletteSnippets([currentOther, currentClip], selectedID: currentOther.id)
        let reordered = try await repo.mutate { state in
            _ = try state.updateSnippet(clipSnippetID, title: "Newest Reordered", body: "Should not run on Cmd+1", now: now.addingTimeInterval(60), expectedUpdatedAt: currentClip.updatedAt)
        }
        model.state = reordered.state
        XCTAssertEqual(model.visibleSnippets.first?.id, clipSnippetID, "Live visibleSnippets moved clipSnippetID to index 0")
        model.quickInvokeVisibleItem(at: 0)
        await model.waitForContentOperations()
        XCTAssertEqual(board.string(forType: .string), currentOther.body, "⌘1 must copy the displayed slot 0 snippet, not the unrendered reordered row")
        model.libraryScope = .recent

        // 7. Library snippet selection change, search filtering, leaving Snippets, and closing Library window revoke an in-flight copy.
        let snippetA = try XCTUnwrap(model.state.effectiveSnippets.first(where: { $0.id == literalOnlySnippetID }))
        let snippetB = try XCTUnwrap(model.state.effectiveSnippets.first(where: { $0.id == clipSnippetID }))
        model.libraryViewingSnippets = true
        for revocation in ["selectOther", "filterOut", "leaveScope", "closeWindow"] {
            model.librarySearchQuery = ""
            model.libraryViewingSnippets = true
            model.librarySelectedSnippetID = snippetA.id
            board.clearContents()
            board.setString("external-\(revocation)", forType: .string)
            await hold.arm()
            model.copyItem(holdClipID, dismissPalette: false)
            try await hold.waitUntilEntered()
            model.copySnippet(snippetA, now: now, dismissPalette: false)
            switch revocation {
            case "selectOther":
                model.librarySelectedSnippetID = snippetB.id
            case "filterOut":
                model.librarySearchQuery = "no-such-snippet-title"
                XCTAssertNil(model.librarySelectedSnippetID)
            case "leaveScope":
                model.libraryViewingSnippets = false
                XCTAssertNil(model.librarySelectedSnippetID)
            default:
                model.handleLibraryWindowClosed()
                XCTAssertNil(model.librarySelectedSnippetID)
                XCTAssertFalse(model.libraryViewingSnippets)
            }
            await hold.release()
            await model.waitForContentOperations()
            XCTAssertEqual(board.string(forType: .string), "external-\(revocation)", "Library \(revocation) must revoke pending snippet copy")
        }
        model.librarySearchQuery = ""

        // 8. Denied clipboard permission declines before provider read.
        permission = .denied
        let clipSnippet2ID = UUID()
        let withSecond = try await repo.mutate { _ = try $0.createSnippet(id: clipSnippet2ID, title: "Clip2", body: "Hi {{clipboard}}", now: now) }
        model.state = withSecond.state
        let provider3 = ProbeProvider("denied text")
        let item3 = NSPasteboardItem()
        XCTAssertTrue(item3.setDataProvider(provider3, forTypes: [.string]))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([item3]))
        model.copySnippet(clipSnippet2ID, now: now, dismissPalette: false)
        await model.waitForContentOperations()
        XCTAssertEqual(provider3.requestCount, 0)
        XCTAssertNil(model.recoveryMessage)

        withExtendedLifetime((provider2, staleProvider, shiftProvider, provider3)) {}
        await model.shutdown()
    }

    @MainActor func testExactTagSearchTransformIsolationSnippetsSearchNoDecryptAndLifecycleEditorGeneration() async throws {
        let dir = try tempDir()
        let board = tempBoard()
        board.clearContents()
        board.setString("initial board", forType: .string)

        let keys = CountingWave1Keys()
        let repo = try LibraryRepository(directory: dir, provider: keys)
        _ = try await repo.load(now: Date())

        // Long >16 KiB item whose payload tail contains `#work` and `tail` but has NO `work` tag.
        let longBody = String(repeating: "x", count: 18_000) + " #work tail"
        let s1 = try await repo.ingest(textPayload(longBody), source: .init(), now: Date(), sessionIDs: [])
        let untaggedLongID = try XCTUnwrap(s1.state.items.first?.id)

        // Short item actually tagged `work`.
        let s2 = try await repo.ingest(textPayload("not valid json"), source: .init(), now: Date().addingTimeInterval(1), sessionIDs: [])
        let taggedID = try XCTUnwrap(s2.state.items.first(where: { $0.id != untaggedLongID })?.id)
        let annotated = try await repo.mutate { try $0.updateAnnotations(taggedID, note: "tagged item", tags: ["work"]) }

        // Exact #work query MUST NOT match the untagged >16 KiB payload and makes zero key/decrypt calls.
        await keys.reset()
        let tagMatches = try await repo.search("#work")
        let keysForTagSearch = await keys.count()
        XCTAssertEqual(tagMatches.map(\.id), [taggedID])
        XCTAssertEqual(keysForTagSearch, 0, "Exact #tag search must not decrypt >16 KiB payloads")
        let textMatches = try await repo.search("tail")
        let keysForFullTextSearch = await keys.count()
        XCTAssertEqual(textMatches.map(\.id), [untaggedLongID])
        XCTAssertGreaterThan(keysForFullTextSearch, 0, "Positive control: full-text search for 'tail' decrypts the >16 KiB payload")

        let model = AppModel(fixtureMode: true, repository: repo, pasteboard: board)
        model.state = annotated.state
        var feedbacks: [CopyFeedback] = []
        model.onFeedback = { feedbacks.append($0) }

        // Transform failure stays local: clipboard untouched, no recovery triggered.
        model.copyItem(taggedID, transform: .prettyJSON, dismissPalette: false)
        await model.waitForContentOperations()
        XCTAssertEqual(board.string(forType: .string), "initial board")
        XCTAssertNil(model.recoveryMessage)
        XCTAssertTrue(feedbacks.isEmpty)
        XCTAssertTrue(model.status.contains("JSON"))

        // Idempotent pinItem never unpins on repeated clicks, and missing/expired item reports error instead of success.
        model.pinItem(taggedID)
        model.pinItem(taggedID)
        await model.waitForPendingMutations()
        XCTAssertTrue(model.state.items.first(where: { $0.id == taggedID })?.isPinned == true)
        model.pinItem(UUID())
        await model.waitForPendingMutations()
        XCTAssertNotEqual(model.status, "Item pinned.")
        XCTAssertTrue(model.status.contains("expired") || model.status.contains("deleted"))

        // Searching `"tail"` while in Snippets scope must make ZERO key/decrypt calls in both Palette and Library.
        let withSnippet = try await repo.mutate { _ = try $0.createSnippet(title: "Greet", body: "Hello from snippet", now: Date()) }
        model.state = withSnippet.state
        model.libraryScope = .snippets
        model.libraryViewingSnippets = true
        await keys.reset()
        model.searchQuery = "tail"
        model.librarySearchQuery = "tail"
        try await Task.sleep(for: .milliseconds(80))
        let keysDuringSnippetSearch = await keys.count()
        XCTAssertEqual(keysDuringSnippetSearch, 0, "Searching Snippets must not trigger clip payload decryption")

        // Positive control: leaving Snippets with `"tail"` active triggers clip payload decryption and finds untaggedLongID.
        model.libraryScope = .all
        model.libraryViewingSnippets = false
        let deadline = Date().addingTimeInterval(5)
        while (model.visibleItems.map(\.id) != [untaggedLongID] || model.librarySearchMatchIDs != [untaggedLongID]) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let keysAfterLeavingSnippets = await keys.count()
        XCTAssertEqual(model.visibleItems.map(\.id), [untaggedLongID])
        XCTAssertEqual(model.librarySearchMatchIDs, [untaggedLongID])
        XCTAssertGreaterThan(keysAfterLeavingSnippets, 0, "Positive control: switching back to clips decrypts the >16 KiB payload for 'tail'")

        model.libraryScope = .snippets
        model.searchQuery = "Greet"
        XCTAssertEqual(model.selectedSnippet?.title, "Greet")
        let greetID = try XCTUnwrap(model.selectedSnippetID)
        // Creating a snippet that does not match the active Palette search preserves the visible selection.
        model.createSnippet(title: "Unrelated", body: "Not matching filter")
        await model.waitForPendingMutations()
        XCTAssertEqual(model.selectedSnippetID, greetID, "Creating a filtered-out snippet must preserve the visible Palette selection")
        model.recordDisplayedPaletteSnippets(model.visibleSnippets, selectedID: model.selectedSnippetID)
        model.invokePrimaryPaletteAction()
        await model.waitForContentOperations()
        XCTAssertEqual(board.string(forType: .string), "Hello from snippet")

        // Clearing recent history must NOT bump lifecycle editorInvalidationGeneration (preserves open snippet drafts),
        // while lifecycle invalidation bumps both editorInvalidationGeneration and displayedPaletteSnippetsRevision.
        let genBeforeClear = model.editorInvalidationGeneration
        let revBeforeSuspend = model.displayedPaletteSnippetsRevision
        model.clearRecent()
        XCTAssertEqual(model.editorInvalidationGeneration, genBeforeClear)
        model.handleLifecycleSuspension(screenLocked: true)
        XCTAssertGreaterThan(model.editorInvalidationGeneration, genBeforeClear)
        XCTAssertGreaterThan(model.displayedPaletteSnippetsRevision, revBeforeSuspend, "Invalidating displayedPaletteSnippets must bump revision so PaletteView re-syncs after recovery")

        // Unreadable recovery replaces the snippets grid with RecoveryView, so PaletteView's sync
        // MUST record an empty snapshot even while retained state still holds snippets.
        model.simulateFailure(VaultError.keyUnavailable)
        let recoverySync = PaletteView.displayedSnippetsSync(for: model)
        XCTAssertFalse(recoverySync.isSnippets)
        XCTAssertTrue(recoverySync.snippets.isEmpty)
        XCTAssertNil(recoverySync.selectedID)
        model.recordDisplayedPaletteSnippets(recoverySync.snippets, selectedID: recoverySync.selectedID)
        board.clearContents()
        board.setString("untouched-during-recovery", forType: .string)
        model.quickInvokeVisibleItem(at: 0)
        await model.waitForContentOperations()
        XCTAssertEqual(board.string(forType: .string), "untouched-during-recovery")

        await model.shutdown()
    }
}
