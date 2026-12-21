import Foundation

public enum ManifestCodecError: Error, Equatable, Sendable {
    case unsupportedVersion
    case corruptData
}

/// Encodes and decodes encrypted vault manifests.
///
/// Binary format (`WNLM\x05` / legacy `WNLM\x04` / `WNLM\x03` / `WNLM\x02` + 4-byte `schemaVersion` + pure-Swift bounds-checked compact binary stream)
/// avoids JSON/plist key repetition and Objective-C bridging overhead for fast 5,000+ item commits.
/// Legacy v1 JSON, `WNLM\x02`, `WNLM\x03`, and `WNLM\x04` manifests remain directly readable with zero ciphertext rewrite until an ordinary
/// persistent save occurs.
///
/// Version detection always runs *before* full `LibraryState` decoding so a future schema with
/// unknown enum cases reliably reports `.unsupportedVersion` instead of `.corruptData`.
public enum ManifestCodec {
    public static let magic = Data([0x57, 0x4E, 0x4C, 0x4D]) // "WNLM"
    /// Binary format revision 2 (`WNLM\x02`): initial `UInt16` item flags (Phase 2A/2B dev vaults, schema 2).
    public static let legacyBinaryFormatVersion: UInt8 = 2
    /// Binary format revision 3 (`WNLM\x03`): `UInt32` item flags with URL/Direct-Paste/image metadata (v0.3.0, schema 2).
    public static let binaryFormatVersionV3: UInt8 = 3
    /// Binary format revision 4 (`WNLM\x04`): Wave 2 OCR metadata, Library Lock, Secret Ignore rules, Transform Chains & Smart Collections (v0.4.0, schema 3).
    public static let binaryFormatVersionV4: UInt8 = 4
    /// Binary format revision 5 (`WNLM\x05`): Wave 3 Smart Auto-Stack rules, Drop Shelf preference, and granular Automation consent flags (v0.5.0, schema 4).
    public static let binaryFormatVersion: UInt8 = 5
    public static let minSupportedSchemaVersion = 1
    public static let maxSupportedSchemaVersion = LibraryState.currentSchemaVersion

    private struct VersionProbe: Decodable {
        let schemaVersion: Int
    }

    public static func isBinaryManifest(_ data: Data) -> Bool {
        guard data.count >= 9 && data.prefix(4) == magic else { return false }
        let ver = data[data.startIndex + 4]
        return ver == legacyBinaryFormatVersion
            || ver == binaryFormatVersionV3
            || ver == binaryFormatVersionV4
            || ver == binaryFormatVersion
    }

    /// Returns the binary format version byte if `data` starts with `"WNLM"` and has at least 5 bytes.
    public static func binaryFormatByte(of data: Data) -> UInt8? {
        guard data.count >= 5 && data.prefix(4) == magic else { return nil }
        return data[data.startIndex + 4]
    }

