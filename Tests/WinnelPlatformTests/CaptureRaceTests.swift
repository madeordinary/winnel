import XCTest
import AppKit
import CoreServices
import WinnelCore
@testable import WinnelPlatform

private final class ChangingProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    enum Change: Sendable { case replace, marker }
    let change: Change
    private let lock = NSLock()
    private var requests = 0
    var requestCount: Int { lock.withLock { requests } }
    init(_ change: Change) { self.change = change }
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        lock.withLock { requests += 1 }
        // AppKit may invoke the provider on either its owner thread or the reader.
        // All owner-side AppKit objects are accessed on main, never handed to the actor.
        let supply = {
            item.setData(Data("provider fixture".utf8), forType: type)
            guard let pasteboard else { return }
            switch self.change {
            case .replace:
                pasteboard.clearContents()
                pasteboard.setString("replacement fixture", forType: .string)
            case .marker:
                item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
            }
        }
        if Thread.isMainThread { supply() } else { DispatchQueue.main.sync(execute: supply) }
    }
}

final class CaptureRaceTests: XCTestCase {
    @MainActor func testProviderReplacementDuringReadIsDiscarded() async {
        await exerciseProvider(.replace)
    }
    @MainActor func testProviderConcealedMarkerDuringReadIsDiscarded() async {
        await exerciseProvider(.marker)
    }
    @MainActor private func exerciseProvider(_ change: ChangingProvider.Change) async {
        let board = NSPasteboard(name: .init("winnel-provider-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let provider = ChangingProvider(change)
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setDataProvider(provider, forTypes: [.string]))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([item]))
        let reader = PasteboardSnapshotReader(name: board.name.rawValue)
        let result = await reader.read(policy: .init(), source: .init(), excluded: [], previousForegroundID: nil)
        XCTAssertGreaterThan(provider.requestCount, 0, "The real provider must have supplied a representation")
        switch result {
        case .skipped(.changed), .skipped(.marker): break
        default: XCTFail("Provider mutation must discard the whole snapshot: \(result)")
        }
        withExtendedLifetime(provider) {}
    }
    @MainActor func testExcludedProviderIsNeverRequested() async {
        let board = NSPasteboard(name: .init("winnel-excluded-provider-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let provider = ChangingProvider(.replace)
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setDataProvider(provider, forTypes: [.string]))
        board.clearContents(); XCTAssertTrue(board.writeObjects([item]))
        let reader = PasteboardSnapshotReader(name: board.name.rawValue)
        let result = await reader.read(policy: .init(), source: .init(bundleIdentifier: "fixture.excluded"), excluded: ["fixture.excluded"], previousForegroundID: nil)
        if case .skipped(.excluded) = result {} else { XCTFail("Excluded source must be skipped") }
        XCTAssertEqual(provider.requestCount, 0)
    }
    @MainActor func testTimedNamedBoardCaptureProbe() async throws {
        for cadence in [50, 250, 1250] {
            let board = NSPasteboard(name: .init("winnel-cadence-\(UUID().uuidString)"))
            var captured: [String] = []
            let monitor = CaptureMonitor(service: .init(pasteboard: board), onCapture: { payload, _ in captured.append(payload.plainText ?? "") })
            monitor.enable()
            let started = Date()
            for index in 0..<20 {
                board.clearContents()
                XCTAssertTrue(board.setString("cadence-\(cadence)-\(index)", forType: .string))
                try await Task.sleep(for: .milliseconds(cadence))
            }
            try await Task.sleep(for: .milliseconds(1800))
            let allowed = Set((0..<20).map { "cadence-\(cadence)-\($0)" })
            XCTAssertTrue(captured.allSatisfy { allowed.contains($0) })
            XCTAssertLessThanOrEqual(captured.count, 20)
            XCTAssertEqual(Set(captured).count, captured.count)
            board.clearContents()
            board.declareTypes([.string, PasteboardService.ownMarker], owner: nil)
            board.setString("forbidden own fixture", forType: .string)
            let beforeForbidden = captured.count
            if cadence == 250 {
                XCTAssertGreaterThanOrEqual(beforeForbidden, 15, "Adaptive background polling must capture rapid 250ms copies reliably")
            } else if cadence == 1250 {
                XCTAssertGreaterThanOrEqual(beforeForbidden, 18, "1250ms cadence must capture reliably")
            }
            try await Task.sleep(for: .milliseconds(1500))
            XCTAssertEqual(captured.count, beforeForbidden)
            print("CAPTURE_PROBE cadence_ms=\(cadence) produced=20 captured=\(beforeForbidden) misses=\(20-beforeForbidden) elapsed_s=\(Date().timeIntervalSince(started))")
            monitor.stop()
            board.releaseGlobally()
        }
    }

    @MainActor func testSnippetClipboardReadBlocksSecondItemMarkerWithoutCallingProvider() async {
        let board = NSPasteboard(name: .init("winnel-snippet-second-marker-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let provider = ChangingProvider(.replace)
        let first = NSPasteboardItem()
        XCTAssertTrue(first.setDataProvider(provider, forTypes: [.string]))
        let second = NSPasteboardItem()
        second.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([first, second]))

        let reader = PasteboardSnapshotReader(name: board.name.rawValue)
        let result = await reader.readPlainTextForSnippet()
        XCTAssertEqual(result, .blockedMarker)
        XCTAssertEqual(provider.requestCount, 0, "Second-item marker must block before requesting item 0 provider data")
        withExtendedLifetime(provider) {}
    }

    @MainActor func testSnippetClipboardReadDiscardsLateMarkerAndReplacementDuringRead() async {
        for change in [ChangingProvider.Change.marker, .replace] {
            let board = NSPasteboard(name: .init("winnel-snippet-late-\(UUID().uuidString)"))
            defer { board.releaseGlobally() }
            let provider = ChangingProvider(change)
            let item = NSPasteboardItem()
            XCTAssertTrue(item.setDataProvider(provider, forTypes: [.string]))
            board.clearContents()
            XCTAssertTrue(board.writeObjects([item]))

            let reader = PasteboardSnapshotReader(name: board.name.rawValue)
            let result = await reader.readPlainTextForSnippet()
            XCTAssertGreaterThan(provider.requestCount, 0)
            switch result {
            case .blockedMarker, .changed: break
            default: XCTFail("Late provider mutation (\(change)) must not return text: \(result)")
            }
            withExtendedLifetime(provider) {}
        }
    }

    @MainActor func testSnippetClipboardReadRequiresExplicitPlainTextNeverURLOrRTF() async {
        let board = NSPasteboard(name: .init("winnel-snippet-explicit-plain-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let reader = PasteboardSnapshotReader(name: board.name.rawValue)

        // URL-only pasteboard must not fall back to public.url.
        let urlItem = NSPasteboardItem()
        urlItem.setString("https://example.invalid/only-url", forType: .URL)
        board.clearContents()
        XCTAssertTrue(board.writeObjects([urlItem]))
        let urlResult = await reader.readPlainTextForSnippet()
        XCTAssertEqual(urlResult, .unavailable)

        // RTF-only pasteboard must not synthesize plain text.
        let rtfItem = NSPasteboardItem()
        rtfItem.setData(Data("{\\rtf1 hello}".utf8), forType: .rtf)
        board.clearContents()
        XCTAssertTrue(board.writeObjects([rtfItem]))
        let rtfResult = await reader.readPlainTextForSnippet()
        XCTAssertEqual(rtfResult, .unavailable)

        // Mixed RTF + explicit plain text succeeds using the explicit plain text representation.
        let mixedItem = NSPasteboardItem()
        mixedItem.setData(Data("{\\rtf1 rich}".utf8), forType: .rtf)
        mixedItem.setString("explicit companion plain text", forType: .string)
        board.clearContents()
        XCTAssertTrue(board.writeObjects([mixedItem]))
        let mixedResult = await reader.readPlainTextForSnippet()
        if case let .text(text, _) = mixedResult {
            XCTAssertEqual(text, "explicit companion plain text")
        } else {
            XCTFail("Expected explicit companion plain text, got \(mixedResult)")
        }

        // Explicit UTF-8 plain text succeeds.
        board.clearContents()
        XCTAssertTrue(board.setString("explicit plain text", forType: .string))
        let plainResult = await reader.readPlainTextForSnippet()
        if case let .text(text, _) = plainResult {
            XCTAssertEqual(text, "explicit plain text")
        } else {
            XCTFail("Expected explicit plain text, got \(plainResult)")
        }
    }

    @MainActor func testCaptureMonitorProvenanceTracksSettledNonExcludedAndBlocksExcludedTransitions() async {
        let board = NSPasteboard(name: .init("winnel-provenance-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        var currentApp: (bundleIdentifier: String?, name: String?) = ("com.example.notes", "Notes")
        var captured: [String] = []
        let service = PasteboardService(pasteboard: board)
        let monitor = CaptureMonitor(
            service: service,
            onCapture: { payload, _ in captured.append(payload.plainText ?? "") },
            frontmostApplicationProvider: { currentApp }
        )
        let exclusions: Set<String> = ["com.example.secretvault"]
        monitor.exclusions = exclusions
        monitor.enable()

        // 1. Copy while non-excluded app is frontmost and settle.
        board.clearContents()
        board.setString("safe text", forType: .string)
        let safeCount = board.changeCount
        monitor.poll()
        monitor.poll()
        await monitor.waitForPendingRead()

        // Opening Winnel changes foreground app; settled provenance for safeCount stays valid.
        currentApp = ("org.madeordinary.winnel", "Winnel")
        XCTAssertTrue(monitor.permitsSnippetClipboard(changeCount: safeCount, currentExclusions: exclusions))

        // Adding the source app to exclusions later immediately revokes permission.
        XCTAssertFalse(monitor.permitsSnippetClipboard(changeCount: safeCount, currentExclusions: exclusions.union(["com.example.notes"])))

        // 2. Copy during transition from excluded app -> Winnel must be denied.
        currentApp = ("com.example.secretvault", "SecretVault")
        monitor.poll() // records previousForeground = secretvault
        currentApp = ("com.example.notes", "Notes")
        board.clearContents()
        board.setString("secret copy", forType: .string)
        let secretCount = board.changeCount
        monitor.poll()
        monitor.poll()
        await monitor.waitForPendingRead()
        XCTAssertFalse(monitor.permitsSnippetClipboard(changeCount: secretCount, currentExclusions: exclusions))

        // 3. Pausing capture invalidates provenance while exclusions are non-empty.
        monitor.pause()
        XCTAssertFalse(monitor.permitsSnippetClipboard(changeCount: safeCount, currentExclusions: exclusions))

        // 4. Unknown (nil) foreground bundle ID throughout must never be marked verified.
        currentApp = (nil, nil)
        monitor.resume()
        board.clearContents()
        board.setString("unknown app copy", forType: .string)
        let unknownCount = board.changeCount
        monitor.poll()
        monitor.poll()
        await monitor.waitForPendingRead()
        XCTAssertFalse(monitor.permitsSnippetClipboard(changeCount: unknownCount, currentExclusions: exclusions))

        // 5. Foreground switch during the settle window must never be marked verified.
        currentApp = ("com.example.notes", "Notes")
        monitor.resume()
        board.clearContents()
        board.setString("switching app copy", forType: .string)
        let switchingCount = board.changeCount
        monitor.poll()
        currentApp = ("com.example.safari", "Safari")
        monitor.poll()
        await monitor.waitForPendingRead()
        XCTAssertFalse(monitor.permitsSnippetClipboard(changeCount: switchingCount, currentExclusions: exclusions))

        // 6. Intervening A -> Excluded -> A switch while an older read defers settling must discard
        //    capture BEFORE requesting provider data (zero provider reads, zero captures, snippet denied).
        currentApp = ("com.example.notes", "Notes")
        monitor.resume()
        let capturedBeforeDeferred = captured.count
        board.clearContents()
        board.setString("first copy starting read", forType: .string)
        monitor.poll()
        monitor.poll() // readInFlight is now true synchronously before readTask runs
        let deferredProvider = ChangingProvider(.replace)
        let deferredItem = NSPasteboardItem()
        XCTAssertTrue(deferredItem.setDataProvider(deferredProvider, forTypes: [.string]))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([deferredItem]))
        let deferredCount = board.changeCount
        monitor.poll() // records pendingChangeEpoch while app A is frontmost
        currentApp = ("com.example.secretvault", "SecretVault")
        monitor.poll() // records observed excluded app and bumps generation while readInFlight defers settling
        currentApp = ("com.example.notes", "Notes")
        monitor.poll() // returns to app A before older read finishes
        await monitor.waitForPendingRead() // older read exits, clearing readInFlight
        monitor.poll() // settles deferredCount: must discard before calling provider or capturing
        await monitor.waitForPendingRead()
        XCTAssertEqual(deferredProvider.requestCount, 0, "Observed excluded app during deferred settle must skip before requesting provider data")
        XCTAssertEqual(captured.count, capturedBeforeDeferred, "Observed excluded app during deferred settle must not publish to history")
        XCTAssertFalse(monitor.permitsSnippetClipboard(changeCount: deferredCount, currentExclusions: exclusions))
        withExtendedLifetime(deferredProvider) {}
        monitor.stop()
    }

    func testNativeNonTranslatedFlavorFlagRejectsSystemTranslatedFlavors() {
        XCTAssertTrue(PasteboardSnapshotReader.isNativeNonTranslatedFlavorFlags(PasteboardFlavorFlags()))
        XCTAssertFalse(PasteboardSnapshotReader.isNativeNonTranslatedFlavorFlags(.systemTranslated))
    }

    @MainActor func testExpectedChangeCountMismatchSkipsBeforeRequestingProviderData() async {
        let board = NSPasteboard(name: .init("winnel-stale-count-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("earlier allowed copy", forType: .string)
        let earlierCount = board.changeCount

        // A replacement copy with a lazy provider arrives before the serialized reader starts.
        let replacementProvider = ChangingProvider(.replace)
        let replacementItem = NSPasteboardItem()
        XCTAssertTrue(replacementItem.setDataProvider(replacementProvider, forTypes: [.string]))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([replacementItem]))
        XCTAssertNotEqual(board.changeCount, earlierCount)

        let reader = PasteboardSnapshotReader(name: board.name.rawValue)
        let result = await reader.read(
            policy: .init(),
            source: .init(bundleIdentifier: "com.example.notes", name: "Notes", confidence: .inferred),
            excluded: ["com.example.secretvault"],
            previousForegroundID: "com.example.notes",
            expectedChangeCount: earlierCount
        )
        if case .skipped(.changed) = result {} else {
            XCTFail("Mismatched expectedChangeCount must skip before touching replacement provider: \(result)")
        }
        XCTAssertEqual(replacementProvider.requestCount, 0, "Reader must never call replacement provider when settled changeCount moved on")
        withExtendedLifetime(replacementProvider) {}
    }

    @MainActor func testSnippetClipboardReadSkipsReplacementBeforeDataForTypeWithoutCallingProvider() async {
        let boardName = NSPasteboard.Name("winnel-snippet-midrace-\(UUID().uuidString)")
        let board = NSPasteboard(name: boardName)
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("initial safe text", forType: .string)
        let initialCount = board.changeCount

        let replacementProvider = ChangingProvider(.replace)
        let reader = PasteboardSnapshotReader(name: boardName.rawValue)
        let result = await reader.readPlainTextForSnippet(
            expectedChangeCount: initialCount,
            maxUTF8Bytes: SnippetRenderer.defaultMaxOutputUTF8Bytes,
            beforeDataRead: {
                let replace = {
                    let b = NSPasteboard(name: boardName)
                    let item = NSPasteboardItem()
                    _ = item.setDataProvider(replacementProvider, forTypes: [.string])
                    b.clearContents()
                    _ = b.writeObjects([item])
                }
                if Thread.isMainThread { replace() } else { DispatchQueue.main.sync(execute: replace) }
            }
        )
        XCTAssertEqual(result, .changed, "Replacement copy arriving right before data(forType:) must return .changed")
        XCTAssertEqual(replacementProvider.requestCount, 0, "Snippet reader must never invoke replacement copy's provider")
        withExtendedLifetime(replacementProvider) {}

        // Also verify same-count concealed marker added right before data(forType:) blocks with zero provider reads.
        let markerProvider = ChangingProvider(.replace)
        let markerItem = NSPasteboardItem()
        XCTAssertTrue(markerItem.setDataProvider(markerProvider, forTypes: [.string]))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([markerItem]))
        let markerCount = board.changeCount
        nonisolated(unsafe) let ownedMarkerItem = markerItem
        let markerResult = await reader.readPlainTextForSnippet(
            expectedChangeCount: markerCount,
            maxUTF8Bytes: SnippetRenderer.defaultMaxOutputUTF8Bytes,
            beforeDataRead: {
                let addMarker: () -> Void = {
                    _ = ownedMarkerItem.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
                }
                if Thread.isMainThread { addMarker() } else { DispatchQueue.main.sync(execute: addMarker) }
            }
        )
        XCTAssertEqual(board.changeCount, markerCount, "Adding marker to owned item must keep the same changeCount")
        XCTAssertEqual(markerResult, .blockedMarker, "Same-count concealed marker added right before data(forType:) must return .blockedMarker")
        XCTAssertEqual(markerProvider.requestCount, 0, "Snippet reader must never invoke provider after same-count concealed marker is added")
        withExtendedLifetime((markerItem, markerProvider)) {}
    }

    @MainActor func testCaptureReadSkipsExcessiveFileCountAndMidRaceReplacementOrMarkerWithoutCallingProvider() async {
        // 1. Multi-file copy exceeding CapturePolicy.maxFileReferenceCount skips immediately with 0 provider reads.
        let bigBoardName = NSPasteboard.Name("winnel-big-files-\(UUID().uuidString)")
        let bigBoard = NSPasteboard(name: bigBoardName)
        defer { bigBoard.releaseGlobally() }
        let fileProvider = ChangingProvider(.replace)
        var fileItems: [NSPasteboardItem] = []
        fileItems.reserveCapacity(CapturePolicy.maxFileReferenceCount + 1)
        for index in 0..<(CapturePolicy.maxFileReferenceCount + 1) {
            let item = NSPasteboardItem()
            if index == 0 {
                XCTAssertTrue(item.setDataProvider(fileProvider, forTypes: [.fileURL]))
            } else {
                item.setString("file:///synthetic/item-\(index).txt", forType: .fileURL)
            }
            fileItems.append(item)
        }
        bigBoard.clearContents()
        XCTAssertTrue(bigBoard.writeObjects(fileItems))
        let bigReader = PasteboardSnapshotReader(name: bigBoardName.rawValue)
        let bigResult = await bigReader.read(
            policy: .init(),
            source: .init(bundleIdentifier: "com.apple.finder", name: "Finder", confidence: .inferred),
            excluded: [],
            previousForegroundID: "com.apple.finder",
            expectedChangeCount: bigBoard.changeCount
        )
        if case .skipped(.unsupported) = bigResult {} else {
            XCTFail("File copies above maxFileReferenceCount must skip with .unsupported: \(bigResult)")
        }
        XCTAssertEqual(fileProvider.requestCount, 0)
        withExtendedLifetime((fileItems, fileProvider)) {}

        // 2. Ordinary capture read skips mid-race replacement copy AND same-count concealed marker before data(forType:).
        let boardName = NSPasteboard.Name("winnel-capture-midrace-\(UUID().uuidString)")
        let board = NSPasteboard(name: boardName)
        defer { board.releaseGlobally() }
        let reader = PasteboardSnapshotReader(name: boardName.rawValue)

        board.clearContents()
        board.setString("initial safe capture", forType: .string)
        let initialCount = board.changeCount
        let replacementProvider = ChangingProvider(.replace)
        let replaceResult = await reader.read(
            policy: .init(),
            source: .init(bundleIdentifier: "com.example.notes", name: "Notes", confidence: .inferred),
            excluded: [],
            previousForegroundID: "com.example.notes",
            expectedChangeCount: initialCount,
            beforeDataRead: {
                let replace: () -> Void = {
                    let b = NSPasteboard(name: boardName)
                    let item = NSPasteboardItem()
                    _ = item.setDataProvider(replacementProvider, forTypes: [.string])
                    b.clearContents()
                    _ = b.writeObjects([item])
                }
                if Thread.isMainThread { replace() } else { DispatchQueue.main.sync(execute: replace) }
            }
        )
        if case .skipped(.changed) = replaceResult {} else {
            XCTFail("Mid-race replacement in capture reader must return .skipped(.changed): \(replaceResult)")
        }
        XCTAssertEqual(replacementProvider.requestCount, 0)
        withExtendedLifetime(replacementProvider) {}

        let markerProvider = ChangingProvider(.replace)
        let markerItem = NSPasteboardItem()
        XCTAssertTrue(markerItem.setDataProvider(markerProvider, forTypes: [.string]))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([markerItem]))
        let markerCount = board.changeCount
        nonisolated(unsafe) let ownedMarkerItem = markerItem
        let markerResult = await reader.read(
            policy: .init(),
            source: .init(bundleIdentifier: "com.example.notes", name: "Notes", confidence: .inferred),
            excluded: [],
            previousForegroundID: "com.example.notes",
            expectedChangeCount: markerCount,
            beforeDataRead: {
                let addMarker: () -> Void = {
                    _ = ownedMarkerItem.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
                }
                if Thread.isMainThread { addMarker() } else { DispatchQueue.main.sync(execute: addMarker) }
            }
        )
        XCTAssertEqual(board.changeCount, markerCount)
        if case .skipped(.marker) = markerResult {} else {
            XCTFail("Mid-race same-count marker in capture reader must return .skipped(.marker): \(markerResult)")
        }
        XCTAssertEqual(markerProvider.requestCount, 0)
        withExtendedLifetime((markerItem, markerProvider)) {}
    }

    @MainActor func testBetweenPollExcludedAppActivationBlocksSubPollExclusionBypass() async {
        let board = NSPasteboard(name: .init("winnel-intervening-excluded-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        var currentApp: (bundleIdentifier: String?, name: String?) = ("com.example.notes", "Notes")
        var captured: [String] = []
        let monitor = CaptureMonitor(
            service: .init(pasteboard: board),
            onCapture: { payload, _ in captured.append(payload.plainText ?? "") },
            frontmostApplicationProvider: { currentApp }
        )
        monitor.exclusions = ["com.example.secretvault"]
        monitor.enable()
        defer { monitor.stop() }

        // Simulate a brief App A -> Excluded App -> App A switch that occurred between polls.
        monitor.recordActivatedApplication(bundleIdentifier: "com.example.secretvault")
        currentApp = ("com.example.notes", "Notes")
        board.clearContents()
        board.setString("copied during brief excluded switch", forType: .string)
        let secretCount = board.changeCount
        monitor.poll()
        monitor.poll()
        await monitor.waitForPendingRead()

        XCTAssertTrue(captured.isEmpty, "Intervening excluded app activation must suppress capture")
        XCTAssertFalse(monitor.permitsSnippetClipboard(changeCount: secretCount, currentExclusions: monitor.exclusions))

        // Codex H7 regression: an excluded app activating WHILE a read is already in flight
        // must immediately cancel/invalidate that in-flight read even if frontmost returns to Notes.
        currentApp = ("com.example.notes", "Notes")
        monitor.resume()
        let slowProvider = ChangingProvider(.replace)
        let slowItem = NSPasteboardItem()
        XCTAssertTrue(slowItem.setDataProvider(slowProvider, forTypes: [.string]))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([slowItem]))
        monitor.poll()
        monitor.poll()
        monitor.recordActivatedApplication(bundleIdentifier: "com.example.secretvault")
        await monitor.waitForPendingRead()
        XCTAssertTrue(captured.isEmpty, "Excluded activation during an in-flight read must prevent publication")
        withExtendedLifetime((slowItem, slowProvider)) {}
    }

    @MainActor func testIgnoreNextCopyConsumesExternalChangeBeforeProviderReadAndBlocksSnippetClipboard() async {
        let board = NSPasteboard(name: .init("winnel-ignore-next-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let service = PasteboardService(pasteboard: board)
        var captured: [String] = []
        var consumedCount = 0
        var activeStates: [Bool] = []
        let monitor = CaptureMonitor(
            service: service,
            onCapture: { payload, _ in captured.append(payload.plainText ?? "") },
            frontmostApplicationProvider: { ("com.example.notes", "Notes") }
        )
        monitor.onIgnoreNextCopyChanged = { activeStates.append($0) }
        monitor.onIgnoreNextCopyConsumed = { consumedCount += 1 }
        monitor.enable()
        defer { monitor.stop() }

        let now = Date()
        XCTAssertTrue(monitor.armIgnoreNextCopy(expiresAfter: 60, now: now))
        XCTAssertTrue(monitor.ignoreNextCopyActive)

        // Winnel's own clipboard write, empty clipboard clears, and blocked privacy/remote markers
        // MUST NOT consume Ignore Next Copy.
        XCTAssertTrue(service.write(ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("own write".utf8))])))
        monitor.poll(now: now.addingTimeInterval(1))
        XCTAssertTrue(monitor.ignoreNextCopyActive, "Winnel's own write must keep Ignore Next Copy armed")

        board.prepareForNewContents(with: .currentHostOnly) // empty clear
        monitor.recordOwnClipboardClear(changeCount: board.changeCount)
        monitor.poll(now: now.addingTimeInterval(1.2))
        XCTAssertTrue(monitor.ignoreNextCopyActive, "Empty clipboard clear must keep Ignore Next Copy armed")

        for marker in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "com.apple.is-remote-clipboard"] {
            let marked = NSPasteboardItem()
            XCTAssertTrue(marked.setString("non-capturable", forType: .string))
            XCTAssertTrue(marked.setData(Data(), forType: .init(marker)))
            board.clearContents()
            XCTAssertTrue(board.writeObjects([marked]))
            monitor.poll(now: now.addingTimeInterval(1.5))
            XCTAssertTrue(monitor.ignoreNextCopyActive, "Blocked marker \(marker) must not consume Ignore Next Copy")
        }
        XCTAssertEqual(consumedCount, 0)

        // Next qualifying external copy with a lazy provider is skipped BEFORE requesting provider bytes.
        let secretProvider = ChangingProvider(.replace)
        let secretItem = NSPasteboardItem()
        XCTAssertTrue(secretItem.setDataProvider(secretProvider, forTypes: [.string]))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([secretItem]))
        let ignoredCount = board.changeCount
        // Even BEFORE poll runs, permitsSnippetClipboard must block the unpolled change!
        XCTAssertFalse(monitor.permitsSnippetClipboard(changeCount: ignoredCount, currentExclusions: []), "Unpolled change while Ignore Next Copy is armed must block {{clipboard}}")

        monitor.poll(now: now.addingTimeInterval(2))
        monitor.poll(now: now.addingTimeInterval(3))
        await monitor.waitForPendingRead()

        XCTAssertFalse(monitor.ignoreNextCopyActive)
        XCTAssertEqual(consumedCount, 1)
        XCTAssertEqual(secretProvider.requestCount, 0, "Ignore Next Copy must consume the change before touching the provider")
        XCTAssertTrue(captured.isEmpty)
        XCTAssertFalse(monitor.permitsSnippetClipboard(changeCount: ignoredCount, currentExclusions: []), "Ignored pasteboard generation must block {{clipboard}} even with no app exclusions")

        // Pausing and resuming while the pasteboard STILL holds ignoredCount must keep blocking {{clipboard}}.
        monitor.pause()
        monitor.resume()
        XCTAssertFalse(monitor.permitsSnippetClipboard(changeCount: ignoredCount, currentExclusions: []), "Pause/resume must preserve ignored generation until clipboard changes")

        // The following external copy IS captured normally.
        board.clearContents()
        board.setString("normal follow-up copy", forType: .string)
        monitor.poll(now: now.addingTimeInterval(4))
        monitor.poll(now: now.addingTimeInterval(5))
        await monitor.waitForPendingRead()
        XCTAssertEqual(captured, ["normal follow-up copy"])

        // Expiry auto-disarms cleanly, and pause/suspend also disarm.
        XCTAssertTrue(monitor.armIgnoreNextCopy(expiresAfter: 10, now: now.addingTimeInterval(10)))
        monitor.poll(now: now.addingTimeInterval(21))
        XCTAssertFalse(monitor.ignoreNextCopyActive)
        XCTAssertTrue(monitor.armIgnoreNextCopy(expiresAfter: 60, now: now.addingTimeInterval(25)))
        monitor.pause()
        XCTAssertFalse(monitor.ignoreNextCopyActive)
        XCTAssertEqual(activeStates.first, true)
        withExtendedLifetime((secretItem, secretProvider)) {}
    }

    @MainActor func testR13SnippetFallbackRechecksLivePermissionAndSettledBoardOnInvalidFinalFlavor() async {
        // Codex R13 L4 (part 1): Permission transitions between empty primary flavor (`public.utf8-plain-text`)
        // and fallback (`public.text`) MUST abort BEFORE invoking the fallback provider!
        final class PerFlavorPermState: @unchecked Sendable {
            private let lock = NSLock()
            private var callCount = 0
            var transitionTo: ClipboardAccessStatus = .denied
            func nextPermission() -> ClipboardAccessStatus {
                lock.withLock {
                    callCount += 1
                    // Call 1: initial pre-loop check (.allowed)
                    // Call 2: primary flavor check (.allowed)
                    // Call 3+: fallback flavor check (revoked!)
                    return callCount <= 2 ? .allowed : transitionTo
                }
            }
            func reset(to status: ClipboardAccessStatus) {
                lock.withLock {
                    callCount = 0
                    transitionTo = status
                }
            }
        }
        final class CountingFallbackProvider: NSObject, NSPasteboardItemDataProvider {
            var utf8Reads = 0
            var genericReads = 0
            var onUTF8Read: (() -> Void)?
            func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
                if type.rawValue == "public.utf8-plain-text" {
                    utf8Reads += 1
                    onUTF8Read?()
                    item.setData(Data(), forType: type) // empty primary forces fallback attempt
                } else if type.rawValue == "public.text" {
                    genericReads += 1
                    item.setData(Data("should-not-be-read".utf8), forType: type)
                }
            }
        }

        let permBoardName = "winnel-r13-l4-perm-\(UUID().uuidString)"
        let permBoard = NSPasteboard(name: .init(permBoardName))
        defer { permBoard.releaseGlobally() }
        let permReader = PasteboardSnapshotReader(name: permBoardName)

        let permState = PerFlavorPermState()
        for revokedStatus in [ClipboardAccessStatus.denied, ClipboardAccessStatus.required] {
            permState.reset(to: revokedStatus)
            let provider = CountingFallbackProvider()
            let item = NSPasteboardItem()
            XCTAssertTrue(item.setDataProvider(provider, forTypes: [.init("public.utf8-plain-text"), .init("public.text")]))
            permBoard.clearContents()
            XCTAssertTrue(permBoard.writeObjects([item]))
            let expectedCount = permBoard.changeCount
            let result = await permReader.readPlainTextForSnippet(
                expectedChangeCount: expectedCount,
                maxUTF8Bytes: 4_096,
                preflightPermission: .allowed,
                beforeDataRead: nil,
                permissionCheck: { permState.nextPermission() }
            )
            XCTAssertEqual(
                result,
                revokedStatus == .denied ? .permissionDenied : .permissionRequired,
                "Revoking live permission after empty primary flavor must return \(revokedStatus)"
            )
            XCTAssertEqual(provider.utf8Reads, 1)
            XCTAssertEqual(provider.genericReads, 0, "Fallback provider must NEVER be invoked after live permission changes to \(revokedStatus)")
            withExtendedLifetime((item, provider)) {}
        }

        // Codex R13 L4 (part 2): Final invalid/empty flavor whose provider mutates the board MUST return
        // `.changed` (never fall through to `.unavailable`!).
        let changeBoardName = "winnel-r13-l4-change-\(UUID().uuidString)"
        let changeBoard = NSPasteboard(name: .init(changeBoardName))
        defer { changeBoard.releaseGlobally() }
        let changeReader = PasteboardSnapshotReader(name: changeBoardName)
        final class MutatingInvalidProvider: NSObject, NSPasteboardItemDataProvider {
            let board: NSPasteboard
            init(board: NSPasteboard) { self.board = board }
            func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
                item.setData(Data([0xFF, 0xFE]), forType: type) // invalid UTF-8 final flavor
                board.clearContents()
                board.setString("newer-copy-during-read", forType: .string)
            }
        }
        let mutatingProvider = MutatingInvalidProvider(board: changeBoard)
        let mutatingItem = NSPasteboardItem()
        XCTAssertTrue(mutatingItem.setDataProvider(mutatingProvider, forTypes: [.init("public.utf8-plain-text")]))
        changeBoard.clearContents()
        XCTAssertTrue(changeBoard.writeObjects([mutatingItem]))
        let initialChangeCount = changeBoard.changeCount
        let changedResult = await changeReader.readPlainTextForSnippet(
            expectedChangeCount: initialChangeCount,
            maxUTF8Bytes: 4_096,
            preflightPermission: .allowed,
            beforeDataRead: nil,
            permissionCheck: { .allowed }
        )
        XCTAssertEqual(changedResult, .changed, "Board mutation during final invalid flavor read must return .changed, not .unavailable")
        withExtendedLifetime((mutatingItem, mutatingProvider)) {}
    }

