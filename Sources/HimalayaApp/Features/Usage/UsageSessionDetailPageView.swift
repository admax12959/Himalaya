import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

private enum UsageSessionScrollSeparatorPhase: Equatable {
    case hidden, visible
    var isVisible: Bool { self == .visible }
}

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
    @Environment(\.displayScale) private var displayScale

    init(
        returnTab: UsageViewTab, title: String, showBottomSeparator: Bool, l10n: L10n,
        onPop: @escaping @MainActor () -> Void, @ViewBuilder trailingActions: () -> TrailingActions
    ) {
        self.returnTab = returnTab; self.title = title; self.showBottomSeparator = showBottomSeparator
        self.l10n = l10n; self.onPop = onPop; self.trailingActions = trailingActions()
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let backLabel = l10n.usageDetailBackButtonLabel(returnTab)
        let popAction = onPop

        HStack(spacing: 8) {
            UsageAtelierInteractiveButton(
                shape: RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous),
                visualHeight: 28, minHitHeight: HimalayaHitTarget.minimum, horizontalPadding: 8, haptic: .snap,
                background: { $0 ? HimalayaColor.hoverNeutral(isDark) : .clear },
                action: { popAction() }
            ) { hovered in
                HStack(spacing: 5) {
                    HimalayaIcon("chevron.left", size: 11)
                        .foregroundStyle(hovered ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                    Text(verbatim: backLabel).font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1)
                }
            }
            .keyboardShortcut("[", modifiers: .command)
            .help(l10n.usageBreadcrumbBackHelp)
            .accessibilityLabel(backLabel)

            Text(verbatim: "/").font(.system(size: 12)).foregroundStyle(HimalayaColor.textTertiary(isDark)).accessibilityHidden(true)
            Text(verbatim: title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1).truncationMode(.middle).layoutPriority(1)
            Spacer(minLength: 8)
            trailingActions
        }
        .padding(.horizontal, HimalayaPageMetrics.horizontalPadding)
        .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44, alignment: .leading)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(HimalayaColor.borderSubtle(isDark, increasedContrast: colorSchemeContrast == .increased))
                .frame(height: 1.0 / max(1.0, displayScale))
                .opacity(showBottomSeparator ? 1.0 : 0.65)
                .allowsHitTesting(false)
        }
    }
}

// MARK: - Full-Width In-Page Session Detail View (Zero Modal Popup, 5 ConcentricCard Sections)

internal struct UsageSessionDetailPageView: View {
    var viewModel: UsageViewModel? = nil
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
    @State private var scrollSeparator: UsageSessionScrollSeparatorPhase = .hidden
    @State private var rowLayout: UsageCompactRowLayoutMachine = .unmeasured
    @State private var kpiLayout: UsageCostAnatomyLegendLayoutMachine = .unmeasured

