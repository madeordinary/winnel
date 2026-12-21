import Foundation

/// Curated, best-effort, linear-time ($O(N)$) secret pattern presets.
/// Persisted in `Settings.enabledSecretIgnorePresets` as raw string IDs so unknown future
/// presets can be preserved across loads/saves and skipped harmlessly during enforcement.
public enum SecretIgnorePreset: String, CaseIterable, Codable, Hashable, Sendable {
    case awsAccessKeys = "aws_access_keys"
    case jwtTokens = "jwt_tokens"
    case privateKeys = "private_keys"
    case apiTokens = "api_tokens"
    case paymentCards = "payment_cards"
}

/// Custom user-defined content ignore rule. Uses strictly linear-time case-insensitive
/// substring matching (`.contains`) via an Aho–Corasick automaton to guarantee $O(N + M)$
/// execution even on 20 MiB payloads with zero backtracking or ReDoS risk.
public struct ContentIgnoreRule: Identifiable, Codable, Equatable, Hashable, Sendable {
    public static let maxRules = 32
    public static let maxNameUTF8Bytes = 80
    public static let maxPatternUTF8Bytes = 256

    public var id: UUID
    public var name: String
    public var pattern: String
    public var isEnabled: Bool

    public init(id: UUID = UUID(), name: String, pattern: String, isEnabled: Bool = true) {
        self.id = id
        self.name = name
        self.pattern = pattern
        self.isEnabled = isEnabled
    }

    public static func normalize(name: String, pattern: String) -> (name: String, pattern: String)? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPattern.isEmpty,
              trimmedPattern.utf8.count <= maxPatternUTF8Bytes,
              !trimmedPattern.unicodeScalars.contains(where: { $0.value == 0 }) else {
            return nil
        }
        let finalName = trimmedName.isEmpty ? "Custom Rule" : trimmedName
        guard finalName.utf8.count <= maxNameUTF8Bytes,
              !finalName.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0) }) else {
            return nil
        }
        return (finalName, trimmedPattern)
    }

    public var isValidStored: Bool {
        guard let normalized = Self.normalize(name: name, pattern: pattern) else { return false }
        return normalized.name == name && normalized.pattern == pattern
    }
}

/// Immutable, thread-safe snapshot of the active secret/content ignore policy passed to off-main
/// capture readers, OCR workers, snippet substitution, and explicit insert gates.
public struct SecretIgnoreConfiguration: Equatable, Sendable {
    public let revision: UInt64
    public let enabledPresets: Set<SecretIgnorePreset>
    public let activeCustomPatterns: [String]
    private let activeCustomRules: [ContentIgnoreRule]
    private let matcher: AhoCorasickMatcher?

    public static let disabled = SecretIgnoreConfiguration(revision: 0, presetIDs: [], customRules: [])

    public init(
        revision: UInt64 = 0,
        presetIDs: [String],
        customRules: [ContentIgnoreRule],
        maxCompiledCustomRules: Int = ContentIgnoreRule.maxRules
    ) {
        self.revision = revision
        var presets = Set<SecretIgnorePreset>()
        for raw in presetIDs {
            if let preset = SecretIgnorePreset(rawValue: raw) {
                presets.insert(preset)
            }
        }
        self.enabledPresets = presets
        var patternStrings: [String] = []
        var keptRules: [ContentIgnoreRule] = []
        var foldedPatterns: [[UInt8]] = []
        var seen = Set<[UInt8]>()
        for rule in customRules where rule.isEnabled && rule.isValidStored {
            let folded = Self.foldCase(rule.pattern)
            if !folded.isEmpty {
                keptRules.append(rule)
                if seen.insert(folded).inserted {
                    patternStrings.append(rule.pattern)
                    foldedPatterns.append(folded)
                }
            }
            if keptRules.count >= maxCompiledCustomRules { break }
        }
        self.activeCustomPatterns = patternStrings
        self.activeCustomRules = keptRules
        self.matcher = foldedPatterns.isEmpty ? nil : AhoCorasickMatcher(foldedPatterns: foldedPatterns)
    }

    public var isActive: Bool {
        !enabledPresets.isEmpty || matcher != nil
    }

