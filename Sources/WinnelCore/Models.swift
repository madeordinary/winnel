import Foundation
import CryptoKit

public enum ClipKind: String, Codable, CaseIterable, Sendable {
    case text, richText, url, image, files

    /// Maps an allowlisted pasteboard representation type to its content kind.
    public static func fromRepresentationType(_ rawType: String) -> ClipKind? {
        switch rawType {
        case "public.file-url": return .files
        case "public.url": return .url
        case "public.png", "public.tiff", "public.jpeg": return .image
        case "public.rtf": return .richText
        case "public.utf8-plain-text", "public.text", "public.plain-text": return .text
        default: return nil
        }
    }

    /// Canonical kind precedence shared between capture admission and repository ingestion.
    public static func classify(representationTypes: [String], hasFileReferences: Bool) -> ClipKind {
        if hasFileReferences || representationTypes.contains("public.file-url") { return .files }
        if representationTypes.contains("public.url") { return .url }
        if representationTypes.contains(where: { ["public.png", "public.tiff", "public.jpeg"].contains($0) }) { return .image }
        if representationTypes.contains("public.rtf") { return .richText }
        return .text
    }
}
public enum SourceConfidence: String, Codable, Sendable { case established, inferred, unknown }
public struct SourceApplication: Codable, Equatable, Sendable {
    public var bundleIdentifier: String?
    public var name: String?
    public var confidence: SourceConfidence
    public init(bundleIdentifier: String? = nil, name: String? = nil, confidence: SourceConfidence = .unknown) { self.bundleIdentifier = bundleIdentifier; self.name = name; self.confidence = confidence }
}
public struct PayloadRepresentation: Codable, Equatable, Sendable {
    public var type: String
    public var data: Data
    public init(type: String, data: Data) { self.type = type; self.data = data }
}
public enum FileAvailability: String, Codable, Sendable { case unknown, available, unavailable, relative }
public struct FileReference: Codable, Equatable, Sendable {
    public var urlString: String
    public var displayName: String
    public var availability: FileAvailability
    public init(urlString: String, displayName: String, availability: FileAvailability = .unknown) { self.urlString = urlString; self.displayName = displayName; self.availability = availability }
}
public struct ClipPayload: Codable, Equatable, Sendable {
    public var representations: [PayloadRepresentation]
    public var fileReferences: [FileReference]
    public init(representations: [PayloadRepresentation] = [], fileReferences: [FileReference] = []) { self.representations = representations; self.fileReferences = fileReferences }
    public var plainText: String? {
        for type in ["public.utf8-plain-text", "public.url", "public.text"] {
            if let value = representations.first(where: { $0.type == type }), let text = String(data: value.data, encoding: .utf8) { return text }
        }
        return nil
    }
    /// A bounded display excerpt; Copy and Export continue to use the untouched payload.
    public func boundedPlainText(maximumUTF8Bytes: Int = 65_536) -> (text: String, isTruncated: Bool)? {
        guard maximumUTF8Bytes > 0 else { return nil }
        for type in ["public.utf8-plain-text", "public.url", "public.text"] {
            guard let data = representations.first(where: { $0.type == type })?.data else { continue }
            if data.count <= maximumUTF8Bytes {
                if let text = String(data: data, encoding: .utf8) { return (text, false) }
            } else {
                // A UTF-8 character can straddle the limit by at most three bytes.
                for removed in 0...min(3, maximumUTF8Bytes) {
                    if let text = String(data: data.prefix(maximumUTF8Bytes - removed), encoding: .utf8) { return (text, true) }
                }
            }
        }
        return nil
    }
    /// Strictly decodes only the explicit `public.url` representation; never falls back to
    /// companion plain text so malformed URL representations cannot open an unintended target.
    public var explicitURLString: String? {
        guard let value = representations.first(where: { $0.type == "public.url" }) else { return nil }
        return String(data: value.data, encoding: .utf8)
    }
    /// Display helper preferring `public.url` and falling back to `plainText` for inspection only.
    public var urlString: String? {
        explicitURLString ?? plainText
    }
    /// Bounded UTF-8 URL excerpt preferring `public.url` without decoding unbounded raw bytes in UI views.
    public func boundedURLText(maximumUTF8Bytes: Int = 2_048) -> (text: String, isTruncated: Bool)? {
        for type in ["public.url", "public.utf8-plain-text", "public.text"] {
            guard let data = representations.first(where: { $0.type == type })?.data else { continue }
            if data.count <= maximumUTF8Bytes {
                if let text = String(data: data, encoding: .utf8) { return (text, false) }
            } else {
                for removed in 0...min(3, maximumUTF8Bytes) {
                    if let text = String(data: data.prefix(maximumUTF8Bytes - removed), encoding: .utf8) { return (text, true) }
                }
            }
        }
        return nil
    }
    /// All distinct companion plain-text representations (`public.utf8-plain-text` and `public.text`),
    /// excluding `public.url`, preserved in priority order.
    public var companionPlainTexts: [String] {
        var result: [String] = []
        var seenTrimmed = Set<String>()
        for type in ["public.utf8-plain-text", "public.text"] {
            for value in representations where value.type == type {
                guard let text = String(data: value.data, encoding: .utf8) else { continue }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if seenTrimmed.insert(trimmed).inserted {
                    result.append(text)
                }
            }
        }
        return result
    }
    /// True if any stored representation is an image flavor (`public.png`, `public.tiff`, `public.jpeg`).
    public var hasEmbeddedImage: Bool {
        let imageTypes: Set<String> = ["public.png", "public.tiff", "public.jpeg"]
        return representations.contains { imageTypes.contains($0.type) }
    }
    /// Preferred raw image representation bytes (`public.png`, `public.jpeg`, then `public.tiff`)
    /// for on-demand/background Vision OCR and previews.
    public var primaryImageData: Data? {
        for type in ["public.png", "public.jpeg", "public.tiff"] {
            if let rep = representations.first(where: { $0.type == type }), !rep.data.isEmpty {
                return rep.data
            }
        }
        return nil
    }
    /// Unified searchable plain text used by both ingestion excerpting and full-payload search hydration.
    /// Includes every distinct companion text representation (`public.utf8-plain-text` and `public.text`)
    /// alongside every distinct `public.url` on separate lines so searching finds any of them.
    public var searchableText: String? {
        var parts = companionPlainTexts
        var seenTrimmed = Set(parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        for value in representations where value.type == "public.url" {
            guard let raw = String(data: value.data, encoding: .utf8) else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seenTrimmed.insert(trimmed).inserted {
                parts.append(trimmed)
            }
        }
        if !parts.isEmpty {
            return parts.joined(separator: "\n")
        }
        if !fileReferences.isEmpty { return fileReferences.map(\.displayName).joined(separator: ", ") }
        return nil
    }
    /// True when `searchableText` joins additional distinct representations beyond canonical `plainText`
    /// (e.g. a clip carrying different `public.utf8-plain-text` and `public.text` strings), so outbound
    /// text drag must use canonical `plainText` instead of synthesized `searchText`.
    public var hasSynthesizedSearchText: Bool {
        guard let search = searchableText, let canonical = plainText else { return false }
        return search != canonical
    }
    /// Evaluates whether the payload that automatic `Plain Text by Default` would write passes Tier 1
    /// single-line Direct Paste rules (linked images and files retain their original representations
    /// and return `false`; URL clips prefer `public.url`).
    public func isPlainTextByDefaultSingleLineEligible(kind: ClipKind) -> Bool {
        let imageTypes: Set<String> = ["public.png", "public.tiff", "public.jpeg"]
        if !fileReferences.isEmpty || representations.contains(where: { imageTypes.contains($0.type) }) {
            return false
        }
        let candidate: String? = (kind == .url) ? (explicitURLString ?? plainText) : plainText
        guard let candidate else { return false }
        return PastePolicy.isSingleLineText(candidate)
    }
    /// True if any stored representation or file reference belongs to the given skipped-kind set.
    public func containsAnyKind(_ kinds: Set<ClipKind>) -> Bool {
        guard !kinds.isEmpty else { return false }
        if kinds.contains(.files), !fileReferences.isEmpty { return true }
        return representations.contains { rep in
            guard let kind = ClipKind.fromRepresentationType(rep.type) else { return false }
            return kinds.contains(kind)
        }
    }
    public var byteCount: Int { representations.reduce(0) { $0 + $1.data.count + $1.type.utf8.count } + fileReferences.reduce(0) { $0 + $1.urlString.utf8.count + $1.displayName.utf8.count } }
    public var fingerprint: String {
        var bytes = Data()
        func append(_ data: Data) { var length = UInt64(data.count).bigEndian; withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }; bytes.append(data) }
        append(Data("winnel-payload-v1".utf8))
        for representation in representations { append(Data(representation.type.utf8)); append(representation.data) }
        append(Data("file-references".utf8))
        for file in fileReferences { append(Data(file.urlString.utf8)) }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}
public enum ClipboardAnnotationPolicy {
    public static let maxItemTitleUTF8Bytes = 120
    public static let maxNoteUTF8Bytes = 2_000
    public static let maxTagsPerItem = 16
    public static let maxTagUTF8Bytes = 48
    public static let maxSnippets = 500
    public static let maxSnippetTitleUTF8Bytes = 120
    public static let maxSnippetFolderUTF8Bytes = 64
    public static let maxSnippetBodyUTF8Bytes = 16_384
    public static let maxAggregateMetadataUTF8Bytes = 4 * 1024 * 1024
    public static let maxAggregateOCRUTF8Bytes = 4 * 1024 * 1024
    public static let maxTransformChains = 50
    public static let maxTransformChainNameUTF8Bytes = 80
    public static let maxTransformChainSteps = 8
    public static let maxSmartCollections = 50
    public static let maxSmartCollectionNameUTF8Bytes = 80
    public static let maxSmartCollectionQueryUTF8Bytes = 512
    public static let maxExplicitOCRCopyUTF8Bytes = 65_536

