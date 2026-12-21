import Foundation

/// Parsed structured search query supporting multi-word AND, quoted phrases,
/// exact `#tag` / dual `#HEX` queries, and typed operators while keeping unknown
/// colon-containing strings (such as URLs or timestamps) as literal text terms.
public struct SearchQuery: Equatable, Sendable {
    public enum HasFilter: Equatable, Sendable {
        case note, tag, title, pin, ocr
    }
    public enum StateFilter: Equatable, Sendable {
        case pinned, recent, saved
    }
    public struct TextTerm: Equatable, Sendable {
        public let value: String
        public let isQuoted: Bool
        public init(value: String, isQuoted: Bool) {
            self.value = value
            self.isQuoted = isQuoted
        }
    }
    public struct TagOrHexTerm: Equatable, Sendable {
        public let tag: String
        public let rawHex: String
        public init(tag: String, rawHex: String) {
            self.tag = tag
            self.rawHex = rawHex
        }
    }

    public let raw: String
    public var textTerms: [TextTerm] = []
    public var exactTags: [String] = []
    public var tagOrHexTerms: [TagOrHexTerm] = []
    public var appFilters: [String] = []
    public var kindFilters: [ClipKind] = []
    public var stackFilters: [String] = []
    public var hasFilters: [HasFilter] = []
    public var stateFilters: [StateFilter] = []
    public var beforeDates: [Date] = []
    public var afterDates: [Date] = []
    public var hasImpossibleFilter = false

    private static let recognizedOperators: Set<String> = [
        "app", "type", "tag", "stack", "has", "is", "before", "after"
    ]

    public var isEmpty: Bool {
        textTerms.isEmpty
            && exactTags.isEmpty
            && tagOrHexTerms.isEmpty
            && appFilters.isEmpty
            && kindFilters.isEmpty
            && stackFilters.isEmpty
            && hasFilters.isEmpty
            && stateFilters.isEmpty
            && beforeDates.isEmpty
            && afterDates.isEmpty
            && !hasImpossibleFilter
    }

    /// True only when matching requires text body inspection beyond structured metadata filters.
    public var needsFullPayloadText: Bool {
        !textTerms.isEmpty || !tagOrHexTerms.isEmpty
    }

    /// Literal terms eligible for visual highlighting in cards and rows (excludes operators).
    public var highlightTerms: [String] {
        var terms = textTerms.map(\.value)
        terms.append(contentsOf: tagOrHexTerms.map(\.rawHex))
        return terms.filter { !$0.isEmpty }
    }

    public static func parse(_ raw: String, calendar: Calendar = .current) -> SearchQuery {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var query = SearchQuery(raw: trimmed)
        guard !trimmed.isEmpty else { return query }

        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone

        let tokens = tokenize(trimmed)
        for token in tokens {
            if token.isQuoted {
                if !token.text.isEmpty {
                    query.textTerms.append(.init(value: token.text, isQuoted: true))
                }
                continue
            }

            if token.text.hasPrefix("#"), let exactTag = ClipboardAnnotationPolicy.exactTagQuery(from: token.text) {
                if ColorLiteral(hexLiteral: token.text) != nil {
                    query.tagOrHexTerms.append(.init(tag: exactTag, rawHex: token.text))
                } else {
                    query.exactTags.append(exactTag)
                }
                continue
            }

            if let colon = token.text.firstIndex(of: ":"), colon > token.text.startIndex {
                let prefix = String(token.text[..<colon]).lowercased()
                let value = String(token.text[token.text.index(after: colon)...])
                if !value.isEmpty {
                    switch prefix {
                    case "app":
                        query.appFilters.append(value)
                        continue
                    case "type":
                        if let kind = parseKind(value) {
                            query.kindFilters.append(kind)
                            continue
                        }
                    case "tag":
                        if let normalized = ClipboardAnnotationPolicy.normalizeTag(value) {
                            query.exactTags.append(normalized)
                        } else {
                            query.hasImpossibleFilter = true
                        }
                        continue
                    case "stack":
                        query.stackFilters.append(value)
                        continue
                    case "has":
                        if let has = parseHas(value) {
                            query.hasFilters.append(has)
                            continue
                        }
                    case "is":
                        if let state = parseState(value) {
                            query.stateFilters.append(state)
                            continue
                        }
                    case "before":
                        if let date = parseISODay(value, gregorian: gregorian) {
                            query.beforeDates.append(date)
                            continue
                        }
                    case "after":
                        if let date = parseISODay(value, gregorian: gregorian) {
                            query.afterDates.append(date)
                            continue
                        }
                    default:
                        break
                    }
                }
            }

            query.textTerms.append(.init(value: token.text, isQuoted: false))
        }

        return query
    }

    private struct RawToken {
        let text: String
        let isQuoted: Bool
    }

