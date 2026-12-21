import XCTest
@testable import WinnelCore

final class Wave2CoreTests: XCTestCase {
    func testManifestV4RoundTripsAllWave2FieldsAndPreservesUnknownPresets() throws {
        let now = Date(timeIntervalSinceReferenceDate: 790_000_000)
        var settings = Settings()
        settings.onboardingComplete = true
        settings.automaticImageOCREnabled = true
        settings.vaultLockEnabled = true
        settings.vaultLockTimeoutMinutes = 5
        settings.pauseCaptureWhileLocked = true
        // Include an unrecognized future preset ID alongside known presets to prove forward compatibility.
        settings.enabledSecretIgnorePresets = [SecretIgnorePreset.awsAccessKeys.rawValue, "future_v041_preset"]
        settings.customIgnoreRules = [
            ContentIgnoreRule(name: "Corp Token", pattern: "corp-secret-", isEnabled: true),
            ContentIgnoreRule(name: "Disabled Rule", pattern: "skip-me", isEnabled: false)
        ]

        let imageWithOCR = ClipboardItem(
            copiedAt: now,
            kind: .image,
            textPreview: "PNG image · 400 × 200",
            searchText: "PNG image · 400 × 200",
            payloadByteCount: 2048,
            fingerprint: "fp-img-1",
            isPinned: true,
            isRecent: true,
            hasEmbeddedImage: true,
            ocrText: "Invoice #9921 Total $42.00",
            ocrStatus: .completedWithText
        )
        let blankImage = ClipboardItem(
            copiedAt: now.addingTimeInterval(-10),
            kind: .image,
            textPreview: "PNG image · 100 × 100",
            searchText: "PNG image · 100 × 100",
            payloadByteCount: 1024,
            fingerprint: "fp-img-2",
            isPinned: false,
            isRecent: true,
            hasEmbeddedImage: true,
            ocrText: nil,
            ocrStatus: .verifiedNoText
        )
        let chain = SavedTransformChain(name: "Clean & Sort", steps: [.trimWhitespace, .deduplicateLines, .sortLines], createdAt: now)
        let futureStepChain = SavedTransformChain(name: "Future Chain", stepIDs: ["uppercase", "future_v041_transform"], createdAt: now)
        let smart = SmartCollection(name: "OCR Invoices", query: "type:image has:ocr invoice", createdAt: now)

        let state = LibraryState(
            schemaVersion: LibraryState.currentSchemaVersion,
            items: [imageWithOCR, blankImage],
            stacks: [],
            settings: settings,
            snippets: nil,
            transformChains: [chain, futureStepChain],
            smartCollections: [smart],
            lastUserCopyID: imageWithOCR.id
        )

        let dataV4 = try ManifestCodec.encode(state, formatVersion: ManifestCodec.binaryFormatVersionV4)
        XCTAssertEqual(dataV4.prefix(5), Data([0x57, 0x4E, 0x4C, 0x4D, ManifestCodec.binaryFormatVersionV4]))
        let decodedV4 = try ManifestCodec.decode(dataV4)
        XCTAssertEqual(decodedV4.schemaVersion, 3)

        let data = try ManifestCodec.encode(state)
        XCTAssertEqual(data.prefix(5), Data([0x57, 0x4E, 0x4C, 0x4D, ManifestCodec.binaryFormatVersion]))
        let decoded = try ManifestCodec.decode(data)
        XCTAssertEqual(decoded.schemaVersion, LibraryState.currentSchemaVersion)
        XCTAssertEqual(decoded.settings.automaticImageOCREnabled, true)
        XCTAssertEqual(decoded.settings.vaultLockEnabled, true)
        XCTAssertEqual(decoded.settings.vaultLockTimeoutMinutes, 5)
        XCTAssertEqual(decoded.settings.pauseCaptureWhileLocked, true)
        XCTAssertEqual(decoded.settings.enabledSecretIgnorePresets, [SecretIgnorePreset.awsAccessKeys.rawValue, "future_v041_preset"])
        XCTAssertEqual(decoded.settings.customIgnoreRules, settings.customIgnoreRules)
        XCTAssertEqual(decoded.items[0].ocrText, "Invoice #9921 Total $42.00")
        XCTAssertEqual(decoded.items[0].ocrStatus, .completedWithText)
        XCTAssertNil(decoded.items[1].ocrText)
        XCTAssertEqual(decoded.items[1].ocrStatus, .verifiedNoText)
        XCTAssertEqual(decoded.effectiveTransformChains.count, 2)
        XCTAssertNotNil(decoded.effectiveTransformChains[0].resolvedSteps)
        XCTAssertNil(decoded.effectiveTransformChains[1].resolvedSteps, "Future unknown step IDs must stay safely disabled rather than corrupt")
        XCTAssertEqual(decoded.effectiveSmartCollections, [smart])
    }

