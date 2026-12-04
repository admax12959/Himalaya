import Foundation

/// High-level outbound routing topology for Himalaya and direct-launched Antigravity / `agy` CLI.
public enum ProxyRoutingMode: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    /// Route through an explicit external proxy endpoint (mixed-port, split ports, or SOCKS5-only).
    case externalProxy
    /// Transparent gateway or direct network mode (bypass router / TUN / system VPN / direct).
    /// Requires no local proxy port and never injects local proxy flags or env vars into child processes.
    case direct
}

public enum ProxyPortMode: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case mixed
    case split
    case socks5Only
}

public enum ProxyConfigValidationError: Error, Sendable, Equatable {
    case emptyHost
    case invalidHostCharacters
    case invalidSocksPort(Int)
    case invalidHttpPort(Int)
    case invalidHttpsPort(Int)
}

/// Global external proxy configuration and direct-launch Antigravity policy settings.
///
/// v2 persists only clean external-proxy fields. Decoding transparently migrates v1 JSON payloads
/// (including historical legacy keys) with fail-safe field fallbacks so app startup never crashes.
public struct ProxyConfig: Codable, Sendable, Equatable, Hashable {
    public var routingMode: ProxyRoutingMode
    public var preset: ProxyPreset
    public var portMode: ProxyPortMode
    public var host: String
    public var mixedPort: Int
    public var socksPort: Int
    public var httpPort: Int
    public var httpsPort: Int
    public var noProxy: String

    // Antigravity direct-launch policy settings persisted alongside proxy config.
    public var selectedSourceAppPath: String?
    public var preLaunchGateEnabled: Bool
    public var blockUDP: Bool

    public static let defaultNoProxy = "localhost,127.0.0.1,::1,127.0.0.0/8,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,169.254.0.0/16,*.local"

    private static let defaultRoutingMode: ProxyRoutingMode = .externalProxy
    private static let defaultPreset: ProxyPreset = .clashVerge
    private static let defaultPortMode: ProxyPortMode = .mixed
    private static let defaultHost = "127.0.0.1"
    private static let defaultPort = 7897

    public init(
        routingMode: ProxyRoutingMode = .externalProxy,
        preset: ProxyPreset = .clashVerge,
        portMode: ProxyPortMode = .mixed,
        host: String = "127.0.0.1",
        mixedPort: Int = 7897,
        socksPort: Int = 7897,
        httpPort: Int = 7897,
        httpsPort: Int = 7897,
        noProxy: String = ProxyConfig.defaultNoProxy,
        selectedSourceAppPath: String? = nil,
        preLaunchGateEnabled: Bool = true,
        blockUDP: Bool = true
    ) {
        self.routingMode = routingMode
        self.preset = preset
        self.portMode = portMode
        self.host = host
        self.mixedPort = mixedPort
        self.socksPort = socksPort
        self.httpPort = httpPort
        self.httpsPort = httpsPort
        self.noProxy = noProxy
        self.selectedSourceAppPath = selectedSourceAppPath
        self.preLaunchGateEnabled = preLaunchGateEnabled
        self.blockUDP = blockUDP
    }

    public var usesExternalProxy: Bool {
        routingMode == .externalProxy
    }

    public var supportsHTTPProxy: Bool {
        routingMode == .externalProxy && portMode != .socks5Only
    }

    public var effectiveSocksPort: Int {
        switch portMode {
        case .mixed:
            return mixedPort
        case .split, .socks5Only:
            return socksPort
        }
    }

    public var effectiveHttpPort: Int {
        switch portMode {
        case .mixed:
            return mixedPort
        case .split:
            return httpPort
        case .socks5Only:
            return socksPort
        }
    }

    public var effectiveHttpsPort: Int {
        switch portMode {
        case .mixed:
            return mixedPort
        case .split:
            return httpsPort
        case .socks5Only:
            return socksPort
        }
    }