    var body: some View {
        let isDark = colorScheme == .dark
        let isCompact = rowLayout.isCompact
        let separatorBinding = $scrollSeparator
        let isIDConfirmed = viewModel?.isCopyConfirmed(.copySessionID) ?? false
        let isSummaryConfirmed = viewModel?.isCopyConfirmed(.copySessionSummary) ?? false

        VStack(alignment: .leading, spacing: 0) {
            UsageDetailBreadcrumbBar(
                returnTab: returnTab, title: snapshot.title, showBottomSeparator: scrollSeparator.isVisible, l10n: l10n, onPop: onPop
            ) {
                HStack(spacing: 8) {
                    if isCompact {
                        HimalayaIconButton(systemImage: "doc.on.doc", helpText: l10n.usageSessionSheetCopyID, isConfirmed: isIDConfirmed) { handleCopySessionID() }
                        HimalayaIconButton(systemImage: "text.alignleft", helpText: l10n.usageSessionSheetCopySummary, isConfirmed: isSummaryConfirmed) { handleCopySummary() }
                    } else {
                        HimalayaSecondaryButton(l10n.usageSessionSheetCopyID, systemImage: "doc.on.doc", isConfirmed: isIDConfirmed) { handleCopySessionID() }
                        HimalayaSecondaryButton(l10n.usageSessionSheetCopySummary, systemImage: "text.alignleft", isConfirmed: isSummaryConfirmed) { handleCopySummary() }
                    }
                }
            }

            HimalayaScrollView(
                .vertical, indicators: .overlay,
                onScrollOffsetChange: { @MainActor @Sendable offset in
                    let next: UsageSessionScrollSeparatorPhase = offset <= HimalayaPageMetrics.scrollSeparatorThreshold ? .visible : .hidden
                    if separatorBinding.wrappedValue != next { separatorBinding.wrappedValue = next }
                }
            ) {
                VStack(alignment: .leading, spacing: 24) {
                    kpiSummaryCard(isDark: isDark)
                    costAnatomyAndModelsCard(isCompact: isCompact, isDark: isDark)
                    contextGrowthCard(isDark: isDark)
                    if !snapshot.subagentRows.isEmpty { subagentsBreakdownCard(isCompact: isCompact, isDark: isDark) }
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
        .usageObserveWidth { width in
            let next = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
            if rowLayout != next { rowLayout = next }
            let nextKPI = UsageCostAnatomyLegendLayoutMachine.next(from: kpiLayout, width: Double(width))
            if kpiLayout != nextKPI { kpiLayout = nextKPI }
        }
        .onKeyPress(.escape) {
            guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else { return .ignored }
            onPop(); return .handled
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

    private func sectionCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(title)
            ConcentricCard { content().padding(4) }
        }
    }

    private func colHeader(_ text: String, isDark: Bool) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
    }

    // MARK: - Card 1: 6-KPI Summary Grid (6×1 Wide, 3×2 Medium/640pt, Zero 5+1 Orphan)

    private func kpiSummaryCard(isDark: Bool) -> some View {
        let cols = Array(repeating: GridItem(.flexible(minimum: 90), spacing: kpiLayout.isFourColumns ? 8 : 10, alignment: .top), count: kpiLayout.isFourColumns ? 6 : 3)
        return ConcentricCard {
            VStack(alignment: .leading, spacing: 12) {
                LazyVGrid(columns: cols, alignment: .leading, spacing: 10) {
                    ForEach(snapshot.kpiItems) { @Sendable item in
                        let subColor: Color = switch item.subtitleTone {
                        case .positive: HimalayaColor.statusGreen(isDark)
                        case .negative: HimalayaColor.statusRed(isDark)
                        case .neutral, .unavailable: HimalayaColor.textTertiary(isDark)
                        }
                        UsageDetailKPITile(label: item.label, value: item.value, subtitle: item.subtitle, subtitleColor: subColor, isDark: isDark)
                    }
                }
                HimalayaRowDivider()
                Text(verbatim: snapshot.metadataLine).font(.system(size: 11)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
            .padding(4)
        }
    }

    // MARK: - Card 2: Cost Anatomy & Model x Effort Breakdown

    private func costAnatomyAndModelsCard(isCompact: Bool, isDark: Bool) -> some View {
        let slices = snapshot.modelSlices, hasPriced = snapshot.hasPricedData, accent = theme.accent
        return sectionCard(l10n.usageSessionDetailCardCostAndModels) {
            VStack(alignment: .leading, spacing: 0) {
                UsageCostAnatomyBlockView(anatomy: snapshot.costAnatomy, barHeight: 12, showInlineTokens: true, title: nil, l10n: l10n, isDark: isDark)
                if !snapshot.anatomyFooterParts.isEmpty {
                    Text(verbatim: snapshot.anatomyFooterParts.joined(separator: " · "))
                        .font(.system(size: 11)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(2).padding(.top, 10)
                }
                if !slices.isEmpty {
                    HimalayaRowDivider().padding(.top, 16).padding(.bottom, 12)
                    Text(l10n.usageSessionDetailModelsSubheader).font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark)).padding(.bottom, 6)
                    HStack(spacing: 8) {
                        colHeader(l10n.usageColModel, isDark: isDark).frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)
                        colHeader(l10n.usageSessionDetailColEffort, isDark: isDark).frame(width: 86, alignment: .leading)
                        colHeader(l10n.usageColRequests, isDark: isDark).frame(width: 44, alignment: .trailing)
                        if !isCompact { colHeader(l10n.usageColTokens, isDark: isDark).frame(width: 68, alignment: .trailing) }
                        colHeader(l10n.usageColCost, isDark: isDark).frame(width: 64, alignment: .trailing)
                        colHeader(l10n.usageColShare, isDark: isDark).frame(width: 66, alignment: .trailing)
                    }
                    .padding(.horizontal, 4).padding(.vertical, 6)
                    HimalayaRowDivider()
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(slices) { @Sendable slice in
                            UsageSessionModelSliceRowView(slice: slice, hasPricedData: hasPriced, isCompact: isCompact, accent: accent, isDark: isDark).equatable()
                        }
                    }
                }
            }
        }
    }

    // MARK: - Card 3: 220pt Interactive Context Growth Chart + Convergent Actor Chips

    private func contextGrowthCard(isDark: Bool) -> some View {
        let chips = snapshot.actorChips, selectActor = onSelectActor, accent = theme.accent
        let partitioned = UsageSessionActorChipPartition.partition(chips)
        let visibleChips = partitioned.visible
        let overflowChips = partitioned.overflow
        let moreTitle = overflowChips.isEmpty ? "" : l10n.usageSessionDetailMoreActors(overflowChips.count)

        return sectionCard(l10n.usageSessionSheetContextGrowthTitle) {
            VStack(alignment: .leading, spacing: 12) {
                if chips.count > 2 {
                    HStack(spacing: 6) {
                        HimalayaScrollView(.horizontal, indicators: .hidden) {
                            HStack(spacing: 6) {
                                ForEach(visibleChips) { @Sendable chip in
                                    UsageAtelierInteractiveButton(
                                        shape: Capsule(style: .continuous), visualHeight: 28, horizontalPadding: 10, haptic: .snap, isSelected: chip.isSelected,
                                        background: { chip.isSelected ? accent.opacity(isDark ? 0.24 : 0.16) : ($0 ? HimalayaColor.hoverNeutral(isDark) : HimalayaColor.inputSurface(isDark)) },
                                        border: { _ in chip.isSelected ? accent.opacity(0.65) : HimalayaColor.borderSubtle(isDark) },
                                        action: { selectActor(chip.actorID) }
                                    ) { _ in
                                        HStack(spacing: 5) {
                                            Text(verbatim: chip.label).font(.system(size: 11.5, weight: chip.isSelected ? .semibold : .medium))
                                                .foregroundStyle(chip.isSelected ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark)).lineLimit(1)
                                            if let cost = chip.costText {
                                                Text(verbatim: cost).font(.system(size: 10.5)).monospacedDigit()
                                                    .foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
                                            }
                                        }
                                    }
                                    .accessibilityLabel(chip.label)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .frame(height: 36)

                        if !overflowChips.isEmpty {
                            let pillShape = Capsule(style: .continuous)
                            Menu {
                                ForEach(overflowChips) { @Sendable chip in
                                    Button {
                                        HimalayaHaptics.snap()
                                        selectActor(chip.actorID)
                                    } label: {
                                        if let cost = chip.costText {
                                            Text(verbatim: "\(chip.label) · \(cost)")
                                        } else {
                                            Text(verbatim: chip.label)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(verbatim: moreTitle)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .monospacedDigit()
                                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                        .lineLimit(1)
                                    HimalayaIcon("chevron.down", size: 9)
                                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                        .accessibilityHidden(true)
                                }
                                .padding(.horizontal, 10)
                                .frame(height: 28)
                                .background(HimalayaColor.controlSurface(isDark), in: pillShape)
                                .overlay(pillShape.strokeBorder(HimalayaColor.borderControl(isDark), lineWidth: 1))
                            }
                            .menuStyle(.button)
                            .menuIndicator(.hidden)
                            .buttonStyle(HimalayaPressButtonStyle())
                            .fixedSize(horizontal: true, vertical: false)
                            .help(moreTitle)
                            .accessibilityLabel(moreTitle)
                        }
                    }
                }

                UsageSessionContextGrowthChartView(
                    steps: snapshot.contextSteps, selectedActorID: snapshot.selectedActorID,
                    maxPromptTokens: snapshot.maxPromptTokens, yMaxTokens: snapshot.yMaxTokens,
                    show200KLine: snapshot.show200KLine, longContextRequestCount: snapshot.longContextRequestCount,
                    firstLongContextStepIndex: snapshot.firstLongContextStepIndex, hasPricedData: snapshot.hasPricedData,
                    l10n: l10n, isDark: isDark, accent: accent, onCopyStepSummary: onCopyStepSummary
                )
            }
        }
    }

    // MARK: - Card 4: Full Subagent / Swarm Breakdown Table

    private func subagentsBreakdownCard(isCompact: Bool, isDark: Bool) -> some View {
        let rows = snapshot.subagentRows, filterHelp = l10n.usageSessionDetailSubagentFilterHelp
        let selectActor = onSelectActor, accent = theme.accent
        return sectionCard(l10n.usageSessionDetailSubagentsCardTitle(rows.count)) {
            VStack(alignment: .leading, spacing: 0) {
                if !isCompact {
                    HStack(spacing: 6) {
                        colHeader(l10n.usageSessionSheetSubagentCost, isDark: isDark).frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)
                        colHeader(l10n.usageColRequests, isDark: isDark).frame(width: 56, alignment: .trailing)
                        colHeader(l10n.usageSessionDetailColPeakCtx, isDark: isDark).frame(width: 68, alignment: .trailing)
                        colHeader(l10n.usageColCost, isDark: isDark).frame(width: 72, alignment: .trailing)
                        colHeader(l10n.usageColShare, isDark: isDark).frame(width: 68, alignment: .trailing)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    HimalayaRowDivider()
                }
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { @Sendable row in
                        UsageSessionDetailSubagentRowView(row: row, isCompact: isCompact, filterHelp: filterHelp, accent: accent, isDark: isDark, onToggleActor: selectActor).equatable()
                    }
                }
            }
        }
    }

    // MARK: - Card 5: Top 12 High-Cost Steps (Single-Row Inline Expansion, Zero Popups)

    private func topStepsCard(isCompact: Bool, isDark: Bool) -> some View {
        let steps = snapshot.topSteps, toggleExpand = onToggleExpandStep, expandHelp = l10n.usageSessionDetailExpandStepHelp
        let currentExpandedID = expandedStepID, isStepCopyConfirmed = viewModel?.isCopyConfirmed(.copyStepSummary) ?? false
        let copyCallback = onCopyStepSummary, copyVM = viewModel
        let copyStepAction: @MainActor @Sendable (UsageSessionStepPoint) -> Void = { step in
            copyCallback(step); copyVM?.triggerCopyConfirmation(.copyStepSummary)
        }
        let sortOptions: [UsageCompactSegmentOption<UsageSessionTopStepSort>] = [
            UsageCompactSegmentOption(.costDescending, title: l10n.usageSessionDetailTopStepsSortCost),
            UsageCompactSegmentOption(.promptDescending, title: l10n.usageSessionDetailTopStepsSortPrompt)
        ]
        let selectSort = onSelectTopStepSort, accent = theme.accent

        return sectionCard(l10n.usageSessionDetailTopStepsCardTitle) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    UsageCompactSegmentedBar(
                        options: sortOptions, selection: snapshot.topStepsSort, isDark: isDark,
                        itemHeight: 26, minHitHeight: 26, horizontalPadding: 10, onSelect: { selectSort($0) }
                    )
                    if let actorLabel = snapshot.selectedActorLabel {
                        let clearHelp = l10n.usageSessionDetailClearActorFilter, clearAction = onSelectActor
                        UsageAtelierInteractiveButton(
                            shape: Capsule(style: .continuous), visualHeight: 26, horizontalPadding: 9, haptic: .snap,
                            background: { accent.opacity($0 ? (isDark ? 0.28 : 0.20) : (isDark ? 0.18 : 0.12)) },
                            border: { _ in accent.opacity(0.50) }, action: { clearAction(nil) }
                        ) { _ in
                            HStack(spacing: 4) {
                                Text(verbatim: actorLabel).font(.system(size: 11, weight: .medium)).foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1)
                                HimalayaIcon("xmark", size: 9).foregroundStyle(HimalayaColor.textSecondary(isDark))
                            }
                        }
                        .help(clearHelp).accessibilityLabel("\(actorLabel), \(clearHelp)")
                    }
                    Spacer(minLength: 0)
                }

                if steps.isEmpty {
                    HimalayaEmptyStateView(kind: .filtered, title: l10n.usageSessionDetailEmptyTopSteps) { UsageModuleMark(size: 20, isSelected: false) }
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(steps) { @Sendable row in
                            UsageSessionTopStepRowView(
                                row: row, isExpanded: currentExpandedID == row.id,
                                isCopyConfirmed: (currentExpandedID == row.id) && isStepCopyConfirmed,
                                isCompact: isCompact, expandHelp: expandHelp, l10n: l10n, isDark: isDark,
                                onToggleExpand: toggleExpand, onCopyStepSummary: copyStepAction
                            )
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Shared Share Bar Helper & Card 2 Model x Effort Row

private func usageShareBar(width: CGFloat, fraction: Double, accent: Color, isDark: Bool) -> some View {
    ZStack(alignment: .leading) {
        Capsule(style: .circular).fill(HimalayaColor.segmentedTrack(isDark)).frame(width: width, height: 3)
        if fraction > 0 {
            Capsule(style: .circular).fill(accent).frame(width: max(2, round(width * fraction)), height: 3)
        }
    }
}

private struct UsageSessionModelSliceRowView: View, Equatable {
    let slice: UsageSessionModelSliceRowSnapshot
    let hasPricedData, isCompact, isDark: Bool
    let accent: Color

    nonisolated init(slice: UsageSessionModelSliceRowSnapshot, hasPricedData: Bool, isCompact: Bool, accent: Color, isDark: Bool) {
        self.slice = slice; self.hasPricedData = hasPricedData; self.isCompact = isCompact; self.accent = accent; self.isDark = isDark
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.slice == rhs.slice && lhs.hasPricedData == rhs.hasPricedData && lhs.isCompact == rhs.isCompact && lhs.isDark == rhs.isDark
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if slice.showTopDivider { HimalayaRowDivider() }
            HStack(spacing: 8) {
                Text(verbatim: slice.displayName).font(.system(size: 12, weight: .medium)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1).truncationMode(.tail).frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)
                Text(verbatim: slice.effortLabel).font(.system(size: 11, weight: .medium))
                    .foregroundStyle(slice.isStandardEffort ? HimalayaColor.textTertiary(isDark) : HimalayaColor.textSecondary(isDark))
                    .lineLimit(1).frame(width: 86, alignment: .leading)
                Text(verbatim: slice.requestCountText).font(.system(size: 11.5)).monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1).frame(width: 44, alignment: .trailing)
                if !isCompact {
                    Text(verbatim: slice.totalTokensText).font(.system(size: 11.5)).monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1).frame(width: 68, alignment: .trailing)
                }
                Text(verbatim: slice.costText).font(.system(size: 11.5, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).frame(width: 64, alignment: .trailing)
                VStack(alignment: .trailing, spacing: 3) {
                    Text(verbatim: slice.sharePctText).font(.system(size: 10.5, weight: .medium)).monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1)
                    usageShareBar(width: 60, fraction: hasPricedData ? slice.clampedShare : 0, accent: accent, isDark: isDark)
                }
                .frame(width: 66, alignment: .trailing)
            }
            .padding(.horizontal, 4).padding(.vertical, 7).frame(minHeight: 38)
        }
    }
}

// MARK: - Card 3 220pt Context Growth Chart (Zero GeometryReader / Zero Canvas)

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

    @State private var hoverController = UsageCoyoteHoverController()
    @State private var measuredPlotWidth: CGFloat = 600

    private static let plotHeight: CGFloat = 220
    private static let yAxisWidth: CGFloat = 44
    private static let inset: CGFloat = 10
    private static let threshold200K: Int64 = 200_000

    var body: some View {
        let thresholdFraction: CGFloat? = show200KLine ? CGFloat(min(max(Double(Self.threshold200K) / yMaxTokens, 0.0), 1.0)) : nil
        let plotSize = CGSize(width: measuredPlotWidth, height: Self.plotHeight)
        let plotW = max(1, plotSize.width - Self.inset * 2), plotH = max(1, plotSize.height - Self.inset * 2)
        let cardBG = HimalayaColor.cardSurface(isDark)
        let activeSnapshot = hoverController.activePointID.flatMap { id in steps.first(where: { $0.id == id }) }

        var linePts: [UsageSessionContextStepSnapshot] = []
        var normalDots: [UsageSessionContextStepSnapshot] = []
        var redDots: [UsageSessionContextStepSnapshot] = []
        var subDots: [UsageSessionContextStepSnapshot] = []
        var dimmedDots: [UsageSessionContextStepSnapshot] = []
        for pt in steps {
            if let filterID = selectedActorID {
                if pt.actorID == filterID {
                    linePts.append(pt)
                    if pt.usedAboveThreshold { redDots.append(pt) } else { normalDots.append(pt) }
                } else { dimmedDots.append(pt) }
            } else {
                if !pt.isSubagent { linePts.append(pt) }
                if pt.usedAboveThreshold { redDots.append(pt) }
                else if pt.isSubagent { subDots.append(pt) }
                else { normalDots.append(pt) }
            }
        }

        return VStack(alignment: .leading, spacing: 8) {
            readoutLine(activeStep: activeSnapshot?.step).frame(height: 18, alignment: .leading)
            if steps.isEmpty {
                Text(l10n.usageTrendEmptyLabel).font(.system(size: 11.5))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark)).frame(maxWidth: .infinity, minHeight: Self.plotHeight)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .trailing, spacing: 0) {
                        yAxisLabel(UsageViewModel.formatCompactTokens(Int64(yMaxTokens.rounded())))
                        Spacer(minLength: 0)
                        yAxisLabel(UsageViewModel.formatCompactTokens(Int64((yMaxTokens * 0.5).rounded())))
                        Spacer(minLength: 0)
                        yAxisLabel("0")
                    }
                    .frame(width: Self.yAxisWidth, height: Self.plotHeight, alignment: .trailing)

                    ZStack(alignment: .topLeading) {
                        UsageContextGridShape(inset: Self.inset)
                            .stroke(HimalayaColor.borderSubtle(isDark).opacity(0.65), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        if let tf = thresholdFraction {
                            UsageContextThresholdLineShape(fraction: tf, inset: Self.inset)
                                .stroke(HimalayaColor.statusRed(isDark).opacity(0.60), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            let lineY = round(Self.inset + (1.0 - tf) * plotH)
                            Text(verbatim: "200K").font(.system(size: 9.5, weight: .semibold)).monospacedDigit()
                                .foregroundStyle(HimalayaColor.statusRed(isDark).opacity(0.85)).padding(.horizontal, 4)
                                .background(cardBG.opacity(0.92), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                                .position(x: round(max(20, plotSize.width - 20)), y: round(max(10, lineY - 9))).allowsHitTesting(false)
                        }
                        if !dimmedDots.isEmpty { UsageContextDotsShape(points: dimmedDots, diameter: 4, inset: Self.inset).fill(Color.secondary.opacity(0.22)) }
                        if linePts.count >= 2 {
                            UsageContextPolylineShape(points: linePts, inset: Self.inset)
                                .stroke(accent, style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                        }
                        if !subDots.isEmpty {
                            UsageContextDotsShape(points: subDots, diameter: 4.5, inset: Self.inset)
                                .fill(HimalayaColor.textSecondary(isDark).opacity(isDark ? 0.65 : 0.55))
                        }
                        if !normalDots.isEmpty { UsageContextDotsShape(points: normalDots, diameter: 5, inset: Self.inset).fill(accent) }
                        if !redDots.isEmpty {
                            UsageContextDotsShape(points: redDots, diameter: 6.5, inset: Self.inset).fill(HimalayaColor.statusRed(isDark))
                            UsageContextDotsShape(points: redDots, diameter: 6.5, inset: Self.inset).stroke(cardBG, lineWidth: 1)
                        }
                        if let active = activeSnapshot, measuredPlotWidth > 0 {
                            ZStack {
                                Circle().strokeBorder(cardBG, lineWidth: 1.5).frame(width: 10, height: 10)
                                Circle().strokeBorder(accent, lineWidth: 2).frame(width: 14, height: 14)
                            }
                            .position(x: round(Self.inset + active.nx * plotW), y: round(Self.inset + (1.0 - active.ny) * plotH))
                            .allowsHitTesting(false)
                        }
                    }
                    .frame(maxWidth: .infinity).frame(height: Self.plotHeight)
                    .usageObserveWidth { if abs(measuredPlotWidth - $0) >= 0.5 { measuredPlotWidth = $0 } }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let loc): sendHover(.pointerHovered(nearestID: nearestStepPoint(to: loc, in: plotSize)?.id))
                        case .ended: sendHover(.pointerExited)
                        }
                    }
                    .gesture(SpatialTapGesture().onEnded { value in
                        if let hit = nearestStepPoint(to: value.location, in: plotSize) { sendHover(.pointTapped(pointID: hit.id)) }
                    })
                }
            }
            Text(verbatim: footerText).font(.system(size: 11)).monospacedDigit()
                .foregroundStyle(longContextRequestCount > 0 ? HimalayaColor.statusRed(isDark) : HimalayaColor.textTertiary(isDark)).lineLimit(1)
        }
        .onChange(of: selectedActorID) { _, _ in hoverController.reset() }
        .onDisappear { hoverController.reset() }
    }

    private func sendHover(_ event: UsageScatterInteractionMachine.Event) {
        hoverController.send(event, graceMs: PopoverHoverPhase.hoverCloseGraceMs) { pointID in
            if let pt = steps.first(where: { $0.id == pointID }) { HimalayaHaptics.tap(); onCopyStepSummary(pt.step) }
        }
    }

    private func yAxisLabel(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 10)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark))
    }

    private var footerText: String {
        if longContextRequestCount > 0 {
            return l10n.usageSessionSheetLongContextFooter(count: longContextRequestCount, firstStep: firstLongContextStepIndex ?? 1)
        }
        if maxPromptTokens > Self.threshold200K {
            return l10n.usageSessionSheetAbove200KFlatRateFooter(peak: UsageViewModel.formatCompactTokens(maxPromptTokens))
        }
        return l10n.usageSessionSheetNoLongContextFooter
    }

    @ViewBuilder
    private func readoutLine(activeStep: UsageSessionStepPoint?) -> some View {
        if let step = activeStep {
            let role = step.isSubagent ? "[\(step.agentName ?? l10n.usageSessionSheetSubagentCost)]" : l10n.usageSessionSheetMainAgentLabel
            let prompt = UsageViewModel.formatCompactTokens(step.totalPromptTokens)
            let out = l10n.usageSessionSheetOutputShort(UsageViewModel.formatCompactTokens(step.outputTokens))
            let cost = hasPricedData ? UsageViewModel.formatCostUSD(step.costUSD) : "—"
            let cache = l10n.usageScatterCacheShort(UsageViewModel.formatWholePercent(step.cacheHitRate))
            HStack(spacing: 4) {
                Text(verbatim: "#\(step.stepIndex) · \(role) · Prompt \(prompt) · \(out) · \(cost) · \(cache)")
                    .font(.system(size: 11, weight: .medium)).monospacedDigit()
                    .foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).truncationMode(.tail)
                if step.usedAboveThreshold {
                    Text(verbatim: "· >200K").font(.system(size: 11, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(HimalayaColor.statusRed(isDark)).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                }
            }
        } else {
            Text(l10n.usageSessionSheetContextReadoutIdle).font(.system(size: 11)).foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
        }
    }

    private func nearestStepPoint(to location: CGPoint, in size: CGSize) -> UsageSessionContextStepSnapshot? {
        guard !steps.isEmpty, size.width > 1, size.height > 1 else { return nil }
        let plotW = max(1, size.width - Self.inset * 2), plotH = max(1, size.height - Self.inset * 2)
        var best: UsageSessionContextStepSnapshot? = nil, bestDist = CGFloat.greatestFiniteMagnitude
        for pt in steps {
            if let filterID = selectedActorID, pt.actorID != filterID { continue }
            let d = hypot(location.x - round(Self.inset + pt.nx * plotW), location.y - round(Self.inset + (1.0 - pt.ny) * plotH))
            if d <= 24 && d < bestDist { bestDist = d; best = pt }
        }
        return best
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

    nonisolated init(row: UsageSessionDetailSubagentRowSnapshot, isCompact: Bool, filterHelp: String, accent: Color, isDark: Bool, onToggleActor: @escaping @MainActor @Sendable (String?) -> Void) {
        self.row = row; self.isCompact = isCompact; self.filterHelp = filterHelp; self.accent = accent; self.isDark = isDark; self.onToggleActor = onToggleActor
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.isCompact == rhs.isCompact && lhs.filterHelp == rhs.filterHelp && lhs.isDark == rhs.isDark
    }

    var body: some View {
        let rowData = row, compact = isCompact, dark = isDark, tint = accent, toggle = onToggleActor
        let indent = CGFloat(row.clampedIndentLevel * 12)
        VStack(alignment: .leading, spacing: 0) {
            if row.showTopDivider { HimalayaRowDivider() }
            UsageAtelierInteractiveButton(
                shape: RoundedRectangle(cornerRadius: 6, style: .continuous), minHitHeight: 44,
                horizontalPadding: 8, verticalPadding: 6, fillWidth: true, haptic: .snap, isSelected: row.isSelected,
                background: { rowData.isSelected ? tint.opacity(dark ? 0.16 : 0.10) : ($0 ? HimalayaColor.hoverNeutral(dark) : .clear) },
                action: { toggle(rowData.isSelected ? nil : rowData.conversationID) }
            ) { _ in
                HStack(spacing: 6) {
                    if rowData.isSelected { Capsule(style: .circular).fill(tint).frame(width: 2.5, height: 18) }
                    if compact {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: rowData.agentName).font(.system(size: 12.5, weight: rowData.isSelected ? .semibold : .medium))
                                .foregroundStyle(HimalayaColor.textPrimary(dark)).lineLimit(1).truncationMode(.tail)
                            Text(verbatim: "\(rowData.requestCountText) req · ctx \(rowData.peakContextText)")
                                .font(.system(size: 10.5)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(dark)).lineLimit(1)
                        }
                        .padding(.leading, indent).frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)
                        VStack(alignment: .trailing, spacing: 3) {
                            Text(verbatim: rowData.costText).font(.system(size: 12, weight: .semibold)).monospacedDigit()
                                .foregroundStyle(HimalayaColor.textPrimary(dark)).lineLimit(1)
                            usageShareBar(width: 56, fraction: rowData.costShareFraction, accent: tint, isDark: dark)
                        }
                        .frame(width: 76, alignment: .trailing)
                    } else {
                        Text(verbatim: rowData.agentName).font(.system(size: 12.5, weight: rowData.isSelected ? .semibold : .medium))
                            .foregroundStyle(HimalayaColor.textPrimary(dark)).lineLimit(1).truncationMode(.tail)
                            .padding(.leading, indent).frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)
                        Text(verbatim: rowData.requestCountText).font(.system(size: 11.5)).monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(dark)).lineLimit(1).frame(width: 56, alignment: .trailing)
                        Text(verbatim: rowData.peakContextText).font(.system(size: 11.5)).monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(dark)).lineLimit(1).frame(width: 68, alignment: .trailing)
                        Text(verbatim: rowData.costText).font(.system(size: 11.5, weight: .semibold)).monospacedDigit()
                            .foregroundStyle(HimalayaColor.textPrimary(dark)).lineLimit(1).frame(width: 72, alignment: .trailing)
                        VStack(alignment: .trailing, spacing: 3) {
                            Text(verbatim: rowData.sharePctText).font(.system(size: 10.5, weight: .medium)).monospacedDigit()
                                .foregroundStyle(HimalayaColor.textSecondary(dark)).lineLimit(1)
                            usageShareBar(width: 56, fraction: rowData.costShareFraction, accent: tint, isDark: dark)
                        }
                        .frame(width: 68, alignment: .trailing)
                    }
                }
            }
            .help(filterHelp).accessibilityLabel("\(row.agentName), \(row.costText)")
        }
    }
}