    private static func tokenize(_ input: String) -> [RawToken] {
        var tokens: [RawToken] = []
        var idx = input.startIndex
        let end = input.endIndex

        while idx < end {
            while idx < end && (input[idx].isWhitespace || input[idx].isNewline) {
                input.formIndex(after: &idx)
            }
            guard idx < end else { break }

            if input[idx] == "\"" {
                input.formIndex(after: &idx)
                var phrase = ""
                while idx < end && input[idx] != "\"" {
                    phrase.append(input[idx])
                    input.formIndex(after: &idx)
                }
                if idx < end && input[idx] == "\"" {
                    input.formIndex(after: &idx)
                }
                if !phrase.isEmpty {
                    tokens.append(.init(text: phrase, isQuoted: true))
                }
                continue
            }

            var current = ""
            while idx < end && !input[idx].isWhitespace && !input[idx].isNewline {
                let ch = input[idx]
                if ch == "\"" && current.hasSuffix(":") {
                    let prefix = String(current.dropLast()).lowercased()
                    if recognizedOperators.contains(prefix) {
                        // Support recognized operator:"quoted value", e.g. app:"Visual Studio Code".
                        input.formIndex(after: &idx)
                        while idx < end && input[idx] != "\"" {
                            current.append(input[idx])
                            input.formIndex(after: &idx)
                        }
                        if idx < end && input[idx] == "\"" {
                            input.formIndex(after: &idx)
                        }
                        break
                    }
                    // Unknown prefix like field:"alpha beta": keep literal quotes intact!
                    current.append(ch)
                    input.formIndex(after: &idx)
                    while idx < end && input[idx] != "\"" {
                        current.append(input[idx])
                        input.formIndex(after: &idx)
                    }
                    if idx < end && input[idx] == "\"" {
                        current.append(input[idx])
                        input.formIndex(after: &idx)
                    }
                    continue
                }
                current.append(ch)
                input.formIndex(after: &idx)
            }
            if !current.isEmpty {
                tokens.append(.init(text: current, isQuoted: false))
            }
        }
        return tokens
    }

    private static func parseKind(_ value: String) -> ClipKind? {
        switch value.lowercased() {
        case "text", "txt", "plain": return .text
        case "rich", "richtext", "rtf": return .richText
        case "url", "link", "links": return .url
        case "image", "img", "photo", "png", "jpeg", "jpg", "tiff": return .image
        case "file", "files": return .files
        default: return nil
        }
    }

    private static func parseHas(_ value: String) -> HasFilter? {
        switch value.lowercased() {
        case "note", "notes": return .note
        case "tag", "tags": return .tag
        case "title": return .title
        case "pin", "pinned": return .pin
        case "ocr", "imagetext": return .ocr
        default: return nil
        }
    }

    private static func parseState(_ value: String) -> StateFilter? {
        switch value.lowercased() {
        case "pin", "pinned": return .pinned
        case "recent", "history": return .recent
        case "saved": return .saved
        default: return nil
        }
    }

    /// Strictly parses `YYYY-MM-DD` in a Gregorian calendar using the supplied timezone,
    /// rejecting invalid calendar dates such as `2026-02-30` without wraparound.
    private static func parseISODay(_ value: String, gregorian: Calendar) -> Date? {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1970...2200).contains(year), (1...12).contains(month), (1...31).contains(day) else {
            return nil
        }
        var comps = DateComponents()
        comps.calendar = gregorian
        comps.timeZone = gregorian.timeZone
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = 0
        comps.minute = 0
        comps.second = 0
        guard let date = gregorian.date(from: comps) else { return nil }
        let check = gregorian.dateComponents([.year, .month, .day], from: date)
        guard check.year == year, check.month == month, check.day == day else { return nil }
        return date
    }
}

/// Pure, deterministic Search v2 engine with structured operators, diacritic-insensitive
/// multi-word AND matching, tiered relevance ranking (recency dominant inside each tier),
/// bounded multi-start short-field fuzzy fallback, and Unicode-safe highlight ranges computed
/// directly on original strings.
public enum SearchEngine {
    public struct RankedMatch: Equatable, Sendable {
        public let item: ClipboardItem
        public let minTier: Int
        public let totalTier: Int
        public let matchedInOCR: Bool
        public let originalOffset: Int
        public init(item: ClipboardItem, minTier: Int, totalTier: Int, matchedInOCR: Bool = false, originalOffset: Int = 0) {
            self.item = item
            self.minTier = minTier
            self.totalTier = totalTier
            self.matchedInOCR = matchedInOCR
            self.originalOffset = originalOffset
        }
    }

    /// Pre-compiled query reused across incremental background hydration and streaming scans.
    public struct PreparedQuery: Sendable {
        public let parsed: SearchQuery
        fileprivate let compiledTextTerms: [CompiledTerm]
        fileprivate let compiledTagOrHex: [CompiledTagOrHex]
        fileprivate let compiledApps: [CompiledNeedle]
        fileprivate let compiledStacks: [CompiledNeedle]
    }