    /// Encodes `state` as a compact binary manifest (`WNLM\x05` by default, or `WNLM\x04` / `WNLM\x03`
    /// for near-full legacy shrinking fallbacks when no newer-wave fields are present).
    public static func encode(_ state: LibraryState, formatVersion: UInt8 = binaryFormatVersion) throws -> Data {
        let targetFormat: UInt8
        let targetSchema: UInt32
        switch formatVersion {
        case binaryFormatVersion:
            targetFormat = binaryFormatVersion
            targetSchema = UInt32(LibraryState.currentSchemaVersion)
        case binaryFormatVersionV4:
            guard !state.hasWave3PersistentFields else { throw ManifestCodecError.corruptData }
            targetFormat = binaryFormatVersionV4
            targetSchema = 3
        case binaryFormatVersionV3:
            guard !state.hasWave2PersistentFields && !state.hasWave3PersistentFields else { throw ManifestCodecError.corruptData }
            targetFormat = binaryFormatVersionV3
            targetSchema = 2
        default:
            throw ManifestCodecError.unsupportedVersion
        }

        // Enforce encoder/decoder collection-ceiling parity before writing.
        guard state.items.count <= 100_000,
              state.stacks.count <= 10_000,
              (state.snippets?.count ?? 0) <= ClipboardAnnotationPolicy.maxSnippets,
              (state.transformChains?.count ?? 0) <= ClipboardAnnotationPolicy.maxTransformChains,
              (state.smartCollections?.count ?? 0) <= ClipboardAnnotationPolicy.maxSmartCollections,
              state.settings.excludedBundleIdentifiers.count <= 4_096,
              (state.settings.directPasteAllowlist?.count ?? 0) <= 4_096,
              (state.settings.directPasteDenylist?.count ?? 0) <= 4_096,
              (state.settings.enabledSecretIgnorePresets?.count ?? 0) <= 64,
              (state.settings.customIgnoreRules?.count ?? 0) <= ContentIgnoreRule.maxRules,
              (state.settings.autoStackRules?.count ?? 0) <= AutoStackRule.maxRules else {
            throw ManifestCodecError.corruptData
        }

        var writer = BinaryWriter(estimatedCapacity: max(512, state.items.count * 256))
        writer.writeRaw(magic)
        writer.writeUInt8(targetFormat)
        writer.writeUInt32(targetSchema)

        // 1. Settings
        let s = state.settings
        guard s.recentLimit >= 0, s.captureByteLimit >= 0, s.storageByteLimit >= 0 else {
            throw ManifestCodecError.corruptData
        }
        writer.writeBool(s.onboardingComplete)
        try writer.writeOptionalDate(s.pauseUntil)
        writer.writeUInt32(s.paletteShortcutKeyCode)
        writer.writeUInt32(s.paletteShortcutModifiers)
        writer.writeUInt32(s.nextShortcutKeyCode)
        writer.writeUInt32(s.nextShortcutModifiers)
        writer.writeBool(s.captureEnabled)
        writer.writeOptionalBool(s.capturePaused)
        writer.writeUInt8(encodeRetention(s.retention))
        writer.writeStringArray(s.excludedBundleIdentifiers.sorted())
        writer.writeUInt8(encodeItemAction(s.defaultAction))
        writer.writeBool(s.directPasteEnabled)
        writer.writeBool(s.launchAtLogin)
        writer.writeBool(s.updateChecksEnabled)
        writer.writeVarUInt(UInt64(s.recentLimit))
        writer.writeVarUInt(UInt64(s.captureByteLimit))
        writer.writeVarUInt(UInt64(s.storageByteLimit))
        if let skipped = s.skippedCaptureKinds {
            writer.writeUInt8(1)
            let ordered = skipped.map(encodeClipKind).sorted()
            writer.writeVarUInt(UInt64(ordered.count))
            for raw in ordered { writer.writeUInt8(raw) }
        } else {
            writer.writeUInt8(0)
        }
        writer.writeOptionalBool(s.showFloatingQueueCard)
        writer.writeOptionalBool(s.openPaletteAtPointer)
        writer.writeOptionalUInt8(s.deduplicationMode.map(encodeDeduplicationMode))
        writer.writeOptionalUInt8(s.directPasteMode.map(encodeDirectPasteMode))
        writer.writeOptionalStringArray(s.directPasteAllowlist.map { $0.sorted() })
        writer.writeOptionalStringArray(s.directPasteDenylist.map { $0.sorted() })
        writer.writeOptionalBool(s.plainTextByDefault)
        writer.writeOptionalUInt8(s.interfaceTextSize.map(encodeInterfaceTextSize))
        writer.writeOptionalUInt8(s.palettePresentation.map(encodePalettePresentation))
        if targetFormat >= binaryFormatVersionV4 {
            writer.writeOptionalBool(s.automaticImageOCREnabled)
            writer.writeOptionalBool(s.vaultLockEnabled)
            if let timeout = s.vaultLockTimeoutMinutes {
                guard timeout >= 0 else { throw ManifestCodecError.corruptData }
                writer.writeUInt8(1)
                writer.writeVarUInt(UInt64(timeout))
            } else {
                writer.writeUInt8(0)
            }
            writer.writeOptionalBool(s.pauseCaptureWhileLocked)
            writer.writeOptionalStringArray(s.enabledSecretIgnorePresets)
            if let rules = s.customIgnoreRules {
                writer.writeUInt8(1)
                writer.writeVarUInt(UInt64(rules.count))
                for rule in rules {
                    writer.writeUUID(rule.id)
                    writer.writeString(rule.name)
                    writer.writeString(rule.pattern)
                    writer.writeBool(rule.isEnabled)
                }
            } else {
                writer.writeUInt8(0)
            }
        }
        if targetFormat >= binaryFormatVersion {
            writer.writeOptionalBool(s.allowAutoStackInRAMOnly)
            writer.writeOptionalBool(s.dropShelfEnabled)
            writer.writeOptionalBool(s.automationControlEnabled)
            writer.writeOptionalBool(s.automationWriteEnabled)
            writer.writeOptionalBool(s.automationClipboardEnabled)
            writer.writeOptionalBool(s.automationReadEnabled)
            if let autoRules = s.autoStackRules {
                writer.writeUInt8(1)
                writer.writeVarUInt(UInt64(autoRules.count))
                for rule in autoRules {
                    guard rule.autoTags.count <= AutoStackRule.maxAutoTags else {
                        throw ManifestCodecError.corruptData
                    }
                    writer.writeUUID(rule.id)
                    writer.writeString(rule.name)
                    writer.writeBool(rule.isEnabled)
                    writer.writeOptionalString(rule.sourceBundleID)
                    writer.writeOptionalUInt8(rule.kind.map(encodeClipKind))
                    writer.writeOptionalString(rule.urlHostSuffix)
                    writer.writeOptionalString(rule.textContains)
                    writer.writeUUID(rule.targetStackID)
                    writer.writeStringArray(rule.autoTags)
                }
            } else {
                writer.writeUInt8(0)
            }
        }

        // 2. lastUserCopyID
        writer.writeOptionalUUID(state.lastUserCopyID)

        // 3. Items
        writer.writeVarUInt(UInt64(state.items.count))
        for item in state.items {
            guard item.payloadByteCount >= 0,
                  (item.copyCount ?? 1) >= 1,
                  (item.occurrenceRevision ?? 0) >= 0 else {
                throw ManifestCodecError.corruptData
            }
            var flags: UInt32 = 0
            if item.isPinned { flags |= 1 << 0 }
            if item.isRecent { flags |= 1 << 1 }
            if item.source.bundleIdentifier != nil { flags |= 1 << 2 }
            if item.source.name != nil { flags |= 1 << 3 }
            if item.title != nil { flags |= 1 << 4 }
            if item.note != nil { flags |= 1 << 5 }
            if item.tags != nil { flags |= 1 << 6 }
            if let truncated = item.searchTextTruncated {
                flags |= 1 << 7
                if truncated { flags |= 1 << 8 }
            }
            if item.copyCount != nil { flags |= 1 << 9 }
            if item.occurrenceRevision != nil { flags |= 1 << 10 }
            if item.explicitURL != nil { flags |= 1 << 11 }
            if let eligible = item.singleLineDirectPasteEligible {
                flags |= 1 << 12
                if eligible { flags |= 1 << 13 }
            }
            if let plainEligible = item.plainTextSingleLineDirectPasteEligible {
                flags |= 1 << 14
                if plainEligible { flags |= 1 << 15 }
            }
            if let hasImage = item.hasEmbeddedImage {
                flags |= 1 << 16
                if hasImage { flags |= 1 << 17 }
            }
            if let synthesized = item.searchTextSynthesized {
                flags |= 1 << 18
                if synthesized { flags |= 1 << 19 }
            }
            if targetFormat >= binaryFormatVersionV4 {
                guard ClipboardAnnotationPolicy.isValidStoredOCR(text: item.ocrText, status: item.ocrStatus) else {
                    throw ManifestCodecError.corruptData
                }
                if item.ocrText != nil { flags |= 1 << 20 }
                if let ocrStatus = item.ocrStatus {
                    flags |= 1 << 21
                    if ocrStatus == .verifiedNoText { flags |= 1 << 22 }
                }
            }
            if let tags = item.tags, tags.count > ClipboardAnnotationPolicy.maxTagsPerItem {
                throw ManifestCodecError.corruptData
            }

            writer.writeUInt32(flags)
            writer.writeUUID(item.id)
            try writer.writeDate(item.copiedAt)
            writer.writeUInt8(encodeClipKind(item.kind))
            writer.writeUInt8(encodeSourceConfidence(item.source.confidence))
            writer.writeVarUInt(UInt64(item.payloadByteCount))
            writer.writeString(item.fingerprint)
            writer.writeString(item.textPreview)
            writer.writeString(item.searchText)
            if let bundleID = item.source.bundleIdentifier { writer.writeString(bundleID) }
            if let name = item.source.name { writer.writeString(name) }
            if let title = item.title { writer.writeString(title) }
            if let note = item.note { writer.writeString(note) }
            if let tags = item.tags { writer.writeStringArray(tags) }
            if let copyCount = item.copyCount { writer.writeVarUInt(UInt64(copyCount)) }
            if let occRev = item.occurrenceRevision { writer.writeVarUInt(UInt64(occRev)) }
            if let explicitURL = item.explicitURL { writer.writeString(explicitURL) }
            if targetFormat >= binaryFormatVersionV4, let ocrText = item.ocrText {
                writer.writeString(ocrText)
            }
        }

        // 4. Stacks
        writer.writeVarUInt(UInt64(state.stacks.count))
        for stack in state.stacks {
            guard stack.memberships.count <= 100_000 else {
                throw ManifestCodecError.corruptData
            }
            writer.writeUUID(stack.id)
            writer.writeString(stack.name)
            writer.writeVarUInt(UInt64(stack.memberships.count))
            for membership in stack.memberships {
                writer.writeUUID(membership.itemID)
                writer.writeOptionalString(membership.associatedURL)
            }
        }

        // 5. Snippets
        if let snippets = state.snippets {
            writer.writeUInt8(1)
            writer.writeVarUInt(UInt64(snippets.count))
            for snippet in snippets {
                writer.writeUUID(snippet.id)
                writer.writeString(snippet.title)
                writer.writeString(snippet.body)
                writer.writeOptionalString(snippet.folder)
                try writer.writeDate(snippet.createdAt)
                try writer.writeDate(snippet.updatedAt)
            }
        } else {
            writer.writeUInt8(0)
        }

        if targetFormat >= binaryFormatVersionV4 {
            // 6. Transform Chains
            if let chains = state.transformChains {
                writer.writeUInt8(1)
                writer.writeVarUInt(UInt64(chains.count))
                for chain in chains {
                    guard chain.stepIDs.count <= ClipboardAnnotationPolicy.maxTransformChainSteps else {
                        throw ManifestCodecError.corruptData
                    }
                    writer.writeUUID(chain.id)
                    writer.writeString(chain.name)
                    writer.writeStringArray(chain.stepIDs)
                    try writer.writeDate(chain.createdAt)
                    try writer.writeDate(chain.updatedAt)
                }
            } else {
                writer.writeUInt8(0)
            }

            // 7. Smart Collections
            if let collections = state.smartCollections {
                writer.writeUInt8(1)
                writer.writeVarUInt(UInt64(collections.count))
                for collection in collections {
                    writer.writeUUID(collection.id)
                    writer.writeString(collection.name)
                    writer.writeString(collection.query)
                    try writer.writeDate(collection.createdAt)
                    try writer.writeDate(collection.updatedAt)
                }
            } else {
                writer.writeUInt8(0)
            }
        }

        return writer.data
    }