// MARK: - Card 5 Expandable Top Step Row

private struct UsageSessionTopStepRowView: View {
    let row: UsageSessionTopStepRowSnapshot
    let isExpanded, isCopyConfirmed, isCompact: Bool
    let expandHelp: String
    let l10n: L10n
    let isDark: Bool
    let onToggleExpand: @MainActor @Sendable (String) -> Void
    let onCopyStepSummary: @MainActor @Sendable (UsageSessionStepPoint) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated init(
        row: UsageSessionTopStepRowSnapshot, isExpanded: Bool, isCopyConfirmed: Bool, isCompact: Bool,
        expandHelp: String, l10n: L10n, isDark: Bool,
        onToggleExpand: @escaping @MainActor @Sendable (String) -> Void,
        onCopyStepSummary: @escaping @MainActor @Sendable (UsageSessionStepPoint) -> Void
    ) {
        self.row = row; self.isExpanded = isExpanded; self.isCopyConfirmed = isCopyConfirmed; self.isCompact = isCompact
        self.expandHelp = expandHelp; self.l10n = l10n; self.isDark = isDark
        self.onToggleExpand = onToggleExpand; self.onCopyStepSummary = onCopyStepSummary
    }

    var body: some View {
        let rowData = row, dark = isDark, compact = isCompact, expanded = isExpanded
        let toggle = onToggleExpand, motionReduced = reduceMotion

        VStack(alignment: .leading, spacing: 0) {
            if row.showTopDivider { HimalayaRowDivider() }
            UsageAtelierInteractiveButton(
                shape: RoundedRectangle(cornerRadius: 6, style: .continuous), minHitHeight: 44,
                horizontalPadding: 6, verticalPadding: 6, fillWidth: true, haptic: .snap,
                background: { $0 ? HimalayaColor.hoverNeutral(dark) : .clear }, action: { toggle(rowData.id) }
            ) { _ in
                HStack(spacing: 8) {
                    Text(verbatim: "#\(rowData.stepIndex)").font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(HimalayaColor.textSecondary(dark)).frame(width: 34, alignment: .leading)
                    if compact {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                actorPill(rowData, dark)
                                Text(verbatim: rowData.modelDisplayName).font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(HimalayaColor.textPrimary(dark)).lineLimit(1).truncationMode(.tail)
                            }
                            Text(verbatim: "Prompt \(rowData.promptTokensText) · Out \(rowData.outputTokensText)")
                                .font(.system(size: 10.5)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(dark)).lineLimit(1)
                        }
                        .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)
                    } else {
                        actorPill(rowData, dark).frame(maxWidth: 120, alignment: .leading)
                        HStack(spacing: 5) {
                            Text(verbatim: rowData.modelDisplayName).font(.system(size: 12, weight: .medium))
                                .foregroundStyle(HimalayaColor.textPrimary(dark)).lineLimit(1).truncationMode(.tail)
                            if let effort = rowData.effortLabel {
                                Text(verbatim: "· \(effort)").font(.system(size: 11)).foregroundStyle(HimalayaColor.textTertiary(dark))
                                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)
                        Text(verbatim: "\(rowData.promptTokensText) / \(rowData.outputTokensText)").font(.system(size: 11.5)).monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(dark)).lineLimit(1).frame(width: 108, alignment: .trailing)
                    }
                    HStack(spacing: 5) {
                        if rowData.usedAboveThreshold { Circle().fill(HimalayaColor.statusRed(dark)).frame(width: 6, height: 6) }
                        Text(verbatim: rowData.costText).font(.system(size: 12, weight: .semibold)).monospacedDigit()
                            .foregroundStyle(HimalayaColor.textPrimary(dark)).lineLimit(1)
                    }
                    .frame(width: 72, alignment: .trailing)
                    HimalayaIcon("chevron.right", size: 10).foregroundStyle(HimalayaColor.textTertiary(dark))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .animation(HimalayaMotion.fast(reduceMotion: motionReduced), value: expanded)
                        .frame(width: 14, alignment: .center)
                }
            }
            .help(expandHelp)
            .accessibilityLabel("#\(row.stepIndex) \(row.actorLabel) \(row.modelDisplayName) \(row.costText)")

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    UsageCostAnatomyBarView(anatomy: row.miniAnatomy, height: 6, isDark: isDark)
                    let speedFirstTokenValue = l10n.usageSessionDetailStepSpeedFirstTokenValue(speed: row.primarySpeedText, ttft: row.ttftText)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), spacing: 10, alignment: .leading)], alignment: .leading, spacing: 6) {
                        inlinePair(l10n.usageCostAnatomyFreshInput, row.freshInputTokensText)
                        inlinePair(l10n.usageCostAnatomyCacheRead, row.cacheReadTokensText)
                        inlinePair(l10n.usageCostAnatomyCacheWrite, row.cacheWriteTokensText)
                        inlinePair(l10n.usageDetailOutput, row.outputDetailTokensText)
                        if let thinking = row.thinkingTokensText { inlinePair(l10n.usageDetailThinking, thinking) }
                        inlinePair(l10n.usageSessionDetailStepSpeedFirstTokenLabel, speedFirstTokenValue)
                    }
                    HStack(spacing: 10) {
                        Text(verbatim: "\(row.timestampText) · \(l10n.usageScatterCacheShort(row.cacheHitText))")
                            .font(.system(size: 11)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1).truncationMode(.tail)
                        if row.usedAboveThreshold { HimalayaBadge(">200K", tone: .red) }
                        Spacer(minLength: 8)
                        HimalayaSecondaryButton(l10n.usageSessionDetailCopyStepButton, systemImage: "doc.on.doc", isConfirmed: isCopyConfirmed) {
                            onCopyStepSummary(row.step)
                        }
                    }
                }
                .padding(12)
                .background(HimalayaColor.inputSurface(isDark), in: RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous))
                .padding(.horizontal, 6).padding(.bottom, 8)
            }
        }
    }

    private func actorPill(_ r: UsageSessionTopStepRowSnapshot, _ dark: Bool) -> some View {
        Text(verbatim: r.actorLabel).font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(r.isSubagent ? HimalayaColor.textSecondary(dark) : HimalayaColor.textPrimary(dark))
            .lineLimit(1).truncationMode(.tail).padding(.horizontal, 6).padding(.vertical, 2)
            .background(HimalayaColor.inputSurface(dark), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private func inlinePair(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: label).font(.system(size: 10, weight: .medium)).foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
            Text(verbatim: value).font(.system(size: 11.5, weight: .semibold)).monospacedDigit()
                .foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).textSelection(.enabled)
        }
    }
}

