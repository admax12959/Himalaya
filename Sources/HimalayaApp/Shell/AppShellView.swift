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
    public static let scrollCoverThreshold: CGFloat = -20.0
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
/// - Right column main stage (`HimalayaColor.canvas`): transparent `40pt` top drag bar that fades in `.headerView`
///   material when content scrolls past `-20pt` and resets cleanly on module switches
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
    @Environment(\.sidebarLayoutProbe) private var layoutProbe
    @State private var currentWidthZone: SidebarWidthZone = .above752
    @State private var contentScrollOffset: CGFloat = 0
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
        let scrollObserver = makeScrollOffsetObserver()
        let isScrollCoverActive = contentScrollOffset <= AppShellMetrics.scrollCoverThreshold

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
                    isScrollCoverActive: isScrollCoverActive,
                    toggleHelpText: l10n.toggleSidebar,
                    onToggleSidebar: toggleAction
                )
                .zIndex(1)

                moduleContent(selectedModule)
                    .environment(\.himalayaScrollOffsetObserver, scrollObserver)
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
        .onChange(of: selectedModule) { _, _ in
            if contentScrollOffset != 0 {
                contentScrollOffset = 0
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

    private func makeScrollOffsetObserver() -> HimalayaScrollOffsetObserver {
        let offsetBinding = $contentScrollOffset
        return HimalayaScrollOffsetObserver { @MainActor offset in
            if abs(offsetBinding.wrappedValue - offset) >= 0.5 || (offset == 0 && offsetBinding.wrappedValue != 0) {
                offsetBinding.wrappedValue = offset
            }
        }
    }
}

/// Transparent 40pt titlebar drag strip at the top of the right main content column.
/// Fades in `.headerView` vibrancy material + physical 1px hairline (+ light active soft shadow)
/// when content scrolls past `-20.0pt`.
private struct MainStageChromeBar: View {
    let isSidebarCollapsed: Bool
    let isScrollCoverActive: Bool
    let toggleHelpText: String
    let onToggleSidebar: @MainActor @Sendable () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let isDark = colorScheme == .dark
        let showSoftShadow = isScrollCoverActive && !isDark && controlActiveState != .inactive
        let physicalHairlineHeight = 1.0 / max(1.0, displayScale)

        ZStack(alignment: .bottom) {
            HeaderMaterialBackdropView()
                .opacity(isScrollCoverActive ? 1 : 0)
                .allowsHitTesting(false)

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

            Rectangle()
                .fill(HimalayaColor.shellDivider(isDark))
                .frame(height: physicalHairlineHeight)
                .opacity(isScrollCoverActive ? 1 : 0)
                .allowsHitTesting(false)
        }
        .frame(height: AppShellMetrics.titlebarHeight)
        .shadow(
            color: showSoftShadow ? Color.black.opacity(0.04) : .clear,
            radius: showSoftShadow ? 2 : 0,
            x: 0,
            y: showSoftShadow ? 1 : 0
        )
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isScrollCoverActive)
    }
}