    public static func prepare(parsed: SearchQuery) -> PreparedQuery {
        PreparedQuery(
            parsed: parsed,
            compiledTextTerms: parsed.textTerms.map(CompiledTerm.init),
            compiledTagOrHex: parsed.tagOrHexTerms.map(CompiledTagOrHex.init),
            compiledApps: parsed.appFilters.map(CompiledNeedle.init),
            compiledStacks: parsed.stackFilters.map(CompiledNeedle.init)
        )
    }

    public static func prepare(query rawQuery: String, calendar: Calendar = .current) -> PreparedQuery {
        prepare(parsed: SearchQuery.parse(rawQuery, calendar: calendar))
    }

    public static func stackNamesByItemID(from stacks: [SavedStack]) -> [UUID: [String]] {
        var map: [UUID: [String]] = [:]
        for stack in stacks {
            for membership in stack.memberships {
                map[membership.itemID, default: []].append(stack.name)
            }
        }
        return map
    }

    public static func search(
        query rawQuery: String,
        items: [ClipboardItem],
        stacks: [SavedStack],
        fullTextByID: [UUID: String] = [:],
        ocrTextByID: [UUID: String] = [:],
        lastUserCopyID: UUID? = nil,
        calendar: Calendar = .current
    ) -> [ClipboardItem] {
        let parsed = SearchQuery.parse(rawQuery, calendar: calendar)
        let stackMap = stackNamesByItemID(from: stacks)
        var savedIDs = Set<UUID>()
        for item in items where item.isPinned { savedIDs.insert(item.id) }
        for stack in stacks {
            for membership in stack.memberships { savedIDs.insert(membership.itemID) }
        }
        return search(
            parsed: parsed,
            items: items,
            stackNamesByItemID: stackMap,
            savedIDs: savedIDs,
            fullTextByID: fullTextByID,
            ocrTextByID: ocrTextByID,
            lastUserCopyID: lastUserCopyID
        )
    }

    public static func search(
        parsed: SearchQuery,
        items: [ClipboardItem],
        stackNamesByItemID: [UUID: [String]],
        savedIDs: Set<UUID>,
        fullTextByID: [UUID: String] = [:],
        ocrTextByID: [UUID: String] = [:],
        lastUserCopyID: UUID? = nil,
        originalOffsetsByID: [UUID: Int]? = nil
    ) -> [ClipboardItem] {
        if parsed.isEmpty {
            return items.enumerated()
                .filter(\.element.isRecent)
                .map { (offset: originalOffsetsByID?[$0.element.id] ?? $0.offset, element: $0.element) }
                .sorted { LibraryState.isMoreRecent($0, than: $1, lastUserCopyID: lastUserCopyID) }
                .map(\.element)
        }
        let prepared = prepare(parsed: parsed)
        let matches = rank(
            prepared: prepared,
            items: items,
            stackNamesByItemID: stackNamesByItemID,
            savedIDs: savedIDs,
            fullTextByID: fullTextByID,
            ocrTextByID: ocrTextByID,
            originalOffsetsByID: originalOffsetsByID
        )
        return sortRanked(matches, lastUserCopyID: lastUserCopyID)
    }

    public static func searchDetailed(
        parsed: SearchQuery,
        items: [ClipboardItem],
        stackNamesByItemID: [UUID: [String]],
        savedIDs: Set<UUID>,
        fullTextByID: [UUID: String] = [:],
        ocrTextByID: [UUID: String] = [:],
        lastUserCopyID: UUID? = nil,
        originalOffsetsByID: [UUID: Int]? = nil
    ) -> [RankedMatch] {
        if parsed.isEmpty {
            return items.enumerated()
                .filter(\.element.isRecent)
                .map { (offset: originalOffsetsByID?[$0.element.id] ?? $0.offset, element: $0.element) }
                .sorted { LibraryState.isMoreRecent($0, than: $1, lastUserCopyID: lastUserCopyID) }
                .map { RankedMatch(item: $0.element, minTier: 6, totalTier: 6, matchedInOCR: false, originalOffset: $0.offset) }
        }
        let prepared = prepare(parsed: parsed)
        let matches = rank(
            prepared: prepared,
            items: items,
            stackNamesByItemID: stackNamesByItemID,
            savedIDs: savedIDs,
            fullTextByID: fullTextByID,
            ocrTextByID: ocrTextByID,
            originalOffsetsByID: originalOffsetsByID
        )
        return sortRankedDetailed(matches, lastUserCopyID: lastUserCopyID)
    }