// MARK: - DisplayLink-Safe Nonisolated Context Chart Shapes

private struct UsageContextGridShape: Shape {
    let inset: CGFloat
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path(); guard rect.width > 0, rect.height > 0 else { return path }
        let plotH = max(1, rect.height - inset * 2)
        for f: CGFloat in [0.0, 0.5, 1.0] {
            let y = round(rect.minY + inset + f * plotH) + 0.5
            path.move(to: CGPoint(x: rect.minX, y: y)); path.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        return path
    }
}

private struct UsageContextThresholdLineShape: Shape {
    let fraction, inset: CGFloat
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path(); guard rect.width > 0, rect.height > 0 else { return path }
        let y = round(rect.minY + inset + (1.0 - fraction) * max(1, rect.height - inset * 2)) + 0.5
        path.move(to: CGPoint(x: rect.minX, y: y)); path.addLine(to: CGPoint(x: rect.maxX, y: y))
        return path
    }
}

private struct UsageContextPolylineShape: Shape {
    let points: [UsageSessionContextStepSnapshot]; let inset: CGFloat
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path(); guard points.count >= 2, rect.width > 0, rect.height > 0 else { return path }
        let plotW = max(1, rect.width - inset * 2), plotH = max(1, rect.height - inset * 2)
        for (i, pt) in points.enumerated() {
            let p = CGPoint(x: round(rect.minX + inset + pt.nx * plotW), y: round(rect.minY + inset + (1.0 - pt.ny) * plotH))
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        return path
    }
}

