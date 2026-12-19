import Foundation

/// Local-only URL inspection for styled link cards and explicit Open actions. Never performs network requests.
public struct LocalLinkInfo: Equatable, Sendable {
    public let scheme: String
    public let displayHost: String
    public let displayPath: String
    public let monogram: String
    public let tintIndex: Int
    public let isMailto: Bool
    public let validatedURL: URL?

    private static func containsControlOrNewline(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0) }
    }

    private static func isCleanDecoded(_ text: String?) -> Bool {
        guard let text else { return true }
        return !containsControlOrNewline(text)
    }

    private static func isCleanPercentEncoded(_ raw: String?) -> Bool {
        guard let raw else { return true }
        if containsControlOrNewline(raw) { return false }
        guard let decoded = raw.removingPercentEncoding else { return false }
        return !containsControlOrNewline(decoded)
    }

    public init?(rawString: String) {
        // Reject raw control characters and newlines BEFORE trimming spaces so trailing/embedded
        // newlines never slip past validation, while still permitting leading/trailing ASCII spaces.
        // Decode percent-encoded strings ONCE (never double-decoding already-decoded URLComponents
        // properties, which would falsely reject valid `%25` literal percent signs).
        guard !Self.containsControlOrNewline(rawString) else { return nil }
        let trimmed = rawString.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        guard !trimmed.isEmpty,
              Self.isCleanPercentEncoded(trimmed),
              let components = URLComponents(string: trimmed),
              let rawScheme = components.scheme?.lowercased(), !rawScheme.isEmpty,
              Self.isCleanDecoded(components.user),
              Self.isCleanDecoded(components.password),
              Self.isCleanDecoded(components.host),
              Self.isCleanDecoded(components.path),
              Self.isCleanDecoded(components.query),
              Self.isCleanDecoded(components.fragment),
              Self.isCleanPercentEncoded(components.percentEncodedUser),
              Self.isCleanPercentEncoded(components.percentEncodedPassword),
              Self.isCleanPercentEncoded(components.percentEncodedHost),
              Self.isCleanPercentEncoded(components.percentEncodedPath),
              Self.isCleanPercentEncoded(components.percentEncodedQuery),
              Self.isCleanPercentEncoded(components.percentEncodedFragment) else { return nil }
        scheme = rawScheme
        isMailto = rawScheme == "mailto"
        if isMailto {
            let recipient = components.path.trimmingCharacters(in: CharacterSet(charactersIn: " "))
            guard !recipient.isEmpty, Self.isCleanDecoded(recipient) else { return nil }
            displayHost = recipient
            displayPath = ""
            validatedURL = URL(string: trimmed)
        } else if rawScheme == "http" || rawScheme == "https" {
            guard let host = components.host?.trimmingCharacters(in: CharacterSet(charactersIn: " ")),
                  !host.isEmpty else { return nil }
            let cleanHost = host.lowercased().hasPrefix("www.") ? String(host.dropFirst(4)) : host
            displayHost = cleanHost
            let pathPart = components.path == "/" ? "" : components.path
            let queryPart = components.query.map { "?\($0)" } ?? ""
            displayPath = pathPart + queryPart
            validatedURL = components.url
        } else {
            return nil
        }
        let firstScalar = displayHost.first { $0.isLetter || $0.isNumber }
        monogram = firstScalar.map { String($0).uppercased() } ?? "L"
        var hash: UInt64 = 5381
        for byte in displayHost.lowercased().utf8 { hash = ((hash &<< 5) &+ hash) &+ UInt64(byte) }
        tintIndex = Int(hash % 8)
    }

    public static func validatedOpenURL(_ rawString: String) -> URL? {
        LocalLinkInfo(rawString: rawString)?.validatedURL
    }
}