    public static func == (lhs: SecretIgnoreConfiguration, rhs: SecretIgnoreConfiguration) -> Bool {
        lhs.revision == rhs.revision
            && lhs.enabledPresets == rhs.enabledPresets
            && lhs.activeCustomPatterns == rhs.activeCustomPatterns
            && lhs.activeCustomRules == rhs.activeCustomRules
    }

    /// Evaluates whether `text` matches any enabled preset or custom `.contains` rule.
    /// Runs in guaranteed linear time $O(N)$ in the length of `text`.
    public func matches(_ text: String) -> Bool {
        guard isActive, !text.isEmpty else { return false }
        if !enabledPresets.isEmpty {
            let bytes = Array(text.utf8)
            if enabledPresets.contains(.privateKeys), SecretScanners.containsPrivateKeyHeader(bytes) { return true }
            if enabledPresets.contains(.awsAccessKeys), SecretScanners.containsAWSAccessKey(bytes) { return true }
            if enabledPresets.contains(.jwtTokens), SecretScanners.containsJWT(bytes) { return true }
            if enabledPresets.contains(.apiTokens), SecretScanners.containsAPIToken(bytes) { return true }
            if enabledPresets.contains(.paymentCards), SecretScanners.containsLuhnPaymentCard(bytes) { return true }
        }
        if let matcher {
            if matcher.containsMatch(inString: text) { return true }
        }
        return false
    }

    /// Evaluates every textual representation inside a `ClipPayload` (plain text, UTF-16 flavors,
    /// URL, companion text, retained file-reference names/URLs, and optional extra derived text such
    /// as admitted RTF plain text).
    public func matches(payload: ClipPayload, additionalTexts: [String] = []) -> Bool {
        guard isActive else { return false }
        for text in additionalTexts where !text.isEmpty {
            if matches(text) { return true }
        }
        for rep in payload.representations {
            if let text = Self.decodeInspectableText(for: rep), !text.isEmpty {
                if matches(text) { return true }
            }
        }
        for ref in payload.fileReferences {
            if !ref.displayName.isEmpty && matches(ref.displayName) { return true }
            if !ref.urlString.isEmpty && matches(ref.urlString) { return true }
        }
        return false
    }

    private static func decodeInspectableText(for rep: PayloadRepresentation) -> String? {
        guard !rep.data.isEmpty else { return nil }
        switch rep.type {
        case "public.utf8-plain-text", "public.url":
            return String(data: rep.data, encoding: .utf8)
        case "public.text":
            if rep.data.count >= 2 {
                let b0 = rep.data[rep.data.startIndex]
                let b1 = rep.data[rep.data.index(after: rep.data.startIndex)]
                if (b0 == 0xFF && b1 == 0xFE) || (b0 == 0xFE && b1 == 0xFF) {
                    return String(data: rep.data, encoding: .utf16)
                }
            }
            return String(data: rep.data, encoding: .utf8)
        case "public.utf16-external-plain-text":
            guard rep.data.count >= 2, rep.data.count % 2 == 0 else { return nil }
            let b0 = rep.data[rep.data.startIndex]
            let b1 = rep.data[rep.data.index(after: rep.data.startIndex)]
            guard (b0 == 0xFF && b1 == 0xFE) || (b0 == 0xFE && b1 == 0xFF) else { return nil }
            return String(data: rep.data, encoding: .utf16)
        case "public.utf16-plain-text":
            guard rep.data.count % 2 == 0 else { return nil }
            if rep.data.count >= 2 {
                let b0 = rep.data[rep.data.startIndex]
                let b1 = rep.data[rep.data.index(after: rep.data.startIndex)]
                if (b0 == 0xFF && b1 == 0xFE) || (b0 == 0xFE && b1 == 0xFF) {
                    return String(data: rep.data, encoding: .utf16)
                }
            }
            return String(data: rep.data, encoding: .utf16LittleEndian)
        default:
            return nil
        }
    }

