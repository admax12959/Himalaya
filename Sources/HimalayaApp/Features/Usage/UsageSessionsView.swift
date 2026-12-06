import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Sessions tab content: live filtered summary line + ConcentricCard virtualized session tree (#4 §4.1–4.3).
/// Consumes precomputed immutable `UsageSessionsViewSnapshot` cached by `(rowDataRevision, workspaceFilter, sessionSort, language)`.
internal struct UsageSessionsTabContentView: View {
    let viewModel: UsageViewModel
    let l10n: L10n
    let isDark: Bool

    @State private var rowLayout: UsageCompactRowLayoutMachine = .unmeasured

    private static let maxInlineSubagents: Int = 6

    var body: some View {
        let hasMetadata = viewModel.hasConversationMetadata
        let viewSnapshot = viewModel.sessionsViewSnapshot(l10n: l10n, maxInlineSubagents: Self.maxInlineSubagents)
        let summary = viewSnapshot.summary
        let rows = viewSnapshot.rows
        let compact = rowLayout != .regular
        let hasWorkspaceFilter = viewModel.workspaceFilterState.isFiltered
        let isBucketFocused = viewModel.focusedBucketID != nil
        let hasActiveFilters = hasWorkspaceFilter || isBucketFocused || viewModel.hasActiveScopeFilters
        let isAllTimeWindow = viewModel.timeWindowSelection == .preset(.all)
        let expandedIDs = viewModel.expandedSessionIDs
        let expandHelp = l10n.usageSessionExpandHelp
        let toggleAction: @MainActor @Sendable (String) -> Void = { id in
            viewModel.toggleSessionExpanded(id)
        }
        let inspectAction: @MainActor @Sendable (String) -> Void = { id in
            viewModel.inspectSession(id)
        }

        VStack(alignment: .leading, spacing: 10) {
            if hasMetadata {
                // §4.1 Live Filtered Summary Line + C6 Honest Whole-Session Attribution Note
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: summaryLineText(summary: summary))
                        .font(.system(size: 11.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(2)

                    if isBucketFocused {
                        HimalayaBadge(
                            l10n.usageSessionsBucketActiveWholeSessionNote,
                            tone: .neutral
                        )
                    }

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 4)
            }

            ConcentricCard {
                if !hasMetadata {
                    // C8 Graceful Degradation: Metadata DB offline — never blank or crash, offer 1-click jump to Requests.
                    HimalayaEmptyStateView(
                        kind: .filtered,
                        title: l10n.usageSessionsMetadataOfflineTitle,
                        message: l10n.usageSessionsMetadataOfflineMessage,
                        actionTitle: l10n.usageSessionsMetadataOfflineInspectRequests,
                        actionSystemImage: "list.bullet.rectangle"
                    ) {
                        viewModel.activeTab = .requests
                    } icon: {
                        UsageModuleMark(size: 20, isSelected: false)
                    }
                } else if rows.isEmpty {
                    if hasActiveFilters {
                        HimalayaEmptyStateView(
                            kind: .filtered,
                            title: isBucketFocused ? l10n.usageSessionsEmptyMatchedTitle : l10n.usageSessionsEmptyFiltered,
                            actionTitle: hasWorkspaceFilter && !isBucketFocused ? l10n.usageResetFilter : l10n.usageClearAllFilters,
                            actionSystemImage: "line.3.horizontal.decrease.circle"
                        ) {
                            if hasWorkspaceFilter && !isBucketFocused {
                                viewModel.clearWorkspaceFilter()
                            } else {
                                viewModel.resetAllFilters()
                            }
                        } icon: {
                            UsageModuleMark(size: 20, isSelected: false)
                        }
                    } else {
                        HimalayaEmptyStateView(
                            kind: .initial,
                            title: isAllTimeWindow ? l10n.usageEmptyInitialTitle : l10n.usageEmptyWindow,
                            message: l10n.usageEmptyInitialMessage,
                            actionTitle: isAllTimeWindow ? l10n.rescan : l10n.usageShowAllRange,
                            actionSystemImage: isAllTimeWindow ? "arrow.clockwise" : "calendar"
                        ) {
                            if isAllTimeWindow {
                                viewModel.manualRescan()
                            } else {
                                viewModel.resetTimeRangeFilter()
                            }
                        } icon: {
                            UsageModuleMark(size: 20, isSelected: false)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        headerRow(isCompact: compact)

                        HimalayaRowDivider()

                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(rows) { @Sendable row in
                                UsageSessionTreeNodeView(
                                    row: row,
                                    isExpanded: expandedIDs.contains(row.rootConversationID),
                                    isCompactWidth: compact,
                                    expandHelpText: expandHelp,
                                    isDark: isDark,
                                    onToggleExpand: toggleAction,
                                    onInspectSession: inspectAction
                                )
                                .equatable()
                            }
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .background(
                        Color.clear
                            .onGeometryChange(for: CGFloat.self) { proxy in
                                proxy.size.width
                            } action: { width in
                                guard width > 0 else { return }
                                let nextLayout = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
                                if rowLayout != nextLayout {
                                    rowLayout = nextLayout
                                }
                            }
                    )
                }
            }
        }
        .onKeyPress(.escape) {
            guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else {
                return .ignored
            }
            return viewModel.handleEscape() ? .handled : .ignored
        }
        .transaction(value: viewModel.rowDataRevision) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }

    private func summaryLineText(summary: UsageSessionsSummarySnapshot) -> String {
        if !summary.hasConversationMetadata {
            return l10n.usageSessionsMetadataUnavailable
        }
        let countText = UsageViewModel.formatExactInteger(Int64(summary.sessionCount))
        if summary.totalSubagentCount == 0 {
            return l10n.usageSessionsSummaryNoSubagents(sessions: countText)
        }
        let subPct = UsageViewModel.formatWholePercent(summary.subagentCostShare)
        let ampText = UsageViewModel.formatAmplification(summary.medianAmplificationRatio)
        return l10n.usageSessionsSummary(
            sessions: countText,
            subagentCostPct: subPct,
            medianAmp: ampText
        )
    }

    private func headerRow(isCompact: Bool) -> some View {
        HStack(spacing: 6) {
            Color.clear
                .frame(width: 20, height: 1)

            Text(l10n.usageTabSessionsTitle)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

            if !isCompact {
                Text(l10n.usageColRequests)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 64, alignment: .trailing)

                Text(l10n.usageColTokens)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 80, alignment: .trailing)
            }

            Text(l10n.usageColCost)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(width: 72, alignment: .trailing)

            if !isCompact {
                Text(l10n.usageColAmplification)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 56, alignment: .trailing)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
    }
}

/// Pure-value root session row + optional expandable inline subagent rows (max 6 inline, 2-level indent cap).
private struct UsageSessionTreeNodeView: View, Equatable {
    let row: UsageSessionRowSnapshot
    let isExpanded: Bool
    let isCompactWidth: Bool
    let expandHelpText: String
    let isDark: Bool
    let onToggleExpand: @MainActor @Sendable (String) -> Void
    let onInspectSession: @MainActor @Sendable (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isRowHovered: Bool = false
    @State private var isChevronHovered: Bool = false
    @State private var isRowKeyboardFocused: Bool = false
    @State private var isChevronKeyboardFocused: Bool = false
    @FocusState private var isRowFocused: Bool
    @FocusState private var isChevronFocused: Bool

    nonisolated init(
        row: UsageSessionRowSnapshot,
        isExpanded: Bool,
        isCompactWidth: Bool,
        expandHelpText: String,
        isDark: Bool,
        onToggleExpand: @escaping @MainActor @Sendable (String) -> Void,
        onInspectSession: @escaping @MainActor @Sendable (String) -> Void
    ) {
        self.row = row
        self.isExpanded = isExpanded
        self.isCompactWidth = isCompactWidth
        self.expandHelpText = expandHelpText
        self.isDark = isDark
        self.onToggleExpand = onToggleExpand
        self.onInspectSession = onInspectSession
    }

    nonisolated static func == (lhs: UsageSessionTreeNodeView, rhs: UsageSessionTreeNodeView) -> Bool {
        lhs.row == rhs.row
            && lhs.isExpanded == rhs.isExpanded
            && lhs.isCompactWidth == rhs.isCompactWidth
            && lhs.expandHelpText == rhs.expandHelpText
            && lhs.isDark == rhs.isDark
    }

    var body: some View {
        let rowShape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            if row.showTopDivider {
                HimalayaRowDivider()
            }

            HStack(spacing: 6) {
                if row.canExpand {
                    Button {
                        HimalayaHaptics.snap()
                        withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
                            onToggleExpand(row.rootConversationID)
                        }
                    } label: {
                        HimalayaIcon("chevron.right", size: 10)
                            .foregroundStyle(
                                isChevronHovered
                                    ? HimalayaColor.textPrimary(isDark)
                                    : HimalayaColor.textSecondary(isDark)
                            )
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isExpanded)
                            .frame(width: 20, height: 20)
                            .background(
                                isChevronHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                            )
                            .overlay(
                                HimalayaFocusRing(
                                    shape: RoundedRectangle(cornerRadius: 5, style: .continuous),
                                    isVisible: isChevronKeyboardFocused
                                )
                            )
                            .frame(width: 20, height: HimalayaHitTarget.minimum)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .focused($isChevronFocused)
                    .help(expandHelpText)
                    .accessibilityLabel(expandHelpText)
                    .onHover { isChevronHovered = $0 }
                    .onChange(of: isChevronFocused) { _, focused in
                        isChevronKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
                    }
                } else {
                    Color.clear
                        .frame(width: 20, height: 1)
                        .accessibilityHidden(true)
                }

                Button {
                    HimalayaHaptics.tap()
                    onInspectSession(row.rootConversationID)
                } label: {
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(verbatim: row.title)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                    .lineLimit(1)
                                    .truncationMode(.tail)

                                if let longContextHelp = row.longContextHelpText {
                                    Circle()
                                        .fill(HimalayaColor.statusRed(isDark))
                                        .frame(width: 6, height: 6)
                                        .help(longContextHelp)
                                        .accessibilityLabel(longContextHelp)
                                }
                            }

                            Text(verbatim: row.subtitle)
                                .font(.system(size: 10.5, weight: .regular))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

                        if isCompactWidth {
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(verbatim: row.costText)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                    .lineLimit(1)

                                Text(verbatim: row.amplificationText)
                                    .font(.system(size: 10, weight: .regular))
                                    .monospacedDigit()
                                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                    .lineLimit(1)
                            }
                            .frame(width: 72, alignment: .trailing)
                        } else {
                            Text(verbatim: row.requestCountText)
                                .font(.system(size: 11.5, weight: .regular))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                .lineLimit(1)
                                .frame(width: 64, alignment: .trailing)

                            Text(verbatim: row.totalTokensText)
                                .font(.system(size: 11.5, weight: .regular))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                .lineLimit(1)
                                .frame(width: 80, alignment: .trailing)

                            Text(verbatim: row.costText)
                                .font(.system(size: 11.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                .lineLimit(1)
                                .frame(width: 72, alignment: .trailing)

                            Text(verbatim: row.amplificationText)
                                .font(.system(size: 11.5, weight: .regular))
                                .monospacedDigit()
                                .foregroundStyle(
                                    row.hasAmplification
                                        ? HimalayaColor.textSecondary(isDark)
                                        : HimalayaColor.textTertiary(isDark)
                                )
                                .lineLimit(1)
                                .frame(width: 56, alignment: .trailing)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 6)
                    .frame(minHeight: 52)
                    .background(isRowHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: rowShape)
                    .overlay(HimalayaFocusRing(shape: rowShape, isVisible: isRowKeyboardFocused))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .focused($isRowFocused)
                .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isRowHovered)
                .accessibilityLabel("\(row.title), \(row.costText)")
                .onHover { isRowHovered = $0 }
                .onChange(of: isRowFocused) { _, focused in
                    isRowKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
                }
            }
            .padding(.horizontal, 4)

            if row.canExpand && isExpanded {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(row.inlineSubagents) { @Sendable sub in
                        UsageSubagentRowView(
                            row: sub,
                            isCompactWidth: isCompactWidth,
                            isDark: isDark
                        )
                        .equatable()
                    }

                    if let moreLabel = row.viewAllSubagentsLabel {
                        UsageViewAllSubagentsButton(
                            title: moreLabel,
                            isDark: isDark
                        ) {
                            onInspectSession(row.rootConversationID)
                        }
                    }
                }
            }
        }
    }
}

