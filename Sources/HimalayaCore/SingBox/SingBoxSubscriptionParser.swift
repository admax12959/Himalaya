import Foundation

public enum SingBoxSubscriptionParser {
    /// Reserved outbound tags used by the sing-box template (matched case-insensitively).
    public static let reservedOutboundTags: Set<String> = [
        "proxy",
        "auto-tcp",
        "auto-all",
        "direct",
        "block",
        "dns-out"
    ]

    private static let supportedSchemes = [
        "vless://",
        "anytls://",
        "hysteria2://",
        "hy2://",
        "trojan://",
        "ss://",
        "tuic://"
    ]

    /// Returns true if the input is a single-line remote HTTP(S) subscription URL.
    public static func isRemoteSubscriptionURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: { $0.isNewline }),
              !trimmed.contains(" ")
        else {
            return false
        }
        let lower = trimmed.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }

    /// Parses Base64 subscriptions, multi-line URIs, single-line pasted multi-URIs, or native sing-box JSON.
    public static func parse(
        _ rawInput: String,
        singBoxVersion: SingBoxVersion = .v1_14
    ) -> [SingBoxParsedNode] {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var nodes: [SingBoxParsedNode] = []

        // 1. Try native sing-box JSON (config object with "outbounds", array of outbounds, or single outbound)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            if let jsonNodes = parseNativeJSON(trimmed, singBoxVersion: singBoxVersion), !jsonNodes.isEmpty {
                return deduplicateTags(jsonNodes)
            }
        }

        // 2. Try decoding whole payload as Base64 if it doesn't already contain a URI scheme
        let textToScan: String
        if containsAnyScheme(trimmed) {
            textToScan = trimmed
        } else if let decoded = decodeFlexibleBase64(trimmed), containsAnyScheme(decoded) {
            textToScan = decoded
        } else {
            textToScan = trimmed
        }

        // 3. Split multi-line and single-line flattened multi-URI text (preserving spaces inside #tag)
        let uris = extractURIs(from: textToScan)
        for (idx, uri) in uris.enumerated() {
            if let node = parseSingleURI(uri, fallbackIndex: idx + 1, singBoxVersion: singBoxVersion) {
                nodes.append(node)
            }
        }

        return deduplicateTags(nodes)
    }

    /// Normalizes a SHA-256 certificate pin into strict 32-byte padded standard Base64 required by Go `[]byte`.
    /// Accepts 64-char hex (with optional `sha256:` prefix, colons, hyphens), standard Base64, or Base64URL.
    /// Returns nil if the decoded length is not strictly 32 bytes.
    public static func normalizePinSHA256(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        let lower = s.lowercased()
        if lower.hasPrefix("sha256:") {
            s = String(s.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if lower.hasPrefix("sha-256:") {
            s = String(s.dropFirst(8)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Check hex format (strip : and - separators)
        let hexCandidate = s
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
        if hexCandidate.count == 64,
           let bytes = decodeHex(hexCandidate),
           bytes.count == 32 {
            return Data(bytes).base64EncodedString()
        }

        // Check Base64 / Base64URL
        if let data = decodeFlexibleBase64Data(s), data.count == 32 {
            return data.base64EncodedString()
        }

        return nil
    }

    // MARK: - URI Extraction

    private static func containsAnyScheme(_ text: String) -> Bool {
        let lower = text.lowercased()
        return supportedSchemes.contains { lower.contains($0) }
    }

    /// Splits text containing one or more URIs across newlines or flattened onto a single line,
    /// while preserving internal spaces inside `#fragment` tags.
    public static func extractURIs(from text: String) -> [String] {
        var results: [String] = []
        let lines = text.components(separatedBy: .newlines)
        let pattern = #"(?i)(?:^|\s)(?=(?:vless|anytls|hysteria2|hy2|trojan|ss|tuic)://)"#
        let regex = try? NSRegularExpression(pattern: pattern)

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            guard let regex else {
                results.append(line)
                continue
            }
            let nsLine = line as NSString
            let matches = regex.matches(in: line, range: NSRange(location: 0, length: nsLine.length))
            if matches.count <= 1 {
                if containsAnyScheme(line) {
                    results.append(line)
                }
                continue
            }
            var startOffsets: [Int] = []
            for m in matches {
                // Advance past leading whitespace to the scheme start
                let endOfMatch = m.range.location + m.range.length
                startOffsets.append(endOfMatch)
            }
            for i in 0..<startOffsets.count {
                let start = startOffsets[i]
                let end = (i + 1 < startOffsets.count) ? matches[i + 1].range.location : nsLine.length
                if end > start {
                    let sub = nsLine.substring(with: NSRange(location: start, length: end - start))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !sub.isEmpty {
                        results.append(sub)
                    }
                }
            }
        }
        return results
    }

    // MARK: - Native sing-box JSON

    private static func parseNativeJSON(
        _ jsonText: String,
        singBoxVersion: SingBoxVersion
    ) -> [SingBoxParsedNode]? {
        guard let root = try? JSONValue.parse(jsonText) else { return nil }
        let rawOutbounds: [JSONValue]
        switch root {
        case .object(let dict):
            if case .array(let arr) = dict["outbounds"] {
                rawOutbounds = arr
            } else if dict["type"] != nil {
                rawOutbounds = [root]
            } else {
                return nil
            }
        case .array(let arr):
            rawOutbounds = arr
        default:
            return nil
        }

        let proxyTypes: Set<String> = ["vless", "anytls", "hysteria2", "trojan", "shadowsocks", "tuic", "vmess", "socks", "http"]
        var parsed: [SingBoxParsedNode] = []

        for (index, item) in rawOutbounds.enumerated() {
            guard case .object(var obj) = item,
                  case .string(let proto) = obj["type"],
                  proxyTypes.contains(proto)
            else {
                continue
            }
            let server: String
            if case .string(let s) = obj["server"], !s.isEmpty {
                server = s
            } else {
                continue
            }
            let port: Int
            if case .int(let p) = obj["server_port"], (1...65535).contains(p) {
                port = p
            } else {
                continue
            }
            let tag: String
            if case .string(let t) = obj["tag"], !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                tag = t.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                tag = "\(proto)-\(index + 1)"
            }
            obj["tag"] = .string(tag)

            // Version gating for hysteria2 bbr_profile
            if proto == "hysteria2" && singBoxVersion < .v1_14 {
                obj.removeValue(forKey: "bbr_profile")
            }

            // Security sanitization: strip tls.insecure
            if case .object(let sanitized) = JSONValue.object(obj).strippingTLSInsecure() {
                obj = sanitized
            }

            let transport: SingBoxNodeTransport = (proto == "hysteria2" || proto == "tuic") ? .udp : .tcp
            parsed.append(
                SingBoxParsedNode(
                    tag: tag,
                    protocolType: proto,
                    server: server,
                    serverPort: port,
                    transport: transport,
                    outboundJSON: obj
                )
            )
        }
        return parsed
    }

    // MARK: - Single URI Parsers

    private static func parseSingleURI(
        _ uri: String,
        fallbackIndex: Int,
        singBoxVersion: SingBoxVersion
    ) -> SingBoxParsedNode? {
        let lower = uri.lowercased()
        if lower.hasPrefix("vless://") {
            return parseVLESS(uri, fallbackIndex: fallbackIndex)
        } else if lower.hasPrefix("anytls://") {
            return parseAnyTLS(uri, fallbackIndex: fallbackIndex)
        } else if lower.hasPrefix("hysteria2://") || lower.hasPrefix("hy2://") {
            return parseHysteria2(uri, fallbackIndex: fallbackIndex, singBoxVersion: singBoxVersion)
        } else if lower.hasPrefix("trojan://") {
            return parseTrojan(uri, fallbackIndex: fallbackIndex)
        } else if lower.hasPrefix("ss://") {
            return parseShadowsocks(uri, fallbackIndex: fallbackIndex)
        } else if lower.hasPrefix("tuic://") {
            return parseTUIC(uri, fallbackIndex: fallbackIndex)
        }
        return nil
    }

    private struct ParsedURIParts {
        let rawUserInfo: String
        let user: String
        let password: String?
        let host: String
        let port: Int
        let query: [String: String]
        let fragment: String?
    }

    private static func splitURI(_ raw: String) -> ParsedURIParts? {
        guard let schemeRange = raw.range(of: "://") else { return nil }
        var rest = String(raw[schemeRange.upperBound...])

        var fragment: String?
        if let hashIdx = rest.firstIndex(of: "#") {
            let fragRaw = String(rest[rest.index(after: hashIdx)...])
            fragment = fragRaw.removingPercentEncoding ?? fragRaw
            rest = String(rest[..<hashIdx])
        }

        var queryMap: [String: String] = [:]
        if let qIdx = rest.firstIndex(of: "?") {
            let queryStr = String(rest[rest.index(after: qIdx)...])
            rest = String(rest[..<qIdx])
            for pair in queryStr.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = (String(kv[0]).removingPercentEncoding ?? String(kv[0])).lowercased()
                let val = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
                if !key.isEmpty {
                    queryMap[key] = val
                }
            }
        }

        // Strip optional path before host:port parsing
        if let slashIdx = rest.firstIndex(of: "/") {
            rest = String(rest[..<slashIdx])
        }

        guard let atIdx = rest.lastIndex(of: "@") else { return nil }
        let userInfo = String(rest[..<atIdx])
        let hostPort = String(rest[rest.index(after: atIdx)...])
        let rawUserInfo = userInfo.removingPercentEncoding ?? userInfo

        let user: String
        let password: String?
        if let colon = userInfo.firstIndex(of: ":") {
            user = String(userInfo[..<colon]).removingPercentEncoding ?? String(userInfo[..<colon])
            let pwRaw = String(userInfo[userInfo.index(after: colon)...])
            password = pwRaw.removingPercentEncoding ?? pwRaw
        } else {
            user = rawUserInfo
            password = nil
        }

        guard let (host, port) = splitHostPort(hostPort) else { return nil }
        return ParsedURIParts(
            rawUserInfo: rawUserInfo,
            user: user,
            password: password,
            host: host,
            port: port,
            query: queryMap,
            fragment: fragment
        )
    }

    private static func splitHostPort(_ hostPort: String) -> (String, Int)? {
        let host: String
        let portStr: String
        if hostPort.hasPrefix("[") {
            guard let closeIdx = hostPort.firstIndex(of: "]") else { return nil }
            host = String(hostPort[hostPort.index(after: hostPort.startIndex)..<closeIdx])
            let after = hostPort[hostPort.index(after: closeIdx)...]
            guard after.hasPrefix(":") else { return nil }
            portStr = String(after.dropFirst())
        } else {
            guard let colon = hostPort.lastIndex(of: ":") else { return nil }
            host = String(hostPort[..<colon])
            portStr = String(hostPort[hostPort.index(after: colon)...])
        }
        guard !host.isEmpty, let port = Int(portStr), (1...65535).contains(port) else {
            return nil
        }
        return (host, port)
    }

    private static func cleanTag(_ fragment: String?, fallback: String) -> String {
        let trimmed = (fragment ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    // MARK: VLESS

    private static func parseVLESS(_ uri: String, fallbackIndex: Int) -> SingBoxParsedNode? {
        guard let parts = splitURI(uri), !parts.user.isEmpty else { return nil }
        let tag = cleanTag(parts.fragment, fallback: "vless-\(fallbackIndex)")
        let security = (parts.query["security"] ?? "none").lowercased()
        let flow = parts.query["flow"] ?? ""
        let sniRaw = parts.query["sni"] ?? ""
        let sni = sniRaw.isEmpty ? (parts.query["host"]?.isEmpty == false ? parts.query["host"]! : parts.host) : sniRaw
        let fp = parts.query["fp"] ?? ""
        let packetEncoding = parts.query["packetencoding"] ?? parts.query["packet_encoding"] ?? ""
        let networkType = (parts.query["type"] ?? "tcp").lowercased()

        var outbound: [String: JSONValue] = [
            "type": .string("vless"),
            "tag": .string(tag),
            "server": .string(parts.host),
            "server_port": .int(parts.port),
            "uuid": .string(parts.user)
        ]

        if !flow.isEmpty {
            outbound["flow"] = .string(flow)
        }
        if !packetEncoding.isEmpty {
            outbound["packet_encoding"] = .string(packetEncoding)
        }

        if security == "reality" {
            let pbk = (parts.query["pbk"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pbk.isEmpty else {
                // Reality requires non-empty public key
                return nil
            }
            var realityObj: [String: JSONValue] = [
                "enabled": .bool(true),
                "public_key": .string(pbk)
            ]
            if let sid = parts.query["sid"], !sid.isEmpty {
                realityObj["short_id"] = .string(sid)
            }
            var tlsObj: [String: JSONValue] = [
                "enabled": .bool(true),
                "server_name": .string(sni),
                "reality": .object(realityObj)
            ]
            tlsObj["utls"] = .object([
                "enabled": .bool(true),
                "fingerprint": .string(fp.isEmpty ? "chrome" : fp)
            ])
            outbound["tls"] = .object(tlsObj)
        } else if security == "tls" {
            var tlsObj: [String: JSONValue] = [
                "enabled": .bool(true),
                "server_name": .string(sni)
            ]
            if !fp.isEmpty {
                tlsObj["utls"] = .object([
                    "enabled": .bool(true),
                    "fingerprint": .string(fp)
                ])
            }
            if let alpn = parts.query["alpn"], !alpn.isEmpty {
                let items = alpn.split(separator: ",").map { JSONValue.string(String($0).trimmingCharacters(in: .whitespaces)) }
                if !items.isEmpty {
                    tlsObj["alpn"] = .array(items)
                }
            }
            outbound["tls"] = .object(tlsObj)
        }

        if let transportObj = buildVLESSOrTrojanTransport(type: networkType, query: parts.query, defaultHost: parts.host) {
            outbound["transport"] = .object(transportObj)
        }

        if case .object(let clean) = JSONValue.object(outbound).strippingTLSInsecure() {
            outbound = clean
        }

        return SingBoxParsedNode(
            tag: tag,
            protocolType: "vless",
            server: parts.host,
            serverPort: parts.port,
            transport: .tcp,
            outboundJSON: outbound
        )
    }

    private static func buildVLESSOrTrojanTransport(
        type: String,
        query: [String: String],
        defaultHost: String
    ) -> [String: JSONValue]? {
        switch type {
        case "ws":
            var obj: [String: JSONValue] = ["type": .string("ws")]
            if let rawPath = query["path"], !rawPath.isEmpty {
                let (cleanPath, maxEarlyData) = parseWebSocketPathAndEarlyData(rawPath)
                if !cleanPath.isEmpty {
                    obj["path"] = .string(cleanPath)
                }
                if let maxEarlyData {
                    obj["max_early_data"] = .int(maxEarlyData)
                    obj["early_data_header_name"] = .string("Sec-WebSocket-Protocol")
                }
            }
            let hostHeader = query["host"] ?? ""
            if !hostHeader.isEmpty {
                obj["headers"] = .object(["Host": .string(hostHeader)])
            }
            return obj
        case "grpc":
            var obj: [String: JSONValue] = ["type": .string("grpc")]
            let svc = query["servicename"] ?? query["service_name"] ?? ""
            if !svc.isEmpty {
                obj["service_name"] = .string(svc)
            }
            return obj
        case "httpupgrade":
            var obj: [String: JSONValue] = ["type": .string("httpupgrade")]
            let hostHeader = query["host"] ?? defaultHost
            if !hostHeader.isEmpty {
                obj["host"] = .string(hostHeader)
            }
            if let path = query["path"], !path.isEmpty {
                obj["path"] = .string(path)
            }
            return obj
        default:
            return nil
        }
    }

    private static func parseWebSocketPathAndEarlyData(_ rawPath: String) -> (path: String, maxEarlyData: Int?) {
        guard let qIdx = rawPath.firstIndex(of: "?") else {
            return (rawPath, nil)
        }
        let basePath = String(rawPath[..<qIdx])
        let queryPart = String(rawPath[rawPath.index(after: qIdx)...])
        var remainingPairs: [String] = []
        var maxEarlyData: Int?

        for pair in queryPart.split(separator: "&", omittingEmptySubsequences: true) {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(kv[0]).lowercased()
            if key == "ed", kv.count == 2, let n = Int(kv[1]), n > 0 {
                maxEarlyData = n
            } else {
                remainingPairs.append(String(pair))
            }
        }

        let normalizedBase = basePath.isEmpty ? "/" : basePath
        if remainingPairs.isEmpty {
            return (normalizedBase, maxEarlyData)
        }
        return ("\(normalizedBase)?\(remainingPairs.joined(separator: "&"))", maxEarlyData)
    }

    // MARK: AnyTLS

    private static func parseAnyTLS(_ uri: String, fallbackIndex: Int) -> SingBoxParsedNode? {
        guard let parts = splitURI(uri), !parts.rawUserInfo.isEmpty else { return nil }
        let tag = cleanTag(parts.fragment, fallback: "anytls-\(fallbackIndex)")
        let sni = (parts.query["sni"]?.isEmpty == false ? parts.query["sni"]! : parts.host)
        let fp = parts.query["fp"] ?? ""

        var tlsObj: [String: JSONValue] = [
            "enabled": .bool(true),
            "server_name": .string(sni)
        ]
        if !fp.isEmpty {
            tlsObj["utls"] = .object([
                "enabled": .bool(true),
                "fingerprint": .string(fp)
            ])
        }

        // Auto-inject AI high-concurrency keepalive parameters
        var outbound: [String: JSONValue] = [
            "type": .string("anytls"),
            "tag": .string(tag),
            "server": .string(parts.host),
            "server_port": .int(parts.port),
            "password": .string(parts.rawUserInfo),
            "min_idle_session": .int(8),
            "idle_session_timeout": .string("5m"),
            "idle_session_check_interval": .string("30s"),
            "tcp_keep_alive": .string("45s"),
            "tcp_keep_alive_interval": .string("15s"),
            "tls": .object(tlsObj)
        ]

        if case .object(let clean) = JSONValue.object(outbound).strippingTLSInsecure() {
            outbound = clean
        }

        return SingBoxParsedNode(
            tag: tag,
            protocolType: "anytls",
            server: parts.host,
            serverPort: parts.port,
            transport: .tcp,
            outboundJSON: outbound
        )
    }

    // MARK: Hysteria2

    private static func parseHysteria2(
        _ uri: String,
        fallbackIndex: Int,
        singBoxVersion: SingBoxVersion
    ) -> SingBoxParsedNode? {
        guard let parts = splitURI(uri), !parts.rawUserInfo.isEmpty else { return nil }
        let tag = cleanTag(parts.fragment, fallback: "hy2-\(fallbackIndex)")
        let sni = (parts.query["sni"]?.isEmpty == false ? parts.query["sni"]! : parts.host)

        var tlsObj: [String: JSONValue] = [
            "enabled": .bool(true),
            "server_name": .string(sni)
        ]
        if let pinRaw = parts.query["pinsha256"],
           let normalizedPin = normalizePinSHA256(pinRaw) {
            tlsObj["certificate_public_key_sha256"] = .array([.string(normalizedPin)])
        }

        var outbound: [String: JSONValue] = [
            "type": .string("hysteria2"),
            "tag": .string(tag),
            "server": .string(parts.host),
            "server_port": .int(parts.port),
            "password": .string(parts.rawUserInfo),
            "tls": .object(tlsObj)
        ]

        if let mport = parts.query["mport"], !mport.isEmpty {
            let ports = mport
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "-", with: ":") }
                .filter { !$0.isEmpty }
                .map { JSONValue.string($0) }
            if !ports.isEmpty {
                outbound["server_ports"] = .array(ports)
            }
        }

        if let obfs = parts.query["obfs"], !obfs.isEmpty, obfs.lowercased() != "none" {
            var obfsObj: [String: JSONValue] = ["type": .string(obfs)]
            if let pw = parts.query["obfs-password"], !pw.isEmpty {
                obfsObj["password"] = .string(pw)
            }
            outbound["obfs"] = .object(obfsObj)
        }

        if singBoxVersion >= .v1_14 {
            outbound["bbr_profile"] = .string("standard")
        }

        if case .object(let clean) = JSONValue.object(outbound).strippingTLSInsecure() {
            outbound = clean
        }

        return SingBoxParsedNode(
            tag: tag,
            protocolType: "hysteria2",
            server: parts.host,
            serverPort: parts.port,
            transport: .udp,
            outboundJSON: outbound
        )
    }

    // MARK: Trojan

    private static func parseTrojan(_ uri: String, fallbackIndex: Int) -> SingBoxParsedNode? {
        guard let parts = splitURI(uri), !parts.rawUserInfo.isEmpty else { return nil }
        let tag = cleanTag(parts.fragment, fallback: "trojan-\(fallbackIndex)")
        let sni = (parts.query["sni"]?.isEmpty == false ? parts.query["sni"]! : parts.host)
        let fp = parts.query["fp"] ?? ""

        var tlsObj: [String: JSONValue] = [
            "enabled": .bool(true),
            "server_name": .string(sni)
        ]
        if !fp.isEmpty {
            tlsObj["utls"] = .object([
                "enabled": .bool(true),
                "fingerprint": .string(fp)
            ])
        }

        var outbound: [String: JSONValue] = [
            "type": .string("trojan"),
            "tag": .string(tag),
            "server": .string(parts.host),
            "server_port": .int(parts.port),
            "password": .string(parts.rawUserInfo),
            "tls": .object(tlsObj)
        ]

        let networkType = (parts.query["type"] ?? "tcp").lowercased()
        if let transportObj = buildVLESSOrTrojanTransport(type: networkType, query: parts.query, defaultHost: parts.host) {
            outbound["transport"] = .object(transportObj)
        }

        if case .object(let clean) = JSONValue.object(outbound).strippingTLSInsecure() {
            outbound = clean
        }

        return SingBoxParsedNode(
            tag: tag,
            protocolType: "trojan",
            server: parts.host,
            serverPort: parts.port,
            transport: .tcp,
            outboundJSON: outbound
        )
    }

    // MARK: Shadowsocks

    private static func parseShadowsocks(_ uri: String, fallbackIndex: Int) -> SingBoxParsedNode? {
        guard uri.lowercased().hasPrefix("ss://") else { return nil }
        var rest = String(uri.dropFirst(5))
        var fragment: String?
        if let hashIdx = rest.firstIndex(of: "#") {
            let fragRaw = String(rest[rest.index(after: hashIdx)...])
            fragment = fragRaw.removingPercentEncoding ?? fragRaw
            rest = String(rest[..<hashIdx])
        }
        if let qIdx = rest.firstIndex(of: "?") {
            rest = String(rest[..<qIdx])
        }

        let method: String
        let password: String
        let host: String
        let port: Int

        if let atIdx = rest.lastIndex(of: "@") {
            let userPart = String(rest[..<atIdx])
            var hostPort = String(rest[rest.index(after: atIdx)...])
            if let slashIdx = hostPort.firstIndex(of: "/") {
                hostPort = String(hostPort[..<slashIdx])
            }
            guard let (h, p) = splitHostPort(hostPort) else { return nil }
            host = h
            port = p

            let credStr = decodeFlexibleBase64(userPart) ?? (userPart.removingPercentEncoding ?? userPart)
            guard let colon = credStr.firstIndex(of: ":") else { return nil }
            method = String(credStr[..<colon])
            password = String(credStr[credStr.index(after: colon)...])
        } else {
            let decodedOpt = decodeFlexibleBase64(rest)
                ?? (rest.hasSuffix("/") ? decodeFlexibleBase64(String(rest.dropLast())) : nil)
            guard let decoded = decodedOpt,
                  let atIdx = decoded.lastIndex(of: "@")
            else {
                return nil
            }
            let credStr = String(decoded[..<atIdx])
            var hostPort = String(decoded[decoded.index(after: atIdx)...])
            if let slashIdx = hostPort.firstIndex(of: "/") {
                hostPort = String(hostPort[..<slashIdx])
            }
            guard let colon = credStr.firstIndex(of: ":"),
                  let (h, p) = splitHostPort(hostPort)
            else {
                return nil
            }
            method = String(credStr[..<colon])
            password = String(credStr[credStr.index(after: colon)...])
            host = h
            port = p
        }

        guard !method.isEmpty, !password.isEmpty else { return nil }
        let tag = cleanTag(fragment, fallback: "ss-\(fallbackIndex)")

        let outbound: [String: JSONValue] = [
            "type": .string("shadowsocks"),
            "tag": .string(tag),
            "server": .string(host),
            "server_port": .int(port),
            "method": .string(method),
            "password": .string(password)
        ]

        return SingBoxParsedNode(
            tag: tag,
            protocolType: "shadowsocks",
            server: host,
            serverPort: port,
            transport: .tcp,
            outboundJSON: outbound
        )
    }

    // MARK: TUIC

    private static func parseTUIC(_ uri: String, fallbackIndex: Int) -> SingBoxParsedNode? {
        guard let parts = splitURI(uri),
              !parts.user.isEmpty,
              let password = parts.password, !password.isEmpty
        else {
            return nil
        }
        let tag = cleanTag(parts.fragment, fallback: "tuic-\(fallbackIndex)")
        let sni = (parts.query["sni"]?.isEmpty == false ? parts.query["sni"]! : parts.host)
        let congestion = parts.query["congestion_control"] ?? "bbr"

        var tlsObj: [String: JSONValue] = [
            "enabled": .bool(true),
            "server_name": .string(sni)
        ]
        if let alpn = parts.query["alpn"], !alpn.isEmpty {
            tlsObj["alpn"] = .array(alpn.split(separator: ",").map { .string(String($0)) })
        }

        var outbound: [String: JSONValue] = [
            "type": .string("tuic"),
            "tag": .string(tag),
            "server": .string(parts.host),
            "server_port": .int(parts.port),
            "uuid": .string(parts.user),
            "password": .string(password),
            "congestion_control": .string(congestion),
            "tls": .object(tlsObj)
        ]

        if case .object(let clean) = JSONValue.object(outbound).strippingTLSInsecure() {
            outbound = clean
        }

        return SingBoxParsedNode(
            tag: tag,
            protocolType: "tuic",
            server: parts.host,
            serverPort: parts.port,
            transport: .udp,
            outboundJSON: outbound
        )
    }

    // MARK: - Helpers

    internal static func deduplicateTags(_ nodes: [SingBoxParsedNode]) -> [SingBoxParsedNode] {
        var usedLowerTags: Set<String> = Self.reservedOutboundTags
        var result: [SingBoxParsedNode] = []
        result.reserveCapacity(nodes.count)

        for node in nodes {
            let base = node.tag
            let baseLower = base.lowercased()
            if !usedLowerTags.contains(baseLower) {
                usedLowerTags.insert(baseLower)
                result.append(node)
            } else {
                var suffix = 2
                var uniqueTag = "\(base)-\(suffix)"
                while usedLowerTags.contains(uniqueTag.lowercased()) {
                    suffix += 1
                    uniqueTag = "\(base)-\(suffix)"
                }
                usedLowerTags.insert(uniqueTag.lowercased())

                var obj = node.outboundJSON
                obj["tag"] = .string(uniqueTag)
                result.append(
                    SingBoxParsedNode(
                        tag: uniqueTag,
                        protocolType: node.protocolType,
                        server: node.server,
                        serverPort: node.serverPort,
                        transport: node.transport,
                        outboundJSON: obj
                    )
                )
            }
        }
        return result
    }

    private static func decodeFlexibleBase64(_ input: String) -> String? {
        guard let data = decodeFlexibleBase64Data(input) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func decodeFlexibleBase64Data(_ input: String) -> Data? {
        var s = input
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: " ", with: "")
        guard !s.isEmpty else { return nil }
        let rem = s.count % 4
        if rem == 1 { return nil }
        if rem > 0 {
            s += String(repeating: "=", count: 4 - rem)
        }
        return Data(base64Encoded: s)
    }

    private static func decodeHex(_ hex: String) -> [UInt8]? {
        guard hex.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            bytes.append(byte)
            idx = next
        }
        return bytes
    }
}
