public import Foundation

// MARK: - Shell Proxy Export Syntax

/// Shell syntax for formatting terminal proxy environment export/unset commands.
public enum ProxyShellSyntax: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case posix
    case fish

    /// All proxy-related environment keys emitted or cleared by shell export commands.
    public static let managedEnvironmentKeys: [String] = [
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "ALL_PROXY",
        "NO_PROXY",
        "http_proxy",
        "https_proxy",
        "all_proxy",
        "no_proxy",
        "NODE_USE_ENV_PROXY"
    ]

    /// HTTP-only proxy environment keys that must be cleared in SOCKS5-only mode.
    public static let httpOnlyEnvironmentKeys: [String] = [
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "http_proxy",
        "https_proxy",
        "NODE_USE_ENV_PROXY"
    ]

    /// Formats a shell-safe export/unset command matching `DirectOriginalEngine` routing rules.
    public func formatExportCommand(for config: ProxyConfig) -> String {
        Self.exportCommand(for: config, shell: self)
    }

    /// Formats a shell-safe export/unset command matching `DirectOriginalEngine` routing rules.
    public static func exportCommand(for config: ProxyConfig, shell: ProxyShellSyntax = .posix) -> String {
        if config.routingMode == .direct {
            return formatUnset(keys: managedEnvironmentKeys, shell: shell)
        }

        let host = sanitizeShellValue(config.formattedHostForURL)
        let socksURL = "socks5h://\(host):\(config.effectiveSocksPort)"
        let noProxy = sanitizeShellValue(config.noProxy)

        var lines: [String] = []
        if config.supportsHTTPProxy {
            let httpURL = "http://\(host):\(config.effectiveHttpPort)"
            let httpsURL = "http://\(host):\(config.effectiveHttpsPort)"
            let pairs: [(String, String)] = [
                ("HTTP_PROXY", httpURL),
                ("HTTPS_PROXY", httpsURL),
                ("ALL_PROXY", socksURL),
                ("NO_PROXY", noProxy),
                ("http_proxy", httpURL),
                ("https_proxy", httpsURL),
                ("all_proxy", socksURL),
                ("no_proxy", noProxy),
                ("NODE_USE_ENV_PROXY", "1")
            ]
            lines.reserveCapacity(pairs.count)
            for (key, value) in pairs {
                lines.append(formatSet(key: key, value: value, shell: shell))
            }
        } else {
            lines.append(formatUnset(keys: httpOnlyEnvironmentKeys, shell: shell))
            let pairs: [(String, String)] = [
                ("ALL_PROXY", socksURL),
                ("NO_PROXY", noProxy),
                ("all_proxy", socksURL),
                ("no_proxy", noProxy)
            ]
            for (key, value) in pairs {
                lines.append(formatSet(key: key, value: value, shell: shell))
            }
        }

        return lines.joined(separator: "\n")
    }

    private static func sanitizeShellValue(_ raw: String) -> String {
        String(raw.unicodeScalars.filter { $0 != "\0" && $0 != "\r" && $0 != "\n" })
    }

    private static func formatSet(key: String, value: String, shell: ProxyShellSyntax) -> String {
        switch shell {
        case .posix:
            let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
            return "export \(key)='\(escaped)'"
        case .fish:
            let escaped = value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "\\'")
            return "set -gx \(key) '\(escaped)'"
        }
    }

    private static func formatUnset(keys: [String], shell: ProxyShellSyntax) -> String {
        let joined = keys.joined(separator: " ")
        switch shell {
        case .posix:
            return "unset \(joined)"
        case .fish:
            return "set -e \(joined)"
        }
    }
}

// MARK: - Proxy Endpoint Snapshot (Routing-Only Projection of ProxyConfig)

/// Routing-only snapshot stored inside a named `ProxyProfile`.
/// Applying this snapshot to a `ProxyConfig` strictly preserves global Antigravity launch settings.
public struct ProxyEndpointSnapshot: Codable, Sendable, Equatable, Hashable {
    public var routingMode: ProxyRoutingMode
    public var preset: ProxyPreset
    public var portMode: ProxyPortMode
    public var host: String
    public var mixedPort: Int
    public var socksPort: Int
    public var httpPort: Int
    public var httpsPort: Int
    public var noProxy: String