    public static func normalizeOCRText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let normalized = ClipboardItem.normalizedSearchExcerpt(
            raw,
            maxUTF8Bytes: ClipboardItem.maxOCRTextUTF8Bytes,
            maxCharacters: ClipboardItem.maxOCRTextCharacters
        ).text
        return normalized.isEmpty ? nil : normalized
    }

    /// Normalizes explicit user-requested OCR extraction ("Extract Text", "Copy Text from Image",
    /// "Save as Clip") while preserving line breaks up to `maxExplicitOCRCopyUTF8Bytes` (64 KiB)
    /// and explicitly reporting truncation so multi-line screenshots are never silently flattened.
    public static func normalizeExplicitOCRText(_ raw: String?) -> (text: String, truncated: Bool)? {
        guard let raw else { return nil }
        let unified = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var cleaned = String()
        cleaned.reserveCapacity(min(unified.utf8.count, maxExplicitOCRCopyUTF8Bytes))
        var utf8Count = 0
        var truncated = false
        for line in unified.split(separator: "\n", omittingEmptySubsequences: false) {
            var trimmedLine = String()
            for scalar in line.unicodeScalars {
                if scalar == "\t" {
                    trimmedLine.unicodeScalars.append(scalar)
                } else if scalar.properties.generalCategory == .control || scalar == "\u{0000}" {
                    continue
                } else {
                    trimmedLine.unicodeScalars.append(scalar)
                }
            }
            let finalLine = trimmedLine.trimmingCharacters(in: .whitespaces)
            guard !finalLine.isEmpty else { continue }
            let prefix = cleaned.isEmpty ? "" : "\n"
            let prefixBytes = prefix.utf8.count
            let lineBytes = finalLine.utf8.count
            if utf8Count + prefixBytes + lineBytes <= maxExplicitOCRCopyUTF8Bytes {
                cleaned.append(prefix)
                cleaned.append(finalLine)
                utf8Count += prefixBytes + lineBytes
            } else {
                truncated = true
                if !prefix.isEmpty {
                    guard let firstScalar = finalLine.unicodeScalars.first else { break }
                    let firstBytes = String(firstScalar).utf8.count
                    guard utf8Count + prefixBytes + firstBytes <= maxExplicitOCRCopyUTF8Bytes else { break }
                    cleaned.append(prefix)
                    utf8Count += prefixBytes
                }
                for scalar in finalLine.unicodeScalars {
                    let scalarBytes = String(scalar).utf8.count
                    if utf8Count + scalarBytes > maxExplicitOCRCopyUTF8Bytes { break }
                    cleaned.unicodeScalars.append(scalar)
                    utf8Count += scalarBytes
                }
                break
            }
        }
        guard !cleaned.isEmpty else { return nil }
        return (cleaned, truncated)
    }

