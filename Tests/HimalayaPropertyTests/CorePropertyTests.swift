import Foundation
import Testing
import HimalayaCore

@Suite("Core Property-Based Tests (8,700+ deterministic SplitMix64 cases)")
struct CorePropertyTests {

    // MARK: - ProxyConfig v2 Defaults, Validation & Round-Trip

    @Test("ProxyConfig v2 defaults, validation & JSON round-trip (1,500 cases)")
    func proxyConfigProperties() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        // 1. Clean v2 default configuration (Clash Verge external mixed 127.0.0.1:7897)
        let defaults = ProxyConfig()
        #expect(defaults.preset == .clashVerge)
        #expect(defaults.portMode == .mixed)
        #expect(defaults.host == "127.0.0.1")
        #expect(defaults.mixedPort == 7897)
        #expect(defaults.socksPort == 7897)
        #expect(defaults.httpPort == 7897)
        #expect(defaults.httpsPort == 7897)
        #expect(defaults.effectiveSocksPort == 7897)
        #expect(defaults.effectiveHttpPort == 7897)
        #expect(defaults.effectiveHttpsPort == 7897)
        #expect(defaults.noProxy == ProxyConfig.defaultNoProxy)
        #expect(defaults.selectedSourceAppPath == nil)
        #expect(defaults.preLaunchGateEnabled == true)
        #expect(defaults.blockUDP == true)
        try defaults.validate()