    /// Detailed diagnostic helper strictly for the offline Settings › Privacy sandbox tester.
    /// Never called in production logging or capture skip banners.
    public func testMatchSummary(for text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var matched: [String] = []
        let bytes = Array(text.utf8)
        if enabledPresets.contains(.privateKeys), SecretScanners.containsPrivateKeyHeader(bytes) {
            matched.append(SecretIgnorePreset.privateKeys.rawValue)
        }
        if enabledPresets.contains(.awsAccessKeys), SecretScanners.containsAWSAccessKey(bytes) {
            matched.append(SecretIgnorePreset.awsAccessKeys.rawValue)
        }
        if enabledPresets.contains(.jwtTokens), SecretScanners.containsJWT(bytes) {
            matched.append(SecretIgnorePreset.jwtTokens.rawValue)
        }
        if enabledPresets.contains(.apiTokens), SecretScanners.containsAPIToken(bytes) {
            matched.append(SecretIgnorePreset.apiTokens.rawValue)
        }
        if enabledPresets.contains(.paymentCards), SecretScanners.containsLuhnPaymentCard(bytes) {
            matched.append(SecretIgnorePreset.paymentCards.rawValue)
        }
        if let matcher, matcher.containsMatch(inString: text) {
            let normalizedText = Self.foldCase(text)
            var matchedAnyNamed = false
            for rule in activeCustomRules {
                let single = AhoCorasickMatcher(foldedPatterns: [Self.foldCase(rule.pattern)])
                if single.containsMatch(inFoldedUTF8: normalizedText) {
                    matched.append("custom_rule:\(rule.name)")
                    matchedAnyNamed = true
                }
            }
            if !matchedAnyNamed {
                matched.append("custom_rule")
            }
        }
        return matched
    }

    /// Fast ASCII-accelerated case folding that normalizes non-ASCII strings to NFC
    /// (`precomposedStringWithCanonicalMapping`) before lowercasing so NFC and NFD forms match reliably.
    static func foldCase(_ text: String) -> [UInt8] {
        var isASCII = true
        for b in text.utf8 where b >= 0x80 {
            isASCII = false
            break
        }
        if isASCII {
            var out = [UInt8]()
            out.reserveCapacity(text.utf8.count)
            for b in text.utf8 {
                out.append((b >= 0x41 && b <= 0x5A) ? (b + 32) : b)
            }
            return out
        }
        return Array(text.precomposedStringWithCanonicalMapping.lowercased().utf8)
    }
}

/// Pure Swift byte-level Aho–Corasick deterministic finite automaton (DFA) with alphabet compression.
/// Compiles up to 32 persisted custom patterns (or up to 64 in a transient pending committed+optimistic
/// settings union) into a flat `[Int32]` transition table indexed by `(state * alphabetSize + classOfByte)`
/// so scanning executes a single array lookup per byte with zero dictionary hashing, zero failure-link
/// loops, and guaranteed $O(N)$ scan speed.
final class AhoCorasickMatcher: @unchecked Sendable {
    private let byteToClass: [Int] // 256-entry lookup table (0 = byte absent from all patterns)
    private let asciiFoldedByteToClass: [Int] // 256-entry table folding ASCII A-Z -> a-z
    private let alphabetSize: Int
    private let transitions: [Int32]
    private let terminal: [Bool]

