import Foundation

/// A user-defined deterministic capture-only rule that automatically routes newly captured clips
/// into an existing Saved Stack and optionally attaches up to 4 normalized auto-tags.
public struct AutoStackRule: Identifiable, Codable, Equatable, Sendable {
    public static let maxRules = 32
    public static let maxNameUTF8Bytes = 80
    public static let maxPatternUTF8Bytes = 256
    public static let maxAutoTags = 4

    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    public var sourceBundleID: String?
    public var kind: ClipKind?
    public var urlHostSuffix: String?
    public var textContains: String?
    public var targetStackID: UUID
    public var autoTags: [String]

    public init(
        id: UUID = UUID(),
        name: String,
        isEnabled: Bool = true,
        sourceBundleID: String? = nil,
        kind: ClipKind? = nil,
        urlHostSuffix: String? = nil,
        textContains: String? = nil,
        targetStackID: UUID,
        autoTags: [String] = []
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.sourceBundleID = sourceBundleID
        self.kind = kind
        self.urlHostSuffix = urlHostSuffix
        self.textContains = textContains
        self.targetStackID = targetStackID
        self.autoTags = autoTags
    }

    /// True if the rule defines at least one positive matcher criterion so an empty rule
    /// can never accidentally route every clipboard copy.
    public var hasCriteria: Bool {
        let hasBundle = !(sourceBundleID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasHost = !(urlHostSuffix?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasText = !(textContains?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return hasBundle || kind != nil || hasHost || hasText
    }

    /// Strict stored validation used by encoder/decoder invariants and load-time sanitization.
    public var isValidStored: Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, trimmedName.utf8.count <= Self.maxNameUTF8Bytes else { return false }
        guard hasCriteria else { return false }
        if let bundle = sourceBundleID {
            let trimmed = bundle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.utf8.count <= Self.maxPatternUTF8Bytes else { return false }
        }
        if let host = urlHostSuffix {
            guard AutoStackPolicy.normalizeHostSuffix(host) != nil else { return false }
        }
        if let contains = textContains {
            let trimmed = contains.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.utf8.count <= Self.maxPatternUTF8Bytes else { return false }
        }
        guard autoTags.count <= Self.maxAutoTags else { return false }
        if !autoTags.isEmpty {
            guard ClipboardAnnotationPolicy.isValidStoredTags(autoTags) else { return false }
        }
        return true
    }

    /// Returns a normalized rule suitable for saving, or `nil` if invalid.
    public func normalized() -> AutoStackRule? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, trimmedName.utf8.count <= Self.maxNameUTF8Bytes else { return nil }
        let normBundle: String?
        if let rawBundle = sourceBundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawBundle.isEmpty {
            guard rawBundle.utf8.count <= Self.maxPatternUTF8Bytes else { return nil }
            normBundle = rawBundle
        } else {
            normBundle = nil
        }
        let normHost: String?
        if let rawHost = urlHostSuffix?.trimmingCharacters(in: .whitespacesAndNewlines), !rawHost.isEmpty {
            guard let normalizedHost = AutoStackPolicy.normalizeHostSuffix(rawHost) else { return nil }
            normHost = normalizedHost
        } else {
            normHost = nil
        }
        let normContains: String?
        if let rawText = textContains?.trimmingCharacters(in: .whitespacesAndNewlines), !rawText.isEmpty {
            guard rawText.utf8.count <= Self.maxPatternUTF8Bytes else { return nil }
            normContains = rawText
        } else {
            normContains = nil
        }
        guard normBundle != nil || kind != nil || normHost != nil || normContains != nil else { return nil }
        let normalizedTags: [String]
        if autoTags.isEmpty {
            normalizedTags = []
        } else {
            guard let parsed = try? ClipboardAnnotationPolicy.normalizeTags(autoTags),
                  parsed.count <= Self.maxAutoTags else { return nil }
            normalizedTags = parsed
        }
        return AutoStackRule(
            id: id,
            name: trimmedName,
            isEnabled: isEnabled,
            sourceBundleID: normBundle,
            kind: kind,
            urlHostSuffix: normHost,
            textContains: normContains,
            targetStackID: targetStackID,
            autoTags: normalizedTags
        )
    }
}

public struct AutoStackMatch: Equatable, Sendable {
    public let matchedRuleIDs: [UUID]
    public let targetStackID: UUID
    public let autoTags: [String]

