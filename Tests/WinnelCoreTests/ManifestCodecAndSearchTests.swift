import XCTest
import Foundation
@testable import WinnelCore

final class ManifestCodecAndSearchTests: XCTestCase {
    func testBinaryManifestRoundTripAndFormatHeader() throws {
        let now = Date(timeIntervalSince1970: 1_735_000_000)
        var settings = Settings()
        settings.onboardingComplete = true
        settings.retention = .ninetyDays
        settings.recentLimit = 5_000
        settings.deduplicationMode = .moveExistingToTop
        settings.directPasteMode = .safeTargets
        settings.directPasteAllowlist = ["com.apple.TextEdit"]
        settings.directPasteDenylist = ["com.apple.Terminal"]
        settings.plainTextByDefault = true
        settings.interfaceTextSize = .comfortable
        settings.palettePresentation = .list
        settings.skippedCaptureKinds = [.image]

        let item = ClipboardItem(
            copiedAt: now,
            source: .init(bundleIdentifier: "com.apple.Safari", name: "Safari", confidence: .established),
            kind: .text,
            textPreview: "Café Straße İstanbul 🚀",
            searchText: "Café\n\tStraße   İstanbul 🚀",
            payloadByteCount: 64,
            fingerprint: "fp-unicode",
            isPinned: true,
            isRecent: true,
            title: "Release Checklist 👨‍👩‍👧‍👦",
            note: "Multi-line\nnote",
            tags: ["release", "café"],
            copyCount: 3,
            occurrenceRevision: 2
        )
        XCTAssertEqual(item.searchText, "Café\n\tStraße   İstanbul 🚀")
        // Verify leading U+FEFF (BOM) round-trips verbatim across every string field (never stripped by String(bytes:encoding:.utf8)).
        let bomItem = ClipboardItem(
            copiedAt: now,
            source: .init(bundleIdentifier: "com.test.bom", name: "\u{FEFF} BOM App", confidence: .established),
            kind: .text,
            textPreview: "\u{FEFF} BOM Preview",
            searchText: "\u{FEFF} BOM Search",
            payloadByteCount: 20,
            fingerprint: "fp-bom",
            title: "\u{FEFF} BOM Title",
            note: "\u{FEFF} BOM Note"
        )
        let snippet = SavedSnippet(title: "\u{FEFF} Standup", body: "\u{FEFF}\nToday: {{date}}", folder: "\u{FEFF} Daily", createdAt: now, updatedAt: now)
        let stack = SavedStack(name: "\u{FEFF} Sprint 1", memberships: [.init(itemID: item.id, associatedURL: "https://example.invalid/s1")])
        let state = LibraryState(items: [item, bomItem], stacks: [stack], settings: settings, snippets: [snippet], lastUserCopyID: item.id)

        let encoded = try ManifestCodec.encode(state)
        XCTAssertTrue(ManifestCodec.isBinaryManifest(encoded))
        XCTAssertEqual(encoded.prefix(5), Data([0x57, 0x4E, 0x4C, 0x4D, ManifestCodec.binaryFormatVersion]))

        let decoded = try ManifestCodec.decode(encoded)
        XCTAssertEqual(decoded, state)
        XCTAssertEqual(decoded.snippets?.first?.title, "\u{FEFF} Standup")
        XCTAssertEqual(decoded.snippets?.first?.body, "\u{FEFF}\nToday: {{date}}")
        XCTAssertTrue(decoded.hasValidWave1Metadata())

        // Non-finite dates must be rejected by encode (writer and reader agree on validity).
        var badDateState = LibraryState()
        badDateState.settings.pauseUntil = Date(timeIntervalSinceReferenceDate: .nan)
        XCTAssertThrowsError(try ManifestCodec.encode(badDateState)) { error in
            XCTAssertEqual(error as? ManifestCodecError, .corruptData)
        }
    }