    public static func isValidStoredOCR(text: String?, status: OCRStatus?) -> Bool {
        if let text {
            guard !text.isEmpty, text.utf8.count <= ClipboardItem.maxOCRTextUTF8Bytes else { return false }
            guard status == .completedWithText else { return false }
            return true
        }
        if let status {
            return status == .verifiedNoText
        }
        return true
    }

    public static func normalizeTransformChain(name: String, stepIDs: [String]) throws -> (name: String, stepIDs: [String]) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty,
              trimmedName.utf8.count <= maxTransformChainNameUTF8Bytes,
              !trimmedName.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0) }) else {
            throw LibraryError.invalidAnnotation
        }
        guard (1...maxTransformChainSteps).contains(stepIDs.count),
              stepIDs.allSatisfy({ TextTransform(rawValue: $0) != nil }) else {
            throw LibraryError.invalidAnnotation
        }
        return (trimmedName, stepIDs)
    }

    public static func normalizeSmartCollection(name: String, query: String) throws -> (name: String, query: String) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty,
              trimmedName.utf8.count <= maxSmartCollectionNameUTF8Bytes,
              !trimmedName.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0) }) else {
            throw LibraryError.invalidAnnotation
        }
        guard !trimmedQuery.isEmpty,
              trimmedQuery.utf8.count <= maxSmartCollectionQueryUTF8Bytes,
              !trimmedQuery.unicodeScalars.contains(where: { $0.value == 0 || CharacterSet.newlines.contains($0) }) else {
            throw LibraryError.invalidAnnotation
        }
        let parsed = SearchQuery.parse(trimmedQuery)
        guard !parsed.isEmpty, !parsed.hasImpossibleFilter,
              parsed.textTerms.count + parsed.exactTags.count + parsed.tagOrHexTerms.count + parsed.appFilters.count + parsed.kindFilters.count + parsed.stackFilters.count + parsed.hasFilters.count + parsed.stateFilters.count <= 24 else {
            throw LibraryError.invalidAnnotation
        }
        return (trimmedName, trimmedQuery)
    }

    public static func normalizeTitle(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0) }) else {
            throw LibraryError.invalidAnnotation
        }
        guard trimmed.utf8.count <= maxItemTitleUTF8Bytes else { throw LibraryError.invalidAnnotation }
        return trimmed
    }

    public static func isValidStoredTitle(_ title: String?) -> Bool {
        guard let title else { return true }
        guard let normalized = try? normalizeTitle(title) else { return false }
        return normalized == title
    }

    public static func normalizeSnippetFolder(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0) }) else {
            throw LibraryError.invalidSnippet
        }
        guard trimmed.utf8.count <= maxSnippetFolderUTF8Bytes else { throw LibraryError.invalidSnippet }
        return trimmed
    }

    public static func isValidStoredSnippetFolder(_ folder: String?) -> Bool {
        guard let folder else { return true }
        guard let normalized = try? normalizeSnippetFolder(folder) else { return false }
        return normalized == folder
    }

    public static func normalizeNote(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.utf8.count <= maxNoteUTF8Bytes else { throw LibraryError.invalidAnnotation }
        return trimmed
    }

    public static func isValidStoredNote(_ note: String?) -> Bool {
        guard let note else { return true }
        return note.utf8.count <= maxNoteUTF8Bytes
    }

    public static func normalizeTag(_ raw: String) -> String? {
        normalizeTag(raw[...])
    }

    public static func normalizeTag(_ raw: Substring) -> String? {
        let scalars = raw.unicodeScalars
        var start = scalars.startIndex
        var end = scalars.endIndex
        while start < end && CharacterSet.whitespacesAndNewlines.contains(scalars[start]) {
            scalars.formIndex(after: &start)
        }
        while end > start {
            let prev = scalars.index(before: end)
            if CharacterSet.whitespacesAndNewlines.contains(scalars[prev]) {
                end = prev
            } else {
                break
            }
        }
        while start < end && scalars[start] == "#" {
            scalars.formIndex(after: &start)
        }
        while start < end && CharacterSet.whitespacesAndNewlines.contains(scalars[start]) {
            scalars.formIndex(after: &start)
        }
        guard start < end else { return nil }
        var normalized = ""
        normalized.reserveCapacity(maxTagUTF8Bytes)
        var previousWasSpace = false
        var idx = start
        while idx < end {
            let scalar = scalars[idx]
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !previousWasSpace {
                    normalized.append("-")
                    previousWasSpace = true
                }
            } else if CharacterSet.controlCharacters.contains(scalar) || scalar == "#" || scalar == "," {
                return nil
            } else {
                normalized.unicodeScalars.append(scalar)
                previousWasSpace = false
            }
            // Stop early on huge pasted runs before allocating or lowercasing unbounded input.
            if normalized.utf8.count > maxTagUTF8Bytes * 2 { return nil }
            scalars.formIndex(after: &idx)
        }
        normalized = normalized.lowercased()
        guard !normalized.isEmpty, normalized.utf8.count <= maxTagUTF8Bytes else { return nil }
        return normalized
    }

    public static func isValidStoredTag(_ tag: String) -> Bool {
        guard !tag.isEmpty, tag.utf8.count <= maxTagUTF8Bytes else { return false }
        return normalizeTag(tag) == tag
    }

    public static func normalizeTags(_ rawTags: [String]) throws -> [String]? {
        var result: [String] = []
        var seen = Set<String>()
        for raw in rawTags {
            let slice = trimmedSlice(raw[...])
            if slice.isEmpty { continue }
            guard let normalized = normalizeTag(slice) else { throw LibraryError.invalidAnnotation }
            if seen.insert(normalized).inserted {
                guard result.count < maxTagsPerItem else { throw LibraryError.invalidAnnotation }
                result.append(normalized)
            }
        }
        return result.isEmpty ? nil : result
    }

    private static func trimmedSlice(_ raw: Substring) -> Substring {
        var start = raw.startIndex
        var end = raw.endIndex
        while start < end && (raw[start].isWhitespace || raw[start].isNewline) {
            raw.formIndex(after: &start)
        }
        while end > start {
            let prev = raw.index(before: end)
            if raw[prev].isWhitespace || raw[prev].isNewline {
                end = prev
            } else {
                break
            }
        }
        return raw[start..<end]
    }

    /// Incrementally streams comma-, newline-, or space-separated `#tag` input in a single pass
    /// without materializing intermediate arrays or scanning past the first invalid/excess tag.
    public static func parseTagInput(_ raw: String) throws -> [String]? {
        var result: [String] = []
        result.reserveCapacity(maxTagsPerItem)
        var seen = Set<String>()
        seen.reserveCapacity(maxTagsPerItem)

        func recordNormalized(_ normalized: String?) throws {
            guard let normalized else { throw LibraryError.invalidAnnotation }
            if seen.insert(normalized).inserted {
                guard result.count < maxTagsPerItem else { throw LibraryError.invalidAnnotation }
                result.append(normalized)
            }
        }

        let scalars = raw.unicodeScalars
        let end = scalars.endIndex
        var cursor = scalars.startIndex

        func isChunkDelimiter(_ s: Unicode.Scalar) -> Bool {
            s == "," || CharacterSet.newlines.contains(s)
        }
        func isHorizontalSpace(_ s: Unicode.Scalar) -> Bool {
            CharacterSet.whitespaces.contains(s)
        }

        /// Streams a single tag from `start` until a chunk delimiter (`,` or newline) or end,
        /// updating `cursor` past the delimiter and failing immediately past the byte limit.
        func consumeSingleTag(from start: String.UnicodeScalarView.Index) throws {
            var idx = start
            while idx < end && scalars[idx] == "#" {
                scalars.formIndex(after: &idx)
            }
            while idx < end && isHorizontalSpace(scalars[idx]) {
                scalars.formIndex(after: &idx)
            }
            var normalized = ""
            normalized.reserveCapacity(maxTagUTF8Bytes)
            var pendingHyphen = false
            while idx < end && !isChunkDelimiter(scalars[idx]) {
                let scalar = scalars[idx]
                if isHorizontalSpace(scalar) {
                    if !normalized.isEmpty { pendingHyphen = true }
                } else if CharacterSet.controlCharacters.contains(scalar) || scalar == "#" {
                    throw LibraryError.invalidAnnotation
                } else {
                    if pendingHyphen {
                        normalized.append("-")
                        pendingHyphen = false
                    }
                    normalized.unicodeScalars.append(scalar)
                    if normalized.utf8.count > maxTagUTF8Bytes * 2 {
                        throw LibraryError.invalidAnnotation
                    }
                }
                scalars.formIndex(after: &idx)
            }
            cursor = idx < end ? scalars.index(after: idx) : end
            normalized = normalized.lowercased()
            guard !normalized.isEmpty, normalized.utf8.count <= maxTagUTF8Bytes else {
                throw LibraryError.invalidAnnotation
            }
            try recordNormalized(normalized)
        }

        while cursor < end {
            // Skip empty chunks, delimiters, and leading whitespace.
            while cursor < end && (isChunkDelimiter(scalars[cursor]) || isHorizontalSpace(scalars[cursor])) {
                scalars.formIndex(after: &cursor)
            }
            guard cursor < end else { break }

            let chunkStart = cursor
            if scalars[chunkStart] != "#" {
                try consumeSingleTag(from: chunkStart)
                continue
            }

            // Chunk starts with `#`: scan the first whitespace-delimited token only.
            var tok1End = chunkStart
            var tok1ContentBytes = 0
            var pastHashes = false
            while tok1End < end && !isChunkDelimiter(scalars[tok1End]) && !isHorizontalSpace(scalars[tok1End]) {
                let s = scalars[tok1End]
                if pastHashes {
                    tok1ContentBytes += UTF8.width(s)
                    if tok1ContentBytes > maxTagUTF8Bytes * 2 { throw LibraryError.invalidAnnotation }
                } else if s != "#" {
                    pastHashes = true
                    tok1ContentBytes += UTF8.width(s)
                }
                scalars.formIndex(after: &tok1End)
            }

            var nextStart = tok1End
            while nextStart < end && isHorizontalSpace(scalars[nextStart]) {
                scalars.formIndex(after: &nextStart)
            }

            if nextStart == end || isChunkDelimiter(scalars[nextStart]) {
                // Single `#tag` token in this chunk.
                try recordNormalized(normalizeTag(Substring(scalars[chunkStart..<tok1End])))
                cursor = nextStart < end ? scalars.index(after: nextStart) : end
            } else if scalars[nextStart] != "#" {
                // Multi-word tag beginning with `#` (e.g. `#release notes`).
                try consumeSingleTag(from: chunkStart)
            } else {
                // Space-separated `#tag1 #tag2 ...`: stream token-by-token until chunk delimiter.
                try recordNormalized(normalizeTag(Substring(scalars[chunkStart..<tok1End])))
                var tokStart = nextStart
                while tokStart < end && !isChunkDelimiter(scalars[tokStart]) {
                    guard scalars[tokStart] == "#" else { throw LibraryError.invalidAnnotation }
                    var tokEnd = tokStart
                    var bodyBytes = 0
                    var seenNonHash = false
                    while tokEnd < end && !isChunkDelimiter(scalars[tokEnd]) && !isHorizontalSpace(scalars[tokEnd]) {
                        let s = scalars[tokEnd]
                        if seenNonHash {
                            bodyBytes += UTF8.width(s)
                            if bodyBytes > maxTagUTF8Bytes * 2 { throw LibraryError.invalidAnnotation }
                        } else if s != "#" {
                            seenNonHash = true
                            bodyBytes += UTF8.width(s)
                        }
                        scalars.formIndex(after: &tokEnd)
                    }
                    try recordNormalized(normalizeTag(Substring(scalars[tokStart..<tokEnd])))
                    tokStart = tokEnd
                    while tokStart < end && isHorizontalSpace(scalars[tokStart]) {
                        scalars.formIndex(after: &tokStart)
                    }
                }
                cursor = tokStart < end ? scalars.index(after: tokStart) : end
            }
        }
        return result.isEmpty ? nil : result
    }

    public static func isValidStoredTags(_ tags: [String]?) -> Bool {
        guard let tags else { return true }
        guard tags.count <= maxTagsPerItem else { return false }
        var seen = Set<String>()
        for tag in tags {
            guard isValidStoredTag(tag), seen.insert(tag).inserted else { return false }
        }
        return true
    }

    /// Parses an exact `#tag` search query (e.g. `#swift`, `#work-notes`).
    public static func exactTagQuery(from rawQuery: String) -> String? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#"), trimmed.count > 1 else { return nil }
        let body = String(trimmed.dropFirst())
        guard !body.contains(where: { $0.isWhitespace || $0 == "#" || $0 == "," }) else { return nil }
        return normalizeTag(body)
    }

    public static func normalizeSnippet(title: String, body: String) throws -> (title: String, body: String) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, trimmedTitle.utf8.count <= maxSnippetTitleUTF8Bytes else {
            throw LibraryError.invalidSnippet
        }
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              body.utf8.count <= maxSnippetBodyUTF8Bytes else {
            throw LibraryError.invalidSnippet
        }
        return (trimmedTitle, body)
    }

    public static func isValidStoredSnippet(_ snippet: SavedSnippet) -> Bool {
        let trimmedTitle = snippet.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, trimmedTitle == snippet.title,
              snippet.title.utf8.count <= maxSnippetTitleUTF8Bytes else { return false }
        guard !snippet.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              snippet.body.utf8.count <= maxSnippetBodyUTF8Bytes else { return false }
        guard isValidStoredSnippetFolder(snippet.folder) else { return false }
        return true
    }
}

