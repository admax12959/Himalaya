import HimalayaDesign
import SwiftUI

/// Pure-value sidebar navigation row with `nonisolated init` so Swift 6 `ForEach { @Sendable ... }`
/// closures never synthesize `@MainActor` runtime executor checks on the DisplayLink thread.
///
/// Horizontal center lock (`x = 38.0pt`):
/// - Outer horizontal padding: `16pt` (`AppShellMetrics.railOuterPadding`)
/// - Inner leading padding: `12pt` (`AppShellMetrics.navItemHorizontalPadding`)
/// - Icon slot: `20×20pt` (`AppShellMetrics.navIconSlotSize`) -> center `16 + 12 + 10 = 38.0pt`
/// - Collapsed visual pill: `44×34pt` (`12 + 20 + 12 = 44pt`), hit target `44×44pt`
/// - Expanded visual pill: `176×34pt` (`208 - 32 = 176pt`), hit target `176×44pt`
struct SidebarNavItem: View {
    let module: WorkspaceModuleDescriptor
    let title: String
    let isSelected: Bool
    let isCollapsed: Bool
    let badgeTone: StatusDotTone?
    let onSelect: @MainActor @Sendable (WorkspaceModuleID) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.sidebarLayoutProbe) private var layoutProbe
    @State private var isHovered = false

    nonisolated init(
        module: WorkspaceModuleDescriptor,
        title: String,
        isSelected: Bool,
        isCollapsed: Bool,
        badgeTone: StatusDotTone?,
        onSelect: @escaping @MainActor @Sendable (WorkspaceModuleID) -> Void
    ) {
        self.module = module
        self.title = title
        self.isSelected = isSelected
        self.isCollapsed = isCollapsed
        self.badgeTone = badgeTone
        self.onSelect = onSelect
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let bgColor: Color = if isSelected {
            HimalayaColor.selectedNeutral(isDark)
        } else if isHovered {
            HimalayaColor.hoverNeutral(isDark)
        } else {
            Color.clear
        }
        let borderColor: Color = isSelected ? HimalayaColor.borderSubtle(isDark) : Color.clear
        let iconColor: Color = if isSelected {
            theme.accent
        } else if isHovered {
            HimalayaColor.textPrimary(isDark)
        } else {
            HimalayaColor.textSecondary(isDark)
        }
        let itemWidth: CGFloat = isCollapsed
            ? AppShellMetrics.collapsedItemWidth
            : AppShellMetrics.expandedItemWidth
        let expandedLabelOpacity: Double = isCollapsed ? 0 : 1
        let collapsedBadgeOpacity: Double = isCollapsed ? 1 : 0

        Button(action: triggerSelection) {
            HStack(spacing: 10) {
                ZStack {
                    module.iconView(isSelected: isSelected)
                        .foregroundStyle(iconColor)
                        .frame(
                            width: AppShellMetrics.navIconSlotSize,
                            height: AppShellMetrics.navIconSlotSize
                        )

                    // Collapsed-state corner status dot with exact composited 1.5pt cutout ring
                    if let badgeTone {
                        ZStack {
                            Circle()
                                .fill(HimalayaColor.sidebarSurface(isDark))
                                .frame(width: 10, height: 10)
                            Circle()
                                .fill(bgColor)
                                .frame(width: 10, height: 10)
                            Circle()
                                .fill(Self.badgeColor(for: badgeTone, isDark: isDark))
                                .frame(width: 7, height: 7)
                        }
                        .offset(x: 8, y: -7)
                        .opacity(collapsedBadgeOpacity)
                        .allowsHitTesting(false)
                    }
                }
                .frame(
                    width: AppShellMetrics.navIconSlotSize,
                    height: AppShellMetrics.navIconSlotSize
                )
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .named(AppShellMetrics.coordinateSpaceName))
                } action: { frame in
                    layoutProbe?.report(.navIcon(module.id), frame: frame)
                }

                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(
                        isSelected
                            ? HimalayaColor.textPrimary(isDark)
                            : HimalayaColor.textSecondary(isDark)
                    )
                    .lineLimit(1)
                    .opacity(expandedLabelOpacity)

                Spacer(minLength: 6)

                if let badgeTone {
                    Circle()
                        .fill(Self.badgeColor(for: badgeTone, isDark: isDark))
                        .frame(width: 7, height: 7)
                        .opacity(expandedLabelOpacity)
                }
            }
            .padding(.horizontal, AppShellMetrics.navItemHorizontalPadding)
            .frame(
                width: AppShellMetrics.expandedItemWidth,
                height: HimalayaControlHeight.standard,
                alignment: .leading
            )
            .frame(
                width: itemWidth,
                height: HimalayaControlHeight.standard,
                alignment: .leading
            )
            .clipped()
            .background(bgColor, in: shape)
            .overlay(shape.strokeBorder(borderColor, lineWidth: 1))
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(AppShellMetrics.coordinateSpaceName))
        } action: { frame in
            layoutProbe?.report(.navButton(module.id), frame: frame)
        }
        .padding(.horizontal, AppShellMetrics.railOuterPadding)
        .accessibilityLabel(title)
        .accessibilityIdentifier("sidebar.nav.\(module.id.rawValue)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(title)
        .onHover { isHovered = $0 }
    }

    private func triggerSelection() {
        guard !isSelected else { return }
        HimalayaHaptics.snap()
        onSelect(module.id)
    }

    private static func badgeColor(for tone: StatusDotTone, isDark: Bool) -> Color {
        switch tone {
        case .green: HimalayaColor.statusGreen(isDark)
        case .amber: HimalayaColor.statusAmber(isDark)
        case .red: HimalayaColor.statusRed(isDark)
        case .neutral: HimalayaColor.textTertiary(isDark)
        }
    }
}

/// Unified 34×34pt visual / 44×44pt hit-target sidebar toggle button placed flush with traffic lights.
struct SidebarToggleButton: View {
    let helpText: String
    let onToggle: @MainActor @Sendable () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.sidebarLayoutProbe) private var layoutProbe
    @State private var isHovered = false

    nonisolated init(
        helpText: String,
        onToggle: @escaping @MainActor @Sendable () -> Void
    ) {
        self.helpText = helpText
        self.onToggle = onToggle
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)

        Button(action: triggerToggle) {
            HimalayaIcon("sidebar.left", size: 14)
                .foregroundStyle(
                    isHovered
                        ? HimalayaColor.textPrimary(isDark)
                        : HimalayaColor.textSecondary(isDark)
                )
                .frame(width: HimalayaControlHeight.standard, height: HimalayaControlHeight.standard)
                .background(
                    isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                    in: shape
                )
                .overlay(
                    shape.strokeBorder(
                        isHovered ? HimalayaColor.borderSubtle(isDark) : Color.clear,
                        lineWidth: 1
                    )
                )
                .frame(minWidth: HimalayaHitTarget.minimum, minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(AppShellMetrics.coordinateSpaceName))
        } action: { frame in
            layoutProbe?.report(.toggle, frame: frame)
        }
        .accessibilityLabel(helpText)
        .accessibilityIdentifier("sidebar.toggle")
        .help(helpText)
        .onHover { isHovered = $0 }
    }

    private func triggerToggle() {
        HimalayaHaptics.snap()
        onToggle()
    }
}
