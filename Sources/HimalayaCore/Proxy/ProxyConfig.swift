import Foundation

public enum ProxySourceMode: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case managedSingBox
    case external
}

public enum ProxyPortMode: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case mixed
    case split
}

public enum ProxyProbeMode: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case manual
    case auto
}

public enum AntigravityEngineMode: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case isolatedCopy
    case directOriginal
}

public enum ProxyConfigValidationError: Error, Sendable, Equatable {
    case emptyHost
    case invalidHostCharacters
    case invalidSocksPort(Int)
    case invalidHttpPort(Int)
    case invalidHttpsPort(Int)
}

public struct ExternalProxyProfile: Codable, Sendable, Equatable {
    public var preset: ProxyPreset
    public var portMode: ProxyPortMode
    public var host: String
    public var mixedPort: Int
    public var socksPort: Int
    public var httpPort: Int
    public var httpsPort: Int

    public init(
        preset: ProxyPreset = .singBox,
        portMode: ProxyPortMode = .mixed,
        host: String = "127.0.0.1",
        mixedPort: Int = 2081,
        socksPort: Int = 2081,
        httpPort: Int = 2081,
        httpsPort: Int = 2081
    ) {
        self.preset = preset
        self.portMode = portMode
        self.host = host
        self.mixedPort = mixedPort
        self.socksPort = socksPort
        self.httpPort = httpPort
        self.httpsPort = httpsPort
    }
}

public struct ProxyConfig: Codable, Sendable, Equatable {
    public var sourceMode: ProxySourceMode
    public var preset: ProxyPreset
    public var portMode: ProxyPortMode
    public var host: String
    public var mixedPort: Int
    public var socksPort: Int
    public var httpPort: Int
    public var httpsPort: Int
    public var noProxy: String
    public var probeMode: ProxyProbeMode
    public var savedExternalProfile: ExternalProxyProfile?

    // Antigravity runtime settings persisted alongside proxy config
    public var engineMode: AntigravityEngineMode
    public var selectedSourceAppPath: String?
    public var preLaunchGateEnabled: Bool
    public var blockUDP: Bool
    public var guardOriginalApp: Bool

    public static let defaultNoProxy = "localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,169.254.0.0/16,*.local"

    public init(
        sourceMode: ProxySourceMode = .managedSingBox,
        preset: ProxyPreset = .singBox,
        portMode: ProxyPortMode = .mixed,
        host: String = "127.0.0.1",
        mixedPort: Int = 2081,
        socksPort: Int = 2081,
        httpPort: Int = 2081,
        httpsPort: Int = 2081,
        noProxy: String = ProxyConfig.defaultNoProxy,
        probeMode: ProxyProbeMode = .manual,
        engineMode: AntigravityEngineMode = .isolatedCopy,
        selectedSourceAppPath: String? = nil,
        preLaunchGateEnabled: Bool = true,
        blockUDP: Bool = true,
        guardOriginalApp: Bool = false,
        savedExternalProfile: ExternalProxyProfile? = nil
    ) {
        self.sourceMode = sourceMode
        self.preset = preset
        self.portMode = portMode
        self.host = host
        self.mixedPort = mixedPort
        self.socksPort = socksPort
        self.httpPort = httpPort
        self.httpsPort = httpsPort
        self.noProxy = noProxy
        self.probeMode = probeMode
        self.savedExternalProfile = savedExternalProfile
        self.engineMode = engineMode
        self.selectedSourceAppPath = selectedSourceAppPath
        self.preLaunchGateEnabled = preLaunchGateEnabled
        self.blockUDP = blockUDP
        self.guardOriginalApp = guardOriginalApp
    }

    public var effectiveSocksPort: Int {
        portMode == .mixed ? mixedPort : socksPort
    }

    public var effectiveHttpPort: Int {
        portMode == .mixed ? mixedPort : httpPort
    }

    public var effectiveHttpsPort: Int {
        portMode == .mixed ? mixedPort : httpsPort
    }

