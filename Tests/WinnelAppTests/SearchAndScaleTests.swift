import XCTest
import Foundation
import AppKit
@testable import WinnelApp
import WinnelCore
import WinnelStorage

private actor CountingPayloadReads {
    private var reads = 0
    func record() { reads += 1 }
    func count() -> Int { reads }
    func reset() { reads = 0 }
}

final class SearchAndScaleTests: XCTestCase, @unchecked Sendable {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("winnel-scale-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    @MainActor func testCoalescingFullTextSearchIndexHydratesCachesPrunesAndWipesOnLock() async throws {
        let dir = try directory()
        let counter = CountingPayloadReads()
        let repo = try LibraryRepository(
            directory: dir,
            provider: FixtureVaultKeys(),
            beforePayloadRead: { _ in await counter.record() }
        )
        _ = try await repo.load(now: Date())
        let now = Date()

        // Create two truncated items (> 2 KiB text) with distinct tail needles.
        let longText1 = "Alpha header " + String(repeating: "filler-segment-one ", count: 220) + "unique-tail-alpha"
        let longText2 = "Beta header " + String(repeating: "filler-segment-two ", count: 220) + "unique-tail-beta"
        let s1 = try await repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(longText1.utf8))]), source: .init(name: "Notes"), now: now, sessionIDs: [])
        let id1 = try XCTUnwrap(s1.state.items.first?.id)
        let s2 = try await repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(longText2.utf8))]), source: .init(name: "Safari"), now: now.addingTimeInterval(5), sessionIDs: [])
        let id2 = try XCTUnwrap(s2.state.items.first { $0.id != id1 }?.id)

        // Add title to older item id1 to verify Library ranked search outranks newer body match.
        let titledSnap = try await repo.mutate { state in
            try state.updateAnnotations(id1, title: "Target Milestone", updateTitle: true, note: nil, tags: nil)
        }
        let stackSnap = try await repo.mutate { state in
            _ = try state.createStack(name: "Stack One", itemIDs: [id1])
        }
        let stackID = try XCTUnwrap(stackSnap.state.stacks.first?.id)
        XCTAssertNotNil(titledSnap.state.items.first { $0.id == id1 }?.title)

        let model = AppModel(
            fixtureMode: true,
            repository: repo,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.search-test." + UUID().uuidString))
        )
        model.state = stackSnap.state
        await counter.reset()

        // 1. Cold Palette search for tail needle hydrates via single-item FIFO reads.
        model.searchQuery = "unique-tail-alpha"
        await model.waitForFullTextHydration()
        XCTAssertTrue(model.paletteSearchComplete)
        XCTAssertEqual(model.visibleItems.map(\.id), [id1])
        let firstReads = await counter.count()
        XCTAssertEqual(firstReads, 2, "Cold hydration reads both truncated items once")
        XCTAssertEqual(model.fullTextCachedCount, 2)

        // 2. Warm second search hits RAM FullTextSearchIndex with ZERO additional disk reads!
        model.searchQuery = "unique-tail-beta"
        await model.waitForFullTextHydration()
        XCTAssertTrue(model.paletteSearchComplete)
        XCTAssertEqual(model.visibleItems.map(\.id), [id2])
        let secondReads = await counter.count()
        XCTAssertEqual(secondReads, firstReads, "Warm search must reuse RAM full-text index with zero payload reads")

        // 3. Narrower stack scope reports all-scope match count for inline "Search All Items (N)".
        model.libraryScope = .stack(stackID)
        XCTAssertTrue(model.visibleItems.isEmpty, "id2 is not in stackID")
        XCTAssertEqual(model.paletteAllScopeMatchCount, 1)

        // 4. Library search preserves relevance ranking (title match beats newer body match).
        model.librarySearchQuery = "Target Milestone"
        await model.waitForFullTextHydration()
        XCTAssertTrue(model.librarySearchComplete)
        XCTAssertEqual(model.librarySearchResults.map(\.id), [id1])

        // 5. Deleting an item prunes it from FullTextSearchIndex immediately.
        model.deleteEverywhere(id2)
        await model.waitForPendingMutations()
        XCTAssertEqual(model.fullTextCachedCount, 0, "deleteEverywhere invalidates content operations and clears RAM index")

        // Re-hydrate id1, then verify lifecycle suspension wipes FullTextSearchIndex completely.
        model.libraryScope = .all
        model.searchQuery = "unique-tail-alpha"
        await model.waitForFullTextHydration()
        XCTAssertEqual(model.fullTextCachedCount, 1)
        XCTAssertGreaterThan(model.fullTextEstimatedBytes, 0)

        model.handleLifecycleSuspension(screenLocked: true)
        XCTAssertEqual(model.fullTextCachedCount, 0)
        XCTAssertEqual(model.fullTextEstimatedBytes, 0)

        await model.shutdown()
    }

    /// Regression test covering Claude H2, M4 and Codex High 4, High 5, Medium 1, Medium 2:
    /// - Cache overflow (`maxEntries: 2`) during a cold scan must NEVER lose matches for newest or oldest items.
    /// - Oversized items (> `maxSingleEntryBytes`) must preserve exact tiered ranking (exact body > fuzzy title).
    /// - Unpinning an oversized item must clear stale Library `is:pinned` matches.
    /// - Implicit Return during incomplete hydration must NOT invoke a provisional fuzzy match.
    @MainActor func testCacheOverflowOversizedRankingStaleLibraryMatchAndProvisionalReturnSafety() async throws {
        let dir = try directory()
        let repo = try LibraryRepository(directory: dir, provider: FixtureVaultKeys())
        _ = try await repo.load(now: Date())
        let now = Date()

        // 1. Short fuzzy-only title clip ("n-e-e-d-l-e") that matches "needle" at Tier 1 (fuzzy).
        let fuzzySnap = try await repo.ingest(
            ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("brief".utf8))]),
            source: .init(name: "Notes"),
            now: now,
            sessionIDs: []
        )
        let fuzzyID = try XCTUnwrap(fuzzySnap.state.items.first?.id)
        _ = try await repo.mutate { try $0.updateAnnotations(fuzzyID, title: "n-e-e-d-l-e", updateTitle: true, note: nil, tags: nil) }

        // 2. Three normal truncated items (> 2 KiB each) + one oversized truncated item (> 10 KiB) pinned.
        func makeTruncated(_ prefix: String, pad: Int, tail: String) -> ClipPayload {
            ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data((prefix + String(repeating: "x", count: pad) + tail).utf8))])
        }
        let sA = try await repo.ingest(makeTruncated("A ", pad: 2_500, tail: " tail-alpha-only"), source: .init(), now: now.addingTimeInterval(1), sessionIDs: [])
        let idA = try XCTUnwrap(sA.state.lastUserCopyID)
        let sB = try await repo.ingest(makeTruncated("B ", pad: 2_500, tail: " tail-beta-only"), source: .init(), now: now.addingTimeInterval(2), sessionIDs: [])
        let idB = try XCTUnwrap(sB.state.lastUserCopyID)
        let sC = try await repo.ingest(makeTruncated("C ", pad: 2_500, tail: " tail-gamma-only"), source: .init(), now: now.addingTimeInterval(3), sessionIDs: [])
        let idC = try XCTUnwrap(sC.state.lastUserCopyID)
        let sOver = try await repo.ingest(makeTruncated("O ", pad: 8_000, tail: " exact needle match"), source: .init(), now: now.addingTimeInterval(4), sessionIDs: [])
        let oversizedID = try XCTUnwrap(sOver.state.lastUserCopyID)
        let pinnedSnap = try await repo.mutate { _ = try $0.setPinned(oversizedID, true, now: now.addingTimeInterval(5)) }

        // Inject tight cache (`maxEntries: 2`, `maxSingleEntryBytes: 10_000` -> 8 KB ASCII estimates ~16 KB > 10 KB).
        let tightIndex = FullTextSearchIndex(maxEstimatedBytes: 128 * 1024, maxEntries: 2, maxSingleEntryBytes: 10_000)
        let board = NSPasteboard(name: .init("org.madeordinary.winnel.overflow-test." + UUID().uuidString))
        let model = AppModel(fixtureMode: true, repository: repo, pasteboard: board, fullTextIndex: tightIndex)
        model.state = pinnedSnap.state

        // A. Cold scan past maxEntries=2 still finds the NEWEST truncated item (`idC`) AND OLDEST (`idA`).
        model.searchQuery = "tail-gamma-only"
        await model.waitForFullTextHydration()
        XCTAssertTrue(model.paletteSearchComplete)
        XCTAssertEqual(model.visibleItems.map(\.id), [idC], "Newest truncated item must not be evicted and lost")

        model.searchQuery = "tail-alpha-only"
        await model.waitForFullTextHydration()
        XCTAssertTrue(model.paletteSearchComplete)
        XCTAssertEqual(model.visibleItems.map(\.id), [idA], "Overflow item past maxEntries must still match")
        XCTAssertLessThanOrEqual(model.fullTextCachedCount, 2, "Cache cap must be respected")

        // B. Oversized exact body match (`oversizedID`, Tier 2) outranks fuzzy title match (`fuzzyID`, Tier 1),
        //    AND pressing implicit Return before hydration completes does NOT copy the provisional fuzzy item.
        model.searchQuery = "needle"
        XCTAssertFalse(model.paletteSearchComplete)
        let beforeBoardCount = model.pasteboardService.changeCount
        model.invokePrimaryPaletteAction()
        await model.waitForContentOperations()
        XCTAssertEqual(model.pasteboardService.changeCount, beforeBoardCount, "Implicit Return must not copy provisional fuzzy match before search completes")

        await model.waitForFullTextHydration()
        XCTAssertTrue(model.paletteSearchComplete)
        XCTAssertEqual(model.visibleItems.map(\.id), [oversizedID, fuzzyID], "Exact oversized body match must outrank fuzzy title match")

        // C. Library search with `is:pinned needle` clears stale match immediately when oversized item is unpinned.
        model.librarySearchQuery = "is:pinned needle"
        await model.waitForFullTextHydration()
        XCTAssertEqual(model.librarySearchResults.map(\.id), [oversizedID])

        model.setPinned(oversizedID, false)
        await model.waitForPendingMutations()
        await model.waitForFullTextHydration()
        XCTAssertTrue(model.librarySearchResults.isEmpty, "Unpinning oversized item must clear stale Library is:pinned match")

        // D. Verify idB also remained searchable throughout.
        model.searchQuery = "tail-beta-only"
        await model.waitForFullTextHydration()
        XCTAssertEqual(model.visibleItems.map(\.id), [idB])

        await model.shutdown()
    }

    @MainActor func testItemsRemovedByPolicyChangeSimulatesRecentLimitAndRetentionTogether() throws {
        let model = AppModel(
            fixtureMode: true,
            pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.policy-test." + UUID().uuidString))
        )
        let now = Date()
        var state = LibraryState()
        state.settings.retention = .sevenDays
        state.settings.recentLimit = 500
        for i in 0..<250 {
            let item = ClipboardItem(
                copiedAt: now.addingTimeInterval(-Double(i) * 60),
                kind: .text,
                textPreview: "Item \(i)",
                payloadByteCount: 16,
                fingerprint: "fp-\(i)",
                isPinned: i < 10,
                isRecent: true
            )
            state.items.append(item)
        }
        model.state = state
        // 240 unsaved recent items + 10 pinned items: lowering limit to 200 removes 40 unsaved recent items.
        XCTAssertEqual(model.itemsRemovedByRecentLimit(200), 40)
        // One-hour retention expires items with age >= 3,600s (i = 60..<250 -> 190 unsaved recent items).
        XCTAssertEqual(model.itemsRemovedByPolicyChange(retention: .oneHour, recentLimit: 200), 190)
    }

    /// Stress benchmark gate for Rev 2 Milestone 2A+2B:
    /// 5,000 recent + 1,000 saved = 6,000 items with binary `WNLM\x02` manifest,
    /// derived `LibraryIndexCache`, and `SearchEngine` v2.
    @MainActor func testSixThousandItemBinaryManifestSizeCommitAndSearchPerformance() async throws {
        let dir = try directory()
        let keys = FixtureVaultKeys()
        let now = Date()

        var settings = Settings()
        settings.onboardingComplete = true
        settings.retention = .ninetyDays
        settings.recentLimit = 5_000

        var items: [ClipboardItem] = []
        items.reserveCapacity(6_000)
        var payloads: [UUID: Data] = [:]
        payloads.reserveCapacity(6_000)
        let encoder = JSONEncoder()

        for i in 0..<6_000 {
            let isSaved = i < 1_000
            let text = "Item #\(i) from synthetic workspace — needle-\(String(format: "%05d", i)) payload excerpt with tags and metadata."
            let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(text.utf8))])
            let encoded = try encoder.encode(payload)
            let item = ClipboardItem(
                copiedAt: now.addingTimeInterval(-Double(i)),
                source: .init(bundleIdentifier: i % 2 == 0 ? "com.apple.Safari" : "com.apple.dt.Xcode", name: i % 2 == 0 ? "Safari" : "Xcode", confidence: .established),
                kind: .text,
                textPreview: text,
                searchText: text,
                payloadByteCount: encoded.count,
                fingerprint: "fp-scale-\(i)",
                isPinned: isSaved,
                isRecent: !isSaved,
                title: i % 25 == 0 ? "Title \(i)" : nil,
                note: i % 20 == 0 ? "Note for item \(i)" : nil,
                tags: i % 15 == 0 ? ["scale", "batch-\(i % 5)"] : nil
            )
            items.append(item)
            payloads[item.id] = encoded
        }
        let stack = SavedStack(name: "Scale Stack", memberships: items.prefix(200).map { .init(itemID: $0.id) })
        let state = LibraryState(items: items, stacks: [stack], settings: settings)

        let encStart = ProcessInfo.processInfo.systemUptime
        let binaryManifest = try ManifestCodec.encode(state)
        let encodeMs = (ProcessInfo.processInfo.systemUptime - encStart) * 1_000
        let jsonManifest = try encoder.encode(state)
        XCTAssertLessThan(binaryManifest.count, jsonManifest.count, "WNLM\\x02 binary manifest must be smaller than JSON at 6,000 items")
        XCTAssertLessThan(binaryManifest.count, 8 * 1024 * 1024, "6,000-item binary manifest must remain well below 8 MiB")

        do {
            let vault = try EncryptedVault(directory: dir, keyProvider: keys)
            try await vault.commit(manifest: binaryManifest, newPayloads: payloads, retaining: Set(items.map(\.id)))
        }

        let repo = try LibraryRepository(directory: dir, provider: keys)
        let loadStart = ProcessInfo.processInfo.systemUptime
        let loaded = try await repo.load(now: now)
        let loadMs = (ProcessInfo.processInfo.systemUptime - loadStart) * 1_000
        XCTAssertEqual(loaded.state.items.count, 6_000)
        XCTAssertEqual(loaded.state.recentItems.count, 5_000)

        let cacheStart = ProcessInfo.processInfo.systemUptime
        let cache = LibraryIndexCache.build(from: loaded.state, revision: loaded.revision)
        let cacheMs = (ProcessInfo.processInfo.systemUptime - cacheStart) * 1_000
        XCTAssertEqual(cache.allSorted.count, 6_000)
        XCTAssertEqual(cache.recentSorted.count, 5_000)
        XCTAssertEqual(cache.pinnedSorted.count, 1_000)

        // Measure 5 sequential ingests at 6,000-item scale (each triggers full binary manifest encode + seal + F_FULLFSYNC + eviction of oldest recent).
        var commitTimesMs: [Double] = []
        for step in 0..<5 {
            let incoming = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("Incoming scale clip \(step) needle-new-\(step)".utf8))])
            let t0 = ProcessInfo.processInfo.systemUptime
            let snap = try await repo.ingest(incoming, source: .init(bundleIdentifier: "com.apple.Notes", name: "Notes"), now: now.addingTimeInterval(Double(step + 1)), sessionIDs: [])
            commitTimesMs.append((ProcessInfo.processInfo.systemUptime - t0) * 1_000)
            XCTAssertEqual(snap.state.items.count, 6_000, "Recent limit 5,000 + 1,000 pinned stays bounded at 6,000")
        }

        // Measure SearchEngine v2 over 6,000 items.
        var searchTimesMs: [Double] = []
        for q in ["needle-05999", "app:Xcode #scale", "Title 500", "workspace excerpt"] {
            let t0 = ProcessInfo.processInfo.systemUptime
            let hits = SearchEngine.search(
                parsed: SearchQuery.parse(q),
                items: cache.allSorted,
                stackNamesByItemID: cache.stackNamesByItemID,
                savedIDs: cache.savedIDs
            )
            searchTimesMs.append((ProcessInfo.processInfo.systemUptime - t0) * 1_000)
            XCTAssertFalse(hits.isEmpty, "Query \(q) should match")
        }

        let sortedCommits = commitTimesMs.sorted()
        let commitMedian = sortedCommits[sortedCommits.count / 2]
        print(String(
            format: "[SCALE_6000] binaryManifest=%dB jsonManifest=%dB encode=%.1fms load=%.1fms indexCache=%.1fms commitMedian=%.1fms commits=%@ searchMax=%.1fms searches=%@",
            binaryManifest.count, jsonManifest.count, encodeMs, loadMs, cacheMs, commitMedian,
            commitTimesMs.map { String(format: "%.1f", $0) }.joined(separator: ","),
            searchTimesMs.max() ?? 0,
            searchTimesMs.map { String(format: "%.1f", $0) }.joined(separator: ",")
        ))
        // Enforce tight shipping budgets in Release (-O) and generous regression bounds in unoptimized Debug (-Onone).
        #if DEBUG
        XCTAssertLessThan(loadMs, 4_000)
        XCTAssertLessThan(cacheMs, 500)
        XCTAssertLessThan(commitTimesMs.max() ?? .infinity, 5_000)
        XCTAssertLessThan(searchTimesMs.max() ?? .infinity, 4_000)
        #else
        XCTAssertLessThan(encodeMs, 50, "Release 6,000-item binary manifest encode must stay under 50 ms")
        XCTAssertLessThan(loadMs, 300, "Release 6,000-item binary manifest load must stay under 300 ms")
        XCTAssertLessThan(cacheMs, 50, "Release 6,000-item indexCache build must stay under 50 ms")
        XCTAssertLessThan(commitMedian, 250, "Release 6,000-item steady-state commit (incl. F_FULLFSYNC) must stay under 250 ms")
        XCTAssertLessThan(searchTimesMs.max() ?? .infinity, 100, "Release 6,000-item Search v2 must stay under 100 ms")
        #endif
    }
}
