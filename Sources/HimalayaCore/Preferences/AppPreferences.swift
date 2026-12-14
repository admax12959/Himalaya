import Foundation

public enum AppAppearance: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case system
    case light
    case dark
}

public enum AccentPalette: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case alpenglow
    case glacier
    case pine
    case graphite
}

public enum AppLanguage: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case system
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case en
    case ja
    case de

    public var nativeDisplayName: String {
        switch self {
        case .system: return "System"
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        case .en: return "English"
        case .ja: return "日本語"
        case .de: return "Deutsch"
        }
    }
}

public enum AppUpdateProxyPolicy: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    /// Uses Himalaya's configured external proxy when healthy, otherwise falls back to system network.
    case automatic
    /// Strictly routes update traffic through Himalaya's configured external proxy (fail-closed; never leaks direct).
    case appProxyOnly
    /// Ignores Himalaya's proxy and follows macOS system proxy / direct network settings.
    case systemDirect
}

/// Configurable auto-refresh cadence for the Usage workspace while visible and window-active.
public enum UsageRefreshInterval: String, Codable, CaseIterable, Sendable, Equatable, Hashable, Identifiable {
    case off
    case seconds5
    case seconds10
    case seconds30
    case seconds60

    public var id: String { rawValue }

    /// Auto-refresh interval in seconds, or `nil` when manual-only (`.off`).
    public var intervalSeconds: Int? {
        switch self {
        case .off: return nil
        case .seconds5: return 5
        case .seconds10: return 10
        case .seconds30: return 30
        case .seconds60: return 60
        }
    }
}

/// Configurable background monitoring cadence for proxy connectivity & leak sentinel probes.
public enum ProxyMonitorInterval: String, Codable, CaseIterable, Sendable, Equatable, Hashable, Identifiable {
    case off
    case minutes1
    case minutes5
    case minutes15
    case minutes30

    public var id: String { rawValue }

    /// Polling interval in seconds, or `nil` when manual-only (`.off`).
    public var intervalSeconds: Int? {
        switch self {
        case .off: return nil
        case .minutes1: return 60
        case .minutes5: return 300
        case .minutes15: return 900
        case .minutes30: return 1_800
        }
    }
}

public struct AppPreferences: Codable, Sendable, Equatable {
    public var appearance: AppAppearance
    public var palette: AccentPalette
    public var language: AppLanguage
    public var autoCollapseSidebar: Bool
    public var menuBarEnabled: Bool
    public var launchAtLogin: Bool
    public var logLevel: AppLogLevel
    public var autoCheckForUpdates: Bool
    public var autoDownloadUpdates: Bool
    public var updateProxyPolicy: AppUpdateProxyPolicy
    public var usageRefreshInterval: UsageRefreshInterval
    public var proxyMonitorInterval: ProxyMonitorInterval
    public var muteTimezoneMismatchAlert: Bool
    public var skippedUpdateVersion: String?
    public var mcpServerEnabled: Bool

    /// Normalizes a raw skipped-version preference string fail-closed:
    /// trims whitespace and returns canonical SemVer tag (`vX.Y.Z`) if valid, or `nil` for empty/corrupted values.
    public static func normalizedSkippedUpdateVersion(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let parsed = AppSemanticVersion(parsing: trimmed) else {
            return nil
        }
        return parsed.tagString
    }

