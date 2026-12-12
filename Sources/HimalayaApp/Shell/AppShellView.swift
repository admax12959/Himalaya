import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Shared layout constants for the full-height two-column desktop shell.
public enum AppShellMetrics {
    public static let expandedRailWidth: CGFloat = 208
    public static let collapsedRailWidth: CGFloat = 76
    public static let titlebarHeight: CGFloat = 40
    public static let trafficLightClearance: CGFloat = 76
    public static let fullScreenLeadingInset: CGFloat = 12
    public static let railOuterPadding: CGFloat = 16
    public static let navItemHorizontalPadding: CGFloat = 12
    public static let navIconSlotSize: CGFloat = 20
    public static let brandMarkSlotSize: CGFloat = 24
    public static let brandMarkLeadingPadding: CGFloat = 26
    public static let collapsedItemWidth: CGFloat = collapsedRailWidth - (railOuterPadding * 2)
    public static let expandedItemWidth: CGFloat = expandedRailWidth - (railOuterPadding * 2)
    public static let coordinateSpaceName = HimalayaShellCoordinateSpace.name
}

/// Elements tracked by `SidebarLayoutProbe` during `--gui-smoke` runtime verification.
public enum SidebarLayoutElement: Sendable, Equatable, Hashable {
    case rail
    case divider
    case toggle
    case navButton(WorkspaceModuleID)
    case navIcon(WorkspaceModuleID)
}

/// Zero-overhead runtime geometry probe (`nil` in production; injected by `--gui-smoke`).
public struct SidebarLayoutProbe: Sendable {
    private let handler: @MainActor @Sendable (SidebarLayoutElement, CGRect) -> Void

    public init(_ handler: @escaping @MainActor @Sendable (SidebarLayoutElement, CGRect) -> Void) {
        self.handler = handler
    }

    @MainActor
    public func report(_ element: SidebarLayoutElement, frame: CGRect) {
        handler(element, frame)
    }
}

private struct SidebarLayoutProbeKey: EnvironmentKey {
    static let defaultValue: SidebarLayoutProbe? = nil
}

extension EnvironmentValues {
    public var sidebarLayoutProbe: SidebarLayoutProbe? {
        get { self[SidebarLayoutProbeKey.self] }
        set { self[SidebarLayoutProbeKey.self] = newValue }
    }
}

/// 100% module-agnostic full-height two-column macOS desktop shell:
/// - Root `HStack(spacing: 0)` full-height split (no horizontal pseudo-top bar, 1px opaque divider runs `y = 0...H`)
/// - Left column `SidebarRailView`: `208pt` expanded / `76pt` persistent collapsed icon rail, governed by `HimalayaCore.SidebarMachine`
/// - Collapsed rail width (`76pt`) matches `trafficLightClearance` (`76pt`) so native traffic lights sit cleanly inside the left column
/// - Right column main stage (`HimalayaColor.canvas`): transparent `40pt` top drag bar (with sidebar toggle when collapsed)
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
    public let moduleBadgeCounts: [WorkspaceModuleID: Int]
    /// Fired on every sidebar tap, including re-tapping the selected module (used to return a module to its home page).
    public let onModuleTapped: (@MainActor @Sendable (WorkspaceModuleID) -> Void)?
    private let moduleContent: (WorkspaceModuleID) -> ModuleContent

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.sidebarLayoutProbe) private var layoutProbe
    @State private var currentWidthZone: SidebarWidthZone = .above752
    @State private var hasCompletedInitialLayout = false

    public static var expandedRailWidth: CGFloat { AppShellMetrics.expandedRailWidth }
    public static var collapsedRailWidth: CGFloat { AppShellMetrics.collapsedRailWidth }

    public init(
        primaryModules: [WorkspaceModuleDescriptor] = WorkspaceModuleRegistry.primaryModules,
        settingsModule: WorkspaceModuleDescriptor = WorkspaceModuleRegistry.settingsModule,
        selectedModule: Binding<WorkspaceModuleID>,
        sidebarMachine: Binding<SidebarMachine>,
        autoCollapseSidebar: Bool,
        isFullScreen: Bool = false,
        l10n: L10n,
        moduleBadges: [WorkspaceModuleID: StatusDotTone] = [:],
        moduleBadgeCounts: [WorkspaceModuleID: Int] = [:],
        onModuleTapped: (@MainActor @Sendable (WorkspaceModuleID) -> Void)? = nil,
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
        self.moduleBadgeCounts = moduleBadgeCounts
        self.onModuleTapped = onModuleTapped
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
                moduleBadgeCounts: moduleBadgeCounts,
                onSelectModule: selectAction,
                onToggleSidebar: toggleAction
            )

            Rectangle()
                .fill(HimalayaColor.shellDivider(isDark))
                .frame(width: 1)
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .named(AppShellMetrics.coordinateSpaceName))
                } action: { frame in
                    layoutProbe?.report(.divider, frame: frame)
                }

            // Full-height right main stage (minWidth: 0 prevents wide module content from pushing the sidebar rail off-screen)
            VStack(spacing: 0) {
                MainStageChromeBar(
                    isSidebarCollapsed: isCollapsed,
                    toggleHelpText: l10n.toggleSidebar,
                    onToggleSidebar: toggleAction
                )
                .zIndex(1)

                moduleContent(selectedModule)
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .background(HimalayaColor.canvas(isDark))
        }
        .coordinateSpace(name: AppShellMetrics.coordinateSpaceName)
        .frame(minWidth: 640, minHeight: 560)
        .background(HimalayaColor.canvas(isDark))
        .ignoresSafeArea(.container, edges: .top)
        .animation(
            hasCompletedInitialLayout ? HimalayaMotion.standard(reduceMotion: reduceMotion) : nil,
            value: isCollapsed
        )
        .onAppear {
            guard !hasCompletedInitialLayout else { return }
            DispatchQueue.main.async {
                hasCompletedInitialLayout = true
            }
        }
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
        let onTapped = onModuleTapped
        return { @MainActor moduleID in
            onTapped?(moduleID)
            if binding.wrappedValue != moduleID { binding.wrappedValue = moduleID }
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
private struct MainStageChromeBar: View {
    let isSidebarCollapsed: Bool
    let toggleHelpText: String
    let onToggleSidebar: @MainActor @Sendable () -> Void

    var body: some View {
        HStack(spacing: 0) {
            if isSidebarCollapsed {
                SidebarToggleButton(
                    helpText: toggleHelpText,
                    onToggle: onToggleSidebar
                )
                .padding(.leading, 4)
                .transition(.opacity)
            }

            WindowDragArea()
                .frame(maxWidth: .infinity)
                .frame(height: AppShellMetrics.titlebarHeight)
        }
        .frame(height: AppShellMetrics.titlebarHeight)
    }
}