    public init(matchedRuleIDs: [UUID], targetStackID: UUID, autoTags: [String]) {
        self.matchedRuleIDs = matchedRuleIDs
        self.targetStackID = targetStackID
        self.autoTags = autoTags
    }
}

/// Pure, deterministic capture-only Smart Auto-Stack evaluator.
///
/// Rules run in user order:
/// - First matching enabled rule whose `targetStackID` exists in `liveStackIDs` chooses `targetStackID`.
/// - Up to `AutoStackRule.maxAutoTags` (4) unique normalized tags are unioned across matching rules.
/// - URL host matching uses `URLComponents(string:)?.host` with strict dot-boundary suffix checks
///   (`github.com` matches `github.com` and `gist.github.com`, never `notgithub.com`).
public enum AutoStackPolicy {
    public static func normalizeHostSuffix(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        // If user pasted a full URL (e.g. "https://docs.github.com/en"), extract just the host.
        if trimmed.contains("://"), let host = URLComponents(string: trimmed)?.host?.lowercased(), !host.isEmpty {
            trimmed = host
        } else if let slash = trimmed.firstIndex(of: "/") {
            trimmed = String(trimmed[..<slash])
        }
        // Single-pass O(N) dot trim using substring bounds (avoids quadratic repeated removeFirst).
        let start = trimmed.firstIndex(where: { $0 != "." }) ?? trimmed.endIndex
        let withoutLeading = trimmed[start...]
        var end = withoutLeading.endIndex
        while end > withoutLeading.startIndex {
            let prev = withoutLeading.index(before: end)
            if withoutLeading[prev] != "." { break }
            end = prev
        }
        let cleaned = String(withoutLeading[..<end])
        guard !cleaned.isEmpty,
              cleaned.utf8.count <= AutoStackRule.maxPatternUTF8Bytes,
              !cleaned.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "?" || $0 == "#" || $0 == "@" || $0 == ":" || $0 == "*" }) else {
            return nil
        }
        return cleaned
    }

    public static func host(from urlString: String?) -> String? {
        guard let raw = urlString?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        var end = host.endIndex
        while end > host.startIndex {
            let prev = host.index(before: end)
            if host[prev] != "." { break }
            end = prev
        }
        let cleaned = String(host[..<end])
        return cleaned.isEmpty ? nil : cleaned
    }

    public static func hostMatches(host: String, suffix: String) -> Bool {
        let normHost = host.lowercased()
        let normSuffix = suffix.lowercased()
        guard !normHost.isEmpty, !normSuffix.isEmpty else { return false }
        return normHost == normSuffix || normHost.hasSuffix("." + normSuffix)
    }

    /// Evaluates rules against authoritative capture content (full searchable text and explicit
    /// `public.url` representation) rather than truncated display excerpts.
    public static func evaluate(
        item: ClipboardItem,
        rules: [AutoStackRule],
        liveStackIDs: Set<UUID>,
        fullSearchableText: String? = nil,
        authoritativeExplicitURL: String? = nil
    ) -> AutoStackMatch? {
        guard !rules.isEmpty, !liveStackIDs.isEmpty else { return nil }

        let itemBundle = item.source.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let candidateURL = authoritativeExplicitURL ?? item.explicitURL
        let itemHost = host(from: candidateURL)
        // Compute lowercased searchable text lazily ONLY when an enabled rule uses `textContains`,
        // and never fall back to generated display labels (`textPreview`, e.g. "PNG image · W × H").
        var cachedSearchableLower: String? = nil
        var computedSearchableLower = false
        func resolvedSearchableLower() -> String? {
            if !computedSearchableLower {
                computedSearchableLower = true
                let primary = fullSearchableText ?? item.searchText
                cachedSearchableLower = primary.isEmpty ? nil : primary.lowercased()
            }
            return cachedSearchableLower
        }

        var matchedRuleIDs: [UUID] = []
        var winningStackID: UUID? = nil
        var unionTags: [String] = []
        var seenTags = Set<String>()

        for rule in rules {
            guard rule.isEnabled, liveStackIDs.contains(rule.targetStackID), rule.hasCriteria else { continue }

            if let expectedKind = rule.kind, item.kind != expectedKind { continue }
            if let expectedBundle = rule.sourceBundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !expectedBundle.isEmpty {
                guard itemBundle == expectedBundle else { continue }
            }
            if let rawHostSuffix = rule.urlHostSuffix?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawHostSuffix.isEmpty {
                // Fail closed if a rule declares a host suffix that fails normalization.
                guard let expectedSuffix = normalizeHostSuffix(rawHostSuffix),
                      let itemHost, hostMatches(host: itemHost, suffix: expectedSuffix) else { continue }
            }
            if let expectedContains = rule.textContains?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !expectedContains.isEmpty {
                guard let searchableLower = resolvedSearchableLower(), searchableLower.contains(expectedContains) else { continue }
            }

            matchedRuleIDs.append(rule.id)
            if winningStackID == nil {
                winningStackID = rule.targetStackID
            }
            for tag in rule.autoTags where unionTags.count < AutoStackRule.maxAutoTags {
                let lower = tag.lowercased()
                if seenTags.insert(lower).inserted {
                    unionTags.append(tag)
                }
            }
        }

        guard let winningStackID else { return nil }
        return AutoStackMatch(matchedRuleIDs: matchedRuleIDs, targetStackID: winningStackID, autoTags: unionTags)
    }
}