    public init(
        routingMode: ProxyRoutingMode = .externalProxy,
        preset: ProxyPreset = .clashVerge,
        portMode: ProxyPortMode = .mixed,
        host: String = "127.0.0.1",
        mixedPort: Int = 7897,
        socksPort: Int = 7897,
        httpPort: Int = 7897,
        httpsPort: Int = 7897,
        noProxy: String = ProxyConfig.defaultNoProxy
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
    }

    public init(from config: ProxyConfig) {
        self.routingMode = config.routingMode
        self.preset = config.preset
        self.portMode = config.portMode
        self.host = config.host
        self.mixedPort = config.mixedPort
        self.socksPort = config.socksPort
        self.httpPort = config.httpPort
        self.httpsPort = config.httpsPort
        self.noProxy = config.noProxy
    }

    /// Returns a copy of `base` with only proxy routing fields replaced.
    /// Global Antigravity launch overrides (`selectedSourceAppPath`, `preLaunchGateEnabled`,
    /// `blockUDP`, `launchOverrides`) are strictly preserved.
    public func applying(to base: ProxyConfig) -> ProxyConfig {
        var updated = base
        updated.routingMode = routingMode
        updated.preset = preset
        updated.portMode = portMode
        updated.host = host
        updated.mixedPort = mixedPort
        updated.socksPort = socksPort
        updated.httpPort = httpPort
        updated.httpsPort = httpsPort
        updated.noProxy = noProxy
        return updated
    }

    public func matches(_ config: ProxyConfig) -> Bool {
        self == ProxyEndpointSnapshot(from: config)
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
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ProxyEndpointSnapshot()
        let rawRouting = (try? c.decodeIfPresent(String.self, forKey: .routingMode)) ?? nil
        self.routingMode = rawRouting.flatMap(ProxyRoutingMode.init(rawValue:)) ?? defaults.routingMode
        let rawPreset = (try? c.decodeIfPresent(String.self, forKey: .preset)) ?? nil
        self.preset = rawPreset.flatMap(ProxyPreset.init(rawValue:)) ?? defaults.preset
        let rawPortMode = (try? c.decodeIfPresent(String.self, forKey: .portMode)) ?? nil
        self.portMode = rawPortMode.flatMap(ProxyPortMode.init(rawValue:)) ?? defaults.portMode
        self.host = ((try? c.decodeIfPresent(String.self, forKey: .host)) ?? nil) ?? defaults.host
        self.mixedPort = ((try? c.decodeIfPresent(Int.self, forKey: .mixedPort)) ?? nil) ?? defaults.mixedPort
        self.socksPort = ((try? c.decodeIfPresent(Int.self, forKey: .socksPort)) ?? nil) ?? defaults.socksPort
        self.httpPort = ((try? c.decodeIfPresent(Int.self, forKey: .httpPort)) ?? nil) ?? defaults.httpPort
        self.httpsPort = ((try? c.decodeIfPresent(Int.self, forKey: .httpsPort)) ?? nil) ?? defaults.httpsPort
        self.noProxy = ((try? c.decodeIfPresent(String.self, forKey: .noProxy)) ?? nil) ?? defaults.noProxy
    }
}

// MARK: - Proxy Profile & Pure Store State

public enum ProxyProfileError: Error, Sendable, Equatable {
    case emptyName
    case nameTooLong
    case duplicateName
    case limitReached
    case notFound
}

public struct ProxyProfile: Identifiable, Codable, Sendable, Equatable, Hashable {
    public static let maxCount: Int = 8
    public static let maxNameLength: Int = 32

    public let id: UUID
    public var name: String
    public var endpoint: ProxyEndpointSnapshot
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        endpoint: ProxyEndpointSnapshot,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.endpoint = endpoint
        self.updatedAt = updatedAt
    }

    public init(
        id: UUID = UUID(),
        name: String,
        config: ProxyConfig,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.endpoint = ProxyEndpointSnapshot(from: config)
        self.updatedAt = updatedAt
    }
}

public struct ProxyProfileStoreState: Codable, Sendable, Equatable {
    public var profiles: [ProxyProfile]
    public var activeProfileID: UUID?