    init(foldedPatterns: [[UInt8]]) {
        var classMap = [Int](repeating: 0, count: 256)
        var nextClass = 1
        for pattern in foldedPatterns {
            for b in pattern where classMap[Int(b)] == 0 {
                classMap[Int(b)] = nextClass
                nextClass += 1
            }
        }
        let alpha = nextClass // includes class 0 ("other byte"); safely handles up to all 256 byte values
        self.byteToClass = classMap
        var asciiFolded = classMap
        for upper in 0x41...0x5A {
            asciiFolded[upper] = classMap[upper + 32]
        }
        self.asciiFoldedByteToClass = asciiFolded
        self.alphabetSize = alpha

        var trieNext: [[Int32]] = [[Int32](repeating: -1, count: alpha)]
        var isTerm: [Bool] = [false]

        for pattern in foldedPatterns where !pattern.isEmpty {
            var state = 0
            for byte in pattern {
                let c = classMap[Int(byte)]
                let existing = trieNext[state][c]
                if existing >= 0 {
                    state = Int(existing)
                } else {
                    let newState = trieNext.count
                    trieNext.append([Int32](repeating: -1, count: alpha))
                    isTerm.append(false)
                    trieNext[state][c] = Int32(newState)
                    state = newState
                }
            }
            isTerm[state] = true
        }

        // Convert trie into complete Aho-Corasick DFA in one BFS pass.
        var fail = [Int](repeating: 0, count: trieNext.count)
        var queue: [Int] = []
        queue.reserveCapacity(trieNext.count)
        for c in 0..<alpha {
            let child = Int(trieNext[0][c])
            if child >= 0 {
                fail[child] = 0
                queue.append(child)
            } else {
                trieNext[0][c] = 0
            }
        }
        var head = 0
        while head < queue.count {
            let current = queue[head]
            head += 1
            let f = fail[current]
            for c in 0..<alpha {
                let child = Int(trieNext[current][c])
                if child >= 0 {
                    let targetFail = Int(trieNext[f][c])
                    fail[child] = targetFail
                    if isTerm[targetFail] { isTerm[child] = true }
                    queue.append(child)
                } else {
                    trieNext[current][c] = trieNext[f][c]
                }
            }
        }

        var flat = [Int32]()
        flat.reserveCapacity(trieNext.count * alpha)
        for row in trieNext {
            flat.append(contentsOf: row)
        }
        self.transitions = flat
        self.terminal = isTerm
    }

    /// Zero-allocation ASCII-accelerated scan over `String.utf8` contiguous storage.
    /// Verifies pure-ASCII input first so a combining mark immediately after an ASCII prefix
    /// is always normalized to NFC before matching, guaranteeing consistent NFC/NFD semantics.
    func containsMatch(inString text: String) -> Bool {
        guard terminal.count > 1, !text.isEmpty else { return false }
        var copy = text
        let result: Bool? = copy.withUTF8 { buffer in
            guard let inBase = buffer.baseAddress else { return false }
            let count = buffer.count
            let rawPtr = UnsafeRawPointer(inBase)
            var idx = 0
            let limit8 = count &- 7
            while idx < limit8 {
                if (rawPtr.loadUnaligned(fromByteOffset: idx, as: UInt64.self) & 0x8080_8080_8080_8080) != 0 {
                    return nil
                }
                idx &+= 8
            }
            while idx < count {
                if inBase[idx] >= 0x80 { return nil }
                idx &+= 1
            }
            let alpha = alphabetSize
            precondition(asciiFoldedByteToClass.count == 256 && transitions.count == terminal.count * alpha)
            return asciiFoldedByteToClass.withUnsafeBufferPointer { cmap in
                transitions.withUnsafeBufferPointer { table in
                    terminal.withUnsafeBufferPointer { term in
                        guard let cmapBase = cmap.baseAddress,
                              let tableBase = table.baseAddress,
                              let termBase = term.baseAddress else {
                            return false
                        }
                        var state = 0
                        var i = 0
                        while i < count {
                            let c = cmapBase[Int(inBase[i])]
                            state = Int(tableBase[state &* alpha &+ c])
                            if termBase[state] { return true }
                            i &+= 1
                        }
                        return false
                    }
                }
            }
        }
        if let result { return result }
        let lowered = text.precomposedStringWithCanonicalMapping.lowercased()
        return containsMatch(inFoldedUTF8: Array(lowered.utf8))
    }

    func containsMatch(inFoldedUTF8 bytes: [UInt8]) -> Bool {
        guard terminal.count > 1, !bytes.isEmpty else { return false }
        let alpha = alphabetSize
        precondition(byteToClass.count == 256 && transitions.count == terminal.count * alpha)
        return bytes.withUnsafeBufferPointer { input in
            byteToClass.withUnsafeBufferPointer { cmap in
                transitions.withUnsafeBufferPointer { table in
                    terminal.withUnsafeBufferPointer { term in
                        guard let inBase = input.baseAddress,
                              let cmapBase = cmap.baseAddress,
                              let tableBase = table.baseAddress,
                              let termBase = term.baseAddress else {
                            return false
                        }
                        var state = 0
                        let count = input.count
                        var i = 0
                        while i < count {
                            let c = cmapBase[Int(inBase[i])]
                            state = Int(tableBase[state &* alpha &+ c])
                            if termBase[state] { return true }
                            i &+= 1
                        }
                        return false
                    }
                }
            }
        }
    }
}

