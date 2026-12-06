import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Atelier embedded Activity Rhythm content (2×2 switcher: `[成本 | Tokens]` × `[按小时(7×12) | 按日(12周)]`)
/// backed by `viewModel.historicalRhythmSnapshot(metric:l10n:)` (C3 Scheme A full-history rhythm + click drill-down).
internal struct UsageActivityHeatmapContentView: View {
    @Bindable var viewModel: UsageViewModel
    let l10n: L10n
    let showBurnRateBadge: Bool

    init(
        viewModel: UsageViewModel,
        l10n: L10n,
        showBurnRateBadge: Bool = false
    ) {
        self.viewModel = viewModel
        self.l10n = l10n
        self.showBurnRateBadge = showBurnRateBadge
    }

    var body: some View {
        let metric = viewModel.heatmapMetric
        let rhythmSnapshot = viewModel.historicalRhythmSnapshot(metric: metric, l10n: l10n)
        let unpricedMetadata = Self.extractUnpricedMetadata(from: viewModel.historicalRhythm, mode: viewModel.activityViewMode)

        UsageActivityHeatmapCardBody(
            snapshot: rhythmSnapshot,
            partialAmberCoords: metric == .cost ? unpricedMetadata.partialAmberCoords : [],
            unpricedCountByID: unpricedMetadata.unpricedCountByID,
            metric: $viewModel.heatmapMetric,
            mode: $viewModel.activityViewMode,
            dataRevision: viewModel.rowDataRevision,
            showBurnRateBadge: showBurnRateBadge,
            isCopyConfirmed: viewModel.isCopyConfirmed(.copyActivityCell),
            l10n: l10n,
            onDrillCell: { filter in
                viewModel.drillIntoHeatmapCell(filter)
            },
            onCopyCellSummary: { summary in
                viewModel.copyActivityCellSummary(summary, l10n: l10n)
            }
        )
    }

    private struct UnpricedCellMetadata {
        let partialAmberCoords: [UsageHeatmapGridCoord]
        let unpricedCountByID: [String: Int]
    }

    private static func extractUnpricedMetadata(
        from rhythm: UsageHistoricalRhythmSnapshot,
        mode: UsageActivityViewMode
    ) -> UnpricedCellMetadata {
        var partial: [UsageHeatmapGridCoord] = []
        var counts: [String: Int] = [:]

        switch mode {
        case .weekdayHour:
            for cell in rhythm.weekdayHourPairs where cell.unpricedRequestCount > 0 {
                counts[cell.id] = cell.unpricedRequestCount
                if !cell.isUnpricedOnly {
                    partial.append(UsageHeatmapGridCoord(col: cell.hourPairStart / 2, row: cell.weekdayIndex))
                }
            }
        case .calendar24Weeks:
            for cell in rhythm.calendar12Weeks where cell.unpricedRequestCount > 0 {
                counts[cell.id] = cell.unpricedRequestCount
                if !cell.isUnpricedOnly {
                    partial.append(UsageHeatmapGridCoord(col: cell.weekIndex, row: cell.weekdayIndex))
                }
            }
        }
        return UnpricedCellMetadata(partialAmberCoords: partial, unpricedCountByID: counts)
    }
}

/// Backward-compatible standalone section wrapper for legacy `UsageModuleView` call sites
/// prior to Step 2.D final assembly.
internal struct UsageActivityHeatmapSectionView: View {
    @Bindable var viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(l10n.usageSectionActivityRhythm)

            ConcentricCard {
                UsageActivityHeatmapContentView(
                    viewModel: viewModel,
                    l10n: l10n,
                    showBurnRateBadge: true
                )
            }
        }
    }
}

/// C4 Scheme A live rolling 5-hour burn pill (`实时 5h · N 次 · $X` + optional `>P90` badge).
/// Strictly fail-closed: `windowCostUSD == nil` displays `—（未定价）`, and `>P90` badge appears
/// ONLY when `burnRateDetail.isAboveP90Cost == true`.
internal struct UsageLive5hBurnPillView: View {
    let burnRateState: UsageBurnRateState
    let burnRateDetail: UsageBurnRateDetail
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark

        switch burnRateState {
        case .unavailable:
            Text(l10n.usageBurnRateUnavailable)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .help(l10n.usageBurnRateWindowHelp(observedWindows: 0, p90Tokens: nil))

        case .quiet(let historicalP90, let windowCount):
            let p90Text = historicalP90.map { UsageViewModel.formatCompactTokens($0) }
            Text(verbatim: l10n.usageBurnRateQuiet(p90Tokens: p90Text))
                .font(.system(size: 11, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .truncationMode(.tail)
                .help(l10n.usageBurnRateWindowHelp(observedWindows: windowCount, p90Tokens: p90Text))

        case .active(_, _, let requestCount, _, _, let baseline):
            let requestsText = UsageViewModel.formatExactInteger(Int64(requestCount))
            let costOrDash: String = if let windowCost = burnRateDetail.windowCostUSD {
                UsageViewModel.formatCostUSD(windowCost)
            } else {
                l10n.usageHeatmapUnpricedCellValue
            }
            let summaryText = l10n.usageBurnRateLive5hSummary(
                requests: requestsText,
                costOrDash: costOrDash,
                isLivePrefix: true,
                isAboveP90: false
            )
            let isUnpricedCost = burnRateDetail.windowCostUSD == nil
            let showAboveP90 = burnRateDetail.isAboveP90Cost
            let tooltipText = buildTooltip(baseline: baseline)

            HStack(spacing: 6) {
                Text(verbatim: summaryText)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(
                        isUnpricedCost
                            ? HimalayaColor.statusAmber(isDark)
                            : HimalayaColor.textSecondary(isDark)
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)

                if showAboveP90 {
                    HimalayaBadge(l10n.usageBurnRateAboveP90Badge, tone: .amber, monospaced: true)
                }
            }
            .help(tooltipText)
        }
    }

    private func buildTooltip(baseline: UsageBurnRateBaseline) -> String {
        switch baseline {
        case .insufficientHistory(let observed):
            return l10n.usageBurnRateWindowHelp(observedWindows: observed, p90Tokens: nil)
        case .calibrated(let p90Tokens, let peakTokens, _, _):
            return l10n.usageBurnRateCalibratedHelp(
                p90Tokens: UsageViewModel.formatCompactTokens(p90Tokens),
                peakTokens: UsageViewModel.formatCompactTokens(peakTokens)
            )
        }
    }
}

/// Leaf heatmap view isolating 120Hz hover & selection strictly inside local `@State`
/// (`UsageScatterInteractionMachine`, 120ms Coyote time) and unified 900ms `UsageHitstopTarget` copy feedback.
private struct UsageActivityHeatmapCardBody: View {
    let snapshot: UsageHistoricalRhythmViewSnapshot
    let partialAmberCoords: [UsageHeatmapGridCoord]
    let unpricedCountByID: [String: Int]
    @Binding var metric: UsageHeatmapMetric
    @Binding var mode: UsageActivityViewMode
    let dataRevision: UInt64
    let showBurnRateBadge: Bool
    let isCopyConfirmed: Bool
    let l10n: L10n
    let onDrillCell: @MainActor (UsageHeatmapDrillFilter) -> Void
    let onCopyCellSummary: @MainActor (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var rowLayout: UsageCompactRowLayoutMachine = .unmeasured
    @State private var interaction: UsageScatterInteractionMachine = UsageScatterInteractionMachine()
    @State private var graceTimerTask: Task<Void, Never>? = nil
    @State private var gridOpacity: Double = 1.0
    @State private var measuredGridWidth: CGFloat = 0

    private var activeCell: UsageHistoricalRhythmCellReadout? {
        guard let activeID = interaction.activePointID else { return nil }
        return snapshot.readout(for: mode, id: activeID)
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let modeLabel = l10n.usageHeatmapModeShortLabel(mode)
        let activeCount: Int = switch mode {
        case .weekdayHour:
            snapshot.matrixReadoutsByID.values.reduce(0) { $0 + ($1.isActive ? 1 : 0) }
        case .calendar24Weeks:
            snapshot.calendarActiveDays
        }

        VStack(alignment: .leading, spacing: 12) {
            controlsBar(isDark: isDark)

            readoutBar(isDark: isDark)

            if !snapshot.hasAnyTimestampedData {
                VStack {
                    Spacer(minLength: 0)
                    HimalayaEmptyStateView(
                        kind: .initial,
                        title: l10n.usageActivityEmptyNoData
                    ) {
                        UsageModuleMark(size: 20, isSelected: false)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 152)
            } else {
                heatmapGridSection(isDark: isDark)
                    .opacity(gridOpacity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(
                        l10n.usageActivityAccessibilitySummary(
                            modeLabel: modeLabel,
                            activeCount: activeCount
                        )
                    )

                footerRow(isDark: isDark)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.clear
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    guard width.isFinite, width > 0 else { return }
                    let nextRow = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
                    if rowLayout != nextRow {
                        rowLayout = nextRow
                    }
                }
        )
        .onChange(of: mode) { _, _ in
            handleGridSwitchAnimation()
        }
        .onChange(of: metric) { _, _ in
            handleGridSwitchAnimation()
        }
        .onChange(of: dataRevision) { _, _ in
            let validIDs: Set<String> = switch mode {
            case .weekdayHour: Set(snapshot.matrixReadoutsByID.keys)
            case .calendar24Weeks: Set(snapshot.calendarReadoutsByID.keys)
            }
            applyInteractionEvent(.reconcilePoints(validIDs: validIDs))
        }
        .onKeyPress(.escape) {
            guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(),
                  interaction.selectedPointID != nil else {
                return .ignored
            }
            applyInteractionEvent(.clearSelection)
            return .handled
        }
        .onDisappear {
            graceTimerTask?.cancel()
            graceTimerTask = nil
        }
    }

    private func handleGridSwitchAnimation() {
        applyInteractionEvent(.reset)
        guard !reduceMotion else { return }
        gridOpacity = 0.25
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
            gridOpacity = 1.0
        }
    }

    // MARK: - Explicit FSM Effect Runner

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
            case .openTarget(let cellID):
                if let cell = snapshot.readout(for: mode, id: cellID), cell.isActive {
                    HimalayaHaptics.snap()
                    onDrillCell(cell.drillFilter)
                }
            }
        }
    }

