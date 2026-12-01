import SwiftUI
import HimalayaDesign

public enum WorkspaceModuleID: String, CaseIterable, Identifiable, Sendable, Hashable {
    case proxy
    case antigravity
    case usage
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
        case .usage: return l10n.moduleUsage
        case .logs: return l10n.moduleLogs
        case .settings: return l10n.moduleSettings
        }
    }

    public func symbolName(isSelected: Bool) -> String {
        switch id {
        case .proxy:
            isSelected
                ? "point.3.filled.connected.trianglepath.dotted"
                : "point.3.connected.trianglepath.dotted"
        case .antigravity:
            isSelected ? "paperplane.fill" : "paperplane"
        case .usage:
            isSelected ? "chart.bar.fill" : "chart.bar"
        case .logs:
            isSelected ? "apple.terminal.fill" : "apple.terminal"
        case .settings:
            isSelected ? "gearshape.fill" : "gearshape"
        }
    }

    @MainActor
    public func iconView(isSelected: Bool) -> some View {
        Image(systemName: symbolName(isSelected: isSelected))
            .font(.system(size: 14.5, weight: isSelected ? .semibold : .medium))
            .symbolRenderingMode(.hierarchical)
    }
}

public enum WorkspaceModuleRegistry {
    public static let allModules: [WorkspaceModuleDescriptor] = [
        WorkspaceModuleDescriptor(id: .proxy, shortcutKey: "1", isPrimary: true),
        WorkspaceModuleDescriptor(id: .antigravity, shortcutKey: "2", isPrimary: true),
        WorkspaceModuleDescriptor(id: .usage, shortcutKey: "3", isPrimary: true),
        WorkspaceModuleDescriptor(id: .logs, shortcutKey: "4", isPrimary: true),
        WorkspaceModuleDescriptor(id: .settings, shortcutKey: ",", isPrimary: false)
    ]

    public static let primaryModules: [WorkspaceModuleDescriptor] = allModules.filter(\.isPrimary)

    public static let settingsModule: WorkspaceModuleDescriptor = WorkspaceModuleDescriptor(
        id: .settings,
        shortcutKey: ",",
        isPrimary: false
    )
}