    /// Decodes a compact binary manifest (`WNLM\x05`, `WNLM\x04`, `WNLM\x03`, or `WNLM\x02`) or a legacy v1/v2 JSON manifest.
    /// Pre-checks the format byte and `schemaVersion` before full decoding.
    public static func decode(_ data: Data) throws -> LibraryState {
        guard !data.isEmpty else { throw ManifestCodecError.corruptData }

        if data.count >= magic.count && data.prefix(magic.count) == magic {
            guard data.count >= magic.count + 1 else { throw ManifestCodecError.corruptData }
            let formatByte = data[data.startIndex + magic.count]
            switch formatByte {
            case legacyBinaryFormatVersion:
                return try decodeBinary(data, formatVersion: legacyBinaryFormatVersion)
            case binaryFormatVersionV3:
                return try decodeBinary(data, formatVersion: binaryFormatVersionV3)
            case binaryFormatVersionV4:
                return try decodeBinary(data, formatVersion: binaryFormatVersionV4)
            case binaryFormatVersion:
                return try decodeBinary(data, formatVersion: binaryFormatVersion)
            default:
                throw ManifestCodecError.unsupportedVersion
            }
        }

        // Legacy JSON path (v1 or JSON-encoded v2): probe `schemaVersion` BEFORE full decoding
        // so future enum cases (e.g. a future Retention case) still report `.unsupportedVersion`.
        let jsonDecoder = JSONDecoder()
        let probe: VersionProbe
        do {
            probe = try jsonDecoder.decode(VersionProbe.self, from: data)
        } catch {
            throw ManifestCodecError.corruptData
        }
        guard (minSupportedSchemaVersion...maxSupportedSchemaVersion).contains(probe.schemaVersion) else {
            throw ManifestCodecError.unsupportedVersion
        }
        do {
            return try jsonDecoder.decode(LibraryState.self, from: data)
        } catch {
            throw ManifestCodecError.corruptData
        }
    }