public struct SavedSnippet: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var title: String
    public var body: String
    public var folder: String?
    public var createdAt: Date
    public var updatedAt: Date
    public init(id: UUID = UUID(), title: String, body: String, folder: String? = nil, createdAt: Date, updatedAt: Date? = nil) {
        self.id = id
        self.title = title
        self.body = body
        self.folder = folder
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }
}

/// Durable on-device OCR persistence state. Never set to `.completedWithText` unless `ocrText`
/// is persisted in the same manifest; session-only overflow results stay in RAM `OCRCache`.
public enum OCRStatus: String, Codable, Equatable, Sendable {
    case completedWithText
    case verifiedNoText
}

/// User-defined pipeline of 1–8 deterministic `TextTransform` steps persisted via stable string IDs.
public struct SavedTransformChain: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var stepIDs: [String]
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: UUID = UUID(), name: String, stepIDs: [String], createdAt: Date, updatedAt: Date? = nil) {
        self.id = id
        self.name = name
        self.stepIDs = stepIDs
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    public init(id: UUID = UUID(), name: String, steps: [TextTransform], createdAt: Date, updatedAt: Date? = nil) {
        self.init(id: id, name: name, stepIDs: steps.map(\.rawValue), createdAt: createdAt, updatedAt: updatedAt)
    }

    /// Resolves persisted step IDs to known transforms; returns nil if any step ID is unrecognized
    /// (for example from a newer release), allowing safe load-time disabling instead of corruption.
    public var resolvedSteps: [TextTransform]? {
        guard (1...ClipboardAnnotationPolicy.maxTransformChainSteps).contains(stepIDs.count) else { return nil }
        var steps: [TextTransform] = []
        steps.reserveCapacity(stepIDs.count)
        for raw in stepIDs {
            guard let step = TextTransform(rawValue: raw) else { return nil }
            steps.append(step)
        }
        return steps
    }
}

