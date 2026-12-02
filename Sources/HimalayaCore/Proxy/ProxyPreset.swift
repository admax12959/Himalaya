/// Default endpoint specification for a known external proxy client preset.
public struct ProxyPresetSpec: Sendable, Equatable, Hashable {
    public let host: String
    public let portMode: ProxyPortMode
    public let mixedPort: Int
    public let socksPort: Int
    public let httpPort: Int
    public let httpsPort: Int

    public init(
        host: String = "127.0.0.1",
        portMode: ProxyPortMode,
        mixedPort: Int,
        socksPort: Int,
        httpPort: Int,
        httpsPort: Int
    ) {
        self.host = host
        self.portMode = portMode
        self.mixedPort = mixedPort
        self.socksPort = socksPort
        self.httpPort = httpPort
        self.httpsPort = httpsPort
    }
}

/// External proxy client presets representing independent user-managed proxy software
/// running on the local machine. Himalaya never bundles, installs, or supervises any proxy daemon.
public enum ProxyPreset: String, Codable, CaseIterable, Sendable, Equatable, Hashable, Identifiable {
    case clashVerge = "clash-verge"
    case mihomo = "mihomo"
    case surge = "surge"
    /// External user-operated sing-box client preset (default mixed port 2081).
    case singBox = "sing-box"
    case v2ray = "v2ray"
    case custom = "custom"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .clashVerge: return "Clash Verge"
        case .mihomo: return "Mihomo"
        case .surge: return "Surge"
        case .singBox: return "sing-box"
        case .v2ray: return "V2Ray"
        case .custom: return "Custom"
        }
    }

    public var defaults: ProxyPresetSpec? {
        switch self {
        case .clashVerge:
            return ProxyPresetSpec(portMode: .mixed, mixedPort: 7897, socksPort: 7897, httpPort: 7897, httpsPort: 7897)
        case .mihomo:
            return ProxyPresetSpec(portMode: .mixed, mixedPort: 7890, socksPort: 7890, httpPort: 7890, httpsPort: 7890)
        case .surge:
            return ProxyPresetSpec(portMode: .split, mixedPort: 6153, socksPort: 6153, httpPort: 6152, httpsPort: 6152)
        case .singBox:
            return ProxyPresetSpec(portMode: .mixed, mixedPort: 2081, socksPort: 2081, httpPort: 2081, httpsPort: 2081)
        case .v2ray:
            return ProxyPresetSpec(portMode: .split, mixedPort: 10808, socksPort: 10808, httpPort: 10809, httpsPort: 10809)
        case .custom:
            return nil
        }
    }

    public static func detectPreset(portMode: ProxyPortMode, socksPort: Int, httpPort: Int) -> ProxyPreset {
        for candidate in [ProxyPreset.clashVerge, .mihomo, .surge, .singBox, .v2ray] {
            guard let spec = candidate.defaults else { continue }
            if spec.portMode == portMode && spec.socksPort == socksPort && spec.httpPort == httpPort {
                return candidate
            }
            if portMode == .mixed && spec.portMode == .mixed && spec.mixedPort == socksPort {
                return candidate
            }
        }
        return .custom
    }
}