private struct UsageContextDotsShape: Shape {
    let points: [UsageSessionContextStepSnapshot]; let diameter, inset: CGFloat
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path(); guard !points.isEmpty, rect.width > 0, rect.height > 0 else { return path }
        let plotW = max(1, rect.width - inset * 2), plotH = max(1, rect.height - inset * 2)
        let d = round(diameter), r = d * 0.5
        for pt in points {
            path.addEllipse(in: CGRect(x: round(rect.minX + inset + pt.nx * plotW) - r, y: round(rect.minY + inset + (1.0 - pt.ny) * plotH) - r, width: d, height: d))
        }
        return path
    }
}

internal struct UsageSessionActorChipPartition: Sendable, Equatable {
    let visible: [UsageSessionActorChipSnapshot]
    let overflow: [UsageSessionActorChipSnapshot]

    /// Partitions `[All, Main, subagent_1, subagent_2, ...]` so the primary bar shows at most
    /// `2 + maxInlineSubagents` chips (`All` + `Main` + Top N highest-cost subagents).
    /// When the active selection falls in the overflow tail, it is dynamically promoted into the
    /// last visible slot so the active filter always stays visible.
    nonisolated static func partition(
        _ chips: [UsageSessionActorChipSnapshot],
        maxInlineSubagents: Int = 4
    ) -> UsageSessionActorChipPartition {
        let baseLimit = 2 + max(0, maxInlineSubagents)
        guard chips.count > baseLimit else {
            return UsageSessionActorChipPartition(visible: chips, overflow: [])
        }
        var visible = Array(chips.prefix(baseLimit))
        var overflow = Array(chips.dropFirst(baseLimit))
        if let selectedOverflowIndex = overflow.firstIndex(where: \.isSelected),
           maxInlineSubagents > 0
        {
            let promoted = overflow.remove(at: selectedOverflowIndex)
            let displaced = visible.removeLast()
            visible.append(promoted)
            overflow.insert(displaced, at: 0)
        }
        return UsageSessionActorChipPartition(visible: visible, overflow: overflow)
    }
}
