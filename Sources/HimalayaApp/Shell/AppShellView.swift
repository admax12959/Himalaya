import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Shared layout constants for the full-height two-column desktop shell.
public enum AppShellMetrics {
    public static let expandedRailWidth: CGFloat = 208
    public static let titlebarHeight: CGFloat = 40
    public static let trafficLightClearance: CGFloat = 76
    public static let fullScreenLeadingInset: CGFloat = 12
}

/// 100% module-agnostic full-height two-column macOS desktop shell:
/// - Root `HStack(spacing: 0)` full-height split (no horizontal pseudo-top bar, divider runs `y = 0...H`)
/// - Left column `SidebarRailView`: `208pt` expanded / `0pt` fully collapsed, governed by `HimalayaCore.SidebarMachine`
/// - Right column main stage (`HimalayaColor.canvas`): transparent `40pt` top drag bar; when collapsed,
///   reserves `76pt` traffic-light clearance (`12pt` in full screen) + `44×44pt` expand button flush with traffic lights
/// - Consumes pure value `[WorkspaceModuleID: StatusDotTone]` badges with zero business ViewModel coupling.
public struct AppShellView<ModuleContent: View>: View {
    public let primaryModules: [WorkspaceModuleDescriptor]
    public let settingsModule: WorkspaceModuleDescriptor
    @Binding public var selectedModule: WorkspaceModuleID
    @Binding public var sidebarMachine: SidebarMachine
    public let autoCollapseSidebar: Bool
    public let isFullScreen: Bool
    public let l10n: L10n
    public let moduleBadges: [WorkspaceModuleID: StatusDotTone]
    private let moduleContent: (WorkspaceModuleID) -> ModuleContent

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var currentWidthZone: SidebarWidthZone = .above752

    public static var expandedRailWidth: CGFloat { AppShellMetrics.expandedRailWidth }

    public init(
        primaryModules: [WorkspaceModuleDescriptor] = WorkspaceModuleRegistry.primaryModules,
        settingsModule: WorkspaceModuleDescriptor = WorkspaceModuleRegistry.settingsModule,
        selectedModule: Binding<WorkspaceModuleID>,
        sidebarMachine: Binding<SidebarMachine>,
        autoCollapseSidebar: Bool,
        isFullScreen: Bool = false,
        l10n: L10n,
        moduleBadges: [WorkspaceModuleID: StatusDotTone] = [:],
        @ViewBuilder moduleContent: @escaping (WorkspaceModuleID) -> ModuleContent
    ) {
        self.primaryModules = primaryModules
        self.settingsModule = settingsModule
        self._selectedModule = selectedModule
        self._sidebarMachine = sidebarMachine
        self.autoCollapseSidebar = autoCollapseSidebar
        self.isFullScreen = isFullScreen
        self.l10n = l10n
        self.moduleBadges = moduleBadges
        self.moduleContent = moduleContent
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let isCollapsed = sidebarMachine.isCollapsed
        let selectAction = makeSelectAction()
        let toggleAction = makeToggleAction()

        HStack(spacing: 0) {
            SidebarRailView(
                primaryModules: primaryModules,
                settingsModule: settingsModule,
                selectedModule: selectedModule,
                isCollapsed: isCollapsed,
                isFullScreen: isFullScreen,
                l10n: l10n,
                moduleBadges: moduleBadges,
                onSelectModule: selectAction,
                onToggleSidebar: toggleAction
            )

            Rectangle()
                .fill(HimalayaColor.shellDivider(isDark))
                .frame(width: isCollapsed ? 0 : 1)
                .opacity(isCollapsed ? 0 : 1)

            // Full-height right main stage
            VStack(spacing: 0) {
                MainStageChromeBar(
                    isSidebarCollapsed: isCollapsed,
                    isFullScreen: isFullScreen,
                    toggleHelpText: l10n.toggleSidebar,
                    onToggleSidebar: toggleAction
                )

                moduleContent(selectedModule)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(HimalayaColor.canvas(isDark))
        }
        .frame(minWidth: 640, minHeight: 560)
        .background(HimalayaColor.canvas(isDark))
        .ignoresSafeArea(.container, edges: .top)
        .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: isCollapsed)
        .onGeometryChange(for: SidebarWidthZone.self) { proxy in
            SidebarWidthZone.classify(Double(proxy.size.width))
        } action: { newZone in
            currentWidthZone = newZone
            _ = sidebarMachine.transition(
                event: .widthZoneChanged(newZone, autoCollapseEnabled: autoCollapseSidebar)
            )
        }
        .onChange(of: autoCollapseSidebar) { _, enabled in
            _ = sidebarMachine.transition(
                event: .autoCollapseSettingChanged(enabled, currentZone: currentWidthZone)
            )
        }
    }

    private func makeSelectAction() -> @MainActor @Sendable (WorkspaceModuleID) -> Void {
        let binding = $selectedModule
        return { @MainActor moduleID in
            guard binding.wrappedValue != moduleID else { return }
            binding.wrappedValue = moduleID
        }
    }

    private func makeToggleAction() -> @MainActor @Sendable () -> Void {
        let binding = $sidebarMachine
        return { @MainActor in
            var machine = binding.wrappedValue
            _ = machine.transition(event: .toggleCommand)
            binding.wrappedValue = machine
        }
    }
}

/// Transparent 40pt titlebar drag strip at the top of the right main content column.
/// Only renders the traffic-light clearance + expand button when the sidebar is collapsed (`width == 0`).
private struct MainStageChromeBar: View {
    let isSidebarCollapsed: Bool
    let isFullScreen: Bool
    let toggleHelpText: String
    let onToggleSidebar: @MainActor @Sendable () -> Void

    var body: some View {
        HStack(spacing: 0) {
            if isSidebarCollapsed {
                Color.clear
                    .frame(
                        width: isFullScreen
                            ? AppShellMetrics.fullScreenLeadingInset
                            : AppShellMetrics.trafficLightClearance,
                        height: AppShellMetrics.titlebarHeight
                    )

                SidebarToggleButton(
                    helpText: toggleHelpText,
                    onToggle: onToggleSidebar
                )
            }

            WindowDragArea()
                .frame(maxWidth: .infinity)
                .frame(height: AppShellMetrics.titlebarHeight)
        }
        .frame(height: AppShellMetrics.titlebarHeight)
    }
}
