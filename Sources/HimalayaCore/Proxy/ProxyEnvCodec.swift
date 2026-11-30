import Foundation

public enum ProxyEnvCodec {
    public static func encode(config: ProxyConfig) -> String {
        let host = config.normalizedHost.isEmpty ? "127.0.0.1" : config.normalizedHost
        let formattedHost = config.formattedHostForURL
        let socks = config.effectiveSocksPort
        let http = config.effectiveHttpPort
        let https = config.effectiveHttpsPort
        let noProxy = sanitizeValue(config.noProxy)

        let lines: [String] = [
            "# Himalaya managed proxy.env — hot-reloaded by HimalayaGateLauncher",
            "HIMALAYA_PROXY_HOST=\(quote(sanitizeValue(host)))",
            "HIMALAYA_PROXY_PORT=\(socks)",
            "HIMALAYA_HTTP_PORT=\(http)",
            "HIMALAYA_HTTPS_PORT=\(https)",
            "HIMALAYA_NO_PROXY=\(quote(noProxy))",
            "HIMALAYA_GATE_ENABLED=\(config.preLaunchGateEnabled ? "1" : "0")",
            "HIMALAYA_BLOCK_UDP=\(config.blockUDP ? "1" : "0")",
            "ALL_PROXY=\(quote("socks5h://\(formattedHost):\(socks)"))",
            "HTTP_PROXY=\(quote("http://\(formattedHost):\(http)"))",
            "HTTPS_PROXY=\(quote("http://\(formattedHost):\(https)"))",
            "NO_PROXY=\(quote(noProxy))"
        ]
        return lines.joined(separator: "\n") + "\n"
    }

    public static func decode(_ content: String) -> [String: String] {
        var result: [String: String] = [:]
        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            var val = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if val.count >= 2,
               (val.hasPrefix("\"") && val.hasSuffix("\"")) ||
               (val.hasPrefix("'") && val.hasSuffix("'")) {
                val = String(val.dropFirst().dropLast())
            }
            if !key.isEmpty {
                result[key] = val
            }
        }
        return result
    }

    private static func sanitizeValue(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\"", with: "")
    }

    private static func quote(_ v: String) -> String {
        "\"\(v)\""
    }
}
