import HimalayaDesign
import SwiftUI

/// Full-height left sidebar column (`208pt` expanded, `0pt` collapsed).
/// Top `40pt` band reserves native macOS traffic-light clearance, exposes an independent
/// `WindowDragArea`, and right-aligns the sidebar collapse toggle flush with traffic lights.
struct SidebarRailView: View {
    let primaryModules: [WorkspaceModuleDescriptor]
    let settingsModule: WorkspaceModuleDescriptor
    let selectedModule: WorkspaceModuleID
    let isCollapsed: Bool
    let isFullScreen: Bool
    let l10n: L10n
    let moduleBadges: [WorkspaceModuleID: StatusDotTone]
    let onSelectModule: @MainActor @Sendable (WorkspaceModuleID) -> Void
    let onToggleSidebar: @MainActor @Sendable () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let activeModule = selectedModule
        let currentL10n = l10n
        let badges = moduleBadges
        let selectAction = onSelectModule

        VStack(alignment: .leading, spacing: 0) {
            // Top 40pt native chrome header: traffic-light clearance + drag handle + collapse toggle
            HStack(spacing: 0) {
                Color.clear
                    .frame(
                        width: isFullScreen
                            ? AppShellMetrics.fullScreenLeadingInset
                            : AppShellMetrics.trafficLightClearance,
                        height: AppShellMetrics.titlebarHeight
                    )

                WindowDragArea()
                    .frame(maxWidth: .infinity)
                    .frame(height: AppShellMetrics.titlebarHeight)

                SidebarToggleButton(
                    helpText: currentL10n.toggleSidebar,
                    onToggle: onToggleSidebar
                )
                .padding(.trailing, 4)
            }
            .frame(height: AppShellMetrics.titlebarHeight)

            // Brand lockup
            HStack(spacing: 10) {
                HimalayaPeakMark(style: .micro, size: 22)
                    .frame(width: 24, height: 24)

                HimalayaWordmark(fontSize: 15.5)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 14)

            // Primary workspace modules (DisplayLink-safe @Sendable ForEach)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(primaryModules) { @Sendable module in
                    SidebarNavItem(
                        module: module,
                        title: module.title(l10n: currentL10n),
                        isSelected: activeModule == module.id,
                        badgeTone: badges[module.id],
                        onSelect: selectAction
                    )
                }
            }

            Spacer(minLength: 8)

            // Bottom-pinned Settings module
            SidebarNavItem(
                module: settingsModule,
                title: settingsModule.title(l10n: currentL10n),
                isSelected: activeModule == settingsModule.id,
                badgeTone: badges[settingsModule.id],
                onSelect: selectAction
            )
            .padding(.bottom, 8)
        }
        .frame(width: AppShellMetrics.expandedRailWidth, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(HimalayaColor.sidebarSurface(isDark))
        .opacity(isCollapsed ? 0 : 1)
        .frame(width: isCollapsed ? 0 : AppShellMetrics.expandedRailWidth, alignment: .leading)
        .clipped()
        .allowsHitTesting(!isCollapsed)
        .accessibilityHidden(isCollapsed)
    }
}
