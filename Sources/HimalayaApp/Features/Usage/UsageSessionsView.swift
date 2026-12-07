import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Sessions tab content: live filtered summary line + ConcentricCard virtualized session tree.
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
        let rows = viewSnapshot.rows
        let compact = rowLayout != .regular
        let hasWorkspaceFilter = viewModel.workspaceFilterState.isFiltered
        let isBucketFocused = viewModel.focusedBucketID != nil
        let hasActiveFilters = hasWorkspaceFilter || isBucketFocused || viewModel.hasActiveScopeFilters
        let isAllTimeWindow = viewModel.timeWindowSelection == .preset(.all)
        let expandedIDs = viewModel.expandedSessionIDs
        let expandHelp = l10n.usageSessionExpandHelp
        let toggleAction: @MainActor @Sendable (String) -> Void = { viewModel.toggleSessionExpanded($0) }
        let inspectAction: @MainActor @Sendable (String) -> Void = { viewModel.inspectSession($0) }

        VStack(alignment: .leading, spacing: 10) {
            if hasMetadata {
                // Live Filtered Summary Line + C6 Honest Whole-Session Attribution Note
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: summaryLineText(summary: viewSnapshot.summary))
                        .font(.system(size: 11.5)).monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(2)
                    if isBucketFocused {
                        HimalayaBadge(l10n.usageSessionsBucketActiveWholeSessionNote, tone: .neutral)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 4)
            }

            ConcentricCard {
                if !hasMetadata {
                    // C8 Graceful Degradation: Metadata DB offline — offer 1-click jump to Requests.
                    HimalayaEmptyStateView(
                        kind: .filtered, title: l10n.usageSessionsMetadataOfflineTitle,
                        message: l10n.usageSessionsMetadataOfflineMessage,
                        actionTitle: l10n.usageSessionsMetadataOfflineInspectRequests,
                        actionSystemImage: "list.bullet.rectangle"
                    ) { viewModel.activeTab = .requests } icon: { UsageModuleMark(size: 20, isSelected: false) }
                } else if rows.isEmpty {
                    emptyRowsView(hasActiveFilters: hasActiveFilters, hasWorkspaceFilter: hasWorkspaceFilter, isBucketFocused: isBucketFocused, isAllTimeWindow: isAllTimeWindow)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        headerRow(isCompact: compact)
                        HimalayaRowDivider()
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(rows) { @Sendable row in
                                UsageSessionTreeNodeView(
                                    row: row, isExpanded: expandedIDs.contains(row.rootConversationID),
                                    isCompactWidth: compact, expandHelpText: expandHelp, isDark: isDark,
                                    onToggleExpand: toggleAction, onInspectSession: inspectAction
                                )
                                .equatable()
                            }
                        }
                    }
                    .padding(4)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .usageObserveWidth { width in
                        let nextLayout = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
                        if rowLayout != nextLayout { rowLayout = nextLayout }
                    }
                }
            }
        }
        .onKeyPress(.escape) {
            guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else { return .ignored }
            return viewModel.handleEscape() ? .handled : .ignored
        }
        .transaction(value: viewModel.rowDataRevision) { $0.animation = nil; $0.disablesAnimations = true }
    }

    @ViewBuilder
    private func emptyRowsView(hasActiveFilters: Bool, hasWorkspaceFilter: Bool, isBucketFocused: Bool, isAllTimeWindow: Bool) -> some View {
        if hasActiveFilters {
            let wsOnly = hasWorkspaceFilter && !isBucketFocused
            HimalayaEmptyStateView(
                kind: .filtered,
                title: isBucketFocused ? l10n.usageSessionsEmptyMatchedTitle : l10n.usageSessionsEmptyFiltered,
                actionTitle: wsOnly ? l10n.usageResetFilter : l10n.usageClearAllFilters,
                actionSystemImage: "line.3.horizontal.decrease.circle"
            ) {
                if wsOnly { viewModel.clearWorkspaceFilter() } else { viewModel.resetAllFilters() }
            } icon: { UsageModuleMark(size: 20, isSelected: false) }
        } else {
            HimalayaEmptyStateView(
                kind: .initial,
                title: isAllTimeWindow ? l10n.usageEmptyInitialTitle : l10n.usageEmptyWindow,
                message: l10n.usageEmptyInitialMessage,
                actionTitle: isAllTimeWindow ? l10n.rescan : l10n.usageShowAllRange,
                actionSystemImage: isAllTimeWindow ? "arrow.clockwise" : "calendar"
            ) {
                if isAllTimeWindow { viewModel.manualRescan() } else { viewModel.resetTimeRangeFilter() }
            } icon: { UsageModuleMark(size: 20, isSelected: false) }
        }
    }

    private func summaryLineText(summary: UsageSessionsSummarySnapshot) -> String {
        guard summary.hasConversationMetadata else { return l10n.usageSessionsMetadataUnavailable }
        let countText = UsageViewModel.formatExactInteger(Int64(summary.sessionCount))
        guard summary.totalSubagentCount > 0 else { return l10n.usageSessionsSummaryNoSubagents(sessions: countText) }
        return l10n.usageSessionsSummary(
            sessions: countText,
            subagentCostPct: UsageViewModel.formatWholePercent(summary.subagentCostShare),
            medianAmp: UsageViewModel.formatAmplification(summary.medianAmplificationRatio)
        )
    }

    private func headerRow(isCompact: Bool) -> some View {
        let color = HimalayaColor.textTertiary(isDark)
        return HStack(spacing: 6) {
            Color.clear.frame(width: 20, height: 1)
            colLabel(l10n.usageTabSessionsTitle, color).frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)
            if !isCompact {
                colLabel(l10n.usageColRequests, color).frame(width: 64, alignment: .trailing)
                colLabel(l10n.usageColTokens, color).frame(width: 80, alignment: .trailing)
            }
            colLabel(l10n.usageColCost, color).frame(width: 72, alignment: .trailing)
            if !isCompact { colLabel(l10n.usageColAmplification, color).frame(width: 56, alignment: .trailing) }
        }
        .padding(.horizontal, 4).padding(.vertical, 6)
    }

    private func colLabel(_ text: String, _ color: Color) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(color).lineLimit(1)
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

    nonisolated init(
        row: UsageSessionRowSnapshot, isExpanded: Bool, isCompactWidth: Bool, expandHelpText: String, isDark: Bool,
        onToggleExpand: @escaping @MainActor @Sendable (String) -> Void,
        onInspectSession: @escaping @MainActor @Sendable (String) -> Void
    ) {
        self.row = row; self.isExpanded = isExpanded; self.isCompactWidth = isCompactWidth
        self.expandHelpText = expandHelpText; self.isDark = isDark
        self.onToggleExpand = onToggleExpand; self.onInspectSession = onInspectSession
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.isExpanded == rhs.isExpanded && lhs.isCompactWidth == rhs.isCompactWidth
            && lhs.expandHelpText == rhs.expandHelpText && lhs.isDark == rhs.isDark
    }

    var body: some View {
        let dark = isDark, expanded = isExpanded, compact = isCompactWidth
        let rootID = row.rootConversationID, rowData = row
        let toggle = onToggleExpand, inspect = onInspectSession, motionReduced = reduceMotion

        VStack(alignment: .leading, spacing: 0) {
            if row.showTopDivider { HimalayaRowDivider() }
            HStack(spacing: 6) {
                if row.canExpand {
                    UsageAtelierInteractiveButton(
                        shape: RoundedRectangle(cornerRadius: 5, style: .continuous),
                        visualHeight: 20, minHitHeight: HimalayaHitTarget.minimum, haptic: .snap,
                        background: { $0 ? HimalayaColor.hoverNeutral(dark) : .clear },
                        action: { withAnimation(HimalayaMotion.standard(reduceMotion: motionReduced)) { toggle(rootID) } }
                    ) { hovered in
                        HimalayaIcon("chevron.right", size: 10)
                            .foregroundStyle(hovered ? HimalayaColor.textPrimary(dark) : HimalayaColor.textSecondary(dark))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .animation(HimalayaMotion.fast(reduceMotion: motionReduced), value: expanded)
                            .frame(width: 20)
                    }
                    .help(expandHelpText).accessibilityLabel(expandHelpText)
                } else {
                    Color.clear.frame(width: 20, height: 1).accessibilityHidden(true)
                }

                UsageAtelierInteractiveButton(
                    shape: RoundedRectangle(cornerRadius: 6, style: .continuous),
                    horizontalPadding: 4, verticalPadding: 6, fillWidth: true, haptic: .tap,
                    background: { $0 ? HimalayaColor.hoverNeutral(dark) : .clear },
                    action: { inspect(rootID) }
                ) { _ in
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(verbatim: rowData.title).font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(HimalayaColor.textPrimary(dark)).lineLimit(1).truncationMode(.tail)
                                if let help = rowData.longContextHelpText {
                                    Circle().fill(HimalayaColor.statusRed(dark)).frame(width: 6, height: 6).help(help).accessibilityLabel(help)
                                }
                            }
                            Text(verbatim: rowData.subtitle).font(.system(size: 10.5))
                                .foregroundStyle(HimalayaColor.textTertiary(dark)).lineLimit(1).truncationMode(.tail)
                        }
                        .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

                        if compact {
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(verbatim: rowData.costText).font(.system(size: 11.5, weight: .semibold)).monospacedDigit()
                                    .foregroundStyle(HimalayaColor.textPrimary(dark)).lineLimit(1)
                                Text(verbatim: rowData.amplificationText).font(.system(size: 10)).monospacedDigit()
                                    .foregroundStyle(HimalayaColor.textTertiary(dark)).lineLimit(1)
                            }
                            .frame(width: 72, alignment: .trailing)
                        } else {
                            metricCell(rowData.requestCountText, width: 64, color: HimalayaColor.textSecondary(dark))
                            metricCell(rowData.totalTokensText, width: 80, color: HimalayaColor.textSecondary(dark))
                            metricCell(rowData.costText, width: 72, weight: .semibold, color: HimalayaColor.textPrimary(dark))
                            metricCell(rowData.amplificationText, width: 56, color: rowData.hasAmplification ? HimalayaColor.textSecondary(dark) : HimalayaColor.textTertiary(dark))
                        }
                    }
                    .frame(minHeight: 40)
                }
                .accessibilityLabel("\(row.title), \(row.costText)")
            }
            .padding(.horizontal, 4)

            if row.canExpand && isExpanded {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(row.inlineSubagents) { @Sendable sub in
                        UsageSubagentRowView(row: sub, isCompactWidth: compact, isDark: dark).equatable()
                    }
                    if let moreLabel = row.viewAllSubagentsLabel {
                        UsageViewAllSubagentsButton(title: moreLabel, isDark: dark) { inspect(rootID) }
                    }
                }
            }
        }
    }

    private func metricCell(_ text: String, width: CGFloat, weight: Font.Weight = .regular, color: Color) -> some View {
        Text(verbatim: text).font(.system(size: 11.5, weight: weight)).monospacedDigit()
            .foregroundStyle(color).lineLimit(1).frame(width: width, alignment: .trailing)
    }
}

