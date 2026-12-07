import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Atelier embedded Activity Rhythm content (`[成本 | Tokens]` × `[按小时(7×12) | 按日(12周)]`)
/// backed by precomputed `viewModel.historicalRhythmSnapshot(metric:l10n:)` (C3 full-history + click drill-down).
internal struct UsageActivityHeatmapContentView: View {
    @Bindable var viewModel: UsageViewModel
    let l10n: L10n
    let showBurnRateBadge: Bool

    init(viewModel: UsageViewModel, l10n: L10n, showBurnRateBadge: Bool = false) {
        self.viewModel = viewModel; self.l10n = l10n; self.showBurnRateBadge = showBurnRateBadge
    }

    var body: some View {
        UsageActivityHeatmapCardBody(
            snapshot: viewModel.historicalRhythmSnapshot(metric: viewModel.heatmapMetric, l10n: l10n),
            metric: $viewModel.heatmapMetric, mode: $viewModel.activityViewMode,
            dataRevision: viewModel.rowDataRevision, showBurnRateBadge: showBurnRateBadge,
            isCopyConfirmed: viewModel.isCopyConfirmed(.copyActivityCell), l10n: l10n,
            onDrillCell: { viewModel.drillIntoHeatmapCell($0) },
            onCopyCellSummary: { viewModel.copyActivityCellSummary($0, l10n: l10n) }
        )
    }
}

/// C4 Scheme A live rolling 5-hour burn pill (`实时 5h · N 次 · $X` + optional `>P90` badge).
/// Strictly fail-closed: `windowCostUSD == nil` displays `—（未定价）`, `>P90` ONLY when `isAboveP90Cost == true`.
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
                .font(.system(size: 11)).foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
                .help(l10n.usageBurnRateWindowHelp(observedWindows: 0, p90Tokens: nil))
        case .quiet(let historicalP90, let windowCount):
            let p90Text = historicalP90.map(UsageViewModel.formatCompactTokens)
            Text(verbatim: l10n.usageBurnRateQuiet(p90Tokens: p90Text))
                .font(.system(size: 11)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1).truncationMode(.tail)
                .help(l10n.usageBurnRateWindowHelp(observedWindows: windowCount, p90Tokens: p90Text))
        case .active(_, _, let requestCount, _, _, let baseline):
            let costOrDash = burnRateDetail.windowCostUSD.map(UsageViewModel.formatCostUSD) ?? l10n.usageHeatmapUnpricedCellValue
            let summary = l10n.usageBurnRateLive5hSummary(
                requests: UsageViewModel.formatExactInteger(Int64(requestCount)),
                costOrDash: costOrDash, isLivePrefix: true, isAboveP90: false
            )
            let helpText: String = switch baseline {
            case .insufficientHistory(let observed): l10n.usageBurnRateWindowHelp(observedWindows: observed, p90Tokens: nil)
            case .calibrated(let p90, let peak, _, _):
                l10n.usageBurnRateCalibratedHelp(p90Tokens: UsageViewModel.formatCompactTokens(p90), peakTokens: UsageViewModel.formatCompactTokens(peak))
            }
            HStack(spacing: 6) {
                Text(verbatim: summary).font(.system(size: 11, weight: .medium)).monospacedDigit()
                    .foregroundStyle(burnRateDetail.windowCostUSD == nil ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textSecondary(isDark))
                    .lineLimit(1).truncationMode(.tail)
                if burnRateDetail.isAboveP90Cost {
                    HimalayaBadge(l10n.usageBurnRateAboveP90Badge, tone: .amber, monospaced: true)
                }
            }
            .help(helpText)
        }
    }
}

/// Leaf heatmap view isolating 120Hz hover & selection inside local `@State` (`UsageCoyoteHoverController`).
private struct UsageActivityHeatmapCardBody: View {
    let snapshot: UsageHistoricalRhythmViewSnapshot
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
    @State private var hoverController = UsageCoyoteHoverController()
    @State private var gridOpacity: Double = 1.0
    @State private var measuredGridWidth: CGFloat = 0

