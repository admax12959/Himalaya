import SwiftUI
import HimalayaDesign

public enum WorkspaceModuleID: String, CaseIterable, Identifiable, Sendable, Hashable {
    case proxy
    case antigravity
    case usage
    case logs
    case compute
    case settings

    public var id: String { rawValue }
}

/// Authoritative single source of truth for workspace module icons across both `SidebarNavItem`
/// and `HimalayaPageScaffold` headers (4 custom vector Marks + Settings `gearshape`).
public struct WorkspaceModuleIconView: View, Equatable, Sendable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    public let moduleID: WorkspaceModuleID
    public let size: CGFloat
    public let isSelected: Bool

    public nonisolated init(
        moduleID: WorkspaceModuleID,
        size: CGFloat = 20,
        isSelected: Bool = true
    ) {
        self.moduleID = moduleID
        self.size = size
        self.isSelected = isSelected
    }

    public nonisolated static func == (lhs: WorkspaceModuleIconView, rhs: WorkspaceModuleIconView) -> Bool {
        lhs.moduleID == rhs.moduleID
            && lhs.size == rhs.size
            && lhs.isSelected == rhs.isSelected
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        switch moduleID {
        case .proxy:
            ProxyModuleMark(size: size, isSelected: isSelected)
        case .antigravity:
            AntigravityModuleMark(size: size, isSelected: isSelected)
        case .usage:
            UsageModuleMark(size: size, isSelected: isSelected)
        case .logs:
            LogsModuleMark(size: size, isSelected: isSelected)
        case .compute:
            ComputeModuleMark(size: size, isSelected: isSelected)
        case .settings:
            Image(systemName: isSelected ? "gearshape.fill" : "gearshape")
                .font(.system(size: max(12, size * 0.85), weight: isSelected ? .semibold : .medium))
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(
                    isSelected
                        ? theme.accent
                        : HimalayaColor.textSecondary(isDark)
                )
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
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
        case .compute: return l10n.moduleCompute
        case .settings: return l10n.moduleSettings
        }
    }

    public nonisolated func iconView(size: CGFloat = 16, isSelected: Bool = false) -> WorkspaceModuleIconView {
        WorkspaceModuleIconView(moduleID: id, size: size, isSelected: isSelected)
    }
}

public enum WorkspaceModuleRegistry {
    public static let allModules: [WorkspaceModuleDescriptor] = [
        WorkspaceModuleDescriptor(id: .proxy, shortcutKey: "1", isPrimary: true),
        WorkspaceModuleDescriptor(id: .antigravity, shortcutKey: "2", isPrimary: true),
        WorkspaceModuleDescriptor(id: .usage, shortcutKey: "3", isPrimary: true),
        WorkspaceModuleDescriptor(id: .logs, shortcutKey: "4", isPrimary: true),
        WorkspaceModuleDescriptor(id: .compute, shortcutKey: "5", isPrimary: true),
        WorkspaceModuleDescriptor(id: .settings, shortcutKey: ",", isPrimary: false)
    ]

    public static let primaryModules: [WorkspaceModuleDescriptor] = allModules.filter(\.isPrimary)

    public static let settingsModule: WorkspaceModuleDescriptor = WorkspaceModuleDescriptor(
        id: .settings,
        shortcutKey: ",",
        isPrimary: false
    )
}
