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

    public init?(rawString: String) {
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let components = URLComponents(string: trimmed),
              let rawScheme = components.scheme?.lowercased(), !rawScheme.isEmpty else { return nil }
        scheme = rawScheme
        isMailto = rawScheme == "mailto"
        if isMailto {
            let recipient = components.path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !recipient.isEmpty else { return nil }
            displayHost = recipient
            displayPath = ""
            validatedURL = URL(string: trimmed)
        } else if rawScheme == "http" || rawScheme == "https" {
            guard let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else { return nil }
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