    func testSanitizeWave2LoadStateRescuesInvalidRulesAndTimeoutsWithoutCorruptingVault() {
        var state = LibraryState()
        state.settings.vaultLockTimeoutMinutes = 999
        state.settings.enabledSecretIgnorePresets = ["aws_access_keys", "", "aws_access_keys", "future_preset_x"]
        state.settings.customIgnoreRules = [
            ContentIgnoreRule(name: "Valid", pattern: "secret", isEnabled: true),
            ContentIgnoreRule(name: "BadEmpty", pattern: "   ", isEnabled: true)
        ]
        state.sanitizeWave2LoadState()
        XCTAssertNil(state.settings.vaultLockTimeoutMinutes)
        XCTAssertEqual(state.settings.effectiveVaultLockTimeoutMinutes, 15)
        XCTAssertEqual(state.settings.enabledSecretIgnorePresets, ["aws_access_keys", "future_preset_x"])
        XCTAssertEqual(state.settings.customIgnoreRules?.count, 1)
        XCTAssertTrue(state.isStructurallyValid(maxPayloadBytes: 20 * 1024 * 1024))
    }

    func testSecretIgnorePresetsAndFalsePositiveGuards() {
        let allPresets = SecretIgnoreConfiguration(
            revision: 1,
            presetIDs: SecretIgnorePreset.allCases.map(\.rawValue),
            customRules: []
        )
        // True positives
        XCTAssertTrue(allPresets.matches("export AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE"))
        XCTAssertTrue(allPresets.matches("eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4ifQ.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"))
        XCTAssertTrue(allPresets.matches("-----BEGIN RSA PRIVATE KEY-----\nMIIE..."))
        XCTAssertTrue(allPresets.matches("-----BEGIN PGP PRIVATE KEY BLOCK-----\nlQ..."))
        let syntheticGitHubToken = ["ghp", "1234567890abcdefghij1234567890abcd"].joined(separator: "_")
        let syntheticStripeToken = ["sk", "live", "abcdefghijklmnopqrstuvwx"].joined(separator: "_")
        XCTAssertTrue(allPresets.matches("token=\(syntheticGitHubToken)"))
        XCTAssertTrue(allPresets.matches("key=\(syntheticStripeToken)"))
        XCTAssertTrue(allPresets.matches("Card: 4532-0151-1283-0366"))

        // False-positive rejection
        XCTAssertFalse(allPresets.matches("Order #1734678901234567 shipped"))
        XCTAssertFalse(allPresets.matches("Timestamp 1700000000123 and commit a1b2c3d4e5f6"))
        XCTAssertFalse(allPresets.matches("-----BEGIN CERTIFICATE-----\nMIIE..."))
        XCTAssertFalse(allPresets.matches("https://example.com/articles/hello-world"))
        XCTAssertFalse(allPresets.matches("Normal note about AKIA prefix documentation"))
    }