/// Named dynamic Search v2 query view. Strictly read-only — never extends retention or grants access.
public struct SmartCollection: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var query: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: UUID = UUID(), name: String, query: String, createdAt: Date, updatedAt: Date? = nil) {
        self.id = id
        self.name = name
        self.query = query
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }
}

public struct ItemOccurrence: Hashable, Codable, Sendable {
    public let id: UUID
    public let copiedAt: Date
    public let occurrenceRevision: Int
    public init(id: UUID, copiedAt: Date, occurrenceRevision: Int) {
        self.id = id
        self.copiedAt = copiedAt
        self.occurrenceRevision = occurrenceRevision
    }
}

public struct ClipboardItem: Identifiable, Codable, Equatable, Sendable {
    public static let maxTextPreviewCharacters = 512
    public static let maxTextPreviewUTF8Bytes = 1_024
    public static let maxSearchTextCharacters = 2_048
    public static let maxSearchTextUTF8Bytes = 2_048
    public static let maxOCRTextCharacters = 4_096
    public static let maxOCRTextUTF8Bytes = 4_096

    public var id: UUID
    public var copiedAt: Date
    public var source: SourceApplication
    public var kind: ClipKind
    public var textPreview: String
    public var searchText: String
    public var payloadByteCount: Int
    public var fingerprint: String
    public var isPinned: Bool
    public var isRecent: Bool
    // Optional fields preserve decoding of existing v1 manifests without rewriting unchanged ciphertext.
    public var title: String?
    public var note: String?
    public var tags: [String]?
    public var searchTextTruncated: Bool?
    public var copyCount: Int?
    public var occurrenceRevision: Int?
    /// Authoritative bounded `public.url` value stored separately from `searchText` so titled links
    /// drag their exact URL rather than parsing newline-joined searchable text.
    public var explicitURL: String?
    /// Exact ingestion-time `PastePolicy.isSingleLineTextPayload` result for Tier-1 UI/action parity.
    public var singleLineDirectPasteEligible: Bool?
    /// Exact ingestion-time Tier-1 single-line eligibility when `Plain Text by Default` is enabled.
    public var plainTextSingleLineDirectPasteEligible: Bool?
    /// True when the payload contains an embedded image flavor (e.g. Safari linked image: `public.url` + `public.png`)
    /// so `Plain Text by Default` labels honestly reflect that the image representation is preserved.
    public var hasEmbeddedImage: Bool?
    /// True when `searchText` combines additional distinct text flavors beyond canonical `plainText`
    /// so outbound text drag does not export synthesized multi-flavor text.
    public var searchTextSynthesized: Bool?
    /// Normalized on-device Vision OCR text excerpt (bounded to 4 KiB UTF-8), encrypted inside
    /// the manifest and deleted atomically with the image item.
    public var ocrText: String?
    /// Durable OCR completion status (`completedWithText` iff `ocrText != nil`; `verifiedNoText`
    /// prevents repeated background OCR on images containing no text).
    public var ocrStatus: OCRStatus?
    public var canRunOCR: Bool { kind == .image || hasEmbeddedImage == true }
    public var effectiveTags: [String] { tags ?? [] }
    public var effectiveCopyCount: Int { max(1, copyCount ?? 1) }
    public var effectiveOccurrenceRevision: Int { occurrenceRevision ?? 0 }
    public var occurrenceToken: ItemOccurrence {
        ItemOccurrence(id: id, copiedAt: copiedAt, occurrenceRevision: effectiveOccurrenceRevision)
    }
    public var hasAnnotations: Bool { (title?.isEmpty == false) || (note?.isEmpty == false) || !(tags?.isEmpty ?? true) }
    /// Fast O(1) UTF-8 check for whether full-payload search/URL hydration may be needed.
    /// Legacy `.url` items lacking v2 payload metadata are hydrated so companion text and `public.url`
    /// both become searchable and draggable.
    public var mayNeedFullPayloadSearch: Bool {
        searchTextTruncated == true
            || searchText.utf8.count >= Self.maxSearchTextUTF8Bytes
            || ((kind == .text || kind == .richText) && searchTextSynthesized == true)
            || (kind == .url && singleLineDirectPasteEligible == nil)
    }