    @MainActor func testR14PassiveCaptureChecksSettledBoardImmediatelyAfterEveryProviderRead() async {
        // Codex R14 L7: If a lazy provider mutates the pasteboard while returning oversized (or invalid)
        // bytes during passive capture, `SnapshotRead.read` MUST immediately return `.skipped(.changed)`
        // rather than `.skipped(.oversized)` or parsing stale bytes.
        let boardName = "winnel-r14-l7-\(UUID().uuidString)"
        let board = NSPasteboard(name: .init(boardName))
        defer { board.releaseGlobally() }
        let reader = PasteboardSnapshotReader(name: boardName)

        final class OversizedMutatingProvider: NSObject, NSPasteboardItemDataProvider {
            let board: NSPasteboard
            init(board: NSPasteboard) { self.board = board }
            func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
                // Return bytes exceeding the 64-byte policy limit while mutating the pasteboard!
                item.setData(Data(repeating: 0x41, count: 256), forType: type)
                board.clearContents()
                board.setString("newer-copy-won", forType: .string)
            }
        }
        let provider = OversizedMutatingProvider(board: board)
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setDataProvider(provider, forTypes: [.init("public.utf8-plain-text")]))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([item]))
        let initialCount = board.changeCount

        var policy = CapturePolicy()
        policy.byteLimit = 64
        let result = await reader.read(
            policy: policy,
            source: SourceApplication(bundleIdentifier: "com.example.notes", name: "Notes"),
            excluded: [],
            previousForegroundID: nil,
            expectedChangeCount: initialCount,
            preflightPermission: .allowed
        )
        if case .skipped(let reason) = result {
            XCTAssertEqual(reason, .changed, "Board change during provider read must return .skipped(.changed) before size admission")
        } else {
            XCTFail("Expected .skipped(.changed), got \(result)")
        }
        withExtendedLifetime((item, provider)) {}
    }
}