    public init(
        appearance: AppAppearance = .system,
        palette: AccentPalette = .alpenglow,
        language: AppLanguage = .system,
        autoCollapseSidebar: Bool = true,
        menuBarEnabled: Bool = true,
        launchAtLogin: Bool = false,
        logLevel: AppLogLevel = .info,
        autoCheckForUpdates: Bool = true,
        autoDownloadUpdates: Bool = true,
        updateProxyPolicy: AppUpdateProxyPolicy = .automatic,
        usageRefreshInterval: UsageRefreshInterval = .seconds60,
        proxyMonitorInterval: ProxyMonitorInterval = .minutes5,
        muteTimezoneMismatchAlert: Bool = false,
        skippedUpdateVersion: String? = nil,
        mcpServerEnabled: Bool = false
    ) {
        self.appearance = appearance
        self.palette = palette
        self.language = language
        self.autoCollapseSidebar = autoCollapseSidebar
        self.menuBarEnabled = menuBarEnabled
        self.launchAtLogin = launchAtLogin
        self.logLevel = logLevel
        self.autoCheckForUpdates = autoCheckForUpdates
        self.autoDownloadUpdates = autoDownloadUpdates
        self.updateProxyPolicy = updateProxyPolicy
        self.usageRefreshInterval = usageRefreshInterval
        self.proxyMonitorInterval = proxyMonitorInterval
        self.muteTimezoneMismatchAlert = muteTimezoneMismatchAlert
        self.skippedUpdateVersion = Self.normalizedSkippedUpdateVersion(skippedUpdateVersion)
        self.mcpServerEnabled = mcpServerEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case appearance
        case palette
        case language
        case autoCollapseSidebar
        case menuBarEnabled
        case launchAtLogin
        case logLevel
        case autoCheckForUpdates
        case autoDownloadUpdates
        case updateProxyPolicy
        case usageRefreshInterval
        case proxyMonitorInterval
        case muteTimezoneMismatchAlert
        case skippedUpdateVersion
        case mcpServerEnabled
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.appearance = try c.decodeIfPresent(AppAppearance.self, forKey: .appearance) ?? .system
        self.palette = try c.decodeIfPresent(AccentPalette.self, forKey: .palette) ?? .alpenglow
        self.language = try c.decodeIfPresent(AppLanguage.self, forKey: .language) ?? .system
        self.autoCollapseSidebar = try c.decodeIfPresent(Bool.self, forKey: .autoCollapseSidebar) ?? true
        self.menuBarEnabled = try c.decodeIfPresent(Bool.self, forKey: .menuBarEnabled) ?? true
        self.launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
        self.logLevel = try c.decodeIfPresent(AppLogLevel.self, forKey: .logLevel) ?? .info
        self.autoCheckForUpdates = try c.decodeIfPresent(Bool.self, forKey: .autoCheckForUpdates) ?? true
        self.autoDownloadUpdates = try c.decodeIfPresent(Bool.self, forKey: .autoDownloadUpdates) ?? true
        if let rawPolicy = try c.decodeIfPresent(String.self, forKey: .updateProxyPolicy) {
            self.updateProxyPolicy = AppUpdateProxyPolicy(rawValue: rawPolicy) ?? .automatic
        } else {
            self.updateProxyPolicy = .automatic
        }
        if let rawInterval = try c.decodeIfPresent(String.self, forKey: .usageRefreshInterval) {
            self.usageRefreshInterval = UsageRefreshInterval(rawValue: rawInterval) ?? .seconds60
        } else {
            self.usageRefreshInterval = .seconds60
        }
        if let rawMonitor = try c.decodeIfPresent(String.self, forKey: .proxyMonitorInterval) {
            self.proxyMonitorInterval = ProxyMonitorInterval(rawValue: rawMonitor) ?? .minutes5
        } else {
            self.proxyMonitorInterval = .minutes5
        }
        self.muteTimezoneMismatchAlert = try c.decodeIfPresent(Bool.self, forKey: .muteTimezoneMismatchAlert) ?? false
        if let rawSkipped = try? c.decodeIfPresent(String.self, forKey: .skippedUpdateVersion) {
            self.skippedUpdateVersion = Self.normalizedSkippedUpdateVersion(rawSkipped)
        } else {
            self.skippedUpdateVersion = nil
        }
        self.mcpServerEnabled = try c.decodeIfPresent(Bool.self, forKey: .mcpServerEnabled) ?? false
    }
}
