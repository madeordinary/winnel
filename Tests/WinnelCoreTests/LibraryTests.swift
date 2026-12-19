import XCTest
@testable import WinnelCore

final class LibraryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 100_000)
    private func item(_ text: String, age: TimeInterval = 0, bytes: Int = 10) -> ClipboardItem { .init(copiedAt: now.addingTimeInterval(-age), kind: .text, textPreview: text, payloadByteCount: bytes, fingerprint: text) }
    func testSharedMembershipAndExpiredFinalReference() throws {
        let clip = item("saved", age: 90_000)
        var state = LibraryState(items: [clip])
        let first = try state.createStack(name: "First", itemIDs: [clip.id]); let second = try state.createStack(name: "Second", itemIDs: [clip.id])
        XCTAssertTrue(state.enforceRetention(now: now).isEmpty)
        XCTAssertFalse(state.items[0].isRecent)
        XCTAssertTrue(state.deleteStack(first, now: now).isEmpty)
        XCTAssertEqual(state.deleteStack(second, now: now), [clip.id])
        XCTAssertTrue(state.items.isEmpty)
    }
    func testClearRecentKeepsSavedAndGlobalDeletionRemovesAllMemberships() throws {
        let saved = item("saved"), recent = item("recent")
        var state = LibraryState(items: [saved, recent]); _ = try state.createStack(name: "One", itemIDs: [saved.id]); _ = try state.createStack(name: "Two", itemIDs: [saved.id])
        XCTAssertEqual(state.clearRecent(), [recent.id]); XCTAssertEqual(state.items.map(\.id), [saved.id]); XCTAssertTrue(state.recentItems.isEmpty)
        state.deleteEverywhere(saved.id); XCTAssertTrue(state.stacks.allSatisfy { $0.memberships.isEmpty })
    }
    func testCountAndBudgetNeverEvictSavedAndRejectionIsTransactional() throws {
        let saved = item("saved", age: 100, bytes: 80), old = item("old", age: 30), new = item("new")
        var settings = Settings(); settings.recentLimit = 1; settings.storageByteLimit = 100
        var state = LibraryState(items: [saved, old, new], settings: settings); try state.setPinned(saved.id, true, now: now)
        XCTAssertTrue(state.items.contains { $0.id == saved.id }); XCTAssertFalse(state.items.contains { $0.id == old.id })
        let before = state
        XCTAssertThrowsError(try state.ingest(item("too much", bytes: 30), now: now)) { XCTAssertEqual($0 as? LibraryError, .savedStorageFull) }
        XCTAssertEqual(state, before)
    }
    func testConsecutiveDedupLatestActualCopyAndRepresentationIdentity() throws {
        let clip = item("same", age: 100)
        var state = LibraryState(items: [clip], lastUserCopyID: clip.id)
        let result = try state.ingest(item("same"), now: now)
        XCTAssertFalse(result.inserted); XCTAssertEqual(result.itemID, clip.id); XCTAssertEqual(state.items[0].copiedAt, now)
        let plain = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("hello".utf8))])
        let rich = ClipPayload(representations: plain.representations + [.init(type: "public.rtf", data: Data("rich".utf8))])
        XCTAssertNotEqual(plain.fingerprint, rich.fingerprint)
        XCTAssertNotEqual(ClipPayload(fileReferences: [.init(urlString: "file:///one", displayName: "same")]).fingerprint, ClipPayload(fileReferences: [.init(urlString: "file:///two", displayName: "same")]).fingerprint)
    }
    func testRAMOnlySnapshotAndQueueRetentionDoNotBecomePersistent() throws {
        let saved = item("saved"), queued = item("queued")
        var settings = Settings(); settings.retention = .ramOnly
        var state = LibraryState(items: [saved, queued], settings: settings); try state.setPinned(saved.id, true, now: now)
        XCTAssertEqual(state.persistentSnapshot().items.map(\.id), [saved.id])
        XCTAssertTrue(state.enforceRetention(now: now, sessionRetainedIDs: [queued.id], endingSession: true).isEmpty)
        XCTAssertEqual(state.enforceRetention(now: now, endingSession: true), [queued.id])
    }
    func testAgeBoundaryUsesCopyTimeAndSevenDayOption() {
        let boundary = item("boundary", age: 3600), younger = item("young", age: 3599)
        var settings = Settings(); settings.retention = .oneHour
        var state = LibraryState(items: [boundary, younger], settings: settings)
        XCTAssertEqual(state.enforceRetention(now: now), [boundary.id])
        XCTAssertEqual(state.search("young").map(\.id), [younger.id])
        XCTAssertEqual(state.enforceRetention(now: now.addingTimeInterval(1)), [younger.id])
        settings.retention = .sevenDays
        state = LibraryState(items: [item("day old", age: 86400)], settings: settings)
        XCTAssertTrue(state.enforceRetention(now: now).isEmpty)
    }
    func testReorderPreservesAssociatedURLAndRejectsInvalidPermutation() throws {
        let a = item("a"), b = item("b"); var state = LibraryState(items: [a, b])
        let stack = try state.createStack(name: "ordered", itemIDs: [a.id, b.id])
        _ = try state.setMemberships(stack, memberships: [.init(itemID: a.id, associatedURL: "https://example.com"), .init(itemID: b.id)], now: now)
        try state.reorderStack(stack, itemIDs: [b.id, a.id])
        XCTAssertEqual(state.stacks[0].memberships[1].associatedURL, "https://example.com")
        XCTAssertThrowsError(try state.reorderStack(stack, itemIDs: [a.id, a.id]))
    }
    func testUnsaveReturnsStillYoungClearedItemToRecent() throws {
        let clip = item("young"); var state = LibraryState(items: [clip]); try state.setPinned(clip.id, true, now: now); state.clearRecent(); try state.setPinned(clip.id, false, now: now)
        XCTAssertEqual(state.recentItems.map(\.id), [clip.id])
    }
    func testRAMTrimRemovesOldestUnsavedItemsAndKeepsSavedOnes() {
        let now = Date()
        let pinned = ClipboardItem(copiedAt: now.addingTimeInterval(-300), kind: .text, textPreview: "pinned", payloadByteCount: 50, fingerprint: "p", isPinned: true)
        let oldest = ClipboardItem(copiedAt: now.addingTimeInterval(-200), kind: .text, textPreview: "oldest", payloadByteCount: 40, fingerprint: "o")
        let newest = ClipboardItem(copiedAt: now, kind: .text, textPreview: "newest", payloadByteCount: 40, fingerprint: "n")
        var state = LibraryState(items: [pinned, oldest, newest])
        XCTAssertEqual(state.trimUnsavedRAM(budget: 50), [oldest.id])
        XCTAssertEqual(Set(state.items.map(\.id)), [pinned.id, newest.id])
        XCTAssertEqual(state.trimUnsavedRAM(budget: 50), [])
    }

    func testTimedClearRecentClearsRecencyPreservesSavedAndIgnoresNewOrRecopiedItems() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let old = ClipboardItem(copiedAt: now.addingTimeInterval(-3600), kind: .text, textPreview: "old", payloadByteCount: 10, fingerprint: "old")
        let matchingUnsaved = ClipboardItem(copiedAt: now.addingTimeInterval(-300), kind: .text, textPreview: "recent unsaved", payloadByteCount: 10, fingerprint: "u")
        let matchingPinned = ClipboardItem(copiedAt: now.addingTimeInterval(-200), kind: .text, textPreview: "recent pinned", payloadByteCount: 10, fingerprint: "p", isPinned: true)
        let recopied = ClipboardItem(copiedAt: now.addingTimeInterval(-120), kind: .text, textPreview: "recopied", payloadByteCount: 10, fingerprint: "dup")
        let newerUnapproved = ClipboardItem(copiedAt: now.addingTimeInterval(-10), kind: .text, textPreview: "arrived during dialog", payloadByteCount: 10, fingerprint: "new")
        var state = LibraryState(items: [old, matchingUnsaved, matchingPinned, recopied, newerUnapproved], lastUserCopyID: recopied.id)

        // Freeze (id, copiedAt) as confirmation dialog opens.
        let approved: [UUID: Date] = [
            matchingUnsaved.id: matchingUnsaved.copiedAt,
            matchingPinned.id: matchingPinned.copiedAt,
            recopied.id: recopied.copiedAt
        ]
        // Simulate a consecutive identical re-copy of `recopied` arriving while confirmation is open (same UUID, newer copiedAt).
        let recopyEvent = ClipboardItem(copiedAt: now.addingTimeInterval(-5), kind: .text, textPreview: "recopied", payloadByteCount: 10, fingerprint: "dup")
        let ingest = try state.ingest(recopyEvent, now: now)
        XCTAssertEqual(ingest.itemID, recopied.id)

        let removed = state.clearRecent(matching: approved)
        XCTAssertEqual(removed, [matchingUnsaved.id])
        XCTAssertEqual(Set(state.items.map(\.id)), [old.id, matchingPinned.id, recopied.id, newerUnapproved.id])
        XCTAssertEqual(Set(state.recentItems.map(\.id)), [old.id, recopied.id, newerUnapproved.id], "Matching pinned leaves Recent; consecutive re-copy stays recent and intact")
        XCTAssertTrue(state.items.first(where: { $0.id == matchingPinned.id })?.isPinned == true)
    }

    func testMoveStackItemResolvesAgainstAuthoritativeMembershipOrderAndRejectsNonmembersHarmlessly() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let a = ClipboardItem(copiedAt: now, kind: .text, textPreview: "A", payloadByteCount: 10, fingerprint: "a")
        let b = ClipboardItem(copiedAt: now, kind: .text, textPreview: "B", payloadByteCount: 10, fingerprint: "b")
        let c = ClipboardItem(copiedAt: now, kind: .text, textPreview: "C", payloadByteCount: 10, fingerprint: "c")
        let outsider = ClipboardItem(copiedAt: now, kind: .text, textPreview: "Outsider", payloadByteCount: 10, fingerprint: "x")
        var state = LibraryState(items: [a, b, c, outsider])
        let stackID = try state.createStack(name: "Order", itemIDs: [a.id, b.id, c.id])
        XCTAssertTrue(state.moveStackItem(stackID, itemID: c.id, toTargetID: a.id))
        XCTAssertEqual(state.stacks[0].memberships.map(\.itemID), [c.id, a.id, b.id])
        XCTAssertTrue(state.moveStackItem(stackID, itemID: c.id, toTargetID: b.id))
        XCTAssertEqual(state.stacks[0].memberships.map(\.itemID), [a.id, b.id, c.id])
        XCTAssertFalse(state.moveStackItem(stackID, itemID: outsider.id, toTargetID: a.id), "Nonmember drag must return false harmlessly")
        XCTAssertEqual(state.stacks[0].memberships.map(\.itemID), [a.id, b.id, c.id])
        XCTAssertTrue(state.moveStackItem(stackID, itemID: b.id, by: -1))
        XCTAssertEqual(state.stacks[0].memberships.map(\.itemID), [b.id, a.id, c.id])
        XCTAssertFalse(state.moveStackItem(stackID, itemID: b.id, by: -1))
        XCTAssertFalse(state.moveStackItem(stackID, itemID: outsider.id, by: 1))
    }

    func testAnnotationsNormalizePreserveMetadataDetectConflictsAndSurviveDedup() throws {
        let copiedAt = now.addingTimeInterval(-300)
        let original = ClipboardItem(
            copiedAt: copiedAt,
            source: .init(bundleIdentifier: "com.example.notes", name: "Notes", confidence: .established),
            kind: .text,
            textPreview: "Release checklist",
            payloadByteCount: 24,
            fingerprint: "fp-checklist"
        )
        var state = LibraryState(items: [original], lastUserCopyID: original.id)
        try state.updateAnnotations(
            original.id,
            note: "  Keep for Friday release  ",
            tags: ["#Swift", "Code Review", "swift", "  #Release  "],
            expectedNote: nil,
            expectedTags: nil,
            enforceBaseline: true
        )
        let updated = try XCTUnwrap(state.items.first)
        XCTAssertEqual(updated.note, "Keep for Friday release")
        XCTAssertEqual(updated.tags, ["swift", "code-review", "release"])
        XCTAssertEqual(updated.copiedAt, copiedAt)
        XCTAssertEqual(updated.source.bundleIdentifier, "com.example.notes")
        XCTAssertFalse(updated.isPinned, "Annotating a recent item must never silently pin it")
        XCTAssertTrue(updated.isRecent)

        // Baseline conflict check blocks stale overwrites.
        XCTAssertThrowsError(
            try state.updateAnnotations(
                original.id,
                note: "Stale write",
                tags: nil,
                expectedNote: nil,
                expectedTags: nil,
                enforceBaseline: true
            )
        ) { error in
            XCTAssertEqual(error as? LibraryError, .annotationConflict)
        }

        // Consecutive identical user copy preserves note and tags while refreshing copy time.
        let recopy = ClipboardItem(
            copiedAt: now,
            source: .init(bundleIdentifier: "com.example.notes", name: "Notes", confidence: .established),
            kind: .text,
            textPreview: "Release checklist",
            payloadByteCount: 24,
            fingerprint: "fp-checklist"
        )
        let ingestResult = try state.ingest(recopy, now: now)
        XCTAssertFalse(ingestResult.inserted)
        XCTAssertEqual(state.items.first?.note, "Keep for Friday release")
        XCTAssertEqual(state.items.first?.tags, ["swift", "code-review", "release"])
        XCTAssertEqual(state.items.first?.copiedAt, now)

        // Exact #tag search matches tags only, not text containing `#swift`.
        let mentionOnly = ClipboardItem(copiedAt: now.addingTimeInterval(-10), kind: .text, textPreview: "Talking about #swift in prose", payloadByteCount: 20, fingerprint: "fp-prose")
        state.items.append(mentionOnly)
        XCTAssertEqual(state.search("#swift").map(\.id), [original.id])
        XCTAssertEqual(state.search("#SWIFT").map(\.id), [original.id])
        XCTAssertEqual(Set(state.search("Friday").map(\.id)), [original.id])
    }

    func testSnippetsLifecycleBoundsRAMOnlyPersistenceAndDeleteAll() throws {
        var settings = Settings()
        settings.retention = .ramOnly
        var state = LibraryState(items: [item("unsaved recent")], settings: settings)
        let created = try state.createSnippet(title: "  Standup  ", body: "Date: {{date}}\n", now: now)
        XCTAssertEqual(created.title, "Standup")
        XCTAssertEqual(created.body, "Date: {{date}}\n")
        XCTAssertEqual(state.effectiveSnippets.count, 1)

        // RAM-only persistentSnapshot retains snippets while dropping unsaved recent items.
        let persisted = state.persistentSnapshot()
        XCTAssertTrue(persisted.items.isEmpty)
        XCTAssertEqual(persisted.effectiveSnippets, [created])

        // Update enforces baseline updatedAt when provided.
        let updated = try state.updateSnippet(created.id, title: "Standup v2", body: "Hi {{time}}", now: now.addingTimeInterval(60), expectedUpdatedAt: created.updatedAt)
        XCTAssertEqual(updated.title, "Standup v2")
        XCTAssertThrowsError(try state.updateSnippet(created.id, title: "Stale", body: "Body", now: now.addingTimeInterval(120), expectedUpdatedAt: created.updatedAt)) { error in
            XCTAssertEqual(error as? LibraryError, .annotationConflict)
        }

        // Invalid title/body rejected.
        XCTAssertThrowsError(try state.createSnippet(title: "   ", body: "ok", now: now)) { XCTAssertEqual($0 as? LibraryError, .invalidSnippet) }
        XCTAssertThrowsError(try state.createSnippet(title: String(repeating: "t", count: 121), body: "ok", now: now)) { XCTAssertEqual($0 as? LibraryError, .invalidSnippet) }
        XCTAssertThrowsError(try state.createSnippet(title: "ok", body: String(repeating: "b", count: 16_385), now: now)) { XCTAssertEqual($0 as? LibraryError, .invalidSnippet) }

        // deleteAll clears snippets along with items and stacks.
        _ = state.deleteAll()
        XCTAssertNil(state.snippets)
        XCTAssertTrue(state.effectiveSnippets.isEmpty)
    }

    func testDeleteStackAndSetMembershipsReconcileAllReleasedYoungItemsInBatch() throws {
        // C1 regression: releasing multiple still-young cleared items via deleteStack or
        // setMemberships must preserve ALL eligible items instead of deleting items 2..N
        // when enforceRetention runs per-item mid-loop.
        var state = LibraryState()
        let items = (0..<25).map { idx in
            ClipboardItem(
                copiedAt: now.addingTimeInterval(Double(-idx * 10)),
                kind: .text,
                textPreview: "young-item-\(idx)",
                payloadByteCount: 16,
                fingerprint: "fp-young-\(idx)"
            )
        }
        state.items = items
        let stack = try state.createStack(name: "Release Batch", itemIDs: items.reversed().map(\.id))
        _ = state.clearRecent()
        XCTAssertTrue(state.items.allSatisfy { !$0.isRecent })

        // Preview count must match actual post-delete state (zero young items lost).
        var simulated = state
        let simulatedRemoved = simulated.deleteStack(stack, now: now)
        XCTAssertTrue(simulatedRemoved.isEmpty)

        let removed = state.deleteStack(stack, now: now)
        XCTAssertTrue(removed.isEmpty, "No still-young item should be deleted when its stack is removed")
        XCTAssertEqual(state.items.count, 25)
        XCTAssertTrue(state.items.allSatisfy(\.isRecent))
        XCTAssertEqual(state, simulated)

        // Same invariant for setMemberships releasing a subset of still-young cleared items.
        let stack2 = try state.createStack(name: "Subset Batch", itemIDs: items.map(\.id))
        _ = state.clearRecent()
        let keepOnlyFirstFive = items.prefix(5).map { StackMembership(itemID: $0.id) }
        let removedBySet = try state.setMemberships(stack2, memberships: keepOnlyFirstFive, now: now)
        XCTAssertTrue(removedBySet.isEmpty)
        XCTAssertEqual(state.items.count, 25)
        let releasedIDs = Set(items.dropFirst(5).map(\.id))
        XCTAssertTrue(state.items.filter { releasedIDs.contains($0.id) }.allSatisfy(\.isRecent))
    }

    func testTextPreviewAndSearchTextAreBoundedInUTF8BytesForMultibyteScalars() {
        // 4-byte emoji (500 characters = 2,000 UTF-8 bytes) and combining-mark cluster.
        let emoji = String(repeating: "🎉", count: 5_000)
        let item = ClipboardItem(copiedAt: now, kind: .text, textPreview: emoji, searchText: emoji, payloadByteCount: emoji.utf8.count, fingerprint: "fp-emoji")
        XCTAssertLessThanOrEqual(item.textPreview.utf8.count, ClipboardItem.maxTextPreviewUTF8Bytes)
        XCTAssertLessThanOrEqual(item.searchText.utf8.count, ClipboardItem.maxSearchTextUTF8Bytes)
        XCTAssertEqual(item.searchTextTruncated, true)
        XCTAssertTrue(item.mayNeedFullPayloadSearch)

        // Short ASCII does not trigger full-payload search fallback.
        let short = ClipboardItem(copiedAt: now, kind: .text, textPreview: "short ascii", searchText: "short ascii", payloadByteCount: 11, fingerprint: "fp-short")
        XCTAssertNil(short.searchTextTruncated)
        XCTAssertFalse(short.mayNeedFullPayloadSearch)
    }

    func testPlainSearchIgnoresBundleIDAndKindRawValueWhileHexColorMatchesHexClips() throws {
        var state = LibraryState()
        let safariItem = ClipboardItem(
            copiedAt: now,
            source: .init(bundleIdentifier: "com.apple.Safari", name: "Safari", confidence: .inferred),
            kind: .text,
            textPreview: "meeting notes",
            payloadByteCount: 13,
            fingerprint: "fp-safari"
        )
        let hexItem = ClipboardItem(
            copiedAt: now.addingTimeInterval(-5),
            kind: .text,
            textPreview: "#FF5733",
            payloadByteCount: 7,
            fingerprint: "fp-hex"
        )
        var taggedItem = ClipboardItem(
            copiedAt: now.addingTimeInterval(-10),
            kind: .text,
            textPreview: "brand palette",
            payloadByteCount: 13,
            fingerprint: "fp-tagged"
        )
        taggedItem.tags = ["ff5733"]
        state.items = [safariItem, hexItem, taggedItem]

        // Bundle ID ("apple") and internal kind rawValue ("text") must not pollute plain search.
        XCTAssertTrue(state.search("apple").isEmpty)
        XCTAssertTrue(state.search("text").isEmpty)
        XCTAssertEqual(state.search("Safari").map(\.id), [safariItem.id])

        // Literal HEX color query finds both exact tag matches and hex color clips.
        XCTAssertEqual(Set(state.search("#FF5733").map(\.id)), Set([hexItem.id, taggedItem.id]))
    }

    func testClearRecentAndRetentionClearDanglingLastUserCopyID() throws {
        var state = LibraryState()
        let old = ClipboardItem(copiedAt: now.addingTimeInterval(-90_000), kind: .text, textPreview: "old", payloadByteCount: 3, fingerprint: "fp-old")
        _ = try state.ingest(old, now: old.copiedAt)
        XCTAssertEqual(state.lastUserCopyID, old.id)
        _ = state.enforceRetention(now: now)
        XCTAssertNil(state.lastUserCopyID)

        let fresh = ClipboardItem(copiedAt: now, kind: .text, textPreview: "fresh", payloadByteCount: 5, fingerprint: "fp-fresh")
        _ = try state.ingest(fresh, now: now)
        XCTAssertEqual(state.lastUserCopyID, fresh.id)
        _ = state.clearRecent()
        XCTAssertNil(state.lastUserCopyID)
    }
}
