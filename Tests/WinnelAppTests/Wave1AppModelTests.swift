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

    @MainActor private func makeModel() async throws -> (AppModel, LibraryRepository, NSPasteboard) {
        let dir = try tempDir()
        let board = tempBoard()
        let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
        let snapshot = try await repo.load(now: Date())
        let model = AppModel(fixtureMode: true, repository: repo, pasteboard: board)
        model.state = snapshot.state
        return (model, repo, board)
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
        let holdClipSnap = try await repo.ingest(textPayload("Held clip payload"), source: .init(), now: Date(), sessionIDs: [])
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

    @MainActor func testPhase2DSnippetFoldersAndInteractivePromptArguments() async throws {
        let (model, _, board) = try await makeModel()
        model.createSnippet(title: "Greeting", body: "Hi {{prompt:Name}}, welcome to {{prompt:Project}}!", folder: "Support")
        model.createSnippet(title: "Release Note", body: "Shipped on {{date}}", folder: "Work")
        await model.waitForPendingMutations()

        XCTAssertEqual(model.availableSnippetFolders, ["Support", "Work"])
        model.libraryScope = .snippets
        model.snippetFolderFilter = "Support"
        XCTAssertEqual(model.visibleSnippets.map(\.title), ["Greeting"])
        let greeting = try XCTUnwrap(model.visibleSnippets.first)

        // Invoking a snippet with unfilled {{prompt:...}} opens pendingSnippetPrompt WITHOUT touching clipboard.
        board.clearContents()
        board.setString("original-clipboard", forType: .string)
        let beforeCount = board.changeCount
        model.copySnippet(greeting, surface: .palette)
        await model.waitForContentOperations()
        XCTAssertEqual(model.pendingSnippetPrompt?.snippet.id, greeting.id)
        XCTAssertEqual(model.pendingSnippetPrompt?.promptNames, ["Name", "Project"])
        XCTAssertEqual(board.changeCount, beforeCount)

        // Supplying prompt values via model-owned submitSnippetPrompt enforces single-consumer request ID ownership.
        let promptRequestID = try XCTUnwrap(model.pendingSnippetPrompt?.id)
        XCTAssertFalse(model.submitSnippetPrompt(requestID: UUID(), values: ["Name": "Wrong", "Project": "Wrong"]), "Stale or mismatched prompt request ID must be rejected")
        model.cancelSnippetPrompt(requestID: UUID())
        XCTAssertNotNil(model.pendingSnippetPrompt, "Cancelling a mismatched request ID must not clear the live prompt")
        XCTAssertTrue(model.submitSnippetPrompt(requestID: promptRequestID, values: ["Name": "Ada {{date}}", "Project": "Winnel"]))
        await model.waitForContentOperations()
        XCTAssertNil(model.pendingSnippetPrompt)
        XCTAssertEqual(board.string(forType: .string), "Hi Ada {{date}}, welcome to Winnel!")

        // Updating folder persists cleanly.
        model.updateSnippet(id: greeting.id, title: greeting.title, body: greeting.body, folder: "Work", updateFolder: true, expectedUpdatedAt: greeting.updatedAt)
        await model.waitForPendingMutations()
        XCTAssertEqual(model.availableSnippetFolders, ["Work"])
        XCTAssertNil(model.snippetFolderFilter, "Stale folder filter clears automatically when empty")

        await model.shutdown()
    }

    @MainActor func testPhase2DPlainTextByDefaultAndShiftReturnInversion() async throws {
        let (model, repo, board) = try await makeModel()
        let rtf = Data("{\\rtf1\\ansi Styled hello}".utf8)
        let richPayload = ClipPayload(representations: [
            .init(type: "public.rtf", data: rtf),
            .init(type: "public.utf8-plain-text", data: Data("Styled hello".utf8)),
        ])
        let s1 = try await repo.ingest(richPayload, source: .init(name: "TextEdit"), now: Date(), sessionIDs: [])
        let richID = try XCTUnwrap(s1.state.items.first?.id)

        // Tiny valid 1x1 PNG so image clips are verified NOT to lose their image data under plainTextByDefault.
        let img = NSImage(size: NSSize(width: 2, height: 2))
        img.lockFocus(); NSColor.red.setFill(); NSRect(x: 0, y: 0, width: 2, height: 2).fill(); img.unlockFocus()
        let tiff = try XCTUnwrap(img.tiffRepresentation)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let imagePayload = ClipPayload(representations: [.init(type: "public.png", data: png)])
        let s2 = try await repo.ingest(imagePayload, source: .init(name: "Preview"), now: Date().addingTimeInterval(1), sessionIDs: [])
        let imageID = try XCTUnwrap(s2.state.items.first(where: { $0.kind == .image })?.id)
        model.state = s2.state

        model.updateSettings { $0.plainTextByDefault = true }
        await model.waitForSettingsWrite()
        XCTAssertTrue(model.effectivePlainTextByDefault)

        // Default copy on rich text emits plain text ONLY (strips RTF).
        model.selectedIDs = [richID]; model.selectionOrder = [richID]
        model.copySelected()
        await model.waitForContentOperations()
        XCTAssertEqual(board.string(forType: .string), "Styled hello")
        XCTAssertNil(board.data(forType: .rtf), "Plain Text by Default must omit RTF on default copy")

        // Shift-Return (inverted plain text) restores original RTF formatting!
        model.copyVisibleSelectedInvertedPlainText()
        await model.waitForContentOperations()
        XCTAssertEqual(board.data(forType: .rtf), rtf, "Shift-Return must invert to original format when Plain Text by Default is enabled")

        // Images are never stripped or blocked by Plain Text by Default — including linked images (url + png).
        model.copyItem(imageID)
        await model.waitForContentOperations()
        XCTAssertEqual(board.data(forType: .png), png, "Plain Text by Default must preserve image payloads")

        let linkedImagePayload = ClipPayload(representations: [
            .init(type: "public.url", data: Data("https://example.com/photo.png".utf8)),
            .init(type: "public.png", data: png),
        ])
        let s3 = try await repo.ingest(linkedImagePayload, source: .init(name: "Safari"), now: Date().addingTimeInterval(2), sessionIDs: [])
        let linkedImageID = try XCTUnwrap(s3.state.items.first(where: { $0.id != richID && $0.id != imageID })?.id)
        let titledLinkPayload = ClipPayload(representations: [
            .init(type: "public.utf8-plain-text", data: Data("Example Docs".utf8)),
            .init(type: "public.url", data: Data("https://example.com/docs".utf8)),
        ])
        let s4 = try await repo.ingest(titledLinkPayload, source: .init(name: "Safari"), now: Date().addingTimeInterval(3), sessionIDs: [])
        let titledLinkID = try XCTUnwrap(s4.state.items.first(where: { ![richID, imageID, linkedImageID].contains($0.id) })?.id)
        model.state = s4.state

        model.copyItem(linkedImageID)
        await model.waitForContentOperations()
        XCTAssertEqual(board.data(forType: .png), png, "Plain Text by Default must not strip image from a linked-image clip")

        model.copyItem(titledLinkID)
        await model.waitForContentOperations()
        XCTAssertEqual(board.string(forType: .string), "https://example.com/docs", "Plain Text by Default on URL clip must prefer explicit URL over link title")

        await model.shutdown()
    }

    @MainActor func testPhase2DCopyFirstCopyAndDeleteAndRemoveLastCapture() async throws {
        let (model, repo, board) = try await makeModel()
        let p1 = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("ephemeral-secret".utf8))])
        let p2 = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("pinned-keep".utf8))])
        let s1 = try await repo.ingest(p1, source: .init(name: "Notes"), now: Date(), sessionIDs: [])
        let unsavedID = try XCTUnwrap(s1.state.items.first?.id)
        let s2 = try await repo.ingest(p2, source: .init(name: "Notes"), now: Date().addingTimeInterval(1), sessionIDs: [])
        let savedID = try XCTUnwrap(s2.state.items.first(where: { $0.id != unsavedID })?.id)
        let s3 = try await repo.mutate { try $0.setPinned(savedID, true, now: Date()) }
        model.state = s3.state

        // Copy & Delete on unsaved recent item copies FIRST then removes from library via tracked removal task.
        model.copyAndDeleteItem(unsavedID)
        await model.waitForContentOperations()
        await model.waitForPendingMutations()
        XCTAssertEqual(board.string(forType: .string), "ephemeral-secret")
        XCTAssertFalse(model.state.items.contains(where: { $0.id == unsavedID }))

        // Copy & Delete on saved (pinned) item refuses without explicit confirmation, AND refuses
        // BEFORE overwriting the clipboard when a new stack membership already committed in FIFO
        // even if AppModel still holds the previous snapshot!
        board.clearContents()
        board.setString("before-saved", forType: .string)
        model.copyAndDeleteItem(savedID)
        await model.waitForContentOperations()
        XCTAssertEqual(board.string(forType: .string), "before-saved")
        XCTAssertTrue(model.state.items.contains(where: { $0.id == savedID }))

        let staleApproval = model.makeSavedDeletionApproval(for: try XCTUnwrap(model.state.items.first(where: { $0.id == savedID })))
        // Commit a new stack directly in repo WITHOUT applying it to model.state yet!
        let withExtraStack = try await repo.mutate { _ = try $0.createStack(name: "Late Stack", itemIDs: [savedID]) }
        model.copyAndDeleteItem(savedID, savedApproval: staleApproval)
        await model.waitForContentOperations()
        await model.waitForPendingMutations()
        XCTAssertEqual(board.string(forType: .string), "before-saved", "Stale approval detected in FIFO must refuse BEFORE overwriting the clipboard")
        XCTAssertTrue(withExtraStack.state.items.contains(where: { $0.id == savedID }))

        // Apply latest snapshot and use fresh approval matching current stacks: copies first then removes everywhere.
        model.state = withExtraStack.state
        let freshApproval = model.makeSavedDeletionApproval(for: try XCTUnwrap(model.state.items.first(where: { $0.id == savedID })))
        model.copyAndDeleteItem(savedID, savedApproval: freshApproval)
        await model.waitForContentOperations()
        await model.waitForPendingMutations()
        XCTAssertEqual(board.string(forType: .string), "pinned-keep")
        XCTAssertFalse(model.state.items.contains(where: { $0.id == savedID }))

        // Remove Last Capture refuses deleting an older snapshot when a newer capture already committed in FIFO.
        let p3a = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("earlier-capture".utf8))])
        let s4a = try await repo.ingest(p3a, source: .init(name: "Notes"), now: Date().addingTimeInterval(2), sessionIDs: [])
        let earlierID = try XCTUnwrap(s4a.state.lastUserCopyID)
        model.state = s4a.state
        let p3b = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("newer-capture".utf8))])
        let s4b = try await repo.ingest(p3b, source: .init(name: "Notes"), now: Date().addingTimeInterval(3), sessionIDs: [])
        let newerID = try XCTUnwrap(s4b.state.lastUserCopyID)
        // Model still publishes earlierID as lastUserCopyID while repo already holds newerID.
        XCTAssertNil(model.removeLastCapture())
        await model.waitForPendingMutations()
        XCTAssertTrue(model.state.items.contains(where: { $0.id == earlierID }), "Stale Remove Last Capture must NOT delete earlier capture once newer capture committed")
        XCTAssertTrue(model.state.items.contains(where: { $0.id == newerID }))

        // Removing the actual authoritative latest unsaved capture succeeds directly.
        XCTAssertNil(model.removeLastCapture())
        await model.waitForPendingMutations()
        XCTAssertFalse(model.state.items.contains(where: { $0.id == newerID }))

        // Saved Remove Last Capture captures a dedicated approval and refuses deletion if a newer
        // capture arrives before the user confirms!
        let p4 = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("latest-pinned".utf8))])
        _ = try await repo.ingest(p4, source: .init(name: "Notes"), now: Date().addingTimeInterval(4), sessionIDs: [])
        let s5 = try await repo.mutate { state in
            if let id = state.lastUserCopyID { try state.setPinned(id, true, now: Date()) }
        }
        let latestPinnedID = try XCTUnwrap(s5.state.lastUserCopyID)
        model.state = s5.state
        let savedLastApproval = try XCTUnwrap(model.removeLastCapture(), "Remove Last Capture must produce a SavedDeletionApproval for saved items")
        XCTAssertEqual(savedLastApproval.id, latestPinnedID)
        XCTAssertEqual(model.pendingRemoveLastCaptureApproval, savedLastApproval)
        // A newer capture arrives before confirmation: confirming stale approval must keep pinned item!
        let p5 = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("newer-after-prompt".utf8))])
        let s6 = try await repo.ingest(p5, source: .init(name: "Notes"), now: Date().addingTimeInterval(5), sessionIDs: [])
        model.state = s6.state
        model.confirmRemoveLastCapture(savedLastApproval)
        await model.waitForPendingMutations()
        XCTAssertTrue(model.state.items.contains(where: { $0.id == latestPinnedID }), "Confirming saved Remove Last Capture after a newer capture must keep the pinned item")

        // When it IS still the latest capture with unchanged pin/stacks, confirming removes it cleanly.
        let s7 = try await repo.mutate { state in
            if let id = state.lastUserCopyID { try state.setPinned(id, true, now: Date()) }
        }
        let newestPinnedID = try XCTUnwrap(s7.state.lastUserCopyID)
        model.state = s7.state
        let validApproval = try XCTUnwrap(model.removeLastCapture())
        model.confirmRemoveLastCapture(validApproval)
        await model.waitForPendingMutations()
        XCTAssertFalse(model.state.items.contains(where: { $0.id == newestPinnedID }))

        await model.shutdown()
    }

    @MainActor func testPhase2DKeyboardMultiSelectAndInMemoryOutboundDrag() async throws {
        let (model, repo, _) = try await makeModel()
        let shortText = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("short clip".utf8))])
        let linkPayload = ClipPayload(representations: [.init(type: "public.url", data: Data("https://example.com/docs".utf8))])
        let longText = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(String(repeating: "L", count: 5_000).utf8))])
        _ = try await repo.ingest(shortText, source: .init(name: "Notes"), now: Date(), sessionIDs: [])
        _ = try await repo.ingest(linkPayload, source: .init(name: "Safari"), now: Date().addingTimeInterval(1), sessionIDs: [])
        let snap = try await repo.ingest(longText, source: .init(name: "Notes"), now: Date().addingTimeInterval(2), sessionIDs: [])
        model.state = snap.state

        // Keyboard multi-select: Shift-Arrow extends, End jumps, Space toggles.
        let ordered = model.visibleItems
        XCTAssertEqual(ordered.count, 3)
        model.selectedIDs = [ordered[0].id]; model.selectionOrder = [ordered[0].id]
        model.moveVisibleSelection(by: 1, extend: true)
        XCTAssertEqual(model.selectedIDs, [ordered[0].id, ordered[1].id])
        model.toggleFocusedCardSelection()
        XCTAssertEqual(model.selectedIDs, [ordered[0].id])
        model.jumpVisibleSelection(toEnd: true)
        XCTAssertEqual(model.selectedIDs, [ordered[2].id])
        model.jumpVisibleSelection(toEnd: false)
        XCTAssertEqual(model.selectedIDs, [ordered[0].id])

        // PaletteKeyboard layout-aware helpers for Control+N/P and Command+F.
        XCTAssertEqual(PaletteKeyboard.controlNavigationDelta(charactersIgnoringModifiers: "n", modifiers: .control, hasMarkedText: false), 1)
        XCTAssertEqual(PaletteKeyboard.controlNavigationDelta(charactersIgnoringModifiers: "p", modifiers: .control, hasMarkedText: false), -1)
        XCTAssertNil(PaletteKeyboard.controlNavigationDelta(charactersIgnoringModifiers: "n", modifiers: .control, hasMarkedText: true))
        XCTAssertTrue(PaletteKeyboard.focusesSearch(charactersIgnoringModifiers: "f", modifiers: .command, hasMarkedText: false))

        // Outbound drag: complete text & URL export pure in-memory UTF-8/URL (including titled URL clips);
        // truncated/image/file export internal ID only.
        let titledURLPayload = ClipPayload(representations: [
            .init(type: "public.utf8-plain-text", data: Data("Docs".utf8)),
            .init(type: "public.url", data: Data("https://example.com/help".utf8)),
        ])
        let sTitled = try await repo.ingest(titledURLPayload, source: .init(name: "Safari"), now: Date().addingTimeInterval(3), sessionIDs: [])
        model.state = sTitled.state
        let titledID = try XCTUnwrap(sTitled.state.lastUserCopyID)
        let titledItem = try XCTUnwrap(model.state.items.first(where: { $0.id == titledID }))
        let titledDrag = model.dragPayload(for: titledItem)
        XCTAssertEqual(titledDrag.outboundURLData, Data("https://example.com/help".utf8), "URL drag must extract the authoritative URL even when companion link title text is present")
        let shortItem = try XCTUnwrap(ordered.first(where: { $0.textPreview == "short clip" }))
        let urlItem = try XCTUnwrap(ordered.first(where: { $0.kind == .url }))
        let truncatedItem = try XCTUnwrap(ordered.first(where: { $0.mayNeedFullPayloadSearch }))
        let shortDrag = model.dragPayload(for: shortItem)
        XCTAssertTrue(shortDrag.isValidLocalDrag)
        XCTAssertEqual(shortDrag.outboundUTF8, Data("short clip".utf8))
        XCTAssertNil(shortDrag.outboundURLData)

        let urlDrag = model.dragPayload(for: urlItem)
        XCTAssertEqual(urlDrag.outboundUTF8, Data("https://example.com/docs".utf8))
        XCTAssertEqual(urlDrag.outboundURLData, Data("https://example.com/docs".utf8))

        let truncatedDrag = model.dragPayload(for: truncatedItem)
        XCTAssertNil(truncatedDrag.outboundUTF8, "Uncached truncated clip must not silently drag a truncated excerpt")

        let fakeImage = ClipboardItem(id: UUID(), copiedAt: Date(), kind: .image, textPreview: "PNG", searchText: "PNG", payloadByteCount: 10, fingerprint: "f")
        let imageDrag = model.dragPayload(for: fakeImage)
        XCTAssertNil(imageDrag.outboundUTF8)
        XCTAssertNil(imageDrag.outboundURLData)

        await model.shutdown()
    }

    @MainActor func testPhase2DRound2Tier1EligibilityURLDragCursorAndSnippetFIFOChecks() async throws {
        let (model, repo, board) = try await makeModel()
        let base = Date()

        // 1. LocalLinkInfo rejects raw AND percent-encoded newline/control-character URLs (incl. mailto query, fragment, trailing newline, invalid %FF),
        //    while accepting valid literal percent-encoded `%25` links without double-decoding.
        XCTAssertNotNil(LocalLinkInfo.validatedOpenURL("https://example.com/sale?d=50%25"))
        XCTAssertNotNil(LocalLinkInfo.validatedOpenURL("https://example.com/100%25-off"))
        XCTAssertNil(LocalLinkInfo.validatedOpenURL("https://fake.example\nhttps://real.example"))
        XCTAssertNil(LocalLinkInfo.validatedOpenURL("https://example.com/a%0Ab"))
        XCTAssertNil(LocalLinkInfo.validatedOpenURL("mailto:a@example.invalid?subject=x%0D%0Ay"))
        XCTAssertNil(LocalLinkInfo.validatedOpenURL("mailto:a@example.invalid?subject=x%0D%0Ay&body=%FF"))
        XCTAssertNil(LocalLinkInfo.validatedOpenURL("https://example.invalid/#x%0A"))
        XCTAssertNil(LocalLinkInfo.validatedOpenURL("https://example.invalid\n"))

        // 1b. Multi-flavor text clip with distinct public.utf8-plain-text + public.text sets mayNeedFullPayloadSearch
        //     and does NOT drag synthesized searchText; after hydration, drags canonical Primary only.
        let multiFlavorTextPayload = ClipPayload(representations: [
            .init(type: "public.utf8-plain-text", data: Data("Primary".utf8)),
            .init(type: "public.text", data: Data("Secondary".utf8)),
        ])
        XCTAssertTrue(multiFlavorTextPayload.hasSynthesizedSearchText)
        let sMultiText = try await repo.ingest(multiFlavorTextPayload, source: .init(name: "Notes"), now: base.addingTimeInterval(-1), sessionIDs: [])
        let multiTextItem = try XCTUnwrap(sMultiText.state.items.first(where: { $0.id == sMultiText.state.lastUserCopyID }))
        XCTAssertEqual(multiTextItem.searchTextSynthesized, true)
        XCTAssertTrue(multiTextItem.mayNeedFullPayloadSearch, "Synthesized multi-flavor text clip must enter hydration so canonical drag text becomes available")
        XCTAssertNil(model.dragPayload(for: multiTextItem).outboundUTF8, "Uncached multi-flavor text item must not drag synthesized 'Primary\\nSecondary'")
        let multiHydrated = try await repo.payloadTextForSearch(multiTextItem.id)
        let canonicalDrag = WinnelItemDragID(item: multiTextItem, fullText: multiHydrated?.text, canonicalPlainText: multiHydrated?.plainText)
        XCTAssertEqual(canonicalDrag.outboundUTF8, Data("Primary".utf8), "Hydrated multi-flavor text drag must export canonical Primary text only")

        // 2. ClipPayload.searchableText indexes BOTH public.utf8-plain-text AND public.text alongside public.url.
        let dualTitleURLPayload = ClipPayload(representations: [
            .init(type: "public.utf8-plain-text", data: Data("Primary Title".utf8)),
            .init(type: "public.text", data: Data("Secondary Plain Text".utf8)),
            .init(type: "public.url", data: Data("https://dual.example/item".utf8)),
        ])
        XCTAssertEqual(dualTitleURLPayload.searchableText, "Primary Title\nSecondary Plain Text\nhttps://dual.example/item")

        // 2b. Titled URL with URL-shaped title + public.text companion title:
        //     - dragPayload exports ONLY authoritative public.url (never spoofed title)
        //     - invalid/empty public.url with URL-shaped companion title NEVER exports outboundURLData!
        let urlShapedTitlePayload = ClipPayload(representations: [
            .init(type: "public.text", data: Data("https://spoof.example".utf8)),
            .init(type: "public.url", data: Data("https://authoritative.example/path".utf8)),
        ])
        let s1 = try await repo.ingest(urlShapedTitlePayload, source: .init(name: "Safari"), now: base, sessionIDs: [])
        let urlID = try XCTUnwrap(s1.state.lastUserCopyID)
        let urlItem = try XCTUnwrap(s1.state.items.first(where: { $0.id == urlID }))
        XCTAssertEqual(urlItem.explicitURL, "https://authoritative.example/path")
        XCTAssertEqual(urlItem.singleLineDirectPasteEligible, true)
        XCTAssertEqual(urlItem.plainTextSingleLineDirectPasteEligible, true)
        XCTAssertEqual(urlItem.hasEmbeddedImage, false)
        let drag = model.dragPayload(for: urlItem)
        XCTAssertEqual(drag.outboundURLData, Data("https://authoritative.example/path".utf8))
        XCTAssertEqual(drag.outboundUTF8, Data("https://authoritative.example/path".utf8))

        let spoofedInvalidURLPayload = ClipPayload(representations: [
            .init(type: "public.utf8-plain-text", data: Data("https://spoof-title.example".utf8)),
            .init(type: "public.url", data: Data("javascript:alert(1)".utf8)),
        ])
        let sSpoof = try await repo.ingest(spoofedInvalidURLPayload, source: .init(name: "Safari"), now: base.addingTimeInterval(0.5), sessionIDs: [])
        let spoofItem = try XCTUnwrap(sSpoof.state.items.first(where: { $0.id == sSpoof.state.lastUserCopyID }))
        XCTAssertNil(spoofItem.explicitURL)
        let spoofDrag = model.dragPayload(for: spoofItem)
        XCTAssertNil(spoofDrag.outboundURLData, "Invalid public.url must never fall back to exporting a URL-shaped companion title as .url")

        // 3. Linked image (public.url + public.png) vs URL+RTF (public.url + public.rtf):
        //    Linked image sets hasEmbeddedImage == true so willAutomaticallyCopyAsPlainText is FALSE even under Plain Text by Default.
        let linkedImagePayload = ClipPayload(representations: [
            .init(type: "public.url", data: Data("https://example.com/photo.png".utf8)),
            .init(type: "public.png", data: Data([0x89, 0x50, 0x4E, 0x47])),
        ])
        let s2 = try await repo.ingest(linkedImagePayload, source: .init(name: "Safari"), now: base.addingTimeInterval(1), sessionIDs: [])
        let linkedImageItem = try XCTUnwrap(s2.state.items.first(where: { $0.id == s2.state.lastUserCopyID }))
        XCTAssertEqual(linkedImageItem.kind, .url)
        XCTAssertEqual(linkedImageItem.singleLineDirectPasteEligible, false)
        XCTAssertEqual(linkedImageItem.plainTextSingleLineDirectPasteEligible, false)
        XCTAssertEqual(linkedImageItem.hasEmbeddedImage, true)

        let urlRTFPayload = ClipPayload(representations: [
            .init(type: "public.url", data: Data("https://example.com/article".utf8)),
            .init(type: "public.rtf", data: Data("{\\rtf1 Article}".utf8)),
        ])
        let s3 = try await repo.ingest(urlRTFPayload, source: .init(name: "Safari"), now: base.addingTimeInterval(2), sessionIDs: [])
        let urlRTFItem = try XCTUnwrap(s3.state.items.first(where: { $0.id == s3.state.lastUserCopyID }))
        XCTAssertEqual(urlRTFItem.singleLineDirectPasteEligible, false)
        XCTAssertEqual(urlRTFItem.plainTextSingleLineDirectPasteEligible, true)
        XCTAssertEqual(urlRTFItem.hasEmbeddedImage, false)

        model.updateSettings { $0.plainTextByDefault = true }
        await model.waitForSettingsWrite()
        XCTAssertFalse(model.willAutomaticallyCopyAsPlainText(linkedImageItem), "Linked image must not advertise Copy Plain Text when automatic copy preserves the image")
        XCTAssertTrue(model.willAutomaticallyCopyAsPlainText(urlRTFItem))
        let unknownLegacyURLItem = ClipboardItem(id: UUID(), copiedAt: base, kind: .url, textPreview: "https://legacy.example", searchText: "https://legacy.example", payloadByteCount: 64, fingerprint: "legacy-img-unknown")
        XCTAssertFalse(model.willAutomaticallyCopyAsPlainText(unknownLegacyURLItem), "Legacy URL with unknown hasEmbeddedImage must conservatively avoid advertising Copy Plain Text")
        model.updateSettings { $0.plainTextByDefault = false }
        await model.waitForSettingsWrite()

        // 4. ManifestCodec v2 round-trips explicitURL, single-line flags, and hasEmbeddedImage;
        //    bad stored explicitURL does NOT fail load/isStructurallyValid and is sanitized to nil on load.
        let encoded = try ManifestCodec.encode(s3.state)
        let decoded = try ManifestCodec.decode(encoded)
        let decodedURL = try XCTUnwrap(decoded.items.first(where: { $0.id == urlID }))
        XCTAssertEqual(decodedURL.explicitURL, "https://authoritative.example/path")
        XCTAssertEqual(decodedURL.singleLineDirectPasteEligible, true)
        XCTAssertEqual(decodedURL.plainTextSingleLineDirectPasteEligible, true)
        XCTAssertEqual(decodedURL.hasEmbeddedImage, false)
        let decodedLinkedImg = try XCTUnwrap(decoded.items.first(where: { $0.id == linkedImageItem.id }))
        XCTAssertEqual(decodedLinkedImg.hasEmbeddedImage, true)

        var badURLState = s3.state
        badURLState.items[0].explicitURL = "https://bad.example/line1\nline2"
        XCTAssertTrue(badURLState.isStructurallyValid(maxPayloadBytes: CapturePolicy.maxByteLimit), "Tightened URL parser must never brick structural vault validation")
        // Verify a persisted manifest carrying a bad explicitURL loads cleanly with explicitURL sanitized to nil.
        let badURLDir = FileManager.default.temporaryDirectory.appendingPathComponent("winnel-badurl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: badURLDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: badURLDir) }
        let badKeys = FixtureVaultKeys()
        var badItem = ClipboardItem(id: UUID(), copiedAt: base, source: .init(name: "Safari"), kind: .url, textPreview: "Bad", searchText: "Bad", payloadByteCount: 32, fingerprint: "bad-fp", isPinned: true, isRecent: true, singleLineDirectPasteEligible: true, plainTextSingleLineDirectPasteEligible: true, hasEmbeddedImage: false)
        badItem.explicitURL = "https://bad.example/line1\nline2"
        let badPayload = ClipPayload(representations: [.init(type: "public.url", data: Data("https://bad.example/line1\nline2".utf8))])
        let badManifest = try ManifestCodec.encode(LibraryState(schemaVersion: 2, items: [badItem], stacks: [], settings: Settings(), lastUserCopyID: badItem.id))
        do {
            let seedVault = try EncryptedVault(directory: badURLDir, keyProvider: badKeys)
            try await seedVault.commit(manifest: badManifest, newPayloads: [badItem.id: JSONEncoder().encode(badPayload)], retaining: [badItem.id])
        }
        let badRepo = try LibraryRepository(directory: badURLDir, provider: badKeys)
        let badLoaded = try await badRepo.load(now: base)
        let sanitized = try XCTUnwrap(badLoaded.state.items.first(where: { $0.id == badItem.id }))
        XCTAssertNil(sanitized.explicitURL, "Loading a manifest with a bad explicitURL must succeed and sanitize explicitURL to nil")

        // 5. Legacy v1 URL item: deduplication refreshes searchText + eligibility flags; backfill upgrades remaining legacy URLs once.
        var dedupState = LibraryState(schemaVersion: 2, items: [
            ClipboardItem(id: UUID(), copiedAt: base, source: .init(name: "Safari"), kind: .url, textPreview: "Old Title", searchText: "Old Title", payloadByteCount: 40, fingerprint: "legacy-dedup-fp")
        ], stacks: [], settings: Settings(), lastUserCopyID: nil)
        dedupState.lastUserCopyID = dedupState.items[0].id
        let refreshedIncoming = ClipboardItem(copiedAt: base.addingTimeInterval(1), source: .init(name: "Safari"), kind: .url, textPreview: "Old Title", searchText: "Old Title\nhttps://refreshed.example", payloadByteCount: 40, fingerprint: "legacy-dedup-fp", explicitURL: "https://refreshed.example", singleLineDirectPasteEligible: true, plainTextSingleLineDirectPasteEligible: true, hasEmbeddedImage: false)
        _ = try dedupState.ingest(refreshedIncoming, now: base.addingTimeInterval(1))
        XCTAssertEqual(dedupState.items.count, 1)
        XCTAssertTrue(dedupState.items[0].searchText.contains("https://refreshed.example"), "Deduplicating a legacy URL must refresh searchText alongside eligibility flags")
        XCTAssertEqual(dedupState.items[0].explicitURL, "https://refreshed.example")
        let legacyURLPayload = ClipPayload(representations: [
            .init(type: "public.utf8-plain-text", data: Data("Legacy Docs".utf8)),
            .init(type: "public.url", data: Data("https://legacy.example/guide".utf8)),
        ])
        let legacyIngest = try await repo.ingest(legacyURLPayload, source: .init(name: "Safari"), now: base.addingTimeInterval(2.5), sessionIDs: [])
        let legacyID = try XCTUnwrap(legacyIngest.state.lastUserCopyID)
        // Simulate legacy v1 manifest state (title-only searchText, nil v2 flags/explicitURL).
        _ = try await repo.mutate { state in
            if let idx = state.items.firstIndex(where: { $0.id == legacyID }) {
                state.items[idx].searchText = "Legacy Docs"
                state.items[idx].explicitURL = nil
                state.items[idx].singleLineDirectPasteEligible = nil
                state.items[idx].plainTextSingleLineDirectPasteEligible = nil
                state.items[idx].hasEmbeddedImage = nil
            }
        }
        let backfilledResult = try await repo.backfillLegacyURLMetadataIfNeeded()
        let backfilled = try XCTUnwrap(backfilledResult)
        let upgradedLegacy = try XCTUnwrap(backfilled.state.items.first(where: { $0.id == legacyID }))
        XCTAssertEqual(upgradedLegacy.explicitURL, "https://legacy.example/guide")
        XCTAssertTrue(upgradedLegacy.searchText.contains("https://legacy.example/guide"))
        XCTAssertEqual(upgradedLegacy.singleLineDirectPasteEligible, true)
        XCTAssertFalse(upgradedLegacy.mayNeedFullPayloadSearch, "Backfilled short legacy URL must no longer require full-payload search hydration")

        // Valid > 2 KiB URL retains full authoritative URL via payloadTextForSearch hydration.
        let longURLString = "https://long.example/" + String(repeating: "a", count: 2_300)
        let longURLPayload = ClipPayload(representations: [.init(type: "public.url", data: Data(longURLString.utf8))])
        let sLongURL = try await repo.ingest(longURLPayload, source: .init(name: "Safari"), now: base.addingTimeInterval(2.7), sessionIDs: [])
        let longURLID = try XCTUnwrap(sLongURL.state.lastUserCopyID)
        let longURLItem = try XCTUnwrap(sLongURL.state.items.first(where: { $0.id == longURLID }))
        XCTAssertNil(longURLItem.explicitURL)
        let hydratedLongResult = try await repo.payloadTextForSearch(longURLID)
        let hydratedLong = try XCTUnwrap(hydratedLongResult)
        XCTAssertEqual(hydratedLong.explicitURL, longURLString, "Hydration must retain valid >2 KiB URLs for in-memory drag")

        // Verify zero-rewrite backfill on an untouched v1 JSON vault: ciphertext on disk stays byte-identical!
        let v1BackfillDir = FileManager.default.temporaryDirectory.appendingPathComponent("winnel-v1-backfill-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: v1BackfillDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: v1BackfillDir) }
        let v1Keys = FixtureVaultKeys()
        let v1Item = ClipboardItem(id: UUID(), copiedAt: base, source: .init(name: "Safari"), kind: .url, textPreview: "V1 Docs", searchText: "V1 Docs", payloadByteCount: 80, fingerprint: "v1-fp", isPinned: true, isRecent: false)
        let v1Payload = ClipPayload(representations: [
            .init(type: "public.utf8-plain-text", data: Data("V1 Docs".utf8)),
            .init(type: "public.url", data: Data("https://v1.example/docs".utf8)),
        ])
        let v1Manifest = try JSONEncoder().encode(LibraryState(schemaVersion: 1, items: [v1Item], stacks: [], settings: Settings(), lastUserCopyID: nil))
        do {
            let v1Vault = try EncryptedVault(directory: v1BackfillDir, keyProvider: v1Keys)
            try await v1Vault.commit(manifest: v1Manifest, newPayloads: [v1Item.id: JSONEncoder().encode(v1Payload)], retaining: [v1Item.id])
        }
        let diskBefore = try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(at: v1BackfillDir, includingPropertiesForKeys: nil).map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        let v1Repo = try LibraryRepository(directory: v1BackfillDir, provider: v1Keys)
        _ = try await v1Repo.load(now: base)
        let v1BackfilledResult = try await v1Repo.backfillLegacyURLMetadataIfNeeded()
        let v1Backfilled = try XCTUnwrap(v1BackfilledResult)
        let v1Upgraded = try XCTUnwrap(v1Backfilled.state.items.first(where: { $0.id == v1Item.id }))
        XCTAssertEqual(v1Upgraded.explicitURL, "https://v1.example/docs")
        XCTAssertEqual(v1Upgraded.singleLineDirectPasteEligible, true)
        let diskAfter = try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(at: v1BackfillDir, includingPropertiesForKeys: nil).map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        XCTAssertEqual(diskBefore, diskAfter, "In-memory legacy URL backfill must NOT rewrite untouched v1 ciphertext on disk")

        // 6. Dedicated CopyFeedback.pasteTimedOut wording (never reports "Paste sent").
        let timedOutUI = FeedbackHUD.content(.pasteTimedOut)
        XCTAssertEqual(timedOutUI.title, "Paste timed out")
        XCTAssertFalse(timedOutUI.detail.isEmpty)

        // 7. Selection cursor synchronizes on search auto-select so ⌃N/Space operate from A, not stale C.
        model.state = s3.state
        let visible = model.visibleItems
        XCTAssertGreaterThanOrEqual(visible.count, 3)
        model.selectedIDs = [visible[2].id]; model.selectionOrder = [visible[2].id]; model.syncSelectionCursor(visible[2].id)
        model.searchQuery = "example"
        await model.waitForFullTextHydration()
        let searched = model.visibleItems
        XCTAssertGreaterThanOrEqual(searched.count, 3)
        XCTAssertEqual(model.selectedIDs, [searched[0].id])
        XCTAssertEqual(model.selectionCursorID, searched[0].id, "Auto-select after search must reset cursor to first result")
        model.moveVisibleSelection(by: 1)
        XCTAssertEqual(model.selectedIDs, [searched[1].id], "Next navigation after search must move to second result, not past stale cursor")

        // 8. Non-Latin keyboard fallback for ⌘F and ⌃N/⌃P while keeping Latin layouts layout-aware.
        XCTAssertTrue(PaletteKeyboard.focusesSearch(charactersIgnoringModifiers: "а", keyCode: 3, modifiers: .command, hasMarkedText: false))
        XCTAssertFalse(PaletteKeyboard.focusesSearch(charactersIgnoringModifiers: "u", keyCode: 3, modifiers: .command, hasMarkedText: false), "Latin layout non-F character on ANSI keyCode 3 must remain layout-aware")
        XCTAssertEqual(PaletteKeyboard.controlNavigationDelta(charactersIgnoringModifiers: "т", keyCode: 45, modifiers: .control, hasMarkedText: false), 1)
        XCTAssertEqual(PaletteKeyboard.controlNavigationDelta(charactersIgnoringModifiers: "з", keyCode: 35, modifiers: .control, hasMarkedText: false), -1)

        // 9. Ignored copy status message for {{clipboard}} accurately cites Ignore Next Copy rather than app exclusions.
        let clipSnippetSnap = try await repo.mutate { state in
            _ = try state.createSnippet(title: "Wrap", body: "[{{clipboard}}]", now: base)
        }
        model.state = clipSnippetSnap.state
        let clipSnippet = try XCTUnwrap(model.state.effectiveSnippets.first)
        model.monitor.enable()
        XCTAssertTrue(model.monitor.armIgnoreNextCopy(expiresAfter: 60))
        board.clearContents(); board.setString("ignored-secret", forType: .string)
        model.copySnippet(clipSnippet)
        await model.waitForContentOperations()
        XCTAssertTrue(model.status.localizedCaseInsensitiveContains("Ignore Next Copy"), "Expected Ignore Next Copy status, got: \(model.status)")
        XCTAssertEqual(board.string(forType: .string), "ignored-secret")

        // 10. Final authoritative snippet FIFO check blocks publishing if repo mutated DURING copySnippet suspension.
        let editSnippetSnap = try await repo.mutate { state in
            _ = try state.createSnippet(title: "Race", body: "Original {{clipboard}}", now: base)
        }
        model.state = editSnippetSnap.state
        let originalSnippet = try XCTUnwrap(model.state.effectiveSnippets.first(where: { $0.title == "Race" }))
        board.clearContents(); board.setString("live-clip", forType: .string)
        model.monitor.disarmIgnoreNextCopy()
        // Trigger a copySnippet that suspends while reading {{clipboard}}, and concurrently mutate
        // the snippet directly inside repository FIFO before final pre-publication recheck!
        let concurrentEdit = Task {
            try? await Task.sleep(for: .milliseconds(5))
            _ = try? await repo.mutate { state in
                try state.updateSnippet(originalSnippet.id, title: "Race", body: "Updated {{clipboard}}", now: base.addingTimeInterval(10))
            }
        }
        model.copySnippet(originalSnippet)
        await concurrentEdit.value
        await model.waitForContentOperations()
        // Whether the edit beat the initial or final FIFO check, stale "Original live-clip" must NEVER be published
        // once the edit committed before publication (and if initial check passed first, retry explicitly deterministically).
        board.clearContents(); board.setString("untouched-board", forType: .string)
        model.copySnippet(originalSnippet)
        await model.waitForContentOperations()
        XCTAssertEqual(board.string(forType: .string), "untouched-board", "Stale snippet must not write after authoritative FIFO mutation")
        XCTAssertTrue(model.status.localizedCaseInsensitiveContains("changed"))

        await model.shutdown()
    }
}