/// Shared pure-value subagent row (`minHeight 40`, indent `baseIndent + clampedIndentLevel*12`, `48×3` accent bar)
/// reused in both the Sessions tab inline tree (§4.3) and Session Detail Sheet (§4.4c).
internal struct UsageSubagentRowView: View, Equatable {
    let row: UsageSubagentRowSnapshot
    let isCompactWidth: Bool
    let isDark: Bool
    let showTopDivider: Bool
    let baseIndent: CGFloat

    @Environment(\.himalayaTheme) private var theme

    nonisolated init(
        row: UsageSubagentRowSnapshot,
        isCompactWidth: Bool,
        isDark: Bool,
        showTopDivider: Bool = true,
        baseIndent: CGFloat = 20
    ) {
        self.row = row
        self.isCompactWidth = isCompactWidth
        self.isDark = isDark
        self.showTopDivider = showTopDivider
        self.baseIndent = baseIndent
    }

    nonisolated static func == (lhs: UsageSubagentRowView, rhs: UsageSubagentRowView) -> Bool {
        lhs.row == rhs.row
            && lhs.isCompactWidth == rhs.isCompactWidth
            && lhs.isDark == rhs.isDark
            && lhs.showTopDivider == rhs.showTopDivider
            && lhs.baseIndent == rhs.baseIndent
    }