    public var normalizedHost: String {
        Self.normalizeHost(host)
    }

    public var formattedHostForURL: String {
        let h = normalizedHost
        if h.contains(":") {
            return "[\(h)]"
        }
        return h
    }

    public func validate() throws(ProxyConfigValidationError) {
        guard routingMode == .externalProxy else {
            return
        }
        let h = normalizedHost
        if h.isEmpty {
            throw .emptyHost
        }
        if h.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "@" || $0 == "\n" || $0 == "\r" }) {
            throw .invalidHostCharacters
        }
        guard Self.isValidPort(effectiveSocksPort) else {
            throw .invalidSocksPort(effectiveSocksPort)
        }
        if portMode != .socks5Only {
            guard Self.isValidPort(effectiveHttpPort) else {
                throw .invalidHttpPort(effectiveHttpPort)
            }
            guard Self.isValidPort(effectiveHttpsPort) else {
                throw .invalidHttpsPort(effectiveHttpsPort)
            }
        }
    }

    public mutating func apply(preset: ProxyPreset) {
        self.routingMode = .externalProxy
        self.preset = preset
        guard let spec = preset.defaults else { return }
        self.host = spec.host
        self.portMode = spec.portMode
        self.mixedPort = spec.mixedPort
        self.socksPort = spec.socksPort
        self.httpPort = spec.httpPort
        self.httpsPort = spec.httpsPort
    }

    private static func normalizeHost(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count > 2 {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func isValidHost(_ raw: String) -> Bool {
        let normalized = normalizeHost(raw)
        guard !normalized.isEmpty else { return false }
        return !normalized.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "@" || $0 == "\n" || $0 == "\r" })
    }

    private static func isValidPort(_ port: Int) -> Bool {
        (1...65535).contains(port)
    }

    private enum CodingKeys: String, CodingKey {
        case routingMode
        case preset
        case portMode
        case host
        case mixedPort
        case socksPort
        case httpPort
        case httpsPort
        case noProxy
        case selectedSourceAppPath
        case preLaunchGateEnabled
        case blockUDP
    }

    public init(from decoder: any Decoder) throws {
        enum LegacyCodingKeys: String, CodingKey {
            case sourceMode
            case savedExternalProfile
            case port
        }

        struct LegacyExternalProfile: Decodable {
            let preset: String?
            let portMode: String?
            let host: String?
            let mixedPort: Int?
            let socksPort: Int?
            let httpPort: Int?
            let httpsPort: Int?
        }

        let c = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)

        let decodedRoutingMode = ((try? c.decodeIfPresent(String.self, forKey: .routingMode)) ?? nil)
            .flatMap(ProxyRoutingMode.init(rawValue:)) ?? Self.defaultRoutingMode
        self.routingMode = decodedRoutingMode

        let rawSourceMode = (try? legacy.decodeIfPresent(String.self, forKey: .sourceMode)) ?? nil
        let isLegacyManagedMode = (rawSourceMode == "managedSingBox")

        if isLegacyManagedMode {
            if let saved = (try? legacy.decodeIfPresent(LegacyExternalProfile.self, forKey: .savedExternalProfile)) ?? nil,
               let migrated = Self.resolveLegacySavedProfile(
                   presetRaw: saved.preset,
                   portModeRaw: saved.portMode,
                   hostRaw: saved.host,
                   mixedPort: saved.mixedPort,
                   socksPort: saved.socksPort,
                   httpPort: saved.httpPort,
                   httpsPort: saved.httpsPort
               )
            {
                // Case A: Legacy managed mode with a valid saved external profile -> restore user's external settings.
                self.preset = migrated.preset
                self.portMode = migrated.portMode
                self.host = migrated.host
                self.mixedPort = migrated.mixedPort
                self.socksPort = migrated.socksPort
                self.httpPort = migrated.httpPort
                self.httpsPort = migrated.httpsPort
            } else {
                // Case B: Legacy managed mode without a valid saved external profile -> migrate to clean v2 defaults (7897),
                // avoiding dead port 2081 after built-in daemon removal.
                self.preset = Self.defaultPreset
                self.portMode = Self.defaultPortMode
                self.host = Self.defaultHost
                self.mixedPort = Self.defaultPort
                self.socksPort = Self.defaultPort
                self.httpPort = Self.defaultPort
                self.httpsPort = Self.defaultPort
            }
        } else {
            // Case C: Legacy external mode or pure v2 JSON -> decode top-level fields with safe fallbacks.
            let decodedPreset = ((try? c.decodeIfPresent(String.self, forKey: .preset)) ?? nil)
                .flatMap(ProxyPreset.init(rawValue:)) ?? Self.defaultPreset
            let decodedPortMode = ((try? c.decodeIfPresent(String.self, forKey: .portMode)) ?? nil)
                .flatMap(ProxyPortMode.init(rawValue:)) ?? Self.defaultPortMode
            let decodedHostRaw = (try? c.decodeIfPresent(String.self, forKey: .host)) ?? nil
            let resolvedHost: String
            if let decodedHostRaw, Self.isValidHost(decodedHostRaw) {
                resolvedHost = decodedHostRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                resolvedHost = Self.defaultHost
            }

            let legacySinglePortRaw = (try? legacy.decodeIfPresent(Int.self, forKey: .port)) ?? nil
            let legacySinglePort = legacySinglePortRaw.flatMap { Self.isValidPort($0) ? $0 : nil }
            let inheritedFallbackPort = legacySinglePort ?? Self.defaultPort

            let rawMixed = (try? c.decodeIfPresent(Int.self, forKey: .mixedPort)) ?? nil
            let resolvedMixed: Int
            if let rawMixed {
                resolvedMixed = Self.isValidPort(rawMixed) ? rawMixed : Self.defaultPort
            } else {
                resolvedMixed = inheritedFallbackPort
            }

            let rawSocks = (try? c.decodeIfPresent(Int.self, forKey: .socksPort)) ?? nil
            let resolvedSocks: Int
            if let rawSocks {
                resolvedSocks = Self.isValidPort(rawSocks) ? rawSocks : Self.defaultPort
            } else {
                resolvedSocks = resolvedMixed
            }

            let rawHttp = (try? c.decodeIfPresent(Int.self, forKey: .httpPort)) ?? nil
            let resolvedHttp: Int
            if let rawHttp {
                resolvedHttp = Self.isValidPort(rawHttp) ? rawHttp : Self.defaultPort
            } else {
                resolvedHttp = resolvedMixed
            }

            let rawHttps = (try? c.decodeIfPresent(Int.self, forKey: .httpsPort)) ?? nil
            let resolvedHttps: Int
            if let rawHttps {
                resolvedHttps = Self.isValidPort(rawHttps) ? rawHttps : Self.defaultPort
            } else {
                resolvedHttps = resolvedMixed
            }

            self.preset = decodedPreset
            self.portMode = decodedPortMode
            self.host = resolvedHost
            self.mixedPort = resolvedMixed
            self.socksPort = resolvedSocks
            self.httpPort = resolvedHttp
            self.httpsPort = resolvedHttps
        }

        self.noProxy = ((try? c.decodeIfPresent(String.self, forKey: .noProxy)) ?? nil) ?? ProxyConfig.defaultNoProxy
        self.selectedSourceAppPath = (try? c.decodeIfPresent(String.self, forKey: .selectedSourceAppPath)) ?? nil
        self.preLaunchGateEnabled = ((try? c.decodeIfPresent(Bool.self, forKey: .preLaunchGateEnabled)) ?? nil) ?? true
        self.blockUDP = ((try? c.decodeIfPresent(Bool.self, forKey: .blockUDP)) ?? nil) ?? true
    }

    private struct ResolvedEndpoint {
        let preset: ProxyPreset
        let portMode: ProxyPortMode
        let host: String
        let mixedPort: Int
        let socksPort: Int
        let httpPort: Int
        let httpsPort: Int
    }

    private static func resolveLegacySavedProfile(
        presetRaw: String?,
        portModeRaw: String?,
        hostRaw: String?,
        mixedPort: Int?,
        socksPort: Int?,
        httpPort: Int?,
        httpsPort: Int?
    ) -> ResolvedEndpoint? {
        guard let hostRaw, isValidHost(hostRaw) else {
            return nil
        }

        let resolvedPortMode: ProxyPortMode
        if let portModeRaw {
            guard let parsedMode = ProxyPortMode(rawValue: portModeRaw) else {
                return nil
            }
            resolvedPortMode = parsedMode
        } else {
            resolvedPortMode = .mixed
        }

        let resolvedMixed: Int
        let resolvedSocks: Int
        let resolvedHttp: Int
        let resolvedHttps: Int

        switch resolvedPortMode {
        case .mixed:
            guard let mixed = mixedPort, isValidPort(mixed) else {
                return nil
            }
            let socks = socksPort ?? mixed
            let http = httpPort ?? mixed
            let https = httpsPort ?? mixed
            guard isValidPort(socks), isValidPort(http), isValidPort(https) else {
                return nil
            }
            resolvedMixed = mixed
            resolvedSocks = socks
            resolvedHttp = http
            resolvedHttps = https

        case .split:
            guard let socks = socksPort,
                  let http = httpPort,
                  let https = httpsPort
            else {
                return nil
            }
            let mixed = mixedPort ?? socks
            guard isValidPort(mixed), isValidPort(socks), isValidPort(http), isValidPort(https) else {
                return nil
            }
            resolvedMixed = mixed
            resolvedSocks = socks
            resolvedHttp = http
            resolvedHttps = https

        case .socks5Only:
            guard let socks = socksPort ?? mixedPort, isValidPort(socks) else {
                return nil
            }
            let mixed = mixedPort ?? socks
            let http = httpPort ?? socks
            let https = httpsPort ?? socks
            guard isValidPort(mixed), isValidPort(http), isValidPort(https) else {
                return nil
            }
            resolvedMixed = mixed
            resolvedSocks = socks
            resolvedHttp = http
            resolvedHttps = https
        }

        let resolvedPreset: ProxyPreset
        if let presetRaw {
            resolvedPreset = ProxyPreset(rawValue: presetRaw)
                ?? ProxyPreset.detectPreset(portMode: resolvedPortMode, socksPort: resolvedSocks, httpPort: resolvedHttp)
        } else {
            resolvedPreset = ProxyPreset.detectPreset(portMode: resolvedPortMode, socksPort: resolvedSocks, httpPort: resolvedHttp)
        }

        return ResolvedEndpoint(
            preset: resolvedPreset,
            portMode: resolvedPortMode,
            host: hostRaw.trimmingCharacters(in: .whitespacesAndNewlines),
            mixedPort: resolvedMixed,
            socksPort: resolvedSocks,
            httpPort: resolvedHttp,
            httpsPort: resolvedHttps
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(routingMode, forKey: .routingMode)
        try c.encode(preset, forKey: .preset)
        try c.encode(portMode, forKey: .portMode)
        try c.encode(host, forKey: .host)
        try c.encode(mixedPort, forKey: .mixedPort)
        try c.encode(socksPort, forKey: .socksPort)
        try c.encode(httpPort, forKey: .httpPort)
        try c.encode(httpsPort, forKey: .httpsPort)
        try c.encode(noProxy, forKey: .noProxy)
        try c.encodeIfPresent(selectedSourceAppPath, forKey: .selectedSourceAppPath)
        try c.encode(preLaunchGateEnabled, forKey: .preLaunchGateEnabled)
        try c.encode(blockUDP, forKey: .blockUDP)
    }
}