/// Deterministic, single-pass $O(N)$ byte scanners for built-in secret presets.
enum SecretScanners {
    @inline(__always) private static func isASCIIUpper(_ b: UInt8) -> Bool { b >= 0x41 && b <= 0x5A }
    @inline(__always) private static func isASCIILower(_ b: UInt8) -> Bool { b >= 0x61 && b <= 0x7A }
    @inline(__always) private static func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
    @inline(__always) private static func isAlnum(_ b: UInt8) -> Bool { isASCIIUpper(b) || isASCIILower(b) || isDigit(b) }
    @inline(__always) private static func isBase64URL(_ b: UInt8) -> Bool { isAlnum(b) || b == 0x2D || b == 0x5F } // '-' '_'
    @inline(__always) private static func isTokenChar(_ b: UInt8) -> Bool { isBase64URL(b) }

    /// Matches PEM (`-----BEGIN ... PRIVATE KEY-----`) and PGP (`-----BEGIN PGP PRIVATE KEY BLOCK-----`).
    static func containsPrivateKeyHeader(_ bytes: [UInt8]) -> Bool {
        let begin = Array("-----BEGIN ".utf8)
        let suffix1 = Array("PRIVATE KEY-----".utf8)
        let suffix2 = Array("PRIVATE KEY BLOCK-----".utf8)
        guard bytes.count >= begin.count + suffix1.count else { return false }
        var i = 0
        let limit = bytes.count - begin.count
        while i <= limit {
            if matchesPrefix(bytes, at: i, pattern: begin) {
                var j = i + begin.count
                let maxHeaderEnd = min(bytes.count, j + 96)
                while j < maxHeaderEnd {
                    let b = bytes[j]
                    if b == 0x0A || b == 0x0D { break }
                    if matchesPrefix(bytes, at: j, pattern: suffix1) || matchesPrefix(bytes, at: j, pattern: suffix2) {
                        return true
                    }
                    j += 1
                }
                i += begin.count
            } else {
                i += 1
            }
        }
        return false
    }

    /// Matches AWS Access Key IDs (`AKIA`, `ASIA`, `AIDA`, `AROA` + 16 uppercase alnum, bounded).
    static func containsAWSAccessKey(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 20 else { return false }
        let prefixes: [[UInt8]] = [
            Array("AKIA".utf8),
            Array("ASIA".utf8),
            Array("AIDA".utf8),
            Array("AROA".utf8)
        ]
        var i = 0
        let limit = bytes.count - 20
        while i <= limit {
            if bytes[i] == 0x41 { // 'A'
                let leftBoundaryOK = (i == 0) || !isAlnum(bytes[i - 1])
                if leftBoundaryOK && prefixes.contains(where: { matchesPrefix(bytes, at: i, pattern: $0) }) {
                    var valid = true
                    for offset in 4..<20 {
                        let b = bytes[i + offset]
                        if !(isASCIIUpper(b) || isDigit(b)) { valid = false; break }
                    }
                    if valid {
                        let rightIdx = i + 20
                        if rightIdx == bytes.count || !isAlnum(bytes[rightIdx]) {
                            return true
                        }
                    }
                }
            }
            i += 1
        }
        return false
    }