    /// Validates and bounds an authoritative `public.url` string for compact manifest storage.
    /// Rejects raw control characters and newlines before trimming spaces.
    public static func normalizedStoredExplicitURL(_ raw: String?) -> String? {
        guard let raw, LocalLinkInfo.validatedOpenURL(raw) != nil else { return nil }
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxSearchTextUTF8Bytes else { return nil }
        return trimmed
    }

    /// Strips non-whitespace control characters, collapses whitespace runs to single spaces,
    /// and bounds the excerpt to `maxUTF8Bytes` / `maxCharacters` so binary manifests stay compact
    /// while preserving exact truncation detection for the RAM full-text search index.
    public static func normalizedSearchExcerpt(
        _ text: String,
        maxUTF8Bytes: Int = maxSearchTextUTF8Bytes,
        maxCharacters: Int = maxSearchTextCharacters
    ) -> (text: String, truncated: Bool) {
        guard !text.isEmpty, maxUTF8Bytes > 0, maxCharacters > 0 else { return ("", !text.isEmpty) }
        var normalized = String()
        normalized.reserveCapacity(min(text.utf8.count, maxUTF8Bytes))
        var bytes = 0
        var chars = 0
        var pendingSpace = false
        var truncated = false
        for character in text {
            if character.isWhitespace || character.isNewline {
                if !normalized.isEmpty { pendingSpace = true }
                continue
            }
            if character.unicodeScalars.count == 1,
               let scalar = character.unicodeScalars.first,
               CharacterSet.controlCharacters.contains(scalar) {
                continue
            }
            let spaceBytes = pendingSpace ? 1 : 0
            let spaceChars = pendingSpace ? 1 : 0
            let charBytes = character.utf8.count
            if chars + spaceChars >= maxCharacters || bytes + spaceBytes + charBytes > maxUTF8Bytes {
                truncated = true
                if bytes == 0 && charBytes > maxUTF8Bytes {
                    for scalar in character.unicodeScalars {
                        let sb = scalar.utf8.count
                        if bytes + sb > maxUTF8Bytes { break }
                        normalized.unicodeScalars.append(scalar)
                        bytes += sb
                    }
                }
                break
            }
            if pendingSpace {
                normalized.append(" ")
                bytes += 1
                chars += 1
                pendingSpace = false
            }
            normalized.append(character)
            bytes += charBytes
            chars += 1
        }
        return (normalized, truncated || text.utf8.count > maxUTF8Bytes)
    }

    public static func boundedUTF8(_ text: String, maxUTF8Bytes: Int, maxCharacters: Int) -> (text: String, truncated: Bool) {
        if text.utf8.count <= maxUTF8Bytes && text.utf8.count <= maxCharacters {
            return (text, false)
        }
        var out = String()
        out.reserveCapacity(min(text.utf8.count, maxUTF8Bytes))
        var bytes = 0
        var chars = 0
        for character in text {
            let charBytes = character.utf8.count
            if chars >= maxCharacters || bytes + charBytes > maxUTF8Bytes {
                if bytes == 0 && charBytes > maxUTF8Bytes {
                    // Single grapheme cluster packed with combining marks exceeds byte cap: slice by scalar.
                    for scalar in character.unicodeScalars {
                        let sb = scalar.utf8.count
                        if bytes + sb > maxUTF8Bytes { break }
                        out.unicodeScalars.append(scalar)
                        bytes += sb
                    }
                }
                return (out, true)
            }
            out.append(character)
            bytes += charBytes
            chars += 1
        }
        return (out, false)
    }