    // MARK: - 2×2 Switcher Bar (`[成本 | Tokens]` × `[按小时 | 按日]` + 「历史节律」)

    @ViewBuilder
    private func controlsBar(isDark: Bool) -> some View {
        let metricOptions: [HimalayaSegmentedOption<UsageHeatmapMetric>] = [
            HimalayaSegmentedOption(.cost, title: l10n.usageHeatmapMetricShortLabel(.cost)),
            HimalayaSegmentedOption(.tokens, title: l10n.usageHeatmapMetricShortLabel(.tokens))
        ]
        let modeOptions: [HimalayaSegmentedOption<UsageActivityViewMode>] = [
            HimalayaSegmentedOption(.weekdayHour, title: l10n.usageHeatmapModeShortLabel(.weekdayHour)),
            HimalayaSegmentedOption(.calendar24Weeks, title: l10n.usageHeatmapModeShortLabel(.calendar24Weeks))
        ]

        let switchers = HStack(spacing: 8) {
            HimalayaSegmentedControl(options: metricOptions, selection: $metric)
            HimalayaSegmentedControl(options: modeOptions, selection: $mode)
        }

        let trailingMeta = HStack(spacing: 6) {
            Text(l10n.usageHeatmapHistoricalRhythmBadge)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    HimalayaColor.segmentedTrack(isDark),
                    in: Capsule(style: .circular)
                )
                .help(l10n.usageHeatmapHistoricalRhythmHelp)

            HimalayaHelpPopoverTrigger(
                accessibilityLabel: l10n.usageActivityHelpTitle,
                helpText: l10n.usageActivityHelpTitle,
                arrowEdge: .bottom,
                preferDarkPopover: true
            ) {
                UsageActivityHelpPopoverCard(l10n: l10n, accent: theme.accent)
            }
        }

