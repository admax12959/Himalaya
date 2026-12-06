import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Shared Sticky 44pt In-Page Push Breadcrumb Bar

internal struct UsageDetailBreadcrumbBar<TrailingActions: View>: View {
    let returnTab: UsageViewTab
    let title: String
    let showBottomSeparator: Bool
    let l10n: L10n
    let onPop: @MainActor () -> Void
    private let trailingActions: TrailingActions

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    @State private var isBackHovered = false
    @State private var isBackKeyboardFocused = false
    @FocusState private var isBackFocused: Bool

    init(
        returnTab: UsageViewTab,
        title: String,
        showBottomSeparator: Bool,
        l10n: L10n,
        onPop: @escaping @MainActor () -> Void,
        @ViewBuilder trailingActions: () -> TrailingActions
    ) {
        self.returnTab = returnTab
        self.title = title
        self.showBottomSeparator = showBottomSeparator
        self.l10n = l10n
        self.onPop = onPop
        self.trailingActions = trailingActions()
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let hairlineHeight = 1.0 / max(1.0, displayScale)
        let backLabel = l10n.usageDetailBackButtonLabel(returnTab)
        let backShape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)

        HStack(spacing: 8) {
            Button {
                HimalayaHaptics.snap()
                onPop()
            } label: {
                HStack(spacing: 5) {
                    HimalayaIcon("chevron.left", size: 11)
                        .foregroundStyle(
                            isBackHovered
                                ? HimalayaColor.textPrimary(isDark)
                                : HimalayaColor.textSecondary(isDark)
                        )
                    Text(verbatim: backLabel)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(
                    isBackHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                    in: backShape
                )
                .overlay(HimalayaFocusRing(shape: backShape, isVisible: isBackKeyboardFocused))
                .frame(minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .focused($isBackFocused)
            .keyboardShortcut("[", modifiers: .command)
            .help(l10n.usageBreadcrumbBackHelp)
            .accessibilityLabel(backLabel)
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isBackHovered)
            .onHover { isBackHovered = $0 }
            .onChange(of: isBackFocused) { _, focused in
                isBackKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            }

            Text(verbatim: "/")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .accessibilityHidden(true)

            Text(verbatim: title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)

            Spacer(minLength: 8)

            trailingActions
        }
        .padding(.horizontal, HimalayaPageMetrics.horizontalPadding)
        .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44, alignment: .leading)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast))
                .frame(height: hairlineHeight)
                .opacity(showBottomSeparator ? 1.0 : 0.65)
                .allowsHitTesting(false)
        }
    }
}

// MARK: - Full-Width In-Page Session Detail View (Zero Modal Popup, 5 ConcentricCard Sections)

internal struct UsageSessionDetailPageView: View {
    let viewModel: UsageViewModel?
    let snapshot: UsageSessionDetailViewSnapshot
    let returnTab: UsageViewTab
    let expandedStepID: String?
    let l10n: L10n
    let onPop: @MainActor () -> Void
    let onSelectActor: @MainActor @Sendable (String?) -> Void
    let onSelectTopStepSort: @MainActor (UsageSessionTopStepSort) -> Void
    let onToggleExpandStep: @MainActor @Sendable (String) -> Void
    let onCopySessionID: @MainActor (String) -> Void
    let onCopySummary: @MainActor () -> Void
    let onCopyStepSummary: @MainActor (UsageSessionStepPoint) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showScrollSeparator = false
    @State private var rowLayout: UsageCompactRowLayoutMachine = .unmeasured
    @State private var kpiLayout: UsageCostAnatomyLegendLayoutMachine = .unmeasured

