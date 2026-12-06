import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Pure SwiftUI project attribution list inside the Overview "归属" card (#4 §5).
/// Renders precomputed immutable `UsageWorkspaceRowSnapshot` items (zero per-frame formatting or `NSDecimalNumber`).
internal struct UsageWorkspacesTableSectionView: View {
    let rows: [UsageWorkspaceRowSnapshot]
    let hasPricedData: Bool
    let l10n: L10n
    let isDark: Bool
    let onSelectWorkspace: @MainActor @Sendable (String) -> Void

    @State private var rowLayout: UsageCompactRowLayoutMachine = .unmeasured

    var body: some View {
        let compact = rowLayout.isCompact
        let drillHelp = l10n.usageWorkspaceDrillDownHelp
        let onSelect = onSelectWorkspace

        VStack(alignment: .leading, spacing: 0) {
            if rows.isEmpty {
                HimalayaEmptyStateView(
                    kind: .initial,
                    title: l10n.usageEmptyWorkspaces
                ) {
                    UsageModuleMark(size: 20, isSelected: false)
                }
            } else {
                headerRow(isCompact: compact)

                HimalayaRowDivider()

                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { @Sendable row in
                        UsageWorkspaceRowView(
                            row: row,
                            hasPricedData: hasPricedData,
                            isCompactWidth: compact,
                            isDark: isDark,
                            drillDownHelp: drillHelp,
                            onSelect: onSelect
                        )
                        .equatable()
                    }
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let nextLayout = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
            if rowLayout != nextLayout {
                rowLayout = nextLayout
            }
        }
    }

    private func headerRow(isCompact: Bool) -> some View {
        HStack(spacing: 6) {
            Text(l10n.usageColWorkspace)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

            if !isCompact {
                Text(l10n.usageColSessions)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 56, alignment: .trailing)
            }

            Text(l10n.usageColCost)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(width: 72, alignment: .trailing)

            Text(l10n.usageColShare)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(width: 64, alignment: .trailing)

            if !isCompact {
                Text(l10n.usageColCacheNetSavings)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 72, alignment: .trailing)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
    }
}

private struct UsageWorkspaceRowView: View, Equatable {
    let row: UsageWorkspaceRowSnapshot
    let hasPricedData: Bool
    let isCompactWidth: Bool
    let isDark: Bool
    let drillDownHelp: String
    let onSelect: @MainActor @Sendable (String) -> Void

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false
    @State private var isKeyboardFocused: Bool = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        row: UsageWorkspaceRowSnapshot,
        hasPricedData: Bool,
        isCompactWidth: Bool,
        isDark: Bool,
        drillDownHelp: String,
        onSelect: @escaping @MainActor @Sendable (String) -> Void
    ) {
        self.row = row
        self.hasPricedData = hasPricedData
        self.isCompactWidth = isCompactWidth
        self.isDark = isDark
        self.drillDownHelp = drillDownHelp
        self.onSelect = onSelect
    }

    nonisolated static func == (lhs: UsageWorkspaceRowView, rhs: UsageWorkspaceRowView) -> Bool {
        lhs.row == rhs.row
            && lhs.hasPricedData == rhs.hasPricedData
            && lhs.isCompactWidth == rhs.isCompactWidth
            && lhs.isDark == rhs.isDark
            && lhs.drillDownHelp == rhs.drillDownHelp
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let savingsColor: Color = switch row.savingsTone {
        case .positive: HimalayaColor.statusGreen(isDark)
        case .negative: HimalayaColor.statusRed(isDark)
        case .neutral, .unavailable: HimalayaColor.textTertiary(isDark)
        }

        VStack(alignment: .leading, spacing: 0) {
            if row.showTopDivider {
                HimalayaRowDivider()
            }

            Button {
                HimalayaHaptics.snap()
                onSelect(row.workspaceID)
            } label: {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: row.displayTitle)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(
                                row.isUnassigned
                                    ? HimalayaColor.textTertiary(isDark)
                                    : HimalayaColor.textPrimary(isDark)
                            )
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if let canonicalPath = row.canonicalPath, !canonicalPath.isEmpty {
                            Text(verbatim: canonicalPath)
                                .font(.system(size: 10.5, weight: .regular))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

                    if !isCompactWidth {
                        Text(verbatim: row.sessionCountText)
                            .font(.system(size: 11.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                            .frame(width: 56, alignment: .trailing)
                    }

                    Text(verbatim: row.costText)
                        .font(.system(size: 11.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(
                            row.isUnassigned
                                ? HimalayaColor.textTertiary(isDark)
                                : HimalayaColor.textPrimary(isDark)
                        )
                        .lineLimit(1)
                        .frame(width: 72, alignment: .trailing)

                    VStack(alignment: .trailing, spacing: 4) {
                        Text(verbatim: row.sharePctText)
                            .font(.system(size: 11.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)

                        ZStack(alignment: .leading) {
                            Capsule(style: .circular)
                                .fill(HimalayaColor.segmentedTrack(isDark))
                                .frame(width: 48, height: 3)

                            if hasPricedData && row.clampedShare > 0 {
                                Capsule(style: .circular)
                                    .fill(row.isUnassigned ? HimalayaColor.textTertiary(isDark) : theme.accent)
                                    .frame(width: max(2, round(48 * row.clampedShare)), height: 3)
                            }
                        }
                    }
                    .frame(width: 64, alignment: .trailing)

                    if !isCompactWidth {
                        Text(verbatim: row.savingsText)
                            .font(.system(size: 11.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(savingsColor)
                            .lineLimit(1)
                            .frame(width: 72, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 6)
                .frame(minHeight: 48)
                .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .focused($isFocused)
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
            .help(drillDownHelp)
            .accessibilityLabel("\(row.displayTitle), \(row.costText)")
            .onHover { isHovered = $0 }
            .onChange(of: isFocused) { _, focused in
                isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            }
        }
    }
}

// MARK: - Effort Tier Attribution Table (Overview "归属" Card Lens 3)

internal struct UsageEffortTiersTableSectionView: View {
    let rows: [UsageEffortRowSnapshot]
    let hasPricedData: Bool
    let l10n: L10n
    let isDark: Bool

    @State private var rowLayout: UsageCompactRowLayoutMachine = .unmeasured

    var body: some View {
        let compact = rowLayout.isCompact

        VStack(alignment: .leading, spacing: 0) {
            if rows.isEmpty {
                HimalayaEmptyStateView(
                    kind: .initial,
                    title: l10n.usageEmptyEffortTiers
                ) {
                    UsageModuleMark(size: 20, isSelected: false)
                }
            } else {
                headerRow(isCompact: compact)

                HimalayaRowDivider()

                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { @Sendable row in
                        UsageEffortTierRowView(
                            row: row,
                            hasPricedData: hasPricedData,
                            isCompactWidth: compact,
                            isDark: isDark
                        )
                        .equatable()
                    }
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let nextLayout = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
            if rowLayout != nextLayout {
                rowLayout = nextLayout
            }
        }
    }

    private func headerRow(isCompact: Bool) -> some View {
        HStack(spacing: 6) {
            Text(l10n.usageColEffortTier)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

            if !isCompact {
                Text(l10n.usageColRequests)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 56, alignment: .trailing)
            }

            Text(l10n.usageColCost)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(width: 72, alignment: .trailing)

            Text(l10n.usageColShare)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(width: 64, alignment: .trailing)

            if !isCompact {
                Text(l10n.usageColThinkingShare)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 56, alignment: .trailing)

                Text(l10n.usageColCacheNetSavings)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 72, alignment: .trailing)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
    }
}

private struct UsageEffortTierRowView: View, Equatable {
    let row: UsageEffortRowSnapshot
    let hasPricedData: Bool
    let isCompactWidth: Bool
    let isDark: Bool

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    nonisolated init(
        row: UsageEffortRowSnapshot,
        hasPricedData: Bool,
        isCompactWidth: Bool,
        isDark: Bool
    ) {
        self.row = row
        self.hasPricedData = hasPricedData
        self.isCompactWidth = isCompactWidth
        self.isDark = isDark
    }

    nonisolated static func == (lhs: UsageEffortTierRowView, rhs: UsageEffortTierRowView) -> Bool {
        lhs.row == rhs.row
            && lhs.hasPricedData == rhs.hasPricedData
            && lhs.isCompactWidth == rhs.isCompactWidth
            && lhs.isDark == rhs.isDark
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let isStandard = row.tier == .standard
        let savingsColor: Color = switch row.savingsTone {
        case .positive: HimalayaColor.statusGreen(isDark)
        case .negative: HimalayaColor.statusRed(isDark)
        case .neutral, .unavailable: HimalayaColor.textTertiary(isDark)
        }

        VStack(alignment: .leading, spacing: 0) {
            if row.showTopDivider {
                HimalayaRowDivider()
            }

            HStack(spacing: 6) {
                Text(verbatim: row.displayTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(
                        isStandard
                            ? HimalayaColor.textSecondary(isDark)
                            : HimalayaColor.textPrimary(isDark)
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

                if !isCompactWidth {
                    Text(verbatim: row.requestCountText)
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                        .frame(width: 56, alignment: .trailing)
                }

                Text(verbatim: row.costText)
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .frame(width: 72, alignment: .trailing)

                VStack(alignment: .trailing, spacing: 4) {
                    Text(verbatim: row.sharePctText)
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)

                    ZStack(alignment: .leading) {
                        Capsule(style: .circular)
                            .fill(HimalayaColor.segmentedTrack(isDark))
                            .frame(width: 48, height: 3)

                        if row.clampedShare > 0 {
                            Capsule(style: .circular)
                                .fill(isStandard ? HimalayaColor.textTertiary(isDark) : theme.accent)
                                .frame(width: max(2, round(48 * row.clampedShare)), height: 3)
                        }
                    }
                }
                .frame(width: 64, alignment: .trailing)

                if !isCompactWidth {
                    Text(verbatim: row.thinkingShareText)
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                        .frame(width: 56, alignment: .trailing)

                    Text(verbatim: row.savingsText)
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(hasPricedData ? savingsColor : HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                        .frame(width: 72, alignment: .trailing)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 6)
            .frame(minHeight: 48)
            .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
            .contentShape(Rectangle())
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
            .help(row.helpText)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(row.displayTitle), \(row.costText), \(row.sharePctText)")
            .onHover { isHovered = $0 }
        }
    }
}

// MARK: - Client Surface Attribution Table (Overview "归属" Card Lens 4)

internal struct UsageClientSurfacesTableSectionView: View {
    let rows: [UsageClientSurfaceRowSnapshot]
    let hasPricedData: Bool
    let l10n: L10n
    let isDark: Bool

    @State private var rowLayout: UsageCompactRowLayoutMachine = .unmeasured

    var body: some View {
        let compact = rowLayout.isCompact

        VStack(alignment: .leading, spacing: 0) {
            if rows.isEmpty {
                HimalayaEmptyStateView(
                    kind: .initial,
                    title: l10n.usageEmptyClientSurfaces
                ) {
                    UsageModuleMark(size: 20, isSelected: false)
                }
            } else {
                headerRow(isCompact: compact)

                HimalayaRowDivider()

                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { @Sendable row in
                        UsageClientSurfaceRowView(
                            row: row,
                            hasPricedData: hasPricedData,
                            isCompactWidth: compact,
                            isDark: isDark
                        )
                        .equatable()
                    }
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let nextLayout = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
            if rowLayout != nextLayout {
                rowLayout = nextLayout
            }
        }
    }

    private func headerRow(isCompact: Bool) -> some View {
        HStack(spacing: 6) {
            Text(l10n.usageColClientSurface)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

            if !isCompact {
                Text(l10n.usageColRequests)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 56, alignment: .trailing)
            }

            Text(l10n.usageColCost)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(width: 72, alignment: .trailing)

            Text(l10n.usageColShare)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(width: 64, alignment: .trailing)

            if !isCompact {
                Text(l10n.usageColCacheNetSavings)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 72, alignment: .trailing)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
    }
}

private struct UsageClientSurfaceRowView: View, Equatable {
    let row: UsageClientSurfaceRowSnapshot
    let hasPricedData: Bool
    let isCompactWidth: Bool
    let isDark: Bool

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    nonisolated init(
        row: UsageClientSurfaceRowSnapshot,
        hasPricedData: Bool,
        isCompactWidth: Bool,
        isDark: Bool
    ) {
        self.row = row
        self.hasPricedData = hasPricedData
        self.isCompactWidth = isCompactWidth
        self.isDark = isDark
    }

    nonisolated static func == (lhs: UsageClientSurfaceRowView, rhs: UsageClientSurfaceRowView) -> Bool {
        lhs.row == rhs.row
            && lhs.hasPricedData == rhs.hasPricedData
            && lhs.isCompactWidth == rhs.isCompactWidth
            && lhs.isDark == rhs.isDark
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let savingsColor: Color = switch row.savingsTone {
        case .positive: HimalayaColor.statusGreen(isDark)
        case .negative: HimalayaColor.statusRed(isDark)
        case .neutral, .unavailable: HimalayaColor.textTertiary(isDark)
        }

        VStack(alignment: .leading, spacing: 0) {
            if row.showTopDivider {
                HimalayaRowDivider()
            }

            HStack(spacing: 6) {
                Text(verbatim: row.displayTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(
                        row.isUnknown
                            ? HimalayaColor.textTertiary(isDark)
                            : HimalayaColor.textPrimary(isDark)
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

                if !isCompactWidth {
                    Text(verbatim: row.requestCountText)
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                        .frame(width: 56, alignment: .trailing)
                }

                Text(verbatim: row.costText)
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(
                        row.isUnknown
                            ? HimalayaColor.textTertiary(isDark)
                            : HimalayaColor.textPrimary(isDark)
                    )
                    .lineLimit(1)
                    .frame(width: 72, alignment: .trailing)

                VStack(alignment: .trailing, spacing: 4) {
                    Text(verbatim: row.sharePctText)
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)

                    ZStack(alignment: .leading) {
                        Capsule(style: .circular)
                            .fill(HimalayaColor.segmentedTrack(isDark))
                            .frame(width: 48, height: 3)

                        if row.clampedShare > 0 {
                            Capsule(style: .circular)
                                .fill(row.isUnknown ? HimalayaColor.textTertiary(isDark) : theme.accent)
                                .frame(width: max(2, round(48 * row.clampedShare)), height: 3)
                        }
                    }
                }
                .frame(width: 64, alignment: .trailing)

                if !isCompactWidth {
                    Text(verbatim: row.savingsText)
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(hasPricedData ? savingsColor : HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                        .frame(width: 72, alignment: .trailing)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 6)
            .frame(minHeight: 48)
            .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
            .contentShape(Rectangle())
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
            .help(row.helpText)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(row.displayTitle), \(row.costText), \(row.sharePctText)")
            .onHover { isHovered = $0 }
        }
    }
}