    private static func decodeBinary(_ data: Data, formatVersion: UInt8) throws -> LibraryState {
        var reader = BinaryReader(data: data, offset: 5)
        let schemaVersion = Int(try reader.readUInt32())
        if schemaVersion > maxSupportedSchemaVersion {
            throw ManifestCodecError.unsupportedVersion
        }
        let expectedSchema: Int
        switch formatVersion {
        case legacyBinaryFormatVersion, binaryFormatVersionV3:
            expectedSchema = 2
        case binaryFormatVersionV4:
            expectedSchema = 3
        case binaryFormatVersion:
            expectedSchema = 4
        default:
            throw ManifestCodecError.unsupportedVersion
        }
        guard schemaVersion == expectedSchema else {
            throw ManifestCodecError.corruptData
        }

        // 1. Settings
        var settings = Settings()
        settings.onboardingComplete = try reader.readBool()
        settings.pauseUntil = try reader.readOptionalDate()
        settings.paletteShortcutKeyCode = try reader.readUInt32()
        settings.paletteShortcutModifiers = try reader.readUInt32()
        settings.nextShortcutKeyCode = try reader.readUInt32()
        settings.nextShortcutModifiers = try reader.readUInt32()
        settings.captureEnabled = try reader.readBool()
        settings.capturePaused = try reader.readOptionalBool()
        settings.retention = try decodeRetention(try reader.readUInt8())
        settings.excludedBundleIdentifiers = Set(try reader.readStringArray())
        settings.defaultAction = try decodeItemAction(try reader.readUInt8())
        settings.directPasteEnabled = try reader.readBool()
        settings.launchAtLogin = try reader.readBool()
        settings.updateChecksEnabled = try reader.readBool()
        settings.recentLimit = try reader.readInt()
        settings.captureByteLimit = try reader.readInt()
        settings.storageByteLimit = try reader.readInt()
        switch try reader.readUInt8() {
        case 0:
            settings.skippedCaptureKinds = nil
        case 1:
            let count = try reader.readCount(minBytesPerElement: 1, maxCount: ClipKind.allCases.count)
            var kinds = Set<ClipKind>()
            kinds.reserveCapacity(count)
            for _ in 0..<count {
                kinds.insert(try decodeClipKind(try reader.readUInt8()))
            }
            settings.skippedCaptureKinds = kinds
        default:
            throw ManifestCodecError.corruptData
        }
        settings.showFloatingQueueCard = try reader.readOptionalBool()
        settings.openPaletteAtPointer = try reader.readOptionalBool()
        if let raw = try reader.readOptionalUInt8() {
            settings.deduplicationMode = try decodeDeduplicationMode(raw)
        }
        if let raw = try reader.readOptionalUInt8() {
            settings.directPasteMode = try decodeDirectPasteMode(raw)
        }
        settings.directPasteAllowlist = try reader.readOptionalStringArray(maxCount: 4_096).map(Set.init)
        settings.directPasteDenylist = try reader.readOptionalStringArray(maxCount: 4_096).map(Set.init)
        settings.plainTextByDefault = try reader.readOptionalBool()
        if let raw = try reader.readOptionalUInt8() {
            settings.interfaceTextSize = try decodeInterfaceTextSize(raw)
        }
        if let raw = try reader.readOptionalUInt8() {
            settings.palettePresentation = try decodePalettePresentation(raw)
        }
        if formatVersion >= binaryFormatVersionV4 {
            settings.automaticImageOCREnabled = try reader.readOptionalBool()
            settings.vaultLockEnabled = try reader.readOptionalBool()
            switch try reader.readUInt8() {
            case 0:
                settings.vaultLockTimeoutMinutes = nil
            case 1:
                settings.vaultLockTimeoutMinutes = try reader.readInt()
            default:
                throw ManifestCodecError.corruptData
            }
            settings.pauseCaptureWhileLocked = try reader.readOptionalBool()
            settings.enabledSecretIgnorePresets = try reader.readOptionalStringArray(maxCount: 64)
            switch try reader.readUInt8() {
            case 0:
                settings.customIgnoreRules = nil
            case 1:
                let ruleCount = try reader.readCount(minBytesPerElement: 19, maxCount: ContentIgnoreRule.maxRules)
                var rules: [ContentIgnoreRule] = []
                rules.reserveCapacity(ruleCount)
                for _ in 0..<ruleCount {
                    let id = try reader.readUUID()
                    let name = try reader.readString()
                    let pattern = try reader.readString()
                    let isEnabled = try reader.readBool()
                    rules.append(ContentIgnoreRule(id: id, name: name, pattern: pattern, isEnabled: isEnabled))
                }
                settings.customIgnoreRules = rules
            default:
                throw ManifestCodecError.corruptData
            }
        }
        if formatVersion >= binaryFormatVersion {
            settings.allowAutoStackInRAMOnly = try reader.readOptionalBool()
            settings.dropShelfEnabled = try reader.readOptionalBool()
            settings.automationControlEnabled = try reader.readOptionalBool()
            settings.automationWriteEnabled = try reader.readOptionalBool()
            settings.automationClipboardEnabled = try reader.readOptionalBool()
            settings.automationReadEnabled = try reader.readOptionalBool()
            switch try reader.readUInt8() {
            case 0:
                settings.autoStackRules = nil
            case 1:
                let ruleCount = try reader.readCount(minBytesPerElement: 39, maxCount: AutoStackRule.maxRules)
                var autoRules: [AutoStackRule] = []
                autoRules.reserveCapacity(ruleCount)
                for _ in 0..<ruleCount {
                    let id = try reader.readUUID()
                    let name = try reader.readString()
                    let isEnabled = try reader.readBool()
                    let sourceBundleID = try reader.readOptionalString()
                    let kind: ClipKind? = try reader.readOptionalUInt8().map { try decodeClipKind($0) }
                    let urlHostSuffix = try reader.readOptionalString()
                    let textContains = try reader.readOptionalString()
                    let targetStackID = try reader.readUUID()
                    let autoTags = try reader.readStringArray(maxCount: AutoStackRule.maxAutoTags)
                    autoRules.append(AutoStackRule(
                        id: id,
                        name: name,
                        isEnabled: isEnabled,
                        sourceBundleID: sourceBundleID,
                        kind: kind,
                        urlHostSuffix: urlHostSuffix,
                        textContains: textContains,
                        targetStackID: targetStackID,
                        autoTags: autoTags
                    ))
                }
                settings.autoStackRules = autoRules
            default:
                throw ManifestCodecError.corruptData
            }
        }

        // 2. lastUserCopyID
        let lastUserCopyID = try reader.readOptionalUUID()

        // 3. Items
        let minItemBytes = formatVersion == legacyBinaryFormatVersion ? 28 : 30
        let itemCount = try reader.readCount(minBytesPerElement: minItemBytes, maxCount: 100_000)
        var items: [ClipboardItem] = []
        items.reserveCapacity(min(itemCount, 4_096))
        for _ in 0..<itemCount {
            let flags: UInt32
            if formatVersion == legacyBinaryFormatVersion {
                let raw16 = try reader.readUInt16()
                guard (raw16 & ~UInt16(0x07FF)) == 0 else { throw ManifestCodecError.corruptData }
                flags = UInt32(raw16)
            } else if formatVersion == binaryFormatVersionV3 {
                flags = try reader.readUInt32()
                guard (flags & ~UInt32(0x000F_FFFF)) == 0 else { throw ManifestCodecError.corruptData }
            } else {
                flags = try reader.readUInt32()
                guard (flags & ~UInt32(0x007F_FFFF)) == 0 else { throw ManifestCodecError.corruptData }
            }
            let isPinned = (flags & (1 << 0)) != 0
            let isRecent = (flags & (1 << 1)) != 0
            let hasBundleID = (flags & (1 << 2)) != 0
            let hasSourceName = (flags & (1 << 3)) != 0
            let hasTitle = (flags & (1 << 4)) != 0
            let hasNote = (flags & (1 << 5)) != 0
            let hasTags = (flags & (1 << 6)) != 0
            let hasTruncated = (flags & (1 << 7)) != 0
            let truncatedVal = (flags & (1 << 8)) != 0
            let hasCopyCount = (flags & (1 << 9)) != 0
            let hasOccRev = (flags & (1 << 10)) != 0
            let hasExplicitURL = (flags & (1 << 11)) != 0
            let hasSingleLine = (flags & (1 << 12)) != 0
            let singleLineVal = (flags & (1 << 13)) != 0
            let hasPlainSingleLine = (flags & (1 << 14)) != 0
            let plainSingleLineVal = (flags & (1 << 15)) != 0
            let hasEmbeddedImageFlag = (flags & (1 << 16)) != 0
            let embeddedImageVal = (flags & (1 << 17)) != 0
            let hasSynthesizedFlag = (flags & (1 << 18)) != 0
            let synthesizedVal = (flags & (1 << 19)) != 0
            let hasOCRTextFlag = (flags & (1 << 20)) != 0
            let hasOCRStatusFlag = (flags & (1 << 21)) != 0
            let ocrStatusNoTextVal = (flags & (1 << 22)) != 0
            guard hasTruncated || !truncatedVal,
                  hasSingleLine || !singleLineVal,
                  hasPlainSingleLine || !plainSingleLineVal,
                  hasEmbeddedImageFlag || !embeddedImageVal,
                  hasSynthesizedFlag || !synthesizedVal,
                  hasOCRStatusFlag || !ocrStatusNoTextVal,
                  !hasOCRTextFlag || (hasOCRStatusFlag && !ocrStatusNoTextVal) else { throw ManifestCodecError.corruptData }

            let id = try reader.readUUID()
            let copiedAt = try reader.readDate()
            let kind = try decodeClipKind(try reader.readUInt8())
            let confidence = try decodeSourceConfidence(try reader.readUInt8())
            let payloadByteCount = try reader.readInt()
            let fingerprint = try reader.readString()
            let textPreview = try reader.readString()
            let searchText = try reader.readString()
            let bundleID = hasBundleID ? try reader.readString() : nil
            let sourceName = hasSourceName ? try reader.readString() : nil
            let title = hasTitle ? try reader.readString() : nil
            let note = hasNote ? try reader.readString() : nil
            let tags = hasTags ? try reader.readStringArray(maxCount: ClipboardAnnotationPolicy.maxTagsPerItem) : nil
            let searchTextTruncated: Bool? = hasTruncated ? truncatedVal : nil
            let copyCount = hasCopyCount ? try reader.readInt() : nil
            let occurrenceRevision = hasOccRev ? try reader.readInt() : nil
            let explicitURL = hasExplicitURL ? try reader.readString() : nil
            let ocrText = hasOCRTextFlag ? try reader.readString() : nil
            let ocrStatus: OCRStatus? = hasOCRStatusFlag ? (ocrStatusNoTextVal ? .verifiedNoText : .completedWithText) : nil
            let singleLineEligible: Bool? = hasSingleLine ? singleLineVal : nil
            let plainSingleLineEligible: Bool? = hasPlainSingleLine ? plainSingleLineVal : nil
            let hasEmbeddedImage: Bool? = hasEmbeddedImageFlag ? embeddedImageVal : nil
            let searchTextSynthesized: Bool? = hasSynthesizedFlag ? synthesizedVal : nil

            let item = ClipboardItem(
                verbatimID: id,
                copiedAt: copiedAt,
                source: SourceApplication(bundleIdentifier: bundleID, name: sourceName, confidence: confidence),
                kind: kind,
                textPreview: textPreview,
                searchText: searchText,
                payloadByteCount: payloadByteCount,
                fingerprint: fingerprint,
                isPinned: isPinned,
                isRecent: isRecent,
                title: title,
                note: note,
                tags: tags,
                searchTextTruncated: searchTextTruncated,
                copyCount: copyCount,
                occurrenceRevision: occurrenceRevision,
                explicitURL: explicitURL,
                singleLineDirectPasteEligible: singleLineEligible,
                plainTextSingleLineDirectPasteEligible: plainSingleLineEligible,
                hasEmbeddedImage: hasEmbeddedImage,
                searchTextSynthesized: searchTextSynthesized,
                ocrText: ocrText,
                ocrStatus: ocrStatus
            )
            items.append(item)
        }

        // 4. Stacks
        let stackCount = try reader.readCount(minBytesPerElement: 18, maxCount: 10_000)
        var stacks: [SavedStack] = []
        stacks.reserveCapacity(min(stackCount, 256))
        for _ in 0..<stackCount {
            let stackID = try reader.readUUID()
            let name = try reader.readString()
            let memberCount = try reader.readCount(minBytesPerElement: 17, maxCount: 100_000)
            var memberships: [StackMembership] = []
            memberships.reserveCapacity(min(memberCount, 1_024))
            for _ in 0..<memberCount {
                let memberID = try reader.readUUID()
                let url = try reader.readOptionalString()
                memberships.append(StackMembership(itemID: memberID, associatedURL: url))
            }
            stacks.append(SavedStack(id: stackID, name: name, memberships: memberships))
        }

        // 5. Snippets
        let snippets: [SavedSnippet]?
        switch try reader.readUInt8() {
        case 0:
            snippets = nil
        case 1:
            let snippetCount = try reader.readCount(minBytesPerElement: 35, maxCount: ClipboardAnnotationPolicy.maxSnippets)
            var list: [SavedSnippet] = []
            list.reserveCapacity(min(snippetCount, 256))
            for _ in 0..<snippetCount {
                let id = try reader.readUUID()
                let title = try reader.readString()
                let body = try reader.readString()
                let folder = try reader.readOptionalString()
                let createdAt = try reader.readDate()
                let updatedAt = try reader.readDate()
                list.append(SavedSnippet(id: id, title: title, body: body, folder: folder, createdAt: createdAt, updatedAt: updatedAt))
            }
            snippets = list
        default:
            throw ManifestCodecError.corruptData
        }

        var transformChains: [SavedTransformChain]? = nil
        var smartCollections: [SmartCollection]? = nil
        if formatVersion >= binaryFormatVersionV4 {
            switch try reader.readUInt8() {
            case 0:
                transformChains = nil
            case 1:
                let count = try reader.readCount(minBytesPerElement: 34, maxCount: ClipboardAnnotationPolicy.maxTransformChains)
                var list: [SavedTransformChain] = []
                list.reserveCapacity(count)
                for _ in 0..<count {
                    let id = try reader.readUUID()
                    let name = try reader.readString()
                    let stepIDs = try reader.readStringArray(maxCount: ClipboardAnnotationPolicy.maxTransformChainSteps)
                    let createdAt = try reader.readDate()
                    let updatedAt = try reader.readDate()
                    list.append(SavedTransformChain(id: id, name: name, stepIDs: stepIDs, createdAt: createdAt, updatedAt: updatedAt))
                }
                transformChains = list
            default:
                throw ManifestCodecError.corruptData
            }

            switch try reader.readUInt8() {
            case 0:
                smartCollections = nil
            case 1:
                let count = try reader.readCount(minBytesPerElement: 34, maxCount: ClipboardAnnotationPolicy.maxSmartCollections)
                var list: [SmartCollection] = []
                list.reserveCapacity(count)
                for _ in 0..<count {
                    let id = try reader.readUUID()
                    let name = try reader.readString()
                    let query = try reader.readString()
                    let createdAt = try reader.readDate()
                    let updatedAt = try reader.readDate()
                    list.append(SmartCollection(id: id, name: name, query: query, createdAt: createdAt, updatedAt: updatedAt))
                }
                smartCollections = list
            default:
                throw ManifestCodecError.corruptData
            }
        }

        guard reader.remaining == 0 else { throw ManifestCodecError.corruptData }
        return LibraryState(
            schemaVersion: schemaVersion,
            items: items,
            stacks: stacks,
            settings: settings,
            snippets: snippets,
            transformChains: transformChains,
            smartCollections: smartCollections,
            lastUserCopyID: lastUserCopyID
        )
    }

