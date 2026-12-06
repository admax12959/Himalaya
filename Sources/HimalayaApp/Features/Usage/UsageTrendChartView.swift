import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Pure SwiftUI, zero-`Canvas`, zero-`GeometryReader`, DisplayLink-safe standalone Atelier trend chart.
/// Supports 4 metrics (`cost | requests | tokens | hitRate`) × 2 styles (`bar | area`),
/// click-to-focus single bucket (`toggleFocusedBucket`), Fail-Closed amber dashed bars for unpriced buckets,
/// alert bucket coloring, and 120ms Coyote-time leaf hover (`UsageScatterInteractionMachine`).
internal struct UsageTrendChartView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let series: UsageTrendSeriesSnapshot
    let activeMetric: UsageOverviewMetric
    let style: UsageTrendChartStyle
    let focusedBucketID: String?
    let l10n: L10n
    let onSelectMetric: (@MainActor (UsageOverviewMetric) -> Void)?
    let onSelectStyle: @MainActor (UsageTrendChartStyle) -> Void
    let onToggleFocusedBucket: (@MainActor (String) -> Void)?

    @State private var interaction: UsageScatterInteractionMachine = UsageScatterInteractionMachine()
    @State private var graceTimerTask: Task<Void, Never>?
    @State private var headerLayout: UsageControlBarLayoutMachine = .unmeasured

    private let plotHeight: CGFloat = 140
    private let yAxisWidth: CGFloat = 46

    /// Backward-compatible initializer preserved for legacy callers prior to Step 2.D assembly.
    init(
        series: UsageTrendSeriesSnapshot,
        style: UsageTrendChartStyle,
        l10n: L10n,
        onSelectStyle: @escaping @MainActor (UsageTrendChartStyle) -> Void
    ) {
        self.series = series
        self.activeMetric = series.metric
        self.style = style
        self.focusedBucketID = nil
        self.l10n = l10n
        self.onSelectMetric = nil
        self.onSelectStyle = onSelectStyle
        self.onToggleFocusedBucket = nil
    }

    /// Full Atelier standalone Pulse Chart initializer.
    init(
        series: UsageTrendSeriesSnapshot,
        activeMetric: UsageOverviewMetric,
        style: UsageTrendChartStyle,
        focusedBucketID: String?,
        l10n: L10n,
        onSelectMetric: (@MainActor (UsageOverviewMetric) -> Void)?,
        onSelectStyle: @escaping @MainActor (UsageTrendChartStyle) -> Void,
        onToggleFocusedBucket: (@MainActor (String) -> Void)?
    ) {
        self.series = series
        self.activeMetric = activeMetric
        self.style = style
        self.focusedBucketID = focusedBucketID
        self.l10n = l10n
        self.onSelectMetric = onSelectMetric
        self.onSelectStyle = onSelectStyle
        self.onToggleFocusedBucket = onToggleFocusedBucket
    }

    private func accentColor(isDark: Bool) -> Color {
        switch series.metric {
        case .cost, .requests, .tokens:
            return theme.accent
        case .hitRate:
            return HimalayaColor.statusGreen(isDark)
        }
    }

    private var hoveredIndex: Int? {
        guard let hoveredID = interaction.hoveredPointID else { return nil }
        return series.points.firstIndex(where: { $0.id == hoveredID })
    }

    private var focusedIndex: Int? {
        guard let focusedBucketID else { return nil }
        return series.points.firstIndex(where: { $0.id == focusedBucketID })
    }

    private var activeReadoutPoint: UsageTrendPointSnapshot? {
        if let idx = hoveredIndex, series.points.indices.contains(idx) {
            return series.points[idx]
        }
        if let idx = focusedIndex, series.points.indices.contains(idx) {
            return series.points[idx]
        }
        return nil
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let accent = accentColor(isDark: isDark)
        let validPointIDs = Set(series.points.map(\.id))

        VStack(alignment: .leading, spacing: 12) {
            headerSection(isDark: isDark, accent: accent)

            if series.points.isEmpty {
                VStack(spacing: 4) {
                    Text(l10n.usageTrendEmptyLabel)
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                }
                .frame(maxWidth: .infinity)
                .frame(height: plotHeight + 22)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(verbatim: series.yTickLabels.first ?? "")
                            .font(.system(size: 10, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Text(verbatim: series.yTickLabels.count > 1 ? series.yTickLabels[1] : "")
                            .font(.system(size: 10, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Text(verbatim: series.yTickLabels.count > 2 ? series.yTickLabels[2] : "0")
                            .font(.system(size: 10, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                    }
                    .frame(width: yAxisWidth, height: plotHeight, alignment: .trailing)

                    VStack(alignment: .leading, spacing: 6) {
                        UsageTrendPlotAreaView(
                            series: series,
                            style: style,
                            isDark: isDark,
                            accent: accent,
                            reduceMotion: reduceMotion,
                            hoveredIndex: hoveredIndex,
                            focusedIndex: focusedIndex,
                            isInteractiveFocus: onToggleFocusedBucket != nil,
                            onHoverPointID: { pointID in
                                applyInteractionEvent(.pointerHovered(nearestID: pointID))
                            },
                            onHoverExit: {
                                applyInteractionEvent(.pointerExited)
                            },
                            onTapPoint: { point in
                                guard let onToggleFocusedBucket, point.requestCount > 0 else { return }
                                HimalayaHaptics.snap()
                                onToggleFocusedBucket(point.id)
                            }
                        )
                        .frame(maxWidth: .infinity)
                        .frame(height: plotHeight)

                        UsageTrendXAxisLabelsView(
                            ticks: selectedXAxisTicks(),
                            accent: accent,
                            isDark: isDark
                        )
                    }
                }

                footerLegendRow(isDark: isDark)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let next = UsageControlBarLayoutMachine.next(from: headerLayout, width: Double(width))
            if headerLayout != next {
                headerLayout = next
            }
        }
        .onChange(of: series.points) { _, _ in
            applyInteractionEvent(.reconcilePoints(validIDs: validPointIDs))
        }
        .onDisappear {
            graceTimerTask?.cancel()
            graceTimerTask = nil
            _ = interaction.transition(.reset)
        }
    }

    // MARK: - Header Controls & Live Readout

    @ViewBuilder
    private func headerSection(isDark: Bool, accent: Color) -> some View {
        let styleToggle = UsageTrendStyleToggle(
            style: style,
            barLabel: l10n.usageTrendChartStyleBar,
            areaLabel: l10n.usageTrendChartStyleCurve,
            isDark: isDark,
            onSelect: onSelectStyle
        )

        if let onSelectMetric {
            let metricToggle = UsageTrendMetricSwitcher(
                activeMetric: activeMetric,
                l10n: l10n,
                isDark: isDark,
                onSelect: onSelectMetric
            )

            if headerLayout.isTwoRows {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        metricToggle
                        Spacer(minLength: 4)
                        styleToggle
                    }
                    readoutStrip(isDark: isDark, accent: accent)
                        .frame(minHeight: 20, alignment: .leading)
                }
            } else {
                HStack(spacing: 12) {
                    metricToggle
                    readoutStrip(isDark: isDark, accent: accent)
                    Spacer(minLength: 8)
                    styleToggle
                }
                .frame(minHeight: 28)
            }
        } else {
            HStack(spacing: 10) {
                readoutStrip(isDark: isDark, accent: accent)
                Spacer(minLength: 8)
                styleToggle
            }
            .frame(minHeight: 26)
        }
    }

    @ViewBuilder
    private func readoutStrip(isDark: Bool, accent: Color) -> some View {
        if let point = activeReadoutPoint {
            let isUnpricedCost = series.metric == .cost && point.isCompletelyUnpriced
            let dotColor: Color = if isUnpricedCost {
                HimalayaColor.statusAmber(isDark)
            } else if point.isAlert {
                HimalayaColor.statusRed(isDark)
            } else {
                accent
            }

            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)

                Text(verbatim: point.tooltipLabel)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)

                Text(verbatim: point.formattedValue)
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(
                        isUnpricedCost
                            ? HimalayaColor.statusAmber(isDark)
                            : HimalayaColor.textPrimary(isDark)
                    )
                    .lineLimit(1)

                Text(verbatim: "·")
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))

                Text(verbatim: point.requestCount == 0 ? l10n.usageTrendEmptyBucketNote : point.secondaryDetail)
                    .font(.system(size: 11, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if series.metric == .cost && point.hasUnpricedTurns {
                    Text(verbatim: l10n.usageHabitUnpricedCountMeta(point.unpricedRequestCount))
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.statusAmber(isDark))
                        .lineLimit(1)
                }
            }
        } else {
            Text(series.isHourly ? l10n.usageTrendHourlyLabel : l10n.usageTrendDailyLabel)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func footerLegendRow(isDark: Bool) -> some View {
        let showUnpricedLegend = series.metric == .cost && series.hasUnpricedBuckets
        let showAlertLegend = series.hasAlertBuckets
        let showFocusHint = onToggleFocusedBucket != nil && !headerLayout.isTwoRows && series.hasAnyData

        if showUnpricedLegend || showAlertLegend || showFocusHint {
            HStack(spacing: 14) {
                if showUnpricedLegend {
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(HimalayaColor.statusAmber(isDark).opacity(0.24))
                            .overlay(
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .stroke(
                                        HimalayaColor.statusAmber(isDark),
                                        style: StrokeStyle(lineWidth: 1, dash: [2, 1.5])
                                    )
                            )
                            .frame(width: 10, height: 8)
                        Text(l10n.usageTrendUnpricedDashedHint)
                            .font(.system(size: 10.5, weight: .regular))
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                if showAlertLegend {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(HimalayaColor.statusRed(isDark))
                            .frame(width: 6, height: 6)
                        Text(l10n.usageTrendAlertBucketHint)
                            .font(.system(size: 10.5, weight: .regular))
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: 8)

                if showFocusHint {
                    Text(l10n.usageTrendFocusBucketHint)
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.leading, yAxisWidth + 8)
        }
    }

    // MARK: - Coyote-Time Leaf Hover FSM Runner

    private func applyInteractionEvent(_ event: UsageScatterInteractionMachine.Event) {
        let effects = interaction.transition(event)
        for effect in effects {
            switch effect {
            case .none, .openTarget:
                break
            case .cancelGraceTimer:
                graceTimerTask?.cancel()
                graceTimerTask = nil
            case .scheduleGraceTimer(let generation):
                graceTimerTask?.cancel()
                graceTimerTask = Task { @MainActor in
                    do {
                        try await Task.sleep(for: .milliseconds(UsageScatterInteractionMachine.coyoteGraceMs))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    applyInteractionEvent(.graceTimerFired(generation: generation))
                }
            }
        }
    }

    private func selectedXAxisTicks() -> [UsageChartXAxisTick] {
        let count = series.points.count
        guard count > 0 else { return [] }
        if count <= 7 {
            return series.points.enumerated().map { idx, pt in
                let align: Alignment = idx == 0 ? .leading : (idx == count - 1 ? .trailing : .center)
                return UsageChartXAxisTick(
                    id: pt.id,
                    label: pt.axisLabel,
                    alignment: align,
                    isFocused: focusedBucketID == pt.id
                )
            }
        }
        let desired = 6
        var indices: [Int] = []
        indices.reserveCapacity(desired)
        for step in 0..<desired {
            let idx = Int((Double(step) * Double(count - 1) / Double(desired - 1)).rounded())
            if indices.last != idx {
                indices.append(idx)
            }
        }
        return indices.enumerated().map { pos, idx in
            let pt = series.points[idx]
            let align: Alignment = pos == 0 ? .leading : (pos == indices.count - 1 ? .trailing : .center)
            return UsageChartXAxisTick(
                id: "\(pt.id)-\(pos)",
                label: pt.axisLabel,
                alignment: align,
                isFocused: focusedBucketID == pt.id
            )
        }
    }
}

// MARK: - Zero-GeometryReader / Zero-Canvas Plot Area

private struct UsageTrendPlotAreaView: View {
    let series: UsageTrendSeriesSnapshot
    let style: UsageTrendChartStyle
    let isDark: Bool
    let accent: Color
    let reduceMotion: Bool
    let hoveredIndex: Int?
    let focusedIndex: Int?
    let isInteractiveFocus: Bool
    let onHoverPointID: @MainActor (String?) -> Void
    let onHoverExit: @MainActor () -> Void
    let onTapPoint: @MainActor (UsageTrendPointSnapshot) -> Void

    @State private var plotWidth: CGFloat = 0

    private func normalizedHeights(ySpan: Double) -> [CGFloat?] {
        series.points.map { pt in
            guard pt.hasData else { return nil }
            if series.metric == .cost && pt.isCompletelyUnpriced {
                return nil
            }
            let raw = (pt.value - series.yMin) / ySpan
            return CGFloat(min(max(raw, 0.0), 1.0))
        }
    }

    private func bucketIndex(forLocationX x: CGFloat) -> Int? {
        let count = series.points.count
        guard count > 0, plotWidth > 0, x.isFinite else { return nil }
        let slotWidth = plotWidth / CGFloat(count)
        let raw = Int(floor(x / max(1, slotWidth)))
        return min(max(raw, 0), count - 1)
    }

    var body: some View {
        let count = series.points.count
        let ySpan = max(1e-9, series.yMax - series.yMin)
        let heights = normalizedHeights(ySpan: ySpan)
        let isCostMetric = series.metric == .cost
        let redColor = HimalayaColor.statusRed(isDark)
        let amberColor = HimalayaColor.statusAmber(isDark)
        let hasFocus = focusedIndex != nil

        let normalMask: [Bool] = series.points.enumerated().map { idx, pt in
            let isUnpricedOnly = isCostMetric && pt.isCompletelyUnpriced
            let isSpecial = idx == focusedIndex || idx == hoveredIndex
            return !isUnpricedOnly && !pt.isAlert && !isSpecial
        }
        let alertMask: [Bool] = series.points.enumerated().map { idx, pt in
            let isUnpricedOnly = isCostMetric && pt.isCompletelyUnpriced
            let isSpecial = idx == focusedIndex || idx == hoveredIndex
            return !isUnpricedOnly && pt.isAlert && !isSpecial
        }
        let unpricedOnlyMask: [Bool] = series.points.map { pt in
            isCostMetric && pt.isCompletelyUnpriced
        }
        let partialUnpricedMask: [Bool] = series.points.map { pt in
            isCostMetric && pt.hasUnpricedTurns && !pt.isCompletelyUnpriced
        }

        ZStack(alignment: .bottomLeading) {
            VStack(spacing: 0) {
                UsageChartGridLine(color: HimalayaColor.borderSubtle(isDark))
                Spacer(minLength: 0)
                UsageChartGridLine(color: HimalayaColor.borderSubtle(isDark))
                Spacer(minLength: 0)
                Rectangle()
                    .fill(HimalayaColor.borderSubtle(isDark))
                    .frame(height: 1)
            }

            if let crosshairIdx = hoveredIndex ?? focusedIndex, count > 0 {
                UsageTrendCrosshairShape(count: count, targetIndex: crosshairIdx)
                    .fill(
                        crosshairIdx == focusedIndex
                            ? accent.opacity(0.42)
                            : HimalayaColor.borderControl(isDark)
                    )
            }

            if series.hasAnyData {
                switch style {
                case .bar:
                    UsageTrendMaskedBarsShape(normalizedHeights: heights, mask: normalMask)
                        .fill(accent.opacity(hasFocus ? 0.24 : (hoveredIndex == nil ? 0.84 : 0.56)))

                    UsageTrendMaskedBarsShape(normalizedHeights: heights, mask: alertMask)
                        .fill(redColor.opacity(hasFocus ? 0.28 : (hoveredIndex == nil ? 0.86 : 0.60)))

                    if let focusedIndex, series.points.indices.contains(focusedIndex) {
                        let focusedPt = series.points[focusedIndex]
                        if !(isCostMetric && focusedPt.isCompletelyUnpriced) {
                            UsageSingleBarShape(normalizedHeights: heights, targetIndex: focusedIndex)
                                .fill(focusedPt.isAlert ? redColor : accent)
                        }
                    }

                    if let hoveredIndex, hoveredIndex != focusedIndex, series.points.indices.contains(hoveredIndex) {
                        let hoveredPt = series.points[hoveredIndex]
                        if !(isCostMetric && hoveredPt.isCompletelyUnpriced) {
                            UsageSingleBarShape(normalizedHeights: heights, targetIndex: hoveredIndex)
                                .fill(hoveredPt.isAlert ? redColor : accent)
                        }
                    }

                    // Fail-Closed amber dashed bars for completely unpriced cost buckets
                    if isCostMetric && series.hasUnpricedBuckets {
                        UsageUnpricedDashedBarsShape(
                            count: count,
                            mask: unpricedOnlyMask,
                            focusedIndex: focusedIndex,
                            hoveredIndex: hoveredIndex,
                            fixedHeight: 24
                        )
                        .fill(amberColor.opacity(hasFocus ? 0.20 : 0.28))

                        UsageUnpricedDashedBarsShape(
                            count: count,
                            mask: unpricedOnlyMask,
                            focusedIndex: focusedIndex,
                            hoveredIndex: hoveredIndex,
                            fixedHeight: 24
                        )
                        .stroke(
                            amberColor.opacity(hasFocus ? 0.65 : 0.92),
                            style: StrokeStyle(lineWidth: 1.5, dash: [3, 2])
                        )

                        UsageTrendMaskedBarsShape(normalizedHeights: heights, mask: partialUnpricedMask)
                            .stroke(
                                amberColor.opacity(0.85),
                                style: StrokeStyle(lineWidth: 1.25, dash: [3, 2])
                            )
                    }

                case .area:
                    UsageAreaFillShape(normalizedHeights: heights)
                        .fill(
                            LinearGradient(
                                colors: [accent.opacity(0.22), accent.opacity(0.01)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    UsageAreaLineShape(normalizedHeights: heights)
                        .stroke(
                            accent,
                            style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
                        )

                    UsageAreaDotsShape(
                        normalizedHeights: heights,
                        mask: normalMask,
                        radius: 2.5
                    )
                    .fill(accent.opacity(hasFocus ? 0.35 : 0.75))

                    UsageAreaDotsShape(
                        normalizedHeights: heights,
                        mask: alertMask,
                        radius: 3.5
                    )
                    .fill(redColor.opacity(hasFocus ? 0.45 : 0.95))

                    if isCostMetric && series.hasUnpricedBuckets {
                        UsageUnpricedDashedBarsShape(
                            count: count,
                            mask: unpricedOnlyMask,
                            focusedIndex: focusedIndex,
                            hoveredIndex: hoveredIndex,
                            fixedHeight: 16
                        )
                        .stroke(
                            amberColor.opacity(0.88),
                            style: StrokeStyle(lineWidth: 1.5, dash: [3, 2])
                        )
                    }

                    if let focusedIndex, series.points.indices.contains(focusedIndex) {
                        let pt = series.points[focusedIndex]
                        let dotColor = pt.isAlert ? redColor : accent
                        UsageSinglePointDotShape(normalizedHeights: heights, targetIndex: focusedIndex, radius: 5.0)
                            .fill(HimalayaColor.cardSurface(isDark))
                        UsageSinglePointDotShape(normalizedHeights: heights, targetIndex: focusedIndex, radius: 5.0)
                            .stroke(dotColor, lineWidth: 2.2)
                    }

                    if let hoveredIndex, series.points.indices.contains(hoveredIndex) {
                        let pt = series.points[hoveredIndex]
                        let dotColor = (isCostMetric && pt.isCompletelyUnpriced)
                            ? amberColor
                            : (pt.isAlert ? redColor : accent)
                        UsageSinglePointDotShape(normalizedHeights: heights, targetIndex: hoveredIndex, radius: 4.5)
                            .fill(dotColor)
                        UsageSinglePointDotShape(normalizedHeights: heights, targetIndex: hoveredIndex, radius: 5.5)
                            .stroke(HimalayaColor.cardSurface(isDark), lineWidth: 1.5)
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            if width > 0, abs(plotWidth - width) > 0.5 {
                plotWidth = width
            }
        }
        .onContinuousHover { phase in
            switch phase {
            case .active(let location):
                if let idx = bucketIndex(forLocationX: location.x), series.points.indices.contains(idx) {
                    onHoverPointID(series.points[idx].id)
                } else {
                    onHoverPointID(nil)
                }
            case .ended:
                onHoverExit()
            }
        }
        .onTapGesture(coordinateSpace: .local) { location in
            guard isInteractiveFocus,
                  let idx = bucketIndex(forLocationX: location.x),
                  series.points.indices.contains(idx) else {
                return
            }
            onTapPoint(series.points[idx])
        }
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoveredIndex)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: focusedIndex)
    }
}

// MARK: - X-Axis Labels & Gridlines (DisplayLink-Safe)

private struct UsageTrendXAxisLabelsView: View {
    let ticks: [UsageChartXAxisTick]
    let accent: Color
    let isDark: Bool

    var body: some View {
        HStack(spacing: 0) {
            ForEach(ticks) { @Sendable tick in
                UsageChartXAxisTickView(
                    label: tick.label,
                    alignment: tick.alignment,
                    isFocused: tick.isFocused,
                    accent: accent,
                    isDark: isDark
                )
            }
        }
        .frame(maxWidth: .infinity)
    }
}

private struct UsageChartXAxisTick: Identifiable, Sendable, Equatable {
    let id: String
    let label: String
    let alignment: Alignment
    let isFocused: Bool

    nonisolated init(id: String, label: String, alignment: Alignment, isFocused: Bool) {
        self.id = id
        self.label = label
        self.alignment = alignment
        self.isFocused = isFocused
    }
}

private struct UsageChartXAxisTickView: View {
    let label: String
    let alignment: Alignment
    let isFocused: Bool
    let accent: Color
    let isDark: Bool

    nonisolated init(label: String, alignment: Alignment, isFocused: Bool, accent: Color, isDark: Bool) {
        self.label = label
        self.alignment = alignment
        self.isFocused = isFocused
        self.accent = accent
        self.isDark = isDark
    }

    var body: some View {
        Text(verbatim: label)
            .font(.system(size: 10, weight: isFocused ? .semibold : .regular))
            .monospacedDigit()
            .foregroundStyle(isFocused ? accent : HimalayaColor.textTertiary(isDark))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: alignment)
    }
}

private struct UsageChartGridLine: View {
    let color: Color

    var body: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(height: 1)
            .overlay(
                UsageHorizontalDashedLine()
                    .stroke(color.opacity(0.65), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            )
    }
}

// MARK: - Pure Nonisolated Chart Shapes (DisplayLink-Safe)

private struct UsageHorizontalDashedLine: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width.isFinite, rect.height.isFinite, rect.width > 0 else { return path }
        let y = rect.midY
        path.move(to: CGPoint(x: rect.minX, y: y))
        path.addLine(to: CGPoint(x: rect.maxX, y: y))
        return path
    }
}

private struct UsageTrendCrosshairShape: Shape {
    let count: Int
    let targetIndex: Int

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard count > 0, targetIndex >= 0, targetIndex < count,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0 else {
            return path
        }
        let slotWidth = rect.width / CGFloat(count)
        let centerX = count == 1 ? rect.midX : rect.minX + (CGFloat(targetIndex) + 0.5) * slotWidth
        let snappedX = max(rect.minX, min(rect.maxX - 1, round(centerX)))
        path.addRect(CGRect(x: snappedX, y: rect.minY, width: 1, height: rect.height))
        return path
    }
}

private struct UsageTrendMaskedBarsShape: Shape {
    let normalizedHeights: [CGFloat?]
    let mask: [Bool]

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = normalizedHeights.count
        guard count > 0, mask.count == count,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0 else {
            return path
        }

        let slotWidth = rect.width / CGFloat(count)
        let barWidth = min(30, max(3, slotWidth * 0.56))
        let topPad: CGFloat = 8
        let usableHeight = max(1, rect.height - topPad)

        for idx in 0..<count {
            guard mask[idx], let h = normalizedHeights[idx], h.isFinite else { continue }
            let barHeight = max(3, h * usableHeight)
            let x = rect.minX + (CGFloat(idx) + 0.5) * slotWidth - barWidth / 2.0
            let y = rect.maxY - barHeight
            let radius = min(4.0, barWidth / 2.0, barHeight)
            addTopRoundedBar(to: &path, rect: CGRect(x: x, y: y, width: barWidth, height: barHeight), radius: radius)
        }
        return path
    }
}

private struct UsageSingleBarShape: Shape {
    let normalizedHeights: [CGFloat?]
    let targetIndex: Int

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = normalizedHeights.count
        guard count > 0, targetIndex >= 0, targetIndex < count,
              let h = normalizedHeights[targetIndex], h.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0 else {
            return path
        }
        let slotWidth = rect.width / CGFloat(count)
        let barWidth = min(30, max(3, slotWidth * 0.56))
        let topPad: CGFloat = 8
        let usableHeight = max(1, rect.height - topPad)
        let barHeight = max(3, h * usableHeight)
        let x = rect.minX + (CGFloat(targetIndex) + 0.5) * slotWidth - barWidth / 2.0
        let y = rect.maxY - barHeight
        let radius = min(4.0, barWidth / 2.0, barHeight)
        addTopRoundedBar(to: &path, rect: CGRect(x: x, y: y, width: barWidth, height: barHeight), radius: radius)
        return path
    }
}

private struct UsageUnpricedDashedBarsShape: Shape {
    let count: Int
    let mask: [Bool]
    let focusedIndex: Int?
    let hoveredIndex: Int?
    let fixedHeight: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard count > 0, mask.count == count,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0 else {
            return path
        }
        let slotWidth = rect.width / CGFloat(count)
        let barWidth = min(30, max(4, slotWidth * 0.56))
        let barHeight = min(fixedHeight, max(6, rect.height - 10))
        _ = focusedIndex
        _ = hoveredIndex

        for idx in 0..<count where mask[idx] {
            let x = rect.minX + (CGFloat(idx) + 0.5) * slotWidth - barWidth / 2.0
            let y = rect.maxY - barHeight
            let radius = min(4.0, barWidth / 2.0, barHeight)
            addTopRoundedBar(to: &path, rect: CGRect(x: x, y: y, width: barWidth, height: barHeight), radius: radius)
        }
        return path
    }
}

