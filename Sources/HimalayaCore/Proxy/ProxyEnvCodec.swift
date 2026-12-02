import Foundation

public enum ProxyEnvCodec {
    public static func encode(
        config: ProxyConfig,
        telemetrySocketPath: String? = nil,
        telemetryTokenHex: String? = nil
    ) -> String {
        let host = sanitizeValue(config.normalizedHost.isEmpty ? "127.0.0.1" : config.normalizedHost)
        let formattedHost = sanitizeValue(config.formattedHostForURL.isEmpty ? "127.0.0.1" : config.formattedHostForURL)
        let socks = max(0, config.effectiveSocksPort)
        let http = max(0, config.effectiveHttpPort)
        let https = max(0, config.effectiveHttpsPort)
        let noProxy = sanitizeValue(config.noProxy)

        var lines: [String] = [
            "# Himalaya managed proxy.env — hot-reloaded by HimalayaGateLauncher",
            "HIMALAYA_PROXY_HOST=\(quote(host))",
            "HIMALAYA_PROXY_PORT=\(socks)",
            "HIMALAYA_HTTP_PORT=\(http)",
            "HIMALAYA_HTTPS_PORT=\(https)",
            "HIMALAYA_NO_PROXY=\(quote(noProxy))",
            "HIMALAYA_GATE_ENABLED=\(config.preLaunchGateEnabled ? "1" : "0")",
            "HIMALAYA_BLOCK_UDP=\(config.blockUDP ? "1" : "0")"
        ]
        if let rawSock = telemetrySocketPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawSock.isEmpty {
            let safeSock = sanitizeValue(rawSock)
            if safeSock.utf8.count <= 103 {
                lines.append("HIMALAYA_TELEMETRY_SOCK=\(quote(safeSock))")
                if let rawTok = telemetryTokenHex?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !rawTok.isEmpty {
                    lines.append("HIMALAYA_TELEMETRY_TOKEN=\(quote(sanitizeValue(rawTok)))")
                }
            }
        }
        if socks > 0 {
            lines.append("ALL_PROXY=\(quote("socks5h://\(formattedHost):\(socks)"))")
        }
        if http > 0 {
            lines.append("HTTP_PROXY=\(quote("http://\(formattedHost):\(http)"))")
        }
        if https > 0 {
            lines.append("HTTPS_PROXY=\(quote("http://\(formattedHost):\(https)"))")
        }
        lines.append("NO_PROXY=\(quote(noProxy))")
        return lines.joined(separator: "\n") + "\n"
    }

    public static func formatTelemetryToken(_ token: UInt64) -> String {
        String(format: "%016llx", token)
    }

    public static func parseTelemetryToken(_ raw: String?) -> UInt64? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 16 else { return nil }
        return UInt64(trimmed, radix: 16)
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
