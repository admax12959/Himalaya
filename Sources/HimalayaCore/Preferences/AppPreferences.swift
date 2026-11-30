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

public struct AppPreferences: Codable, Sendable, Equatable {
    public var appearance: AppAppearance
    public var palette: AccentPalette
    public var language: AppLanguage
    public var autoCollapseSidebar: Bool
    public var menuBarEnabled: Bool
    public var launchAtLogin: Bool
    public var logLevel: AppLogLevel

    public init(
        appearance: AppAppearance = .system,
        palette: AccentPalette = .alpenglow,
        language: AppLanguage = .system,
        autoCollapseSidebar: Bool = true,
        menuBarEnabled: Bool = true,
        launchAtLogin: Bool = false,
        logLevel: AppLogLevel = .info
    ) {
        self.appearance = appearance
        self.palette = palette
        self.language = language
        self.autoCollapseSidebar = autoCollapseSidebar
        self.menuBarEnabled = menuBarEnabled
        self.launchAtLogin = launchAtLogin
        self.logLevel = logLevel
    }

    private enum CodingKeys: String, CodingKey {
        case appearance
        case palette
        case language
        case autoCollapseSidebar
        case menuBarEnabled
        case launchAtLogin
        case logLevel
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
    }
}