    /// Matches JSON Web Tokens (`eyJ... . eyJ... . <sig>`, minimum segment lengths, bounded).
    static func containsJWT(_ bytes: [UInt8]) -> Bool {
        let prefix = Array("eyJ".utf8)
        guard bytes.count >= 30 else { return false }
        var i = 0
        let limit = bytes.count - 30
        while i <= limit {
            if bytes[i] == 0x65 && matchesPrefix(bytes, at: i, pattern: prefix) {
                let leftBoundaryOK = (i == 0) || !isBase64URL(bytes[i - 1])
                if leftBoundaryOK {
                    var idx = i + 3
                    var seg1Len = 3
                    while idx < bytes.count && isBase64URL(bytes[idx]) { seg1Len += 1; idx += 1 }
                    if seg1Len >= 10 && idx < bytes.count && bytes[idx] == 0x2E { // '.'
                        idx += 1
                        if matchesPrefix(bytes, at: idx, pattern: prefix) {
                            var seg2Len = 0
                            while idx < bytes.count && isBase64URL(bytes[idx]) { seg2Len += 1; idx += 1 }
                            if seg2Len >= 10 && idx < bytes.count && bytes[idx] == 0x2E {
                                idx += 1
                                var seg3Len = 0
                                while idx < bytes.count && isBase64URL(bytes[idx]) { seg3Len += 1; idx += 1 }
                                if seg3Len >= 10 && (idx == bytes.count || (!isBase64URL(bytes[idx]) && bytes[idx] != 0x2E)) {
                                    return true
                                }
                            }
                        }
                    }
                    i = max(i + 1, idx)
                    continue
                }
            }
            i += 1
        }
        return false
    }

