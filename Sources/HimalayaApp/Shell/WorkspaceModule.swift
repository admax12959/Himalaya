import SwiftUI
import HimalayaDesign

public enum WorkspaceModuleID: String, CaseIterable, Identifiable, Sendable, Hashable {
    case proxy
    case antigravity
    case logs
    case settings

    public var id: String { rawValue }
}

public struct WorkspaceModuleDescriptor: Identifiable, Sendable, Equatable {
    public let id: WorkspaceModuleID
    public let shortcutKey: String
    public let isPrimary: Bool

    public init(id: WorkspaceModuleID, shortcutKey: String, isPrimary: Bool) {
        self.id = id
        self.shortcutKey = shortcutKey
        self.isPrimary = isPrimary
    }

    public func title(l10n: L10n) -> String {
        switch id {
        case .proxy: return l10n.moduleProxy
        case .antigravity: return l10n.moduleAntigravity
        case .logs: return l10n.moduleLogs
        case .settings: return l10n.moduleSettings
        }
    }

    @MainActor
    @ViewBuilder
    public func iconView(isSelected: Bool) -> some View {
        switch id {
        case .proxy:
            ProxyModuleMark(size: 16, isSelected: isSelected)
        case .antigravity:
            AntigravityModuleMark(size: 16, isSelected: isSelected)
        case .logs:
            LogsModuleMark(size: 16, isSelected: isSelected)
        case .settings:
            HimalayaIcon("gearshape", size: 15)
        }
    }
}

public enum WorkspaceModuleRegistry {
    public static let allModules: [WorkspaceModuleDescriptor] = [
        WorkspaceModuleDescriptor(id: .proxy, shortcutKey: "1", isPrimary: true),
        WorkspaceModuleDescriptor(id: .antigravity, shortcutKey: "2", isPrimary: true),
        WorkspaceModuleDescriptor(id: .logs, shortcutKey: "3", isPrimary: true),
        WorkspaceModuleDescriptor(id: .settings, shortcutKey: ",", isPrimary: false)
    ]

    public static let primaryModules: [WorkspaceModuleDescriptor] = allModules.filter(\.isPrimary)

    public static let settingsModule: WorkspaceModuleDescriptor = WorkspaceModuleDescriptor(
        id: .settings,
        shortcutKey: ",",
        isPrimary: false
    )
}