    func testVersionFirstDecodeRejectsFutureVersionsAndCorruptInputs() throws {
        // Future JSON schema with unknown enum case must report .unsupportedVersion (not .corruptData).
        let futureJSON = Data(#"{"schemaVersion":5,"settings":{"retention":"tenYears"}}"#.utf8)
        XCTAssertThrowsError(try ManifestCodec.decode(futureJSON)) { error in
            XCTAssertEqual(error as? ManifestCodecError, .unsupportedVersion)
        }

        // Future binary header byte (WNLM\x06) must report .unsupportedVersion.
        let futureBinaryHeader = Data([0x57, 0x4E, 0x4C, 0x4D, 0x06]) + Data("bplist00".utf8)
        XCTAssertThrowsError(try ManifestCodec.decode(futureBinaryHeader)) { error in
            XCTAssertEqual(error as? ManifestCodecError, .unsupportedVersion)
        }

        // Frozen immutable WNLM\x02 (UInt16 item flags) byte fixture produced under the c2ffbc6
        // format (independent of the current WNLM\x05 encoder) must remain decodable verbatim.
        let frozenV2Base64 = "V05MTQIAAAACAAAAAAAJAAAJAAAAAC0AAAkAAAABAAAAAAD0A4CAgAqAgID6AQAAAAAAAAAAAAABERERESIiMzNERFVVVVVVVQEADxEREREiIjMzRERVVVVVVVVBxYIUQAAAAAABQAVmcC12Mg5MZWdhY3kgdjIgaXRlbQ5MZWdhY3kgdjIgaXRlbRFjb20uZXhhbXBsZS5ub3RlcwVOb3RlcwAA"
        let frozenV2Data = try XCTUnwrap(Data(base64Encoded: frozenV2Base64))
        XCTAssertEqual(frozenV2Data.prefix(5), Data([0x57, 0x4E, 0x4C, 0x4D, 0x02]))
        XCTAssertTrue(ManifestCodec.isBinaryManifest(frozenV2Data))
        let decodedLegacyV2 = try ManifestCodec.decode(frozenV2Data)
        XCTAssertEqual(decodedLegacyV2.items.count, 1)
        XCTAssertEqual(decodedLegacyV2.items[0].id, UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        XCTAssertEqual(decodedLegacyV2.lastUserCopyID, UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        XCTAssertEqual(decodedLegacyV2.items[0].textPreview, "Legacy v2 item")
        XCTAssertEqual(decodedLegacyV2.items[0].source.bundleIdentifier, "com.example.notes")
        XCTAssertTrue(decodedLegacyV2.items[0].isPinned)

        // WNLM\x03 (UInt32 flags, schema 2) and WNLM\x04 (schema 3) must round-trip cleanly alongside WNLM\x05.
        let v3State = LibraryState(schemaVersion: 2, items: decodedLegacyV2.items, stacks: [], settings: Settings(), lastUserCopyID: decodedLegacyV2.lastUserCopyID)
        let v3Data = try ManifestCodec.encode(v3State, formatVersion: ManifestCodec.binaryFormatVersionV3)
        XCTAssertEqual(v3Data.prefix(5), Data([0x57, 0x4E, 0x4C, 0x4D, 0x03]))
        XCTAssertTrue(ManifestCodec.isBinaryManifest(v3Data))
        let decodedV3 = try ManifestCodec.decode(v3Data)
        XCTAssertEqual(decodedV3.schemaVersion, 2)
        XCTAssertEqual(decodedV3.items.count, 1)

        let v4State = LibraryState(schemaVersion: 3, items: decodedLegacyV2.items, stacks: [], settings: Settings(), lastUserCopyID: decodedLegacyV2.lastUserCopyID)
        let v4Data = try ManifestCodec.encode(v4State, formatVersion: ManifestCodec.binaryFormatVersionV4)
        XCTAssertEqual(v4Data.prefix(5), Data([0x57, 0x4E, 0x4C, 0x4D, 0x04]))
        XCTAssertTrue(ManifestCodec.isBinaryManifest(v4Data))
        let decodedV4 = try ManifestCodec.decode(v4Data)
        XCTAssertEqual(decodedV4.schemaVersion, 3)
        XCTAssertEqual(decodedV4.items.count, 1)

        // Binary WNLM\x02 containing schemaVersion 5 in header must report .unsupportedVersion.
        let futureBinarySchema = Data([0x57, 0x4E, 0x4C, 0x4D, 0x02, 0x00, 0x00, 0x00, 0x05])
        XCTAssertThrowsError(try ManifestCodec.decode(futureBinarySchema)) { error in
            XCTAssertEqual(error as? ManifestCodecError, .unsupportedVersion)
        }

        // Format/schema mismatch (WNLM\x02 claiming schema 3, WNLM\x04 claiming schema 2, WNLM\x05 claiming schema 3) must report .corruptData.
        let mismatchV2Schema3 = Data([0x57, 0x4E, 0x4C, 0x4D, 0x02, 0x00, 0x00, 0x00, 0x03])
        XCTAssertThrowsError(try ManifestCodec.decode(mismatchV2Schema3)) { error in
            XCTAssertEqual(error as? ManifestCodecError, .corruptData)
        }
        let mismatchV4Schema2 = Data([0x57, 0x4E, 0x4C, 0x4D, 0x04, 0x00, 0x00, 0x00, 0x02])
        XCTAssertThrowsError(try ManifestCodec.decode(mismatchV4Schema2)) { error in
            XCTAssertEqual(error as? ManifestCodecError, .corruptData)
        }
        let mismatchV5Schema3 = Data([0x57, 0x4E, 0x4C, 0x4D, 0x05, 0x00, 0x00, 0x00, 0x03])
        XCTAssertThrowsError(try ManifestCodec.decode(mismatchV5Schema3)) { error in
            XCTAssertEqual(error as? ManifestCodecError, .corruptData)
        }

        // Valid encoded manifest with trailing garbage or truncation must report .corruptData.
        let validBinary = try ManifestCodec.encode(LibraryState())
        var withTrailing = validBinary
        withTrailing.append(0x00)
        XCTAssertThrowsError(try ManifestCodec.decode(withTrailing)) { error in
            XCTAssertEqual(error as? ManifestCodecError, .corruptData)
        }
        for cut in stride(from: 1, to: validBinary.count, by: max(1, validBinary.count / 12)) {
            XCTAssertThrowsError(try ManifestCodec.decode(Data(validBinary.prefix(cut))), "Truncation at \(cut) must fail") { error in
                XCTAssertEqual(error as? ManifestCodecError, .corruptData)
            }
        }

        // Corrupt / truncated / overflow inputs must report .corruptData.
        for bad in [
            Data(),
            Data([0x57, 0x4E, 0x4C, 0x4D]),
            Data([0x57, 0x4E, 0x4C, 0x4D, 0x02, 0x00, 0x00, 0x00, 0x02, 0xFF]),
            Data([0x57, 0x4E, 0x4C, 0x4D, 0x02, 0x00, 0x00, 0x00, 0x02]) + Data(repeating: 0xFF, count: 16),
            Data("not json".utf8),
            Data("{}".utf8)
        ] {
            XCTAssertThrowsError(try ManifestCodec.decode(bad)) { error in
                XCTAssertEqual(error as? ManifestCodecError, .corruptData)
            }
        }
    }

    func testRetention30And90DaysAndDeduplicationMoveExistingToTop() throws {
        XCTAssertEqual(Retention.thirtyDays.duration, 30 * 86_400)
        XCTAssertEqual(Retention.ninetyDays.duration, 90 * 86_400)

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var state = LibraryState()
        state.settings.retention = .ninetyDays
        state.settings.deduplicationMode = .moveExistingToTop

        let itemA = ClipboardItem(copiedAt: base, source: .init(name: "AppA"), kind: .text, textPreview: "alpha", payloadByteCount: 5, fingerprint: "fp-a")
        let itemB = ClipboardItem(copiedAt: base.addingTimeInterval(10), source: .init(name: "AppB"), kind: .text, textPreview: "beta", payloadByteCount: 4, fingerprint: "fp-b")
        let pinnedC = ClipboardItem(copiedAt: base.addingTimeInterval(20), source: .init(name: "AppC"), kind: .text, textPreview: "gamma", payloadByteCount: 5, fingerprint: "fp-c", isPinned: true, isRecent: true)

        _ = try state.ingest(itemA, now: base)
        _ = try state.ingest(itemB, now: base.addingTimeInterval(10))
        _ = try state.ingest(pinnedC, now: base.addingTimeInterval(20))

        // Non-consecutive duplicate of unsaved recent itemA moves itemA to top, increments copyCount & occurrenceRevision.
        let dupA = ClipboardItem(copiedAt: base.addingTimeInterval(30), source: .init(name: "AppA2"), kind: .text, textPreview: "alpha", payloadByteCount: 5, fingerprint: "fp-a")
        let resA = try state.ingest(dupA, now: base.addingTimeInterval(30))
        XCTAssertFalse(resA.inserted)
        XCTAssertEqual(resA.itemID, itemA.id)
        XCTAssertEqual(state.lastUserCopyID, itemA.id)
        let refreshedA = try XCTUnwrap(state.items.first { $0.id == itemA.id })
        XCTAssertEqual(refreshedA.copiedAt, base.addingTimeInterval(30))
        XCTAssertEqual(refreshedA.source.name, "AppA2")
        XCTAssertEqual(refreshedA.effectiveCopyCount, 2)
        XCTAssertEqual(refreshedA.effectiveOccurrenceRevision, 1)

        // Same-second duplicate recopy is still distinguished by occurrenceRevision for clearRecent / deleteIfUnchanged!
        let snapshotBeforeRecopy = refreshedA.occurrenceToken
        let sameSecondDupA = ClipboardItem(copiedAt: base.addingTimeInterval(30), source: .init(name: "AppA3"), kind: .text, textPreview: "alpha", payloadByteCount: 5, fingerprint: "fp-a")
        _ = try state.ingest(sameSecondDupA, now: base.addingTimeInterval(30))
        let refreshedA2 = try XCTUnwrap(state.items.first { $0.id == itemA.id })
        XCTAssertEqual(refreshedA2.effectiveOccurrenceRevision, 2)
        XCTAssertNotEqual(refreshedA2.occurrenceToken, snapshotBeforeRecopy)
        XCTAssertTrue(state.clearRecent(matching: [snapshotBeforeRecopy]).isEmpty, "Old occurrence token must not clear a same-second recopy")
        XCTAssertFalse(state.deleteIfUnchanged(snapshotBeforeRecopy))
        XCTAssertTrue(state.items.contains(where: { $0.id == itemA.id }))

        // Non-consecutive duplicate of a PINNED item does NOT mutate the saved pinned record; it creates a fresh recent item instead.
        let dupC = ClipboardItem(copiedAt: base.addingTimeInterval(40), source: .init(name: "AppC2"), kind: .text, textPreview: "gamma", payloadByteCount: 5, fingerprint: "fp-c")
        let resC = try state.ingest(dupC, now: base.addingTimeInterval(40))
        XCTAssertTrue(resC.inserted)
        XCTAssertNotEqual(resC.itemID, pinnedC.id)
        let untouchedPin = try XCTUnwrap(state.items.first { $0.id == pinnedC.id })
        XCTAssertEqual(untouchedPin.copiedAt, base.addingTimeInterval(20))
        XCTAssertEqual(untouchedPin.source.name, "AppC")

        // Consecutive duplicate of a PINNED item ALSO never mutates the saved pinned record (preserving RAM-only privacy).
        var ramState = LibraryState()
        ramState.settings.retention = .ramOnly
        let savedCopy = ClipboardItem(copiedAt: base, source: .init(name: "Orig"), kind: .text, textPreview: "secret", payloadByteCount: 6, fingerprint: "fp-pin", isPinned: true, isRecent: true)
        _ = try ramState.ingest(savedCopy, now: base)
        let ramBeforePersist = ramState.persistentSnapshot()
        let dupSaved = ClipboardItem(copiedAt: base.addingTimeInterval(5), source: .init(name: "Other"), kind: .text, textPreview: "secret", payloadByteCount: 6, fingerprint: "fp-pin")
        let ramRes = try ramState.ingest(dupSaved, now: base.addingTimeInterval(5))
        XCTAssertTrue(ramRes.inserted, "Consecutive recopy of a pinned item must insert an unsaved recent entry instead of mutating the pin")
        XCTAssertEqual(ramState.persistentSnapshot(), ramBeforePersist, "RAM-only recopy of a pinned item must not alter persisted snapshot")

        // Equal-timestamp captures with recentLimit = 1 keep the newly accepted capture instead of discarding it.
        var eqState = LibraryState()
        eqState.settings.recentLimit = 1
        let eq1 = ClipboardItem(copiedAt: base, kind: .text, textPreview: "first", payloadByteCount: 5, fingerprint: "fp-eq1")
        let eq2 = ClipboardItem(copiedAt: base, kind: .text, textPreview: "second", payloadByteCount: 6, fingerprint: "fp-eq2")
        _ = try eqState.ingest(eq1, now: base)
        let eqRes = try eqState.ingest(eq2, now: base)
        XCTAssertTrue(eqRes.inserted)
        XCTAssertEqual(eqState.items.map(\.id), [eq2.id], "Newly ingested item must survive equal-timestamp recentLimit=1 retention")

        // Exhausted occurrenceRevision inserts fresh UUID instead of trapping or wrapping.
        var maxRevState = LibraryState()
        let maxed = ClipboardItem(copiedAt: base, kind: .text, textPreview: "max", payloadByteCount: 3, fingerprint: "fp-max", occurrenceRevision: Int.max - 1)
        _ = try maxRevState.ingest(maxed, now: base)
        let dupMax = ClipboardItem(copiedAt: base.addingTimeInterval(1), kind: .text, textPreview: "max", payloadByteCount: 3, fingerprint: "fp-max")
        let maxRes = try maxRevState.ingest(dupMax, now: base.addingTimeInterval(1))
        XCTAssertTrue(maxRes.inserted)
        XCTAssertNotEqual(maxRes.itemID, maxed.id)

        // 30-day vs 90-day retention checks.
        let day45 = base.addingTimeInterval(45 * 86_400)
        XCTAssertTrue(state.enforceRetention(now: day45).isEmpty, "90-day retention keeps 45-day-old items")
        state.settings.retention = .thirtyDays
        let removedAt30 = state.enforceRetention(now: day45)
        XCTAssertTrue(removedAt30.contains(itemA.id))
        XCTAssertFalse(removedAt30.contains(pinnedC.id), "Pinned item survives 30-day expiration")
    }

    func testItemTitleValidationAndExportBackwardCompatibility() throws {
        XCTAssertEqual(try ClipboardAnnotationPolicy.normalizeTitle("  My Title 👨‍👩‍👧‍👦  "), "My Title 👨‍👩‍👧‍👦")
        XCTAssertNil(try ClipboardAnnotationPolicy.normalizeTitle("   "))
        XCTAssertThrowsError(try ClipboardAnnotationPolicy.normalizeTitle("Line1\nLine2"))
        XCTAssertThrowsError(try ClipboardAnnotationPolicy.normalizeTitle("Bad\u{0007}Bell"))
        XCTAssertThrowsError(try ClipboardAnnotationPolicy.normalizeTitle(String(repeating: "x", count: 121)))

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("Body text".utf8))])
        let untitled = ClipboardItem(copiedAt: now, kind: .text, textPreview: "Body text", payloadByteCount: payload.byteCount, fingerprint: payload.fingerprint)
        let docUntitled = try ExportBuilder.make(entries: [.init(item: untitled, payload: payload)], title: "Export", format: .json, includeAnnotations: true)
        let jsonUntitled = try XCTUnwrap(JSONSerialization.jsonObject(with: docUntitled.content) as? [String: Any])
        let untitledItems = try XCTUnwrap(jsonUntitled["items"] as? [[String: Any]])
        XCTAssertNil(untitledItems.first?["title"], "Untitled item must omit item title key in schema v1 JSON")

        let titled = ClipboardItem(copiedAt: now, kind: .text, textPreview: "Body text", payloadByteCount: payload.byteCount, fingerprint: payload.fingerprint, title: "API Endpoint")
        let docTitledJSON = try ExportBuilder.make(entries: [.init(item: titled, payload: payload)], title: "Export", format: .json, includeAnnotations: true)
        XCTAssertTrue(String(decoding: docTitledJSON.content, as: UTF8.self).contains("\"title\" : \"API Endpoint\""))
        let docTitledMD = try ExportBuilder.make(entries: [.init(item: titled, payload: payload)], title: "Export", format: .markdown, includeAnnotations: true)
        XCTAssertTrue(String(decoding: docTitledMD.content, as: UTF8.self).contains("## API Endpoint"))
        let docNoAnnot = try ExportBuilder.make(entries: [.init(item: titled, payload: payload)], title: "Export", format: .json, includeAnnotations: false)
        XCTAssertFalse(String(decoding: docNoAnnot.content, as: UTF8.self).contains("API Endpoint"))
    }