    // MARK: Enum Tag Mapping

    private static func encodeClipKind(_ v: ClipKind) -> UInt8 {
        switch v { case .text: 0; case .richText: 1; case .url: 2; case .image: 3; case .files: 4 }
    }
    private static func decodeClipKind(_ raw: UInt8) throws -> ClipKind {
        switch raw { case 0: .text; case 1: .richText; case 2: .url; case 3: .image; case 4: .files; default: throw ManifestCodecError.corruptData }
    }
    private static func encodeSourceConfidence(_ v: SourceConfidence) -> UInt8 {
        switch v { case .established: 0; case .inferred: 1; case .unknown: 2 }
    }
    private static func decodeSourceConfidence(_ raw: UInt8) throws -> SourceConfidence {
        switch raw { case 0: .established; case 1: .inferred; case 2: .unknown; default: throw ManifestCodecError.corruptData }
    }
    private static func encodeRetention(_ v: Retention) -> UInt8 {
        switch v { case .oneHour: 0; case .oneDay: 1; case .sevenDays: 2; case .thirtyDays: 3; case .ninetyDays: 4; case .ramOnly: 5 }
    }
    private static func decodeRetention(_ raw: UInt8) throws -> Retention {
        switch raw { case 0: .oneHour; case 1: .oneDay; case 2: .sevenDays; case 3: .thirtyDays; case 4: .ninetyDays; case 5: .ramOnly; default: throw ManifestCodecError.corruptData }
    }
    private static func encodeItemAction(_ v: ItemAction) -> UInt8 {
        switch v { case .copy: 0; case .paste: 1 }
    }
    private static func decodeItemAction(_ raw: UInt8) throws -> ItemAction {
        switch raw { case 0: .copy; case 1: .paste; default: throw ManifestCodecError.corruptData }
    }
    private static func encodeDeduplicationMode(_ v: DeduplicationMode) -> UInt8 {
        switch v { case .consecutive: 0; case .moveExistingToTop: 1 }
    }
    private static func decodeDeduplicationMode(_ raw: UInt8) throws -> DeduplicationMode {
        switch raw { case 0: .consecutive; case 1: .moveExistingToTop; default: throw ManifestCodecError.corruptData }
    }
    private static func encodeDirectPasteMode(_ v: DirectPasteMode) -> UInt8 {
        switch v { case .strictAllowlist: 0; case .safeTargets: 1 }
    }
    private static func decodeDirectPasteMode(_ raw: UInt8) throws -> DirectPasteMode {
        switch raw { case 0: .strictAllowlist; case 1: .safeTargets; default: throw ManifestCodecError.corruptData }
    }
    private static func encodeInterfaceTextSize(_ v: InterfaceTextSize) -> UInt8 {
        switch v { case .compact: 0; case .standard: 1; case .comfortable: 2 }
    }
    private static func decodeInterfaceTextSize(_ raw: UInt8) throws -> InterfaceTextSize {
        switch raw { case 0: .compact; case 1: .standard; case 2: .comfortable; default: throw ManifestCodecError.corruptData }
    }
    private static func encodePalettePresentation(_ v: PalettePresentation) -> UInt8 {
        switch v { case .cards: 0; case .list: 1 }
    }
    private static func decodePalettePresentation(_ raw: UInt8) throws -> PalettePresentation {
        switch raw { case 0: .cards; case 1: .list; default: throw ManifestCodecError.corruptData }
    }