private nonisolated func addTopRoundedBar(to path: inout Path, rect: CGRect, radius: CGFloat) {
    let r = max(0, min(radius, rect.width / 2.0, rect.height))
    path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
    path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
    path.addQuadCurve(
        to: CGPoint(x: rect.minX + r, y: rect.minY),
        control: CGPoint(x: rect.minX, y: rect.minY)
    )
    path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
    path.addQuadCurve(
        to: CGPoint(x: rect.maxX, y: rect.minY + r),
        control: CGPoint(x: rect.maxX, y: rect.minY)
    )
    path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
    path.closeSubpath()
}

private struct UsageAreaLineShape: Shape {
    let normalizedHeights: [CGFloat?]

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = normalizedHeights.count
        guard count > 0, rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0 else {
            return path
        }

        let slotWidth = rect.width / CGFloat(count)
        let topPad: CGFloat = 8
        let usableHeight = max(1, rect.height - topPad)
        var started = false

        for idx in 0..<count {
            let h = normalizedHeights[idx] ?? 0
            let x = count == 1 ? rect.midX : rect.minX + (CGFloat(idx) + 0.5) * slotWidth
            let y = rect.maxY - max(1, h * usableHeight)
            let pt = CGPoint(x: x, y: y)
            if !started {
                path.move(to: pt)
                started = true
            } else {
                path.addLine(to: pt)
            }
        }
        return path
    }
}