    init(
        viewModel: UsageViewModel? = nil,
        snapshot: UsageSessionDetailViewSnapshot,
        returnTab: UsageViewTab,
        expandedStepID: String?,
        l10n: L10n,
        onPop: @escaping @MainActor () -> Void,
        onSelectActor: @escaping @MainActor @Sendable (String?) -> Void,
        onSelectTopStepSort: @escaping @MainActor (UsageSessionTopStepSort) -> Void,
        onToggleExpandStep: @escaping @MainActor @Sendable (String) -> Void,
        onCopySessionID: @escaping @MainActor (String) -> Void,
        onCopySummary: @escaping @MainActor () -> Void,
        onCopyStepSummary: @escaping @MainActor (UsageSessionStepPoint) -> Void
    ) {
        self.viewModel = viewModel
        self.snapshot = snapshot
        self.returnTab = returnTab
        self.expandedStepID = expandedStepID
        self.l10n = l10n
        self.onPop = onPop
        self.onSelectActor = onSelectActor
        self.onSelectTopStepSort = onSelectTopStepSort
        self.onToggleExpandStep = onToggleExpandStep
        self.onCopySessionID = onCopySessionID
        self.onCopySummary = onCopySummary
        self.onCopyStepSummary = onCopyStepSummary
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let isCompact = rowLayout.isCompact
        let separatorBinding = $showScrollSeparator
        let isSessionIDConfirmed = viewModel?.isCopyConfirmed(.copySessionID) ?? false
        let isSummaryConfirmed = viewModel?.isCopyConfirmed(.copySessionSummary) ?? false

        VStack(alignment: .leading, spacing: 0) {
            UsageDetailBreadcrumbBar(
                returnTab: returnTab,
                title: snapshot.title,
                showBottomSeparator: showScrollSeparator,
                l10n: l10n,
                onPop: onPop
            ) {
                HStack(spacing: 8) {
                    if isCompact {
                        HimalayaIconButton(
                            systemImage: "doc.on.doc",
                            helpText: l10n.usageSessionSheetCopyID,
                            isConfirmed: isSessionIDConfirmed
                        ) {
                            handleCopySessionID()
                        }
                        HimalayaIconButton(
                            systemImage: "text.alignleft",
                            helpText: l10n.usageSessionSheetCopySummary,
                            isConfirmed: isSummaryConfirmed
                        ) {
                            handleCopySummary()
                        }
                    } else {
                        HimalayaSecondaryButton(
                            l10n.usageSessionSheetCopyID,
                            systemImage: "doc.on.doc",
                            isConfirmed: isSessionIDConfirmed
                        ) {
                            handleCopySessionID()
                        }
                        HimalayaSecondaryButton(
                            l10n.usageSessionSheetCopySummary,
                            systemImage: "text.alignleft",
                            isConfirmed: isSummaryConfirmed
                        ) {
                            handleCopySummary()
                        }
                    }
                }
            }

            HimalayaScrollView(
                .vertical,
                indicators: .overlay,
                onScrollOffsetChange: { @MainActor @Sendable offset in
                    let shouldShow = offset <= HimalayaPageMetrics.scrollSeparatorThreshold
                    if separatorBinding.wrappedValue != shouldShow {
                        separatorBinding.wrappedValue = shouldShow
                    }
                }
            ) {
                VStack(alignment: .leading, spacing: 24) {
                    // Card 1: 6-KPI Summary Grid + Metadata Line
                    kpiSummaryCard(isDark: isDark)

                    // Card 2: Cost Anatomy (12pt bar + USD/tokens/% legend) & Model x Effort Breakdown
                    costAnatomyAndModelsCard(isCompact: isCompact, isDark: isDark)

                    // Card 3: 220pt Interactive Context Growth Chart + Actor Filter Chips
                    contextGrowthCard(isDark: isDark)

                    // Card 4: Full Subagent / Swarm Breakdown Table (bi-directional actor filter)
                    if !snapshot.subagentRows.isEmpty {
                        subagentsBreakdownCard(isCompact: isCompact, isDark: isDark)
                    }

                    // Card 5: Top 12 High-Cost Steps (single-row inline expand, zero nested popups)
                    topStepsCard(isCompact: isCompact, isDark: isDark)
                }
                .padding(.horizontal, HimalayaPageMetrics.horizontalPadding)
                .padding(.top, 16)
                .padding(.bottom, HimalayaPageMetrics.bottomPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            Color.clear
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    guard width > 0 else { return }
                    let next = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
                    if rowLayout != next {
                        rowLayout = next
                    }
                    let nextKPI = UsageCostAnatomyLegendLayoutMachine.next(from: kpiLayout, width: Double(width))
                    if kpiLayout != nextKPI {
                        kpiLayout = nextKPI
                    }
                }
        )
        .onKeyPress(.escape) {
            guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else {
                return .ignored
            }
            onPop()
            return .handled
        }
    }

    private func handleCopySessionID() {
        onCopySessionID(snapshot.rootConversationID)
        viewModel?.triggerCopyConfirmation(.copySessionID)
    }

    private func handleCopySummary() {
        onCopySummary()
        viewModel?.triggerCopyConfirmation(.copySessionSummary)
    }

    // MARK: - Card 1: 6-KPI Summary Grid (6×1 Wide, 3×2 Medium/640pt, Zero 5+1 Orphan)

    private func kpiSummaryCard(isDark: Bool) -> some View {
        let columnCount = kpiLayout.isFourColumns ? 6 : 3
        let gridSpacing: CGFloat = kpiLayout.isFourColumns ? 8 : 10
        let columns = Array(
            repeating: GridItem(.flexible(minimum: 90), spacing: gridSpacing, alignment: .top),
            count: columnCount
        )
        let items = snapshot.kpiItems

        return ConcentricCard {
            VStack(alignment: .leading, spacing: 12) {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                    ForEach(items) { @Sendable item in
                        UsageSessionKPITileView(item: item, isDark: isDark)
                    }
                }

                HimalayaRowDivider()

                Text(verbatim: snapshot.metadataLine)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
        }
    }

    // MARK: - Card 2: Cost Anatomy & Model x Effort Breakdown

    private func costAnatomyAndModelsCard(isCompact: Bool, isDark: Bool) -> some View {
        let slices = snapshot.modelSlices
        let hasPriced = snapshot.hasPricedData
        let accent = theme.accent

        return VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(l10n.usageSessionDetailCardCostAndModels)

            ConcentricCard {
                VStack(alignment: .leading, spacing: 0) {
                    UsageCostAnatomyBlockView(
                        anatomy: snapshot.costAnatomy,
                        barHeight: 12,
                        showInlineTokens: true,
                        title: nil,
                        l10n: l10n,
                        isDark: isDark
                    )

                    if !snapshot.anatomyFooterParts.isEmpty {
                        Text(verbatim: snapshot.anatomyFooterParts.joined(separator: " · "))
                            .font(.system(size: 11, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(2)
                            .padding(.top, 10)
                    }

                    if !slices.isEmpty {
                        Spacer().frame(height: 16)
                        HimalayaRowDivider()
                        Spacer().frame(height: 12)

                        Text(l10n.usageSessionDetailModelsSubheader)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .padding(.bottom, 6)

                        modelSliceHeaderRow(isCompact: isCompact, isDark: isDark)
                        HimalayaRowDivider()

                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(slices) { @Sendable slice in
                                UsageSessionModelSliceRowView(
                                    slice: slice,
                                    hasPricedData: hasPriced,
                                    isCompact: isCompact,
                                    accent: accent,
                                    isDark: isDark
                                )
                                .equatable()
                            }
                        }
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
            }
        }
    }

    private func modelSliceHeaderRow(isCompact: Bool, isDark: Bool) -> some View {
        HStack(spacing: 8) {
            Text(l10n.usageColModel)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

            Text(l10n.usageSessionDetailColEffort)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(width: 86, alignment: .leading)

            Text(l10n.usageColRequests)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(width: 44, alignment: .trailing)

            if !isCompact {
                Text(l10n.usageColTokens)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 68, alignment: .trailing)
            }

            Text(l10n.usageColCost)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(width: 64, alignment: .trailing)

            Text(l10n.usageColShare)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .frame(width: 66, alignment: .trailing)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
    }

    // MARK: - Card 3: 220pt Interactive Context Growth Chart + Actor Chips

    private func contextGrowthCard(isDark: Bool) -> some View {
        let chips = snapshot.actorChips
        let selectActor = onSelectActor
        let accent = theme.accent

        return VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(l10n.usageSessionSheetContextGrowthTitle)

            ConcentricCard {
                VStack(alignment: .leading, spacing: 12) {
                    if chips.count > 2 {
                        HimalayaScrollView(.horizontal, indicators: .hidden) {
                            HStack(spacing: 6) {
                                ForEach(chips) { @Sendable chip in
                                    UsageSessionActorFilterChip(
                                        chip: chip,
                                        accent: accent,
                                        isDark: isDark,
                                        onSelect: selectActor
                                    )
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .frame(height: 36)
                    }

                    UsageSessionContextGrowthChartView(
                        steps: snapshot.contextSteps,
                        selectedActorID: snapshot.selectedActorID,
                        maxPromptTokens: snapshot.maxPromptTokens,
                        yMaxTokens: snapshot.yMaxTokens,
                        show200KLine: snapshot.show200KLine,
                        longContextRequestCount: snapshot.longContextRequestCount,
                        firstLongContextStepIndex: snapshot.firstLongContextStepIndex,
                        hasPricedData: snapshot.hasPricedData,
                        l10n: l10n,
                        isDark: isDark,
                        accent: theme.accent,
                        onCopyStepSummary: onCopyStepSummary
                    )
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - Card 4: Full Subagent / Swarm Breakdown Table

    private func subagentsBreakdownCard(isCompact: Bool, isDark: Bool) -> some View {
        let rows = snapshot.subagentRows
        let filterHelp = l10n.usageSessionDetailSubagentFilterHelp
        let selectActor = onSelectActor
        let accent = theme.accent

        return VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(l10n.usageSessionDetailSubagentsCardTitle(rows.count))

            ConcentricCard {
                VStack(alignment: .leading, spacing: 0) {
                    if !isCompact {
                        HStack(spacing: 6) {
                            Text(l10n.usageSessionSheetSubagentCost)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                                .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

                            Text(l10n.usageColRequests)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                                .frame(width: 56, alignment: .trailing)

                            Text(l10n.usageSessionDetailColPeakCtx)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                                .frame(width: 68, alignment: .trailing)

                            Text(l10n.usageColCost)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                                .frame(width: 72, alignment: .trailing)

                            Text(l10n.usageColShare)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                                .frame(width: 68, alignment: .trailing)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)

                        HimalayaRowDivider()
                    }

                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { @Sendable row in
                            UsageSessionDetailSubagentRowView(
                                row: row,
                                isCompact: isCompact,
                                filterHelp: filterHelp,
                                accent: accent,
                                isDark: isDark,
                                onToggleActor: selectActor
                            )
                            .equatable()
                        }
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - Card 5: Top 12 High-Cost Steps (Single-Row Inline Expansion, Zero Popups)

    private func topStepsCard(isCompact: Bool, isDark: Bool) -> some View {
        let steps = snapshot.topSteps
        let toggleExpand = onToggleExpandStep
        let expandHelp = l10n.usageSessionDetailExpandStepHelp
        let currentExpandedID = expandedStepID
        let isStepCopyConfirmed = viewModel?.isCopyConfirmed(.copyStepSummary) ?? false
        let copyStepCallback = onCopyStepSummary
        let copyViewModel = viewModel
        let copyStepAction: @MainActor @Sendable (UsageSessionStepPoint) -> Void = { step in
            copyStepCallback(step)
            copyViewModel?.triggerCopyConfirmation(.copyStepSummary)
        }

        return VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(l10n.usageSessionDetailTopStepsCardTitle)

            ConcentricCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        UsageTopStepsSortSegmentedBar(
                            selectedSort: snapshot.topStepsSort,
                            costLabel: l10n.usageSessionDetailTopStepsSortCost,
                            promptLabel: l10n.usageSessionDetailTopStepsSortPrompt,
                            isDark: isDark,
                            onSelect: onSelectTopStepSort
                        )

                        if let actorLabel = snapshot.selectedActorLabel {
                            UsageActiveActorFilterChip(
                                actorLabel: actorLabel,
                                clearHelp: l10n.usageSessionDetailClearActorFilter,
                                isDark: isDark,
                                onClear: { onSelectActor(nil) }
                            )
                        }

                        Spacer(minLength: 0)
                    }

                    if steps.isEmpty {
                        HimalayaEmptyStateView(
                            kind: .filtered,
                            title: l10n.usageSessionDetailEmptyTopSteps
                        ) {
                            UsageModuleMark(size: 20, isSelected: false)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(steps) { @Sendable row in
                                UsageSessionTopStepRowView(
                                    row: row,
                                    isExpanded: currentExpandedID == row.id,
                                    isCopyConfirmed: (currentExpandedID == row.id) && isStepCopyConfirmed,
                                    isCompact: isCompact,
                                    expandHelp: expandHelp,
                                    l10n: l10n,
                                    isDark: isDark,
                                    onToggleExpand: toggleExpand,
                                    onCopyStepSummary: copyStepAction
                                )
                            }
                        }
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
            }
        }
    }
}

// MARK: - Card 1 KPI Tile

private struct UsageSessionKPITileView: View {
    let item: UsageSessionDetailKPISnapshot
    let isDark: Bool

    nonisolated init(item: UsageSessionDetailKPISnapshot, isDark: Bool) {
        self.item = item
        self.isDark = isDark
    }

    var body: some View {
        let subtitleColor: Color = switch item.subtitleTone {
        case .positive: HimalayaColor.statusGreen(isDark)
        case .negative: HimalayaColor.statusRed(isDark)
        case .neutral, .unavailable: HimalayaColor.textTertiary(isDark)
        }
        let tileShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)

        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: item.label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(1)

            Text(verbatim: item.value)
                .font(.system(size: 16, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(
                    item.value == "—"
                        ? HimalayaColor.textTertiary(isDark)
                        : HimalayaColor.textPrimary(isDark)
                )
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .textSelection(.enabled)

            if let subtitle = item.subtitle, !subtitle.isEmpty {
                Text(verbatim: subtitle)
                    .font(.system(size: 10.5, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(subtitleColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 62, alignment: .topLeading)
        .background(HimalayaColor.inputSurface(isDark), in: tileShape)
    }
}

// MARK: - Card 2 Model x Effort Row

private struct UsageSessionModelSliceRowView: View, Equatable {
    let slice: UsageSessionModelSliceRowSnapshot
    let hasPricedData: Bool
    let isCompact: Bool
    let accent: Color
    let isDark: Bool

    nonisolated init(
        slice: UsageSessionModelSliceRowSnapshot,
        hasPricedData: Bool,
        isCompact: Bool,
        accent: Color,
        isDark: Bool
    ) {
        self.slice = slice
        self.hasPricedData = hasPricedData
        self.isCompact = isCompact
        self.accent = accent
        self.isDark = isDark
    }

    nonisolated static func == (lhs: UsageSessionModelSliceRowView, rhs: UsageSessionModelSliceRowView) -> Bool {
        lhs.slice == rhs.slice
            && lhs.hasPricedData == rhs.hasPricedData
            && lhs.isCompact == rhs.isCompact
            && lhs.isDark == rhs.isDark
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if slice.showTopDivider {
                HimalayaRowDivider()
            }

            HStack(spacing: 8) {
                Text(verbatim: slice.displayName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

                Text(verbatim: slice.effortLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(
                        slice.isStandardEffort
                            ? HimalayaColor.textTertiary(isDark)
                            : HimalayaColor.textSecondary(isDark)
                    )
                    .lineLimit(1)
                    .frame(width: 86, alignment: .leading)

                Text(verbatim: slice.requestCountText)
                    .font(.system(size: 11.5, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .frame(width: 44, alignment: .trailing)

                if !isCompact {
                    Text(verbatim: slice.totalTokensText)
                        .font(.system(size: 11.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                        .frame(width: 68, alignment: .trailing)
                }

                Text(verbatim: slice.costText)
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .frame(width: 64, alignment: .trailing)

                VStack(alignment: .trailing, spacing: 3) {
                    Text(verbatim: slice.sharePctText)
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)

                    ZStack(alignment: .leading) {
                        Capsule(style: .circular)
                            .fill(HimalayaColor.segmentedTrack(isDark))
                            .frame(width: 60, height: 3)

                        if hasPricedData && slice.clampedShare > 0 {
                            Capsule(style: .circular)
                                .fill(accent)
                                .frame(width: max(2, round(60 * slice.clampedShare)), height: 3)
                        }
                    }
                }
                .frame(width: 66, alignment: .trailing)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 7)
            .frame(minHeight: 38)
        }
    }
}

// MARK: - Card 3 Actor Filter Chip & 220pt Context Growth Chart (Zero GeometryReader / Zero Canvas)

private struct UsageSessionActorFilterChip: View {
    let chip: UsageSessionActorChipSnapshot
    let accent: Color
    let isDark: Bool
    let onSelect: @MainActor @Sendable (String?) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        chip: UsageSessionActorChipSnapshot,
        accent: Color,
        isDark: Bool,
        onSelect: @escaping @MainActor @Sendable (String?) -> Void
    ) {
        self.chip = chip
        self.accent = accent
        self.isDark = isDark
        self.onSelect = onSelect
    }

    var body: some View {
        let shape = Capsule(style: .continuous)
        let bg: Color = if chip.isSelected {
            accent.opacity(isDark ? 0.24 : 0.16)
        } else if isHovered {
            HimalayaColor.hoverNeutral(isDark)
        } else {
            HimalayaColor.inputSurface(isDark)
        }
        let borderColor: Color = chip.isSelected
            ? accent.opacity(0.65)
            : HimalayaColor.borderSubtle(isDark)

        Button {
            HimalayaHaptics.snap()
            onSelect(chip.actorID)
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: chip.label)
                    .font(.system(size: 11.5, weight: chip.isSelected ? .semibold : .medium))
                    .foregroundStyle(
                        chip.isSelected
                            ? HimalayaColor.textPrimary(isDark)
                            : HimalayaColor.textSecondary(isDark)
                    )
                    .lineLimit(1)

                if let cost = chip.costText {
                    Text(verbatim: cost)
                        .font(.system(size: 10.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(bg, in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(borderColor, lineWidth: 1)
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .accessibilityLabel(chip.label)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct UsageSessionContextGrowthChartView: View {
    let steps: [UsageSessionContextStepSnapshot]
    let selectedActorID: String?
    let maxPromptTokens: Int64
    let yMaxTokens: Double
    let show200KLine: Bool
    let longContextRequestCount: Int
    let firstLongContextStepIndex: Int?
    let hasPricedData: Bool
    let l10n: L10n
    let isDark: Bool
    let accent: Color
    let onCopyStepSummary: @MainActor (UsageSessionStepPoint) -> Void

    @State private var interaction: UsageScatterInteractionMachine = UsageScatterInteractionMachine()
    @State private var graceTimerTask: Task<Void, Never>? = nil
    @State private var measuredPlotWidth: CGFloat = 600

    private static let plotHeight: CGFloat = 220
    private static let yAxisWidth: CGFloat = 44
    private static let inset: CGFloat = 10
    private static let threshold200K: Int64 = 200_000

    private func activeStepSnapshot() -> UsageSessionContextStepSnapshot? {
        guard let activeID = interaction.activePointID else { return nil }
        return steps.first(where: { $0.id == activeID })
    }

    var body: some View {
        let thresholdFraction: CGFloat? = show200KLine
            ? CGFloat(min(max(Double(Self.threshold200K) / yMaxTokens, 0.0), 1.0))
            : nil
        let plotSize = CGSize(width: measuredPlotWidth, height: Self.plotHeight)
        let plotW = max(1, plotSize.width - Self.inset * 2)
        let plotH = max(1, plotSize.height - Self.inset * 2)
        let cardBG = HimalayaColor.cardSurface(isDark)
        let activeSnapshot = activeStepSnapshot()

        // Partition points cleanly for highlighted actor vs dimmed non-selected actors
        let highlightedLinePoints: [UsageSessionContextStepSnapshot]
        let highlightedNormalDots: [UsageSessionContextStepSnapshot]
        let highlightedRedDots: [UsageSessionContextStepSnapshot]
        let neutralSubagentDots: [UsageSessionContextStepSnapshot]
        let dimmedDots: [UsageSessionContextStepSnapshot]

        if let filterID = selectedActorID {
            let matching = steps.filter { $0.actorID == filterID }
            highlightedLinePoints = matching
            highlightedNormalDots = matching.filter { !$0.usedAboveThreshold }
            highlightedRedDots = matching.filter { $0.usedAboveThreshold }
            neutralSubagentDots = []
            dimmedDots = steps.filter { $0.actorID != filterID }
        } else {
            let mainSteps = steps.filter { !$0.isSubagent }
            highlightedLinePoints = mainSteps
            highlightedNormalDots = mainSteps.filter { !$0.usedAboveThreshold }
            neutralSubagentDots = steps.filter { $0.isSubagent && !$0.usedAboveThreshold }
            highlightedRedDots = steps.filter { $0.usedAboveThreshold }
            dimmedDots = []
        }

        return VStack(alignment: .leading, spacing: 8) {
            readoutLine(activeStep: activeSnapshot?.step)
                .frame(height: 18, alignment: .leading)

            if steps.isEmpty {
                Text(l10n.usageTrendEmptyLabel)
                    .font(.system(size: 11.5))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .frame(maxWidth: .infinity, minHeight: Self.plotHeight)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(verbatim: UsageViewModel.formatCompactTokens(Int64(yMaxTokens.rounded())))
                            .font(.system(size: 10))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        Spacer(minLength: 0)
                        Text(verbatim: UsageViewModel.formatCompactTokens(Int64((yMaxTokens * 0.5).rounded())))
                            .font(.system(size: 10))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        Spacer(minLength: 0)
                        Text(verbatim: "0")
                            .font(.system(size: 10))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    }
                    .frame(width: Self.yAxisWidth, height: Self.plotHeight, alignment: .trailing)

                    ZStack(alignment: .topLeading) {
                        UsageContextGridShape(inset: Self.inset)
                            .stroke(
                                HimalayaColor.borderSubtle(isDark).opacity(0.65),
                                style: StrokeStyle(lineWidth: 1, dash: [3, 3])
                            )

                        if let tf = thresholdFraction {
                            UsageContextThresholdLineShape(fraction: tf, inset: Self.inset)
                                .stroke(
                                    HimalayaColor.statusRed(isDark).opacity(0.60),
                                    style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                                )
                            let lineY = round(Self.inset + (1.0 - tf) * plotH)
                            Text(verbatim: "200K")
                                .font(.system(size: 9.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.statusRed(isDark).opacity(0.85))
                                .padding(.horizontal, 4)
                                .background(cardBG.opacity(0.92), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                                .position(x: round(max(20, plotSize.width - 20)), y: round(max(10, lineY - 9)))
                                .allowsHitTesting(false)
                        }

                        // Dimmed non-selected actors when an actor filter is active
                        if !dimmedDots.isEmpty {
                            UsageContextDotsShape(points: dimmedDots, diameter: 4, inset: Self.inset)
                                .fill(Color.secondary.opacity(0.22))
                        }

                        // Highlighted actor (or main session) trajectory polyline
                        if highlightedLinePoints.count >= 2 {
                            UsageContextPolylineShape(points: highlightedLinePoints, inset: Self.inset)
                                .stroke(
                                    accent,
                                    style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round)
                                )
                        }

                        // Unfiltered subagent neutral dots
                        if !neutralSubagentDots.isEmpty {
                            UsageContextDotsShape(points: neutralSubagentDots, diameter: 4.5, inset: Self.inset)
                                .fill(HimalayaColor.textSecondary(isDark).opacity(isDark ? 0.65 : 0.55))
                        }

                        // Highlighted actor normal dots
                        if !highlightedNormalDots.isEmpty {
                            UsageContextDotsShape(points: highlightedNormalDots, diameter: 5, inset: Self.inset)
                                .fill(accent)
                        }

                        // >200K over-threshold red dots
                        if !highlightedRedDots.isEmpty {
                            UsageContextDotsShape(points: highlightedRedDots, diameter: 6.5, inset: Self.inset)
                                .fill(HimalayaColor.statusRed(isDark))
                            UsageContextDotsShape(points: highlightedRedDots, diameter: 6.5, inset: Self.inset)
                                .stroke(cardBG, lineWidth: 1)
                        }

                        // Concentric hover / selection ring
                        if let active = activeSnapshot, measuredPlotWidth > 0 {
                            let cx = round(Self.inset + active.nx * plotW)
                            let cy = round(Self.inset + (1.0 - active.ny) * plotH)
                            ZStack {
                                Circle()
                                    .strokeBorder(cardBG, lineWidth: 1.5)
                                    .frame(width: 10, height: 10)
                                Circle()
                                    .strokeBorder(accent, lineWidth: 2)
                                    .frame(width: 14, height: 14)
                            }
                            .position(x: cx, y: cy)
                            .allowsHitTesting(false)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: Self.plotHeight)
                    .background(
                        Color.clear
                            .onGeometryChange(for: CGFloat.self) { proxy in
                                proxy.size.width
                            } action: { width in
                                guard width.isFinite, width > 0 else { return }
                                if abs(measuredPlotWidth - width) >= 0.5 {
                                    measuredPlotWidth = width
                                }
                            }
                    )
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            let nearest = nearestStepPoint(to: location, in: plotSize)
                            applyInteractionEvent(.pointerHovered(nearestID: nearest?.id))
                        case .ended:
                            applyInteractionEvent(.pointerExited)
                        }
                    }
                    .gesture(
                        SpatialTapGesture()
                            .onEnded { value in
                                if let hit = nearestStepPoint(to: value.location, in: plotSize) {
                                    applyInteractionEvent(.pointTapped(pointID: hit.id))
                                }
                            }
                    )
                }
            }

            Text(verbatim: footerText)
                .font(.system(size: 11, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(
                    longContextRequestCount > 0
                        ? HimalayaColor.statusRed(isDark)
                        : HimalayaColor.textTertiary(isDark)
                )
                .lineLimit(1)
        }
        .onChange(of: selectedActorID) { _, _ in
            applyInteractionEvent(.reset)
        }
        .onDisappear {
            graceTimerTask?.cancel()
            graceTimerTask = nil
        }
    }

    private var footerText: String {
        if longContextRequestCount > 0 {
            return l10n.usageSessionSheetLongContextFooter(
                count: longContextRequestCount,
                firstStep: firstLongContextStepIndex ?? 1
            )
        }
        if maxPromptTokens > Self.threshold200K {
            return l10n.usageSessionSheetAbove200KFlatRateFooter(
                peak: UsageViewModel.formatCompactTokens(maxPromptTokens)
            )
        }
        return l10n.usageSessionSheetNoLongContextFooter
    }

    @ViewBuilder
    private func readoutLine(activeStep: UsageSessionStepPoint?) -> some View {
        if let step = activeStep {
            let roleLabel = step.isSubagent
                ? "[\(step.agentName ?? l10n.usageSessionSheetSubagentCost)]"
                : l10n.usageSessionSheetMainAgentLabel
            let promptText = UsageViewModel.formatCompactTokens(step.totalPromptTokens)
            let outText = l10n.usageSessionSheetOutputShort(UsageViewModel.formatCompactTokens(step.outputTokens))
            let costText = hasPricedData ? UsageViewModel.formatCostUSD(step.costUSD) : "—"
            let cacheText = l10n.usageScatterCacheShort(UsageViewModel.formatWholePercent(step.cacheHitRate))
            let baseLine = "#\(step.stepIndex) · \(roleLabel) · Prompt \(promptText) · \(outText) · \(costText) · \(cacheText)"

            HStack(spacing: 4) {
                Text(verbatim: baseLine)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if step.usedAboveThreshold {
                    Text(verbatim: "· >200K")
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        } else {
            Text(l10n.usageSessionSheetContextReadoutIdle)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
        }
    }

    private func nearestStepPoint(to location: CGPoint, in size: CGSize) -> UsageSessionContextStepSnapshot? {
        guard !steps.isEmpty, size.width > 1, size.height > 1 else { return nil }
        let plotW = max(1, size.width - Self.inset * 2)
        let plotH = max(1, size.height - Self.inset * 2)
        var best: UsageSessionContextStepSnapshot? = nil
        var bestDist = CGFloat.greatestFiniteMagnitude
        for pt in steps {
            if let filterID = selectedActorID, pt.actorID != filterID {
                continue
            }
            let cx = round(Self.inset + pt.nx * plotW)
            let cy = round(Self.inset + (1.0 - pt.ny) * plotH)
            let dist = hypot(location.x - cx, location.y - cy)
            if dist <= 24 && dist < bestDist {
                bestDist = dist
                best = pt
            }
        }
        return best
    }

    private func applyInteractionEvent(_ event: UsageScatterInteractionMachine.Event) {
        let effects = interaction.transition(event)
        for effect in effects {
            switch effect {
            case .none:
                break
            case .cancelGraceTimer:
                graceTimerTask?.cancel()
                graceTimerTask = nil
            case .scheduleGraceTimer(let generation):
                graceTimerTask?.cancel()
                graceTimerTask = Task { @MainActor in
                    do {
                        try await Task.sleep(for: .milliseconds(PopoverHoverPhase.hoverCloseGraceMs))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    applyInteractionEvent(.graceTimerFired(generation: generation))
                }
            case .openTarget(let pointID):
                if let pt = steps.first(where: { $0.id == pointID }) {
                    HimalayaHaptics.tap()
                    onCopyStepSummary(pt.step)
                }
            }
        }
    }
}

// MARK: - Card 4 Subagent Breakdown Row (Bi-Directional Actor Filter Toggle)

private struct UsageSessionDetailSubagentRowView: View, Equatable {
    let row: UsageSessionDetailSubagentRowSnapshot
    let isCompact: Bool
    let filterHelp: String
    let accent: Color
    let isDark: Bool
    let onToggleActor: @MainActor @Sendable (String?) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        row: UsageSessionDetailSubagentRowSnapshot,
        isCompact: Bool,
        filterHelp: String,
        accent: Color,
        isDark: Bool,
        onToggleActor: @escaping @MainActor @Sendable (String?) -> Void
    ) {
        self.row = row
        self.isCompact = isCompact
        self.filterHelp = filterHelp
        self.accent = accent
        self.isDark = isDark
        self.onToggleActor = onToggleActor
    }

    nonisolated static func == (lhs: UsageSessionDetailSubagentRowView, rhs: UsageSessionDetailSubagentRowView) -> Bool {
        lhs.row == rhs.row
            && lhs.isCompact == rhs.isCompact
            && lhs.filterHelp == rhs.filterHelp
            && lhs.isDark == rhs.isDark
    }

    var body: some View {
        let rowShape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let indent = CGFloat(row.clampedIndentLevel * 12)
        let bg: Color = if row.isSelected {
            accent.opacity(isDark ? 0.16 : 0.10)
        } else if isHovered {
            HimalayaColor.hoverNeutral(isDark)
        } else {
            Color.clear
        }

        VStack(alignment: .leading, spacing: 0) {
            if row.showTopDivider {
                HimalayaRowDivider()
            }

            Button {
                HimalayaHaptics.snap()
                onToggleActor(row.isSelected ? nil : row.conversationID)
            } label: {
                HStack(spacing: 6) {
                    if row.isSelected {
                        Capsule(style: .circular)
                            .fill(accent)
                            .frame(width: 2.5, height: 18)
                    }

                    if isCompact {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: row.agentName)
                                .font(.system(size: 12.5, weight: row.isSelected ? .semibold : .medium))
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                .lineLimit(1)
                                .truncationMode(.tail)

                            Text(verbatim: "\(row.requestCountText) req · ctx \(row.peakContextText)")
                                .font(.system(size: 10.5, weight: .regular))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                        }
                        .padding(.leading, indent)
                        .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

                        VStack(alignment: .trailing, spacing: 3) {
                            Text(verbatim: row.costText)
                                .font(.system(size: 12, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                .lineLimit(1)

                            shareBar
                        }
                        .frame(width: 76, alignment: .trailing)
                    } else {
                        Text(verbatim: row.agentName)
                            .font(.system(size: 12.5, weight: row.isSelected ? .semibold : .medium))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.leading, indent)
                            .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

                        Text(verbatim: row.requestCountText)
                            .font(.system(size: 11.5, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                            .frame(width: 56, alignment: .trailing)

                        Text(verbatim: row.peakContextText)
                            .font(.system(size: 11.5, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                            .frame(width: 68, alignment: .trailing)

                        Text(verbatim: row.costText)
                            .font(.system(size: 11.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)
                            .frame(width: 72, alignment: .trailing)

                        VStack(alignment: .trailing, spacing: 3) {
                            Text(verbatim: row.sharePctText)
                                .font(.system(size: 10.5, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                .lineLimit(1)
                            shareBar
                        }
                        .frame(width: 68, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(minHeight: 44)
                .background(bg, in: rowShape)
                .overlay(HimalayaFocusRing(shape: rowShape, isVisible: isKeyboardFocused))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .focused($isFocused)
            .help(filterHelp)
            .accessibilityLabel("\(row.agentName), \(row.costText)")
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
            .onHover { isHovered = $0 }
            .onChange(of: isFocused) { _, focused in
                isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            }
        }
    }

    private var shareBar: some View {
        ZStack(alignment: .leading) {
            Capsule(style: .circular)
                .fill(HimalayaColor.segmentedTrack(isDark))
                .frame(width: 56, height: 3)
            if row.costShareFraction > 0 {
                Capsule(style: .circular)
                    .fill(accent)
                    .frame(width: max(2, round(56 * row.costShareFraction)), height: 3)
            }
        }
    }
}

// MARK: - Card 5 Top Steps Controls & Expandable Inline Row

private struct UsageTopStepsSortSegmentedBar: View {
    let selectedSort: UsageSessionTopStepSort
    let costLabel: String
    let promptLabel: String
    let isDark: Bool
    let onSelect: @MainActor (UsageSessionTopStepSort) -> Void

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let increasedContrast = colorSchemeContrast == .increased
        let trackShape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)

        HStack(spacing: 2) {
            UsageTopStepSortOptionButton(
                title: costLabel,
                isSelected: selectedSort == .costDescending,
                isDark: isDark,
                action: { onSelect(.costDescending) }
            )
            UsageTopStepSortOptionButton(
                title: promptLabel,
                isSelected: selectedSort == .promptDescending,
                isDark: isDark,
                action: { onSelect(.promptDescending) }
            )
        }
        .padding(2)
        .frame(height: 30)
        .background(HimalayaColor.segmentedTrack(isDark), in: trackShape)
        .overlay(
            trackShape.strokeBorder(
                HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                lineWidth: 1
            )
        )
    }
}

private struct UsageTopStepSortOptionButton: View {
    let title: String
    let isSelected: Bool
    let isDark: Bool
    let action: @MainActor () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let bg: Color = if isSelected {
            HimalayaColor.cardSurface(isDark)
        } else if isHovered {
            HimalayaColor.hoverNeutral(isDark)
        } else {
            Color.clear
        }

        Button {
            HimalayaHaptics.snap()
            action()
        } label: {
            Text(verbatim: title)
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(
                    isSelected
                        ? HimalayaColor.textPrimary(isDark)
                        : HimalayaColor.textSecondary(isDark)
                )
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(bg, in: shape)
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

private struct UsageActiveActorFilterChip: View {
    let actorLabel: String
    let clearHelp: String
    let isDark: Bool
    let onClear: @MainActor () -> Void

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = Capsule(style: .continuous)

        Button {
            HimalayaHaptics.snap()
            onClear()
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: actorLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                HimalayaIcon("xmark", size: 9)
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
            }
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(
                theme.accent.opacity(isHovered ? (isDark ? 0.28 : 0.20) : (isDark ? 0.18 : 0.12)),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(theme.accent.opacity(0.50), lineWidth: 1)
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .help(clearHelp)
        .accessibilityLabel("\(actorLabel), \(clearHelp)")
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct UsageSessionTopStepRowView: View {
    let row: UsageSessionTopStepRowSnapshot
    let isExpanded: Bool
    let isCopyConfirmed: Bool
    let isCompact: Bool
    let expandHelp: String
    let l10n: L10n
    let isDark: Bool
    let onToggleExpand: @MainActor @Sendable (String) -> Void
    let onCopyStepSummary: @MainActor @Sendable (UsageSessionStepPoint) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        row: UsageSessionTopStepRowSnapshot,
        isExpanded: Bool,
        isCopyConfirmed: Bool,
        isCompact: Bool,
        expandHelp: String,
        l10n: L10n,
        isDark: Bool,
        onToggleExpand: @escaping @MainActor @Sendable (String) -> Void,
        onCopyStepSummary: @escaping @MainActor @Sendable (UsageSessionStepPoint) -> Void
    ) {
        self.row = row
        self.isExpanded = isExpanded
        self.isCopyConfirmed = isCopyConfirmed
        self.isCompact = isCompact
        self.expandHelp = expandHelp
        self.l10n = l10n
        self.isDark = isDark
        self.onToggleExpand = onToggleExpand
        self.onCopyStepSummary = onCopyStepSummary
    }

    var body: some View {
        let rowShape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let drawerShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            if row.showTopDivider {
                HimalayaRowDivider()
            }

            Button {
                HimalayaHaptics.snap()
                onToggleExpand(row.id)
            } label: {
                HStack(spacing: 8) {
                    Text(verbatim: "#\(row.stepIndex)")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .frame(width: 34, alignment: .leading)

                    if isCompact {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                actorPill
                                Text(verbatim: row.modelDisplayName)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            Text(verbatim: "Prompt \(row.promptTokensText) · Out \(row.outputTokensText)")
                                .font(.system(size: 10.5, weight: .regular))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                        }
                        .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)
                    } else {
                        actorPill
                            .frame(maxWidth: 120, alignment: .leading)

                        HStack(spacing: 5) {
                            Text(verbatim: row.modelDisplayName)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                .lineLimit(1)
                                .truncationMode(.tail)

                            if let effort = row.effortLabel {
                                Text(verbatim: "· \(effort)")
                                    .font(.system(size: 11, weight: .regular))
                                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)

                        Text(verbatim: "\(row.promptTokensText) / \(row.outputTokensText)")
                            .font(.system(size: 11.5, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                            .frame(width: 108, alignment: .trailing)
                    }

                    HStack(spacing: 5) {
                        if row.usedAboveThreshold {
                            Circle()
                                .fill(HimalayaColor.statusRed(isDark))
                                .frame(width: 6, height: 6)
                        }
                        Text(verbatim: row.costText)
                            .font(.system(size: 12, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)
                    }
                    .frame(width: 72, alignment: .trailing)

                    HimalayaIcon("chevron.right", size: 10)
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isExpanded)
                        .frame(width: 14, alignment: .center)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
                .frame(minHeight: 44)
                .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: rowShape)
                .overlay(HimalayaFocusRing(shape: rowShape, isVisible: isKeyboardFocused))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .focused($isFocused)
            .help(expandHelp)
            .accessibilityLabel("#\(row.stepIndex) \(row.actorLabel) \(row.modelDisplayName) \(row.costText)")
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
            .onHover { isHovered = $0 }
            .onChange(of: isFocused) { _, focused in
                isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    UsageCostAnatomyBarView(
                        anatomy: row.miniAnatomy,
                        height: 6,
                        isDark: isDark
                    )

                    let detailGridCols = [GridItem(.adaptive(minimum: 118), spacing: 10, alignment: .leading)]
                    let speedFirstTokenValue = l10n.usageSessionDetailStepSpeedFirstTokenValue(
                        speed: row.primarySpeedText,
                        ttft: row.ttftText
                    )
                    LazyVGrid(columns: detailGridCols, alignment: .leading, spacing: 6) {
                        inlineTokenPair(label: l10n.usageCostAnatomyFreshInput, value: row.freshInputTokensText)
                        inlineTokenPair(label: l10n.usageCostAnatomyCacheRead, value: row.cacheReadTokensText)
                        inlineTokenPair(label: l10n.usageCostAnatomyCacheWrite, value: row.cacheWriteTokensText)
                        inlineTokenPair(label: l10n.usageDetailOutput, value: row.outputDetailTokensText)
                        if let thinking = row.thinkingTokensText {
                            inlineTokenPair(label: l10n.usageDetailThinking, value: thinking)
                        }
                        inlineTokenPair(
                            label: l10n.usageSessionDetailStepSpeedFirstTokenLabel,
                            value: speedFirstTokenValue
                        )
                    }

                    HStack(spacing: 10) {
                        Text(verbatim: "\(row.timestampText) · \(l10n.usageScatterCacheShort(row.cacheHitText))")
                            .font(.system(size: 11, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if row.usedAboveThreshold {
                            HimalayaBadge(">200K", tone: .red)
                        }

                        Spacer(minLength: 8)

                        HimalayaSecondaryButton(
                            l10n.usageSessionDetailCopyStepButton,
                            systemImage: "doc.on.doc",
                            isConfirmed: isCopyConfirmed
                        ) {
                            onCopyStepSummary(row.step)
                        }
                    }
                }
                .padding(12)
                .background(HimalayaColor.inputSurface(isDark), in: drawerShape)
                .padding(.horizontal, 6)
                .padding(.bottom, 8)
            }
        }
    }

    private var actorPill: some View {
        Text(verbatim: row.actorLabel)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(
                row.isSubagent
                    ? HimalayaColor.textSecondary(isDark)
                    : HimalayaColor.textPrimary(isDark)
            )
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                HimalayaColor.inputSurface(isDark),
                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
            )
    }

    private func inlineTokenPair(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
            Text(verbatim: value)
                .font(.system(size: 11.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .textSelection(.enabled)
        }
    }
}

// MARK: - DisplayLink-Safe Nonisolated Context Chart Shapes

private struct UsageContextGridShape: Shape {
    let inset: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width > 0, rect.height > 0 else { return path }
        let plotH = max(1, rect.height - inset * 2)
        for frac in [CGFloat(0.0), CGFloat(0.5), CGFloat(1.0)] {
            let y = round(rect.minY + inset + frac * plotH) + 0.5
            path.move(to: CGPoint(x: rect.minX, y: y))
            path.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        return path
    }
}

private struct UsageContextThresholdLineShape: Shape {
    let fraction: CGFloat
    let inset: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width > 0, rect.height > 0 else { return path }
        let plotH = max(1, rect.height - inset * 2)
        let y = round(rect.minY + inset + (1.0 - fraction) * plotH) + 0.5
        path.move(to: CGPoint(x: rect.minX, y: y))
        path.addLine(to: CGPoint(x: rect.maxX, y: y))
        return path
    }
}

private struct UsageContextPolylineShape: Shape {
    let points: [UsageSessionContextStepSnapshot]
    let inset: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard points.count >= 2, rect.width > 0, rect.height > 0 else { return path }
        let plotW = max(1, rect.width - inset * 2)
        let plotH = max(1, rect.height - inset * 2)
        for (i, pt) in points.enumerated() {
            let p = CGPoint(
                x: round(rect.minX + inset + pt.nx * plotW),
                y: round(rect.minY + inset + (1.0 - pt.ny) * plotH)
            )
            if i == 0 {
                path.move(to: p)
            } else {
                path.addLine(to: p)
            }
        }
        return path
    }
}

private struct UsageContextDotsShape: Shape {
    let points: [UsageSessionContextStepSnapshot]
    let diameter: CGFloat
    let inset: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !points.isEmpty, rect.width > 0, rect.height > 0 else { return path }
        let plotW = max(1, rect.width - inset * 2)
        let plotH = max(1, rect.height - inset * 2)
        let d = round(diameter)
        let r = d * 0.5
        for pt in points {
            let cx = round(rect.minX + inset + pt.nx * plotW)
            let cy = round(rect.minY + inset + (1.0 - pt.ny) * plotH)
            path.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: d, height: d))
        }
        return path
    }
}