/// Shared pure-value subagent row (`minHeight 40`, indent `baseIndent + clampedIndentLevel*12`, `48×3` accent bar).
internal struct UsageSubagentRowView: View, Equatable {
    let row: UsageSubagentRowSnapshot; let isCompactWidth, isDark, showTopDivider: Bool; let baseIndent: CGFloat
    @Environment(\.himalayaTheme) private var theme

    nonisolated init(row: UsageSubagentRowSnapshot, isCompactWidth: Bool, isDark: Bool, showTopDivider: Bool = true, baseIndent: CGFloat = 20) {
        self.row = row; self.isCompactWidth = isCompactWidth; self.isDark = isDark; self.showTopDivider = showTopDivider; self.baseIndent = baseIndent
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.isCompactWidth == rhs.isCompactWidth && lhs.isDark == rhs.isDark && lhs.showTopDivider == rhs.showTopDivider && lhs.baseIndent == rhs.baseIndent
    }

    var body: some View {
        let indent = baseIndent + CGFloat(row.clampedIndentLevel * 12)
        VStack(alignment: .leading, spacing: 0) {
            if showTopDivider { HimalayaRowDivider().padding(.leading, indent + 4) }
            HStack(spacing: 6) {
                Text(verbatim: row.agentName).font(.system(size: 12)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1).truncationMode(.tail).padding(.leading, indent).frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)
                if !isCompactWidth {
                    Text(verbatim: row.requestCountText).font(.system(size: 11.5)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1).frame(width: 64, alignment: .trailing)
                    Text(verbatim: row.totalTokensText).font(.system(size: 11.5)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1).frame(width: 80, alignment: .trailing)
                }
                Text(verbatim: row.costText).font(.system(size: 11.5, weight: .medium)).monospacedDigit().foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1).frame(width: 72, alignment: .trailing)
                ZStack(alignment: .leading) {
                    Capsule(style: .circular).fill(HimalayaColor.segmentedTrack(isDark)).frame(width: 48, height: 3)
                    if row.costShareFraction > 0 { Capsule(style: .circular).fill(theme.accent).frame(width: max(2, round(48 * row.costShareFraction)), height: 3) }
                }
                .frame(width: 56, alignment: .trailing)
            }
            .padding(.horizontal, 8).frame(minHeight: 40)
        }
    }
}

private struct UsageViewAllSubagentsButton: View {
    let title: String; let isDark: Bool; let action: @MainActor @Sendable () -> Void
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let accent = theme.accent, dark = isDark, labelText = title
        VStack(alignment: .leading, spacing: 0) {
            HimalayaRowDivider().padding(.leading, 24)
            UsageAtelierInteractiveButton(
                shape: RoundedRectangle(cornerRadius: 6, style: .continuous), minHitHeight: 36, fillWidth: true, haptic: .tap,
                background: { $0 ? HimalayaColor.hoverNeutral(dark) : .clear }, action: action
            ) { hovered in
                HStack(spacing: 4) {
                    Text(verbatim: labelText).font(.system(size: 11.5, weight: .medium)).foregroundStyle(hovered ? accent : HimalayaColor.textSecondary(dark))
                    Spacer(minLength: 0)
                }
                .padding(.leading, 28).padding(.trailing, 8)
            }
        }
    }
}