    public init(profiles: [ProxyProfile] = [], activeProfileID: UUID? = nil) {
        var seenIDs = Set<UUID>()
        var sanitized: [ProxyProfile] = []
        sanitized.reserveCapacity(min(profiles.count, ProxyProfile.maxCount))
        for profile in profiles {
            guard sanitized.count < ProxyProfile.maxCount else { break }
            if seenIDs.insert(profile.id).inserted {
                sanitized.append(profile)
            }
        }
        self.profiles = sanitized
        if let activeProfileID, sanitized.contains(where: { $0.id == activeProfileID }) {
            self.activeProfileID = activeProfileID
        } else {
            self.activeProfileID = nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case profiles
        case activeProfileID
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedProfiles = ((try? c.decodeIfPresent([ProxyProfile].self, forKey: .profiles)) ?? nil) ?? []
        let decodedActiveID = (try? c.decodeIfPresent(UUID.self, forKey: .activeProfileID)) ?? nil
        self.init(profiles: decodedProfiles, activeProfileID: decodedActiveID)
    }

    /// Trims leading/trailing whitespace and validates length (`1...32`) and absence of control characters.
    public static func normalizedName(_ raw: String) -> Result<String, ProxyProfileError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.emptyName)
        }
        let hasControlScalar = trimmed.unicodeScalars.contains { scalar in
            scalar.value < 0x20
                || scalar.value == 0x7F
                || scalar.properties.generalCategory == .control
        }
        guard !hasControlScalar else {
            return .failure(.emptyName)
        }
        guard trimmed.count <= ProxyProfile.maxNameLength else {
            return .failure(.nameTooLong)
        }
        return .success(trimmed)
    }

    public var activeProfile: ProxyProfile? {
        guard let activeProfileID else { return nil }
        return profiles.first { $0.id == activeProfileID }
    }

    public func profile(id: UUID) -> ProxyProfile? {
        profiles.first { $0.id == id }
    }

    /// Returns the active profile if its endpoint matches `config`; otherwise the first profile
    /// whose endpoint matches `config`.
    public func matchedProfile(for config: ProxyConfig) -> ProxyProfile? {
        let snapshot = ProxyEndpointSnapshot(from: config)
        if let active = activeProfile, active.endpoint == snapshot {
            return active
        }
        return profiles.first { $0.endpoint == snapshot }
    }

    /// Returns `true` when an active profile is selected and `config`'s routing fields diverge from it.
    public func isActiveProfileModified(for config: ProxyConfig) -> Bool {
        guard let active = activeProfile else { return false }
        return active.endpoint != ProxyEndpointSnapshot(from: config)
    }

    @discardableResult
    public mutating func select(id: UUID) -> ProxyProfile? {
        guard let target = profile(id: id) else { return nil }
        activeProfileID = target.id
        return target
    }

    public mutating func saveNew(
        name: String,
        config: ProxyConfig,
        id: UUID = UUID(),
        now: Date = Date()
    ) -> Result<ProxyProfile, ProxyProfileError> {
        guard profiles.count < ProxyProfile.maxCount else {
            return .failure(.limitReached)
        }
        let normalized: String
        switch Self.normalizedName(name) {
        case .success(let value):
            normalized = value
        case .failure(let error):
            return .failure(error)
        }
        let key = normalized.lowercased()
        if profiles.contains(where: { $0.name.lowercased() == key }) {
            return .failure(.duplicateName)
        }
        let profile = ProxyProfile(
            id: id,
            name: normalized,
            endpoint: ProxyEndpointSnapshot(from: config),
            updatedAt: now
        )
        profiles.append(profile)
        activeProfileID = profile.id
        return .success(profile)
    }

    public mutating func update(
        id: UUID,
        config: ProxyConfig,
        now: Date = Date()
    ) -> Result<ProxyProfile, ProxyProfileError> {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else {
            return .failure(.notFound)
        }
        profiles[index].endpoint = ProxyEndpointSnapshot(from: config)
        profiles[index].updatedAt = now
        activeProfileID = id
        return .success(profiles[index])
    }

    public mutating func rename(
        id: UUID,
        name: String,
        now: Date = Date()
    ) -> Result<ProxyProfile, ProxyProfileError> {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else {
            return .failure(.notFound)
        }
        let normalized: String
        switch Self.normalizedName(name) {
        case .success(let value):
            normalized = value
        case .failure(let error):
            return .failure(error)
        }
        let key = normalized.lowercased()
        if profiles.contains(where: { $0.id != id && $0.name.lowercased() == key }) {
            return .failure(.duplicateName)
        }
        profiles[index].name = normalized
        profiles[index].updatedAt = now
        return .success(profiles[index])
    }

    @discardableResult
    public mutating func delete(id: UUID) -> ProxyProfile? {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        let removed = profiles.remove(at: index)
        if activeProfileID == id {
            activeProfileID = nil
        }
        return removed
    }
}
