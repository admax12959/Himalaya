import SwiftUI
import HimalayaCore
import HimalayaDesign

/// Discrete hysteresis zones for window-width driven sidebar auto-collapse.
/// Classifying inside `.onGeometryChange` guarantees 0 redundant view rebuilds per dragged pixel.
public enum SidebarWidthZone: Equatable, Sendable {
    case below728
    case midBelow740
    case midAbove740
    case above752

    public static func classify(_ width: CGFloat) -> SidebarWidthZone {
        if width < 728 { return .below728 }
        if width < 740 { return .midBelow740 }
        if width < 752 { return .midAbove740 }
        return .above752
    }
}

/// 100% module-agnostic Himalaya desktop shell:
/// - Unified 44pt top title bar (72pt traffic-light clearance + 44x44pt sidebar toggle + Spacer())
/// - Persistent 64pt <-> 208pt icon rail (icon center strictly locked at x = 32.0pt)
/// - Generic `moduleBadgeColor` closure for per-module status dots
/// - Settings pinned at bottom; zero business coupling.
public struct AppShellView<ModuleContent: View>: View {
    public let primaryModules: [WorkspaceModuleDescriptor]
    public let settingsModule: WorkspaceModuleDescriptor
    @Binding public var selectedModule: WorkspaceModuleID
    @Binding public var isSidebarCollapsed: Bool
    public let autoCollapseSidebar: Bool
    public let l10n: L10n
    public let moduleBadgeColor: (WorkspaceModuleID) -> Color?
    private let moduleContent: (WorkspaceModuleID) -> ModuleContent

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var userPinnedSidebar: Bool? = nil

    public static var collapsedRailWidth: CGFloat { 64 }
    public static var expandedRailWidth: CGFloat { 208 }

    public init(
        primaryModules: [WorkspaceModuleDescriptor] = WorkspaceModuleRegistry.primaryModules,
        settingsModule: WorkspaceModuleDescriptor = WorkspaceModuleRegistry.settingsModule,
        selectedModule: Binding<WorkspaceModuleID>,
        isSidebarCollapsed: Binding<Bool>,
        autoCollapseSidebar: Bool,
        l10n: L10n,
        moduleBadgeColor: @escaping (WorkspaceModuleID) -> Color?,
        @ViewBuilder moduleContent: @escaping (WorkspaceModuleID) -> ModuleContent
    ) {
        self.primaryModules = primaryModules
        self.settingsModule = settingsModule
        self._selectedModule = selectedModule
        self._isSidebarCollapsed = isSidebarCollapsed
        self.autoCollapseSidebar = autoCollapseSidebar
        self.l10n = l10n
        self.moduleBadgeColor = moduleBadgeColor
        self.moduleContent = moduleContent
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let railWidth = isSidebarCollapsed ? Self.collapsedRailWidth : Self.expandedRailWidth

        VStack(spacing: 0) {
            // Unified 44pt module-agnostic top title bar
            HStack(spacing: 0) {
                // 72pt clearance for macOS traffic light buttons (x = 55..69pt on macOS 15/26)
                Color.clear
                    .frame(width: 72, height: 44)

                Button {
                    HimalayaHaptics.snap()
                    withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
                        isSidebarCollapsed.toggle()
                        userPinnedSidebar = isSidebarCollapsed
                    }
                } label: {
                    HimalayaIcon("sidebar.left", size: 14)
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .frame(width: 34, height: 34)
                        .frame(minWidth: HimalayaHitTarget.minimum, minHeight: HimalayaHitTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(HimalayaPressButtonStyle())
                .focusEffectDisabled()
                .help(l10n.toggleSidebar)

                Spacer(minLength: 0)
            }
            .frame(height: 44)
            .background(HimalayaColor.sidebarSurface(isDark))
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(HimalayaColor.borderSubtle(isDark))
                    .frame(height: 1)
            }

            HStack(spacing: 0) {
                // Persistent 64pt <-> 208pt icon rail
                sidebarRail(isDark: isDark, width: railWidth)

                Rectangle()
                    .fill(HimalayaColor.borderSubtle(isDark))
                    .frame(width: 1)

                // Active module stage
                ZStack {
                    HimalayaColor.canvas(isDark)
                    moduleContent(selectedModule)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 640, minHeight: 560)
        .onGeometryChange(for: SidebarWidthZone.self) { proxy in
            SidebarWidthZone.classify(proxy.size.width)
        } action: { newZone in
            guard autoCollapseSidebar else { return }
            switch newZone {
            case .below728:
                if !isSidebarCollapsed {
                    withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
                        isSidebarCollapsed = true
                    }
                }
            case .above752:
                if userPinnedSidebar == nil && isSidebarCollapsed {
                    withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
                        isSidebarCollapsed = false
                    }
                }
            case .midBelow740, .midAbove740:
                break
            }
        }
    }

    private func sidebarRail(isDark: Bool, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Brand lockup: Alpenglow Crest (icon center locked at x = 32pt = 10 + 22)
            HStack(spacing: 10) {
                HimalayaPeakMark(style: .micro, size: 22)
                    .frame(width: 44, height: 44)

                if !isSidebarCollapsed {
                    HimalayaWordmark(fontSize: 15.5)
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 12)

            // Primary modules
            VStack(alignment: .leading, spacing: 4) {
                ForEach(primaryModules) { module in
                    sidebarItem(module: module, isDark: isDark)
                }
            }

            Spacer(minLength: 8)

            // Bottom pinned Settings only (zero collapse button at bottom)
            sidebarItem(module: settingsModule, isDark: isDark)
                .padding(.bottom, 10)
        }
        .frame(width: width, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(HimalayaColor.sidebarSurface(isDark))
        .clipped()
    }

    private func sidebarItem(module: WorkspaceModuleDescriptor, isDark: Bool) -> some View {
        let isSelected = selectedModule == module.id
        let badgeColor = moduleBadgeColor(module.id)
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        return Button {
            guard selectedModule != module.id else { return }
            HimalayaHaptics.snap()
            selectedModule = module.id
        } label: {
            HStack(spacing: 10) {
                // Fixed 44x44pt icon slot with 10pt outer padding -> center strictly locked at x = 32.0pt
                ZStack {
                    module.iconView(isSelected: isSelected)
                        .foregroundStyle(
                            isSelected
                                ? HimalayaColor.textPrimary(isDark)
                                : HimalayaColor.textSecondary(isDark)
                        )

                    if let badgeColor {
                        Circle()
                            .fill(badgeColor)
                            .frame(width: 7, height: 7)
                            .overlay(
                                Circle()
                                    .strokeBorder(
                                        isSelected
                                            ? HimalayaColor.selectedNeutral(isDark)
                                            : HimalayaColor.sidebarSurface(isDark),
                                        lineWidth: 1.5
                                    )
                                    .padding(-1.5)
                            )
                            .offset(x: 8, y: 8)
                    }
                }
                .frame(width: 44, height: 44)

                if !isSidebarCollapsed {
                    Text(module.title(l10n: l10n))
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(
                            isSelected
                                ? HimalayaColor.textPrimary(isDark)
                                : HimalayaColor.textSecondary(isDark)
                        )
                        .lineLimit(1)
                        .transition(.opacity)
                    Spacer(minLength: 6)
                }
            }
            .frame(
                width: isSidebarCollapsed ? 44 : (Self.expandedRailWidth - 20),
                height: 44,
                alignment: .leading
            )
            .background(
                isSelected ? HimalayaColor.selectedNeutral(isDark) : Color.clear,
                in: shape
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .padding(.horizontal, 10)
        .help(module.title(l10n: l10n))
    }
}