    private var activeCell: UsageHistoricalRhythmCellReadout? {
        hoverController.activePointID.flatMap { snapshot.readout(for: mode, id: $0) }
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let partialAmber = snapshot.partialAmberCoords(for: mode)
        let unpricedByID = snapshot.unpricedCountByID(for: mode)
        let activeCount = mode == .weekdayHour
            ? snapshot.matrixReadoutsByID.values.reduce(0) { $0 + ($1.isActive ? 1 : 0) }
            : snapshot.calendarActiveDays

        VStack(alignment: .leading, spacing: 12) {
            controlsBar(isDark: isDark)
            readoutBar(isDark: isDark, unpricedCountByID: unpricedByID)

            if !snapshot.hasAnyTimestampedData {
                HimalayaEmptyStateView(kind: .initial, title: l10n.usageActivityEmptyNoData) {
                    UsageModuleMark(size: 20, isSelected: false)
                }
                .frame(maxWidth: .infinity, minHeight: 152)
            } else {
                heatmapGridSection(isDark: isDark, partialAmberCoords: partialAmber)
                    .opacity(gridOpacity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(l10n.usageActivityAccessibilitySummary(modeLabel: l10n.usageHeatmapModeShortLabel(mode), activeCount: activeCount))
                footerRow(isDark: isDark, partialAmberCoords: partialAmber)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .usageObserveWidth { width in
            let next = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
            if rowLayout != next { rowLayout = next }
        }
        .onChange(of: mode) { _, _ in resetAndPulseGrid() }
        .onChange(of: metric) { _, _ in resetAndPulseGrid() }
        .onChange(of: dataRevision) { _, _ in
            let validIDs = Set(mode == .weekdayHour ? snapshot.matrixReadoutsByID.keys : snapshot.calendarReadoutsByID.keys)
            hoverController.send(.reconcilePoints(validIDs: validIDs))
        }
        .onKeyPress(.escape) {
            guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(), hoverController.selectedPointID != nil else { return .ignored }
            hoverController.send(.clearSelection)
            return .handled
        }
        .onDisappear { hoverController.reset() }
    }

    private func resetAndPulseGrid() {
        hoverController.reset()
        guard !reduceMotion else { return }
        gridOpacity = 0.25
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) { gridOpacity = 1.0 }
    }

    @ViewBuilder
    private func controlsBar(isDark: Bool) -> some View {
        let switchers = HStack(spacing: 8) {
            HimalayaSegmentedControl(options: [
                HimalayaSegmentedOption(.cost, title: l10n.usageHeatmapMetricShortLabel(.cost)),
                HimalayaSegmentedOption(.tokens, title: l10n.usageHeatmapMetricShortLabel(.tokens))
            ], selection: $metric)
            HimalayaSegmentedControl(options: [
                HimalayaSegmentedOption(.weekdayHour, title: l10n.usageHeatmapModeShortLabel(.weekdayHour)),
                HimalayaSegmentedOption(.calendar24Weeks, title: l10n.usageHeatmapModeShortLabel(.calendar24Weeks))
            ], selection: $mode)
        }
        let trailingMeta = HStack(spacing: 6) {
            if showBurnRateBadge {
                UsageLive5hBurnPillView(burnRateState: snapshot.burnRateState, burnRateDetail: snapshot.burnRateDetail, l10n: l10n)
            }
            Text(l10n.usageHeatmapHistoricalRhythmBadge)
                .font(.system(size: 10.5, weight: .medium)).foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(HimalayaColor.segmentedTrack(isDark), in: Capsule(style: .circular))
                .help(l10n.usageHeatmapHistoricalRhythmHelp)
            HimalayaHelpPopoverTrigger(
                accessibilityLabel: l10n.usageActivityHelpTitle, helpText: l10n.usageActivityHelpTitle,
                arrowEdge: .bottom, preferDarkPopover: true
            ) { UsageActivityHelpPopoverCard(l10n: l10n, accent: theme.accent) }
        }

        if rowLayout.isCompact {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) { switchers; Spacer(minLength: 0) }
                HStack(spacing: 8) { Spacer(minLength: 0); trailingMeta }
            }
        } else {
            HStack(alignment: .center, spacing: 8) { switchers; Spacer(minLength: 6); trailingMeta }
        }
    }