    public static func rank(
        prepared: PreparedQuery,
        items: [ClipboardItem],
        stackNamesByItemID: [UUID: [String]],
        savedIDs: Set<UUID>,
        fullTextByID: [UUID: String] = [:],
        ocrTextByID: [UUID: String] = [:],
        originalOffsetsByID: [UUID: Int]? = nil
    ) -> [RankedMatch] {
        guard !prepared.parsed.hasImpossibleFilter else { return [] }
        var ranked: [RankedMatch] = []
        ranked.reserveCapacity(min(items.count, 128))
        for (offset, item) in items.enumerated() {
            let effectiveOffset = originalOffsetsByID?[item.id] ?? offset
            if let match = rankItem(
                item,
                prepared: prepared,
                itemStacks: stackNamesByItemID[item.id] ?? [],
                savedIDs: savedIDs,
                hydratedText: fullTextByID[item.id],
                ocrText: ocrTextByID[item.id] ?? item.ocrText,
                originalOffset: effectiveOffset
            ) {
                ranked.append(match)
            }
        }
        return ranked
    }

    /// Evaluates one item against a compiled query and optional hydrated payload / OCR text.
    /// Shared by batch search, incremental off-main hydration, and streaming repository search.
    public static func rankItem(
        _ item: ClipboardItem,
        prepared: PreparedQuery,
        itemStacks: [String],
        savedIDs: Set<UUID>,
        hydratedText: String?,
        ocrText: String? = nil,
        originalOffset: Int = 0
    ) -> RankedMatch? {
        guard !prepared.parsed.hasImpossibleFilter else { return nil }
        let effectiveOCR = ocrText ?? item.ocrText
        guard matchesFilters(
            item: item,
            query: prepared.parsed,
            compiledApps: prepared.compiledApps,
            compiledStacks: prepared.compiledStacks,
            itemStacks: itemStacks,
            savedIDs: savedIDs,
            ocrText: effectiveOCR
        ) else {
            return nil
        }

        if prepared.compiledTextTerms.isEmpty && prepared.compiledTagOrHex.isEmpty {
            return RankedMatch(item: item, minTier: 6, totalTier: 6, matchedInOCR: false, originalOffset: originalOffset)
        }

        let firstLine = prepared.compiledTextTerms.isEmpty ? "" : firstLineExcerpt(item.textPreview)
        var minTier = Int.max
        var totalTier = 0
        var matchedInOCR = false

        for entry in prepared.compiledTagOrHex {
            if item.effectiveTags.contains(entry.term.tag) {
                minTier = min(minTier, 6)
                totalTier += 6
            } else if containsFast(item.searchText, entry.needle)
                        || (hydratedText.map { containsFast($0, entry.needle) } ?? false)
                        || (item.textPreview != item.searchText && containsFast(item.textPreview, entry.needle)) {
                minTier = min(minTier, 5)
                totalTier += 5
            } else if let effectiveOCR, !effectiveOCR.isEmpty, containsFast(effectiveOCR, entry.needle) {
                minTier = min(minTier, 5)
                totalTier += 5
                matchedInOCR = true
            } else {
                return nil
            }
        }

        for compiled in prepared.compiledTextTerms {
            let result = bestTier(
                for: compiled,
                item: item,
                firstLine: firstLine,
                itemStacks: itemStacks,
                hydratedText: hydratedText,
                ocrText: effectiveOCR
            )
            guard result.tier > 0 else { return nil }
            minTier = min(minTier, result.tier)
            totalTier += result.tier
            if result.viaOCR { matchedInOCR = true }
        }

        return RankedMatch(item: item, minTier: minTier, totalTier: totalTier, matchedInOCR: matchedInOCR, originalOffset: originalOffset)
    }

    /// Canonical comparator preserving full `RankedMatch` provenance (including `matchedInOCR`).
    public static func sortRankedDetailed(_ matches: [RankedMatch], lastUserCopyID: UUID? = nil) -> [RankedMatch] {
        matches.sorted { lhs, rhs in
            if lhs.minTier != rhs.minTier { return lhs.minTier > rhs.minTier }
            if lhs.totalTier != rhs.totalTier { return lhs.totalTier > rhs.totalTier }
            return LibraryState.isMoreRecent(
                (offset: lhs.originalOffset, element: lhs.item),
                than: (offset: rhs.originalOffset, element: rhs.item),
                lastUserCopyID: lastUserCopyID
            )
        }
    }

    /// Canonical comparator shared by all search surfaces and streaming/transient merges.
    public static func sortRanked(_ matches: [RankedMatch], lastUserCopyID: UUID? = nil) -> [ClipboardItem] {
        sortRankedDetailed(matches, lastUserCopyID: lastUserCopyID).map(\.item)
    }

    fileprivate struct CompiledNeedle: Sendable {
        let raw: String
        let asciiLower: [UInt8]?
        init(_ raw: String) {
            self.raw = raw
            var lower: [UInt8] = []
            lower.reserveCapacity(raw.utf8.count)
            var isASCII = true
            for b in raw.utf8 {
                if b >= 0x80 { isASCII = false; break }
                lower.append((b >= 65 && b <= 90) ? (b + 32) : b)
            }
            self.asciiLower = isASCII ? lower : nil
        }
    }