    func testSearchEngineOperatorsRankingDiacriticsFuzzyAndUnicodeHighlights() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let jan10 = cal.date(from: DateComponents(year: 2026, month: 1, day: 10, hour: 12))!
        let jan12 = cal.date(from: DateComponents(year: 2026, month: 1, day: 12, hour: 12))!
        let jan15 = cal.date(from: DateComponents(year: 2026, month: 1, day: 15, hour: 12))!

        let titledOld = ClipboardItem(
            copiedAt: jan10,
            source: .init(bundleIdentifier: "com.apple.Safari", name: "Safari"),
            kind: .url,
            textPreview: "https://example.com:8080/docs",
            payloadByteCount: 29,
            fingerprint: "fp-1",
            isPinned: true,
            title: "Café Release Notes",
            note: "Ship checklist",
            tags: ["work", "release"]
        )
        let bodyNew = ClipboardItem(
            copiedAt: jan15,
            source: .init(bundleIdentifier: "com.microsoft.VSCode", name: "Visual Studio Code"),
            kind: .text,
            textPreview: "Some preamble line",
            searchText: "Some preamble line with release notes buried in body and type:module at 12:30",
            payloadByteCount: 80,
            fingerprint: "fp-2"
        )
        let hexColor = ClipboardItem(
            copiedAt: jan12,
            source: .init(bundleIdentifier: "com.apple.Safari", name: "Safari"),
            kind: .text,
            textPreview: "#FF5733",
            payloadByteCount: 7,
            fingerprint: "fp-3"
        )
        let stack = SavedStack(name: "Launch Sprint", memberships: [.init(itemID: titledOld.id)])
        let items = [titledOld, bodyNew, hexColor]

