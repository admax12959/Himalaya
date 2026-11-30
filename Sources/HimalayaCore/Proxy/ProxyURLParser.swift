import Foundation

public enum ProxyURLScheme: String, Sendable, Equatable {
    case socks5
    case socks5h
    case http
    case https
    case unspecified
}

public struct ParsedProxyEndpoint: Sendable, Equatable {
    public let scheme: ProxyURLScheme
    public let host: String
    public let port: Int

    public init(scheme: ProxyURLScheme, host: String, port: Int) {
        self.scheme = scheme
        self.host = host
        self.port = port
    }
}

public enum ProxyURLParser {
    /// Parses pasted proxy endpoints such as:
    /// - `socks5://127.0.0.1:2081`
    /// - `socks5h://[::1]:7890`
    /// - `http://127.0.0.1:7897`
    /// - `https://proxy.local:8443`
    /// - `127.0.0.1:2081`
    /// - `[::1]:2081`
    public static func parse(_ raw: String) -> ParsedProxyEndpoint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: { $0.isNewline || $0 == " " || $0 == "\t" })
        else {
            return nil
        }

        var scheme: ProxyURLScheme = .unspecified
        var remainder = trimmed

        if let range = trimmed.range(of: "://") {
            let schemeStr = String(trimmed[..<range.lowerBound]).lowercased()
            switch schemeStr {
            case "socks5": scheme = .socks5
            case "socks5h", "socks": scheme = .socks5h
            case "http": scheme = .http
            case "https": scheme = .https
            default:
                return nil
            }
            remainder = String(trimmed[range.upperBound...])
        }

        // Strip trailing path/query/fragment if present
        if let slashIdx = remainder.firstIndex(of: "/") {
            remainder = String(remainder[..<slashIdx])
        }
        if let qIdx = remainder.firstIndex(of: "?") {
            remainder = String(remainder[..<qIdx])
        }
        if let hIdx = remainder.firstIndex(of: "#") {
            remainder = String(remainder[..<hIdx])
        }
        // Strip optional userinfo (user:pass@)
        if let atIdx = remainder.lastIndex(of: "@") {
            remainder = String(remainder[remainder.index(after: atIdx)...])
        }

        guard !remainder.isEmpty else { return nil }

        let host: String
        let portString: String

        if remainder.hasPrefix("[") {
            guard let closeIdx = remainder.firstIndex(of: "]") else { return nil }
            host = String(remainder[remainder.index(after: remainder.startIndex)..<closeIdx])
            let afterClose = remainder[remainder.index(after: closeIdx)...]
            guard afterClose.hasPrefix(":") else { return nil }
            portString = String(afterClose.dropFirst())
        } else {
            guard let colonIdx = remainder.lastIndex(of: ":") else { return nil }
            // Reject unbracketed IPv6 with multiple colons
            let hostPart = String(remainder[..<colonIdx])
            if hostPart.contains(":") {
                return nil
            }
            host = hostPart
            portString = String(remainder[remainder.index(after: colonIdx)...])
        }

        guard !host.isEmpty,
              !host.contains(where: { $0.isWhitespace }),
              let port = Int(portString),
              (1...65535).contains(port)
        else {
            return nil
        }

        return ParsedProxyEndpoint(scheme: scheme, host: host, port: port)
    }
}