    func testAhoCorasickCustomRulesScanAdversarial20MiBPayloadInLinearTime() {
        var rules: [ContentIgnoreRule] = []
        for i in 0..<ContentIgnoreRule.maxRules {
            let pattern = String(repeating: "a", count: 120) + "z\(i)"
            rules.append(ContentIgnoreRule(name: "Rule \(i)", pattern: pattern, isEnabled: true))
        }
        let config = SecretIgnoreConfiguration(revision: 2, presetIDs: [], customRules: rules)
        // Adversarial 20 MiB input of repeated 'a's that would trigger O(N*M) blowup on naive search.
        let twentyMiB = String(repeating: "a", count: 20 * 1024 * 1024)
        let start = ProcessInfo.processInfo.systemUptime
        let matchedMiss = config.matches(twentyMiB)
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - start) * 1_000
        XCTAssertFalse(matchedMiss)
        XCTAssertLessThan(elapsedMs, 3_000, "Linear-time Aho-Corasick scan over 20 MiB took \(elapsedMs) ms")

        // Verify exact match at end of buffer + Unicode case-insensitivity.
        let hitPayload = String(repeating: "a", count: 100_000) + String(repeating: "A", count: 120) + "Z17"
        XCTAssertTrue(config.matches(hitPayload))

        let unicodeConfig = SecretIgnoreConfiguration(
            revision: 3,
            presetIDs: [],
            customRules: [ContentIgnoreRule(name: "Café", pattern: "café-token", isEnabled: true)]
        )
        XCTAssertTrue(unicodeConfig.matches("Header: CAFÉ-TOKEN=123"))
    }

    func testTransformChainStepOneOnlyURLSemanticsAndBounds() throws {
        let now = Date()
        let chain = SavedTransformChain(name: "Clean & Upper", steps: [.cleanURL, .uppercase], createdAt: now)
        let output = try chain.applyStrict(
            "Link Title",
            explicitURL: "https://example.com/path?utm_source=x&keep=1",
            isURLClip: true
        )
        XCTAssertEqual(output, "HTTPS://EXAMPLE.COM/PATH?KEEP=1")

        // Step 2 must operate on step 1's output (not re-read explicitURL).
        let mdUpper = SavedTransformChain(name: "MD & Upper", steps: [.urlToMarkdownLink, .uppercase], createdAt: now)
        let mdOut = try mdUpper.applyStrict(
            "Winnel Docs",
            explicitURL: "https://example.com/docs",
            isURLClip: true
        )
        XCTAssertEqual(mdOut, "[WINNEL DOCS](HTTPS://EXAMPLE.COM/DOCS)")
    }

    func testInsertExplicitDoesNotMutateLastUserCopyIDAndDeleteAllClearsWave2Data() throws {
        let now = Date()
        var state = LibraryState()
        let userItem = ClipboardItem(copiedAt: now, kind: .text, textPreview: "User copy", payloadByteCount: 64, fingerprint: "fp-user")
        _ = try state.ingest(userItem, now: now)
        XCTAssertEqual(state.lastUserCopyID, userItem.id)

        let stackID = try state.createStack(name: "Saved", itemIDs: [])
        let ocrClip = ClipboardItem(copiedAt: now.addingTimeInterval(1), kind: .text, textPreview: "User copy", payloadByteCount: 64, fingerprint: "fp-user")
        let inserted = try state.insertExplicit(ocrClip, intoStackID: stackID, now: now.addingTimeInterval(1))
        XCTAssertTrue(inserted.inserted, "Explicit insert must not deduplicate against user copies")
        XCTAssertEqual(state.lastUserCopyID, userItem.id, "Explicit insert must never update lastUserCopyID")
        XCTAssertEqual(state.stacks[0].memberships.map(\.itemID), [ocrClip.id])

        _ = try state.saveTransformChain(name: "Trim", stepIDs: [TextTransform.trimWhitespace.rawValue], now: now)
        _ = try state.saveSmartCollection(name: "Links", query: "type:url", now: now)
        state.settings.customIgnoreRules = [ContentIgnoreRule(name: "Secret", pattern: "my-secret", isEnabled: true)]
        _ = state.deleteAll()
        XCTAssertNil(state.transformChains)
        XCTAssertNil(state.smartCollections)
        XCTAssertNil(state.settings.customIgnoreRules)
    }

    func testSearchEngineHasOCRAndMatchedInOCRProvenance() {
        let now = Date()
        let img = ClipboardItem(
            copiedAt: now,
            kind: .image,
            textPreview: "PNG image · 800 × 600",
            searchText: "PNG image · 800 × 600",
            payloadByteCount: 4096,
            fingerprint: "fp-ocr-1",
            hasEmbeddedImage: true,
            ocrText: "Deployment error code E-4092 on cluster alpha",
            ocrStatus: .completedWithText
        )
        let txt = ClipboardItem(
            copiedAt: now.addingTimeInterval(5),
            kind: .text,
            textPreview: "E-4092 mentioned in text",
            payloadByteCount: 128,
            fingerprint: "fp-txt-1"
        )
        let detailed = SearchEngine.searchDetailed(
            parsed: SearchQuery.parse("E-4092"),
            items: [img, txt],
            stackNamesByItemID: [:],
            savedIDs: []
        )
        XCTAssertEqual(detailed.count, 2)
        let imgMatch = detailed.first(where: { $0.item.id == img.id })
        let txtMatch = detailed.first(where: { $0.item.id == txt.id })
        XCTAssertEqual(imgMatch?.matchedInOCR, true)
        XCTAssertEqual(txtMatch?.matchedInOCR, false)

        let onlyOCR = SearchEngine.searchDetailed(
            parsed: SearchQuery.parse("has:ocr"),
            items: [img, txt],
            stackNamesByItemID: [:],
            savedIDs: []
        )
        XCTAssertEqual(onlyOCR.map(\.item.id), [img.id])
    }

    func testShedDisposableOCRClearsOldestFirst() {
        let now = Date()
        let oldImg = ClipboardItem(
            copiedAt: now.addingTimeInterval(-100),
            kind: .image,
            textPreview: "PNG",
            payloadByteCount: 100,
            fingerprint: "fp-old",
            hasEmbeddedImage: true,
            ocrText: String(repeating: "x", count: 500),
            ocrStatus: .completedWithText
        )
        let newImg = ClipboardItem(
            copiedAt: now,
            kind: .image,
            textPreview: "PNG",
            payloadByteCount: 100,
            fingerprint: "fp-new",
            hasEmbeddedImage: true,
            ocrText: String(repeating: "y", count: 500),
            ocrStatus: .completedWithText
        )
        var state = LibraryState(items: [newImg, oldImg])
        let freed = state.shedDisposableOCR(targetBytesToFree: 300)
        XCTAssertGreaterThanOrEqual(freed, 500)
        XCTAssertNil(state.items.first(where: { $0.id == oldImg.id })?.ocrText)
        XCTAssertNil(state.items.first(where: { $0.id == oldImg.id })?.ocrStatus)
        XCTAssertNotNil(state.items.first(where: { $0.id == newImg.id })?.ocrText)
    }

    func testShedDisposableOCRIgnoresZeroByteVerifiedNoTextAndCountsRealUTF8() {
        let now = Date()
        var items: [ClipboardItem] = []
        // 300 older blank images (.verifiedNoText, 0 bytes of ocrText).
        for i in 0..<300 {
            items.append(ClipboardItem(
                copiedAt: now.addingTimeInterval(Double(-1000 + i)),
                kind: .image,
                textPreview: "PNG",
                payloadByteCount: 64,
                fingerprint: "fp-blank-\(i)",
                hasEmbeddedImage: true,
                ocrText: nil,
                ocrStatus: .verifiedNoText
            ))
        }
        let realOCRItem = ClipboardItem(
            copiedAt: now,
            kind: .image,
            textPreview: "PNG",
            payloadByteCount: 64,
            fingerprint: "fp-real",
            hasEmbeddedImage: true,
            ocrText: String(repeating: "a", count: 400),
            ocrStatus: .completedWithText
        )
        items.append(realOCRItem)

        var state = LibraryState(items: items)
        let beforeSize = (try? ManifestCodec.encode(state).count) ?? 0
        let freed = state.shedDisposableOCR(targetBytesToFree: 100)
        let afterSize = (try? ManifestCodec.encode(state).count) ?? 0
        XCTAssertGreaterThanOrEqual(freed, 400)
        XCTAssertLessThan(afterSize, beforeSize - 350, "Manifest must actually shrink by the real OCR text bytes")
        XCTAssertNil(state.items.first(where: { $0.id == realOCRItem.id })?.ocrText)
        // Older .verifiedNoText flags must remain untouched!
        XCTAssertEqual(state.items.filter { $0.ocrStatus == .verifiedNoText }.count, 300)
    }

    func testAhoCorasickNFCAndNFDUnicodeNormalizationMatch() {
        // NFC pattern ("ü" = U+00FC) vs NFD input ("u" + U+0308), and vice versa.
        let nfcRule = ContentIgnoreRule(name: "NFC", pattern: "m\u{00FC}ller-key", isEnabled: true)
        let nfdRule = ContentIgnoreRule(name: "NFD", pattern: "cafe\u{0301}-token", isEnabled: true)
        let config = SecretIgnoreConfiguration(revision: 1, presetIDs: [], customRules: [nfcRule, nfdRule])
        XCTAssertTrue(config.matches("token=MU\u{0308}LLER-KEY-123"))
        XCTAssertTrue(config.matches("header: CAF\u{00C9}-TOKEN"))
    }

    func testManifestCodecEncoderEnforcesSymmetricOCRAndMembershipParity() {
        // Inconsistent OCR text without .completedWithText status must fail standalone encode.
        var badOCR = ClipboardItem(
            copiedAt: Date(),
            kind: .image,
            textPreview: "PNG",
            payloadByteCount: 32,
            fingerprint: "fp-bad-ocr",
            hasEmbeddedImage: true,
            ocrText: "orphan text",
            ocrStatus: .completedWithText
        )
        badOCR.ocrStatus = nil
        XCTAssertThrowsError(try ManifestCodec.encode(LibraryState(items: [badOCR]))) { error in
            XCTAssertEqual(error as? ManifestCodecError, .corruptData)
        }

        // Over-limit stack memberships (> 100,000) must fail standalone encode.
        let dummyID = UUID()
        let hugeMemberships = Array(repeating: StackMembership(itemID: dummyID), count: 100_001)
        let badStack = SavedStack(name: "Huge", memberships: hugeMemberships)
        XCTAssertThrowsError(try ManifestCodec.encode(LibraryState(stacks: [badStack]))) { error in
            XCTAssertEqual(error as? ManifestCodecError, .corruptData)
        }
    }

    func testSanitizeWave2LoadStateTrimsExcessOCROver4MiB() {
        let now = Date()
        let chunk = String(repeating: "x", count: ClipboardItem.maxOCRTextUTF8Bytes)
        // 1,050 items × 4 KiB > 4 MiB aggregate OCR ceiling.
        let items = (0..<1_050).map { i in
            ClipboardItem(
                copiedAt: now.addingTimeInterval(Double(i)),
                kind: .image,
                textPreview: "PNG",
                payloadByteCount: 64,
                fingerprint: "fp-\(i)",
                hasEmbeddedImage: true,
                ocrText: chunk,
                ocrStatus: .completedWithText
            )
        }
        var state = LibraryState(items: items)
        XCTAssertGreaterThan(state.ocrMetadataBytes, ClipboardAnnotationPolicy.maxAggregateOCRUTF8Bytes)
        state.sanitizeWave2LoadState()
        XCTAssertLessThanOrEqual(state.ocrMetadataBytes, ClipboardAnnotationPolicy.maxAggregateOCRUTF8Bytes)
        XCTAssertTrue(state.isStructurallyValid(maxPayloadBytes: 20 * 1024 * 1024))
        // Oldest OCR was trimmed while newest OCR survived.
        XCTAssertNil(state.items.first?.ocrText)
        XCTAssertNotNil(state.items.last?.ocrText)
    }

    func testInsertExplicitFailsWithoutMutatingWhenRetentionEvictsInsertedItem() throws {
        let now = Date()
        var settings = Settings()
        settings.recentLimit = 1
        let existing = ClipboardItem(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            copiedAt: now,
            kind: .text,
            textPreview: "Existing",
            payloadByteCount: 32,
            fingerprint: "fp-existing"
        )
        var state = LibraryState(items: [existing], settings: settings, lastUserCopyID: existing.id)
        let incoming = ClipboardItem(
            id: UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!,
            copiedAt: now,
            kind: .text,
            textPreview: "Incoming",
            payloadByteCount: 32,
            fingerprint: "fp-incoming"
        )
        XCTAssertThrowsError(try state.insertExplicit(incoming, now: now)) { error in
            XCTAssertEqual(error as? LibraryError, .savedStorageFull)
        }
        XCTAssertEqual(state.items.map(\.id), [existing.id])
        XCTAssertEqual(state.lastUserCopyID, existing.id)
    }

    func testNormalizeExplicitOCRTextPreservesLinesAndReportsTruncation() {
        let multiline = "  Line One  \r\n\n\tLine Two\rLine Three  "
        let res = ClipboardAnnotationPolicy.normalizeExplicitOCRText(multiline)
        XCTAssertEqual(res?.text, "Line One\nLine Two\nLine Three")
        XCTAssertEqual(res?.truncated, false)

        let huge = String(repeating: "abcdefghij\n", count: 7_000) // ~77 KiB > 64 KiB
        let bounded = ClipboardAnnotationPolicy.normalizeExplicitOCRText(huge)
        XCTAssertNotNil(bounded)
        XCTAssertEqual(bounded?.truncated, true)
        XCTAssertLessThanOrEqual(bounded?.text.utf8.count ?? Int.max, ClipboardAnnotationPolicy.maxExplicitOCRCopyUTF8Bytes)
        XCTAssertTrue(bounded?.text.contains("\n") == true)
    }

    func testTransformChainUnknownStepThrowsUnsupportedTransformStep() {
        let chain = SavedTransformChain(name: "Future", stepIDs: ["uppercase", "v99_step"], createdAt: Date())
        XCTAssertThrowsError(try chain.applyStrict("hello")) { error in
            XCTAssertEqual(error as? TextTransformError, .unsupportedTransformStep)
        }
    }

    // MARK: - Wave 2 R2 Regression Tests (Claude M1/L6 + Codex M2/Low 1-3)

    func testPaymentCardScannerCatchesCardWithExpiryCVVAndLeadingDigits() {
        let config = SecretIgnoreConfiguration(revision: 1, presetIDs: [SecretIgnorePreset.paymentCards.rawValue], customRules: [])
        XCTAssertTrue(config.matches("4532 0151 1283 0366 12/25"), "Card followed by expiry must match")
        XCTAssertTrue(config.matches("4532015112830366 123"), "Card followed by CVV must match")
        XCTAssertTrue(config.matches("99 4532 0151 1283 0366 12/25"), "Leading digits before card + expiry must match")
        XCTAssertTrue(config.matches("4532-0151-1283-0366 888"), "Hyphenated card + space + CVV must match")
        XCTAssertTrue(config.matches("My card is 4532015112830366."), "Card at end of sentence followed by period must match")
        XCTAssertTrue(config.matches("Card: 4532 0151 1283 0366."), "Grouped card followed by period must match")
        XCTAssertFalse(config.matches("4532015112830366.5"), "Decimal number must not falsely match")
        XCTAssertFalse(config.matches("4532-0151-1283-0366-9999"), "Continuous hyphenated serial exceeding card length must not falsely match")
        XCTAssertFalse(config.matches("Order #1734678901234567 12/25"))
    }

    func testPrivateKeyScannerCatchesSecondBeginHeaderInsideWindow() {
        let config = SecretIgnoreConfiguration(revision: 1, presetIDs: [SecretIgnorePreset.privateKeys.rawValue], customRules: [])
        let text = "-----BEGIN CERTIFICATE----- noise -----BEGIN RSA PRIVATE KEY-----\nMIIE"
        XCTAssertTrue(config.matches(text), "Second BEGIN marker inside 96-byte window of non-private header must still match")
    }

    func testAhoCorasickNFCNormalizationIsConsistentBeforeCombiningMark() {
        // ASCII pattern "cafe" must behave identically on NFC "café" and NFD "cafe\u{0301}" (neither contains NFC "cafe").
        let rule = ContentIgnoreRule(name: "Cafe", pattern: "cafe", isEnabled: true)
        let config = SecretIgnoreConfiguration(revision: 1, presetIDs: [], customRules: [rule])
        XCTAssertFalse(config.matches("caf\u{00E9}"))
        XCTAssertFalse(config.matches("cafe\u{0301}"), "ASCII fast path must not bypass NFC normalization before combining mark")
    }

    func testSecretIgnoreTesterCountsDistinctMatchingCustomRules() {
        let r1 = ContentIgnoreRule(name: "Alpha Rule", pattern: "alpha", isEnabled: true)
        let r2 = ContentIgnoreRule(name: "Beta Rule", pattern: "beta", isEnabled: true)
        let config = SecretIgnoreConfiguration(revision: 1, presetIDs: [], customRules: [r1, r2])
        let summary = config.testMatchSummary(for: "both alpha and beta appear here")
        XCTAssertEqual(summary.count, 2)
        XCTAssertTrue(summary.contains("custom_rule:Alpha Rule"))
        XCTAssertTrue(summary.contains("custom_rule:Beta Rule"))
    }

    func testExplicitOCRTruncationStopsCleanlyAtExactBoundaryWithoutGluingNewLine() {
        let line1 = String(repeating: "a", count: ClipboardAnnotationPolicy.maxExplicitOCRCopyUTF8Bytes - 1)
        let combined = line1 + "\nXYZ"
        let result = ClipboardAnnotationPolicy.normalizeExplicitOCRText(combined)
        XCTAssertEqual(result?.truncated, true)
        XCTAssertEqual(result?.text, line1, "Must not leave trailing newline or glue 'X' onto line 1 when only 1 byte remains")
    }

    func testRAMOnlyUnpinClearsDurableOCRFieldsFromUnsavedItem() throws {
        let now = Date()
        var settings = Settings()
        settings.retention = .ramOnly
        let img = ClipboardItem(
            copiedAt: now,
            kind: .image,
            textPreview: "PNG",
            payloadByteCount: 64,
            fingerprint: "fp-ram-pin",
            isPinned: true,
            isRecent: true,
            hasEmbeddedImage: true,
            ocrText: "Pinned OCR",
            ocrStatus: .completedWithText
        )
        var state = LibraryState(items: [img], settings: settings)
        _ = try state.setPinned(img.id, false, now: now)
        let released = try XCTUnwrap(state.items.first(where: { $0.id == img.id }))
        XCTAssertNil(released.ocrText, "Unpinning under RAM-only retention must strip durable ocrText")
        XCTAssertNil(released.ocrStatus, "Unpinning under RAM-only retention must strip durable ocrStatus")
    }
}