    var body: some View {
        let indent = baseIndent + CGFloat(row.clampedIndentLevel * 12)

        VStack(alignment: .leading, spacing: 0) {
            if showTopDivider {
                HimalayaRowDivider()
                    .padding(.leading, indent + 4)
            }

            HStack(spacing: 6) {
                Text(verbatim: row.agentName)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, indent)
                    .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

                if !isCompactWidth {
                    Text(verbatim: row.requestCountText)
                        .font(.system(size: 11.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                        .frame(width: 64, alignment: .trailing)

                    Text(verbatim: row.totalTokensText)
                        .font(.system(size: 11.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                        .frame(width: 80, alignment: .trailing)
                }

                Text(verbatim: row.costText)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .frame(width: 72, alignment: .trailing)

                ZStack(alignment: .leading) {
                    Capsule(style: .circular)
                        .fill(HimalayaColor.segmentedTrack(isDark))
                        .frame(width: 48, height: 3)

                    if row.costShareFraction > 0 {
                        Capsule(style: .circular)
                            .fill(theme.accent)
                            .frame(width: max(2, round(48 * row.costShareFraction)), height: 3)
                    }
                }
                .frame(width: 56, alignment: .trailing)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 40)
        }
    }
}

private struct UsageViewAllSubagentsButton: View {
    let title: String
    let isDark: Bool
    let action: @MainActor () -> Void

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false
    @State private var isKeyboardFocused: Bool = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            HimalayaRowDivider()
                .padding(.leading, 24)

            Button {
                HimalayaHaptics.tap()
                action()
            } label: {
                HStack(spacing: 4) {
                    Text(verbatim: title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(isHovered ? theme.accent : HimalayaColor.textSecondary(isDark))
                    Spacer(minLength: 0)
                }
                .padding(.leading, 28)
                .padding(.trailing, 8)
                .frame(minHeight: 36)
                .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .focused($isFocused)
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
            .onHover { isHovered = $0 }
            .onChange(of: isFocused) { _, focused in
                isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            }
        }
    }
}