    fileprivate struct CompiledTagOrHex: Sendable {
        let term: SearchQuery.TagOrHexTerm
        let needle: CompiledNeedle
        init(term: SearchQuery.TagOrHexTerm) {
            self.term = term
            self.needle = CompiledNeedle(term.rawHex)
        }
    }

    fileprivate struct CompiledTerm: Sendable {
        let term: SearchQuery.TextTerm
        let needle: CompiledNeedle
        let canFuzzy: Bool
        let foldedChars: [Character]?
        init(_ term: SearchQuery.TextTerm) {
            self.term = term
            self.needle = CompiledNeedle(term.value)
            let scalarCount = term.value.unicodeScalars.count
            self.canFuzzy = !term.isQuoted && (3...32).contains(scalarCount)
            if self.canFuzzy && self.needle.asciiLower == nil {
                self.foldedChars = Array(term.value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current))
            } else {
                self.foldedChars = nil
            }
        }
    }

    private static func matchesFilters(
        item: ClipboardItem,
        query: SearchQuery,
        compiledApps: [CompiledNeedle],
        compiledStacks: [CompiledNeedle],
        itemStacks: [String],
        savedIDs: Set<UUID>,
        ocrText: String?
    ) -> Bool {
        for tag in query.exactTags {
            guard item.effectiveTags.contains(tag) else { return false }
        }
        if !query.kindFilters.isEmpty {
            guard query.kindFilters.contains(item.kind) else { return false }
        }
        for app in compiledApps {
            let nameMatch = item.source.name.map { containsFast($0, app) } ?? false
            let idMatch = item.source.bundleIdentifier.map { containsFast($0, app) } ?? false
            guard nameMatch || idMatch else { return false }
        }
        for stackQuery in compiledStacks {
            guard itemStacks.contains(where: { containsFast($0, stackQuery) }) else { return false }
        }
        for has in query.hasFilters {
            switch has {
            case .note:
                guard let note = item.note, !note.isEmpty else { return false }
            case .tag:
                guard !item.effectiveTags.isEmpty else { return false }
            case .title:
                guard let title = item.title, !title.isEmpty else { return false }
            case .pin:
                guard item.isPinned else { return false }
            case .ocr:
                guard let ocrText, !ocrText.isEmpty else { return false }
            }
        }
        for state in query.stateFilters {
            switch state {
            case .pinned:
                guard item.isPinned else { return false }
            case .recent:
                guard item.isRecent else { return false }
            case .saved:
                guard savedIDs.contains(item.id) else { return false }
            }
        }
        for before in query.beforeDates {
            guard item.copiedAt < before else { return false }
        }
        for after in query.afterDates {
            guard item.copiedAt >= after else { return false }
        }
        return true
    }

    /// Computes the highest match tier (0 = no match, 6 = highest) for a single text term.
    /// Tiers keep recency strictly dominant within equivalent match qualities.
    private static func bestTier(
        for compiled: CompiledTerm,
        item: ClipboardItem,
        firstLine: String,
        itemStacks: [String],
        hydratedText: String?,
        ocrText: String?
    ) -> (tier: Int, viaOCR: Bool) {
        let needle = compiled.needle

        // Tier 6: exact/prefix match on custom title or exact tag match.
        if let title = item.title, !title.isEmpty {
            if hasPrefixFast(title, needle) { return (6, false) }
        }
        if let tags = item.tags, tags.contains(where: { equalsFast($0, needle) }) {
            return (6, false)
        }

        // Tier 5: substring match on title, tags, or stack names.
        if let title = item.title, !title.isEmpty, containsFast(title, needle) {
            return (5, false)
        }
        if let tags = item.tags, tags.contains(where: { containsFast($0, needle) }) {
            return (5, false)
        }
        if !itemStacks.isEmpty, itemStacks.contains(where: { containsFast($0, needle) }) {
            return (5, false)
        }

        // Tier 4: prefix match on first line of preview or note.
        if !firstLine.isEmpty && hasPrefixFast(firstLine, needle) {
            return (4, false)
        }
        if let note = item.note, !note.isEmpty, hasPrefixFast(note, needle) {
            return (4, false)
        }

        // Tier 3: substring match on preview, note, or source app name.
        if containsFast(item.textPreview, needle) {
            return (3, false)
        }
        if let note = item.note, !note.isEmpty, containsFast(note, needle) {
            return (3, false)
        }
        if let sourceName = item.source.name, !sourceName.isEmpty, containsFast(sourceName, needle) {
            return (3, false)
        }

        // Tier 2: substring match on inline searchText, hydrated full payload text, or recognized OCR text.
        if item.searchText != item.textPreview, containsFast(item.searchText, needle) {
            return (2, false)
        }
        if let hydratedText, containsFast(hydratedText, needle) {
            return (2, false)
        }
        if let ocrText, !ocrText.isEmpty, containsFast(ocrText, needle) {
            return (2, true)
        }

        // Tier 1: bounded multi-start fuzzy subsequence fallback strictly restricted to short fields.
        if compiled.canFuzzy {
            if let title = item.title, !title.isEmpty, matchesBoundedFuzzyFast(compiled: compiled, candidate: title) {
                return (1, false)
            }
            if !firstLine.isEmpty, matchesBoundedFuzzyFast(compiled: compiled, candidate: firstLine) {
                return (1, false)
            }
            if let sourceName = item.source.name, !sourceName.isEmpty, matchesBoundedFuzzyFast(compiled: compiled, candidate: sourceName) {
                return (1, false)
            }
            if let tags = item.tags, tags.contains(where: { matchesBoundedFuzzyFast(compiled: compiled, candidate: $0) }) {
                return (1, false)
            }
            if !itemStacks.isEmpty, itemStacks.contains(where: { matchesBoundedFuzzyFast(compiled: compiled, candidate: $0) }) {
                return (1, false)
            }
        }

        return (0, false)
    }

    private static func firstLineExcerpt(_ preview: String) -> String {
        guard !preview.isEmpty else { return "" }
        let utf8 = preview.utf8
        var start = utf8.startIndex
        let end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                utf8.formIndex(after: &start)
            } else {
                break
            }
        }
        guard start < end else { return "" }
        var idx = start
        var bytes = 0
        while idx < end && bytes < 160 {
            let b = utf8[idx]
            if b == 0x0A || b == 0x0D { break }
            utf8.formIndex(after: &idx)
            bytes += 1
        }
        while idx < end && (utf8[idx] & 0xC0) == 0x80 {
            utf8.formIndex(before: &idx)
        }
        if start == utf8.startIndex && idx == end { return preview }
        return String(decoding: utf8[start..<idx], as: UTF8.self)
    }

    @inline(__always) private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 65 && b <= 90) ? (b + 32) : b
    }

    /// Decodes the UTF-8 scalar at `index` (where `buf[index] >= 0x80`) and checks whether
    /// Foundation's `.caseInsensitive` / `.diacriticInsensitive` could ignore or fold it to ASCII.
    /// Catches every grapheme-extending scalar (combining marks, skin-tone modifiers, variation
    /// selectors), format characters (ZWNJ/ZWJ/soft hyphen), Latin/extended letters, Kelvin/Angstrom,
    /// ligatures, and fullwidth forms — while keeping safe punctuation (`—`, `’`, `•`, `…`) and
    /// ordinary emoji (`🚀`) on the zero-allocation fast path.
    @inline(__always) private static func nonASCIIScalarMayAffectASCIIMatch(_ buf: UnsafeBufferPointer<UInt8>, at index: Int) -> Bool {
        let b0 = buf[index]
        guard (b0 & 0xC0) != 0x80 else { return false } // continuation byte already inspected at lead byte
        let scalarValue: UInt32
        if b0 < 0xE0, index + 1 < buf.count {
            scalarValue = (UInt32(b0 & 0x1F) << 6) | UInt32(buf[index + 1] & 0x3F)
        } else if b0 < 0xF0, index + 2 < buf.count {
            scalarValue = (UInt32(b0 & 0x0F) << 12) | (UInt32(buf[index + 1] & 0x3F) << 6) | UInt32(buf[index + 2] & 0x3F)
        } else if index + 3 < buf.count {
            scalarValue = (UInt32(b0 & 0x07) << 18) | (UInt32(buf[index + 1] & 0x3F) << 12) | (UInt32(buf[index + 2] & 0x3F) << 6) | UInt32(buf[index + 3] & 0x3F)
        } else {
            return true
        }
        guard let scalar = Unicode.Scalar(scalarValue) else { return true }
        // Fast accept for common safe punctuation: en/em dash, smart quotes, bullet, ellipsis.
        if (0x2010...0x2027).contains(scalarValue) { return false }
        if scalar.properties.isGraphemeExtend || scalar.properties.generalCategory == .format {
            return true
        }
        if (0x0080...0x03FF).contains(scalarValue)
            || (0x1E00...0x1FFF).contains(scalarValue)
            || (0x2100...0x214F).contains(scalarValue)
            || (0xFB00...0xFFFF).contains(scalarValue) {
            return true
        }
        return false
    }

    private static func containsFast(_ haystack: String, _ needle: CompiledNeedle) -> Bool {
        guard !needle.raw.isEmpty, !haystack.isEmpty else { return false }
        if let nBytes = needle.asciiLower {
            let nCount = nBytes.count
            var needsUnicodeFallback = false
            let matchedASCII: Bool? = haystack.utf8.withContiguousStorageIfAvailable { buf -> Bool in
                let count = buf.count
                let first = nBytes[0]
                let limit = count - nCount
                var i = 0
                while i < count {
                    let b = buf[i]
                    if b >= 0x80 && !needsUnicodeFallback && nonASCIIScalarMayAffectASCIIMatch(buf, at: i) {
                        needsUnicodeFallback = true
                    }
                    if i <= limit && asciiLower(b) == first {
                        var j = 1
                        while j < nCount && asciiLower(buf[i + j]) == nBytes[j] { j += 1 }
                        if j == nCount { return true }
                    }
                    i += 1
                }
                return false
            }
            if let result = matchedASCII, result || !needsUnicodeFallback { return result }
        }
        return haystack.range(of: needle.raw, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    private static func hasPrefixFast(_ haystack: String, _ needle: CompiledNeedle) -> Bool {
        guard !needle.raw.isEmpty, !haystack.isEmpty else { return false }
        if let nBytes = needle.asciiLower {
            let nCount = nBytes.count
            var needsUnicodeFallback = false
            let matchedASCII: Bool? = haystack.utf8.withContiguousStorageIfAvailable { buf -> Bool in
                if buf.count >= nCount {
                    var exact = true
                    for j in 0..<nCount {
                        if asciiLower(buf[j]) != nBytes[j] { exact = false; break }
                    }
                    if exact { return true }
                }
                let inspect = min(buf.count, nCount * 4 + 16)
                for i in 0..<inspect {
                    if buf[i] >= 0x80 && nonASCIIScalarMayAffectASCIIMatch(buf, at: i) {
                        needsUnicodeFallback = true
                        return false
                    }
                }
                return false
            }
            if let result = matchedASCII, result || !needsUnicodeFallback { return result }
        }
        return haystack.range(of: needle.raw, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil
    }

    private static func equalsFast(_ lhs: String, _ needle: CompiledNeedle) -> Bool {
        if let nBytes = needle.asciiLower {
            var needsUnicodeFallback = false
            let matchedASCII: Bool? = lhs.utf8.withContiguousStorageIfAvailable { buf -> Bool in
                if buf.count == nBytes.count {
                    var exact = true
                    for j in 0..<nBytes.count {
                        if asciiLower(buf[j]) != nBytes[j] { exact = false; break }
                    }
                    if exact { return true }
                }
                for i in 0..<buf.count {
                    if buf[i] >= 0x80 && nonASCIIScalarMayAffectASCIIMatch(buf, at: i) {
                        needsUnicodeFallback = true
                        return false
                    }
                }
                return false
            }
            if let result = matchedASCII, result || !needsUnicodeFallback { return result }
        }
        return lhs.compare(needle.raw, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }

    @inline(__always) private static func isASCIIAlphaNum(_ b: UInt8) -> Bool {
        (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
    }

    private static func matchesBoundedFuzzyFast(compiled: CompiledTerm, candidate: String) -> Bool {
        if let qBytes = compiled.needle.asciiLower {
            let qCount = qBytes.count
            guard (3...32).contains(qCount) else { return false }
            var needsUnicodeFallback = false
            let fastResult: Bool? = candidate.utf8.withContiguousStorageIfAvailable { buf -> Bool in
                // Bound to 120 Unicode scalars (matching matchesBoundedFuzzyUnicode) and track scalar positions.
                var scalarOffsets: [Int] = []
                scalarOffsets.reserveCapacity(min(buf.count, 120))
                var i = 0
                while i < buf.count && scalarOffsets.count < 120 {
                    let b = buf[i]
                    if b >= 0x80 {
                        if !needsUnicodeFallback && nonASCIIScalarMayAffectASCIIMatch(buf, at: i) {
                            needsUnicodeFallback = true
                        }
                        if (b & 0xC0) != 0x80 {
                            scalarOffsets.append(i)
                        }
                    } else {
                        scalarOffsets.append(i)
                    }
                    i += 1
                }
                let scalarCount = scalarOffsets.count
                guard scalarCount >= qCount else { return false }

                let maxSpan = max(qCount * 3, qCount + 8)
                let minScore = max(2, qCount / 2)
                var attempts = 0
                let firstByte = qBytes[0]
                for startScalar in 0...(scalarCount - qCount) {
                    let startByte = buf[scalarOffsets[startScalar]]
                    guard startByte < 0x80 && asciiLower(startByte) == firstByte else { continue }
                    attempts += 1
                    if attempts > 8 { break }

                    var qIdx = 0
                    var firstMatch = -1
                    var lastMatch = -1
                    var consecutiveOrBoundary = 0
                    var prevMatchScalar = -2
                    let endScalar = min(scalarCount, startScalar + maxSpan)
                    for sIdx in startScalar..<endScalar {
                        let byteOff = scalarOffsets[sIdx]
                        let b = buf[byteOff]
                        if b < 0x80 && asciiLower(b) == qBytes[qIdx] {
                            if firstMatch == -1 { firstMatch = sIdx }
                            lastMatch = sIdx
                            let isBoundary = sIdx == 0 || (byteOff > 0 && !isASCIIAlphaNum(buf[byteOff - 1]))
                            if sIdx == prevMatchScalar + 1 || isBoundary {
                                consecutiveOrBoundary += 1
                            }
                            prevMatchScalar = sIdx
                            qIdx += 1
                            if qIdx == qCount { break }
                        }
                    }
                    if qIdx == qCount, firstMatch >= 0, lastMatch >= firstMatch {
                        let span = lastMatch - firstMatch + 1
                        if span <= maxSpan && consecutiveOrBoundary >= minScore {
                            return true
                        }
                    }
                }
                return false
            }
            if let result = fastResult, result || !needsUnicodeFallback { return result }
        }
        let foldedQuery = compiled.foldedChars ?? Array(compiled.term.value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current))
        return matchesBoundedFuzzyUnicode(foldedQuery: foldedQuery, candidate: candidate)
    }

    /// Bounded multi-start fuzzy subsequence match for short fields only.
    /// Folded characters are used strictly for boolean matching — never for string slicing.
    static func matchesBoundedFuzzy(query: String, candidate: String) -> Bool {
        let foldedQuery = Array(query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current))
        return matchesBoundedFuzzyUnicode(foldedQuery: foldedQuery, candidate: candidate)
    }

    private static func matchesBoundedFuzzyUnicode(foldedQuery: [Character], candidate: String) -> Bool {
        let qCount = foldedQuery.count
        guard (3...32).contains(qCount) else { return false }
        let boundedCandidate = candidate.count > 120 ? String(candidate.prefix(120)) : candidate
        let foldedCandidate = Array(boundedCandidate.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current))
        let cCount = foldedCandidate.count
        guard cCount >= qCount else { return false }

        let maxSpan = max(qCount * 3, qCount + 8)
        let minScore = max(2, qCount / 2)
        var attempts = 0
        for startIdx in 0...(cCount - qCount) {
            guard foldedCandidate[startIdx] == foldedQuery[0] else { continue }
            attempts += 1
            if attempts > 8 { break }

            var qIdx = 0
            var firstMatch = -1
            var lastMatch = -1
            var consecutiveOrBoundary = 0
            var prevMatchIndex = -2
            let endIdx = min(cCount, startIdx + maxSpan)
            for cIdx in startIdx..<endIdx {
                if foldedCandidate[cIdx] == foldedQuery[qIdx] {
                    if firstMatch == -1 { firstMatch = cIdx }
                    lastMatch = cIdx
                    let isBoundary = cIdx == 0 || (!foldedCandidate[cIdx - 1].isLetter && !foldedCandidate[cIdx - 1].isNumber)
                    if cIdx == prevMatchIndex + 1 || isBoundary {
                        consecutiveOrBoundary += 1
                    }
                    prevMatchIndex = cIdx
                    qIdx += 1
                    if qIdx == qCount { break }
                }
            }
            if qIdx == qCount, firstMatch >= 0, lastMatch >= firstMatch {
                let span = lastMatch - firstMatch + 1
                if span <= maxSpan && consecutiveOrBoundary >= minScore {
                    return true
                }
            }
        }
        return false
    }

    /// Computes non-overlapping highlight ranges directly on `text` using case- and
    /// diacritic-insensitive search (never mapping indices across folded string copies,
    /// avoiding Unicode length-expansion crashes such as `ß`/`İ`).
    public static func highlightRanges(
        in text: String,
        terms: [String],
        maxRanges: Int = 64
    ) -> [Range<String.Index>] {
        guard !text.isEmpty, !terms.isEmpty, maxRanges > 0 else { return [] }
        var collected: [Range<String.Index>] = []

        for term in terms where !term.isEmpty {
            var cursor = text.startIndex
            while cursor < text.endIndex, collected.count < maxRanges {
                guard let range = text.range(
                    of: term,
                    options: [.caseInsensitive, .diacriticInsensitive],
                    range: cursor..<text.endIndex
                ) else { break }
                if !range.isEmpty {
                    collected.append(range)
                    cursor = range.upperBound
                } else {
                    text.formIndex(after: &cursor)
                }
            }
            if collected.count >= maxRanges { break }
        }

        guard collected.count > 1 else { return collected }
        collected.sort {
            if $0.lowerBound != $1.lowerBound { return $0.lowerBound < $1.lowerBound }
            return $0.upperBound < $1.upperBound
        }
        var merged: [Range<String.Index>] = []
        merged.reserveCapacity(collected.count)
        for range in collected {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}