        // Ranking: Title match (`titledOld`, Jan 10) outranks newer body-only match (`bodyNew`, Jan 15).
        let ranked = SearchEngine.search(query: "release notes", items: items, stacks: [stack], calendar: cal)
        XCTAssertEqual(ranked.map(\.id), [titledOld.id, bodyNew.id])

        // Diacritic-insensitive search: `cafe` matches `Café`.
        XCTAssertEqual(SearchEngine.search(query: "cafe", items: items, stacks: [stack], calendar: cal).map(\.id), [titledOld.id])

        // Structured operators (including quoted app name, date range, has:, is:, stack:, type:, tag:).
        XCTAssertEqual(SearchEngine.search(query: #"app:"Visual Studio Code""#, items: items, stacks: [stack], calendar: cal).map(\.id), [bodyNew.id])
        XCTAssertEqual(SearchEngine.search(query: "type:link is:pinned has:note has:title stack:Launch", items: items, stacks: [stack], calendar: cal).map(\.id), [titledOld.id])
        XCTAssertEqual(SearchEngine.search(query: "after:2026-01-11 before:2026-01-14", items: items, stacks: [stack], calendar: cal).map(\.id), [hexColor.id])
        XCTAssertEqual(SearchEngine.search(query: "#work", items: items, stacks: [stack], calendar: cal).map(\.id), [titledOld.id])
        XCTAssertEqual(SearchEngine.search(query: "#FF5733", items: items, stacks: [stack], calendar: cal).map(\.id), [hexColor.id])

        // Unknown colon prefixes remain literal text (URLs, timestamps, JSON/package snippets).
        XCTAssertEqual(SearchEngine.search(query: "https://example.com:8080", items: items, stacks: [stack], calendar: cal).map(\.id), [titledOld.id])
        XCTAssertEqual(SearchEngine.search(query: "12:30 type:module", items: items, stacks: [stack], calendar: cal).map(\.id), [bodyNew.id])

        // Bounded multi-start fuzzy matching works even after an early decoy letter (`r --- Release Notes`).
        XCTAssertEqual(SearchEngine.search(query: "relnot", items: items, stacks: [stack], calendar: cal).map(\.id), [titledOld.id])
        let decoyTitle = ClipboardItem(copiedAt: jan15, kind: .text, textPreview: "r -------------------------- Release Notes", payloadByteCount: 42, fingerprint: "fp-decoy")
        XCTAssertEqual(SearchEngine.search(query: "relnot", items: [decoyTitle], stacks: [], calendar: cal).map(\.id), [decoyTitle.id])

        // ZWNJ (U+200C) and combining marks (U+20D0) fall back to Foundation rather than missing matches.
        let zwnjItem = ClipboardItem(copiedAt: jan15, kind: .text, textPreview: "example\u{200C}.com and a\u{20D0}b", payloadByteCount: 30, fingerprint: "fp-zwnj")
        XCTAssertEqual(SearchEngine.search(query: "example.com", items: [zwnjItem], stacks: [], calendar: cal).map(\.id), [zwnjItem.id])
        XCTAssertEqual(SearchEngine.search(query: "ab", items: [zwnjItem], stacks: [], calendar: cal).map(\.id), [zwnjItem.id])

        // Literal double-space quoted phrase and unknown prefix:"quoted" remain exact verbatim matches.
        let literalItem = ClipboardItem(copiedAt: jan15, kind: .text, textPreview: "head", searchText: "head " + String(repeating: ".", count: 550) + #" red  green field:"alpha beta""#, payloadByteCount: 600, fingerprint: "fp-lit")
        XCTAssertEqual(SearchEngine.search(query: #""red  green""#, items: [literalItem], stacks: [], calendar: cal).map(\.id), [literalItem.id])
        XCTAssertEqual(SearchEngine.search(query: #"field:"alpha beta""#, items: [literalItem], stacks: [], calendar: cal).map(\.id), [literalItem.id])

        // Non-Gregorian user calendar still parses ISO YYYY-MM-DD dates in Gregorian.
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = TimeZone(secondsFromGMT: 0)!
        XCTAssertEqual(SearchEngine.search(query: "after:2026-01-11 before:2026-01-14", items: items, stacks: [stack], calendar: buddhist).map(\.id), [hexColor.id])
        let longNoisyBody = ClipboardItem(
            copiedAt: jan15,
            kind: .text,
            textPreview: "unrelated short preview",
            searchText: "unrelated short preview " + String(repeating: "x", count: 500) + " r e l n o t",
            payloadByteCount: 600,
            fingerprint: "fp-noise"
        )
        XCTAssertTrue(SearchEngine.search(query: "relnot", items: [longNoisyBody], stacks: [], calendar: cal).isEmpty, "Fuzzy matching must stay restricted to short fields")

        // Unicode length-changing highlight ranges (`ß` vs `ss`, `İ` vs `i`) never crash and produce valid indices.
        let german = "Große Straße und Café in İstanbul"
        let ranges = SearchEngine.highlightRanges(in: german, terms: ["strasse", "cafe", "istanbul"])
        XCTAssertEqual(ranges.count, 3)
        XCTAssertEqual(String(german[ranges[0]]), "Straße")
        XCTAssertEqual(String(german[ranges[1]]), "Café")
        XCTAssertEqual(String(german[ranges[2]]), "İstanbul")
    }
}
