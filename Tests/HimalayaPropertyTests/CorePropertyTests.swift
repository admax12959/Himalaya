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
                probeMode: rng.pick(from: ProxyProbeMode.allCases),
                preLaunchGateEnabled: rng.nextBool(),
                blockUDP: rng.nextBool(),
                guardOriginalApp: rng.nextBool()
            )
            try cfg.validate()

            let data = try encoder.encode(cfg)
            let decoded = try decoder.decode(ProxyConfig.self, from: data)
            #expect(decoded == cfg)

            // Backward compatibility: legacy JSON with only `"port"` and no `"probeMode"` decodes cleanly
            if i < 200 {
                let legacy = Data("{\"host\":\"127.0.0.1\",\"port\":\(p1)}".utf8)
                let legacyDecoded = try decoder.decode(ProxyConfig.self, from: legacy)
                #expect(legacyDecoded.mixedPort == p1)
                #expect(legacyDecoded.effectiveSocksPort == p1)
                #expect(legacyDecoded.probeMode == .manual)
            }
        }

        // Explicit ProxyProbeMode Codable round-trip & missing-key default (.manual)
        for mode in ProxyProbeMode.allCases {
            let modeData = try encoder.encode(mode)
            let decodedMode = try decoder.decode(ProxyProbeMode.self, from: modeData)
            #expect(decodedMode == mode)

            var cfg = ProxyConfig(sourceMode: .external, probeMode: mode)
            cfg.mixedPort = 7897
            let cfgData = try encoder.encode(cfg)
            let decodedCfg = try decoder.decode(ProxyConfig.self, from: cfgData)
            #expect(decodedCfg.probeMode == mode)
            #expect(decodedCfg == cfg)
        }
        let missingProbeModeJSON = Data(#"{"sourceMode":"external","host":"127.0.0.1","mixedPort":7897}"#.utf8)
        let missingProbeModeDecoded = try decoder.decode(ProxyConfig.self, from: missingProbeModeJSON)
        #expect(missingProbeModeDecoded.sourceMode == .external)
        #expect(missingProbeModeDecoded.mixedPort == 7897)
        #expect(missingProbeModeDecoded.probeMode == .manual)

        // Invalid ports must always throw
        for badPort in [0, -1, 65536, 99999] {
            var bad = ProxyConfig()
            bad.mixedPort = badPort
            #expect(throws: ProxyConfigValidationError.self) {
                try bad.validate()
            }
        }
    }

    @Test("ProxyConfig preserves external profile across managedSingBox switches and JSON persistence")
    func proxyConfigExternalProfilePreservation() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        // 1. Canonical scenario: external custom split-port config -> syncManagedSingBox(2081) -> JSON -> restore
        var cfg = ProxyConfig(
            sourceMode: .external,
            preset: .custom,
            portMode: .split,
            host: "192.168.31.123",
            mixedPort: 7890,
            socksPort: 7891,
            httpPort: 7892,
            httpsPort: 7893
        )
        let expectedSnapshot = ExternalProxyProfile(
            preset: .custom,
            portMode: .split,
            host: "192.168.31.123",
            mixedPort: 7890,
            socksPort: 7891,
            httpPort: 7892,
            httpsPort: 7893
        )

        cfg.syncManagedSingBox(port: 2081)
        #expect(cfg.sourceMode == .managedSingBox)
        #expect(cfg.preset == .singBox)
        #expect(cfg.portMode == .mixed)
        #expect(cfg.host == "127.0.0.1")
        #expect(cfg.mixedPort == 2081)
        #expect(cfg.socksPort == 2081)
        #expect(cfg.httpPort == 2081)
        #expect(cfg.httpsPort == 2081)
        #expect(cfg.savedExternalProfile == expectedSnapshot)

        // Repeated syncManagedSingBox while already in .managedSingBox MUST NOT clobber savedExternalProfile
        cfg.syncManagedSingBox(port: 2082)
        #expect(cfg.mixedPort == 2082)
        #expect(cfg.savedExternalProfile == expectedSnapshot)

        // Survives JSON encode/decode (app restart while in managedSingBox mode)
        let encoded = try encoder.encode(cfg)
        var decoded = try decoder.decode(ProxyConfig.self, from: encoded)
        #expect(decoded == cfg)
        #expect(decoded.savedExternalProfile == expectedSnapshot)

        // Restore brings back 100% of external fields losslessly
        decoded.restoreExternalProfile()
        #expect(decoded.sourceMode == .external)
        #expect(decoded.preset == .custom)
        #expect(decoded.portMode == .split)
        #expect(decoded.host == "192.168.31.123")
        #expect(decoded.mixedPort == 7890)
        #expect(decoded.socksPort == 7891)
        #expect(decoded.httpPort == 7892)
        #expect(decoded.httpsPort == 7893)

        // Invalid intermediate external state MUST NOT clobber an existing valid savedExternalProfile
        decoded.host = ""
        decoded.syncManagedSingBox(port: 2081)
        #expect(decoded.sourceMode == .managedSingBox)
        #expect(decoded.savedExternalProfile == expectedSnapshot)
        decoded.restoreExternalProfile()
        #expect(decoded.sourceMode == .external)
        #expect(decoded.currentExternalProfileSnapshot() == expectedSnapshot)

        decoded.host = "bad host/path"
        decoded.socksPort = 0
        decoded.syncManagedSingBox(port: 2081)
        #expect(decoded.savedExternalProfile == expectedSnapshot)
        decoded.restoreExternalProfile()
        #expect(decoded.currentExternalProfileSnapshot() == expectedSnapshot)

        // 2. Backward compatibility: legacy JSON without savedExternalProfile decodes nil and keeps fields on restore
        let legacyJSON = Data(#"{"sourceMode":"managedSingBox","host":"127.0.0.1","mixedPort":2081}"#.utf8)
        var legacyDecoded = try decoder.decode(ProxyConfig.self, from: legacyJSON)
        #expect(legacyDecoded.savedExternalProfile == nil)
        legacyDecoded.restoreExternalProfile()
        #expect(legacyDecoded.sourceMode == .external)
        #expect(legacyDecoded.host == "127.0.0.1")
        #expect(legacyDecoded.mixedPort == 2081)

        // 3. Property-based lossless round-trip across 200 randomized external profiles
        var rng = SplitMix64(seed: 0xC0DE_0010)
        for _ in 0..<200 {
            let preset = rng.pick(from: ProxyPreset.allCases)
            let portMode: ProxyPortMode = rng.nextBool() ? .mixed : .split
            let host = rng.nextBool() ? "192.168.\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 1...254))" : "::1"
            let mixed = rng.nextInt(in: 1024...65535)
            let socks = rng.nextInt(in: 1024...65535)
            let http = rng.nextInt(in: 1024...65535)
            let https = rng.nextInt(in: 1024...65535)
            let managedPort = rng.nextInt(in: 2000...2099)

            var original = ProxyConfig(
                sourceMode: .external,
                preset: preset,
                portMode: portMode,
                host: host,
                mixedPort: mixed,
                socksPort: socks,
                httpPort: http,
                httpsPort: https
            )
            let expected = original.currentExternalProfileSnapshot()

            original.syncManagedSingBox(port: managedPort)
            original.syncManagedSingBox(port: managedPort + 1)
            let data = try encoder.encode(original)
            var restored = try decoder.decode(ProxyConfig.self, from: data)
            restored.restoreExternalProfile()

            #expect(restored.sourceMode == .external)
            #expect(restored.currentExternalProfileSnapshot() == expected)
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
                #expect(dnsObj["final"] == .string("dns-remote"))
                if case .array(let servers) = dnsObj["servers"] {
                    let hasRemote = servers.contains { srv in
                        guard case .object(let s) = srv else { return false }
                        return s["tag"] == .string("dns-remote")
                            && s["type"] == .string("https")
                            && s["server"] == .string("1.1.1.1")
                            && s["server_port"] == .int(443)
                            && s["path"] == .string("/dns-query")
                            && s["detour"] == .string("proxy")
                    }
                    let hasLocal = servers.contains { srv in
                        guard case .object(let s) = srv else { return false }
                        return s["tag"] == .string("dns-local") && s["type"] == .string("local")
                    }
                    #expect(hasRemote)
                    #expect(hasLocal)
                } else {
                    Issue.record("Missing dns.servers array")
                }
                if case .array(let dnsRules) = dnsObj["rules"],
                   case .object(let firstRule) = dnsRules.first,
                   case .array(let domains) = firstRule["domain"] {
                    #expect(firstRule["server"] == .string("node-hosts"))
                    #expect(domains.contains(.string("a\(i).example.com")))
                    if mode == .smartRouting2081 {
                        let hasCNRule = dnsRules.contains { rule in
                            guard case .object(let r) = rule,
                                  case .array(let rs) = r["rule_set"] else { return false }
                            return rs.contains(.string("geosite-cn")) && r["server"] == .string("dns-local")
                        }
                        #expect(hasCNRule)
                    }
                } else {
                    Issue.record("Missing node-hosts DNS rule when resolvedNodeHosts is non-empty")
                }
            } else {
                Issue.record("Missing dns object")
            }

            let proxyOutbound = outbounds.first { item in
                if case .object(let o) = item, case .string("proxy") = o["tag"] { return true }
                return false
            }
            let autoTCP = outbounds.first { item in
                if case .object(let o) = item, case .string("auto-tcp") = o["tag"] { return true }
                return false
            }
            let autoAll = outbounds.first { item in
                if case .object(let o) = item, case .string("auto-all") = o["tag"] { return true }
                return false
            }

            guard case .object(let proxyObj) = proxyOutbound,
                  case .array(let proxyMembers) = proxyObj["outbounds"],
                  case .object(let autoAllObj) = autoAll,
                  case .array(let autoAllMembers) = autoAllObj["outbounds"]
            else {
                Issue.record("Missing proxy or auto-all outbound")
                return
            }

            #expect(autoAllObj["type"] == .string("urltest"))
            #expect(autoAllMembers.contains(.string("HY-\(i)")))
            #expect(proxyMembers.contains(.string("auto-all")))

            if allUDP {
                // Empty TCP urltest is pruned; proxy defaults to auto-all covering all UDP nodes
                #expect(autoTCP == nil)
                #expect(!proxyMembers.contains(.string("auto-tcp")))
                #expect(autoAllMembers == [.string("HY-\(i)")])
                #expect(proxyObj["default"] == .string("auto-all"))
            } else {
                guard case .object(let autoObj) = autoTCP,
                      case .array(let memberTags) = autoObj["outbounds"]
                else {
                    Issue.record("Missing auto-tcp outbound for mixed subscription")
                    return
                }
                // Strictly TCP-only in auto-tcp urltest (NEVER contains HY-i), while auto-all has all nodes
                #expect(autoObj["type"] == .string("urltest"))
                #expect(!memberTags.contains(.string("HY-\(i)")))
                #expect(memberTags.contains(.string("AT-\(i)")))
                #expect(memberTags.contains(.string("VL-\(i)")))
                #expect(autoAllMembers.contains(.string("AT-\(i)")))
                #expect(autoAllMembers.contains(.string("VL-\(i)")))
                #expect(proxyMembers.contains(.string("auto-tcp")))
                #expect(proxyObj["default"] == .string("auto-tcp"))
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

    @Test("NoProxyMatcher unwraps IPv4-mapped IPv6 against IPv4 literals & CIDRs")
    func noProxyMatcherIPv4MappedIPv6() {
        let matcher = NoProxyMatcher(raw: "127.0.0.1,10.0.0.0/8,192.168.0.0/16,[::1]/128")

        // Dotted-quad and pure-hex IPv4-mapped IPv6 forms
        #expect(matcher.matches(host: "::ffff:192.168.1.5"))
        #expect(matcher.matches(host: "::ffff:192.168.1.1"))
        #expect(matcher.matches(host: "::ffff:127.0.0.1"))
        #expect(matcher.matches(host: "::ffff:c0a8:0101"))
        #expect(matcher.matches(host: "[::FFFF:10.24.0.9]"))
        #expect(matcher.matches(host: "0:0:0:0:0:ffff:192.168.99.2"))

        // Non-matching public IPv4-mapped IPv6 must NOT match private IPv4 rules
        #expect(!matcher.matches(host: "::ffff:8.8.8.8"))
        #expect(!matcher.matches(host: "::ffff:0101:0101"))

        // Regular IPv6 ::1 still matches [::1]/128 and does NOT unwrap as IPv4
        #expect(matcher.matches(host: "::1"))
        let ipv4OnlyMatcher = NoProxyMatcher(raw: "127.0.0.1,0.0.0.0/8")
        #expect(!ipv4OnlyMatcher.matches(host: "::1"))
        #expect(ipv4OnlyMatcher.matches(host: "::ffff:127.0.0.1"))
    }

    @Test("ProxyEnvCodec pure SOCKS5 zero HTTP/HTTPS port compatibility & sanitization")
    func proxyEnvCodecPureSocks5AndSanitization() {
        let pureSocks = ProxyConfig(
            portMode: .split,
            host: "127.0.0.1",
            mixedPort: 2081,
            socksPort: 1080,
            httpPort: 0,
            httpsPort: 0,
            noProxy: "localhost,\"bad\"\n127.0.0.1"
        )
        let encoded = ProxyEnvCodec.encode(config: pureSocks)
        let decoded = ProxyEnvCodec.decode(encoded)

        #expect(decoded["HIMALAYA_PROXY_PORT"] == "1080")
        #expect(decoded["HIMALAYA_HTTP_PORT"] == "0")
        #expect(decoded["HIMALAYA_HTTPS_PORT"] == "0")
        #expect(decoded["ALL_PROXY"] == "socks5h://127.0.0.1:1080")
        #expect(decoded["HTTP_PROXY"] == nil)
        #expect(decoded["HTTPS_PROXY"] == nil)
        #expect(decoded["HIMALAYA_NO_PROXY"] == "localhost,bad127.0.0.1")
    }

    @Test("SingBoxSubscriptionParser colon passwords, SS /?plugin, WS ?ed=2048 & reserved tag avoidance")
    func subscriptionParserHardeningCases() {
        // 1. Passwords containing colons in AnyTLS / Hysteria2 / Trojan
        let colonURIs = """
        anytls://user:sec:ret@anytls.example.com:443?sni=anytls.example.com#AT-Colon
        hysteria2://hy2user:p:a:s:s@hy2.example.com:8443?sni=hy2.example.com#HY-Colon
        trojan://tr%3Auser:tr:pass@trojan.example.com:443?sni=trojan.example.com#TR-Colon
        """
        let colonNodes = SingBoxSubscriptionParser.parse(colonURIs, singBoxVersion: .v1_14)
        #expect(colonNodes.count == 3)
        #expect(colonNodes[0].outboundJSON["password"] == .string("user:sec:ret"))
        #expect(colonNodes[1].outboundJSON["password"] == .string("hy2user:p:a:s:s"))
        #expect(colonNodes[2].outboundJSON["password"] == .string("tr:user:tr:pass"))

        // 2. SIP002 Shadowsocks with trailing / before ?plugin= (including Base64 containing '/' and IPv6 host)
        // "aes-256-gcm:a?b/c" base64 = "YWVzLTI1Ni1nY206YT9iL2M="
        let ssURIs = """
        ss://YWVzLTI1Ni1nY206c3NwYXNz@ss.example.com:8388/?plugin=v2ray-plugin%3Btls#SS-Plugin
        ss://YWVzLTI1Ni1nY206YT9iL2M=@[2001:db8::1]:8388/?plugin=obfs-local#SS-IPv6-Plugin
        """
        let ssNodes = SingBoxSubscriptionParser.parse(ssURIs)
        #expect(ssNodes.count == 2)
        #expect(ssNodes[0].server == "ss.example.com")
        #expect(ssNodes[0].serverPort == 8388)
        #expect(ssNodes[0].outboundJSON["method"] == .string("aes-256-gcm"))
        #expect(ssNodes[0].outboundJSON["password"] == .string("sspass"))
        #expect(ssNodes[1].server == "2001:db8::1")
        #expect(ssNodes[1].serverPort == 8388)
        #expect(ssNodes[1].outboundJSON["password"] == .string("a?b/c"))

        // 3. WebSocket Early Data (?ed=2048) on VLESS & Trojan
        let wsURIs = """
        vless://11111111-2222-3333-4444-555555555555@ws1.example.com:443?security=tls&type=ws&host=ws1.example.com&path=%2Fws%3Fed%3D2048#VL-WS-ED
        trojan://pw@ws2.example.com:443?type=ws&host=ws2.example.com&path=%2Fchat%3Ffoo%3Dbar%26ed%3D2560#TR-WS-ED
        """
        let wsNodes = SingBoxSubscriptionParser.parse(wsURIs)
        #expect(wsNodes.count == 2)
        if case .object(let t1) = wsNodes[0].outboundJSON["transport"] {
            #expect(t1["type"] == .string("ws"))
            #expect(t1["path"] == .string("/ws"))
            #expect(t1["max_early_data"] == .int(2048))
            #expect(t1["early_data_header_name"] == .string("Sec-WebSocket-Protocol"))
        } else {
            Issue.record("Missing VLESS ws transport")
        }
        if case .object(let t2) = wsNodes[1].outboundJSON["transport"] {
            #expect(t2["type"] == .string("ws"))
            #expect(t2["path"] == .string("/chat?foo=bar"))
            #expect(t2["max_early_data"] == .int(2560))
            #expect(t2["early_data_header_name"] == .string("Sec-WebSocket-Protocol"))
        } else {
            Issue.record("Missing Trojan ws transport")
        }

        // 4. Reserved template tag collision avoidance (URI & native JSON, case-insensitive)
        let reservedURIs = """
        anytls://p1@n1.example.com:443#proxy
        anytls://p2@n2.example.com:443#PROXY
        anytls://p3@n3.example.com:443#direct
        anytls://p4@n4.example.com:443#auto-tcp
        anytls://p5@n5.example.com:443#auto-all
        anytls://p6@n6.example.com:443#block
        anytls://p7@n7.example.com:443#dns-out
        """
        let reservedNodes = SingBoxSubscriptionParser.parse(reservedURIs)
        #expect(reservedNodes.map(\.tag) == [
            "proxy-2",
            "PROXY-3",
            "direct-2",
            "auto-tcp-2",
            "auto-all-2",
            "block-2",
            "dns-out-2"
        ])
        for node in reservedNodes {
            #expect(node.outboundJSON["tag"] == .string(node.tag))
            #expect(!SingBoxSubscriptionParser.reservedOutboundTags.contains(node.tag.lowercased()))
        }

        let nativeJSON = """
        {
          "outbounds": [
            { "type": "vless", "tag": "proxy", "server": "a.example.com", "server_port": 443, "uuid": "11111111-2222-3333-4444-555555555555" },
            { "type": "trojan", "tag": "direct", "server": "b.example.com", "server_port": 443, "password": "secret" }
          ]
        }
        """
        let jsonNodes = SingBoxSubscriptionParser.parse(nativeJSON)
        #expect(jsonNodes.map(\.tag) == ["proxy-2", "direct-2"])
        #expect(jsonNodes[0].outboundJSON["tag"] == .string("proxy-2"))
        #expect(jsonNodes[1].outboundJSON["tag"] == .string("direct-2"))
    }

    @Test("SingBoxTemplateCompiler dns-remote, smartRouting2081 DNS rule & outboundPolicy")
    func templateCompilerDNSAndOutboundPolicy() throws {
        let raw = """
        anytls://a:b@anytls.example.com:443?sni=anytls.example.com#AnyTLS-1
        vless://11111111-2222-3333-4444-555555555555@vless.example.com:443?security=tls&type=ws&path=%2Fws%3Fed%3D2048&sni=vless.example.com#VLESS-1
        hysteria2://u:p@hy2.example.com:8443?sni=hy2.example.com#Hy2-1
        """
        let nodes = SingBoxSubscriptionParser.parse(raw, singBoxVersion: .v1_14)
        #expect(nodes.count == 3)

        // 1. autoTCPFirst on mixed subscription -> proxy.default == "auto-tcp", auto-all contains all 3
        let autoProfile = SingBoxProfileConfig(
            listenPort: 2081,
            routingMode: .smartRouting2081,
            outboundPolicy: .autoTCPFirst,
            parsedNodes: nodes
        )
        let autoAST = try JSONValue.parse(try SingBoxTemplateCompiler.compile(profile: autoProfile, singBoxVersion: .v1_14))
        guard case .object(let autoRoot) = autoAST,
              case .object(let dnsObj) = autoRoot["dns"],
              case .array(let dnsRules) = dnsObj["rules"],
              case .array(let outbounds) = autoRoot["outbounds"]
        else {
            Issue.record("Invalid compiled AST")
            return
        }
        #expect(dnsObj["final"] == .string("dns-remote"))
        #expect(dnsRules.contains { rule in
            guard case .object(let r) = rule, case .array(let rs) = r["rule_set"] else { return false }
            return rs == [.string("geosite-cn")] && r["server"] == .string("dns-local")
        })
        if case .object(let proxy) = outbounds.first(where: {
            if case .object(let o) = $0, o["tag"] == .string("proxy") { return true }
            return false
        }) {
            #expect(proxy["default"] == .string("auto-tcp"))
            #expect(proxy["outbounds"] == .array([
                .string("auto-tcp"),
                .string("auto-all"),
                .string("AnyTLS-1"),
                .string("VLESS-1"),
                .string("Hy2-1")
            ]))
        } else {
            Issue.record("Missing proxy selector")
        }

        // 2. manualSelector with valid selectedNodeTag (UDP node Hy2-1) -> proxy.default == "Hy2-1"
        let manualProfile = SingBoxProfileConfig(
            listenPort: 2081,
            routingMode: .failClosed2081,
            outboundPolicy: .manualSelector,
            selectedNodeTag: "Hy2-1",
            parsedNodes: nodes
        )
        let manualAST = try JSONValue.parse(try SingBoxTemplateCompiler.compile(profile: manualProfile, singBoxVersion: .v1_14))
        if case .object(let manualRoot) = manualAST,
           case .array(let manualOutbounds) = manualRoot["outbounds"],
           case .object(let proxy) = manualOutbounds.first(where: {
               if case .object(let o) = $0, o["tag"] == .string("proxy") { return true }
               return false
           }) {
            #expect(proxy["default"] == .string("Hy2-1"))
        } else {
            Issue.record("Missing proxy selector in manualSelector mode")
        }

        // 3. manualSelector with stale/nonexistent selectedNodeTag -> falls back to preferred TCP node (AnyTLS-1)
        let staleManualProfile = SingBoxProfileConfig(
            listenPort: 2081,
            routingMode: .failClosed2081,
            outboundPolicy: .manualSelector,
            selectedNodeTag: "Deleted-Node",
            parsedNodes: nodes
        )
        let staleAST = try JSONValue.parse(try SingBoxTemplateCompiler.compile(profile: staleManualProfile, singBoxVersion: .v1_14))
        if case .object(let staleRoot) = staleAST,
           case .array(let staleOutbounds) = staleRoot["outbounds"],
           case .object(let proxy) = staleOutbounds.first(where: {
               if case .object(let o) = $0, o["tag"] == .string("proxy") { return true }
               return false
           }) {
            #expect(proxy["default"] == .string("AnyTLS-1"))
        } else {
            Issue.record("Missing proxy selector in stale manualSelector mode")
        }

        // 4. All-UDP subscription with autoTCPFirst -> proxy.default == "auto-all" and auto-tcp omitted
        let udpOnlyNodes = SingBoxSubscriptionParser.parse(
            "hysteria2://u:p@hy2.example.com:8443?sni=hy2.example.com#Hy2-Only\ntuic://11111111-2222-3333-4444-555555555555:pw@tuic.example.com:8443?sni=tuic.example.com#TUIC-Only"
        )
        let udpProfile = SingBoxProfileConfig(
            listenPort: 2081,
            routingMode: .failClosed2081,
            outboundPolicy: .autoTCPFirst,
            parsedNodes: udpOnlyNodes
        )
        let udpAST = try JSONValue.parse(try SingBoxTemplateCompiler.compile(profile: udpProfile, singBoxVersion: .v1_14))
        if case .object(let udpRoot) = udpAST,
           case .array(let udpOutbounds) = udpRoot["outbounds"],
           case .object(let proxy) = udpOutbounds.first(where: {
               if case .object(let o) = $0, o["tag"] == .string("proxy") { return true }
               return false
           }) {
            #expect(proxy["default"] == .string("auto-all"))
            #expect(proxy["outbounds"] == .array([
                .string("auto-all"),
                .string("Hy2-Only"),
                .string("TUIC-Only")
            ]))
            #expect(!udpOutbounds.contains {
                if case .object(let o) = $0, o["tag"] == .string("auto-tcp") { return true }
                return false
            })
        } else {
            Issue.record("Missing proxy selector in UDP-only mode")
        }

        // 5. SingBoxProfileConfig JSON round-trip & backward compatibility for selectedNodeTag
        let encoded = try JSONEncoder().encode(manualProfile)
        let decoded = try JSONDecoder().decode(SingBoxProfileConfig.self, from: encoded)
        #expect(decoded == manualProfile)
        #expect(decoded.selectedNodeTag == "Hy2-1")

        let legacyProfileJSON = Data(#"{"listenPort":2081,"routingMode":"failClosed2081"}"#.utf8)
        let legacyDecoded = try JSONDecoder().decode(SingBoxProfileConfig.self, from: legacyProfileJSON)
        #expect(legacyDecoded.selectedNodeTag == nil)
        #expect(legacyDecoded.outboundPolicy == .autoTCPFirst)
    }

    @Test("Real sing-box check validates compiled failClosed2081 & smartRouting2081 across all 6 protocols")
    func realSingBoxBinaryCheckCompiledTemplates() throws {
        let singBoxPath = "/opt/homebrew/bin/sing-box"
        guard FileManager.default.isExecutableFile(atPath: singBoxPath) else {
            return
        }

        // Detect installed sing-box version
        let versionProc = Process()
        versionProc.executableURL = URL(fileURLWithPath: singBoxPath)
        versionProc.arguments = ["version"]
        let verPipe = Pipe()
        versionProc.standardOutput = verPipe
        versionProc.standardError = verPipe
        try versionProc.run()
        versionProc.waitUntilExit()
        #expect(versionProc.terminationStatus == 0)
        let versionText = String(data: verPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let detectedVersion = SingBoxVersion.parse(from: versionText) ?? .v1_13

        // All 6 protocols mixed, exercising colon passwords, SS /?plugin, WS ?ed=2048, and #proxy reserved tag collision
        let rawSubscription = """
        anytls://user:sec:ret@anytls.example.com:443?sni=anytls.example.com&fp=chrome#proxy
        vless://11111111-2222-3333-4444-555555555555@vless.example.com:443?security=tls&type=ws&host=vless.example.com&path=%2Fws%3Fed%3D2048&sni=vless.example.com&fp=chrome#VLESS-WS-ED
        hysteria2://hy2user:pass:word@hy2.example.com:8443?sni=hy2.example.com&mport=20000-30000&obfs=salamander&obfs-password=obfpass&pinSHA256=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef#Hy2-Full
        trojan://tr:pass:1@trojan.example.com:443?sni=trojan.example.com&type=ws&host=trojan.example.com&path=%2Ftr%3Fed%3D2048&fp=chrome#Trojan-WS
        ss://YWVzLTI1Ni1nY206c3NwYXNz@ss.example.com:8388/?plugin=v2ray-plugin%3Btls#SS-Plugin
        tuic://11111111-2222-3333-4444-555555555555:tuic:pass@tuic.example.com:8443?sni=tuic.example.com&congestion_control=bbr&alpn=h3#TUIC-Node
        """

        let allNodes = SingBoxSubscriptionParser.parse(rawSubscription, singBoxVersion: detectedVersion)
        #expect(allNodes.count == 6)
        #expect(allNodes[0].tag == "proxy-2")

        let udpOnlyNodes = allNodes.filter(\.isUDPOnly)
        #expect(udpOnlyNodes.count == 2)

        let scenarios: [(String, SingBoxProfileConfig)] = [
            ("failClosed-autoTCPFirst", SingBoxProfileConfig(listenPort: 2081, routingMode: .failClosed2081, outboundPolicy: .autoTCPFirst, parsedNodes: allNodes)),
            ("smartRouting-autoTCPFirst", SingBoxProfileConfig(listenPort: 2081, routingMode: .smartRouting2081, outboundPolicy: .autoTCPFirst, parsedNodes: allNodes)),
            ("failClosed-manualSelector", SingBoxProfileConfig(listenPort: 2081, routingMode: .failClosed2081, outboundPolicy: .manualSelector, selectedNodeTag: "Hy2-Full", parsedNodes: allNodes)),
            ("smartRouting-manualSelector", SingBoxProfileConfig(listenPort: 2081, routingMode: .smartRouting2081, outboundPolicy: .manualSelector, selectedNodeTag: "SS-Plugin", parsedNodes: allNodes)),
            ("failClosed-allUDP", SingBoxProfileConfig(listenPort: 2081, routingMode: .failClosed2081, outboundPolicy: .autoTCPFirst, parsedNodes: udpOnlyNodes)),
            ("smartRouting-allUDP", SingBoxProfileConfig(listenPort: 2081, routingMode: .smartRouting2081, outboundPolicy: .autoTCPFirst, parsedNodes: udpOnlyNodes))
        ]

        for (label, profile) in scenarios {
            let compiled = try SingBoxTemplateCompiler.compile(profile: profile, singBoxVersion: detectedVersion)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: singBoxPath)
            proc.arguments = ["check", "-c", "/dev/stdin"]
            let inPipe = Pipe()
            let errPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = Pipe()
            proc.standardError = errPipe
            try proc.run()
            inPipe.fileHandleForWriting.write(Data(compiled.utf8))
            inPipe.fileHandleForWriting.closeFile()
            proc.waitUntilExit()

            let stderrStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            #expect(proc.terminationStatus == 0, "sing-box check failed for \(label): \(stderrStr)")
            #expect(stderrStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Unexpected stderr for \(label): \(stderrStr)")
        }
    }

    @Test("InjectionTelemetryPacketCodec round-trip, token auth & BiDi/control sanitization (500 cases)")
    func verifyInjectionTelemetryPacketCodecProperties() {
        var rng = SplitMix64(seed: 0xD1A6_50C5_1001)
        let kinds = InjectionTelemetryKind.allCases
        let phases = InjectionTelemetryPhase.allCases

        for i in 0..<500 {
            let token = rng.next() | 1
            let kind = kinds[Int(rng.next() % UInt64(kinds.count))]
            let phase = phases[Int(rng.next() % UInt64(phases.count))]
            let dirtyTarget = "api\u{202E}evil\u{0007}\n.example-\(i).com"
            let event = InjectionTelemetryEvent(
                id: UInt64(i + 1),
                timestamp: Date(timeIntervalSince1970: Double(1_700_000_000 + i)),
                kind: kind,
                phase: phase,
                isConnectX: (i % 3) == 0,
                hasFakeIP: (i % 2) == 0,
                pid: Int32(1000 + i),
                errNo: kind.isError ? ECONNREFUSED : 0,
                latencyMs: UInt32(i % 250),
                suppressedCount: UInt32(i % 7),
                fakeIPv4: 0xC612_0001 + UInt32(i),
                port: UInt16((i % 60000) + 1),
                processName: "Worker\u{2066}\u{001B}",
                target: dirtyTarget,
                detail: "ctx-\(i)\u{202D}\r\t"
            )

            let encoded = InjectionTelemetryPacketCodec.encode(event, token: token)
            #expect(encoded.count == InjectionTelemetryPacketCodec.packetSize)

            // Correct token decodes cleanly with BiDi & control chars stripped
            let decoded = InjectionTelemetryPacketCodec.decode(encoded, expectedToken: token, sequenceID: event.id)
            #expect(decoded != nil)
            if let decoded {
                #expect(decoded.kind == kind)
                #expect(decoded.phase == phase)
                #expect(decoded.isConnectX == event.isConnectX)
                #expect(decoded.hasFakeIP == event.hasFakeIP)
                #expect(decoded.pid == event.pid)
                #expect(decoded.errNo == event.errNo)
                #expect(decoded.latencyMs == event.latencyMs)
                #expect(decoded.suppressedCount == event.suppressedCount)
                #expect(decoded.fakeIPv4 == event.fakeIPv4)
                #expect(decoded.port == event.port)
                #expect(decoded.processName == "Worker")
                #expect(decoded.target == "apievile.example-\(i).com".replacingOccurrences(of: "evile", with: "evil"))
                #expect(decoded.detail == "ctx-\(i)")
            }

            // Wrong token MUST be rejected
            #expect(InjectionTelemetryPacketCodec.decode(encoded, expectedToken: token ^ 0xFF) == nil)
        }

        // Corrupted length / magic / version rejected
        #expect(InjectionTelemetryPacketCodec.decode(Data(repeating: 0, count: 128)) == nil)
        #expect(InjectionTelemetryPacketCodec.decode(Data(repeating: 0, count: 256)) == nil)

        // Exact UTF-8 boundary (23 bytes = maxLength - 1 for procName) and multibyte truncation safety
        let exact23 = String(repeating: "a", count: 20) + "中" // 20 + 3 = 23 UTF-8 bytes
        let over24 = String(repeating: "中", count: 12)        // 36 UTF-8 bytes -> truncates cleanly to 7 chars (21 bytes)
        let utf8Evt = InjectionTelemetryEvent(
            id: 99,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            kind: .tcpProxy,
            phase: .none,
            pid: 1,
            processName: exact23,
            target: over24,
            detail: String(repeating: "🚀", count: 20)         // 4-byte emoji truncation to 55 bytes -> 13 emojis (52 bytes)
        )
        let utf8Decoded = InjectionTelemetryPacketCodec.decode(
            InjectionTelemetryPacketCodec.encode(utf8Evt, token: 0xABCD),
            expectedToken: 0xABCD,
            sequenceID: 99
        )
        #expect(utf8Decoded?.processName == exact23)
        #expect(utf8Decoded?.target == String(repeating: "中", count: 12))
        #expect(utf8Decoded?.detail == String(repeating: "🚀", count: 13))

        // C1 controls (U+0085, U+009B, U+009D), line/para separators (U+2028/2029), and zero-width formatters stripped
        let adversarial = "host\u{0085}\u{009B}31m\u{009D}\u{2028}\u{2029}\u{200B}\u{FEFF}\u{00AD}.example.com"
        #expect(InjectionTelemetryPacketCodec.sanitizeText(adversarial) == "host31m.example.com")

        // Diagnosis keys & category/query matching coverage
        let v6Evt = InjectionTelemetryEvent(
            id: 100,
            timestamp: Date(),
            kind: .tcpProxy,
            phase: .socks5Handshake,
            isConnectX: true,
            hasFakeIP: true,
            pid: 777,
            fakeIPv4: 0xC612_000A,
            port: 443,
            processName: "Helper",
            target: "2001:db8::1",
            detail: "dualstack"
        )
        #expect(v6Evt.displayTarget == "[2001:db8::1]:443")
        #expect(v6Evt.formattedFakeIP == "198.18.0.10")
        #expect(v6Evt.syscallLabel == "connectx")
        #expect(v6Evt.diagnosisKey == .tcpProxiedOK)
        #expect(v6Evt.matches(category: .tcp, trimmedQuery: "198.18.0.10"))
        #expect(v6Evt.matches(category: .all, trimmedQuery: "777"))
        #expect(!v6Evt.matches(category: .dns, trimmedQuery: ""))
    }

    @Test("InjectionEventBuffer FIFO eviction, counters, filtering & ProxyEnvCodec telemetry bounds")
    func verifyInjectionEventBufferAndEnvCodec() {
        var buffer = InjectionEventBuffer(capacity: 4)
        for i in 1...6 {
            let kind: InjectionTelemetryKind = switch i {
            case 1, 2: .tcpProxy
            case 3: .udpBlocked
            case 4: .tcpError
            case 5: .execStripped
            default: .dnsFakeIP
            }
            buffer.append(
                InjectionTelemetryEvent(
                    id: 0,
                    timestamp: Date(timeIntervalSince1970: Double(1_700_000_000 + i)),
                    kind: kind,
                    phase: kind == .tcpError ? .socks5Handshake : .none,
                    pid: Int32(42 + i),
                    errNo: kind == .tcpError ? ETIMEDOUT : 0,
                    suppressedCount: i == 3 ? 5 : 0,
                    port: 443,
                    processName: "Antigravity",
                    target: "host-\(i).example.com"
                )
            )
        }

        #expect(buffer.count == 4)
        #expect(buffer.evictedCount == 2)
        #expect(buffer.stats.totalEvents == 6)
        #expect(buffer.stats.proxiedCount == 2)
        #expect(buffer.stats.udpBlockedCount == 1)
        #expect(buffer.stats.errorCount == 1)
        #expect(buffer.stats.execStrippedCount == 1)
        #expect(buffer.stats.dnsCount == 1)
        #expect(buffer.stats.suppressedCount == 5)

        // Newest-first ordering
        let newest = buffer.entriesNewestFirst
        #expect(newest.map(\.id) == [6, 5, 4, 3])
        #expect(newest.filter { $0.matches(category: .errors, query: "") }.count == 1)
        #expect(newest.filter { $0.matches(category: .all, query: "host-5") }.count == 1)

        buffer.clear()
        #expect(buffer.isEmpty)
        #expect(buffer.stats.totalEvents == 0)

        // ProxyEnvCodec telemetry fields round-trip & reject >103-byte sun_path
        let cfg = ProxyConfig()
        let tokenHex = ProxyEnvCodec.formatTelemetryToken(0x0123_4567_89AB_CDEF)
        #expect(tokenHex == "0123456789abcdef")
        #expect(ProxyEnvCodec.parseTelemetryToken(tokenHex) == 0x0123_4567_89AB_CDEF)

        let shortSock = "/tmp/hm-t.sock"
        let encodedOK = ProxyEnvCodec.encode(config: cfg, telemetrySocketPath: shortSock, telemetryTokenHex: tokenHex)
        let decodedOK = ProxyEnvCodec.decode(encodedOK)
        #expect(decodedOK["HIMALAYA_TELEMETRY_SOCK"] == shortSock)
        #expect(decodedOK["HIMALAYA_TELEMETRY_TOKEN"] == tokenHex)

        let tooLongSock = "/" + String(repeating: "a", count: 105) + ".sock"
        let encodedTooLong = ProxyEnvCodec.encode(config: cfg, telemetrySocketPath: tooLongSock, telemetryTokenHex: tokenHex)
        let decodedTooLong = ProxyEnvCodec.decode(encodedTooLong)
        #expect(decodedTooLong["HIMALAYA_TELEMETRY_SOCK"] == nil)
        #expect(decodedTooLong["HIMALAYA_TELEMETRY_TOKEN"] == nil)
    }

    @Test("RuntimeCleanupPathGuard strictly blocks host apps, user data, configs, traversal & allows exact allowlist")
    func verifyRuntimeCleanupPathGuardBoundaries() {
        let root = "/Users/tester/Library/Application Support/Himalaya"
        let runtimeApp = "\(root)/runtime/Antigravity.app"
        let sock = "/var/folders/xx/yy/T/hm-t.sock"
        let protectedSources = [
            "/Applications/Antigravity.app",
            "/Users/tester/Applications/Antigravity.app",
            "/Users/tester/CustomApps/Antigravity.app"
        ]

        // 1. Exact allowlist targets MUST pass
        #expect(
            RuntimeCleanupPathGuard.validate(
                candidatePath: runtimeApp,
                kind: .runtimeBundle,
                allowedRootPath: root,
                expectedRuntimeAppPath: runtimeApp,
                allowedSocketPath: sock,
                protectedSourcePaths: protectedSources
            ) == .allowed
        )
        #expect(
            RuntimeCleanupPathGuard.validate(
                candidatePath: "\(root)/runtime/.staging-1234-ABCD",
                kind: .stagingDirectory,
                allowedRootPath: root,
                expectedRuntimeAppPath: runtimeApp,
                allowedSocketPath: sock,
                protectedSourcePaths: protectedSources
            ) == .allowed
        )
        #expect(
            RuntimeCleanupPathGuard.validate(
                candidatePath: "\(root)/proxy.env",
                kind: .proxyEnv,
                allowedRootPath: root,
                expectedRuntimeAppPath: runtimeApp,
                allowedSocketPath: sock,
                protectedSourcePaths: protectedSources
            ) == .allowed
        )
        #expect(
            RuntimeCleanupPathGuard.validate(
                candidatePath: "\(root)/telemetry.token",
                kind: .telemetryToken,
                allowedRootPath: root,
                expectedRuntimeAppPath: runtimeApp,
                allowedSocketPath: sock,
                protectedSourcePaths: protectedSources
            ) == .allowed
        )
        #expect(
            RuntimeCleanupPathGuard.validate(
                candidatePath: sock,
                kind: .telemetrySocket,
                allowedRootPath: root,
                expectedRuntimeAppPath: runtimeApp,
                allowedSocketPath: sock,
                protectedSourcePaths: protectedSources
            ) == .allowed
        )
        #expect(
            RuntimeCleanupPathGuard.validate(
                candidatePath: "\(root)/logs/gate-last-error.json",
                kind: .gateLastError,
                allowedRootPath: root,
                expectedRuntimeAppPath: runtimeApp,
                allowedSocketPath: sock,
                protectedSourcePaths: protectedSources
            ) == .allowed
        )

        // 2. Host apps, user Antigravity data, Himalaya configs/sing-box/logs, traversal & wrong names MUST be rejected across ALL kinds
        let forbiddenCandidates: [String] = [
            "",
            "relative/path/Antigravity.app",
            "/Applications/Antigravity.app",
            "/applications/Antigravity.app",
            "/APPLICATIONS/antigravity.app/Contents",
            "/Applications/Antigravity.app/Contents",
            "/Users/tester/Applications/Antigravity.app",
            "/Users/tester/applications/ANTIGRAVITY.APP",
            "/Users/tester/CustomApps/Antigravity.app",
            "/Users/tester/customapps/antigravity.app",
            "/Users/tester/Library/Application Support/Antigravity",
            "/Users/tester/Library/application support/ANTIGRAVITY",
            "/Users/tester/Library/Application Support/Antigravity/SingletonLock",
            "/Users/tester/Library/LaunchAgents/dev.himalaya.singbox.plist",
            "/Users/tester/library/launchagents/dev.himalaya.singbox.plist",
            root,
            "\(root)/config.json",
            "\(root)/Config.JSON",
            "\(root)/preferences.json",
            "\(root)/PREFERENCES.json",
            "\(root)/sing-box",
            "\(root)/SING-BOX/config/config.json",
            "\(root)/sing-box/config/config.json",
            "\(root)/updates",
            "\(root)/logs/himalaya.log",
            "\(root)/logs/Himalaya.LOG",
            "\(root)/runtime/../config.json",
            "\(root)/runtime/.staging-",
            "\(root)/runtime/Other.app",
            "/tmp/evil.sock",
            "/System/Library/CoreServices/Finder.app"
        ]

        for candidate in forbiddenCandidates {
            for kind in RuntimeCleanupTargetKind.allCases {
                let verdict = RuntimeCleanupPathGuard.validate(
                    candidatePath: candidate,
                    kind: kind,
                    allowedRootPath: root,
                    expectedRuntimeAppPath: runtimeApp,
                    allowedSocketPath: sock,
                    protectedSourcePaths: protectedSources
                )
                #expect(!verdict.isAllowed, "Guard MUST reject \(candidate) for kind \(kind.rawValue)")
            }
        }

        // Hidden .staging-*.app MUST NEVER be accepted as a runtimeBundle (prevents bundle/staging double-match)
        #expect(
            !RuntimeCleanupPathGuard.validate(
                candidatePath: "\(root)/runtime/.staging-evil.app",
                kind: .runtimeBundle,
                allowedRootPath: root,
                expectedRuntimeAppPath: "\(root)/runtime/.staging-evil.app",
                allowedSocketPath: sock,
                protectedSourcePaths: protectedSources
            ).isAllowed
        )

        // 3. Empty/relative allowedRootPath and invalid runtime app names MUST be rejected
        #expect(
            !RuntimeCleanupPathGuard.validate(
                candidatePath: runtimeApp,
                kind: .runtimeBundle,
                allowedRootPath: "",
                expectedRuntimeAppPath: runtimeApp,
                allowedSocketPath: sock
            ).isAllowed
        )
        #expect(RuntimeCleanupPathGuard.isValidRuntimeAppName("Antigravity.app"))
        #expect(RuntimeCleanupPathGuard.isValidRuntimeAppName("MockTarget.app"))
        for badName in ["", ".", "..", ".app", ".staging-foo.app", "../sing-box", "a/b.app", "Antigravity"] {
            #expect(!RuntimeCleanupPathGuard.isValidRuntimeAppName(badName), "Expected invalid app name: \(badName)")
        }
    }
}