    public init(id: UUID = UUID(), copiedAt: Date, source: SourceApplication = .init(), kind: ClipKind, textPreview: String, searchText: String? = nil, payloadByteCount: Int, fingerprint: String, isPinned: Bool = false, isRecent: Bool = true, title: String? = nil, note: String? = nil, tags: [String]? = nil, searchTextTruncated: Bool? = nil, copyCount: Int? = nil, occurrenceRevision: Int? = nil, explicitURL: String? = nil, singleLineDirectPasteEligible: Bool? = nil, plainTextSingleLineDirectPasteEligible: Bool? = nil, hasEmbeddedImage: Bool? = nil, searchTextSynthesized: Bool? = nil, ocrText: String? = nil, ocrStatus: OCRStatus? = nil) {
        self.id = id
        self.copiedAt = copiedAt
        self.source = source
        self.kind = kind
        self.textPreview = Self.boundedUTF8(textPreview, maxUTF8Bytes: Self.maxTextPreviewUTF8Bytes, maxCharacters: Self.maxTextPreviewCharacters).text
        let boundedSearch = Self.boundedUTF8(searchText ?? textPreview, maxUTF8Bytes: Self.maxSearchTextUTF8Bytes, maxCharacters: Self.maxSearchTextCharacters)
        self.searchText = boundedSearch.text
        self.searchTextTruncated = searchTextTruncated ?? (boundedSearch.truncated ? true : nil)
        self.payloadByteCount = max(0, payloadByteCount)
        self.fingerprint = fingerprint
        self.isPinned = isPinned
        self.isRecent = isRecent
        self.title = title
        self.note = note
        self.tags = tags
        self.copyCount = copyCount
        self.occurrenceRevision = occurrenceRevision
        self.explicitURL = Self.normalizedStoredExplicitURL(explicitURL)
        self.singleLineDirectPasteEligible = singleLineDirectPasteEligible
        self.plainTextSingleLineDirectPasteEligible = plainTextSingleLineDirectPasteEligible
        self.hasEmbeddedImage = hasEmbeddedImage
        self.searchTextSynthesized = searchTextSynthesized
        let normalizedOCR = ClipboardAnnotationPolicy.normalizeOCRText(ocrText)
        self.ocrText = normalizedOCR
        if normalizedOCR != nil {
            self.ocrStatus = .completedWithText
        } else {
            self.ocrStatus = (ocrStatus == .verifiedNoText) ? .verifiedNoText : nil
        }
    }

    /// Verbatim internal initializer used by `ManifestCodec` to decode persisted items without
    /// re-running preview/search bounding over thousands of already-stored strings.
    internal init(verbatimID id: UUID, copiedAt: Date, source: SourceApplication, kind: ClipKind, textPreview: String, searchText: String, payloadByteCount: Int, fingerprint: String, isPinned: Bool, isRecent: Bool, title: String?, note: String?, tags: [String]?, searchTextTruncated: Bool?, copyCount: Int?, occurrenceRevision: Int?, explicitURL: String? = nil, singleLineDirectPasteEligible: Bool? = nil, plainTextSingleLineDirectPasteEligible: Bool? = nil, hasEmbeddedImage: Bool? = nil, searchTextSynthesized: Bool? = nil, ocrText: String? = nil, ocrStatus: OCRStatus? = nil) {
        self.id = id
        self.copiedAt = copiedAt
        self.source = source
        self.kind = kind
        self.textPreview = textPreview
        self.searchText = searchText
        self.payloadByteCount = payloadByteCount
        self.fingerprint = fingerprint
        self.isPinned = isPinned
        self.isRecent = isRecent
        self.title = title
        self.note = note
        self.tags = tags
        self.searchTextTruncated = searchTextTruncated
        self.copyCount = copyCount
        self.occurrenceRevision = occurrenceRevision
        self.explicitURL = explicitURL
        self.singleLineDirectPasteEligible = singleLineDirectPasteEligible
        self.plainTextSingleLineDirectPasteEligible = plainTextSingleLineDirectPasteEligible
        self.hasEmbeddedImage = hasEmbeddedImage
        self.searchTextSynthesized = searchTextSynthesized
        self.ocrText = ocrText
        self.ocrStatus = ocrStatus
    }
}
public struct StackMembership: Codable, Equatable, Sendable {
    public var itemID: UUID
    public var associatedURL: String?
    public init(itemID: UUID, associatedURL: String? = nil) { self.itemID = itemID; self.associatedURL = associatedURL }
}
public struct SavedStack: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var memberships: [StackMembership]
    public init(id: UUID = UUID(), name: String, memberships: [StackMembership] = []) { self.id = id; self.name = name; self.memberships = memberships }
}
public enum Retention: String, Codable, CaseIterable, Sendable {
    case oneHour, oneDay, sevenDays, thirtyDays, ninetyDays, ramOnly
    public var duration: TimeInterval? {
        switch self {
        case .oneHour: 3_600
        case .oneDay: 86_400
        case .sevenDays: 604_800
        case .thirtyDays: 30 * 86_400
        case .ninetyDays: 90 * 86_400
        case .ramOnly: nil
        }
    }
}
public enum DeduplicationMode: String, Codable, CaseIterable, Sendable {
    case consecutive
    case moveExistingToTop
}
public enum DirectPasteMode: String, Codable, CaseIterable, Sendable {
    case strictAllowlist
    case safeTargets
}
public enum InterfaceTextSize: String, Codable, CaseIterable, Sendable {
    case compact, standard, comfortable
}
public enum PalettePresentation: String, Codable, CaseIterable, Sendable {
    case cards, list
}
public enum ItemAction: String, Codable, Sendable { case copy, paste }
public struct Settings: Codable, Equatable, Sendable {
    public static let allowedRecentLimits = [200, 500, 1_000, 5_000]
    public static let maxRecentLimit = 5_000
    public static let allowedVaultLockTimeoutsMinutes = [0, 5, 15, 30]