private struct UsageAreaFillShape: Shape {
    let normalizedHeights: [CGFloat?]

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = normalizedHeights.count
        guard count > 0, rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0 else {
            return path
        }

        let slotWidth = rect.width / CGFloat(count)
        let topPad: CGFloat = 8
        let usableHeight = max(1, rect.height - topPad)
        let firstX = count == 1 ? rect.midX : rect.minX + 0.5 * slotWidth
        let lastX = count == 1 ? rect.midX : rect.minX + (CGFloat(count) - 0.5) * slotWidth

        path.move(to: CGPoint(x: firstX, y: rect.maxY))
        for idx in 0..<count {
            let h = normalizedHeights[idx] ?? 0
            let x = count == 1 ? rect.midX : rect.minX + (CGFloat(idx) + 0.5) * slotWidth
            let y = rect.maxY - max(1, h * usableHeight)
            path.addLine(to: CGPoint(x: x, y: y))
        }
        path.addLine(to: CGPoint(x: lastX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

private struct UsageAreaDotsShape: Shape {
    let normalizedHeights: [CGFloat?]
    let mask: [Bool]
    let radius: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = normalizedHeights.count
        guard count > 0, mask.count == count,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0 else {
            return path
        }
        let slotWidth = rect.width / CGFloat(count)
        let topPad: CGFloat = 8
        let usableHeight = max(1, rect.height - topPad)

        for idx in 0..<count {
            guard mask[idx], let h = normalizedHeights[idx], h.isFinite else { continue }
            let x = count == 1 ? rect.midX : rect.minX + (CGFloat(idx) + 0.5) * slotWidth
            let y = rect.maxY - max(2, h * usableHeight)
            path.addEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
        }
        return path
    }
}

private struct UsageSinglePointDotShape: Shape {
    let normalizedHeights: [CGFloat?]
    let targetIndex: Int
    let radius: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = normalizedHeights.count
        guard count > 0, targetIndex >= 0, targetIndex < count,
              let h = normalizedHeights[targetIndex], h.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0 else {
            return path
        }
        let slotWidth = rect.width / CGFloat(count)
        let topPad: CGFloat = 8
        let usableHeight = max(1, rect.height - topPad)
        let x = count == 1 ? rect.midX : rect.minX + (CGFloat(targetIndex) + 0.5) * slotWidth
        let y = rect.maxY - max(2, h * usableHeight)
        path.addEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
        return path
    }
}

// MARK: - Explicit Hover Phase for Trend Controls (Zero Loose Hover Booleans)

private enum UsageTrendControlHoverPhase: Equatable, Sendable {
    case idle
    case hovered
}

// MARK: - 4-Metric Segmented Switcher

private struct UsageTrendMetricSwitcher: View {
    let activeMetric: UsageOverviewMetric
    let l10n: L10n
    let isDark: Bool
    let onSelect: @MainActor (UsageOverviewMetric) -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        HStack(spacing: 2) {
            UsageTrendPillOptionButton(
                title: l10n.usageTrendMetricCost,
                isActive: activeMetric == .cost,
                isDark: isDark,
                action: { onSelect(.cost) }
            )
            UsageTrendPillOptionButton(
                title: l10n.usageTrendMetricRequests,
                isActive: activeMetric == .requests,
                isDark: isDark,
                action: { onSelect(.requests) }
            )
            UsageTrendPillOptionButton(
                title: l10n.usageTrendMetricTokens,
                isActive: activeMetric == .tokens,
                isDark: isDark,
                action: { onSelect(.tokens) }
            )
            UsageTrendPillOptionButton(
                title: l10n.usageTrendMetricHitRate,
                isActive: activeMetric == .hitRate,
                isDark: isDark,
                action: { onSelect(.hitRate) }
            )
        }
        .padding(2)
        .background(HimalayaColor.segmentedTrack(isDark), in: shape)
        .overlay(
            shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1)
        )
    }
}