    // MARK: Compact Bounds-Checked Binary Writer & Reader

    private struct BinaryWriter {
        var bytes: [UInt8] = []
        var data: Data { Data(bytes) }
        init(estimatedCapacity: Int) { bytes.reserveCapacity(estimatedCapacity) }

        mutating func writeRaw(_ data: Data) { bytes.append(contentsOf: data) }
        mutating func writeUInt8(_ v: UInt8) { bytes.append(v) }
        mutating func writeBool(_ v: Bool) { bytes.append(v ? 1 : 0) }
        mutating func writeOptionalBool(_ v: Bool?) {
            guard let v else { bytes.append(0); return }
            bytes.append(v ? 2 : 1)
        }
        mutating func writeOptionalUInt8(_ v: UInt8?) {
            guard let v else { bytes.append(0); return }
            bytes.append(1)
            bytes.append(v)
        }
        mutating func writeUInt16(_ v: UInt16) {
            bytes.append(UInt8((v >> 8) & 0xFF))
            bytes.append(UInt8(v & 0xFF))
        }
        mutating func writeUInt32(_ v: UInt32) {
            bytes.append(UInt8((v >> 24) & 0xFF))
            bytes.append(UInt8((v >> 16) & 0xFF))
            bytes.append(UInt8((v >> 8) & 0xFF))
            bytes.append(UInt8(v & 0xFF))
        }
        mutating func writeUInt64(_ v: UInt64) {
            bytes.append(UInt8((v >> 56) & 0xFF))
            bytes.append(UInt8((v >> 48) & 0xFF))
            bytes.append(UInt8((v >> 40) & 0xFF))
            bytes.append(UInt8((v >> 32) & 0xFF))
            bytes.append(UInt8((v >> 24) & 0xFF))
            bytes.append(UInt8((v >> 16) & 0xFF))
            bytes.append(UInt8((v >> 8) & 0xFF))
            bytes.append(UInt8(v & 0xFF))
        }
        mutating func writeVarUInt(_ value: UInt64) {
            var v = value
            while v >= 0x80 {
                bytes.append(UInt8((v & 0x7F) | 0x80))
                v >>= 7
            }
            bytes.append(UInt8(v))
        }
        mutating func writeDate(_ date: Date) throws {
            let interval = date.timeIntervalSinceReferenceDate
            guard interval.isFinite else { throw ManifestCodecError.corruptData }
            writeUInt64(interval.bitPattern)
        }
        mutating func writeOptionalDate(_ date: Date?) throws {
            guard let date else { bytes.append(0); return }
            bytes.append(1)
            try writeDate(date)
        }
        mutating func writeUUID(_ uuid: UUID) {
            withUnsafeBytes(of: uuid.uuid) { bytes.append(contentsOf: $0) }
        }
        mutating func writeOptionalUUID(_ uuid: UUID?) {
            guard let uuid else { bytes.append(0); return }
            bytes.append(1)
            writeUUID(uuid)
        }
        mutating func writeString(_ string: String) {
            let utf8 = string.utf8
            writeVarUInt(UInt64(utf8.count))
            bytes.append(contentsOf: utf8)
        }
        mutating func writeOptionalString(_ string: String?) {
            guard let string else { bytes.append(0); return }
            bytes.append(1)
            writeString(string)
        }
        mutating func writeStringArray(_ array: [String]) {
            writeVarUInt(UInt64(array.count))
            for s in array { writeString(s) }
        }
        mutating func writeOptionalStringArray(_ array: [String]?) {
            guard let array else { bytes.append(0); return }
            bytes.append(1)
            writeStringArray(array)
        }
    }