        // Encoded JSON emits ONLY clean v2 keys (zero v1 legacy keys and zero removed probeMode)
        let encodedDefaultData = try encoder.encode(defaults)
        let encodedDefaultObj = try #require(
            try JSONSerialization.jsonObject(with: encodedDefaultData) as? [String: Any]
        )
        #expect(encodedDefaultObj["sourceMode"] == nil)
        #expect(encodedDefaultObj["savedExternalProfile"] == nil)
        #expect(encodedDefaultObj["engineMode"] == nil)
        #expect(encodedDefaultObj["guardOriginalApp"] == nil)
        #expect(encodedDefaultObj["port"] == nil)
        #expect(encodedDefaultObj["probeMode"] == nil)
        #expect(encodedDefaultObj["preset"] as? String == ProxyPreset.clashVerge.rawValue)
        #expect(encodedDefaultObj["mixedPort"] as? Int == 7897)

        // External presets (including external user-run sing-box client preset) apply cleanly
        for preset in ProxyPreset.allCases {
            var presetCfg = ProxyConfig()
            presetCfg.apply(preset: preset)
            #expect(presetCfg.preset == preset)
            try presetCfg.validate()
            if let spec = preset.defaults {
                #expect(presetCfg.portMode == spec.portMode)
                #expect(presetCfg.host == spec.host)
                #expect(presetCfg.mixedPort == spec.mixedPort)
                #expect(presetCfg.socksPort == spec.socksPort)
                #expect(presetCfg.httpPort == spec.httpPort)
                #expect(presetCfg.httpsPort == spec.httpsPort)
            }
        }

        // 2. 1,500 deterministic SplitMix64 round-trip & validation cases
        var rng = SplitMix64(seed: 0xC0DE_0001)
        for i in 0..<1500 {
            let mode: ProxyPortMode = rng.nextBool() ? .mixed : .split
            let p1 = rng.nextInt(in: 1...65535)
            let p2 = rng.nextInt(in: 1...65535)
            let p3 = rng.nextInt(in: 1...65535)
            let host = rng.nextBool() ? "127.0.0.1" : (rng.nextBool() ? "::1" : "\(rng.alphaNumString(length: 6)).local")
            let selectedPath: String? = rng.nextBool() ? "/Applications/Antigravity.app" : nil

            let cfg = ProxyConfig(
                preset: rng.pick(from: ProxyPreset.allCases),
                portMode: mode,
                host: host,
                mixedPort: p1,
                socksPort: p1,
                httpPort: p2,
                httpsPort: p3,
                selectedSourceAppPath: selectedPath,
                preLaunchGateEnabled: rng.nextBool(),
                blockUDP: rng.nextBool()
            )
            try cfg.validate()

            if host == "::1" {
                #expect(cfg.formattedHostForURL == "[::1]")
            } else {
                #expect(cfg.formattedHostForURL == cfg.normalizedHost)
            }

            let data = try encoder.encode(cfg)
            let decoded = try decoder.decode(ProxyConfig.self, from: data)
            #expect(decoded == cfg)

            // Backward compatibility: legacy JSON with only `"port"` decodes cleanly
            if i < 200 {
                let legacy = Data("{\"host\":\"127.0.0.1\",\"port\":\(p1)}".utf8)
                let legacyDecoded = try decoder.decode(ProxyConfig.self, from: legacy)
                #expect(legacyDecoded.mixedPort == p1)
                #expect(legacyDecoded.effectiveSocksPort == p1)
                #expect(legacyDecoded.effectiveHttpPort == p1)
                #expect(legacyDecoded.effectiveHttpsPort == p1)
                try legacyDecoded.validate()
            }
        }

        // 3. Invalid ports and hosts MUST throw exact validation errors
        for badPort in [0, -1, 65536, 99999] {
            var badMixed = ProxyConfig()
            badMixed.mixedPort = badPort
            #expect(throws: ProxyConfigValidationError.invalidSocksPort(badPort)) {
                try badMixed.validate()
            }

            var badSplitHTTP = ProxyConfig(portMode: .split, socksPort: 10808, httpPort: badPort, httpsPort: 10809)
            #expect(throws: ProxyConfigValidationError.invalidHttpPort(badPort)) {
                try badSplitHTTP.validate()
            }
            badSplitHTTP.httpPort = 10809
            badSplitHTTP.httpsPort = badPort
            #expect(throws: ProxyConfigValidationError.invalidHttpsPort(badPort)) {
                try badSplitHTTP.validate()
            }
        }

        for emptyHost in ["", "   ", "\n\t"] {
            var bad = ProxyConfig()
            bad.host = emptyHost
            #expect(throws: ProxyConfigValidationError.emptyHost) {
                try bad.validate()
            }
        }
        for dirtyHost in ["127.0.0.1/path", "user@127.0.0.1", "bad host", "127.0.0.1\n8.8.8.8"] {
            var bad = ProxyConfig()
            bad.host = dirtyHost
            #expect(throws: ProxyConfigValidationError.invalidHostCharacters) {
                try bad.validate()
            }
        }
    }

    // MARK: - Legacy probeMode JSON Backward Compatibility Regression

    @Test("ProxyConfig decodes legacy JSON carrying probeMode (manual/auto) without crashing and omits probeMode on re-encode")
    func proxyConfigLegacyProbeModeBackwardCompatibility() throws {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()

        let legacyValues = ["manual", "auto"]
        for mode in legacyValues {
            let payload = """
            {
              "preset": "mihomo",
              "portMode": "mixed",
              "host": "127.0.0.1",
              "mixedPort": 7890,
              "socksPort": 7890,
              "httpPort": 7890,
              "httpsPort": 7890,
              "noProxy": "localhost,127.0.0.1",
              "probeMode": "\(mode)",
              "preLaunchGateEnabled": true,
              "blockUDP": true
            }
            """
            let decoded = try decoder.decode(ProxyConfig.self, from: Data(payload.utf8))
            #expect(decoded.preset == .mihomo)
            #expect(decoded.portMode == .mixed)
            #expect(decoded.host == "127.0.0.1")
            #expect(decoded.mixedPort == 7890)
            #expect(decoded.noProxy == "localhost,127.0.0.1")
            try decoded.validate()

            let reencoded = try encoder.encode(decoded)
            let jsonString = String(decoding: reencoded, as: UTF8.self)
            #expect(!jsonString.contains("probeMode"), "Re-encoded ProxyConfig JSON must not emit removed probeMode key")
            let obj = try #require(try JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
            #expect(obj["probeMode"] == nil)
        }
    }

    // MARK: - ProxyConfig v1 -> v2 Migration Regressions (3 Mandatory Classes)

    @Test("ProxyConfig v1 migration: managedSingBox+savedExternalProfile, managedSingBox without saved profile (no dead 2081), and legacy/invalid field safe fallback")
    func proxyConfigV1MigrationRegressions() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        // -----------------------------------------------------------------
        // Class 1: v1 `managedSingBox` + valid `savedExternalProfile`
        //          -> accurately restores the user's prior external config
        // -----------------------------------------------------------------
        let v1ManagedWithSplitExternal = """
        {
          "sourceMode": "managedSingBox",
          "preset": "sing-box",
          "portMode": "mixed",
          "host": "127.0.0.1",
          "mixedPort": 2081,
          "socksPort": 2081,
          "httpPort": 2081,
          "httpsPort": 2081,
          "savedExternalProfile": {
            "preset": "custom",
            "portMode": "split",
            "host": "192.0.2.123",
            "mixedPort": 7890,
            "socksPort": 7891,
            "httpPort": 7892,
            "httpsPort": 7893
          },
          "noProxy": "localhost,127.0.0.1,.corp.local",
          "probeMode": "auto",
          "preLaunchGateEnabled": true,
          "blockUDP": false,
          "engineMode": "isolatedCopy",
          "guardOriginalApp": true
        }
        """
        let restoredSplit = try decoder.decode(ProxyConfig.self, from: Data(v1ManagedWithSplitExternal.utf8))
        #expect(restoredSplit.preset == .custom)
        #expect(restoredSplit.portMode == .split)
        #expect(restoredSplit.host == "192.0.2.123")
        #expect(restoredSplit.mixedPort == 7890)
        #expect(restoredSplit.socksPort == 7891)
        #expect(restoredSplit.httpPort == 7892)
        #expect(restoredSplit.httpsPort == 7893)
        #expect(restoredSplit.effectiveSocksPort == 7891)
        #expect(restoredSplit.effectiveHttpPort == 7892)
        #expect(restoredSplit.effectiveHttpsPort == 7893)
        #expect(restoredSplit.noProxy == "localhost,127.0.0.1,.corp.local")
        #expect(restoredSplit.preLaunchGateEnabled == true)
        #expect(restoredSplit.blockUDP == false)
        try restoredSplit.validate()

        // Re-encoding after migration must emit pure v2 schema with all legacy keys stripped
        let reencodedObj = try #require(
            try JSONSerialization.jsonObject(with: try encoder.encode(restoredSplit)) as? [String: Any]
        )
        #expect(reencodedObj["sourceMode"] == nil)
        #expect(reencodedObj["savedExternalProfile"] == nil)
        #expect(reencodedObj["engineMode"] == nil)
        #expect(reencodedObj["guardOriginalApp"] == nil)
        #expect(reencodedObj["probeMode"] == nil)

        // Mixed savedExternalProfile (Mihomo 7890)
        let v1ManagedWithMixedExternal = """
        {
          "sourceMode": "managedSingBox",
          "preset": "sing-box",
          "host": "127.0.0.1",
          "mixedPort": 2081,
          "savedExternalProfile": {
            "preset": "mihomo",
            "portMode": "mixed",
            "host": "127.0.0.1",
            "mixedPort": 7890,
            "socksPort": 7890,
            "httpPort": 7890,
            "httpsPort": 7890
          }
        }
        """
        let restoredMixed = try decoder.decode(ProxyConfig.self, from: Data(v1ManagedWithMixedExternal.utf8))
        #expect(restoredMixed.preset == .mihomo)
        #expect(restoredMixed.portMode == .mixed)
        #expect(restoredMixed.host == "127.0.0.1")
        #expect(restoredMixed.mixedPort == 7890)
        try restoredMixed.validate()

        // 200 randomized v1 managedSingBox + valid savedExternalProfile migration cases
        var rng = SplitMix64(seed: 0xC0DE_0010)
        for _ in 0..<200 {
            let preset = rng.pick(from: ProxyPreset.allCases)
            let portMode: ProxyPortMode = rng.nextBool() ? .mixed : .split
            let host = rng.nextBool() ? "192.168.\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 1...254))" : "::1"
            let mixed = rng.nextInt(in: 1024...65535)
            let socks = rng.nextInt(in: 1024...65535)
            let http = rng.nextInt(in: 1024...65535)
            let https = rng.nextInt(in: 1024...65535)

            let payload = """
            {
              "sourceMode": "managedSingBox",
              "preset": "sing-box",
              "portMode": "mixed",
              "host": "127.0.0.1",
              "mixedPort": 2081,
              "socksPort": 2081,
              "httpPort": 2081,
              "httpsPort": 2081,
              "savedExternalProfile": {
                "preset": "\(preset.rawValue)",
                "portMode": "\(portMode.rawValue)",
                "host": "\(host)",
                "mixedPort": \(mixed),
                "socksPort": \(socks),
                "httpPort": \(http),
                "httpsPort": \(https)
              }
            }
            """
            let migrated = try decoder.decode(ProxyConfig.self, from: Data(payload.utf8))
            #expect(migrated.preset == preset)
            #expect(migrated.portMode == portMode)
            #expect(migrated.host == host)
            #expect(migrated.mixedPort == mixed)
            #expect(migrated.socksPort == socks)
            #expect(migrated.httpPort == http)
            #expect(migrated.httpsPort == https)
            try migrated.validate()
        }

        // -----------------------------------------------------------------
        // Class 2: v1 `managedSingBox` + NO valid `savedExternalProfile`
        //          (top-level residual `sing-box` / `2081`)
        //          -> safely migrates to v2 default `127.0.0.1:7897` (NEVER dead 2081)
        // -----------------------------------------------------------------
        let v1ManagedNoSavedProfileCases: [String] = [
            // Missing savedExternalProfile completely, top-level stuck on sing-box:2081
            """
            {
              "sourceMode": "managedSingBox",
              "preset": "sing-box",
              "portMode": "mixed",
              "host": "127.0.0.1",
              "mixedPort": 2081,
              "socksPort": 2081,
              "httpPort": 2081,
              "httpsPort": 2081,
              "preLaunchGateEnabled": false,
              "blockUDP": true
            }
            """,
            // Explicit null savedExternalProfile
            """
            {
              "sourceMode": "managedSingBox",
              "preset": "sing-box",
              "host": "127.0.0.1",
              "mixedPort": 2081,
              "savedExternalProfile": null
            }
            """,
            // Corrupted savedExternalProfile (port 0)
            """
            {
              "sourceMode": "managedSingBox",
              "preset": "sing-box",
              "host": "127.0.0.1",
              "mixedPort": 2081,
              "savedExternalProfile": {
                "preset": "custom",
                "portMode": "mixed",
                "host": "127.0.0.1",
                "mixedPort": 0
              }
            }
            """,
            // Corrupted savedExternalProfile (invalid host)
            """
            {
              "sourceMode": "managedSingBox",
              "preset": "sing-box",
              "host": "127.0.0.1",
              "mixedPort": 2081,
              "savedExternalProfile": {
                "preset": "clash-verge",
                "portMode": "mixed",
                "host": "bad host/path",
                "mixedPort": 7890
              }
            }
            """,
            // Corrupted savedExternalProfile (split mode missing httpPort)
            """
            {
              "sourceMode": "managedSingBox",
              "preset": "sing-box",
              "host": "127.0.0.1",
              "mixedPort": 2081,
              "savedExternalProfile": {
                "preset": "v2ray",
                "portMode": "split",
                "host": "127.0.0.1",
                "socksPort": 10808
              }
            }
            """
        ]

        for json in v1ManagedNoSavedProfileCases {
            let migrated = try decoder.decode(ProxyConfig.self, from: Data(json.utf8))
            #expect(migrated.preset == .clashVerge)
            #expect(migrated.portMode == .mixed)
            #expect(migrated.host == "127.0.0.1")
            #expect(migrated.mixedPort == 7897)
            #expect(migrated.socksPort == 7897)
            #expect(migrated.httpPort == 7897)
            #expect(migrated.httpsPort == 7897)
            #expect(migrated.effectiveSocksPort != 2081)
            try migrated.validate()
        }

        // -----------------------------------------------------------------
        // Class 3: Legacy `engineMode` / `guardOriginalApp` + invalid ports/hosts
        //          -> zero-crash safe fallback & passes `validate()`
        // -----------------------------------------------------------------
        let v1LegacyAndInvalidCases: [String] = [
            """
            {
              "sourceMode": "external",
              "engineMode": "isolatedCopy",
              "guardOriginalApp": true,
              "preset": "unknown-legacy-preset",
              "portMode": "weird-mode",
              "host": "",
              "mixedPort": 0,
              "socksPort": -5,
              "httpPort": 70000,
              "httpsPort": 99999,
              "probeMode": "continuous-legacy"
            }
            """,
            """
            {
              "engineMode": "directOriginal",
              "guardOriginalApp": false,
              "host": "user@evil.host/path",
              "port": -42,
              "mixedPort": 65536
            }
            """,
            """
            {
              "sourceMode": "external",
              "engineMode": "isolatedCopy",
              "guardOriginalApp": true,
              "portMode": "split",
              "host": "   ",
              "socksPort": 0,
              "httpPort": 70001,
              "httpsPort": -1
            }
            """
        ]

        for json in v1LegacyAndInvalidCases {
            let decoded = try decoder.decode(ProxyConfig.self, from: Data(json.utf8))
            #expect(decoded.host == "127.0.0.1")
            #expect(decoded.mixedPort == 7897)
            #expect(decoded.socksPort == 7897)
            #expect(decoded.httpPort == 7897)
            #expect(decoded.httpsPort == 7897)
            try decoded.validate()
        }

        // 200 randomized adversarial v1 payloads with out-of-range ports, bad hosts & removed keys
        let badHosts = ["", "  ", "bad host", "a/b", "user@127.0.0.1", "127.0.0.1", "::1"]
        let candidatePorts = [-999, -1, 0, 1, 7890, 7897, 2081, 65535, 65536, 99999]
        let candidateModes = ["mixed", "split", "unknown"]
        let candidateSourceModes = ["external", "managedSingBox", "legacyUnknown"]

        for _ in 0..<200 {
            let src = rng.pick(from: candidateSourceModes)
            let pm = rng.pick(from: candidateModes)
            let h = rng.pick(from: badHosts)
            let mp = rng.pick(from: candidatePorts)
            let sp = rng.pick(from: candidatePorts)
            let hp = rng.pick(from: candidatePorts)
            let hsp = rng.pick(from: candidatePorts)
            let guardFlag = rng.nextBool() ? "true" : "false"

            let payload = """
            {
              "sourceMode": "\(src)",
              "engineMode": "isolatedCopy",
              "guardOriginalApp": \(guardFlag),
              "portMode": "\(pm)",
              "host": "\(h)",
              "mixedPort": \(mp),
              "socksPort": \(sp),
              "httpPort": \(hp),
              "httpsPort": \(hsp)
            }
            """
            let decoded = try decoder.decode(ProxyConfig.self, from: Data(payload.utf8))
            try decoded.validate()
            if src == "managedSingBox" {
                // Without savedExternalProfile, MUST always land on clean 127.0.0.1:7897
                #expect(decoded.host == "127.0.0.1")
                #expect(decoded.mixedPort == 7897)
                #expect(decoded.preset == .clashVerge)
            }
        }
    }

    // MARK: - ProxyURLParser & NoProxyMatcher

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
            #expect(ProxyURLParser.parse("ftp://127.0.0.1:7897") == nil)
            #expect(ProxyURLParser.parse("127.0.0.1") == nil)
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

    @Test("NoProxyMatcher hostResolverExcludePatterns: CIDR precision, IPv6 brackets, hostname wildcards, anti-injection & ReDoS/stress bounds")
    func noProxyMatcherHostResolverExcludesAndEvaluateRouteProperties() {
        // 1. Default NO_PROXY covers LAN/loopback targets cleanly without over-widening 172.16.0.0/12
        let defaultMatcher = NoProxyMatcher(raw: ProxyConfig.defaultNoProxy)
        let defaultExcludes = defaultMatcher.hostResolverExcludePatterns(proxyHost: "127.0.0.1")
        #expect(defaultExcludes.first == "127.0.0.1")
        #expect(defaultExcludes.contains("localhost"))
        #expect(defaultExcludes.contains("::1"))
        #expect(defaultExcludes.contains("[::1]"))
        #expect(defaultExcludes.contains("127.*"))
        #expect(defaultExcludes.contains("10.*"))
        #expect(defaultExcludes.contains("192.168.*"))
        #expect(defaultExcludes.contains("169.254.*"))
        #expect(defaultExcludes.contains("*.local"))
        #expect(!defaultExcludes.contains("172.*"), "MUST NEVER over-widen 172.16.0.0/12 to 172.*")
        #expect(!defaultExcludes.contains("*"))

        // Deduplication invariant: every pattern appears at most once
        #expect(Set(defaultExcludes).count == defaultExcludes.count)

        // Exact 172.16.0.0/12 expansion: 172.16.* .. 172.31.* (16 entries)
        let rfc1918ClassB = NoProxyMatcher.hostResolverExcludePatterns(proxyHost: "127.0.0.1", noProxy: "172.16.0.0/12")
        let expected172 = (16...31).map { "172.\($0).*" }
        #expect(rfc1918ClassB == ["127.0.0.1"] + expected172)

        // Exhaustive second-octet boundary check for 172.0..255 against 172.16.0.0/12 excludes
        for secondOctet in 0...255 {
            let host = "172.\(secondOctet).10.5"
            let matched = expected172.contains { NoProxyMatcher.matchesHostResolverPattern($0, host: host) }
            #expect(matched == (16...31).contains(secondOctet), "Boundary mismatch for \(host)")
        }
        #expect(!defaultExcludes.contains { NoProxyMatcher.matchesHostResolverPattern($0, host: "172.15.255.255") })
        #expect(!defaultExcludes.contains { NoProxyMatcher.matchesHostResolverPattern($0, host: "172.32.0.0") })
        #expect(!defaultExcludes.contains { NoProxyMatcher.matchesHostResolverPattern($0, host: "172.217.160.14") })
        #expect(!defaultExcludes.contains { NoProxyMatcher.matchesHostResolverPattern($0, host: "192.169.0.1") })

        // Specific user LAN host 192.168.202.104 + 10.x + 169.254.x + *.local + ::1
        let lanVerdict = defaultMatcher.evaluateRoute(host: "192.168.202.104", proxyHost: "127.0.0.1")
        #expect(lanVerdict == NoProxyRouteVerdict(
            normalizedHost: "192.168.202.104",
            matchedBypassRule: "192.168.0.0/16",
            matchedResolverExcludePattern: "192.168.*"
        ))
        #expect(lanVerdict?.isDirect == true)

        let urlLanVerdict = defaultMatcher.evaluateRoute(host: "http://192.168.202.104:8080/status", proxyHost: "127.0.0.1")
        #expect(urlLanVerdict?.normalizedHost == "192.168.202.104")
        #expect(urlLanVerdict?.isDirect == true)
        #expect(urlLanVerdict?.matchedResolverExcludePattern == "192.168.*")

        let googleIPVerdict = defaultMatcher.evaluateRoute(host: "172.217.160.14", proxyHost: "127.0.0.1")
        #expect(googleIPVerdict == NoProxyRouteVerdict(
            normalizedHost: "172.217.160.14",
            matchedBypassRule: nil,
            matchedResolverExcludePattern: nil
        ))
        #expect(googleIPVerdict?.isDirect == false)

        let googleDomainVerdict = defaultMatcher.evaluateRoute(host: "www.googleapis.com", proxyHost: "127.0.0.1")
        #expect(googleDomainVerdict?.isDirect == false)
        #expect(googleDomainVerdict?.matchedResolverExcludePattern == nil)

        #expect(defaultMatcher.evaluateRoute(host: "10.42.0.9", proxyHost: "127.0.0.1")?.matchedResolverExcludePattern == "10.*")
        #expect(defaultMatcher.evaluateRoute(host: "169.254.169.254", proxyHost: "127.0.0.1")?.matchedResolverExcludePattern == "169.254.*")
        #expect(defaultMatcher.evaluateRoute(host: "my-mac.local", proxyHost: "127.0.0.1")?.matchedResolverExcludePattern == "*.local")
        #expect(defaultMatcher.evaluateRoute(host: "[::1]:7897", proxyHost: "127.0.0.1")?.matchedResolverExcludePattern == "::1")
        #expect(defaultMatcher.evaluateRoute(host: "   ", proxyHost: "127.0.0.1") == nil)
        #expect(defaultMatcher.evaluateRoute(host: "", proxyHost: "127.0.0.1") == nil)

        // 2. Non-octet-aligned bounded CIDRs (/22, /27, /30, /32) vs skipped oversized/malformed CIDRs (/25, /18, /10, /7, /0, /33, /-1, /abc, overflow)
        let cidr22 = NoProxyMatcher.hostResolverExcludePatterns(proxyHost: "127.0.0.1", noProxy: "192.168.200.0/22")
        #expect(cidr22 == ["127.0.0.1", "192.168.200.*", "192.168.201.*", "192.168.202.*", "192.168.203.*"])
        #expect(cidr22.contains { NoProxyMatcher.matchesHostResolverPattern($0, host: "192.168.202.104") })
        #expect(!cidr22.contains { NoProxyMatcher.matchesHostResolverPattern($0, host: "192.168.199.255") })
        #expect(!cidr22.contains { NoProxyMatcher.matchesHostResolverPattern($0, host: "192.168.204.0") })

        let cidr27 = NoProxyMatcher.hostResolverExcludePatterns(proxyHost: "127.0.0.1", noProxy: "192.168.1.32/27")
        #expect(cidr27.count == 33) // proxyHost + 32 exact IPs
        #expect(cidr27.contains("192.168.1.32"))
        #expect(cidr27.contains("192.168.1.63"))
        #expect(!cidr27.contains("192.168.1.31"))
        #expect(!cidr27.contains("192.168.1.64"))

        let cidr32 = NoProxyMatcher.hostResolverExcludePatterns(proxyHost: "127.0.0.1", noProxy: "192.168.202.104/32,192.168.202.105:8080")
        #expect(cidr32 == ["127.0.0.1", "192.168.202.104", "192.168.202.105"])

        let skippedCIDRs = [
            "192.168.1.0/25",
            "192.168.1.0/26",
            "192.168.0.0/17",
            "192.168.0.0/18",
            "100.64.0.0/10",
            "10.0.0.0/9",
            "10.0.0.0/7",
            "0.0.0.0/0",
            "192.168.1.0/33",
            "192.168.1.0/-1",
            "192.168.1.0/abc",
            "192.168.1.0/+24",
            "192.168.1.0/99999999999999999999999",
            "999.999.999.999",
            "[fd00::]/8",
            "::/0",
            "[::]/0",
            "::1/129",
            "::1/-1",
            "::1/abc"
        ]
        for badOrOversized in skippedCIDRs {
            let out = NoProxyMatcher.hostResolverExcludePatterns(proxyHost: "127.0.0.1", noProxy: badOrOversized)
            #expect(out == ["127.0.0.1"], "Expected \(badOrOversized) to be skipped, got \(out)")
        }

        // /25 bypass verdict truthfully reports matchedBypassRule with nil matchedResolverExcludePattern
        let slash25Matcher = NoProxyMatcher(raw: "192.168.1.0/25")
        let slash25Verdict = slash25Matcher.evaluateRoute(host: "192.168.1.10", proxyHost: "127.0.0.1")
        #expect(slash25Verdict?.isDirect == true)
        #expect(slash25Verdict?.matchedBypassRule == "192.168.1.0/25")
        #expect(slash25Verdict?.matchedResolverExcludePattern == nil)

        // 3. Hostname, wildcard, port-stripping, trailing-dot, and IPv6 literal normalization
        let hostExcludes = NoProxyMatcher.hostResolverExcludePatterns(
            proxyHost: "[::1]",
            noProxy: "localhost,localhost:3000,*.local,.corp.internal,corp.internal:8080,corp.internal.,[0:0:0:0:0:0:0:1]/128,[fe80::1]:8443"
        )
        #expect(hostExcludes == [
            "::1",
            "[::1]",
            "localhost",
            "*.local",
            "corp.internal",
            "*.corp.internal",
            "fe80::1",
            "[fe80::1]"
        ])
        #expect(NoProxyMatcher.matchesHostResolverPattern("*.local", host: "MY-HOST.LOCAL"))
        #expect(!NoProxyMatcher.matchesHostResolverPattern("*.local", host: "local"))
        #expect(NoProxyMatcher.matchesHostResolverPattern("corp.internal", host: "CORP.INTERNAL"))
        #expect(NoProxyMatcher.matchesHostResolverPattern("*.corp.internal", host: "api.corp.internal"))
        #expect(!NoProxyMatcher.matchesHostResolverPattern("*.corp.internal", host: "evilcorp.internal"))
        #expect(NoProxyMatcher.matchesHostResolverPattern("a?c.local", host: "abc.local"))
        #expect(!NoProxyMatcher.matchesHostResolverPattern("a?c.local", host: "abbc.local"))

        // 4. Anti-injection & protected-host fail-closed sanitization
        let hostileNoProxy = [
            "*",
            "?",
            "**",
            "*.*",
            "*.?",
            "MAP * 127.0.0.1",
            "EXCLUDE *",
            "corp.internal:8080 MAP * 1.2.3.4",
            "foo.local\tMAP * 1.2.3.4",
            "foo.local\nMAP * 1.2.3.4",
            "foo.local\rMAP * 1.2.3.4",
            "foo.local\0MAP",
            "foo.local\u{00A0}bar",
            "googleapis.com",
            ".googleapis.com",
            "*.googleapis.com",
            "gstatic.com",
            "*.gstatic.com",
            "google.com",
            "*.google.com",
            "antigravity.google",
            "*.google",
            ".google",
            "google",
            "*.com",
            ".com",
            "com",
            "safe.internal"
        ].joined(separator: ",")
        let sanitized = NoProxyMatcher.hostResolverExcludePatterns(proxyHost: "127.0.0.1", noProxy: hostileNoProxy)
        #expect(sanitized == ["127.0.0.1", "safe.internal", "*.safe.internal"])

        // 5. ReDoS star-bomb immunity: iterative two-pointer glob must complete in bounded linear-like time
        let starBombClock = ContinuousClock.now
        let starBombPattern = String(repeating: "***a", count: 40) + "***b"
        let starBombHost = String(repeating: "a", count: 400)
        #expect(!NoProxyMatcher.matchesHostResolverPattern(starBombPattern, host: starBombHost))
        #expect(NoProxyMatcher.matchesHostResolverPattern(starBombPattern, host: starBombHost + "b"))
        let starBombElapsed = starBombClock.duration(to: ContinuousClock.now)
        #expect(starBombElapsed < .milliseconds(250), "matchesHostResolverPattern took too long on star-bomb: \(starBombElapsed)")

        // 6. Huge NO_PROXY stress test: bounded by maxHostResolverExcludePatterns (512) with zero overflow/crash
        let hugeEntries = (0..<2000).map { idx in
            idx % 5 == 0 ? "192.168.\(idx % 256).0/24" : "svc\(idx).corp.internal"
        }
        let hugeExcludes = NoProxyMatcher.hostResolverExcludePatterns(
            proxyHost: "127.0.0.1",
            noProxy: hugeEntries.joined(separator: ",")
        )
        #expect(hugeExcludes.count <= NoProxyMatcher.maxHostResolverExcludePatterns)
        #expect(hugeExcludes.first == "127.0.0.1")
        #expect(Set(hugeExcludes).count == hugeExcludes.count)

        // 7. SplitMix64 randomized fuzzing (1,000 cases): every emitted pattern obeys all security invariants
        var rng = SplitMix64(seed: 0xD15_E7C1_2026)
        let adversarialTokens = [
            "192.168.0.0/16", "172.16.0.0/12", "10.0.0.0/8", "169.254.0.0/16",
            "192.168.200.0/22", "192.168.1.0/25", "10.0.0.0/7", "0.0.0.0/0",
            "::1", "[::1]/128", "[fd00::]/8", "::/0", "*.local", ".corp.internal",
            "localhost", "*", "?", "MAP * 1.2.3.4", "foo\nbar", "foo\0bar",
            "googleapis.com", "*.googleapis.com", "*.com", "192.168.1.0/99999999999"
        ]
        var totalPatternsChecked = 0
        for _ in 0..<1000 {
            let count = rng.nextInt(in: 1...8)
            let rawRules = (0..<count).map { _ in rng.pick(from: adversarialTokens) }.joined(separator: ",")
            let proxyHost = rng.nextBool() ? "127.0.0.1" : "::1"
            let excludes = NoProxyMatcher.hostResolverExcludePatterns(proxyHost: proxyHost, noProxy: rawRules)
            #expect(!excludes.isEmpty)
            #expect(excludes.first == proxyHost)
            #expect(excludes.count <= NoProxyMatcher.maxHostResolverExcludePatterns)
            #expect(Set(excludes).count == excludes.count)
            for pat in excludes {
                totalPatternsChecked += 1
                #expect(!pat.isEmpty && pat != "*" && pat != "?")
                #expect(!pat.contains(",") && !pat.contains(";"))
                #expect(!pat.unicodeScalars.contains(where: { $0.properties.isWhitespace || $0.value < 0x20 || $0.value == 0x7F }))
                for protectedHost in AntigravityLaunchOverrides.protectedNoProxyHosts {
                    #expect(!NoProxyMatcher.matchesHostResolverPattern(pat, host: protectedHost))
                    #expect(!NoProxyMatcher.matchesHostResolverPattern(pat, host: "www.\(protectedHost)"))
                }
            }
        }
        #expect(totalPatternsChecked > 2000)

        // 8. matchingRules(for:) returns exact offending rules without reconstructing NoProxyMatcher
        let conflictMatcher = NoProxyMatcher(raw: "localhost,192.168.0.0/16,.googleapis.com,*.google.com")
        #expect(conflictMatcher.matchingRules(for: "www.googleapis.com") == [".googleapis.com"])
        #expect(conflictMatcher.matchingRules(for: "accounts.google.com") == ["*.google.com"])
        #expect(conflictMatcher.matchingRules(for: "192.168.202.104") == ["192.168.0.0/16"])
        #expect(conflictMatcher.matchingRules(for: "example.org").isEmpty)
        #expect(NoProxyMatcher.maxHostResolverExcludePatterns == 256)

        // 9. Non-zero-host `/0` catch-all CIDRs & >253-byte RFC 1035 hostnames fail closed
        for catchAll in ["1.2.3.4/0", "fe80::/0", "::1/0", "[fe80::1]/0"] {
            let m = NoProxyMatcher(raw: "localhost,\(catchAll)")
            #expect(m.hasCatchAllCIDR, "Expected hasCatchAllCIDR for \(catchAll)")
            #expect(m.firstCatchAllCIDRRule == catchAll)
            #expect(m.hostResolverExcludePatterns(proxyHost: "127.0.0.1") == ["127.0.0.1", "localhost"])
        }
        let oversizedHost = String(repeating: "a", count: 250) + ".local"
        #expect(oversizedHost.utf8.count > 253)
        #expect(
            NoProxyMatcher.hostResolverExcludePatterns(proxyHost: "127.0.0.1", noProxy: oversizedHost) == ["127.0.0.1"],
            "RFC 1035 >253-byte hostnames must be rejected"
        )

        // 10. Chromium ProxyBypassRules glob wildcards (`*.*`, `**`, `?`, `*google*`, `*.google.*`, `googleapis.*`, `google?.com`)
        //     compile as globs for matches(host:)/matchingRules(for:) AND flag firstDisallowedWildcardRule fail-closed
        #expect(NoProxyMatcher(raw: "localhost,*.*").matches(host: "googleapis.com"))
        #expect(NoProxyMatcher(raw: "localhost,*.*").matches(host: "google.com"))
        #expect(NoProxyMatcher(raw: "localhost,**").matches(host: "antigravity.google"))
        #expect(NoProxyMatcher(raw: "localhost,*google*").matches(host: "googleapis.com"))
        #expect(NoProxyMatcher(raw: "localhost,*.google.*").matches(host: "www.google.com"))
        #expect(NoProxyMatcher(raw: "localhost,googleapis.*").matches(host: "googleapis.com"))
        #expect(NoProxyMatcher(raw: "localhost,google?.com").matches(host: "google1.com"))
        #expect(NoProxyMatcher(raw: "localhost,googl?.com").matches(host: "google.com"))

        for globRule in ["*.*", "**", "?", "*google*", "*.google.*", "googleapis.*", "google?.com"] {
            let m = NoProxyMatcher(raw: "localhost,\(globRule)")
            #expect(
                m.hasWildcardAll || m.firstDisallowedWildcardRule == globRule,
                "Expected disallowed wildcard detection for \(globRule)"
            )
            #expect(m.hostResolverExcludePatterns(proxyHost: "127.0.0.1") == ["127.0.0.1", "localhost"])
        }

        // Control chars & internal whitespace tokens flag hasForbiddenControlScalars / firstMalformedRule
        #expect(NoProxyMatcher(raw: "localhost,foo\u{001B}bar").hasForbiddenControlScalars)
        #expect(NoProxyMatcher(raw: "localhost,foo\u{000B}bar").hasForbiddenControlScalars)
        #expect(NoProxyMatcher(raw: "localhost,127.0.0.1 , MAP * 192.0.2.9").firstMalformedRule == "MAP * 192.0.2.9")
        // Clean spaces around commas remain valid
        let spacedClean = NoProxyMatcher(raw: "localhost, 127.0.0.1, *.local")
        #expect(!spacedClean.hasForbiddenControlScalars)
        #expect(spacedClean.firstMalformedRule == nil)
        #expect(spacedClean.firstDisallowedWildcardRule == nil)
    }

    @Test("NoProxyMatcher performance benchmark: 10,000 matches + 10,000 evaluateRoute + 10,000 star-bomb glob lookups")
    func noProxyMatcherPerformanceBenchmark() {
        let matcher = NoProxyMatcher(raw: ProxyConfig.defaultNoProxy + ",.corp.internal,[fd00::]/8")
        let probeHosts = [
            "192.168.202.104",
            "172.20.15.9",
            "172.217.160.14",
            "10.10.0.1",
            "169.254.169.254",
            "my-mac.local",
            "api.corp.internal",
            "www.googleapis.com",
            "::1",
            "fd12::1"
        ]

        // 1. 10,000 pre-compiled matches(host:) lookups
        let tMatchesStart = ContinuousClock.now
        var directMatchCount = 0
        var proxyMatchCount = 0
        for i in 0..<10_000 {
            if matcher.matches(host: probeHosts[i % probeHosts.count]) {
                directMatchCount += 1
            } else {
                proxyMatchCount += 1
            }
        }
        let matchesElapsed = tMatchesStart.duration(to: ContinuousClock.now)
        #expect(directMatchCount == 8_000)
        #expect(proxyMatchCount == 2_000)
        // Wall-clock budget allows 3-vCPU CI debug concurrency while still catching O(N^2) / ReDoS regressions.
        #expect(matchesElapsed < .seconds(2), "10,000 matches(host:) exceeded budget: \(matchesElapsed)")

        // 2. 10,000 pre-compiled evaluateRoute(host:proxyHost:) lookups
        let tEvalStart = ContinuousClock.now
        var evalDirectCount = 0
        var evalExcludeCount = 0
        for i in 0..<10_000 {
            if let verdict = matcher.evaluateRoute(host: probeHosts[i % probeHosts.count], proxyHost: "127.0.0.1") {
                if verdict.isDirect { evalDirectCount += 1 }
                if verdict.matchedResolverExcludePattern != nil { evalExcludeCount += 1 }
            }
        }
        let evalElapsed = tEvalStart.duration(to: ContinuousClock.now)
        #expect(evalDirectCount == 8_000)
        #expect(evalExcludeCount == 7_000) // fd12::1 is /8 IPv6 CIDR (direct bypass, no over-wide resolver exclude)
        #expect(evalElapsed < .seconds(2), "10,000 evaluateRoute lookups exceeded budget: \(evalElapsed)")

        // 3. 10,000 adversarial star-bomb glob lookups
        let bombPattern = "***a***b***c***d***e"
        let bombMissHost = "aaaaaaaaaaaaaaaaaaaaabbbbbbbbbbbbbbbbbbbbbcccccccccccccccccccccddddddddddddddddddddd"
        let bombHitHost = bombMissHost + "e"
        let tGlobStart = ContinuousClock.now
        var globHits = 0
        var globMisses = 0
        for i in 0..<10_000 {
            let host = (i & 1 == 0) ? bombMissHost : bombHitHost
            if NoProxyMatcher.matchesHostResolverPattern(bombPattern, host: host) {
                globHits += 1
            } else {
                globMisses += 1
            }
        }
        let globElapsed = tGlobStart.duration(to: ContinuousClock.now)
        #expect(globHits == 5_000)
        #expect(globMisses == 5_000)
        #expect(globElapsed < .seconds(2), "10,000 star-bomb glob lookups exceeded budget: \(globElapsed)")

        fputs(
            "[NoProxyMatcherBench] 10k matches=\(matchesElapsed), 10k evaluateRoute=\(evalElapsed), 10k star-bomb glob=\(globElapsed)\n",
            stderr
        )
    }

    // MARK: - CircularLogBuffer & v2 AppLogCategory Migration

    @Test("CircularLogBuffer capacity bound, FIFO overwrite, filtering, .diagnostics category & v1 category fallback (1,200 cases)")
    func circularLogBufferProperties() throws {
        // Exact 7-category set (no .singBox, no .runtime; includes .diagnostics and .compute)
        #expect(AppLogCategory.allCases == [.app, .proxy, .diagnostics, .antigravity, .compute, .storage, .system])
        #expect(AppLogCategory.diagnostics.rawValue == "diagnostics")
        #expect(AppLogCategory.diagnostics.displayName == "Diagnostics")
        #expect(AppLogCategory.compute.rawValue == "compute")
        #expect(AppLogCategory.compute.displayName == "Compute")

        // Codable round-trip for all 6 v2 categories + deterministic v1 legacy deserialization mapping
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for category in AppLogCategory.allCases {
            let encoded = try encoder.encode(category)
            let decoded = try decoder.decode(AppLogCategory.self, from: encoded)
            #expect(decoded == category)
        }

        // Legacy v1 category string fallback mappings:
        // "singBox" -> .proxy, "runtime" -> .antigravity, unknown -> .app
        #expect(try decoder.decode(AppLogCategory.self, from: Data(#""singBox""#.utf8)) == .proxy)
        #expect(try decoder.decode(AppLogCategory.self, from: Data(#""runtime""#.utf8)) == .antigravity)
        for unknownRaw in ["", "unknown", "legacyTelemetry", "futureCategory_v9"] {
            let decodedUnknown = try decoder.decode(AppLogCategory.self, from: Data("\"\(unknownRaw)\"".utf8))
            #expect(decodedUnknown == .app, "Expected unknown category '\(unknownRaw)' to fall back to .app")
        }

        // Full AppLogEntry JSONL record decoding with legacy category strings
        let legacySingBoxEntryJSON = #"{"id":1,"timestamp":1700000000,"level":1,"category":"singBox","source":"Legacy","message":"old proxy log"}"#
        let decodedSingBoxEntry = try decoder.decode(AppLogEntry.self, from: Data(legacySingBoxEntryJSON.utf8))
        #expect(decodedSingBoxEntry.category == .proxy)

        let legacyRuntimeEntryJSON = #"{"id":2,"timestamp":1700000001,"level":2,"category":"runtime","source":"Legacy","message":"old runtime log"}"#
        let decodedRuntimeEntry = try decoder.decode(AppLogEntry.self, from: Data(legacyRuntimeEntryJSON.utf8))
        #expect(decodedRuntimeEntry.category == .antigravity)

        let legacyUnknownEntryJSON = #"{"id":3,"timestamp":1700000002,"level":3,"category":"obsoleteChannel","source":"Legacy","message":"unknown channel"}"#
        let decodedUnknownEntry = try decoder.decode(AppLogEntry.self, from: Data(legacyUnknownEntryJSON.utf8))
        #expect(decodedUnknownEntry.category == .app)

        // 1,200 randomized FIFO, eviction, filtering & clear property cases
        var rng = SplitMix64(seed: 0xC0DE_0009)
        let levels = AppLogLevel.allCases
        let categories = AppLogCategory.allCases
        let tokens = ["alpha", "beta", "gamma", "diagnostics", "proxy", "timeout"]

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
        let decodedLegacy = try decoder.decode(AppPreferences.self, from: legacyJSON)
        #expect(decodedLegacy.logLevel == .info)

        let customPrefs = AppPreferences(appearance: .dark, logLevel: .debug)
        let encodedPrefs = try encoder.encode(customPrefs)
        let decodedPrefs = try decoder.decode(AppPreferences.self, from: encodedPrefs)
        #expect(decodedPrefs == customPrefs)
    }

    // MARK: - NetworkDiagnosticsMachine Randomized Sequence Property Test (>= 2,000 steps)

    @Test("NetworkDiagnosticsMachine randomized 3,000-step sequence property test asserts all 6 invariants at every step")
    func networkDiagnosticsMachineRandomSequenceProperties() {
        var rng = SplitMix64(seed: 0xD1A6_F511_2026)
        var machine = NetworkDiagnosticsMachine()
        var previousRunIDs: [UInt64] = [0]
        var highestAllocatedRunID: UInt64 = 0

        // Coverage counters proving all adversarial branches are genuinely exercised
        var completedReadyCount = 0
        var completedRestrictedCount = 0
        var completedBlockedCount = 0
        var staleCallbacksRejected = 0
        var prematureFinishesRejected = 0
        var cancelSettledToPrevious = 0
        var cancelSettledToUntested = 0
        var invalidatedFromCompleted = 0
        var invalidatedFromRunning = 0
        var invalidatedFromCanceling = 0

        let triggers = DiagnosticRunTrigger.allCases
        let invalidationReasons = DiagnosticInvalidationReason.allCases
        let allProbes = DiagnosticProbeID.allCases
        let failReasons: [LaunchBlockReason?] = [
            .unreachable,
            .httpOnlyPort,
            .authRequired,
            .egressBlocked,
            .internetFailed,
            .policyViolation,
            .originalAppRunning,
            nil
        ]

        func pickCandidateRunID(active: UInt64, staleBiasPercent: Int) -> UInt64 {
            let roll = rng.nextInt(in: 0...99)
            if active != 0 && roll >= staleBiasPercent {
                return active
            }
            // Inject stale runID: either an older runID, 0, or a future unallocated ID
            let staleChoice = rng.nextInt(in: 0...2)
            if staleChoice == 0 {
                return 0
            } else if staleChoice == 1, let old = previousRunIDs.last(where: { $0 != active }) {
                return old
            } else {
                return active &+ UInt64(rng.nextInt(in: 1...3))
            }
        }

        func makeRandomProbeResult(for probe: DiagnosticProbeID) -> DiagnosticProbeResult {
            let sevRoll = rng.nextInt(in: 0...99)
            if sevRoll < 52 {
                return DiagnosticProbeResult(probe: probe, severity: .pass, summary: "pass", latencyMs: rng.nextInt(in: 5...180))
            } else if sevRoll < 72 {
                return DiagnosticProbeResult(probe: probe, severity: .warn, summary: "warn", latencyMs: rng.nextInt(in: 200...900))
            } else if sevRoll < 88 {
                let reason = rng.pick(from: failReasons)
                return DiagnosticProbeResult(probe: probe, severity: .fail, summary: "fail", blockReason: reason)
            } else {
                return .skipped(probe: probe, summary: "skipped")
            }
        }

        for step in 0..<3000 {
            let before = machine.state
            let beforeActive = before.activeRunID

            // Generate state-aware adversarial event mix so all lifecycle transitions get dense coverage
            let event: NetworkDiagnosticsMachine.Event = {
                let roll = rng.nextInt(in: 0...99)
                switch before {
                case .untested, .completed, .stale:
                    if roll < 45 {
                        return .start(trigger: rng.pick(from: triggers))
                    } else if roll < 65 {
                        return .invalidate(rng.pick(from: invalidationReasons))
                    } else if roll < 80 {
                        let staleID = pickCandidateRunID(active: 0, staleBiasPercent: 100)
                        let probe = rng.pick(from: allProbes)
                        return rng.nextBool()
                            ? .probeCompleted(runID: staleID, result: makeRandomProbeResult(for: probe))
                            : .finishRun(runID: staleID, endpointSummary: "127.0.0.1:7897", elapsedMs: 12)
                    } else if roll < 90 {
                        let staleID = pickCandidateRunID(active: 0, staleBiasPercent: 100)
                        return rng.nextBool()
                            ? .probeStarted(runID: staleID, probe: rng.pick(from: allProbes))
                            : .cancelSettled(runID: staleID)
                    } else if roll < 95 {
                        return .requestCancel
                    } else {
                        return .reset
                    }

                case .running(_, _, _, let rows, _):
                    let nextUnfinished = allProbes.first(where: { !rows[$0.rawValue].isFinished })
                    if roll < 12 {
                        // Start next probe (or stale/already-finished probe)
                        let id = pickCandidateRunID(active: beforeActive, staleBiasPercent: 25)
                        let probe = nextUnfinished ?? rng.pick(from: allProbes)
                        return .probeStarted(runID: id, probe: probe)
                    } else if roll < 56 {
                        // Complete next unfinished probe (or inject stale/duplicate probeCompleted)
                        let id = pickCandidateRunID(active: beforeActive, staleBiasPercent: 20)
                        let probe = (rng.nextInt(in: 0...9) < 8) ? (nextUnfinished ?? rng.pick(from: allProbes)) : rng.pick(from: allProbes)
                        return .probeCompleted(runID: id, result: makeRandomProbeResult(for: probe))
                    } else if roll < 76 {
                        // Attempt finishRun (hits both complete 5/5 and premature <5/5, plus stale runID)
                        let id = pickCandidateRunID(active: beforeActive, staleBiasPercent: 20)
                        return .finishRun(runID: id, endpointSummary: "127.0.0.1:7897", elapsedMs: rng.nextInt(in: 1...500))
                    } else if roll < 84 {
                        return .requestCancel
                    } else if roll < 90 {
                        return .invalidate(rng.pick(from: invalidationReasons))
                    } else if roll < 95 {
                        // Concurrent start while busy (must be rejected)
                        return .start(trigger: rng.pick(from: triggers))
                    } else if roll < 98 {
                        // Spurious cancelSettled while running (must be rejected)
                        let id = pickCandidateRunID(active: beforeActive, staleBiasPercent: 50)
                        return .cancelSettled(runID: id)
                    } else {
                        return .reset
                    }

                case .canceling:
                    if roll < 42 {
                        let id = pickCandidateRunID(active: beforeActive, staleBiasPercent: 25)
                        return .cancelSettled(runID: id)
                    } else if roll < 58 {
                        return .invalidate(rng.pick(from: invalidationReasons))
                    } else if roll < 74 {
                        // Late finishRun while canceling (must NEVER emit notifyVerdict)
                        let id = pickCandidateRunID(active: beforeActive, staleBiasPercent: 50)
                        return .finishRun(runID: id, endpointSummary: "127.0.0.1:7897", elapsedMs: 50)
                    } else if roll < 86 {
                        let id = pickCandidateRunID(active: beforeActive, staleBiasPercent: 50)
                        return .probeCompleted(runID: id, result: makeRandomProbeResult(for: rng.pick(from: allProbes)))
                    } else if roll < 94 {
                        return .start(trigger: rng.pick(from: triggers))
                    } else if roll < 98 {
                        return .requestCancel
                    } else {
                        return .reset
                    }
                }
            }()

            let effects = machine.transition(event)
            let after = machine.state

            // Track newly allocated runIDs for monotonicity & stale-ID injection
            if case .beginExecution(let allocatedID, _) = effects.first {
                #expect(allocatedID > highestAllocatedRunID, "Step \(step): runID must increase strictly")
                highestAllocatedRunID = allocatedID
                previousRunIDs.append(allocatedID)
                if previousRunIDs.count > 16 {
                    previousRunIDs.removeFirst()
                }
            }

            // -----------------------------------------------------------------
            // Invariant 1: DiagAtMostOneActiveRun
            // -----------------------------------------------------------------
            #expect(
                (after.isRunning || after.isCanceling) == (after.activeRunID != 0),
                "Step \(step): activeRunID must be non-zero iff running or canceling"
            )
            if before.isBusy, case .start = event {
                #expect(after == before && effects == [.none], "Step \(step): concurrent .start while busy must be rejected")
            }

            // -----------------------------------------------------------------
            // Invariant 2: DiagStaleCallbackRejected
            // -----------------------------------------------------------------
            let callbackRunID: UInt64? = {
                switch event {
                case .probeStarted(let id, _),
                     .probeCompleted(let id, _),
                     .finishRun(let id, _, _),
                     .cancelSettled(let id):
                    return id
                case .start, .requestCancel, .invalidate, .reset:
                    return nil
                }
            }()
            if let callbackRunID, callbackRunID != beforeActive {
                #expect(
                    after == before && effects == [.none],
                    "Step \(step): stale callback runID=\(callbackRunID) (active=\(beforeActive)) must be ignored"
                )
                staleCallbacksRejected += 1
            }

            // -----------------------------------------------------------------
            // Invariant 3: DiagCancelAlwaysSettles
            // -----------------------------------------------------------------
            if case .canceling(let activeID, let invalidated, let prev) = before,
               case .cancelSettled(let id) = event,
               id == activeID
            {
                #expect(effects == [.notifyCancelled(runID: activeID)], "Step \(step): cancelSettled must emit notifyCancelled")
                #expect(after.activeRunID == 0 && !after.isBusy, "Step \(step): cancelSettled must settle to inactive state")
                if !invalidated, let prev {
                    #expect(after == .completed(prev), "Step \(step): uninvalidated cancel must atomically restore previous result")
                    cancelSettledToPrevious += 1
                } else {
                    #expect(after == .untested, "Step \(step): invalidated or fresh cancel must settle to .untested")
                    cancelSettledToUntested += 1
                }
            }

            // -----------------------------------------------------------------
            // Invariant 4: DiagNoVerdictWhileCanceling
            // -----------------------------------------------------------------
            let emittedVerdict = effects.contains { eff in
                if case .notifyVerdict = eff { return true }
                return false
            }
            if before.isCanceling || after.isCanceling {
                #expect(!emittedVerdict, "Step \(step): notifyVerdict must NEVER be emitted while canceling")
            }
            if after.isCanceling {
                #expect(after.verdict == nil, "Step \(step): canceling state must never expose a fresh verdict")
            }

            // -----------------------------------------------------------------
            // Invariant 5: DiagInvalidationClearsFreshness
            // -----------------------------------------------------------------
            if case .invalidate(let reason) = event {
                #expect(after.freshResult == nil && after.verdict == nil, "Step \(step): invalidate must clear freshness")
                switch before {
                case .untested:
                    #expect(after == .untested && effects == [.none])
                case .completed(let result):
                    #expect(after == .stale(previous: result, reason: reason) && effects == [.none])
                    invalidatedFromCompleted += 1
                case .stale(let prev, _):
                    #expect(after == .stale(previous: prev, reason: reason) && effects == [.none])
                case .running(let activeID, _, _, _, _):
                    #expect(after == .canceling(runID: activeID, invalidatedDuringCancel: true, previous: nil))
                    #expect(effects == [.cancelExecution(runID: activeID)])
                    invalidatedFromRunning += 1
                case .canceling(let activeID, _, _):
                    #expect(after == .canceling(runID: activeID, invalidatedDuringCancel: true, previous: nil))
                    #expect(effects == [.none])
                    invalidatedFromCanceling += 1
                }
            }

            // -----------------------------------------------------------------
            // Invariant 6: DiagFixedFiveRows & premature finishRun rejection
            // -----------------------------------------------------------------
            #expect(after.displayRows.count == 5, "Step \(step): displayRows must always have 5 rows")
            switch after {
            case .running(_, _, _, let rows, _):
                #expect(rows.count == 5, "Step \(step): running rows must always have 5 elements")
            case .completed(let session):
                #expect(session.rows.count == 5, "Step \(step): completed session must always have 5 rows")
                #expect(session.rows.map(\.probe) == DiagnosticProbeID.allCases)
                #expect(session.verdict == NetworkDiagnosticsMachine.reduceVerdict(from: session.rows))
            case .untested, .canceling, .stale:
                break
            }

            if case .running(let activeID, _, _, let rows, _) = before,
               case .finishRun(let id, _, _) = event,
               id == activeID
            {
                if rows.allSatisfy(\.isFinished) {
                    guard case .completed(let session) = after else {
                        Issue.record("Step \(step): expected .completed after all 5 probes finished")
                        return
                    }
                    #expect(effects == [.notifyVerdict(runID: activeID, result: session)])
                    switch session.verdict {
                    case .ready: completedReadyCount += 1
                    case .restricted: completedRestrictedCount += 1
                    case .blocked: completedBlockedCount += 1
                    }
                } else {
                    #expect(after == before && effects == [.none], "Step \(step): premature finishRun must be rejected")
                    prematureFinishesRejected += 1
                }
            }
        }

        // Assert genuine branch coverage across all lifecycle paths
        #expect(completedReadyCount > 0)
        #expect(completedRestrictedCount > 0)
        #expect(completedBlockedCount > 0)
        #expect(staleCallbacksRejected > 0)
        #expect(prematureFinishesRejected > 0)
        #expect(cancelSettledToPrevious > 0)
        #expect(cancelSettledToUntested > 0)
        #expect(invalidatedFromCompleted > 0)
        #expect(invalidatedFromRunning > 0)
        #expect(invalidatedFromCanceling > 0)
    }

    @Test("NetworkDiagnosticsMachine.reduceVerdict fails closed on empty, partial, all-skipped, and non-passing singleInstance rows")
    func networkDiagnosticsReduceVerdictFailClosed() {
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: []) == .blocked(.internetFailed))

        let allSkipped = DiagnosticProbeID.allCases.map {
            DiagnosticProbeResult.skipped(probe: $0, summary: "skipped")
        }
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: allSkipped) == .blocked(.internetFailed))

        // Finishing a run where all 5 probes were skipped MUST produce .blocked(.internetFailed), never .ready
        var machine = NetworkDiagnosticsMachine()
        let startEffects = machine.transition(.start(trigger: .preLaunchGate))
        guard case .beginExecution(let runID, _) = startEffects.first else {
            Issue.record("Expected beginExecution")
            return
        }
        for row in allSkipped {
            _ = machine.transition(.probeCompleted(runID: runID, result: row))
        }
        let finishEffects = machine.transition(.finishRun(runID: runID, endpointSummary: "127.0.0.1:7897", elapsedMs: 12))
        guard case .notifyVerdict(_, let session) = finishEffects.first else {
            Issue.record("Expected notifyVerdict")
            return
        }
        #expect(session.verdict == .blocked(.internetFailed))

        // 4 pass + singleInstance skipped -> fail-closed
        let missingSingleInstancePass = DiagnosticProbeID.allCases.map { probe -> DiagnosticProbeResult in
            if probe == .singleInstance {
                return .skipped(probe: probe, summary: "skipped")
            }
            return DiagnosticProbeResult(probe: probe, severity: .pass, summary: "ok")
        }
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: missingSingleInstancePass) == .blocked(.internetFailed))

        // 4 pass + singleInstance failed with originalAppRunning -> preserves exact block reason
        let singleInstanceConflict = DiagnosticProbeID.allCases.map { probe -> DiagnosticProbeResult in
            if probe == .singleInstance {
                return DiagnosticProbeResult(probe: probe, severity: .fail, summary: "conflict", blockReason: .originalAppRunning)
            }
            return DiagnosticProbeResult(probe: probe, severity: .pass, summary: "ok")
        }
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: singleInstanceConflict) == .blocked(.originalAppRunning))

        // 3 pass + 1 warn + singleInstance pass -> .restricted
        let validRestricted = DiagnosticProbeID.allCases.map { probe -> DiagnosticProbeResult in
            if probe == .egressGeo {
                return DiagnosticProbeResult(probe: probe, severity: .warn, summary: "restricted region")
            }
            return DiagnosticProbeResult(probe: probe, severity: .pass, summary: "ok")
        }
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: validRestricted) == .restricted)

        // All 5 pass -> .ready
        let validReady = DiagnosticProbeID.allCases.map {
            DiagnosticProbeResult(probe: $0, severity: .pass, summary: "ok")
        }
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: validReady) == .ready)
    }

    // MARK: - Antigravity v4 Launch Overrides, Reset Defaults & Target Lifecycle Contracts

    @Test("ProxyConfig.launchOverrides decodes legacy JSON safely, rejects protected proxy flags/env/NO_PROXY, and resets cleanly while preserving endpoint")
    func antigravityLaunchOverridesValidationAndReset() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        // 1. Legacy JSON without `launchOverrides` decodes cleanly to `.default`
        let legacyWithoutOverrides = """
        {
          "routingMode": "externalProxy",
          "preset": "clash-verge",
          "portMode": "mixed",
          "host": "127.0.0.1",
          "mixedPort": 7897,
          "socksPort": 7897,
          "httpPort": 7897,
          "httpsPort": 7897,
          "noProxy": "\(ProxyConfig.defaultNoProxy)",
          "preLaunchGateEnabled": true,
          "blockUDP": true
        }
        """
        let decodedLegacy = try decoder.decode(ProxyConfig.self, from: Data(legacyWithoutOverrides.utf8))
        #expect(decodedLegacy.launchOverrides == .default)
        #expect(!decodedLegacy.hasCustomAntigravityLaunchSettings)
        try decodedLegacy.validateAntigravityLaunchSettings()

        var legacyCustomNoProxy = decodedLegacy
        legacyCustomNoProxy.noProxy = "localhost,127.0.0.1"
        #expect(legacyCustomNoProxy.hasCustomAntigravityLaunchSettings)

        // 2. Full custom overrides round-trip through Codable cleanly
        var customConfig = ProxyConfig(
            routingMode: .externalProxy,
            preset: .custom,
            portMode: .split,
            host: "127.0.0.1",
            mixedPort: 7897,
            socksPort: 10808,
            httpPort: 10809,
            httpsPort: 10810,
            noProxy: "localhost,127.0.0.1,.corp.local",
            selectedSourceAppPath: "/tmp/MockTarget.app",
            preLaunchGateEnabled: false,
            blockUDP: false,
            launchOverrides: AntigravityLaunchOverrides(
                customAppArguments: ["--new-window", "--disable-gpu"],
                customEnvironment: ["ELECTRON_ENABLE_LOGGING": "1", "MY_CUSTOM_FLAG": "on"],
                customAgyPath: "/opt/homebrew/bin/agy",
                agyTerminalApp: .ghostty,
                customAgyArguments: ["--profile", "work"]
            )
        )
        #expect(customConfig.hasCustomAntigravityLaunchSettings)
        try customConfig.validateAntigravityLaunchSettings()

        let encoded = try encoder.encode(customConfig)
        let roundTripped = try decoder.decode(ProxyConfig.self, from: encoded)
        #expect(roundTripped == customConfig)

        // 3. Protected Chromium proxy flags MUST be rejected (exact, =value, and case-insensitive)
        let forbiddenFlags = [
            "--proxy-server",
            "--proxy-server=direct://",
            "--PROXY-SERVER=http://127.0.0.1:1",
            "--proxy-bypass-list=*",
            "--host-resolver-rules=MAP * 127.0.0.1",
            "--disable-quic",
            "--force-webrtc-ip-handling-policy=default"
        ]
        for flag in forbiddenFlags {
            let bad = AntigravityLaunchOverrides(customAppArguments: [flag])
            #expect(throws: AntigravityLaunchOverrideValidationError.protectedAppFlag(flag)) {
                try bad.validate()
            }
        }

        // 4. Protected proxy environment variables MUST be rejected (case-insensitive)
        let forbiddenEnvKeys = [
            "HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy",
            "ALL_PROXY", "all_proxy", "NO_PROXY", "no_proxy", "NODE_USE_ENV_PROXY"
        ]
        for key in forbiddenEnvKeys {
            let bad = AntigravityLaunchOverrides(customEnvironment: [key: "http://127.0.0.1:9999"])
            #expect(throws: AntigravityLaunchOverrideValidationError.protectedEnvironmentKey(key)) {
                try bad.validate()
            }
        }

        // 5. Malformed env keys (including leading/trailing whitespace), newline/NUL values, and unsafe agy path/args are rejected
        #expect(throws: AntigravityLaunchOverrideValidationError.invalidEnvironmentKey("1INVALID")) {
            try AntigravityLaunchOverrides(customEnvironment: ["1INVALID": "1"]).validate()
        }
        for whitespaceKey in [" FOO", "FOO ", " FOO ", "\tFOO"] {
            #expect(!AntigravityLaunchOverrides.isValidEnvironmentKey(whitespaceKey))
            #expect(throws: AntigravityLaunchOverrideValidationError.invalidEnvironmentKey(whitespaceKey)) {
                try AntigravityLaunchOverrides(customEnvironment: [whitespaceKey: "1"]).validate()
            }
        }
        #expect(throws: AntigravityLaunchOverrideValidationError.invalidEnvironmentValue(key: "GOOD_KEY")) {
            try AntigravityLaunchOverrides(customEnvironment: ["GOOD_KEY": "line1\nline2"]).validate()
        }
        for controlOnlyPath in ["/tmp/agy\nrm", "\n", "   \n   ", "\r", "\0"] {
            let badPathOverrides = AntigravityLaunchOverrides(customAgyPath: controlOnlyPath)
            #expect(throws: AntigravityLaunchOverrideValidationError.invalidCustomAgyPath(controlOnlyPath)) {
                try badPathOverrides.validate()
            }
            #expect(throws: AntigravityLaunchOverrideValidationError.invalidCustomAgyPath(controlOnlyPath)) {
                _ = try badPathOverrides.normalizedCustomAgyPath()
            }
        }
        #expect(throws: AntigravityLaunchOverrideValidationError.invalidAgyArgument("--bad\0arg")) {
            try AntigravityLaunchOverrides(customAgyArguments: ["--bad\0arg"]).validate()
        }

        // 6. Protected NO_PROXY host & catch-all rules (`*`, `0.0.0.0/0`, `::/0`, `[::]/0`, `.google`) are caught by validateAntigravityLaunchSettings()
        for badNoProxy in [
            "localhost,127.0.0.1,.googleapis.com",
            "localhost,*",
            "localhost,0.0.0.0/0",
            "localhost,::/0",
            "localhost,[::]/0",
            "localhost,.google"
        ] {
            var leakyNoProxy = ProxyConfig()
            leakyNoProxy.noProxy = badNoProxy
            #expect(!leakyNoProxy.antigravityLaunchValidationIssues().isEmpty, "Expected validation issue for noProxy=\(badNoProxy)")
            #expect(throws: AntigravityLaunchOverrideValidationError.self) {
                try leakyNoProxy.validateAntigravityLaunchSettings()
            }
        }

        // 7. resetAntigravityLaunchDefaults() resets launch policy & overrides while preserving proxy host/ports/preset
        customConfig.resetAntigravityLaunchDefaults()
        #expect(customConfig.routingMode == .externalProxy)
        #expect(customConfig.preset == .custom)
        #expect(customConfig.portMode == .split)
        #expect(customConfig.host == "127.0.0.1")
        #expect(customConfig.socksPort == 10808)
        #expect(customConfig.httpPort == 10809)
        #expect(customConfig.httpsPort == 10810)
        #expect(customConfig.noProxy == ProxyConfig.defaultNoProxy)
        #expect(customConfig.selectedSourceAppPath == nil)
        #expect(customConfig.preLaunchGateEnabled == true)
        #expect(customConfig.blockUDP == true)
        #expect(customConfig.launchOverrides == .default)
        #expect(!customConfig.hasCustomAntigravityLaunchSettings)
    }

    @Test("AntigravityTargetLifecycleMachine enforces 800ms post-ignition Coyote Time guard, monotonic generation filtering, and target-scoped verdict isolation")
    func antigravityTargetLifecycleCoyoteGuardAndTargetVerdictIsolation() {
        var machine = AntigravityTargetLifecycleMachine(target: .app)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let gateEffects = machine.transition(.requestLaunch)
        #expect(gateEffects == [.beginDiagnosticsGate(target: .app, generation: 1)])
        #expect(machine.state == .gating(generation: 1))

        // Stale generation completions MUST be dropped
        #expect(machine.transition(.gatePassed(generation: 99)) == [.none])
        #expect(machine.state == .gating(generation: 1))

        let launchEffects = machine.transition(.gatePassed(generation: 1))
        #expect(launchEffects == [.launchTarget(target: .app, generation: 1)])
        #expect(machine.state == .launching(generation: 1))

        _ = machine.transition(.launchSucceeded(generation: 1, pid: 44100, ignitedAt: t0))
        #expect(machine.isRunning)
        #expect(machine.managedPID == 44100)

        // Within 800ms Coyote Time guard -> requestStop is safely ignored
        let tEarly = t0.addingTimeInterval(0.35)
        #expect(machine.coyoteGuardActive(now: tEarly))
        #expect(!machine.canStop(now: tEarly))
        #expect(machine.transition(.requestStop(now: tEarly)) == [.none])
        #expect(machine.isRunning)

        // `.reset` while `.running` MUST NOT silently drop the live managed PID
        #expect(machine.transition(.reset) == [.none])
        #expect(machine.state == .running(pid: 44100, ignitedAt: t0))

        // At >= 800ms -> requestStop transitions to .stopping and emits .terminateManagedProcess
        let tReady = t0.addingTimeInterval(0.85)
        #expect(!machine.coyoteGuardActive(now: tReady))
        #expect(machine.canStop(now: tReady))
        let stopEffects = machine.transition(.requestStop(now: tReady))
        #expect(stopEffects == [.terminateManagedProcess(target: .app, pid: 44100)])
        #expect(machine.state == .stopping(pid: 44100))

        // `.reset` while `.stopping` MUST also preserve the live PID
        #expect(machine.transition(.reset) == [.none])
        #expect(machine.state == .stopping(pid: 44100))

        // `.stopFailed` returns to `.running(pid: 44100, ignitedAt: t0)` preserving original ignitedAt & preventing duplicate launch
        #expect(machine.transition(.stopFailed(pid: 44100, message: "EPERM")) == [.none])
        #expect(machine.state == .running(pid: 44100, ignitedAt: t0))
        #expect(machine.failureMessage == "EPERM")
        #expect(machine.transition(.requestLaunch) == [.none], "Must not allow duplicate launch while PID 44100 is still running")
        #expect(machine.canStop(now: tReady), "Original ignitedAt preserved so Stop retry is immediately allowed without re-arming Coyote Time")

        // Retry stop -> `.stopTimedOut` also keeps tracking PID 44100 in `.running`
        #expect(machine.transition(.requestStop(now: tReady)) == [.terminateManagedProcess(target: .app, pid: 44100)])
        #expect(machine.failureMessage == nil)
        #expect(machine.transition(.stopTimedOut(pid: 44100)) == [.none])
        #expect(machine.state == .running(pid: 44100, ignitedAt: t0))
        #expect(machine.failureMessage != nil)

        // Final stop -> mismatched PID stopCompleted is ignored; matching PID settles cleanly to .idle
        #expect(machine.transition(.requestStop(now: tReady)) == [.terminateManagedProcess(target: .app, pid: 44100)])
        #expect(machine.transition(.stopCompleted(pid: 99999)) == [.none])
        #expect(machine.state == .stopping(pid: 44100))
        _ = machine.transition(.stopCompleted(pid: 44100))
        #expect(machine.state == .idle)
        #expect(machine.failureMessage == nil)

        // Target-scoped verdict isolation: Probe 5 App conflict blocks .app ONLY, never .cli
        let rowsAppConflictOnly: [DiagnosticProbeResult] = DiagnosticProbeID.allCases.map { probe in
            if probe == .singleInstance {
                return DiagnosticProbeResult(
                    probe: .singleInstance,
                    severity: .fail,
                    summary: "App conflict",
                    blockReason: .originalAppRunning,
                    targetReadiness: DiagnosticTargetReadiness(
                        app: .fail(.originalAppRunning),
                        cli: .pass
                    )
                )
            }
            return DiagnosticProbeResult(probe: probe, severity: .pass, summary: "ok")
        }
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: rowsAppConflictOnly, for: .app) == .blocked(.originalAppRunning))
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: rowsAppConflictOnly, for: .cli) == .ready)
    }
}