    public var onboardingComplete = false
    public var pauseUntil: Date?
    public var paletteShortcutKeyCode: UInt32 = 9
    public var paletteShortcutModifiers: UInt32 = 2304
    public var nextShortcutKeyCode: UInt32 = 45
    public var nextShortcutModifiers: UInt32 = 2304
    public var captureEnabled = false
    // Optional preserves decoding of the initial v1 manifest; absent means not paused.
    public var capturePaused: Bool? = nil
    public var retention: Retention = .oneDay
    public var excludedBundleIdentifiers: Set<String> = []
    public var defaultAction: ItemAction = .copy
    public var directPasteEnabled = false
    public var launchAtLogin = false
    public var updateChecksEnabled = false
    public var recentLimit = 200
    public var captureByteLimit = 20 * 1024 * 1024
    public var storageByteLimit = 2 * 1024 * 1024 * 1024
    // Optional fields preserve decoding of existing v1 manifests without rewriting ciphertext.
    public var skippedCaptureKinds: Set<ClipKind>? = nil
    public var showFloatingQueueCard: Bool? = nil
    public var openPaletteAtPointer: Bool? = nil
    public var deduplicationMode: DeduplicationMode? = nil
    public var directPasteMode: DirectPasteMode? = nil
    public var directPasteAllowlist: Set<String>? = nil
    public var directPasteDenylist: Set<String>? = nil
    public var plainTextByDefault: Bool? = nil
    public var interfaceTextSize: InterfaceTextSize? = nil
    public var palettePresentation: PalettePresentation? = nil
    // Wave 2 (WNLM\x04 / schema v3) optional privacy & OCR preferences.
    public var automaticImageOCREnabled: Bool? = nil
    public var vaultLockEnabled: Bool? = nil
    public var vaultLockTimeoutMinutes: Int? = nil
    public var pauseCaptureWhileLocked: Bool? = nil
    /// Stored as string IDs so unknown future preset IDs round-trip harmlessly without `.corruptData`.
    public var enabledSecretIgnorePresets: [String]? = nil
    public var customIgnoreRules: [ContentIgnoreRule]? = nil
    // Wave 3 (WNLM\x05 / schema v4) optional Auto-Stack, Drop Shelf, and local Automation preferences.
    public var autoStackRules: [AutoStackRule]? = nil
    public var allowAutoStackInRAMOnly: Bool? = nil
    public var dropShelfEnabled: Bool? = nil
    /// Granular opt-in local macOS Automation (.sdef / AppleScript) consent gates — all OFF by default.
    public var automationControlEnabled: Bool? = nil
    public var automationWriteEnabled: Bool? = nil
    public var automationClipboardEnabled: Bool? = nil
    public var automationReadEnabled: Bool? = nil
    public var effectiveSkippedCaptureKinds: Set<ClipKind> { skippedCaptureKinds ?? [] }
    public var effectiveShowFloatingQueueCard: Bool { showFloatingQueueCard ?? true }
    public var effectiveOpenPaletteAtPointer: Bool { openPaletteAtPointer ?? false }
    public var effectiveDeduplicationMode: DeduplicationMode { deduplicationMode ?? .consecutive }
    public var effectiveDirectPasteMode: DirectPasteMode { directPasteMode ?? .strictAllowlist }
    public var effectiveDirectPasteAllowlist: Set<String> { directPasteAllowlist ?? [] }
    public var effectiveDirectPasteDenylist: Set<String> { directPasteDenylist ?? [] }
    public var effectivePlainTextByDefault: Bool { plainTextByDefault ?? false }
    public var effectiveInterfaceTextSize: InterfaceTextSize { interfaceTextSize ?? .standard }
    public var effectivePalettePresentation: PalettePresentation { palettePresentation ?? .cards }
    public var effectiveAutomaticImageOCREnabled: Bool { automaticImageOCREnabled ?? false }
    public var effectiveVaultLockEnabled: Bool { vaultLockEnabled ?? false }
    public var effectiveVaultLockTimeoutMinutes: Int {
        guard let raw = vaultLockTimeoutMinutes, Self.allowedVaultLockTimeoutsMinutes.contains(raw) else { return 15 }
        return raw
    }
    public var effectivePauseCaptureWhileLocked: Bool { pauseCaptureWhileLocked ?? false }
    public var effectiveEnabledSecretIgnorePresetIDs: [String] { enabledSecretIgnorePresets ?? [] }
    public var effectiveCustomIgnoreRules: [ContentIgnoreRule] { customIgnoreRules ?? [] }
    public var effectiveAutoStackRules: [AutoStackRule] { autoStackRules ?? [] }
    public var effectiveAllowAutoStackInRAMOnly: Bool { allowAutoStackInRAMOnly ?? false }
    public var effectiveDropShelfEnabled: Bool { dropShelfEnabled ?? true }
    public var effectiveAutomationControlEnabled: Bool { automationControlEnabled ?? false }
    public var effectiveAutomationWriteEnabled: Bool { automationWriteEnabled ?? false }
    public var effectiveAutomationClipboardEnabled: Bool { automationClipboardEnabled ?? false }
    public var effectiveAutomationReadEnabled: Bool { automationReadEnabled ?? false }
    public func secretIgnoreConfiguration(revision: UInt64 = 0) -> SecretIgnoreConfiguration {
        SecretIgnoreConfiguration(
            revision: revision,
            presetIDs: effectiveEnabledSecretIgnorePresetIDs,
            customRules: effectiveCustomIgnoreRules
        )
    }
    public var hasWave2Settings: Bool {
        automaticImageOCREnabled != nil
            || vaultLockEnabled != nil
            || vaultLockTimeoutMinutes != nil
            || pauseCaptureWhileLocked != nil
            || enabledSecretIgnorePresets != nil
            || customIgnoreRules != nil
    }
    public var hasWave3Settings: Bool {
        autoStackRules != nil
            || allowAutoStackInRAMOnly != nil
            || dropShelfEnabled != nil
            || automationControlEnabled != nil
            || automationWriteEnabled != nil
            || automationClipboardEnabled != nil
            || automationReadEnabled != nil
    }
    public init() {}
}