    private struct BinaryReader {
        let bytes: [UInt8]
        var offset: Int
        var remaining: Int { bytes.count - offset }

        init(data: Data, offset: Int) {
            self.bytes = Array(data)
            self.offset = offset
        }

        mutating func readUInt8() throws -> UInt8 {
            guard offset < bytes.count else { throw ManifestCodecError.corruptData }
            let v = bytes[offset]
            offset += 1
            return v
        }
        mutating func readBool() throws -> Bool {
            switch try readUInt8() {
            case 0: return false
            case 1: return true
            default: throw ManifestCodecError.corruptData
            }
        }
        mutating func readOptionalBool() throws -> Bool? {
            switch try readUInt8() {
            case 0: return nil
            case 1: return false
            case 2: return true
            default: throw ManifestCodecError.corruptData
            }
        }
        mutating func readOptionalUInt8() throws -> UInt8? {
            switch try readUInt8() {
            case 0: return nil
            case 1: return try readUInt8()
            default: throw ManifestCodecError.corruptData
            }
        }
        mutating func readUInt16() throws -> UInt16 {
            guard remaining >= 2 else { throw ManifestCodecError.corruptData }
            let v = (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
            offset += 2
            return v
        }
        mutating func readUInt32() throws -> UInt32 {
            guard remaining >= 4 else { throw ManifestCodecError.corruptData }
            let v = (UInt32(bytes[offset]) << 24)
                | (UInt32(bytes[offset + 1]) << 16)
                | (UInt32(bytes[offset + 2]) << 8)
                | UInt32(bytes[offset + 3])
            offset += 4
            return v
        }
        mutating func readUInt64() throws -> UInt64 {
            guard remaining >= 8 else { throw ManifestCodecError.corruptData }
            var v: UInt64 = 0
            for i in 0..<8 { v = (v << 8) | UInt64(bytes[offset + i]) }
            offset += 8
            return v
        }
        mutating func readVarUInt() throws -> UInt64 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            for _ in 0..<10 {
                let byte = try readUInt8()
                let chunk = UInt64(byte & 0x7F)
                if shift == 63 && chunk > 1 { throw ManifestCodecError.corruptData }
                result |= chunk << shift
                if (byte & 0x80) == 0 { return result }
                shift += 7
            }
            throw ManifestCodecError.corruptData
        }
        mutating func readInt() throws -> Int {
            let v = try readVarUInt()
            guard v <= UInt64(Int.max) else { throw ManifestCodecError.corruptData }
            return Int(v)
        }
        mutating func readCount(minBytesPerElement: Int, maxCount: Int = 100_000) throws -> Int {
            let count = try readInt()
            guard count >= 0, count <= maxCount, count <= remaining / max(1, minBytesPerElement) else {
                throw ManifestCodecError.corruptData
            }
            return count
        }
        mutating func readDate() throws -> Date {
            let interval = Double(bitPattern: try readUInt64())
            guard interval.isFinite else { throw ManifestCodecError.corruptData }
            return Date(timeIntervalSinceReferenceDate: interval)
        }
        mutating func readOptionalDate() throws -> Date? {
            switch try readUInt8() {
            case 0: return nil
            case 1: return try readDate()
            default: throw ManifestCodecError.corruptData
            }
        }
        mutating func readUUID() throws -> UUID {
            guard remaining >= 16 else { throw ManifestCodecError.corruptData }
            let o = offset
            offset += 16
            return UUID(uuid: (
                bytes[o], bytes[o + 1], bytes[o + 2], bytes[o + 3],
                bytes[o + 4], bytes[o + 5], bytes[o + 6], bytes[o + 7],
                bytes[o + 8], bytes[o + 9], bytes[o + 10], bytes[o + 11],
                bytes[o + 12], bytes[o + 13], bytes[o + 14], bytes[o + 15]
            ))
        }
        mutating func readOptionalUUID() throws -> UUID? {
            switch try readUInt8() {
            case 0: return nil
            case 1: return try readUUID()
            default: throw ManifestCodecError.corruptData
            }
        }
        mutating func readString() throws -> String {
            let length = try readInt()
            guard length >= 0, length <= remaining else { throw ManifestCodecError.corruptData }
            if length == 0 { return "" }
            let slice = bytes[offset..<(offset + length)]
            offset += length
            // `String(decoding:as:UTF8.self)` preserves leading U+FEFF (BOM) verbatim
            // (unlike `NSString`/`String(bytes:encoding:.utf8)` which silently strips BOM),
            // while `elementsEqual` rejects any invalid UTF-8 sequences that turned into U+FFFD.
            let s = String(decoding: slice, as: UTF8.self)
            guard s.utf8.elementsEqual(slice) else {
                throw ManifestCodecError.corruptData
            }
            return s
        }
        mutating func readOptionalString() throws -> String? {
            switch try readUInt8() {
            case 0: return nil
            case 1: return try readString()
            default: throw ManifestCodecError.corruptData
            }
        }
        mutating func readStringArray(maxCount: Int = 4_096) throws -> [String] {
            let count = try readCount(minBytesPerElement: 1, maxCount: maxCount)
            var result: [String] = []
            result.reserveCapacity(min(count, 256))
            for _ in 0..<count { result.append(try readString()) }
            return result
        }
        mutating func readOptionalStringArray(maxCount: Int = 4_096) throws -> [String]? {
            switch try readUInt8() {
            case 0: return nil
            case 1: return try readStringArray(maxCount: maxCount)
            default: throw ManifestCodecError.corruptData
            }
        }
    }
}
