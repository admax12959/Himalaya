import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Overview Card 2: "活跃节奏" (Activity Rhythm) — single `ConcentricCard` combining
/// passive local 5h Rolling Pace Strip + 2-lens pure-`Shape` 24×7 heatmap (`星期×小时` | `24 周日历`).
internal struct UsageActivityHeatmapSectionView: View {
    @Bindable var viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        let heatmapSnapshot = viewModel.activityHeatmapSnapshot(l10n: l10n)

        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(l10n.usageSectionActivityRhythm)

            ConcentricCard {
                UsageActivityHeatmapCardBody(
                    snapshot: heatmapSnapshot,
                    mode: $viewModel.activityViewMode,
                    dataRevision: viewModel.rowDataRevision,
                    l10n: l10n,
                    onCopyCellSummary: { summary in
                        viewModel.copyActivityCellSummary(summary, l10n: l10n)
                    }
                )
            }
        }
    }
}

/// Leaf heatmap card isolating 120Hz hover & selection strictly inside local `@State`
/// (`UsageScatterInteractionMachine`), guaranteeing zero parent `@Observable UsageViewModel` writes on hover.
private struct UsageActivityHeatmapCardBody: View {
    let snapshot: UsageActivityHeatmapViewSnapshot
    @Binding var mode: UsageActivityViewMode
    let dataRevision: UInt64
    let l10n: L10n
    let onCopyCellSummary: @MainActor (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var rowLayout: UsageCompactRowLayoutMachine = .unmeasured
    @State private var paceLayout: UsageFinOpsLedgerLayoutMachine = .unmeasured
    @State private var interaction: UsageScatterInteractionMachine = UsageScatterInteractionMachine()
    @State private var graceTimerTask: Task<Void, Never>? = nil
    @State private var copyConfirmedGen: UInt64 = 0
    @State private var isCopyConfirmed: Bool = false
    @State private var copyConfirmTask: Task<Void, Never>? = nil
    @State private var gridOpacity: Double = 1.0
    @State private var measuredGridWidth: CGFloat = 0

    private var activeCell: UsageActivityCellReadout? {
        guard let activeID = interaction.activePointID else { return nil }
        return snapshot.readout(for: mode, id: activeID)
    }

    private var pinnedCell: UsageActivityCellReadout? {
        guard let selectedID = interaction.selectedPointID else { return nil }
        return snapshot.readout(for: mode, id: selectedID)
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let modeLabel = mode == .weekdayHour
            ? l10n.usageActivityModeWeekdayHour
            : l10n.usageActivityModeCalendar24Weeks
        let activeCount = mode == .weekdayHour ? snapshot.matrixActiveCount : snapshot.calendarActiveDays

        VStack(alignment: .leading, spacing: 12) {
            // Fixed-height 36pt 2-line readout header + [星期×小时 | 24 周日历] segmented lens + help
            headerReadoutRow(isDark: isDark)

            // Quiet local-only 5h Rolling Pace Strip (zero fake server quota bars)
            rolling5hPaceStrip(isDark: isDark)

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
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.clear
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    guard width > 0 else { return }
                    let nextRow = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
                    if rowLayout != nextRow {
                        rowLayout = nextRow
                    }
                    let nextPace = UsageFinOpsLedgerLayoutMachine.next(from: paceLayout, width: Double(width))
                    if paceLayout != nextPace {
                        paceLayout = nextPace
                    }
                }
        )
        .onChange(of: mode) { _, _ in
            applyInteractionEvent(.reset)
            guard !reduceMotion else { return }
            gridOpacity = 0.25
            withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                gridOpacity = 1.0
            }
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
            copyConfirmTask?.cancel()
            copyConfirmTask = nil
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
            case .openTarget:
                HimalayaHaptics.snap()
            }
        }
    }

    private func triggerCopyPinnedCell(_ summary: String) {
        onCopyCellSummary(summary)
        copyConfirmTask?.cancel()
        copyConfirmedGen &+= 1
        let gen = copyConfirmedGen
        isCopyConfirmed = true
        copyConfirmTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(1_200))
            } catch {
                return
            }
            guard !Task.isCancelled, copyConfirmedGen == gen else { return }
            isCopyConfirmed = false
        }
    }

    // MARK: - Header Readout Bar (36pt Fixed Height)

    @ViewBuilder
    private func headerReadoutRow(isDark: Bool) -> some View {
        let modeOptions: [HimalayaSegmentedOption<UsageActivityViewMode>] = [
            HimalayaSegmentedOption(.weekdayHour, title: l10n.usageActivityModeWeekdayHour),
            HimalayaSegmentedOption(.calendar24Weeks, title: l10n.usageActivityModeCalendar24Weeks)
        ]

        let controls = HStack(spacing: 4) {
            HimalayaSegmentedControl(
                options: modeOptions,
                selection: $mode
            )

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
                    controls
                    Spacer(minLength: 0)
                }
                readoutLines(isDark: isDark)
                    .frame(height: 36, alignment: .leading)
            }
        } else {
            HStack(alignment: .center, spacing: 12) {
                readoutLines(isDark: isDark)
                    .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36, alignment: .leading)

                controls
            }
            .frame(height: 36)
        }
    }

    @ViewBuilder
    private func readoutLines(isDark: Bool) -> some View {
        if let cell = activeCell {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: cell.primaryTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)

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
                }

                if let pinned = pinnedCell, pinned.id == cell.id {
                    HimalayaIconButton(
                        systemImage: isCopyConfirmed ? "checkmark" : "doc.on.doc",
                        helpText: l10n.usageActivityCopyCellHelp
                    ) {
                        triggerCopyPinnedCell(pinned.copySummary)
                    }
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
        }
    }

    // MARK: - Quiet Passive Rolling 5h Local Pace Strip (Zero Fake Quota Bar)

    @ViewBuilder
    private func rolling5hPaceStrip(isDark: Bool) -> some View {
        let stripShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)

        Group {
            switch snapshot.burnRateState {
            case .unavailable:
                HStack(spacing: 8) {
                    Text(l10n.usageBurnRateLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    Text(l10n.usageBurnRateUnavailable)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .help(l10n.usageBurnRateWindowHelp(observedWindows: 0, p90Tokens: nil))

            case .quiet(let historicalP90, let windowCount):
                let p90Text = historicalP90.map { UsageViewModel.formatCompactTokens($0) }
                HStack(spacing: 8) {
                    Text(l10n.usageBurnRateLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    Text(verbatim: l10n.usageBurnRateQuiet(p90Tokens: p90Text))
                        .font(.system(size: 11, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .help(l10n.usageBurnRateWindowHelp(observedWindows: windowCount, p90Tokens: p90Text))

            case .active(_, _, _, let tokensPerHour, let costPerHourUSD, let baseline):
                let rateText = l10n.usageBurnRatePerHour(
                    tokens: UsageViewModel.formatCompactTokens(tokensPerHour),
                    cost: snapshot.hasPricedData ? UsageViewModel.formatCostUSD(costPerHourUSD) : "—"
                )

                switch baseline {
                case .insufficientHistory(let observed):
                    if paceLayout.isStacked {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text(l10n.usageBurnRateLabel)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                Spacer(minLength: 8)
                                Text(verbatim: rateText)
                                    .font(.system(size: 12, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            }
                            Text(verbatim: l10n.usageBurnRateInsufficientHistory(observed))
                                .font(.system(size: 10.5, weight: .regular))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                        }
                        .help(l10n.usageBurnRateWindowHelp(observedWindows: observed, p90Tokens: nil))
                    } else {
                        HStack(spacing: 12) {
                            Text(l10n.usageBurnRateLabel)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            Text(verbatim: rateText)
                                .font(.system(size: 12, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            Text(verbatim: l10n.usageBurnRateInsufficientHistory(observed))
                                .font(.system(size: 11, weight: .regular))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 0)
                        }
                        .help(l10n.usageBurnRateWindowHelp(observedWindows: observed, p90Tokens: nil))
                    }

                case .calibrated(let p90Tokens, let peakTokens, let ratioToP90, let paceTier):
                    let p90Str = UsageViewModel.formatCompactTokens(p90Tokens)
                    let peakStr = UsageViewModel.formatCompactTokens(peakTokens)
                    let ratioStr = formatBurnRatio(ratioToP90)
                    let ratioLabel = l10n.usageBurnRateRatioToP90(ratioStr)
                    let badgeTone: HimalayaBadgeTone = switch paceTier {
                    case .calm: .green
                    case .elevated: .amber
                    case .surge: .red
                    }
                    let paceLabel = l10n.usageBurnPaceLabel(paceTier)
                    let helpText = l10n.usageBurnRateCalibratedHelp(p90Tokens: p90Str, peakTokens: peakStr)

                    if paceLayout.isStacked {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(l10n.usageBurnRateLabel)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                Spacer(minLength: 8)
                                Text(verbatim: rateText)
                                    .font(.system(size: 12, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            }
                            HStack(spacing: 8) {
                                Text(verbatim: ratioLabel)
                                    .font(.system(size: 11, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                HimalayaBadge(paceLabel, tone: badgeTone)
                                Spacer(minLength: 0)
                            }
                        }
                        .help(helpText)
                    } else {
                        HStack(spacing: 12) {
                            Text(l10n.usageBurnRateLabel)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            Text(verbatim: rateText)
                                .font(.system(size: 12, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            Text(verbatim: "·")
                                .font(.system(size: 11))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            Text(verbatim: ratioLabel)
                                .font(.system(size: 11.5, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            HimalayaBadge(paceLabel, tone: badgeTone)
                            Spacer(minLength: 0)
                        }
                        .help(helpText)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
        .background(HimalayaColor.inputSurface(isDark), in: stripShape)
    }

    private func formatBurnRatio(_ ratio: Double) -> String {
        guard ratio.isFinite, ratio >= 0 else { return "0.0" }
        let tenths = Int64((ratio * 10.0).rounded(.toNearestOrEven))
        let intPart = tenths / 10
        let fracPart = tenths % 10
        return "\(intPart).\(fracPart)"
    }

    // MARK: - 5-Layer Nonisolated Path Heatmap Grid + O(1) Arithmetic Hit-Test

    @ViewBuilder
    private func heatmapGridSection(isDark: Bool) -> some View {
        let isCompact = rowLayout.isCompact
        let yLabelWidth: CGFloat = isCompact ? 18 : 26
        let gap: CGFloat = isCompact ? 2 : 3
        let cellHeight: CGFloat = isCompact ? 14 : 16
        let rowsCount = 7
        let totalHeight = CGFloat(rowsCount) * cellHeight + CGFloat(rowsCount - 1) * gap

        HStack(alignment: .top, spacing: 6) {
            // 7 compact weekday labels (Mon=0 ... Sun=6)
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

            let colsCount = mode == .weekdayHour
                ? UsageActivityHeatmapViewSnapshot.matrixColumnCount
                : UsageActivityHeatmapViewSnapshot.calendarWeekCount
            // Both 7×24 Weekday×Hour and 24-Week Calendar share identical 24×7 full-width geometry (zero layout shift).
            // Avoid GeometryReader completely so neither arm64 nor x86_64 emits a DisplayLink-unsafe [GeometryProxy] thunk.
            let gridSize = CGSize(width: measuredGridWidth, height: totalHeight)

            VStack(alignment: .leading, spacing: 6) {
                heatmapCanvasLayers(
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

    private func heatmapCanvasLayers(
        cols: Int,
        rows: Int,
        gap: CGFloat,
        gridSize: CGSize,
        isDark: Bool
    ) -> some View {
        let outsideCoords = mode == .weekdayHour ? snapshot.matrixOutside : snapshot.calendarOutside
        let emptyCoords = mode == .weekdayHour ? snapshot.matrixEmpty : snapshot.calendarEmpty
        let b1 = mode == .weekdayHour ? snapshot.matrixBucket1 : snapshot.calendarBucket1
        let b2 = mode == .weekdayHour ? snapshot.matrixBucket2 : snapshot.calendarBucket2
        let b3 = mode == .weekdayHour ? snapshot.matrixBucket3 : snapshot.calendarBucket3
        let b4 = mode == .weekdayHour ? snapshot.matrixBucket4 : snapshot.calendarBucket4
        let cornerRadius: CGFloat = mode == .weekdayHour ? 2.5 : 3.0
        let active = activeCell

        let emptyFill = Color.primary.opacity(isDark ? 0.10 : 0.08)
        let outsideStroke = Color.primary.opacity(isDark ? 0.12 : 0.10)
        let activeOpacity1: Double = isDark ? 0.38 : 0.32
        let activeOpacity2: Double = isDark ? 0.58 : 0.52
        let activeOpacity3: Double = isDark ? 0.78 : 0.74
        let activeOpacity4: Double = 1.0
        let lightActiveBorder = Color.primary.opacity(0.06)

        let cellW = max(1, (gridSize.width - CGFloat(cols - 1) * gap) / CGFloat(cols))
        let cellH = max(1, (gridSize.height - CGFloat(rows - 1) * gap) / CGFloat(rows))

        return ZStack(alignment: .topLeading) {
            // Layer 0a: Empty in-window cells (crisp neutral fill)
            if !emptyCoords.isEmpty {
                UsageHeatmapCellsShape(coords: emptyCoords, cols: cols, rows: rows, gap: gap, cornerRadius: cornerRadius)
                    .fill(emptyFill)
            }

            // Layer 0b: Outside-window cells (no fill + crisp 1pt inset stroke)
            if !outsideCoords.isEmpty {
                UsageHeatmapCellsShape(
                    coords: outsideCoords,
                    cols: cols,
                    rows: rows,
                    gap: gap,
                    cornerRadius: cornerRadius,
                    inset: 0.5
                )
                .stroke(outsideStroke, style: StrokeStyle(lineWidth: 1.0))
            }

            // Layers 1–4: Relative token intensity buckets (Opus high-contrast ramp + Light 0.5pt border)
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

            // Active hover / pinned selection crisp focus ring (1.5pt Color.primary.opacity(0.55))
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
                    if let hit = hitTestCell(location: value.location, cols: cols, rows: rows, gap: gap, size: gridSize) {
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
    ) -> UsageActivityCellReadout? {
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
                Text(verbatim: "00")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: "06")
                    .frame(maxWidth: .infinity, alignment: .center)
                Text(verbatim: "12")
                    .frame(maxWidth: .infinity, alignment: .center)
                Text(verbatim: "18")
                    .frame(maxWidth: .infinity, alignment: .center)
                Text(verbatim: "23")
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

            HStack(spacing: 4) {
                Text(l10n.usageActivityLegendLess)
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))

                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Color.primary.opacity(isDark ? 0.10 : 0.08))
                    .frame(width: 9, height: 9)
                legendActiveSwatch(opacity: isDark ? 0.38 : 0.32, isDark: isDark)
                legendActiveSwatch(opacity: isDark ? 0.58 : 0.52, isDark: isDark)
                legendActiveSwatch(opacity: isDark ? 0.78 : 0.74, isDark: isDark)
                legendActiveSwatch(opacity: 1.0, isDark: isDark)

                Text(l10n.usageActivityLegendMore)
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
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

// MARK: - DisplayLink-Safe Nonisolated Heatmap Shape, Hit-Test & Labels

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