    @ViewBuilder
    private func readoutBar(isDark: Bool, unpricedCountByID: [String: Int]) -> some View {
        HStack(alignment: .center, spacing: 8) {
            if let cell = activeCell {
                let unpricedCount = unpricedCountByID[cell.id] ?? 0
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: cell.primaryTitle).font(.system(size: 12, weight: .medium))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).truncationMode(.tail)
                        if cell.isUnpricedOnly && snapshot.metric == .cost {
                            Text(l10n.usageHeatmapUnpricedCellValue).font(.system(size: 11, weight: .medium))
                                .foregroundStyle(HimalayaColor.statusAmber(isDark)).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        }
                        if cell.isActive {
                            Text(l10n.usageHeatmapClickDrillHint).font(.system(size: 10.5))
                                .foregroundStyle(theme.accent).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    HStack(spacing: 5) {
                        Text(verbatim: cell.detailLine).font(.system(size: 11)).monospacedDigit()
                            .foregroundStyle(cell.isActive ? HimalayaColor.textSecondary(isDark) : HimalayaColor.textTertiary(isDark))
                            .lineLimit(1).truncationMode(.tail)
                        if snapshot.metric == .cost && unpricedCount > 0 {
                            Text(verbatim: "· \(l10n.usageHabitUnpricedCountMeta(unpricedCount))")
                                .font(.system(size: 11, weight: .medium)).monospacedDigit()
                                .foregroundStyle(HimalayaColor.statusAmber(isDark)).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if cell.isActive {
                    HimalayaIconButton(
                        systemImage: isCopyConfirmed ? "checkmark" : "doc.on.doc",
                        helpText: isCopyConfirmed ? l10n.usageHitstopCopiedShort : l10n.usageActivityCopyCellHelp
                    ) { onCopyCellSummary(cell.copySummary) }
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n.usageActivityIdlePrompt).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
                    Text(verbatim: " ").font(.system(size: 11)).lineLimit(1).accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(height: 36, alignment: .leading)
    }

    private func heatmapGridSection(isDark: Bool, partialAmberCoords: [UsageHeatmapGridCoord]) -> some View {
        let isCompact = rowLayout.isCompact
        let yLabelWidth: CGFloat = isCompact ? 18 : 24, gap: CGFloat = isCompact ? 3 : 4, cellH: CGFloat = isCompact ? 16 : 19
        let rowsCount = UsageHistoricalRhythmViewSnapshot.weekdayRowCount
        let colsCount = mode == .weekdayHour ? UsageHistoricalRhythmViewSnapshot.pairMatrixColumnCount : UsageHistoricalRhythmViewSnapshot.calendarWeekCount
        let totalH = CGFloat(rowsCount) * cellH + CGFloat(rowsCount - 1) * gap
        let gridSize = CGSize(width: measuredGridWidth, height: totalH)
        let weekdayLabels = (0..<7).map { l10n.usageActivityWeekdayShort($0) }

        return HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .trailing, spacing: gap) {
                ForEach(0..<7, id: \.self) { @Sendable dayIdx in
                    UsageHeatmapWeekdayLabel(text: weekdayLabels[dayIdx], height: cellH, width: yLabelWidth, isDark: isDark)
                }
            }
            .frame(width: yLabelWidth, height: totalH)

            VStack(alignment: .leading, spacing: 6) {
                heatmapShapeLayers(cols: colsCount, rows: rowsCount, gap: gap, gridSize: gridSize, isDark: isDark, partialAmberCoords: partialAmberCoords)
                    .frame(maxWidth: .infinity, minHeight: totalH, maxHeight: totalH, alignment: .topLeading)
                xAxisFooterLabels(isDark: isDark)
                    .frame(maxWidth: .infinity, minHeight: 14, maxHeight: 14, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .usageObserveWidth { if abs(measuredGridWidth - $0) >= 0.5 { measuredGridWidth = $0 } }
        }
    }

    private func heatmapShapeLayers(
        cols: Int, rows: Int, gap: CGFloat, gridSize: CGSize, isDark: Bool, partialAmberCoords: [UsageHeatmapGridCoord]
    ) -> some View {
        let isMatrix = mode == .weekdayHour
        let emptyCoords = isMatrix ? snapshot.matrixEmpty : snapshot.calendarEmpty
        let outsideEmpty = isMatrix ? snapshot.matrixOutsideWindowEmpty : snapshot.calendarOutsideWindowEmpty
        let unpricedAmber = isMatrix ? snapshot.matrixUnpricedAmber : snapshot.calendarUnpricedAmber
        let r: CGFloat = 3.5, amber = HimalayaColor.statusAmber(isDark)
        let cellW = max(1, (gridSize.width - CGFloat(cols - 1) * gap) / CGFloat(cols))
        let cellH = max(1, (gridSize.height - CGFloat(rows - 1) * gap) / CGFloat(rows))

        return ZStack(alignment: .topLeading) {
            if !emptyCoords.isEmpty {
                UsageHeatmapCellsShape(coords: emptyCoords, cols: cols, rows: rows, gap: gap, cornerRadius: r)
                    .fill(Color.primary.opacity(isDark ? 0.08 : 0.065))
            }
            if !outsideEmpty.isEmpty {
                UsageHeatmapCellsShape(coords: outsideEmpty, cols: cols, rows: rows, gap: gap, cornerRadius: r)
                    .fill(Color.primary.opacity(isDark ? 0.045 : 0.04))
                UsageHeatmapCellsShape(coords: outsideEmpty, cols: cols, rows: rows, gap: gap, cornerRadius: r, inset: 0.5)
                    .stroke(Color.primary.opacity(isDark ? 0.11 : 0.09), style: StrokeStyle(lineWidth: 0.75))
            }
            intensityBucketLayer(isMatrix ? snapshot.matrixBucket1 : snapshot.calendarBucket1, opacity: isDark ? 0.34 : 0.28, cols: cols, rows: rows, gap: gap, radius: r, isDark: isDark)
            intensityBucketLayer(isMatrix ? snapshot.matrixBucket2 : snapshot.calendarBucket2, opacity: isDark ? 0.56 : 0.50, cols: cols, rows: rows, gap: gap, radius: r, isDark: isDark)
            intensityBucketLayer(isMatrix ? snapshot.matrixBucket3 : snapshot.calendarBucket3, opacity: isDark ? 0.78 : 0.74, cols: cols, rows: rows, gap: gap, radius: r, isDark: isDark)
            intensityBucketLayer(isMatrix ? snapshot.matrixBucket4 : snapshot.calendarBucket4, opacity: 0.98, cols: cols, rows: rows, gap: gap, radius: r, isDark: isDark)

            if !partialAmberCoords.isEmpty {
                UsageHeatmapCellsShape(coords: partialAmberCoords, cols: cols, rows: rows, gap: gap, cornerRadius: r, inset: 0.5)
                    .stroke(amber.opacity(0.85), style: StrokeStyle(lineWidth: 1.25))
            }
            if !unpricedAmber.isEmpty {
                UsageHeatmapCellsShape(coords: unpricedAmber, cols: cols, rows: rows, gap: gap, cornerRadius: r).fill(amber.opacity(isDark ? 0.30 : 0.26))
                UsageHeatmapAmberHatchShape(coords: unpricedAmber, cols: cols, rows: rows, gap: gap).stroke(amber.opacity(isDark ? 0.62 : 0.56), lineWidth: 1.0)
                UsageHeatmapCellsShape(coords: unpricedAmber, cols: cols, rows: rows, gap: gap, cornerRadius: r, inset: 0.5)
                    .stroke(amber.opacity(0.88), style: StrokeStyle(lineWidth: 1.0, dash: [2.5, 2]))
            }
            if gridSize.width > 0, let cell = activeCell, cell.col >= 0, cell.col < cols, cell.row >= 0, cell.row < rows {
                let w = max(2, floor(cellW)), h = max(2, floor(cellH))
                RoundedRectangle(cornerRadius: r + 1, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.55), lineWidth: 1.5).frame(width: w + 3, height: h + 3)
                    .position(x: round(round(CGFloat(cell.col) * (cellW + gap)) + w * 0.5), y: round(round(CGFloat(cell.row) * (cellH + gap)) + h * 0.5))
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let loc):
                let hit = UsageActivityHeatmapHitTest.cellIndex(location: loc, cols: cols, rows: rows, gap: gap, size: gridSize)
                    .flatMap { snapshot.cell(for: mode, col: $0.col, row: $0.row) }
                hoverController.send(.pointerHovered(nearestID: hit?.id), graceMs: PopoverHoverPhase.hoverCloseGraceMs)
            case .ended:
                hoverController.send(.pointerExited, graceMs: PopoverHoverPhase.hoverCloseGraceMs)
            }
        }
        .gesture(
            SpatialTapGesture().onEnded { value in
                guard let idx = UsageActivityHeatmapHitTest.cellIndex(location: value.location, cols: cols, rows: rows, gap: gap, size: gridSize),
                      let hit = snapshot.cell(for: mode, col: idx.col, row: idx.row), hit.isActive else { return }
                hoverController.send(.pointTapped(pointID: hit.id), graceMs: PopoverHoverPhase.hoverCloseGraceMs) { cellID in
                    if let cell = snapshot.readout(for: mode, id: cellID), cell.isActive {
                        HimalayaHaptics.snap(); onDrillCell(cell.drillFilter)
                    }
                }
            }
        )
    }

    @ViewBuilder
    private func intensityBucketLayer(_ coords: [UsageHeatmapGridCoord], opacity: Double, cols: Int, rows: Int, gap: CGFloat, radius: CGFloat, isDark: Bool) -> some View {
        if !coords.isEmpty {
            UsageHeatmapCellsShape(coords: coords, cols: cols, rows: rows, gap: gap, cornerRadius: radius).fill(theme.accent.opacity(opacity))
            if !isDark {
                UsageHeatmapCellsShape(coords: coords, cols: cols, rows: rows, gap: gap, cornerRadius: radius, inset: 0.25)
                    .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
            }
        }
    }

    private func xAxisFooterLabels(isDark: Bool) -> some View {
        HStack(spacing: 0) {
            if mode == .weekdayHour {
                Text(verbatim: "00:00").frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: "06:00").frame(maxWidth: .infinity, alignment: .center)
                Text(verbatim: "12:00").frame(maxWidth: .infinity, alignment: .center)
                Text(verbatim: "18:00").frame(maxWidth: .infinity, alignment: .center)
                Text(verbatim: "22:00").frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                Text(verbatim: snapshot.calendarStartLabel).frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: snapshot.calendarMidLabel).frame(maxWidth: .infinity, alignment: .center)
                Text(verbatim: snapshot.calendarEndLabel).frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .font(.system(size: 10)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark))
    }

