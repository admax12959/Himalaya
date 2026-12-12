import HimalayaDesign
import SwiftUI

/// Full-height left sidebar column (`208pt` expanded, `76pt` persistent collapsed icon rail).
/// Top `40pt` band reserves native macOS traffic-light clearance (`collapsedRailWidth >= trafficLightClearance`),
/// exposes an independent `WindowDragArea`, and locks brand + module icon centers at `x = 38.0pt`.
struct SidebarRailView: View {
    let primaryModules: [WorkspaceModuleDescriptor]
    let settingsModule: WorkspaceModuleDescriptor
    let selectedModule: WorkspaceModuleID
    let isCollapsed: Bool
    let isFullScreen: Bool
    let l10n: L10n
    let moduleBadges: [WorkspaceModuleID: StatusDotTone]
    let moduleBadgeCounts: [WorkspaceModuleID: Int]
    let onSelectModule: @MainActor @Sendable (WorkspaceModuleID) -> Void
    let onToggleSidebar: @MainActor @Sendable () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.sidebarLayoutProbe) private var layoutProbe

    var body: some View {
        let isDark = colorScheme == .dark
        let activeModule = selectedModule
        let collapsed = isCollapsed
        let currentL10n = l10n
        let badges = moduleBadges
        let badgeCounts = moduleBadgeCounts
        let selectAction = onSelectModule
        let railWidth = collapsed
            ? AppShellMetrics.collapsedRailWidth
            : AppShellMetrics.expandedRailWidth
        let wordmarkOpacity: Double = collapsed ? 0 : 1
        let contentActivityOpacity: Double = controlActiveState == .inactive
            ? HimalayaOpacity.inactiveWindowSidebar
            : 1.0

        VStack(alignment: .leading, spacing: 0) {
            // Top 40pt native chrome header:
            // - Collapsed (76pt): full-width WindowDragArea (native traffic lights float cleanly inside 0..<76pt)
            // - Expanded (208pt): traffic-light clearance + WindowDragArea + right-aligned collapse toggle
            HStack(spacing: 0) {
                if collapsed {
                    WindowDragArea()
                        .frame(
                            width: AppShellMetrics.collapsedRailWidth,
                            height: AppShellMetrics.titlebarHeight
                        )
                } else {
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
                    .transition(.opacity)
                }
            }
            .frame(width: railWidth, height: AppShellMetrics.titlebarHeight, alignment: .leading)

            VStack(alignment: .leading, spacing: 0) {
                // Brand lockup: peak mark center locked at x = 38.0pt (26 + 24/2)
                HStack(spacing: 8) {
                    HimalayaPeakMark(style: .micro, size: 22)
                        .frame(
                            width: AppShellMetrics.brandMarkSlotSize,
                            height: AppShellMetrics.brandMarkSlotSize
                        )

                    HimalayaWordmark(fontSize: 15.5)
                        .opacity(wordmarkOpacity)

                    Spacer(minLength: 0)
                }
                .padding(.leading, AppShellMetrics.brandMarkLeadingPadding)
                .padding(.trailing, AppShellMetrics.railOuterPadding)
                .padding(.top, 8)
                .padding(.bottom, 14)

                // Primary workspace modules (DisplayLink-safe @Sendable ForEach)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(primaryModules) { @Sendable module in
                        SidebarNavItem(
                            module: module,
                            title: module.title(l10n: currentL10n),
                            isSelected: activeModule == module.id,
                            isCollapsed: collapsed,
                            badgeTone: badges[module.id],
                            badgeCount: badgeCounts[module.id],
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
                    isCollapsed: collapsed,
                    badgeTone: badges[settingsModule.id],
                    badgeCount: badgeCounts[settingsModule.id],
                    onSelect: selectAction
                )
                .padding(.bottom, 8)
            }
            .opacity(contentActivityOpacity)
        }
        .frame(width: AppShellMetrics.expandedRailWidth, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(HimalayaColor.sidebarSurface(isDark))
        .frame(width: railWidth, alignment: .leading)
        .clipped()
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(AppShellMetrics.coordinateSpaceName))
        } action: { frame in
            layoutProbe?.report(.rail, frame: frame)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sidebar.rail")
    }
}
