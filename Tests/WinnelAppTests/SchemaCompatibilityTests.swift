import Foundation
import XCTest
import AppKit
@testable import WinnelApp
import WinnelCore
import WinnelStorage

private actor RecoverableSchemaKeys: VaultKeyProvider {
    private let bytes = Data(repeating: 0x57, count: 32)
    private var available = true
    private var requests = 0
    func key(createIfMissing: Bool) -> Data? { requests += 1; return available ? bytes : nil }
    func setAvailable(_ value: Bool) { available = value }
    func requestCount() -> Int { requests }
    func resetRequestCount() { requests = 0 }
}

final class SchemaCompatibilityTests: XCTestCase, @unchecked Sendable {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("winnel-schema-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func fixture(schemaVersion: Int = 1) -> (LibraryState, ClipPayload) {
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("Synthetic schema fixture".utf8)), .init(type: "public.rtf", data: Data("{\\rtf1 Synthetic schema fixture}".utf8))])
        let item = ClipboardItem(copiedAt: Date(timeIntervalSince1970: 1_700_000_000), source: .init(bundleIdentifier: "synthetic.schema", name: "Synthetic Source", confidence: .inferred), kind: .richText, textPreview: "Synthetic schema fixture", payloadByteCount: payload.byteCount, fingerprint: payload.fingerprint, isPinned: true, isRecent: false)
        var settings = Settings()
        // Pin shipped v0.1.0–v0.1.2 default shortcuts so compatibility tests continue exercising legacy manifests.
        settings.paletteShortcutKeyCode = 49
        settings.paletteShortcutModifiers = 768
        settings.nextShortcutKeyCode = 45
        settings.nextShortcutModifiers = 768
        settings.captureEnabled = true
        settings.capturePaused = true
        settings.excludedBundleIdentifiers = ["synthetic.excluded"]
        let stack = SavedStack(name: "Synthetic saved stack", memberships: [.init(itemID: item.id, associatedURL: "https://example.invalid/schema")])
        return (.init(schemaVersion: schemaVersion, items: [item], stacks: [stack], settings: settings, lastUserCopyID: item.id), payload)
    }

    private func initialV1Manifest(_ state: LibraryState) throws -> Data {
        // The initial v1 schema shape predates optional capturePaused and later optional UI/rule keys.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
        var settings = try XCTUnwrap(object["settings"] as? [String: Any])
        XCTAssertNotNil(settings.removeValue(forKey: "capturePaused"))
        for optionalKey in ["skippedCaptureKinds", "showFloatingQueueCard", "openPaletteAtPointer"] {
            XCTAssertNil(settings[optionalKey], "\(optionalKey) must remain absent in v1 fixture")
        }
        object["settings"] = settings
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func seed(_ directory: URL, provider: any VaultKeyProvider, state: LibraryState, payload: ClipPayload, manifest: Data) async throws {
        // This helper owns the vault only until it returns, releasing its directory flock
        // before LibraryRepository opens the same fixture. No raw ciphertext is invented.
        let vault = try EncryptedVault(directory: directory, keyProvider: provider)
        try await vault.commit(manifest: manifest, newPayloads: [state.items[0].id: JSONEncoder().encode(payload)], retaining: [state.items[0].id])
    }

    private func ciphertext(_ directory: URL) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }

    func testInitialV1WithoutCapturePausedReopensSavedDataWithoutCiphertextRewrite() async throws {
        let url = try directory(), keys = RecoverableSchemaKeys()
        var (expected, payload) = fixture()
        let manifest = try initialV1Manifest(expected)
        expected.settings.capturePaused = nil
        XCTAssertEqual(try JSONDecoder().decode(LibraryState.self, from: manifest), expected)
        try await seed(url, provider: keys, state: expected, payload: payload, manifest: manifest)
        let before = try ciphertext(url)
        do {
            let repo = try LibraryRepository(directory: url, provider: keys)
            let snapshot = try await repo.load(now: Date())
            XCTAssertEqual(snapshot.state, expected)
            XCTAssertNil(snapshot.state.settings.capturePaused)
            XCTAssertNil(snapshot.state.settings.skippedCaptureKinds)
            XCTAssertNil(snapshot.state.settings.showFloatingQueueCard)
            XCTAssertNil(snapshot.state.settings.openPaletteAtPointer)
            XCTAssertEqual(snapshot.state.settings.effectiveSkippedCaptureKinds, [])
            XCTAssertTrue(snapshot.state.settings.effectiveShowFloatingQueueCard)
            XCTAssertFalse(snapshot.state.settings.effectiveOpenPaletteAtPointer)
            XCTAssertTrue(snapshot.state.settings.captureEnabled)
            let restored = try await repo.payload(expected.items[0].id)
            XCTAssertEqual(restored, payload)
            XCTAssertEqual(try ciphertext(url), before)
        }
        let reopened = try LibraryRepository(directory: url, provider: keys)
        let snapshot = try await reopened.load(now: Date())
        XCTAssertEqual(snapshot.state, expected)
        XCTAssertEqual(try ciphertext(url), before)
    }

    func testFutureLibrarySchemaRejectsRepeatedLoadsWithoutRewritingSavedCiphertext() async throws {
        let url = try directory(), keys = RecoverableSchemaKeys()
        let (future, payload) = fixture(schemaVersion: 2)
        try await seed(url, provider: keys, state: future, payload: payload, manifest: JSONEncoder().encode(future))
        let before = try ciphertext(url)
        let repo = try LibraryRepository(directory: url, provider: keys)
        for _ in 0..<2 {
            do { _ = try await repo.load(now: Date()); XCTFail("Unsupported LibraryState version must not load") }
            catch { XCTAssertEqual(error as? VaultError, .unsupportedVersion) }
            XCTAssertEqual(try ciphertext(url), before)
        }
        // A rejected library must never be replaced: an empty in-memory state would commit
        // a manifest without the saved payloads, and garbage collection would delete them.
        do { _ = try await repo.mutate { $0.settings.updateChecksEnabled = true }; XCTFail("Settings writes must be refused") }
        catch { XCTAssertTrue(error is RepositoryWriteRefused) }
        let incoming = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("synthetic copy after rejection".utf8))])
        do { _ = try await repo.ingest(incoming, source: .init(), now: Date(), sessionIDs: []); XCTFail("Captures must be refused") }
        catch { XCTAssertTrue(error is RepositoryWriteRefused) }
        _ = try await repo.mutate { _ = $0.enforceRetention(now: Date(), endingSession: true) }
        XCTAssertEqual(try ciphertext(url), before)
    }

    @MainActor func testRejectedLibraryLocksSettingsAndShutdownLeavesCiphertextUnchanged() async throws {
        let url = try directory(), keys = RecoverableSchemaKeys()
        let (future, payload) = fixture(schemaVersion: 2)
        try await seed(url, provider: keys, state: future, payload: payload, manifest: JSONEncoder().encode(future))
        let before = try ciphertext(url)
        let repo = try LibraryRepository(directory: url, provider: keys)
        let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.schema-test." + UUID().uuidString)))
        model.retryStorage()
        let deadline = Date().addingTimeInterval(5)
        while model.recoveryKind != .unreadable, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.recoveryKind, .unreadable)
        XCTAssertTrue(model.editsLocked)
        model.updateSettings { $0.updateChecksEnabled = true }
        await model.waitForSettingsWrite()
        XCTAssertEqual(model.status, "Settings are locked until Winnel can open your library.")
        await model.shutdown()
        XCTAssertEqual(try ciphertext(url), before)
    }

    @MainActor func testRetryAfterUnavailableKeyRestoresSavedSettingsCallbacks() async throws {
        let url = try directory(), keys = RecoverableSchemaKeys()
        var (expected, payload) = fixture()
        let manifest = try initialV1Manifest(expected)
        expected.settings.capturePaused = nil
        try await seed(url, provider: keys, state: expected, payload: payload, manifest: manifest)
        await keys.setAvailable(false)
        let repo = try LibraryRepository(directory: url, provider: keys)
        let model = AppModel(fixtureMode: true, repository: repo, pasteboard: NSPasteboard(name: .init("org.madeordinary.winnel.schema-test." + UUID().uuidString)))
        var restored: [Settings] = []
        model.onSettingsChanged = { restored.append($0) }
        model.retryStorage()
        var deadline = Date().addingTimeInterval(5)
        while model.recoveryKind != .unreadable, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.recoveryKind, .unreadable)
        restored.removeAll()
        await keys.setAvailable(true)
        model.retryStorage()
        deadline = Date().addingTimeInterval(5)
        while model.recoveryMessage != nil || restored.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.recoveryKind)
        XCTAssertEqual(restored.last?.paletteShortcutKeyCode, expected.settings.paletteShortcutKeyCode)
        XCTAssertEqual(model.state.items.map(\.id), expected.items.map(\.id))
        await model.shutdown()
    }

    func testUnavailableKeyRetryLoadsInitialV1WithoutReplacingSavedBytes() async throws {
        let url = try directory(), keys = RecoverableSchemaKeys()
        var (expected, payload) = fixture()
        let manifest = try initialV1Manifest(expected)
        expected.settings.capturePaused = nil
        try await seed(url, provider: keys, state: expected, payload: payload, manifest: manifest)
        let before = try ciphertext(url)
        await keys.setAvailable(false)
        let repo = try LibraryRepository(directory: url, provider: keys)
        do { _ = try await repo.load(now: Date()); XCTFail("Missing existing key must fail closed") }
        catch { XCTAssertEqual(error as? VaultError, .keyUnavailable) }
        XCTAssertEqual(try ciphertext(url), before)
        await keys.setAvailable(true)
        let snapshot = try await repo.load(now: Date())
        let restored = try await repo.payload(expected.items[0].id)
        XCTAssertEqual(snapshot.state, expected)
        XCTAssertEqual(restored, payload)
        XCTAssertEqual(try ciphertext(url), before)
    }

    func testReadFailureAfterSuccessfulLoadRevokesWritesUntilReload() async throws {
        let url = try directory(), keys = RecoverableSchemaKeys()
        var (expected, payload) = fixture()
        let manifest = try initialV1Manifest(expected)
        expected.settings.capturePaused = nil
        try await seed(url, provider: keys, state: expected, payload: payload, manifest: manifest)
        let repo = try LibraryRepository(directory: url, provider: keys)
        _ = try await repo.load(now: Date())
        let before = try ciphertext(url)
        await keys.setAvailable(false)
        do { _ = try await repo.payload(expected.items[0].id); XCTFail("A read without the key must fail") }
        catch { XCTAssertEqual(error as? VaultError, .keyUnavailable) }
        let revoked = await repo.isWritable
        XCTAssertFalse(revoked)
        // Key access returns, but nothing may be written until a load validates the library again.
        await keys.setAvailable(true)
        do { _ = try await repo.mutate { $0.settings.updateChecksEnabled = true }; XCTFail("Writes must stay refused") }
        catch { XCTAssertTrue(error is RepositoryWriteRefused) }
        XCTAssertEqual(try ciphertext(url), before)
        _ = try await repo.load(now: Date())
        let granted = await repo.isWritable
        XCTAssertTrue(granted)
        _ = try await repo.mutate { $0.settings.updateChecksEnabled = true }
    }

    func testFrozenLiteralV010AndV013ManifestsLoadWithoutCiphertextRewrite() async throws {
        let itemID = try XCTUnwrap(UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"))
        let stackID = try XCTUnwrap(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("Frozen manifest clip".utf8))])

        // Literal JSON bytes representing shipped v0.1.0–v0.1.2 manifest (49/768, 45/768; no optional fields).
        let frozenV010JSON = """
        {"items":[{"copiedAt":721779200,"fingerprint":"\(payload.fingerprint)","id":"\(itemID.uuidString)","isPinned":true,"isRecent":false,"kind":"text","payloadByteCount":\(payload.byteCount),"searchText":"Frozen manifest clip","source":{"bundleIdentifier":"synthetic.legacy","confidence":"inferred","name":"Legacy App"},"textPreview":"Frozen manifest clip"}],"lastUserCopyID":"\(itemID.uuidString)","schemaVersion":1,"settings":{"captureByteLimit":20971520,"captureEnabled":true,"defaultAction":"copy","directPasteEnabled":false,"excludedBundleIdentifiers":["synthetic.excluded"],"launchAtLogin":false,"nextShortcutKeyCode":45,"nextShortcutModifiers":768,"onboardingComplete":true,"paletteShortcutKeyCode":49,"paletteShortcutModifiers":768,"recentLimit":200,"retention":"oneDay","storageByteLimit":2147483648,"updateChecksEnabled":false},"stacks":[{"id":"\(stackID.uuidString)","memberships":[{"associatedURL":"https://example.invalid/legacy","itemID":"\(itemID.uuidString)"}],"name":"Legacy Stack"}]}
        """

        // Literal JSON bytes representing shipped v0.1.3 manifest (9/2304, 45/2304; no Wave 1 note/tags/snippets).
        let frozenV013JSON = """
        {"items":[{"copiedAt":721779200,"fingerprint":"\(payload.fingerprint)","id":"\(itemID.uuidString)","isPinned":true,"isRecent":false,"kind":"text","payloadByteCount":\(payload.byteCount),"searchText":"Frozen manifest clip","source":{"bundleIdentifier":"synthetic.v013","confidence":"established","name":"V013 App"},"textPreview":"Frozen manifest clip"}],"lastUserCopyID":"\(itemID.uuidString)","schemaVersion":1,"settings":{"captureByteLimit":20971520,"captureEnabled":true,"capturePaused":false,"defaultAction":"copy","directPasteEnabled":false,"excludedBundleIdentifiers":[],"launchAtLogin":false,"nextShortcutKeyCode":45,"nextShortcutModifiers":2304,"onboardingComplete":true,"openPaletteAtPointer":false,"paletteShortcutKeyCode":9,"paletteShortcutModifiers":2304,"recentLimit":200,"retention":"oneDay","showFloatingQueueCard":true,"storageByteLimit":2147483648,"updateChecksEnabled":false},"stacks":[{"id":"\(stackID.uuidString)","memberships":[{"itemID":"\(itemID.uuidString)"}],"name":"V013 Stack"}]}
        """

        for (label, rawJSON, expectedPaletteKey, expectedPaletteMods) in [
            ("v0.1.0", frozenV010JSON, UInt32(49), UInt32(768)),
            ("v0.1.3", frozenV013JSON, UInt32(9), UInt32(2304))
        ] {
            let url = try directory()
            let keys = RecoverableSchemaKeys()
            let manifestData = Data(rawJSON.utf8)
            do {
                let vault = try EncryptedVault(directory: url, keyProvider: keys)
                try await vault.commit(manifest: manifestData, newPayloads: [itemID: JSONEncoder().encode(payload)], retaining: [itemID])
            }
            let before = try ciphertext(url)

            let repo = try LibraryRepository(directory: url, provider: keys)
            let snapshot = try await repo.load(now: Date())
            XCTAssertEqual(snapshot.state.items.count, 1, label)
            XCTAssertNil(snapshot.state.items[0].note, label)
            XCTAssertNil(snapshot.state.items[0].tags, label)
            XCTAssertNil(snapshot.state.snippets, label)
            XCTAssertEqual(snapshot.state.settings.paletteShortcutKeyCode, expectedPaletteKey, label)
            XCTAssertEqual(snapshot.state.settings.paletteShortcutModifiers, expectedPaletteMods, label)
            let loadedPayload = try await repo.payload(itemID)
            XCTAssertEqual(loadedPayload, payload, label)
            XCTAssertEqual(try ciphertext(url), before, "Unchanged valid \(label) manifest must not rewrite ciphertext on load")
        }
    }

    func testDecodedMetadataValidationRejectsOversizedOrMalformedAnnotationsAndSnippets() async throws {
        let url = try directory()
        let keys = RecoverableSchemaKeys()
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("Valid payload".utf8))])
        let badItem = ClipboardItem(
            copiedAt: Date(timeIntervalSince1970: 1_700_000_000),
            kind: .text,
            textPreview: "Valid payload",
            payloadByteCount: payload.byteCount,
            fingerprint: payload.fingerprint,
            isPinned: true,
            isRecent: false,
            note: String(repeating: "x", count: ClipboardAnnotationPolicy.maxNoteUTF8Bytes + 1),
            tags: ["NOT_NORMALIZED"]
        )
        let badState = LibraryState(items: [badItem])
        do {
            let vault = try EncryptedVault(directory: url, keyProvider: keys)
            try await vault.commit(manifest: JSONEncoder().encode(badState), newPayloads: [badItem.id: JSONEncoder().encode(payload)], retaining: [badItem.id])
        }
        let before = try ciphertext(url)

        let repo = try LibraryRepository(directory: url, provider: keys)
        do {
            _ = try await repo.load(now: Date())
            XCTFail("Oversized/unnormalized decoded metadata must fail closed")
        } catch {
            XCTAssertEqual(error as? VaultError, .corruptData)
        }
        XCTAssertEqual(try ciphertext(url), before)
    }

    func testNearFullManifestRefusesGrowthWhileKeepingDeletesAndShrinksOpen() async throws {
        let url = try directory()
        let keys = RecoverableSchemaKeys()
        let repo = try LibraryRepository(
            directory: url,
            provider: keys,
            vaultLimits: .init(payloadBytes: 64 * 1024, manifestBytes: 2_048, totalBytes: 64 * 1024)
        )
        _ = try await repo.load(now: Date())
        let now = Date()
        let s1 = try await repo.mutate { _ = try $0.createSnippet(title: "Small", body: String(repeating: "a", count: 500), now: now) }
        let firstID = try XCTUnwrap(s1.state.effectiveSnippets.first?.id)

        // Adding a snippet that pushes encoded manifest past manifestBytes (2,048) fails recoverably.
        do {
            _ = try await repo.mutate { _ = try $0.createSnippet(title: "Too big", body: String(repeating: "b", count: 2_500), now: now) }
            XCTFail("Exceeding manifestBytes must fail preflight with LibraryError.manifestTooLarge")
        } catch {
            XCTAssertEqual(error as? LibraryError, .manifestTooLarge)
        }
        let stillWritable = await repo.isWritable
        XCTAssertTrue(stillWritable, "Recoverable manifestTooLarge must not revoke repository write authorization")

        // Shrinking and deleting remain available immediately.
        let shrunk = try await repo.mutate { _ = try $0.updateSnippet(firstID, title: "Smaller", body: "tiny", now: now.addingTimeInterval(5)) }
        XCTAssertEqual(shrunk.state.effectiveSnippets.first?.body, "tiny")
        let deleted = try await repo.mutate { try $0.deleteSnippet(firstID) }
        XCTAssertTrue(deleted.state.effectiveSnippets.isEmpty)
    }

    func testRAMOnlyPersistsSavedAnnotationsAndSnippetsAcrossReopen() async throws {
        let url = try directory()
        let keys = RecoverableSchemaKeys()
        let now = Date()
        let pinnedID: UUID
        do {
            let repo = try LibraryRepository(directory: url, provider: keys)
            _ = try await repo.mutate { $0.settings.retention = .ramOnly }
            let recentSnap = try await repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("unsaved recent".utf8))]), source: .init(), now: now, sessionIDs: [])
            let recentID = try XCTUnwrap(recentSnap.state.items.first?.id)
            _ = try await repo.mutate { try $0.updateAnnotations(recentID, note: "RAM note", tags: ["ephemeral"]) }

            let pinnedSnap = try await repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("saved pin".utf8))]), source: .init(), now: now.addingTimeInterval(1), sessionIDs: [])
            pinnedID = try XCTUnwrap(pinnedSnap.state.items.first(where: { $0.id != recentID })?.id)
            _ = try await repo.mutate {
                _ = try $0.setPinned(pinnedID, true, now: now)
                try $0.updateAnnotations(pinnedID, note: "Persistent note", tags: ["saved"])
                _ = try $0.createSnippet(title: "Persistent snippet", body: "Hello {{date}}", now: now)
            }
        }
        let reopened = try LibraryRepository(directory: url, provider: keys)
        let loaded = try await reopened.load(now: now.addingTimeInterval(10))
        XCTAssertEqual(loaded.state.items.map(\.id), [pinnedID])
        XCTAssertEqual(loaded.state.items.first?.note, "Persistent note")
        XCTAssertEqual(loaded.state.items.first?.tags, ["saved"])
        XCTAssertEqual(loaded.state.effectiveSnippets.map(\.title), ["Persistent snippet"])
    }

    func testAnnotatingUnsavedRAMOnlyRecentItemMakesZeroKeyRequestsAndNoCiphertextRewrite() async throws {
        let url = try directory()
        let keys = RecoverableSchemaKeys()
        let repo = try LibraryRepository(directory: url, provider: keys)
        _ = try await repo.load(now: Date())
        _ = try await repo.mutate { $0.settings.retention = .ramOnly }
        let snap = try await repo.ingest(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("ram recent".utf8))]), source: .init(), now: Date(), sessionIDs: [])
        let ramID = try XCTUnwrap(snap.state.items.first?.id)

        let beforeDisk = try ciphertext(url)
        await keys.resetRequestCount()
        let annotated = try await repo.mutate { try $0.updateAnnotations(ramID, note: "Ephemeral note", tags: ["ram"]) }
        let keyRequests = await keys.requestCount()

        XCTAssertEqual(annotated.state.items.first?.note, "Ephemeral note")
        XCTAssertEqual(annotated.state.items.first?.tags, ["ram"])
        XCTAssertEqual(keyRequests, 0, "RAM-only ephemeral annotation must not request Keychain key")
        XCTAssertEqual(try ciphertext(url), beforeDisk, "RAM-only ephemeral annotation must not rewrite disk ciphertext")
    }

    func testIngestManifestCapacityEvictsOldestEligibleRecentAndProtectsSaved() async throws {
        let url = try directory()
        let keys = RecoverableSchemaKeys()
        let repo = try LibraryRepository(
            directory: url,
            provider: keys,
            vaultLimits: .init(payloadBytes: 64 * 1024, manifestBytes: 2_200, totalBytes: 256 * 1024)
        )
        _ = try await repo.load(now: Date())
        let now = Date()
        let first = try await repo.ingest(
            ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(String(repeating: "a", count: 400).utf8))]),
            source: .init(),
            now: now,
            sessionIDs: []
        )
        let firstID = try XCTUnwrap(first.state.items.first?.id)
        // Second large-preview item pushes encoded manifest over 2,200 bytes, triggering eviction of `firstID`.
        let second = try await repo.ingest(
            ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(String(repeating: "b", count: 400).utf8))]),
            source: .init(),
            now: now.addingTimeInterval(1),
            sessionIDs: []
        )
        let secondID = try XCTUnwrap(second.state.items.first?.id)
        XCTAssertNotEqual(secondID, firstID)
        XCTAssertFalse(second.state.items.contains(where: { $0.id == firstID }))

        // Once the surviving item is pinned, a new item that exceeds manifestBytes must fail without evicting the pin.
        _ = try await repo.mutate { _ = try $0.setPinned(secondID, true, now: now.addingTimeInterval(2)) }
        do {
            _ = try await repo.ingest(
                ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(String(repeating: "c", count: 400).utf8))]),
                source: .init(),
                now: now.addingTimeInterval(3),
                sessionIDs: []
            )
            XCTFail("Pinned item must never be evicted when manifestBytes is exhausted")
        } catch {
            XCTAssertEqual(error as? LibraryError, .manifestTooLarge)
        }
        let preserved = try await repo.mutate { _ in }
        XCTAssertEqual(preserved.state.items.map(\.id), [secondID])
    }

    func testIngestManifestTooLargeIsTransactionalAndNeverDeletesEligibleRecentWhenStillOversized() async throws {
        let url = try directory()
        let keys = RecoverableSchemaKeys()
        let repo = try LibraryRepository(
            directory: url,
            provider: keys,
            vaultLimits: .init(payloadBytes: 64 * 1024, manifestBytes: 2_600, totalBytes: 256 * 1024)
        )
        _ = try await repo.load(now: Date())
        let now = Date()

        // Seed a small eligible recent item plus a protected snippet that leaves room for the recent item
        // (~1,900 bytes total), but NOT enough room for a huge incoming preview even if recent is evicted.
        let recentSnap = try await repo.ingest(
            ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("Keep me on failed ingest".utf8))]),
            source: .init(),
            now: now,
            sessionIDs: []
        )
        let recentID = try XCTUnwrap(recentSnap.state.items.first?.id)
        _ = try await repo.mutate { state in
            _ = try state.createSnippet(title: "Protected Snippet", body: String(repeating: "s", count: 1_200), now: now)
        }
        let beforeCiphertext = try ciphertext(url)

        // Incoming item preview (~1,400+ bytes with escaped quotes in JSON) + protected snippet exceeds 2,600 bytes
        // even with zero recent items, so ingest must fail transactionally with ZERO recent deletions and ZERO writes.
        let hugeEscapedPreview = String(repeating: "\"", count: 500)
        do {
            _ = try await repo.ingest(
                ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(hugeEscapedPreview.utf8))]),
                source: .init(),
                now: now.addingTimeInterval(1),
                sessionIDs: []
            )
            XCTFail("Oversized incoming manifest must fail without evicting recent history")
        } catch {
            XCTAssertEqual(error as? LibraryError, .manifestTooLarge)
        }

        let afterState = try await repo.mutate { _ in }
        XCTAssertEqual(afterState.state.items.map(\.id), [recentID], "Eligible recent item must survive a failed manifestTooLarge ingest")
        XCTAssertEqual(try ciphertext(url), beforeCiphertext, "Failed transactional manifestTooLarge ingest must not rewrite vault ciphertext")
    }
}