    private func footerRow(isDark: Bool, partialAmberCoords: [UsageHeatmapGridCoord]) -> some View {
        let summaryText = mode == .weekdayHour ? (snapshot.matrixSummaryText ?? "") : snapshot.calendarSummaryText
        let unpricedAmber = mode == .weekdayHour ? snapshot.matrixUnpricedAmber : snapshot.calendarUnpricedAmber
        let hasAmberCells = snapshot.metric == .cost && (!unpricedAmber.isEmpty || !partialAmberCoords.isEmpty)
        let swatchShape = RoundedRectangle(cornerRadius: 2, style: .continuous)

        return HStack(spacing: 10) {
            if !summaryText.isEmpty {
                Text(verbatim: summaryText).font(.system(size: 10.5)).monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                if hasAmberCells {
                    HStack(spacing: 4) {
                        swatchShape.fill(HimalayaColor.statusAmber(isDark).opacity(0.32))
                            .overlay(swatchShape.strokeBorder(HimalayaColor.statusAmber(isDark).opacity(0.9), lineWidth: 1))
                            .frame(width: 9, height: 9)
                        Text(l10n.usageHeroUnpricedLabel).font(.system(size: 10)).foregroundStyle(HimalayaColor.statusAmber(isDark)).lineLimit(1)
                    }
                    .help(l10n.usageHeatmapUnpricedAmberHint)
                }
                HStack(spacing: 4) {
                    Text(l10n.usageActivityLegendLess).font(.system(size: 10)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                    swatchShape.fill(Color.primary.opacity(isDark ? 0.08 : 0.065)).frame(width: 9, height: 9)
                    swatchShape.fill(theme.accent.opacity(isDark ? 0.34 : 0.28)).overlay(swatchShape.strokeBorder(Color.primary.opacity(isDark ? 0 : 0.06), lineWidth: 0.5)).frame(width: 9, height: 9)
                    swatchShape.fill(theme.accent.opacity(isDark ? 0.56 : 0.50)).overlay(swatchShape.strokeBorder(Color.primary.opacity(isDark ? 0 : 0.06), lineWidth: 0.5)).frame(width: 9, height: 9)
                    swatchShape.fill(theme.accent.opacity(isDark ? 0.78 : 0.74)).overlay(swatchShape.strokeBorder(Color.primary.opacity(isDark ? 0 : 0.06), lineWidth: 0.5)).frame(width: 9, height: 9)
                    swatchShape.fill(theme.accent.opacity(0.98)).overlay(swatchShape.strokeBorder(Color.primary.opacity(isDark ? 0 : 0.06), lineWidth: 0.5)).frame(width: 9, height: 9)
                    Text(l10n.usageActivityLegendMore).font(.system(size: 10)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }
}

// MARK: - DisplayLink-Safe Nonisolated Heatmap Shapes, Hit-Test & Labels

internal enum UsageActivityHeatmapHitTest {
    nonisolated static func cellIndex(location: CGPoint, cols: Int, rows: Int, gap: CGFloat, size: CGSize) -> (col: Int, row: Int)? {
        guard cols > 0, rows > 0, gap.isFinite, gap >= 0,
              size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              location.x.isFinite, location.y.isFinite,
              location.x >= 0, location.y >= 0, location.x <= size.width, location.y <= size.height else { return nil }
        let pitchX = (size.width + gap) / CGFloat(cols), pitchY = (size.height + gap) / CGFloat(rows)
        guard pitchX.isFinite, pitchY.isFinite, pitchX > 0, pitchY > 0 else { return nil }
        let colFloor = floor(location.x / pitchX), rowFloor = floor(location.y / pitchY)
        guard colFloor.isFinite, rowFloor.isFinite else { return nil }
        return (min(cols - 1, max(0, Int(colFloor))), min(rows - 1, max(0, Int(rowFloor))))
    }
}

private nonisolated func heatmapCellRects(
    coords: [UsageHeatmapGridCoord], cols: Int, rows: Int, gap: CGFloat, in rect: CGRect, body: (CGRect) -> Void
) {
    guard !coords.isEmpty, cols > 0, rows > 0,
          rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite,
          rect.width > 0, rect.height > 0, gap.isFinite, gap >= 0 else { return }
    let cellW = max(1, (rect.width - CGFloat(cols - 1) * gap) / CGFloat(cols))
    let cellH = max(1, (rect.height - CGFloat(rows - 1) * gap) / CGFloat(rows))
    let roundedW = max(1, floor(cellW)), roundedH = max(1, floor(cellH))
    for coord in coords where coord.col >= 0 && coord.col < cols && coord.row >= 0 && coord.row < rows {
        let x = round(rect.minX + CGFloat(coord.col) * (cellW + gap))
        let y = round(rect.minY + CGFloat(coord.row) * (cellH + gap))
        guard x.isFinite, y.isFinite else { continue }
        body(CGRect(x: x, y: y, width: roundedW, height: roundedH))
    }
}

internal struct UsageHeatmapCellsShape: Shape {
    let coords: [UsageHeatmapGridCoord]; let cols: Int; let rows: Int; let gap: CGFloat; let cornerRadius: CGFloat; let inset: CGFloat
    nonisolated init(coords: [UsageHeatmapGridCoord], cols: Int, rows: Int, gap: CGFloat, cornerRadius: CGFloat, inset: CGFloat = 0) {
        self.coords = coords; self.cols = cols; self.rows = rows; self.gap = gap; self.cornerRadius = cornerRadius; self.inset = inset
    }
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard cornerRadius.isFinite, cornerRadius >= 0, inset.isFinite, inset >= 0 else { return path }
        heatmapCellRects(coords: coords, cols: cols, rows: rows, gap: gap, in: rect) { base in
            let target = (inset > 0 && base.width > inset * 2 && base.height > inset * 2) ? base.insetBy(dx: inset, dy: inset) : base
            let r = max(0, min(cornerRadius, target.width * 0.4, target.height * 0.4))
            path.addRoundedRect(in: target, cornerSize: CGSize(width: r, height: r))
        }
        return path
    }
}

internal struct UsageHeatmapAmberHatchShape: Shape {
    let coords: [UsageHeatmapGridCoord]; let cols: Int; let rows: Int; let gap: CGFloat
    nonisolated init(coords: [UsageHeatmapGridCoord], cols: Int, rows: Int, gap: CGFloat) {
        self.coords = coords; self.cols = cols; self.rows = rows; self.gap = gap
    }
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        heatmapCellRects(coords: coords, cols: cols, rows: rows, gap: gap, in: rect) { base in
            let insetRect = CGRect(x: base.minX + 2, y: base.minY + 2, width: max(0, base.width - 4), height: max(0, base.height - 4))
            guard insetRect.width >= 4, insetRect.height >= 4 else { return }
            path.move(to: CGPoint(x: insetRect.minX, y: insetRect.maxY))
            path.addLine(to: CGPoint(x: insetRect.maxX, y: insetRect.minY))
        }
        return path
    }
}

private struct UsageHeatmapWeekdayLabel: View {
    let text: String; let height: CGFloat; let width: CGFloat; let isDark: Bool
    nonisolated init(text: String, height: CGFloat, width: CGFloat, isDark: Bool) {
        self.text = text; self.height = height; self.width = width; self.isDark = isDark
    }
    var body: some View {
        Text(verbatim: text).font(.system(size: 10)).foregroundStyle(HimalayaColor.textTertiary(isDark))
            .lineLimit(1).frame(width: width, height: height, alignment: .trailing)
    }
}

private struct UsageActivityHelpPopoverCard: View {
    let l10n: L10n; let accent: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Circle().fill(accent).frame(width: 7, height: 7)
                Text(l10n.usageActivityHelpTitle).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color.white)
            }
            Text(l10n.usageActivityHelpDetail).font(.system(size: 11)).foregroundStyle(Color.white.opacity(0.76)).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14).frame(width: 280).background(Color(red: 0.085, green: 0.095, blue: 0.120)).preferredColorScheme(.dark)
    }
}