    public var normalizedHost: String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count > 2 {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    public var formattedHostForURL: String {
        let h = normalizedHost
        if h.contains(":") {
            return "[\(h)]"
        }
        return h
    }

    public func validate() throws(ProxyConfigValidationError) {
        let h = normalizedHost
        if h.isEmpty {
            throw .emptyHost
        }
        if h.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "@" || $0 == "\n" || $0 == "\r" }) {
            throw .invalidHostCharacters
        }
        guard (1...65535).contains(effectiveSocksPort) else {
            throw .invalidSocksPort(effectiveSocksPort)
        }
        guard (1...65535).contains(effectiveHttpPort) else {
            throw .invalidHttpPort(effectiveHttpPort)
        }
        guard (1...65535).contains(effectiveHttpsPort) else {
            throw .invalidHttpsPort(effectiveHttpsPort)
        }
    }

    public mutating func apply(preset: ProxyPreset) {
        self.preset = preset
        guard let spec = preset.defaults else { return }
        self.host = spec.host
        self.portMode = spec.portMode
        self.mixedPort = spec.mixedPort
        self.socksPort = spec.socksPort
        self.httpPort = spec.httpPort
        self.httpsPort = spec.httpsPort
    }

    public func currentExternalProfileSnapshot() -> ExternalProxyProfile {
        ExternalProxyProfile(
            preset: preset,
            portMode: portMode,
            host: host,
            mixedPort: mixedPort,
            socksPort: socksPort,
            httpPort: httpPort,
            httpsPort: httpsPort
        )
    }

    public mutating func saveCurrentExternalProfile() {
        self.savedExternalProfile = currentExternalProfileSnapshot()
    }

    public mutating func restoreExternalProfile() {
        self.sourceMode = .external
        guard let saved = self.savedExternalProfile else { return }
        self.preset = saved.preset
        self.portMode = saved.portMode
        self.host = saved.host
        self.mixedPort = saved.mixedPort
        self.socksPort = saved.socksPort
        self.httpPort = saved.httpPort
        self.httpsPort = saved.httpsPort
    }

    public mutating func syncManagedSingBox(port: Int) {
        if self.sourceMode == .external, (try? validate()) != nil || savedExternalProfile == nil {
            self.saveCurrentExternalProfile()
        }
        self.sourceMode = .managedSingBox
        self.preset = .singBox
        self.portMode = .mixed
        self.host = "127.0.0.1"
        self.mixedPort = port
        self.socksPort = port
        self.httpPort = port
        self.httpsPort = port
    }

    private enum CodingKeys: String, CodingKey {
        case sourceMode
        case preset
        case portMode
        case host
        case mixedPort
        case socksPort
        case httpPort
        case httpsPort
        case port // Legacy single-port field backward compatibility
        case noProxy
        case probeMode
        case savedExternalProfile
        case engineMode
        case selectedSourceAppPath
        case preLaunchGateEnabled
        case blockUDP
        case guardOriginalApp
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.sourceMode = try c.decodeIfPresent(ProxySourceMode.self, forKey: .sourceMode) ?? .managedSingBox
        self.preset = try c.decodeIfPresent(ProxyPreset.self, forKey: .preset) ?? .singBox
        self.portMode = try c.decodeIfPresent(ProxyPortMode.self, forKey: .portMode) ?? .mixed
        self.host = try c.decodeIfPresent(String.self, forKey: .host) ?? "127.0.0.1"
        let legacyPort = try c.decodeIfPresent(Int.self, forKey: .port) ?? 2081
        let decodedMixed = try c.decodeIfPresent(Int.self, forKey: .mixedPort) ?? legacyPort
        self.mixedPort = decodedMixed
        self.socksPort = try c.decodeIfPresent(Int.self, forKey: .socksPort) ?? decodedMixed
        self.httpPort = try c.decodeIfPresent(Int.self, forKey: .httpPort) ?? decodedMixed
        self.httpsPort = try c.decodeIfPresent(Int.self, forKey: .httpsPort) ?? decodedMixed
        self.noProxy = try c.decodeIfPresent(String.self, forKey: .noProxy) ?? ProxyConfig.defaultNoProxy
        self.probeMode = try c.decodeIfPresent(ProxyProbeMode.self, forKey: .probeMode) ?? .manual
        self.savedExternalProfile = try c.decodeIfPresent(ExternalProxyProfile.self, forKey: .savedExternalProfile)
        self.engineMode = try c.decodeIfPresent(AntigravityEngineMode.self, forKey: .engineMode) ?? .isolatedCopy
        self.selectedSourceAppPath = try c.decodeIfPresent(String.self, forKey: .selectedSourceAppPath)
        self.preLaunchGateEnabled = try c.decodeIfPresent(Bool.self, forKey: .preLaunchGateEnabled) ?? true
        self.blockUDP = try c.decodeIfPresent(Bool.self, forKey: .blockUDP) ?? true
        self.guardOriginalApp = try c.decodeIfPresent(Bool.self, forKey: .guardOriginalApp) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sourceMode, forKey: .sourceMode)
        try c.encode(preset, forKey: .preset)
        try c.encode(portMode, forKey: .portMode)
        try c.encode(host, forKey: .host)
        try c.encode(mixedPort, forKey: .mixedPort)
        try c.encode(socksPort, forKey: .socksPort)
        try c.encode(httpPort, forKey: .httpPort)
        try c.encode(httpsPort, forKey: .httpsPort)
        try c.encode(noProxy, forKey: .noProxy)
        try c.encode(probeMode, forKey: .probeMode)
        try c.encodeIfPresent(savedExternalProfile, forKey: .savedExternalProfile)
        try c.encode(engineMode, forKey: .engineMode)
        try c.encodeIfPresent(selectedSourceAppPath, forKey: .selectedSourceAppPath)
        try c.encode(preLaunchGateEnabled, forKey: .preLaunchGateEnabled)
        try c.encode(blockUDP, forKey: .blockUDP)
        try c.encode(guardOriginalApp, forKey: .guardOriginalApp)
    }
}
