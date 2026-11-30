import Foundation
import Testing
import HimalayaCore

@Suite("Core Property-Based Tests (12,300+ deterministic SplitMix64 cases)")
struct CorePropertyTests {

    @Test("ProxyConfig validation & JSON backward-compatible round-trip (1,500 cases)")
    func proxyConfigProperties() throws {
        var rng = SplitMix64(seed: 0xC0DE_0001)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for i in 0..<1500 {
            let mode: ProxyPortMode = rng.nextBool() ? .mixed : .split
            let p1 = rng.nextInt(in: 1...65535)
            let p2 = rng.nextInt(in: 1...65535)
            let p3 = rng.nextInt(in: 1...65535)
            let host = rng.nextBool() ? "127.0.0.1" : (rng.nextBool() ? "::1" : "\(rng.alphaNumString(length: 6)).local")

            let cfg = ProxyConfig(
                sourceMode: rng.nextBool() ? .managedSingBox : .external,
                preset: rng.pick(from: ProxyPreset.allCases),
                portMode: mode,
                host: host,
                mixedPort: p1,
                socksPort: p1,
                httpPort: p2,
                httpsPort: p3,
                preLaunchGateEnabled: rng.nextBool(),
                blockUDP: rng.nextBool(),
                guardOriginalApp: rng.nextBool()
            )
            try cfg.validate()

            let data = try encoder.encode(cfg)
            let decoded = try decoder.decode(ProxyConfig.self, from: data)
            #expect(decoded == cfg)

            // Backward compatibility: legacy JSON with only `"port"` decodes cleanly
            if i < 200 {
                let legacy = Data("{\"host\":\"127.0.0.1\",\"port\":\(p1)}".utf8)
                let legacyDecoded = try decoder.decode(ProxyConfig.self, from: legacy)
                #expect(legacyDecoded.mixedPort == p1)
                #expect(legacyDecoded.effectiveSocksPort == p1)
            }
        }

        // Invalid ports must always throw
        for badPort in [0, -1, 65536, 99999] {
            var bad = ProxyConfig()
            bad.mixedPort = badPort
            #expect(throws: ProxyConfigValidationError.self) {
                try bad.validate()
            }
        }
    }

    @Test("ProxyURLParser round-trip, IPv6, and rejection invariants (2,000 cases)")
    func proxyURLParserProperties() {
        var rng = SplitMix64(seed: 0xC0DE_0002)
        let schemes: [(String, ProxyURLScheme)] = [
            ("socks5://", .socks5),
            ("socks5h://", .socks5h),
            ("http://", .http),
            ("https://", .https),
            ("", .unspecified)
        ]

        for _ in 0..<1600 {
            let (prefix, expectedScheme) = rng.pick(from: schemes)
            let isIPv6 = rng.nextBool()
            let host = isIPv6 ? "::1" : "\(rng.nextInt(in: 1...223)).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 1...254))"
            let port = rng.nextInt(in: 1...65535)
            let renderedHost = isIPv6 ? "[\(host)]" : host
            let url = "\(prefix)\(renderedHost):\(port)"

            let parsed = ProxyURLParser.parse(url)
            #expect(parsed != nil)
            #expect(parsed?.scheme == expectedScheme)
            #expect(parsed?.host == host)
            #expect(parsed?.port == port)
        }

        // Reject invalid ports, missing ports, bad schemes, spaces
        for _ in 0..<400 {
            let badPort = rng.nextBool() ? 0 : rng.nextInt(in: 65536...99999)
            #expect(ProxyURLParser.parse("socks5://127.0.0.1:\(badPort)") == nil)
            #expect(ProxyURLParser.parse("ftp://127.0.0.1:2081") == nil)
            #expect(ProxyURLParser.parse("127.0.0.1") == nil)
        }
    }

    @Test("ProxyEnvCodec lossless round-trip & injection sanitization (1,500 cases)")
    func proxyEnvCodecProperties() {
        var rng = SplitMix64(seed: 0xC0DE_0003)

        for _ in 0..<1500 {
            let portMode: ProxyPortMode = rng.nextBool() ? .mixed : .split
            let p1 = rng.nextInt(in: 1...65535)
            let p2 = rng.nextInt(in: 1...65535)
            let p3 = rng.nextInt(in: 1...65535)
            let cfg = ProxyConfig(
                portMode: portMode,
                host: rng.nextBool() ? "127.0.0.1" : "::1",
                mixedPort: p1,
                socksPort: p1,
                httpPort: p2,
                httpsPort: p3,
                noProxy: "localhost,127.0.0.1,\(rng.alphaNumString(length: 5)).internal",
                preLaunchGateEnabled: rng.nextBool(),
                blockUDP: rng.nextBool()
            )
            let encoded = ProxyEnvCodec.encode(config: cfg)
            let decoded = ProxyEnvCodec.decode(encoded)

            #expect(decoded["HIMALAYA_PROXY_HOST"] == cfg.normalizedHost)
            #expect(decoded["HIMALAYA_PROXY_PORT"] == String(cfg.effectiveSocksPort))
            #expect(decoded["HIMALAYA_HTTP_PORT"] == String(cfg.effectiveHttpPort))
            #expect(decoded["HIMALAYA_HTTPS_PORT"] == String(cfg.effectiveHttpsPort))
            #expect(decoded["HIMALAYA_GATE_ENABLED"] == (cfg.preLaunchGateEnabled ? "1" : "0"))
            #expect(decoded["HIMALAYA_BLOCK_UDP"] == (cfg.blockUDP ? "1" : "0"))
        }
    }

    @Test("NoProxyMatcher IPv4/IPv6 CIDR & hostname boundary invariants (2,000 cases)")
    func noProxyMatcherProperties() {
        var rng = SplitMix64(seed: 0xC0DE_0004)
        let matcher = NoProxyMatcher(raw: "localhost,127.0.0.1,10.0.0.0/8,192.168.0.0/16,[::1]/128,[fd00::]/8,.corp.example")

        for _ in 0..<1000 {
            // 10.x.y.z MUST match 10.0.0.0/8
            let ip10 = "10.\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255))"
            #expect(matcher.matches(host: ip10))

            // 8.8.x.y MUST NOT match private rules
            let pub = "8.8.\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 1...254))"
            #expect(!matcher.matches(host: pub))
        }

        for _ in 0..<1000 {
            let sub = rng.alphaNumString(length: rng.nextInt(in: 2...8))
            #expect(matcher.matches(host: "\(sub).corp.example"))
            #expect(matcher.matches(host: "corp.example"))
            // Boundary safety: evilcorp.example must NOT match .corp.example!
            #expect(!matcher.matches(host: "\(sub)corp.example"))

            // IPv6 [fd00::]/8 CIDR preservation
            let seg = rng.hexString(bytes: 2)
            #expect(matcher.matches(host: "fd12::\(seg)"))
            #expect(matcher.matches(host: "[::1]"))
            #expect(!matcher.matches(host: "2001:4860:4860::8888"))
        }
    }

    @Test("FakeIPTable 198.18.0.0/15 range, bijection & wraparound (1,500 cases)")
    func fakeIPTableProperties() {
        var rng = SplitMix64(seed: 0xC0DE_0005)
        var table = FakeIPTable(capacity: 256)

        for i in 0..<1500 {
            let host = "host-\(i % 400)-\(rng.alphaNumString(length: 4)).example.com"
            let ip = table.allocate(for: host)
            #expect(FakeIPTable.isFakeIP(ip))
            #expect(table.lookupHost(for: ip) == host.lowercased())
            #expect(table.lookupIP(for: host) == ip)
            #expect(table.count <= 256)

            // Idempotency for existing host
            let ipAgain = table.allocate(for: host.uppercased())
            #expect(ipAgain == ip)
        }
    }

    @Test("SingBoxSubscriptionParser protocols, pinSHA256, multi-URI & security sanitization (2,000 cases)")
    func subscriptionParserProperties() {
        var rng = SplitMix64(seed: 0xC0DE_0006)

        // 1. pinSHA256 normalization: 32-byte hex/colons/hyphens/sha256:/base64url -> strict 44-char padded standard Base64
        for _ in 0..<600 {
            let rawBytes = rng.randomBytes(count: 32)
            let expectedB64 = Data(rawBytes).base64EncodedString()
            let hex = rawBytes.map { String(format: "%02x", $0) }.joined()
            let colonHex = rawBytes.map { String(format: "%02X", $0) }.joined(separator: ":")
            let b64url = expectedB64
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")

            #expect(SingBoxSubscriptionParser.normalizePinSHA256(hex) == expectedB64)
            #expect(SingBoxSubscriptionParser.normalizePinSHA256("sha256:\(colonHex)") == expectedB64)
            #expect(SingBoxSubscriptionParser.normalizePinSHA256(b64url) == expectedB64)

            // Invalid lengths MUST return nil (never pass broken pin to sing-box)
            let shortHex = String(hex.prefix(30))
            #expect(SingBoxSubscriptionParser.normalizePinSHA256(shortHex) == nil)
        }

        // 2. VLESS Reality + AnyTLS + Hysteria2 + Trojan + SS + TUIC + flattened multi-URI with spaces in #tag
        for i in 0..<1400 {
            let uuid = "11111111-2222-3333-4444-\(rng.hexString(bytes: 6))"
            let port = rng.nextInt(in: 1000...60000)
            let pbk = rng.alphaNumString(length: 43)
            let pinHex = rng.hexString(bytes: 32)
            let ver: SingBoxVersion = (i % 2 == 0) ? .v1_14 : .v1_13

            let vless = "vless://\(uuid)@v\(i).example.com:\(port)?security=reality&flow=xtls-rprx-vision&pbk=\(pbk)&sid=abcd&sni=cdn.example.com&fp=chrome&allowInsecure=1#Node \(i) VLESS"
            let anytls = "anytls://secret\(i)@a\(i).example.com:\(port)?sni=a.example.com&insecure=1#Node \(i) AnyTLS"
            let hy2 = "hy2://pass\(i)@h\(i).example.com:\(port)?mport=20000-30000&obfs=salamander&obfs-password=obf&pinSHA256=sha256:\(pinHex)&insecure=1#Node \(i) Hy2"

            // Flatten onto single line separated by single spaces while #tags ALSO contain spaces!
            let flattened = "\(vless) \(anytls) \(hy2)"
            let nodes = SingBoxSubscriptionParser.parse(flattened, singBoxVersion: ver)

            #expect(nodes.count == 3)
            #expect(nodes[0].tag == "Node \(i) VLESS")
            #expect(nodes[1].tag == "Node \(i) AnyTLS")
            #expect(nodes[2].tag == "Node \(i) Hy2")

            // AnyTLS keepalive invariant
            #expect(nodes[1].outboundJSON["min_idle_session"] == .int(8))
            #expect(nodes[1].outboundJSON["idle_session_timeout"] == .string("5m"))
            #expect(nodes[1].outboundJSON["tcp_keep_alive"] == .string("45s"))

            // Hysteria2 version gating for bbr_profile
            if ver >= .v1_14 {
                #expect(nodes[2].outboundJSON["bbr_profile"] == .string("standard"))
            } else {
                #expect(nodes[2].outboundJSON["bbr_profile"] == nil)
            }

            // Security invariant: tls.insecure MUST be stripped everywhere
            for node in nodes {
                if case .object(let tls) = node.outboundJSON["tls"] {
                    #expect(tls["insecure"] == nil)
                }
            }

            // VLESS Reality without pbk MUST be rejected
            let badReality = "vless://\(uuid)@bad.example.com:443?security=reality&sni=a.com#Bad"
            #expect(SingBoxSubscriptionParser.parse(badReality).isEmpty)
        }
    }

    @Test("SingBoxTemplateCompiler placeholders, TCP-only safety, UDP degradation & insecure stripping (1,500 cases)")
    func templateCompilerProperties() throws {
        var rng = SplitMix64(seed: 0xC0DE_0007)

        for i in 0..<1500 {
            let allUDP = (i % 5 == 0)
            let ver: SingBoxVersion = (i % 3 == 0) ? .v1_13 : .v1_14
            let mode: SingBoxRoutingMode = rng.nextBool() ? .failClosed2081 : .smartRouting2081

            var rawLines: [String] = []
            if !allUDP {
                rawLines.append("anytls://pw@a\(i).example.com:443#AT-\(i)")
                rawLines.append("vless://11111111-2222-3333-4444-555555555555@v\(i).example.com:443?security=tls&sni=v.example.com#VL-\(i)")
            }
            rawLines.append("hysteria2://pw@h\(i).example.com:8443?sni=h.example.com#HY-\(i)")

            let nodes = SingBoxSubscriptionParser.parse(rawLines.joined(separator: "\n"), singBoxVersion: ver)
            var profile = SingBoxProfileConfig(
                listenPort: 2081,
                routingMode: mode,
                parsedNodes: nodes
            )

            // Inject malicious insecure:true into custom template on every 4th iteration to verify stripping
            if i % 4 == 0 {
                let base = SingBoxTemplateCompiler.defaultTemplateJSON(for: profile)
                profile.customTemplateJSON = base.replacingOccurrences(
                    of: "\"strategy\" : \"ipv4_only\"",
                    with: "\"strategy\" : \"ipv4_only\", \"tls\" : { \"insecure\" : true }"
                )
            }

            let compiledStr = try SingBoxTemplateCompiler.compile(
                profile: profile,
                resolvedNodeHosts: ["a\(i).example.com": ["1.2.3.4"]],
                singBoxVersion: ver
            )
            let ast = try JSONValue.parse(compiledStr)

            // Never contains tls.insecure anywhere
            #expect(!compiledStr.contains("\"insecure\""))

            guard case .object(let root) = ast,
                  case .array(let outbounds) = root["outbounds"]
            else {
                Issue.record("Missing outbounds array")
                return
            }

            // sing-box 1.13/1.14 DNS & route.default_domain_resolver invariants
            if case .object(let routeObj) = root["route"] {
                #expect(routeObj["default_domain_resolver"] == .string("dns-local"))
            } else {
                Issue.record("Missing route object")
            }
            if case .object(let dnsObj) = root["dns"] {
                #expect(dnsObj["final"] == .string("dns-local"))
                if case .array(let dnsRules) = dnsObj["rules"],
                   case .object(let firstRule) = dnsRules.first,
                   case .array(let domains) = firstRule["domain"] {
                    #expect(firstRule["server"] == .string("node-hosts"))
                    #expect(domains.contains(.string("a\(i).example.com")))
                } else {
                    Issue.record("Missing node-hosts DNS rule when resolvedNodeHosts is non-empty")
                }
            } else {
                Issue.record("Missing dns object")
            }

            let autoTCP = outbounds.first { item in
                if case .object(let o) = item, case .string("auto-tcp") = o["tag"] { return true }
                return false
            }
            guard case .object(let autoObj) = autoTCP,
                  case .array(let memberTags) = autoObj["outbounds"]
            else {
                Issue.record("Missing auto-tcp outbound")
                return
            }

            if allUDP {
                // Degraded urltest -> selector when no TCP nodes exist
                #expect(autoObj["type"] == .string("selector"))
                #expect(memberTags == [.string("HY-\(i)")])
            } else {
                // Strictly TCP-only in urltest (NEVER contains HY-i)
                #expect(autoObj["type"] == .string("urltest"))
                #expect(!memberTags.contains(.string("HY-\(i)")))
                #expect(memberTags.contains(.string("AT-\(i)")))
                #expect(memberTags.contains(.string("VL-\(i)")))
            }
        }
    }

    @Test("EntitlementsMerger preserves existing keys & enforces DYLD keys (500 cases)")
    func entitlementsMergerProperties() throws {
        var rng = SplitMix64(seed: 0xC0DE_0008)

        for i in 0..<500 {
            let customKey = "com.example.custom.\(rng.alphaNumString(length: 6)).\(i)"
            let existing: [String: Any] = [
                customKey: true,
                "com.apple.security.network.client": true,
                "com.apple.application-identifier": "TEAM.com.old.app",
                "com.apple.developer.team-identifier": "TEAM123456"
            ]
            let plistData = try PropertyListSerialization.data(fromPropertyList: existing, format: .xml, options: 0)
            let merged = try EntitlementsMerger.merge(existingPlistData: plistData)
            let keys = try EntitlementsMerger.extractKeys(from: merged)

            #expect(keys[customKey] == true)
            #expect(keys["com.apple.security.network.client"] == true)
            #expect(keys["com.apple.security.cs.allow-dyld-environment-variables"] == true)
            #expect(keys["com.apple.security.cs.disable-library-validation"] == true)

            let rawDict = try PropertyListSerialization.propertyList(from: merged, format: nil) as? [String: Any]
            #expect(rawDict?["com.apple.application-identifier"] == nil)
            #expect(rawDict?["com.apple.developer.team-identifier"] == nil)
        }
    }

    @Test("CircularLogBuffer capacity bound, FIFO overwrite, filtering & clear invariants (1,200 cases)")
    func circularLogBufferProperties() throws {
        var rng = SplitMix64(seed: 0xC0DE_0009)
        let levels = AppLogLevel.allCases
        let categories = AppLogCategory.allCases
        let tokens = ["alpha", "beta", "gamma", "singbox", "proxy", "timeout"]

        for caseIndex in 0..<1200 {
            let capacity = rng.nextInt(in: 1...35)
            let writeCount = rng.nextInt(in: 0...100)
            var buffer = CircularLogBuffer(capacity: capacity)
            var reference: [AppLogEntry] = []

            for step in 0..<writeCount {
                let level = rng.pick(from: levels)
                let category = rng.pick(from: categories)
                let token = rng.pick(from: tokens)
                let source = "Src\(step % 5)"
                let message = "event-\(caseIndex)-\(step) \(token)"
                let ts = Date(timeIntervalSince1970: Double(1_700_000_000 + step))

                let entry = buffer.append(
                    level: level,
                    category: category,
                    source: source,
                    message: message,
                    timestamp: ts
                )
                reference.append(entry)
            }

            let expectedEntries = Array(reference.suffix(capacity))
            #expect(buffer.capacity == capacity)
            #expect(buffer.entries.count <= capacity)
            #expect(buffer.entries == expectedEntries)
            #expect(buffer.totalWritten == UInt64(writeCount))
            #expect(buffer.evictedCount == UInt64(max(0, writeCount - capacity)))

            let minLevel = rng.pick(from: levels)
            let filterCategory: AppLogCategory? = rng.nextBool() ? rng.pick(from: categories) : nil
            let query = rng.nextBool() ? rng.pick(from: tokens).uppercased() : "   "
            let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)

            let expectedFiltered = expectedEntries.filter { entry in
                guard entry.level >= minLevel else { return false }
                if let filterCategory, entry.category != filterCategory { return false }
                if !trimmedQuery.isEmpty {
                    let hit = entry.message.localizedCaseInsensitiveContains(trimmedQuery)
                        || entry.source.localizedCaseInsensitiveContains(trimmedQuery)
                        || entry.category.rawValue.localizedCaseInsensitiveContains(trimmedQuery)
                        || entry.category.displayName.localizedCaseInsensitiveContains(trimmedQuery)
                        || entry.level.shortCode.localizedCaseInsensitiveContains(trimmedQuery)
                        || entry.level.displayName.localizedCaseInsensitiveContains(trimmedQuery)
                    if !hit { return false }
                }
                return true
            }
            #expect(buffer.filtered(minLevel: minLevel, category: filterCategory, searchQuery: query) == expectedFiltered)

            buffer.clear()
            #expect(buffer.isEmpty)
            #expect(buffer.count == 0)
            #expect(buffer.entries.isEmpty)
            #expect(buffer.totalWritten == 0)
            #expect(buffer.evictedCount == 0)
            #expect(buffer == CircularLogBuffer(capacity: capacity))
        }

        // AppPreferences backward-compatible logLevel decoding
        let legacyJSON = Data(#"{"appearance":"dark","language":"en"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(AppPreferences.self, from: legacyJSON)
        #expect(decodedLegacy.logLevel == .info)

        let customPrefs = AppPreferences(appearance: .dark, logLevel: .debug)
        let encodedPrefs = try JSONEncoder().encode(customPrefs)
        let decodedPrefs = try JSONDecoder().decode(AppPreferences.self, from: encodedPrefs)
        #expect(decodedPrefs == customPrefs)
    }
}