    /// Matches well-known API token prefixes with minimum token-body length and boundaries.
    static func containsAPIToken(_ bytes: [UInt8]) -> Bool {
        struct TokenRule {
            let prefix: [UInt8]
            let minBodyLen: Int
        }
        let rules: [TokenRule] = [
            .init(prefix: Array("github_pat_".utf8), minBodyLen: 20),
            .init(prefix: Array("ghp_".utf8), minBodyLen: 20),
            .init(prefix: Array("gho_".utf8), minBodyLen: 20),
            .init(prefix: Array("ghu_".utf8), minBodyLen: 20),
            .init(prefix: Array("ghs_".utf8), minBodyLen: 20),
            .init(prefix: Array("sk_live_".utf8), minBodyLen: 16),
            .init(prefix: Array("sk_test_".utf8), minBodyLen: 16),
            .init(prefix: Array("sk-proj-".utf8), minBodyLen: 20),
            .init(prefix: Array("xoxb-".utf8), minBodyLen: 16),
            .init(prefix: Array("xoxp-".utf8), minBodyLen: 16),
            .init(prefix: Array("AIza".utf8), minBodyLen: 30)
        ]
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x67 || b == 0x73 || b == 0x78 || b == 0x41 { // g, s, x, A
                let leftOK = (i == 0) || !isTokenChar(bytes[i - 1])
                if leftOK {
                    for rule in rules {
                        guard i + rule.prefix.count + rule.minBodyLen <= bytes.count else { continue }
                        if matchesPrefix(bytes, at: i, pattern: rule.prefix) {
                            var idx = i + rule.prefix.count
                            var bodyLen = 0
                            while idx < bytes.count && isTokenChar(bytes[idx]) {
                                bodyLen += 1
                                idx += 1
                            }
                            if bodyLen >= rule.minBodyLen {
                                return true
                            }
                        }
                    }
                }
            }
            i += 1
        }
        return false
    }

    /// Matches 13–19 digit sequences (optionally grouped by single spaces or hyphens) with strict
    /// non-alphanumeric boundaries that pass the Luhn checksum and known major payment IIN prefixes.
    /// Evaluates separator-bounded prefixes as well so cards copied with trailing expiry dates or
    /// CVVs (`4111 1111 1111 1111 12/25` or `4111111111111111 123`) are caught in strictly $O(N)$ time.
    static func containsLuhnPaymentCard(_ bytes: [UInt8]) -> Bool {
        var i = 0
        while i < bytes.count {
            guard isDigit(bytes[i]) else { i += 1; continue }
            let leftOK = (i == 0) || !(isAlnum(bytes[i - 1]) || bytes[i - 1] == 0x2E || bytes[i - 1] == 0x2D)
            var digits: [Int] = []
            digits.reserveCapacity(20)
            var groupBoundaries: [(digitCount: Int, endByteIndex: Int)] = []
            var firstSeparatorNextGroup: Int? = nil
            var j = i
            var lastWasSeparator = false
            var exceeded = false
            while j < bytes.count {
                let b = bytes[j]
                if isDigit(b) {
                    if digits.count < 19 {
                        digits.append(Int(b - 0x30))
                    } else {
                        exceeded = true
                        break
                    }
                    lastWasSeparator = false
                    j += 1
                } else if (b == 0x20 || b == 0x2D), !lastWasSeparator, j + 1 < bytes.count, isDigit(bytes[j + 1]) {
                    groupBoundaries.append((digitCount: digits.count, endByteIndex: j))
                    if firstSeparatorNextGroup == nil {
                        firstSeparatorNextGroup = j + 1
                    }
                    lastWasSeparator = true
                    j += 1
                } else {
                    break
                }
            }
            if leftOK {
                if !exceeded {
                    // Treat a trailing period as sentence punctuation (valid boundary) unless another
                    // digit immediately follows it (decimal / version number).
                    let trailingDotBeforeDigit = j < bytes.count && bytes[j] == 0x2E && (j + 1 < bytes.count && isDigit(bytes[j + 1]))
                    let rightOK = (j == bytes.count) || (!isAlnum(bytes[j]) && !trailingDotBeforeDigit)
                    if rightOK && (13...19).contains(digits.count) && hasKnownCardIIN(digits) && passesLuhn(digits) {
                        return true
                    }
                }
                // Also test every separator-terminated prefix of 13–19 digits (handles card + expiry/CVV).
                for boundary in groupBoundaries where (13...19).contains(boundary.digitCount) {
                    let sepByte = bytes[boundary.endByteIndex]
                    // Only treat whitespace as a safe card/CVV or card/expiry boundary; a hyphenated
                    // token like `4532-0151-1283-0366-9999` is checked as one continuous run unless
                    // separated by space, preventing false positives on hyphenated serial IDs.
                    guard sepByte == 0x20 else { continue }
                    let prefix = Array(digits.prefix(boundary.digitCount))
                    if hasKnownCardIIN(prefix) && passesLuhn(prefix) {
                        return true
                    }
                }
            }
            if let nextGroup = firstSeparatorNextGroup {
                i = nextGroup
            } else {
                // Advance past this contiguous digit group (no internal separators).
                while j < bytes.count && isDigit(bytes[j]) { j += 1 }
                i = max(i + 1, j)
            }
        }
        return false
    }

    /// Narrows Luhn matches to major payment card IIN ranges (Visa 4, Mastercard 51–55 / 2221–2720,
    /// Amex 34/37, Discover 6011/65/644–649, Diners 300–305/36/38, JCB 3528–3589) to dramatically
    /// cut false positives on timestamps, tracking numbers, and order IDs.
    private static func hasKnownCardIIN(_ digits: [Int]) -> Bool {
        guard digits.count >= 13 else { return false }
        let d1 = digits[0]
        let d2 = d1 * 10 + digits[1]
        let d3 = d2 * 10 + digits[2]
        let d4 = d3 * 10 + digits[3]
        if d1 == 4 && (digits.count == 13 || digits.count == 16 || digits.count == 19) { return true }
        if ((51...55).contains(d2) || (2221...2720).contains(d4)) && digits.count == 16 { return true }
        if (d2 == 34 || d2 == 37) && digits.count == 15 { return true }
        if (d4 == 6011 || d2 == 65 || (644...649).contains(d3)) && (digits.count == 16 || digits.count == 19) { return true }
        if ((300...305).contains(d3) || d2 == 36 || d2 == 38) && (digits.count == 14 || digits.count == 16) { return true }
        if (3528...3589).contains(d4) && (16...19).contains(digits.count) { return true }
        return false
    }

    private static func passesLuhn(_ digits: [Int]) -> Bool {
        var sum = 0
        var shouldDouble = false
        for digit in digits.reversed() {
            var value = digit
            if shouldDouble {
                value *= 2
                if value > 9 { value -= 9 }
            }
            sum += value
            shouldDouble.toggle()
        }
        return sum % 10 == 0
    }

    @inline(__always)
    private static func matchesPrefix(_ bytes: [UInt8], at index: Int, pattern: [UInt8]) -> Bool {
        guard index + pattern.count <= bytes.count else { return false }
        for k in 0..<pattern.count {
            if bytes[index + k] != pattern[k] { return false }
        }
        return true
    }
}