// MARK: - Bar / Curve Segmented Switcher

private struct UsageTrendStyleToggle: View {
    let style: UsageTrendChartStyle
    let barLabel: String
    let areaLabel: String
    let isDark: Bool
    let onSelect: @MainActor (UsageTrendChartStyle) -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        HStack(spacing: 2) {
            UsageTrendPillOptionButton(
                title: barLabel,
                isActive: style == .bar,
                isDark: isDark,
                action: { onSelect(.bar) }
            )
            UsageTrendPillOptionButton(
                title: areaLabel,
                isActive: style == .area,
                isDark: isDark,
                action: { onSelect(.area) }
            )
        }
        .padding(2)
        .background(HimalayaColor.segmentedTrack(isDark), in: shape)
        .overlay(
            shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1)
        )
    }
}

private struct UsageTrendPillOptionButton: View {
    let title: String
    let isActive: Bool
    let isDark: Bool
    let action: @MainActor () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isFocused: Bool
    @State private var hoverPhase: UsageTrendControlHoverPhase = .idle
    @State private var isKeyboardFocused = false

    private let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

    var body: some View {
        let bgColor: Color = if isActive {
            HimalayaColor.cardSurface(isDark)
        } else if hoverPhase == .hovered {
            HimalayaColor.hoverNeutral(isDark)
        } else {
            Color.clear
        }

        Button {
            HimalayaHaptics.snap()
            action()
        } label: {
            Text(verbatim: title)
                .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                .foregroundStyle(
                    isActive
                        ? HimalayaColor.textPrimary(isDark)
                        : HimalayaColor.textSecondary(isDark)
                )
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(bgColor, in: shape)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
                .frame(minHeight: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focused($isFocused)
        .focusEffectDisabled()
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isActive)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .onHover { hovering in
            hoverPhase = hovering ? .hovered : .idle
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}
