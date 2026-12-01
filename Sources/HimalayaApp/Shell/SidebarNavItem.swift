import HimalayaDesign
import SwiftUI

/// Pure-value sidebar navigation row with `nonisolated init` so Swift 6 `ForEach { @Sendable ... }`
/// closures never synthesize `@MainActor` runtime executor checks on the DisplayLink thread.
struct SidebarNavItem: View {
    let module: WorkspaceModuleDescriptor
    let title: String
    let isSelected: Bool
    let badgeTone: StatusDotTone?
    let onSelect: @MainActor @Sendable (WorkspaceModuleID) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @State private var isHovered = false

    nonisolated init(
        module: WorkspaceModuleDescriptor,
        title: String,
        isSelected: Bool,
        badgeTone: StatusDotTone?,
        onSelect: @escaping @MainActor @Sendable (WorkspaceModuleID) -> Void
    ) {
        self.module = module
        self.title = title
        self.isSelected = isSelected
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

        Button(action: triggerSelection) {
            HStack(spacing: 10) {
                module.iconView(isSelected: isSelected)
                    .foregroundStyle(iconColor)
                    .frame(width: 20, height: 20)

                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(
                        isSelected
                            ? HimalayaColor.textPrimary(isDark)
                            : HimalayaColor.textSecondary(isDark)
                    )
                    .lineLimit(1)

                Spacer(minLength: 6)

                if let badgeTone {
                    Circle()
                        .fill(Self.badgeColor(for: badgeTone, isDark: isDark))
                        .frame(width: 7, height: 7)
                }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: HimalayaControlHeight.standard)
            .background(bgColor, in: shape)
            .overlay(shape.strokeBorder(borderColor, lineWidth: 1))
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .padding(.horizontal, 10)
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
        .accessibilityLabel(helpText)
        .help(helpText)
        .onHover { isHovered = $0 }
    }

    private func triggerToggle() {
        HimalayaHaptics.snap()
        onToggle()
    }
}