        if rowLayout.isCompact {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    switchers
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    if showBurnRateBadge {
                        UsageLive5hBurnPillView(
                            burnRateState: snapshot.burnRateState,
                            burnRateDetail: snapshot.burnRateDetail,
                            l10n: l10n
                        )
                    }
                    Spacer(minLength: 0)
                    trailingMeta
                }
            }
        } else {
            HStack(alignment: .center, spacing: 8) {
                switchers
                Spacer(minLength: 6)
                if showBurnRateBadge {
                    UsageLive5hBurnPillView(
                        burnRateState: snapshot.burnRateState,
                        burnRateDetail: snapshot.burnRateDetail,
                        l10n: l10n
                    )
                }
                trailingMeta
            }
        }
    }

    // MARK: - Fixed-Height 36pt Readout Bar (Zero CLS, Fail-Closed Unpriced Callout)

    @ViewBuilder
    private func readoutBar(isDark: Bool) -> some View {
        HStack(alignment: .center, spacing: 8) {
            if let cell = activeCell {
                let unpricedCount = unpricedCountByID[cell.id] ?? 0
                let showUnpricedCallout = snapshot.metric == .cost && unpricedCount > 0

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: cell.primaryTitle)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if cell.isUnpricedOnly && snapshot.metric == .cost {
                            Text(l10n.usageHeatmapUnpricedCellValue)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(HimalayaColor.statusAmber(isDark))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }

                        if cell.isActive {
                            Text(l10n.usageHeatmapClickDrillHint)
                                .font(.system(size: 10.5, weight: .regular))
                                .foregroundStyle(theme.accent)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }

                    HStack(spacing: 5) {
                        Text(verbatim: cell.detailLine)
                            .font(.system(size: 11, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(
                                cell.isActive
                                    ? HimalayaColor.textSecondary(isDark)
                                    : HimalayaColor.textTertiary(isDark)
                            )
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if showUnpricedCallout {
                            Text(verbatim: "· \(l10n.usageHabitUnpricedCountMeta(unpricedCount))")
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.statusAmber(isDark))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if cell.isActive {
                    HimalayaIconButton(
                        systemImage: isCopyConfirmed ? "checkmark" : "doc.on.doc",
                        helpText: isCopyConfirmed ? l10n.usageHitstopCopiedShort : l10n.usageActivityCopyCellHelp
                    ) {
                        onCopyCellSummary(cell.copySummary)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n.usageActivityIdlePrompt)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)

                    Text(verbatim: " ")
                        .font(.system(size: 11, weight: .regular))
                        .lineLimit(1)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(height: 36, alignment: .leading)
    }

    // MARK: - 12×7 Nonisolated Path Heatmap Grid + O(1) Arithmetic Hit-Test

    @ViewBuilder
    private func heatmapGridSection(isDark: Bool) -> some View {
        let isCompact = rowLayout.isCompact
        let yLabelWidth: CGFloat = isCompact ? 18 : 24
        let gap: CGFloat = isCompact ? 3 : 4
        let cellHeight: CGFloat = isCompact ? 16 : 19
        let rowsCount = UsageHistoricalRhythmViewSnapshot.weekdayRowCount
        let colsCount = mode == .weekdayHour
            ? UsageHistoricalRhythmViewSnapshot.pairMatrixColumnCount
            : UsageHistoricalRhythmViewSnapshot.calendarWeekCount
        let totalHeight = CGFloat(rowsCount) * cellHeight + CGFloat(rowsCount - 1) * gap
        let gridSize = CGSize(width: measuredGridWidth, height: totalHeight)

        HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .trailing, spacing: gap) {
                ForEach(0..<7, id: \.self) { @Sendable dayIdx in
                    UsageHeatmapWeekdayLabel(
                        text: l10n.usageActivityWeekdayShort(dayIdx),
                        height: cellHeight,
                        width: yLabelWidth,
                        isDark: isDark
                    )
                }
            }
            .frame(width: yLabelWidth, height: totalHeight)

            VStack(alignment: .leading, spacing: 6) {
                heatmapShapeLayers(
                    cols: colsCount,
                    rows: rowsCount,
                    gap: gap,
                    gridSize: gridSize,
                    isDark: isDark
                )
                .frame(maxWidth: .infinity, minHeight: totalHeight, maxHeight: totalHeight, alignment: .topLeading)

                xAxisFooterLabels(isDark: isDark)
                    .frame(maxWidth: .infinity, minHeight: 14, maxHeight: 14, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(
                Color.clear
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.width
                    } action: { width in
                        guard width.isFinite, width > 0 else { return }
                        if abs(measuredGridWidth - width) >= 0.5 {
                            measuredGridWidth = width
                        }
                    }
            )
        }
    }

    private func heatmapShapeLayers(
        cols: Int,
        rows: Int,
        gap: CGFloat,
        gridSize: CGSize,
        isDark: Bool
    ) -> some View {
        let emptyCoords = mode == .weekdayHour ? snapshot.matrixEmpty : snapshot.calendarEmpty
        let outsideEmpty = mode == .weekdayHour ? snapshot.matrixOutsideWindowEmpty : snapshot.calendarOutsideWindowEmpty
        let b1 = mode == .weekdayHour ? snapshot.matrixBucket1 : snapshot.calendarBucket1
        let b2 = mode == .weekdayHour ? snapshot.matrixBucket2 : snapshot.calendarBucket2
        let b3 = mode == .weekdayHour ? snapshot.matrixBucket3 : snapshot.calendarBucket3
        let b4 = mode == .weekdayHour ? snapshot.matrixBucket4 : snapshot.calendarBucket4
        let unpricedAmber = mode == .weekdayHour ? snapshot.matrixUnpricedAmber : snapshot.calendarUnpricedAmber
        let cornerRadius: CGFloat = 3.5
        let active = activeCell

        let emptyFill = Color.primary.opacity(isDark ? 0.08 : 0.065)
        let outsideEmptyFill = Color.primary.opacity(isDark ? 0.045 : 0.04)
        let outsideStroke = Color.primary.opacity(isDark ? 0.11 : 0.09)
        let activeOpacity1: Double = isDark ? 0.34 : 0.28
        let activeOpacity2: Double = isDark ? 0.56 : 0.50
        let activeOpacity3: Double = isDark ? 0.78 : 0.74
        let activeOpacity4: Double = 0.98
        let lightActiveBorder = Color.primary.opacity(0.06)
        let amberColor = HimalayaColor.statusAmber(isDark)

        let cellW = max(1, (gridSize.width - CGFloat(cols - 1) * gap) / CGFloat(cols))
        let cellH = max(1, (gridSize.height - CGFloat(rows - 1) * gap) / CGFloat(rows))

        return ZStack(alignment: .topLeading) {
            // Layer 0a: Empty cells inside selected window
            if !emptyCoords.isEmpty {
                UsageHeatmapCellsShape(coords: emptyCoords, cols: cols, rows: rows, gap: gap, cornerRadius: cornerRadius)
                    .fill(emptyFill)
            }

            // Layer 0b: Empty historical cells outside selected window
            if !outsideEmpty.isEmpty {
                UsageHeatmapCellsShape(coords: outsideEmpty, cols: cols, rows: rows, gap: gap, cornerRadius: cornerRadius)
                    .fill(outsideEmptyFill)
                UsageHeatmapCellsShape(
                    coords: outsideEmpty,
                    cols: cols,
                    rows: rows,
                    gap: gap,
                    cornerRadius: cornerRadius,
                    inset: 0.5
                )
                .stroke(outsideStroke, style: StrokeStyle(lineWidth: 0.75))
            }

            // Layers 1-4: Relative intensity buckets (cost or tokens)
            if !b1.isEmpty {
                UsageHeatmapCellsShape(coords: b1, cols: cols, rows: rows, gap: gap, cornerRadius: cornerRadius)
                    .fill(theme.accent.opacity(activeOpacity1))
                if !isDark {
                    UsageHeatmapCellsShape(coords: b1, cols: cols, rows: rows, gap: gap, cornerRadius: cornerRadius, inset: 0.25)
                        .stroke(lightActiveBorder, lineWidth: 0.5)
                }
            }
            if !b2.isEmpty {
                UsageHeatmapCellsShape(coords: b2, cols: cols, rows: rows, gap: gap, cornerRadius: cornerRadius)
                    .fill(theme.accent.opacity(activeOpacity2))
                if !isDark {
                    UsageHeatmapCellsShape(coords: b2, cols: cols, rows: rows, gap: gap, cornerRadius: cornerRadius, inset: 0.25)
                        .stroke(lightActiveBorder, lineWidth: 0.5)
                }
            }
            if !b3.isEmpty {
                UsageHeatmapCellsShape(coords: b3, cols: cols, rows: rows, gap: gap, cornerRadius: cornerRadius)
                    .fill(theme.accent.opacity(activeOpacity3))
                if !isDark {
                    UsageHeatmapCellsShape(coords: b3, cols: cols, rows: rows, gap: gap, cornerRadius: cornerRadius, inset: 0.25)
                        .stroke(lightActiveBorder, lineWidth: 0.5)
                }
            }
            if !b4.isEmpty {
                UsageHeatmapCellsShape(coords: b4, cols: cols, rows: rows, gap: gap, cornerRadius: cornerRadius)
                    .fill(theme.accent.opacity(activeOpacity4))
                if !isDark {
                    UsageHeatmapCellsShape(coords: b4, cols: cols, rows: rows, gap: gap, cornerRadius: cornerRadius, inset: 0.25)
                        .stroke(lightActiveBorder, lineWidth: 0.5)
                }
            }

            // Layer 5a: Partially unpriced cells in Cost mode (subtle amber outline)
            if !partialAmberCoords.isEmpty {
                UsageHeatmapCellsShape(
                    coords: partialAmberCoords,
                    cols: cols,
                    rows: rows,
                    gap: gap,
                    cornerRadius: cornerRadius,
                    inset: 0.5
                )
                .stroke(amberColor.opacity(0.85), style: StrokeStyle(lineWidth: 1.25))
            }

            // Layer 5b: Fail-Closed Unpriced-Only cells in Cost mode (amber fill + hatch + dashed border)
            if !unpricedAmber.isEmpty {
                UsageHeatmapCellsShape(coords: unpricedAmber, cols: cols, rows: rows, gap: gap, cornerRadius: cornerRadius)
                    .fill(amberColor.opacity(isDark ? 0.30 : 0.26))
                UsageHeatmapAmberHatchShape(coords: unpricedAmber, cols: cols, rows: rows, gap: gap)
                    .stroke(amberColor.opacity(isDark ? 0.62 : 0.56), lineWidth: 1.0)
                UsageHeatmapCellsShape(
                    coords: unpricedAmber,
                    cols: cols,
                    rows: rows,
                    gap: gap,
                    cornerRadius: cornerRadius,
                    inset: 0.5
                )
                .stroke(amberColor.opacity(0.88), style: StrokeStyle(lineWidth: 1.0, dash: [2.5, 2]))
            }

            // Active hover / selection focus ring
            if gridSize.width > 0, let cell = active, cell.col >= 0, cell.col < cols, cell.row >= 0, cell.row < rows {
                let x = round(CGFloat(cell.col) * (cellW + gap))
                let y = round(CGFloat(cell.row) * (cellH + gap))
                let w = max(2, floor(cellW))
                let h = max(2, floor(cellH))
                let cx = round(x + w * 0.5)
                let cy = round(y + h * 0.5)
                RoundedRectangle(cornerRadius: cornerRadius + 1, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.55), lineWidth: 1.5)
                    .frame(width: w + 3, height: h + 3)
                    .position(x: cx, y: cy)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let location):
                let hit = hitTestCell(location: location, cols: cols, rows: rows, gap: gap, size: gridSize)
                applyInteractionEvent(.pointerHovered(nearestID: hit?.id))
            case .ended:
                applyInteractionEvent(.pointerExited)
            }
        }
        .gesture(
            SpatialTapGesture()
                .onEnded { value in
                    if let hit = hitTestCell(location: value.location, cols: cols, rows: rows, gap: gap, size: gridSize),
                       hit.isActive {
                        applyInteractionEvent(.pointTapped(pointID: hit.id))
                    }
                }
        )
    }

    /// Strict O(1) arithmetic grid cell lookup — zero linear scan.
    private func hitTestCell(
        location: CGPoint,
        cols: Int,
        rows: Int,
        gap: CGFloat,
        size: CGSize
    ) -> UsageHistoricalRhythmCellReadout? {
        guard let index = UsageActivityHeatmapHitTest.cellIndex(
            location: location,
            cols: cols,
            rows: rows,
            gap: gap,
            size: size
        ) else {
            return nil
        }
        return snapshot.cell(for: mode, col: index.col, row: index.row)
    }

    @ViewBuilder
    private func xAxisFooterLabels(isDark: Bool) -> some View {
        if mode == .weekdayHour {
            HStack(spacing: 0) {
                Text(verbatim: "00:00")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: "06:00")
                    .frame(maxWidth: .infinity, alignment: .center)
                Text(verbatim: "12:00")
                    .frame(maxWidth: .infinity, alignment: .center)
                Text(verbatim: "18:00")
                    .frame(maxWidth: .infinity, alignment: .center)
                Text(verbatim: "22:00")
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(.system(size: 10, weight: .regular))
            .monospacedDigit()
            .foregroundStyle(HimalayaColor.textTertiary(isDark))
        } else {
            HStack(spacing: 0) {
                Text(verbatim: snapshot.calendarStartLabel)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: snapshot.calendarMidLabel)
                    .frame(maxWidth: .infinity, alignment: .center)
                Text(verbatim: snapshot.calendarEndLabel)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(.system(size: 10, weight: .regular))
            .monospacedDigit()
            .foregroundStyle(HimalayaColor.textTertiary(isDark))
        }
    }

    private func footerRow(isDark: Bool) -> some View {
        let summaryText: String = switch mode {
        case .weekdayHour: snapshot.matrixSummaryText ?? ""
        case .calendar24Weeks: snapshot.calendarSummaryText
        }
        let hasAmberCells = snapshot.metric == .cost && (
            !(mode == .weekdayHour ? snapshot.matrixUnpricedAmber : snapshot.calendarUnpricedAmber).isEmpty
                || !partialAmberCoords.isEmpty
        )

        return HStack(spacing: 10) {
            if !summaryText.isEmpty {
                Text(verbatim: summaryText)
                    .font(.system(size: 10.5, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                if hasAmberCells {
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(HimalayaColor.statusAmber(isDark).opacity(0.32))
                            .overlay(
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .strokeBorder(HimalayaColor.statusAmber(isDark).opacity(0.9), lineWidth: 1)
                            )
                            .frame(width: 9, height: 9)
                        Text(l10n.usageHeroUnpricedLabel)
                            .font(.system(size: 10, weight: .regular))
                            .foregroundStyle(HimalayaColor.statusAmber(isDark))
                            .lineLimit(1)
                    }
                    .help(l10n.usageHeatmapUnpricedAmberHint)
                }

                HStack(spacing: 4) {
                    Text(l10n.usageActivityLegendLess)
                        .font(.system(size: 10, weight: .regular))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))

                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(Color.primary.opacity(isDark ? 0.08 : 0.065))
                        .frame(width: 9, height: 9)
                    legendActiveSwatch(opacity: isDark ? 0.34 : 0.28, isDark: isDark)
                    legendActiveSwatch(opacity: isDark ? 0.56 : 0.50, isDark: isDark)
                    legendActiveSwatch(opacity: isDark ? 0.78 : 0.74, isDark: isDark)
                    legendActiveSwatch(opacity: 0.98, isDark: isDark)

                    Text(l10n.usageActivityLegendMore)
                        .font(.system(size: 10, weight: .regular))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func legendActiveSwatch(opacity: Double, isDark: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 2, style: .continuous)
        return shape
            .fill(theme.accent.opacity(opacity))
            .overlay(
                shape.strokeBorder(Color.primary.opacity(isDark ? 0.0 : 0.06), lineWidth: 0.5)
            )
            .frame(width: 9, height: 9)
    }
}

// MARK: - DisplayLink-Safe Nonisolated Heatmap Shapes, Hit-Test & Labels

internal enum UsageActivityHeatmapHitTest {
    /// Pure O(1) arithmetic pointer-to-cell mapper hardened against NaN, Inf, zero, and negative geometry.
    nonisolated static func cellIndex(
        location: CGPoint,
        cols: Int,
        rows: Int,
        gap: CGFloat,
        size: CGSize
    ) -> (col: Int, row: Int)? {
        guard cols > 0, rows > 0,
              gap.isFinite, gap >= 0,
              size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0,
              location.x.isFinite, location.y.isFinite,
              location.x >= 0, location.y >= 0,
              location.x <= size.width, location.y <= size.height else {
            return nil
        }
        let pitchX = (size.width + gap) / CGFloat(cols)
        let pitchY = (size.height + gap) / CGFloat(rows)
        guard pitchX.isFinite, pitchY.isFinite, pitchX > 0, pitchY > 0 else { return nil }
        let colFloor = floor(location.x / pitchX)
        let rowFloor = floor(location.y / pitchY)
        guard colFloor.isFinite, rowFloor.isFinite else { return nil }
        let col = min(cols - 1, max(0, Int(colFloor)))
        let row = min(rows - 1, max(0, Int(rowFloor)))
        return (col, row)
    }
}

internal struct UsageHeatmapCellsShape: Shape {
    let coords: [UsageHeatmapGridCoord]
    let cols: Int
    let rows: Int
    let gap: CGFloat
    let cornerRadius: CGFloat
    let inset: CGFloat

    nonisolated init(
        coords: [UsageHeatmapGridCoord],
        cols: Int,
        rows: Int,
        gap: CGFloat,
        cornerRadius: CGFloat,
        inset: CGFloat = 0
    ) {
        self.coords = coords
        self.cols = cols
        self.rows = rows
        self.gap = gap
        self.cornerRadius = cornerRadius
        self.inset = inset
    }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !coords.isEmpty,
              cols > 0, rows > 0,
              rect.minX.isFinite, rect.minY.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0,
              gap.isFinite, gap >= 0,
              cornerRadius.isFinite, cornerRadius >= 0,
              inset.isFinite, inset >= 0 else {
            return path
        }
        let cellW = max(1, (rect.width - CGFloat(cols - 1) * gap) / CGFloat(cols))
        let cellH = max(1, (rect.height - CGFloat(rows - 1) * gap) / CGFloat(rows))
        let roundedW = max(1, floor(cellW))
        let roundedH = max(1, floor(cellH))

        for coord in coords {
            guard coord.col >= 0, coord.col < cols, coord.row >= 0, coord.row < rows else { continue }
            let x = round(rect.minX + CGFloat(coord.col) * (cellW + gap))
            let y = round(rect.minY + CGFloat(coord.row) * (cellH + gap))
            guard x.isFinite, y.isFinite else { continue }
            let baseRect = CGRect(x: x, y: y, width: roundedW, height: roundedH)
            let targetRect: CGRect = if inset > 0, baseRect.width > inset * 2, baseRect.height > inset * 2 {
                baseRect.insetBy(dx: inset, dy: inset)
            } else {
                baseRect
            }
            let r = max(0, min(cornerRadius, targetRect.width * 0.4, targetRect.height * 0.4))
            path.addRoundedRect(
                in: targetRect,
                cornerSize: CGSize(width: r, height: r)
            )
        }
        return path
    }
}

/// Pure nonisolated diagonal hatch shape for unpriced-only amber cells (Fail-Closed visual texture).
internal struct UsageHeatmapAmberHatchShape: Shape {
    let coords: [UsageHeatmapGridCoord]
    let cols: Int
    let rows: Int
    let gap: CGFloat

    nonisolated init(
        coords: [UsageHeatmapGridCoord],
        cols: Int,
        rows: Int,
        gap: CGFloat
    ) {
        self.coords = coords
        self.cols = cols
        self.rows = rows
        self.gap = gap
    }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !coords.isEmpty,
              cols > 0, rows > 0,
              rect.minX.isFinite, rect.minY.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0,
              gap.isFinite, gap >= 0 else {
            return path
        }
        let cellW = max(1, (rect.width - CGFloat(cols - 1) * gap) / CGFloat(cols))
        let cellH = max(1, (rect.height - CGFloat(rows - 1) * gap) / CGFloat(rows))
        let roundedW = max(1, floor(cellW))
        let roundedH = max(1, floor(cellH))

        for coord in coords {
            guard coord.col >= 0, coord.col < cols, coord.row >= 0, coord.row < rows else { continue }
            let x = round(rect.minX + CGFloat(coord.col) * (cellW + gap))
            let y = round(rect.minY + CGFloat(coord.row) * (cellH + gap))
            guard x.isFinite, y.isFinite else { continue }
            let insetRect = CGRect(x: x + 2, y: y + 2, width: max(0, roundedW - 4), height: max(0, roundedH - 4))
            guard insetRect.width >= 4, insetRect.height >= 4 else { continue }
            // Two crisp diagonal strokes per cell for unmistakable unpriced texture
            path.move(to: CGPoint(x: insetRect.minX, y: insetRect.maxY))
            path.addLine(to: CGPoint(x: insetRect.maxX, y: insetRect.minY))
        }
        return path
    }
}

private struct UsageHeatmapWeekdayLabel: View {
    let text: String
    let height: CGFloat
    let width: CGFloat
    let isDark: Bool

    nonisolated init(text: String, height: CGFloat, width: CGFloat, isDark: Bool) {
        self.text = text
        self.height = height
        self.width = width
        self.isDark = isDark
    }

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .regular))
            .foregroundStyle(HimalayaColor.textTertiary(isDark))
            .lineLimit(1)
            .frame(width: width, height: height, alignment: .trailing)
    }
}

private struct UsageActivityHelpPopoverCard: View {
    let l10n: L10n
    let accent: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Circle()
                    .fill(accent)
                    .frame(width: 7, height: 7)
                Text(l10n.usageActivityHelpTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white)
            }
            Text(l10n.usageActivityHelpDetail)
                .font(.system(size: 11))
                .foregroundStyle(Color.white.opacity(0.76))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 280)
        .background(Color(red: 0.085, green: 0.095, blue: 0.120))
        .preferredColorScheme(.dark)
    }
}
