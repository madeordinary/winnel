import XCTest
import AppKit
import ImageIO
import WinnelCore
@testable import WinnelPlatform

final class PlatformTests: XCTestCase {
    @MainActor func testSyntheticRoundTripAndOwnMarker() throws {
        let board = NSPasteboard(name: .init("winnel-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let service = PasteboardService(pasteboard: board)
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("synthetic".utf8)), .init(type: "public.url", data: Data("https://example.invalid".utf8))])
        XCTAssertTrue(service.write(payload))
        if case .skipped(.marker) = service.readSnapshot() {} else { XCTFail("Own writes must not be ingested") }
        board.clearContents()
        let item = NSPasteboardItem()
        for representation in payload.representations { item.setData(representation.data, forType: .init(representation.type)) }
        XCTAssertTrue(board.writeObjects([item]))
        if case let .captured(result, _) = service.readSnapshot() { XCTAssertEqual(result, payload) } else { XCTFail("Synthetic copy expected") }
    }
    @MainActor func testConcealedUnknownAndExcluded() {
        let board = NSPasteboard(name: .init("winnel-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let service = PasteboardService(pasteboard: board)
        board.declareTypes([.string, .init("org.nspasteboard.ConcealedType")], owner: nil)
        board.setString("fixture secret", forType: .string)
        if case .skipped(.marker) = service.readSnapshot() {} else { XCTFail() }
        board.declareTypes([.init("com.example.private")], owner: nil)
        board.setString("fixture", forType: .init("com.example.private"))
        if case .skipped(.unsupported) = service.readSnapshot() {} else { XCTFail() }
        if case .skipped(.excluded) = service.readSnapshot(source: .init(bundleIdentifier: "safe"), excluded: ["excluded"], previousForegroundID: "excluded") {} else { XCTFail() }
    }
    @MainActor func testBoundsAndClearRace() {
        let board = NSPasteboard(name: .init("winnel-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        var policy = CapturePolicy(); policy.byteLimit = 1024
        let service = PasteboardService(pasteboard: board, policy: policy)
        board.declareTypes([.string], owner: nil); board.setString(String(repeating: "x", count: 900), forType: .string)
        if case .skipped(.oversized) = service.readSnapshot() {} else { XCTFail("JSON base64 overhead must count") }
        let approved = board.changeCount
        board.clearContents(); board.setString("new copy", forType: .string)
        XCTAssertFalse(service.clear(expectedChangeCount: approved))
        XCTAssertEqual(board.string(forType: .string), "new copy")
        XCTAssertTrue(service.clear(expectedChangeCount: board.changeCount))
    }
    @MainActor func testCompleteRawBudgetPrecedesImageParser() {
        let board = NSPasteboard(name: .init("winnel-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        var policy = CapturePolicy(); policy.byteLimit = 1024
        let service = PasteboardService(pasteboard: board, policy: policy)
        let item = NSPasteboardItem()
        item.setData(Data("invalid image".utf8), forType: .png)
        item.setData(Data(repeating: 0, count: 900), forType: .tiff)
        XCTAssertTrue(board.writeObjects([item]))
        if case .skipped(.oversized) = service.readSnapshot() {} else { XCTFail("The complete raw budget must reject before the earlier invalid image is parsed") }
    }
    @MainActor func testDerivedRTFTextMustFitFinalSerializedBudget() throws {
        let board = NSPasteboard(name: .init("winnel-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let rich = Data(("{\\rtf1\\ansi " + String(repeating: "x", count: 1000) + "}").utf8)
        let raw = ClipPayload(representations: [.init(type: "public.rtf", data: rich)])
        var policy = CapturePolicy(); policy.byteLimit = try XCTUnwrap(policy.serializedSize(raw)) + 256
        XCTAssertNotNil(policy.plainTextFromSafeRTF(rich))
        let item = NSPasteboardItem(); item.setData(rich, forType: .rtf)
        XCTAssertTrue(board.writeObjects([item]))
        if case .skipped(.oversized) = PasteboardService(pasteboard: board, policy: policy).readSnapshot() {} else { XCTFail("Derived plain text must count in the final serialized payload") }
    }
    @MainActor func testEscapedFileMetadataMustFitFinalSerializedBudget() throws {
        let board = NSPasteboard(name: .init("winnel-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let string = "file:///synthetic/" + String(repeating: "\"", count: 1000)
        let data = Data(string.utf8)
        let raw = ClipPayload(representations: [.init(type: "public.file-url", data: data)])
        var policy = CapturePolicy(); policy.byteLimit = try XCTUnwrap(policy.serializedSize(raw)) + 256
        let url = try XCTUnwrap(URL(string: string))
        let derived = ClipPayload(fileReferences: [.init(urlString: string, displayName: url.lastPathComponent)])
        XCTAssertGreaterThan(try XCTUnwrap(policy.serializedSize(derived)), policy.byteLimit)
        let item = NSPasteboardItem(); item.setData(data, forType: .fileURL)
        XCTAssertTrue(board.writeObjects([item]))
        if case .skipped(.oversized) = PasteboardService(pasteboard: board, policy: policy).readSnapshot() {} else { XCTFail("Escaped URL and display name must count in the final payload") }
    }
    @MainActor func testPauseResumeBaseline() async throws {
        let board = NSPasteboard(name: .init("winnel-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        var copies = 0
        let monitor = CaptureMonitor(service: .init(pasteboard: board), onCapture: { _, _ in copies += 1 })
        board.declareTypes([.string], owner: nil); board.setString("before enable", forType: .string)
        monitor.enable(); monitor.poll(); XCTAssertEqual(copies, 0)
        monitor.pause(); board.clearContents(); board.setString("during pause", forType: .string)
        monitor.resume(); monitor.poll(); XCTAssertEqual(copies, 0)
        board.clearContents(); board.setString("after resume", forType: .string)
        monitor.poll(); monitor.poll(); try await Task.sleep(for: .milliseconds(100)); XCTAssertEqual(copies, 1)
        monitor.suspend(); board.clearContents(); board.setString("suspended", forType: .string)
        monitor.poll(); monitor.poll(); try await Task.sleep(for: .milliseconds(100)); XCTAssertEqual(copies, 1); monitor.stop()
    }
    @MainActor func testLateWorkerCaptureIsDiscardedAfterPause() async throws {
        let board = NSPasteboard(name: .init("winnel-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        var copies = 0
        let monitor = CaptureMonitor(service: .init(pasteboard: board), onCapture: { _, _ in copies += 1 })
        monitor.enable()
        board.clearContents(); board.setString("synthetic pending", forType: .string)
        monitor.poll(); monitor.poll()
        monitor.pause()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(copies, 0)
        XCTAssertEqual(monitor.state, .paused)
        monitor.stop()
    }
    @MainActor func testRapidCopiesBetweenPollsCaptureOnlyLatestSnapshot() async throws {
        let board = NSPasteboard(name: .init("winnel-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        var captured: [String] = []
        let monitor = CaptureMonitor(service: .init(pasteboard: board), onCapture: { payload, _ in captured.append(payload.plainText ?? "") })
        monitor.enable()
        defer { monitor.stop() }
        // Ten real named-pasteboard changes before the polling loop can run.
        // Only the latest is recoverable: this deliberately measures nine missed copies.
        for index in 0..<10 { board.clearContents(); XCTAssertTrue(board.setString("burst-\(index)", forType: .string)) }
        monitor.poll(); monitor.poll()
        let deadline = Date().addingTimeInterval(2)
        while captured.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(captured, ["burst-9"])
        XCTAssertEqual(10 - captured.count, 9)
    }
    @MainActor func testMultipleFilesAreReferencesAndMultipleTextIsSkipped() {
        let board = NSPasteboard(name: .init("winnel-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let service = PasteboardService(pasteboard: board)
        let entries = ["file:///synthetic/one.txt", "file:///synthetic/two.txt"].map { value in
            let item = NSPasteboardItem(); item.setString(value, forType: .fileURL); return item
        }
        board.clearContents(); XCTAssertTrue(board.writeObjects(entries))
        if case let .captured(payload, _) = service.readSnapshot() {
            XCTAssertEqual(payload.fileReferences.map(\.urlString), ["file:///synthetic/one.txt", "file:///synthetic/two.txt"])
            XCTAssertTrue(payload.representations.isEmpty)
            XCTAssertTrue(payload.fileReferences.allSatisfy { $0.availability == .unknown })
        } else { XCTFail() }
        let texts = ["a", "b"].map { value in let item = NSPasteboardItem(); item.setString(value, forType: .string); return item }
        board.clearContents(); XCTAssertTrue(board.writeObjects(texts))
        if case .skipped(.unsupported) = service.readSnapshot() {} else { XCTFail() }
    }
    @MainActor func testPermissionPreflightWithoutClipboardChange() {
        let board = NSPasteboard(name: .init("winnel-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        var status: ClipboardAccessStatus = .denied
        var failures: [CaptureSkipReason] = []
        let monitor = CaptureMonitor(service: .init(pasteboard: board), onCapture: { _, _ in XCTFail("No payload should be read") }, onCaptureFailure: { failures.append($0) }, permissionStatus: { status })
        monitor.enable(); XCTAssertEqual(monitor.state, .paused); XCTAssertEqual(failures, [.permissionDenied])
        status = .required; monitor.resume(); XCTAssertEqual(monitor.state, .paused); XCTAssertEqual(failures.last, .permissionRequired)
        status = .allowed; monitor.resume(); XCTAssertEqual(monitor.state, .active)
        status = .denied; monitor.poll(); XCTAssertEqual(monitor.state, .paused); XCTAssertEqual(failures.last, .permissionDenied)
        monitor.stop()
    }
    @MainActor func testRTFOnlyPreservesRichBytesAndDerivesSearchableText() throws {
        let board = NSPasteboard(name: .init("winnel-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let service = PasteboardService(pasteboard: board)
        let rich = Data("{\\rtf1\\ansi\\deff0 {\\fonttbl {\\f0 Helvetica;}}\\f0\\fs24 Searchable \\b synthetic \\b0 text\\par second line}".utf8)
        board.declareTypes([.rtf], owner: nil); board.setData(rich, forType: .rtf)
        guard case let .captured(payload, _) = service.readSnapshot() else { return XCTFail("Safe RTF-only should capture") }
        XCTAssertEqual(payload.representations.first { $0.type == "public.rtf" }?.data, rich)
        let text = try XCTUnwrap(payload.plainText)
        XCTAssertTrue(text.contains("Searchable synthetic text")); XCTAssertTrue(text.contains("second line"))
        let item = ClipboardItem(copiedAt: Date(), kind: .richText, textPreview: text, searchText: text, payloadByteCount: payload.byteCount, fingerprint: payload.fingerprint)
        XCTAssertEqual(LibraryState(items: [item]).search("synthetic").map(\.id), [item.id])
        XCTAssertEqual(try Combination.preview([.init(item: item, payload: payload)], format: .newline), text)
    }
    @MainActor func testCocoaRTFRoundTripPreservesOriginalBytes() throws {
        let board = NSPasteboard(name: .init("winnel-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let service = PasteboardService(pasteboard: board)
        let text = "Synthetic bold text — café 🧪\nSecond line: https://example.com/winnel?sample=one%20two\n"
        let colors: [NSColor?] = [nil, .textColor, NSColor(white: 0.3, alpha: 1),
            NSColor(srgbRed: 0.2, green: 0.4, blue: 0.8, alpha: 1),
            NSColor(displayP3Red: 0.2, green: 0.4, blue: 0.8, alpha: 1),
            NSColor(calibratedRed: 0.2, green: 0.4, blue: 0.8, alpha: 1)]
        for color in colors {
            var attributes: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 18)]
            if let color { attributes[.foregroundColor] = color }
            let original = NSAttributedString(string: text, attributes: attributes)
            let rich = try original.data(from: NSRange(location: 0, length: original.length),
                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
            for includePlainText in [false, true] {
                let item = NSPasteboardItem(); item.setData(rich, forType: .rtf)
                if includePlainText { item.setString(text, forType: .string) }
                board.clearContents(); XCTAssertTrue(board.writeObjects([item]))
                guard case let .captured(payload, _) = service.readSnapshot() else { return XCTFail("Cocoa text formatting should capture") }
                XCTAssertEqual(payload.plainText, text)
                XCTAssertEqual(payload.representations.first { $0.type == "public.rtf" }?.data, rich)
                XCTAssertTrue(service.write(payload))
                XCTAssertEqual(board.data(forType: .rtf), rich)
                XCTAssertEqual(board.string(forType: .string), text)
            }
        }
    }
    func testCocoaRTFExtensionsStillRejectResourceDestinations() {
        let policy = CapturePolicy()
        let formatting = #"{\*\expandedcolortbl;\cssrgb\c0\c0\c0\cname textColor;}\pard\pardirnatural\partightenfactor0 "#
        for resource in [
            #"{\NeXTGraphic synthetic.png\width100\height100}"#,
            #"{\field{\*\fldinst INCLUDEPICTURE "https://example.invalid/image"}}"#,
            #"{\object\objdata 00}"#, #"{\pict\pngblip 00}"#,
            #"{\filetbl file:///synthetic/private.txt}"#,
            #"{\*\unknownDestination file:///synthetic/private.txt}"#, #"\bin4 test"#
        ] {
            for body in [formatting + resource, #"{\*\expandedcolortbl;"# + resource + "}"] {
                XCTAssertNil(policy.plainTextFromSafeRTF(Data((#"{\rtf1\ansi "# + body + "}").utf8)))
            }
        }
    }
    func testRTFExternalResourcesAndAttachmentsRejectedBeforeSystemParser() {
        let policy = CapturePolicy()
        for fixture in [
            "{\\rtf1{\\field{\\*\\fldinst INCLUDEPICTURE \"https://example.invalid/image\"}}}",
            "{\\rtf1{\\object\\objdata 00}}",
            "{\\rtf1{\\pict\\pngblip 00}}",
            "{\\rtf1{\\filetbl file:///synthetic/private.txt}}",
            "{\\rtf1{\\*\\unknownDestination file:///synthetic/private.txt}}"
        ] { XCTAssertNil(policy.plainTextFromSafeRTF(Data(fixture.utf8))) }
        XCTAssertNil(policy.plainTextFromSafeRTF(Data("{\\rtf1".utf8)))
        XCTAssertNil(policy.plainTextFromSafeRTF(Data(("{\\rtf1" + String(repeating: "{", count: 128) + String(repeating: "}", count: 129)).utf8)))
        var small = policy; small.byteLimit = 8
        XCTAssertNil(small.plainTextFromSafeRTF(Data("{\\rtf1 too large}".utf8)))
    }
    @MainActor func testFileOnlyWriteHasExactlyOneMarkedObjectPerReference() throws {
        let board = NSPasteboard(name: .init("winnel-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let service = PasteboardService(pasteboard: board)
        let urls = ["file:///synthetic/one.txt", "file:///synthetic/two.txt"]
        let payload = ClipPayload(fileReferences: urls.map { .init(urlString: $0, displayName: URL(string: $0)!.lastPathComponent) })
        XCTAssertTrue(service.write(payload))
        let items = try XCTUnwrap(board.pasteboardItems)
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.allSatisfy { $0.types.contains(PasteboardService.ownMarker) && $0.types.contains(.fileURL) })
        XCTAssertEqual(items.compactMap { $0.string(forType: .fileURL) }, urls)
        let readURLs = try XCTUnwrap(board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])
        XCTAssertEqual(readURLs.map(\.absoluteString), urls)
        let before = board.changeCount
        XCTAssertFalse(service.write(.init()))
        XCTAssertEqual(board.changeCount, before)
    }
    func testFileReferenceMetadataNeverImportsContents() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("winnel-file-metadata-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("fixture.txt")
        try Data("synthetic contents excluded".utf8).write(to: file)
        let reference = FileReference(urlString: file.absoluteString, displayName: "fixture.txt")
        XCTAssertEqual(FileReferenceMetadata.resolve(reference).availability, .available)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(FileReferenceMetadata.resolve(reference).availability, .unavailable)
        XCTAssertEqual(FileReferenceMetadata.resolve(.init(urlString: "relative/path", displayName: "path")).availability, .relative)
        XCTAssertEqual(FileReferenceMetadata.resolve(.init(urlString: "https://example.invalid/private", displayName: "private")).availability, .unavailable)
    }
    func testImageMetadataRejectsInvalidDataAndExcludedTransitions() {
        let policy = CapturePolicy()
        XCTAssertFalse(policy.permitsImage(Data("not an image".utf8)))
        XCTAssertNil(policy.thumbnail(Data("invalid".utf8)))
        XCTAssertFalse(policy.permits(source: nil, previous: "blocked", excluded: ["blocked"]))
        XCTAssertFalse(policy.permits(source: "blocked", previous: "safe", excluded: ["blocked"]))
    }
    func testImageDimensionsAndBoundedThumbnail() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 16, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let data = bytes as Data
        let policy = CapturePolicy()
        XCTAssertTrue(policy.permitsImage(data)); XCTAssertNotNil(policy.thumbnail(data))
        var restricted = policy; restricted.dimensionLimit = 3
        XCTAssertFalse(restricted.permitsImage(data)); XCTAssertNil(restricted.thumbnail(data))
        restricted = policy; restricted.pixelLimit = 7
        XCTAssertFalse(restricted.permitsImage(data))
        XCTAssertNil(policy.thumbnail(data, maximumDimension: 1024))
        XCTAssertEqual(policy.imageDescriptor(data, type: "public.png"), "PNG image · 4 × 2")
        XCTAssertEqual(policy.imageDescriptor(Data("invalid".utf8), type: "public.jpeg"), "JPEG image")
        XCTAssertNil(policy.imageDescriptor(data, type: "public.heic"))
    }
    @MainActor func testMonitorReportsOversizedCopyButKeepsConcealedCopySilent() async throws {
        let board = NSPasteboard(name: .init("winnel-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        var policy = CapturePolicy(); policy.byteLimit = 2_048
        var captured: [String] = []; var skipped: [CaptureSkipReason] = []
        let monitor = CaptureMonitor(service: .init(pasteboard: board, policy: policy), onCapture: { payload, _ in captured.append(payload.plainText ?? "") }, onCaptureSkipped: { skipped.append($0) })
        monitor.enable()
        defer { monitor.stop() }
        func settle(_ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(2)
            while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        }
        board.clearContents(); XCTAssertTrue(board.setString(String(repeating: "x", count: 4_000), forType: .string))
        monitor.poll(); monitor.poll()
        try await settle { !skipped.isEmpty }
        XCTAssertEqual(skipped, [.oversized]); XCTAssertTrue(captured.isEmpty)
        // An oversized copy that is also marked concealed stays silent.
        let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        board.declareTypes([.string, concealed], owner: nil); board.setString(String(repeating: "s", count: 4_000), forType: .string); board.setData(Data(), forType: concealed)
        monitor.poll(); monitor.poll()
        // Let the concealed read finish before the next change, so it is actually evaluated.
        try await settle { !monitor.hasPendingRead }
        board.clearContents(); XCTAssertTrue(board.setString("synthetic sentinel", forType: .string))
        monitor.poll(); monitor.poll()
        try await settle { !captured.isEmpty }
        XCTAssertEqual(captured, ["synthetic sentinel"])
        XCTAssertEqual(skipped, [.oversized])
    }
    @MainActor func testSkipReportsStaySilentWhenAMarkerIsPresentAtReportTime() {
        let board = NSPasteboard(name: .init("winnel-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents(); board.setString("synthetic plain", forType: .string)
        XCTAssertTrue(CaptureMonitor.mayReportSkip(on: board))
        // A provider can add a marker after the size check without a new change count.
        board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        XCTAssertFalse(CaptureMonitor.mayReportSkip(on: board))
        board.clearContents(); board.declareTypes([.string, .init("org.nspasteboard.TransientType")], owner: nil); board.setString("synthetic transient", forType: .string)
        XCTAssertFalse(CaptureMonitor.mayReportSkip(on: board))
    }
    @MainActor func testModifierWaitRechecksCurrentActionAndCancellation() async throws {
        var stillCurrent = true
        let changedAtReadiness = await PasteTargetService.waitUntilReady(isCurrent: { stillCurrent }, isReady: { stillCurrent = false; return true })
        XCTAssertFalse(changedAtReadiness)
        let wait = Task { await PasteTargetService.waitUntilReady(isCurrent: { true }, isReady: { false }) }
        wait.cancel()
        let cancelled = await wait.value
        XCTAssertFalse(cancelled)
        var ready = false
        let release = Task { try await Task.sleep(for: .milliseconds(30)); ready = true }
        let allowed = await PasteTargetService.waitUntilReady(isCurrent: { true }, isReady: { ready })
        try await release.value
        XCTAssertTrue(allowed)
    }
    @MainActor func testPasteCompatibilityDefaultsClosed() {
        let service = PasteTargetService()
        XCTAssertTrue(service.compatibilityRules.isEmpty)
        XCTAssertNil(service.captureTarget())
    }

    @MainActor func testLoweringCaptureLimitRejectsNewCopiesWithoutBreakingOutboundWrite() {
        let board = NSPasteboard(name: .init("winnel-limit-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        var policy = CapturePolicy()
        policy.byteLimit = 512
        let service = PasteboardService(pasteboard: board, policy: policy)

        let largerText = String(repeating: "x", count: 1024)
        board.clearContents(); board.setString(largerText, forType: .string)
        if case .skipped(.oversized) = service.readSnapshot() {} else { XCTFail("Oversized copy above lowered capture limit must be skipped") }

        let existingSaved = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data(largerText.utf8))])
        XCTAssertTrue(service.write(existingSaved), "Outbound Copy must keep the 20 MiB ceiling even when capture limit is lowered")
        XCTAssertEqual(board.string(forType: .string), largerText)
    }

    @MainActor func testSkippedImageKindExcludesImagesEvenInMixedPasteboardItemsAndPreservesMarkerSilence() {
        let board = NSPasteboard(name: .init("winnel-kind-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        var policy = CapturePolicy()
        policy.skippedKinds = [.image]
        let service = PasteboardService(pasteboard: board, policy: policy)

        // Mixed URL + PNG: URL stays, PNG is never requested or stored.
        let mixed = NSPasteboardItem()
        mixed.setString("https://example.invalid/mixed", forType: .URL)
        mixed.setData(Data([0x89, 0x50, 0x4E, 0x47]), forType: .png)
        board.clearContents(); board.writeObjects([mixed])
        if case .captured(let payload, _) = service.readSnapshot() {
            XCTAssertFalse(payload.containsAnyKind([.image]))
            XCTAssertEqual(payload.urlString, "https://example.invalid/mixed")
        } else {
            XCTFail("Expected mixed item to retain permitted URL while dropping disabled PNG")
        }

        // Image-only item: rejected cleanly with .filteredKind before decoding.
        let imageOnly = NSPasteboardItem()
        imageOnly.setData(Data([0x89, 0x50, 0x4E, 0x47]), forType: .png)
        board.clearContents(); board.writeObjects([imageOnly])
        if case .skipped(.filteredKind) = service.readSnapshot() {} else { XCTFail("Expected image-only item to return .filteredKind") }

        // Concealed marker still takes precedence over kind filtering and stays silent.
        let concealed = NSPasteboardItem()
        concealed.setData(Data([0x89, 0x50, 0x4E, 0x47]), forType: .png)
        concealed.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        board.clearContents(); board.writeObjects([concealed])
        if case .skipped(.marker) = service.readSnapshot() {} else { XCTFail("Concealed marker must take precedence over kind filter") }
    }

    @MainActor func testSingleFileFinderCopyCapturesSingleReferenceAndSkipsRedundantTIFF() throws {
        let board = NSPasteboard(name: .init("winnel-finder-single-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let service = PasteboardService(pasteboard: board)

        // H10 regression: Finder copies a single file as fileURL + filename string + icon TIFF.
        // Winnel must classify it as a pure file reference without failing on icon TIFF bytes.
        let finderItem = NSPasteboardItem()
        finderItem.setString("file:///synthetic/report.pdf", forType: .fileURL)
        finderItem.setString("report.pdf", forType: .string)
        finderItem.setData(Data("not-a-valid-icon-tiff".utf8), forType: .tiff)
        board.clearContents(); XCTAssertTrue(board.writeObjects([finderItem]))
        if case .captured(let payload, _) = service.readSnapshot() {
            XCTAssertEqual(payload.fileReferences.count, 1)
            XCTAssertEqual(payload.fileReferences.first?.urlString, "file:///synthetic/report.pdf")
            XCTAssertTrue(payload.representations.isEmpty)
            // Writing back must emit a single pasteboard item carrying both fileURL and ownMarker.
            XCTAssertTrue(service.write(payload))
            XCTAssertEqual(board.pasteboardItems?.count, 1)
        } else {
            XCTFail("Single-file Finder copy must capture as a file reference")
        }

        // Valid PNG + oversized uncompressed TIFF companion must skip redundant TIFF and succeed.
        let context = try XCTUnwrap(CGContext(data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 16, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let cgImage = try XCTUnwrap(context.makeImage())
        let pngData = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(pngData, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        var tightPolicy = CapturePolicy(); tightPolicy.byteLimit = 2_048
        let tightService = PasteboardService(pasteboard: board, policy: tightPolicy)
        let imgItem = NSPasteboardItem()
        imgItem.setData(pngData as Data, forType: .png)
        imgItem.setData(Data(repeating: 0x42, count: 4_096), forType: .tiff)
        board.clearContents(); XCTAssertTrue(board.writeObjects([imgItem]))
        if case .captured(let payload, _) = tightService.readSnapshot() {
            XCTAssertEqual(payload.representations.map(\.type), ["public.png"])
        } else {
            XCTFail("Valid PNG companion should skip redundant uncompressed TIFF")
        }
    }

    @MainActor func testLegacyPasswordManagerMarkersAndExpandedSafeRTFControls() {
        let board = NSPasteboard(name: .init("winnel-legacy-markers-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let service = PasteboardService(pasteboard: board)
        let policy = CapturePolicy()
        for legacy in [
            "com.agilebits.onepassword",
            "com.apple.password",
            "de.petermaurer.TransientPasteboardType",
            "com.typeit4me.clipping",
            "Pasteboard generator type",
            "net.antelle.keeweb",
            "com.nspasteboard.ConcealedType"
        ] {
            XCTAssertTrue(CapturePolicy.blockedMarkers.contains(legacy), "Expected \(legacy) to be in blockedMarkers")
            board.declareTypes([.string, .init(legacy)], owner: nil)
            board.setString("secret", forType: .string)
            board.setData(Data(), forType: .init(legacy))
            if case .skipped(.marker) = service.readSnapshot() {} else {
                XCTFail("Expected \(legacy) to skip with .marker")
            }
        }
        let cocoaRTF = Data("{\\rtf1\\ansi\\pardeftab720\\chcbpat2\\strokewidth0\\dn2 Hello Cocoa}".utf8)
        XCTAssertEqual(policy.plainTextFromSafeRTF(cocoaRTF), "Hello Cocoa")
    }

    private final class SyntheticAXNode {
        let id: String
        var menuBar: SyntheticAXNode?
        var childrenResult: (AXError, [SyntheticAXNode]?)
        var cmdCharResult: (AXAttributeReadStatus, String?)
        var cmdModifiersResult: (AXError, Int?)
        var cmdVirtualKeyResult: (AXError, Int?)
        var enabledResult: (AXError, Bool?)
        var enabledDelayMs: Int
        init(
            id: String,
            menuBar: SyntheticAXNode? = nil,
            childrenResult: (AXError, [SyntheticAXNode]?) = (.attributeUnsupported, nil),
            cmdCharResult: (AXAttributeReadStatus, String?) = (.unsupported, nil),
            cmdModifiersResult: (AXError, Int?) = (.attributeUnsupported, nil),
            cmdVirtualKeyResult: (AXError, Int?) = (.attributeUnsupported, nil),
            enabledResult: (AXError, Bool?) = (.success, true),
            enabledDelayMs: Int = 0
        ) {
            self.id = id
            self.menuBar = menuBar
            self.childrenResult = childrenResult
            self.cmdCharResult = cmdCharResult
            self.cmdModifiersResult = cmdModifiersResult
            self.cmdVirtualKeyResult = cmdVirtualKeyResult
            self.enabledResult = enabledResult
            self.enabledDelayMs = enabledDelayMs
        }
    }

    private struct SyntheticAXMenuReader: PasteMenuAXReader {
        func elementAttribute(_ element: SyntheticAXNode, _ name: String, deadline: ContinuousClock.Instant) -> (status: AXError, element: SyntheticAXNode?) {
            guard ContinuousClock.now < deadline else { return (.cannotComplete, nil) }
            if name == kAXMenuBarAttribute {
                return element.menuBar.map { (.success, $0) } ?? (.attributeUnsupported, nil)
            }
            return (.attributeUnsupported, nil)
        }
        func childElements(_ element: SyntheticAXNode, deadline: ContinuousClock.Instant) -> (status: AXError, elements: [SyntheticAXNode]?) {
            guard ContinuousClock.now < deadline else { return (.cannotComplete, nil) }
            return element.childrenResult
        }
        func readStringAttribute(_ element: SyntheticAXNode, _ name: String, deadline: ContinuousClock.Instant) -> (status: AXAttributeReadStatus, value: String?) {
            guard ContinuousClock.now < deadline else { return (.failed, nil) }
            if name == kAXMenuItemCmdCharAttribute { return element.cmdCharResult }
            return (.unsupported, nil)
        }
        func readIntAttribute(_ element: SyntheticAXNode, _ name: String, deadline: ContinuousClock.Instant) -> (status: AXError, value: Int?) {
            guard ContinuousClock.now < deadline else { return (.cannotComplete, nil) }
            if name == kAXMenuItemCmdModifiersAttribute { return element.cmdModifiersResult }
            if name == kAXMenuItemCmdVirtualKeyAttribute { return element.cmdVirtualKeyResult }
            return (.attributeUnsupported, nil)
        }
        func readBoolAttribute(_ element: SyntheticAXNode, _ name: String, deadline: ContinuousClock.Instant) -> (status: AXError, value: Bool?) {
            guard ContinuousClock.now < deadline else { return (.cannotComplete, nil) }
            if name == kAXEnabledAttribute {
                if element.enabledDelayMs > 0 {
                    usleep(useconds_t(element.enabledDelayMs * 1_000))
                }
                return element.enabledResult
            }
            return (.attributeUnsupported, nil)
        }
        func prepareMatchedElement(_ element: SyntheticAXNode) -> SyntheticAXNode { element }
    }

    @MainActor func testScanPasteMenuItemFailsClosedOnErrorsTruncationAmbiguityAndDeadlines() {
        let reader = SyntheticAXMenuReader()
        func wrapMenus(_ menus: [[SyntheticAXNode]]) -> SyntheticAXNode {
            let apple = SyntheticAXNode(id: "apple", childrenResult: (.success, []))
            let barItems = [apple] + menus.enumerated().map { idx, items in
                let submenu = SyntheticAXNode(id: "sub-\(idx)", childrenResult: (.success, items))
                return SyntheticAXNode(id: "bar-\(idx)", childrenResult: (.success, [submenu]))
            }
            let menuBar = SyntheticAXNode(id: "menubar", childrenResult: (.success, barItems))
            return SyntheticAXNode(id: "app", menuBar: menuBar)
        }
        func pasteItem(_ id: String = "paste", enabled: Bool = true, delayMs: Int = 0) -> SyntheticAXNode {
            SyntheticAXNode(
                id: id,
                childrenResult: (.noValue, nil),
                cmdCharResult: (.present, "V"),
                cmdModifiersResult: (.success, 0),
                cmdVirtualKeyResult: (.noValue, nil),
                enabledResult: (.success, enabled),
                enabledDelayMs: delayMs
            )
        }
        let generousDeadline = ContinuousClock.now.advanced(by: .seconds(2))

        // 1. Modifier timeout/failure on a "V" item must return .indeterminate (never .confirmedAbsent).
        let modTimeoutItem = SyntheticAXNode(
            id: "mod-timeout",
            cmdCharResult: (.present, "V"),
            cmdModifiersResult: (.cannotComplete, nil)
        )
        if case .indeterminate = PasteTargetService.scanPasteMenuItem(in: wrapMenus([[modTimeoutItem]]), reader: reader, requireEnabled: true, deadline: generousDeadline) {} else {
            XCTFail("Modifier read error must return .indeterminate")
        }

        // 2. Virtual-key read error on a candidate must return .indeterminate (never .enabled).
        let vkErrItem = SyntheticAXNode(
            id: "vk-err",
            cmdCharResult: (.present, "V"),
            cmdModifiersResult: (.success, 0),
            cmdVirtualKeyResult: (.cannotComplete, nil)
        )
        if case .indeterminate = PasteTargetService.scanPasteMenuItem(in: wrapMenus([[vkErrItem]]), reader: reader, requireEnabled: true, deadline: generousDeadline) {} else {
            XCTFail("Virtual-key read error must return .indeterminate")
        }

        // 3. Children read error on a candidate must return .indeterminate (never .enabled).
        let childErrItem = SyntheticAXNode(
            id: "child-err",
            childrenResult: (.cannotComplete, nil),
            cmdCharResult: (.present, "V"),
            cmdModifiersResult: (.success, 0),
            cmdVirtualKeyResult: (.noValue, nil)
        )
        if case .indeterminate = PasteTargetService.scanPasteMenuItem(in: wrapMenus([[childErrItem]]), reader: reader, requireEnabled: true, deadline: generousDeadline) {} else {
            XCTFail("Children read error must return .indeterminate")
        }

        // 4. Disabled Paste item beyond maxMenuItemsPerMenu (80) must return .indeterminate (never .confirmedAbsent).
        let filler = (0..<80).map { SyntheticAXNode(id: "filler-\($0)") }
        let overflowMenu = filler + [pasteItem("late-disabled", enabled: false)]
        if case .indeterminate = PasteTargetService.scanPasteMenuItem(in: wrapMenus([overflowMenu]), reader: reader, requireEnabled: true, deadline: generousDeadline) {} else {
            XCTFail("Exceeded menu item cap must return .indeterminate")
        }

        // 5. One valid match in Menu 1 + AX read error in Menu 2 must return .indeterminate (could hide duplicate ⌘V).
        let failingMenu2Item = SyntheticAXNode(id: "bad-item", cmdCharResult: (.failed, nil))
        if case .indeterminate = PasteTargetService.scanPasteMenuItem(in: wrapMenus([[pasteItem()], [failingMenu2Item]]), reader: reader, requireEnabled: true, deadline: generousDeadline) {} else {
            XCTFail("AX error in later menu after finding one match must return .indeterminate")
        }

        // 6. Deadline overrun during final kAXEnabledAttribute read must return .indeterminate (never .enabled).
        let slowPaste = pasteItem("slow-paste", enabled: true, delayMs: 40)
        let tightDeadline = ContinuousClock.now.advanced(by: .milliseconds(15))
        if case .indeterminate = PasteTargetService.scanPasteMenuItem(in: wrapMenus([[slowPaste]]), reader: reader, requireEnabled: true, deadline: tightDeadline) {} else {
            XCTFail("Deadline overrun during enabled-state read must return .indeterminate")
        }

        // 7. Unavailable container children must return .indeterminate (never .confirmedAbsent or .enabled).
        let unreadableMenuBarItem = SyntheticAXNode(id: "bar-unreadable", childrenResult: (.noValue, nil))
        let validEditMenu = SyntheticAXNode(id: "bar-edit", childrenResult: (.success, [SyntheticAXNode(id: "sub-edit", childrenResult: (.success, [pasteItem("ok", enabled: true)]))]))
        let appWithUnreadableLaterMenu = SyntheticAXNode(
            id: "app-unreadable-later",
            menuBar: SyntheticAXNode(id: "mb", childrenResult: (.success, [SyntheticAXNode(id: "apple", childrenResult: (.success, [])), validEditMenu, unreadableMenuBarItem]))
        )
        if case .indeterminate = PasteTargetService.scanPasteMenuItem(in: appWithUnreadableLaterMenu, reader: reader, requireEnabled: true, deadline: generousDeadline) {} else {
            XCTFail("Unavailable container children in later menu must return .indeterminate even after 1 match")
        }

        // 8. Nested submenu containing a disabled Paste item must be inspected (returns .disabled, never .confirmedAbsent).
        let nestedSubmenu = SyntheticAXNode(id: "nested-sub", childrenResult: (.success, [pasteItem("nested-disabled", enabled: false)]))
        let parentItem = SyntheticAXNode(id: "submenu-parent", childrenResult: (.success, [nestedSubmenu]))
        if case .disabled = PasteTargetService.scanPasteMenuItem(in: wrapMenus([[parentItem]]), reader: reader, requireEnabled: true, deadline: generousDeadline) {} else {
            XCTFail("Nested disabled Paste item inside submenu must be detected as .disabled")
        }

        // 9. Disabled ⌘V in first menu (index 0) must NOT be skipped; disabled ⌘V with virtual key 9 must return .indeterminate.
        let menu0WithDisabledPaste = SyntheticAXNode(id: "bar-0", childrenResult: (.success, [SyntheticAXNode(id: "sub-0", childrenResult: (.success, [pasteItem("m0-disabled", enabled: false)]))]))
        let appWithMenu0Paste = SyntheticAXNode(id: "app-m0", menuBar: SyntheticAXNode(id: "mb0", childrenResult: (.success, [menu0WithDisabledPaste])))
        if case .disabled = PasteTargetService.scanPasteMenuItem(in: appWithMenu0Paste, reader: reader, requireEnabled: true, deadline: generousDeadline) {} else {
            XCTFail("Disabled ⌘V in menu index 0 must be detected as .disabled")
        }
        let vk9DisabledPaste = SyntheticAXNode(
            id: "vk9-disabled",
            childrenResult: (.noValue, nil),
            cmdCharResult: (.present, "V"),
            cmdModifiersResult: (.success, 0),
            cmdVirtualKeyResult: (.success, 9),
            enabledResult: (.success, false)
        )
        if case .indeterminate = PasteTargetService.scanPasteMenuItem(in: wrapMenus([[vk9DisabledPaste]]), reader: reader, requireEnabled: true, deadline: generousDeadline) {} else {
            XCTFail("⌘V item reporting non-zero virtual key (e.g. 9) must fail closed as .indeterminate")
        }
        // Virtual-key-only Command shortcut (no CmdChar, virtual key 9, Command modifiers 0) must ALSO return .indeterminate,
        // while unrelated virtual-key special shortcuts like ⌘⌫ (vk 51) must NOT poison a clean menu scan.
        let vkOnlyDisabledPaste = SyntheticAXNode(
            id: "vk-only-disabled",
            childrenResult: (.noValue, nil),
            cmdCharResult: (.unsupported, nil),
            cmdModifiersResult: (.success, 0),
            cmdVirtualKeyResult: (.success, 9),
            enabledResult: (.success, false)
        )
        if case .indeterminate = PasteTargetService.scanPasteMenuItem(in: wrapMenus([[vkOnlyDisabledPaste]]), reader: reader, requireEnabled: true, deadline: generousDeadline, commandVKeyCode: 9) {} else {
            XCTFail("Virtual-key-only Command+V shortcut without CmdChar must fail closed as .indeterminate")
        }
        // Custom layout mapping keyCode 0 to V must also fail closed when a menu item has vk == 0 + Command modifier.
        let vkZeroPaste = SyntheticAXNode(
            id: "vk-zero-paste",
            childrenResult: (.noValue, nil),
            cmdCharResult: (.unsupported, nil),
            cmdModifiersResult: (.success, 0),
            cmdVirtualKeyResult: (.success, 0),
            enabledResult: (.success, false)
        )
        if case .indeterminate = PasteTargetService.scanPasteMenuItem(in: wrapMenus([[vkZeroPaste]]), reader: reader, requireEnabled: true, deadline: generousDeadline, commandVKeyCode: 0) {} else {
            XCTFail("Virtual-key 0 matching layout Command+V keyCode 0 must fail closed as .indeterminate")
        }
        let cmdDeleteSpecialItem = SyntheticAXNode(
            id: "cmd-delete",
            childrenResult: (.noValue, nil),
            cmdCharResult: (.unsupported, nil),
            cmdModifiersResult: (.success, 0),
            cmdVirtualKeyResult: (.success, 51),
            enabledResult: (.success, true)
        )
        if case .enabled(let found) = PasteTargetService.scanPasteMenuItem(in: wrapMenus([[cmdDeleteSpecialItem, pasteItem("ok-with-delete", enabled: true)]]), reader: reader, requireEnabled: true, deadline: generousDeadline, commandVKeyCode: 9) {
            XCTAssertEqual(found.id, "ok-with-delete")
        } else {
            XCTFail("Unrelated Command+Delete (vk 51) menu item must not make an otherwise clean menu scan indeterminate")
        }
        // Under IME/nil layout resolution, ⌘⌫ (vk 51) + enabled Paste must still allow menuItemAXPress!
        if case .enabled(let found) = PasteTargetService.scanPasteMenuItem(in: wrapMenus([[cmdDeleteSpecialItem, pasteItem("ok-under-ime", enabled: true)]]), reader: reader, requireEnabled: true, deadline: generousDeadline, commandVKeyCode: nil) {
            XCTAssertEqual(found.id, "ok-under-ime")
        } else {
            XCTFail("Under nil/IME commandVKeyCode, ⌘⌫ (vk 51) + Paste must still return .enabled")
        }

        // 10. Clean cases still return exact .confirmedAbsent, .disabled, and .enabled.
        if case .confirmedAbsent = PasteTargetService.scanPasteMenuItem(in: wrapMenus([[SyntheticAXNode(id: "copy", cmdCharResult: (.present, "C"))]]), reader: reader, requireEnabled: true, deadline: generousDeadline) {} else {
            XCTFail("Clean menu without ⌘V must return .confirmedAbsent")
        }
        if case .disabled = PasteTargetService.scanPasteMenuItem(in: wrapMenus([[pasteItem("disabled", enabled: false)]]), reader: reader, requireEnabled: true, deadline: generousDeadline) {} else {
            XCTFail("Clean disabled ⌘V must return .disabled")
        }
        if case .enabled(let found) = PasteTargetService.scanPasteMenuItem(in: wrapMenus([[pasteItem("ok", enabled: true)]]), reader: reader, requireEnabled: true, deadline: generousDeadline) {
            XCTAssertEqual(found.id, "ok")
        } else {
            XCTFail("Clean enabled ⌘V must return .enabled")
        }
    }

    @MainActor func testIgnoreNextCopyReconcilesAcrossPauseSuspendExpiryRearmAndMetadataRace() async {
        let board = NSPasteboard(name: .init("winnel-ignore-r2-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let service = PasteboardService(pasteboard: board)
        var captured: [String] = []
        var consumedCount = 0
        var expiredCount = 0
        let monitor = CaptureMonitor(
            service: service,
            onCapture: { payload, _ in captured.append(payload.plainText ?? "") },
            permissionStatus: { .allowed },
            frontmostApplicationProvider: { ("com.example.notes", "Notes") }
        )
        monitor.onIgnoreNextCopyConsumed = { consumedCount += 1 }
        monitor.onIgnoreNextCopyExpired = { expiredCount += 1 }
        monitor.enable()

        // 1. Unpolled sensitive copy before pause() must still be recorded in ignoredChangeCount across resume().
        XCTAssertTrue(monitor.armIgnoreNextCopy(expiresAfter: 60))
        board.clearContents(); board.setString("secret-before-pause", forType: .string)
        let pausedSecretCount = board.changeCount
        monitor.pause()
        XCTAssertFalse(monitor.ignoreNextCopyActive)
        XCTAssertEqual(consumedCount, 1)
        monitor.resume()
        XCTAssertFalse(monitor.permitsSnippetClipboard(changeCount: pausedSecretCount, currentExclusions: []), "Paused unpolled ignored copy must remain blocked for {{clipboard}} after resume")
        XCTAssertTrue(monitor.isIgnoredChangeCount(pausedSecretCount))

        // 2. Unpolled sensitive copy before suspend() must remain blocked after resume().
        XCTAssertTrue(monitor.armIgnoreNextCopy(expiresAfter: 60))
        board.clearContents(); board.setString("secret-before-suspend", forType: .string)
        let suspendedSecretCount = board.changeCount
        monitor.suspend()
        monitor.resume()
        XCTAssertFalse(monitor.permitsSnippetClipboard(changeCount: suspendedSecretCount, currentExclusions: []))

        // 3. Copy made inside the armed window but polled after expiry must be ignored, not captured.
        let t0 = Date()
        XCTAssertTrue(monitor.armIgnoreNextCopy(expiresAfter: 60, now: t0))
        board.clearContents(); board.setString("secret-just-before-expiry", forType: .string)
        let preExpiryCount = board.changeCount
        let expiredBefore = expiredCount
        monitor.poll(now: t0.addingTimeInterval(61))
        monitor.poll(now: t0.addingTimeInterval(62))
        await monitor.waitForPendingRead()
        XCTAssertEqual(expiredCount, expiredBefore, "Pre-expiry copy should be consumed rather than expired")
        XCTAssertFalse(captured.contains("secret-just-before-expiry"))
        XCTAssertTrue(monitor.isIgnoredChangeCount(preExpiryCount))

        // 4. Unpolled copy before re-arming stays ignored while fresh arm waits for the next copy.
        XCTAssertTrue(monitor.armIgnoreNextCopy(expiresAfter: 60))
        board.clearContents(); board.setString("secret-before-rearm", forType: .string)
        let rearmSecretCount = board.changeCount
        XCTAssertTrue(monitor.armIgnoreNextCopy(expiresAfter: 60))
        XCTAssertTrue(monitor.isIgnoredChangeCount(rearmSecretCount))
        XCTAssertTrue(monitor.ignoreNextCopyActive)

        // 5. Metadata race: external copy arrives between sampling changeCount and reading pasteboardItems.
        board.clearContents() // empty non-qualifying change first
        var injectedRace = false
        monitor.beforeIgnoreNextCopyMetadataInspection = {
            guard !injectedRace else { return }
            injectedRace = true
            board.clearContents()
            board.setString("racing-secret", forType: .string)
        }
        monitor.poll()
        monitor.beforeIgnoreNextCopyMetadataInspection = nil
        let racingCount = board.changeCount
        XCTAssertTrue(injectedRace)
        XCTAssertFalse(monitor.ignoreNextCopyActive, "Qualifying racing copy must consume Ignore Next Copy on its actual generation")
        XCTAssertTrue(monitor.isIgnoredChangeCount(racingCount), "Ignored generation must match the racing external copy, not the stale empty generation")
        monitor.poll(); monitor.poll()
        await monitor.waitForPendingRead()
        XCTAssertFalse(captured.contains("racing-secret"))

        // 6. External empty clearContents() while armed stays ARMED during live polling (so a
        //    password-manager auto-clear does not burn the one-shot), while blocking {{clipboard}}
        //    on that generation, consuming a subsequent copy, AND failing closed if canceled while empty.
        XCTAssertTrue(monitor.armIgnoreNextCopy(expiresAfter: 60))
        board.clearContents()
        let emptyExternalCount = board.changeCount
        monitor.poll()
        XCTAssertTrue(monitor.ignoreNextCopyActive, "External empty clear must keep Ignore Next Copy armed during polling")
        XCTAssertTrue(monitor.isIgnoredChangeCount(emptyExternalCount))
        XCTAssertFalse(monitor.permitsSnippetClipboard(changeCount: emptyExternalCount, currentExclusions: []))
        // Canceling while unresolved empty still fails closed on that generation for {{clipboard}}.
        _ = monitor.disarmIgnoreNextCopy()
        XCTAssertTrue(monitor.isIgnoredChangeCount(emptyExternalCount))
        XCTAssertFalse(monitor.permitsSnippetClipboard(changeCount: emptyExternalCount, currentExclusions: []))

        // If a real copy arrives AFTER an external clear while still armed, that real copy is ignored.
        XCTAssertTrue(monitor.armIgnoreNextCopy(expiresAfter: 60))
        board.clearContents()
        monitor.poll()
        XCTAssertTrue(monitor.ignoreNextCopyActive)
        board.setString("secret-after-auto-clear", forType: .string)
        let afterClearCount = board.changeCount
        monitor.poll(); monitor.poll()
        await monitor.waitForPendingRead()
        XCTAssertFalse(monitor.ignoreNextCopyActive)
        XCTAssertTrue(monitor.isIgnoredChangeCount(afterClearCount))
        XCTAssertFalse(captured.contains("secret-after-auto-clear"))

        // 7. Explicit Cancel (disarmIgnoreNextCopy) after an unpolled sensitive copy must STILL protect it.
        XCTAssertTrue(monitor.armIgnoreNextCopy(expiresAfter: 60))
        board.clearContents(); board.setString("secret-before-cancel", forType: .string)
        let canceledSecretCount = board.changeCount
        let consumedOnCancel = monitor.disarmIgnoreNextCopy()
        XCTAssertTrue(consumedOnCancel, "Canceling Ignore Next Copy after an unpolled external copy must reconcile and protect it")
        XCTAssertTrue(monitor.isIgnoredChangeCount(canceledSecretCount))
        XCTAssertFalse(monitor.permitsSnippetClipboard(changeCount: canceledSecretCount, currentExclusions: []))
        monitor.poll(); monitor.poll()
        await monitor.waitForPendingRead()
        XCTAssertFalse(captured.contains("secret-before-cancel"))

        // 7. clearReturningChangeCount returns exact change count; writeReturningReceipt verifies per-write token.
        let beforeClear = board.changeCount
        let clearCount = service.clearReturningChangeCount(expectedChangeCount: beforeClear)
        XCTAssertNotNil(clearCount)
        XCTAssertEqual(clearCount, board.changeCount)

        let writePayload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("verified-write".utf8))])
        let receipt = try? XCTUnwrap(service.writeReturningReceipt(writePayload))
        XCTAssertNotNil(receipt)
        if let receipt {
            XCTAssertTrue(service.matchesWriteReceipt(receipt))
            board.clearContents(); board.setString("external-overwrite", forType: .string)
            XCTAssertFalse(service.matchesWriteReceipt(receipt), "External clipboard change must invalidate write receipt")
        }
        monitor.stop()
    }
}
