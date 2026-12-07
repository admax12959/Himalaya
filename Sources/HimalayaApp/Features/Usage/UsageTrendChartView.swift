import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Pure SwiftUI, zero-`Canvas`, zero-`GeometryReader`, DisplayLink-safe standalone Atelier trend chart.
/// Supports 4 metrics (`cost | requests | tokens | hitRate`) × 2 styles (`bar | area`),
/// click-to-focus single bucket, Fail-Closed amber dashed bars for unpriced buckets,
/// alert bucket coloring, and 120ms Coyote-time leaf hover (`UsageCoyoteHoverController`).
internal struct UsageTrendChartView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let series: UsageTrendSeriesSnapshot
    let activeMetric: UsageOverviewMetric
    let style: UsageTrendChartStyle
    let focusedBucketID: String?
    let l10n: L10n
    let onSelectMetric: @MainActor @Sendable (UsageOverviewMetric) -> Void
    let onSelectStyle: @MainActor @Sendable (UsageTrendChartStyle) -> Void
    let onToggleFocusedBucket: (@MainActor @Sendable (String) -> Void)?

    @State private var hoverController = UsageCoyoteHoverController()
    @State private var headerLayout: UsageControlBarLayoutMachine = .unmeasured

    private static let plotHeight: CGFloat = 140
    private static let yAxisWidth: CGFloat = 46

    private var hoveredIndex: Int? {
        hoverController.hoveredPointID.flatMap { id in series.points.firstIndex(where: { $0.id == id }) }
    }

    private var focusedIndex: Int? {
        focusedBucketID.flatMap { id in series.points.firstIndex(where: { $0.id == id }) }
    }

    private var activeReadoutPoint: UsageTrendPointSnapshot? {
        if let idx = hoveredIndex, series.points.indices.contains(idx) { return series.points[idx] }
        if let idx = focusedIndex, series.points.indices.contains(idx) { return series.points[idx] }
        return nil
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let accent = series.metric == .hitRate ? HimalayaColor.statusGreen(isDark) : theme.accent

        VStack(alignment: .leading, spacing: 12) {
            headerSection(isDark: isDark, accent: accent)

            if series.points.isEmpty {
                Text(l10n.usageTrendEmptyLabel)
                    .font(.system(size: 11.5))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .frame(maxWidth: .infinity).frame(height: Self.plotHeight + 22)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .trailing, spacing: 0) {
                        yTickLabel(series.yTickLabels.first ?? "", isDark: isDark)
                        Spacer(minLength: 0)
                        yTickLabel(series.yTickLabels.count > 1 ? series.yTickLabels[1] : "", isDark: isDark)
                        Spacer(minLength: 0)
                        yTickLabel(series.yTickLabels.count > 2 ? series.yTickLabels[2] : "0", isDark: isDark)
                    }
                    .frame(width: Self.yAxisWidth, height: Self.plotHeight, alignment: .trailing)

                    VStack(alignment: .leading, spacing: 6) {
                        UsageTrendPlotAreaView(
                            series: series, style: style, isDark: isDark, accent: accent,
                            reduceMotion: reduceMotion, hoveredIndex: hoveredIndex, focusedIndex: focusedIndex,
                            isInteractiveFocus: onToggleFocusedBucket != nil,
                            onHoverPointID: { hoverController.send(.pointerHovered(nearestID: $0)) },
                            onHoverExit: { hoverController.send(.pointerExited) },
                            onTapPoint: { point in
                                guard let onToggleFocusedBucket, point.requestCount > 0 else { return }
                                HimalayaHaptics.snap()
                                onToggleFocusedBucket(point.id)
                            }
                        )
                        .frame(maxWidth: .infinity).frame(height: Self.plotHeight)

                        UsageTrendXAxisLabelsView(ticks: selectedXAxisTicks(), accent: accent, isDark: isDark)
                    }
                }

                footerLegendRow(isDark: isDark)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .usageObserveWidth { width in
            let next = UsageControlBarLayoutMachine.next(from: headerLayout, width: Double(width))
            if headerLayout != next { headerLayout = next }
        }
        .onChange(of: series.points) { _, newPoints in
            hoverController.send(.reconcilePoints(validIDs: Set(newPoints.map(\.id))))
        }
        .onDisappear { hoverController.reset() }
    }

    private func yTickLabel(_ text: String, isDark: Bool) -> some View {
        Text(verbatim: text).font(.system(size: 10)).monospacedDigit()
            .foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
    }

    @ViewBuilder
    private func headerSection(isDark: Bool, accent: Color) -> some View {
        let metricToggle = UsageCompactSegmentedBar(
            options: [
                UsageCompactSegmentOption(.cost, title: l10n.usageTrendMetricCost),
                UsageCompactSegmentOption(.requests, title: l10n.usageTrendMetricRequests),
                UsageCompactSegmentOption(.tokens, title: l10n.usageTrendMetricTokens),
                UsageCompactSegmentOption(.hitRate, title: l10n.usageTrendMetricHitRate)
            ],
            selection: activeMetric, isDark: isDark, onSelect: onSelectMetric
        )
        let styleToggle = UsageCompactSegmentedBar(
            options: [
                UsageCompactSegmentOption(.bar, title: l10n.usageTrendChartStyleBar),
                UsageCompactSegmentOption(.area, title: l10n.usageTrendChartStyleCurve)
            ],
            selection: style, isDark: isDark, onSelect: onSelectStyle
        )

        if headerLayout.isTwoRows {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) { metricToggle; Spacer(minLength: 4); styleToggle }
                readoutStrip(isDark: isDark, accent: accent).frame(minHeight: 20, alignment: .leading)
            }
        } else {
            HStack(spacing: 12) { metricToggle; readoutStrip(isDark: isDark, accent: accent); Spacer(minLength: 8); styleToggle }
                .frame(minHeight: 28)
        }
    }

    @ViewBuilder
    private func readoutStrip(isDark: Bool, accent: Color) -> some View {
        if let point = activeReadoutPoint {
            let isUnpricedCost = series.metric == .cost && point.isCompletelyUnpriced
            let dotColor = isUnpricedCost ? HimalayaColor.statusAmber(isDark) : (point.isAlert ? HimalayaColor.statusRed(isDark) : accent)

            HStack(spacing: 6) {
                Circle().fill(dotColor).frame(width: 6, height: 6)
                Text(verbatim: point.tooltipLabel).font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1)
                Text(verbatim: point.formattedValue).font(.system(size: 11.5, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(isUnpricedCost ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textPrimary(isDark)).lineLimit(1)
                Text(verbatim: "·").font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                Text(verbatim: point.requestCount == 0 ? l10n.usageTrendEmptyBucketNote : point.secondaryDetail)
                    .font(.system(size: 11)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1).truncationMode(.tail)
                if series.metric == .cost && point.hasUnpricedTurns {
                    Text(verbatim: l10n.usageHabitUnpricedCountMeta(point.unpricedRequestCount))
                        .font(.system(size: 10.5, weight: .medium)).monospacedDigit()
                        .foregroundStyle(HimalayaColor.statusAmber(isDark)).lineLimit(1)
                }
            }
        } else {
            Text(series.isHourly ? l10n.usageTrendHourlyLabel : l10n.usageTrendDailyLabel)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
        }
    }

    @ViewBuilder
    private func footerLegendRow(isDark: Bool) -> some View {
        let showUnpriced = series.metric == .cost && series.hasUnpricedBuckets
        let showAlert = series.hasAlertBuckets
        let showFocusHint = onToggleFocusedBucket != nil && !headerLayout.isTwoRows && series.hasAnyData

        if showUnpriced || showAlert || showFocusHint {
            HStack(spacing: 14) {
                if showUnpriced {
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(HimalayaColor.statusAmber(isDark).opacity(0.24))
                            .overlay(
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .stroke(HimalayaColor.statusAmber(isDark), style: StrokeStyle(lineWidth: 1, dash: [2, 1.5]))
                            )
                            .frame(width: 10, height: 8)
                        Text(l10n.usageTrendUnpricedDashedHint).font(.system(size: 10.5))
                            .foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1).truncationMode(.tail)
                    }
                }
                if showAlert {
                    HStack(spacing: 5) {
                        Circle().fill(HimalayaColor.statusRed(isDark)).frame(width: 6, height: 6)
                        Text(l10n.usageTrendAlertBucketHint).font(.system(size: 10.5))
                            .foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1).truncationMode(.tail)
                    }
                }
                Spacer(minLength: 8)
                if showFocusHint {
                    Text(l10n.usageTrendFocusBucketHint).font(.system(size: 10.5))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1).truncationMode(.tail)
                }
            }
            .padding(.leading, Self.yAxisWidth + 8)
        }
    }

    private func selectedXAxisTicks() -> [UsageChartXAxisTick] {
        let count = series.points.count
        guard count > 0 else { return [] }
        let indices: [Int]
        if count <= 7 {
            indices = Array(0..<count)
        } else {
            var picked: [Int] = []
            picked.reserveCapacity(6)
            for step in 0..<6 {
                let idx = Int((Double(step) * Double(count - 1) / 5.0).rounded())
                if picked.last != idx { picked.append(idx) }
            }
            indices = picked
        }
        return indices.enumerated().map { pos, idx in
            let pt = series.points[idx]
            let align: Alignment = pos == 0 ? .leading : (pos == indices.count - 1 ? .trailing : .center)
            return UsageChartXAxisTick(
                id: count <= 7 ? pt.id : "\(pt.id)-\(pos)",
                label: pt.axisLabel, alignment: align, isFocused: focusedBucketID == pt.id
            )
        }
    }
}

// MARK: - Zero-GeometryReader / Zero-Canvas Plot Area

private struct UsageTrendPlotSample: Sendable {
    let normalizedHeight: CGFloat?
    let isAlert: Bool
    let isUnpricedOnly: Bool
    let isPartialUnpriced: Bool
}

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

    private func buildSamples() -> [UsageTrendPlotSample] {
        let ySpan = max(1e-9, series.yMax - series.yMin)
        let isCost = series.metric == .cost
        return series.points.map { pt in
            let unpricedOnly = isCost && pt.isCompletelyUnpriced
            let height: CGFloat? = (pt.hasData && !unpricedOnly)
                ? CGFloat(min(max((pt.value - series.yMin) / ySpan, 0.0), 1.0)) : nil
            return UsageTrendPlotSample(
                normalizedHeight: height, isAlert: pt.isAlert, isUnpricedOnly: unpricedOnly,
                isPartialUnpriced: isCost && pt.hasUnpricedTurns && !pt.isCompletelyUnpriced
            )
        }
    }

    private func bucketIndex(forLocationX x: CGFloat) -> Int? {
        let count = series.points.count
        guard count > 0, plotWidth > 0, x.isFinite else { return nil }
        return min(max(Int(floor(x / max(1, plotWidth / CGFloat(count)))), 0), count - 1)
    }

    var body: some View {
        let samples = buildSamples()
        let count = samples.count
        let isCostMetric = series.metric == .cost
        let redColor = HimalayaColor.statusRed(isDark)
        let amberColor = HimalayaColor.statusAmber(isDark)
        let hasFocus = focusedIndex != nil

        ZStack(alignment: .bottomLeading) {
            UsageTrendDashedGridShape()
                .stroke(HimalayaColor.borderSubtle(isDark).opacity(0.65), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            Rectangle().fill(HimalayaColor.borderSubtle(isDark)).frame(height: 1)

            if let crosshairIdx = hoveredIndex ?? focusedIndex, count > 0 {
                UsageTrendCrosshairShape(count: count, targetIndex: crosshairIdx)
                    .fill(crosshairIdx == focusedIndex ? accent.opacity(0.42) : HimalayaColor.borderControl(isDark))
            }

            if series.hasAnyData {
                switch style {
                case .bar:
                    UsageTrendBarsShape(samples: samples, filter: .normal(focusedIndex, hoveredIndex))
                        .fill(accent.opacity(hasFocus ? 0.24 : (hoveredIndex == nil ? 0.84 : 0.56)))
                    UsageTrendBarsShape(samples: samples, filter: .alert(focusedIndex, hoveredIndex))
                        .fill(redColor.opacity(hasFocus ? 0.28 : (hoveredIndex == nil ? 0.86 : 0.60)))
                    if let focusedIndex, samples.indices.contains(focusedIndex), !samples[focusedIndex].isUnpricedOnly {
                        UsageTrendBarsShape(samples: samples, filter: .single(focusedIndex))
                            .fill(samples[focusedIndex].isAlert ? redColor : accent)
                    }
                    if let hoveredIndex, hoveredIndex != focusedIndex, samples.indices.contains(hoveredIndex), !samples[hoveredIndex].isUnpricedOnly {
                        UsageTrendBarsShape(samples: samples, filter: .single(hoveredIndex))
                            .fill(samples[hoveredIndex].isAlert ? redColor : accent)
                    }
                    if isCostMetric && series.hasUnpricedBuckets {
                        UsageTrendBarsShape(samples: samples, filter: .unpricedOnly(24))
                            .fill(amberColor.opacity(hasFocus ? 0.20 : 0.28))
                        UsageTrendBarsShape(samples: samples, filter: .unpricedOnly(24))
                            .stroke(amberColor.opacity(hasFocus ? 0.65 : 0.92), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                        UsageTrendBarsShape(samples: samples, filter: .partialUnpriced)
                            .stroke(amberColor.opacity(0.85), style: StrokeStyle(lineWidth: 1.25, dash: [3, 2]))
                    }

                case .area:
                    UsageTrendAreaShape(samples: samples, closed: true)
                        .fill(LinearGradient(colors: [accent.opacity(0.22), accent.opacity(0.01)], startPoint: .top, endPoint: .bottom))
                    UsageTrendAreaShape(samples: samples, closed: false)
                        .stroke(accent, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    UsageTrendDotsShape(samples: samples, filter: .normal(focusedIndex, hoveredIndex), radius: 2.5)
                        .fill(accent.opacity(hasFocus ? 0.35 : 0.75))
                    UsageTrendDotsShape(samples: samples, filter: .alert(focusedIndex, hoveredIndex), radius: 3.5)
                        .fill(redColor.opacity(hasFocus ? 0.45 : 0.95))
                    if isCostMetric && series.hasUnpricedBuckets {
                        UsageTrendBarsShape(samples: samples, filter: .unpricedOnly(16))
                            .stroke(amberColor.opacity(0.88), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                    }
                    if let focusedIndex, samples.indices.contains(focusedIndex) {
                        UsageTrendDotsShape(samples: samples, filter: .single(focusedIndex), radius: 5.0)
                            .fill(HimalayaColor.cardSurface(isDark))
                        UsageTrendDotsShape(samples: samples, filter: .single(focusedIndex), radius: 5.0)
                            .stroke(samples[focusedIndex].isAlert ? redColor : accent, lineWidth: 2.2)
                    }
                    if let hoveredIndex, samples.indices.contains(hoveredIndex) {
                        let s = samples[hoveredIndex]
                        let dotColor = s.isUnpricedOnly ? amberColor : (s.isAlert ? redColor : accent)
                        UsageTrendDotsShape(samples: samples, filter: .single(hoveredIndex), radius: 4.5).fill(dotColor)
                        UsageTrendDotsShape(samples: samples, filter: .single(hoveredIndex), radius: 5.5)
                            .stroke(HimalayaColor.cardSurface(isDark), lineWidth: 1.5)
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .usageObserveWidth { width in
            if abs(plotWidth - width) > 0.5 { plotWidth = width }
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
            guard isInteractiveFocus, let idx = bucketIndex(forLocationX: location.x), series.points.indices.contains(idx) else { return }
            onTapPoint(series.points[idx])
        }
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoveredIndex)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: focusedIndex)
    }
}

// MARK: - X-Axis Labels (DisplayLink-Safe `@Sendable ForEach`)

private struct UsageChartXAxisTick: Identifiable, Sendable, Equatable {
    let id: String; let label: String; let alignment: Alignment; let isFocused: Bool
}

private struct UsageTrendXAxisLabelsView: View {
    let ticks: [UsageChartXAxisTick]; let accent: Color; let isDark: Bool

    var body: some View {
        let accentColor = accent, dark = isDark
        HStack(spacing: 0) {
            ForEach(ticks) { @Sendable tick in
                UsageChartXAxisTickView(label: tick.label, alignment: tick.alignment, isFocused: tick.isFocused, accent: accentColor, isDark: dark)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

private struct UsageChartXAxisTickView: View {
    let label: String; let alignment: Alignment; let isFocused: Bool; let accent: Color; let isDark: Bool

    nonisolated init(label: String, alignment: Alignment, isFocused: Bool, accent: Color, isDark: Bool) {
        self.label = label; self.alignment = alignment; self.isFocused = isFocused; self.accent = accent; self.isDark = isDark
    }

    var body: some View {
        Text(verbatim: label).font(.system(size: 10, weight: isFocused ? .semibold : .regular)).monospacedDigit()
            .foregroundStyle(isFocused ? accent : HimalayaColor.textTertiary(isDark))
            .lineLimit(1).frame(maxWidth: .infinity, alignment: alignment)
    }
}

// MARK: - Pure Nonisolated Chart Shapes (DisplayLink-Safe)

private enum UsageTrendSampleFilter: Sendable {
    case normal(Int?, Int?), alert(Int?, Int?), single(Int), unpricedOnly(CGFloat), partialUnpriced

    nonisolated func matches(index: Int, sample: UsageTrendPlotSample) -> Bool {
        switch self {
        case .normal(let a, let b): return !sample.isUnpricedOnly && !sample.isAlert && index != a && index != b
        case .alert(let a, let b): return !sample.isUnpricedOnly && sample.isAlert && index != a && index != b
        case .single(let target): return index == target
        case .unpricedOnly: return sample.isUnpricedOnly
        case .partialUnpriced: return sample.isPartialUnpriced
        }
    }
}

private nonisolated func trendSlotCenterX(index: Int, count: Int, in rect: CGRect) -> CGFloat {
    count == 1 ? rect.midX : rect.minX + (CGFloat(index) + 0.5) * (rect.width / CGFloat(count))
}

private nonisolated func isValidTrendRect(_ rect: CGRect) -> Bool {
    rect.width.isFinite && rect.height.isFinite && rect.width > 0 && rect.height > 0
}

private struct UsageTrendDashedGridShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard isValidTrendRect(rect) else { return path }
        for y in [rect.minY + 0.5, round(rect.midY) + 0.5] {
            path.move(to: CGPoint(x: rect.minX, y: y)); path.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        return path
    }
}

private struct UsageTrendCrosshairShape: Shape {
    let count: Int; let targetIndex: Int

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard count > 0, targetIndex >= 0, targetIndex < count, isValidTrendRect(rect) else { return path }
        let snappedX = max(rect.minX, min(rect.maxX - 1, round(trendSlotCenterX(index: targetIndex, count: count, in: rect))))
        path.addRect(CGRect(x: snappedX, y: rect.minY, width: 1, height: rect.height))
        return path
    }
}

private struct UsageTrendBarsShape: Shape {
    let samples: [UsageTrendPlotSample]; let filter: UsageTrendSampleFilter

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = samples.count
        guard count > 0, isValidTrendRect(rect) else { return path }
        let slotWidth = rect.width / CGFloat(count)
        let minWidth: CGFloat = if case .unpricedOnly = filter { 4 } else { 3 }
        let barWidth = min(30, max(minWidth, slotWidth * 0.56))
        let usableHeight = max(1, rect.height - 8)

        for idx in 0..<count where filter.matches(index: idx, sample: samples[idx]) {
            let barHeight: CGFloat
            if case .unpricedOnly(let fixedHeight) = filter {
                barHeight = min(fixedHeight, max(6, rect.height - 10))
            } else if let h = samples[idx].normalizedHeight, h.isFinite {
                barHeight = max(3, h * usableHeight)
            } else { continue }
            let barRect = CGRect(x: rect.minX + (CGFloat(idx) + 0.5) * slotWidth - barWidth * 0.5, y: rect.maxY - barHeight, width: barWidth, height: barHeight)
            let r = max(0, min(4.0, barRect.width * 0.5, barRect.height))
            path.move(to: CGPoint(x: barRect.minX, y: barRect.maxY))
            path.addLine(to: CGPoint(x: barRect.minX, y: barRect.minY + r))
            path.addQuadCurve(to: CGPoint(x: barRect.minX + r, y: barRect.minY), control: CGPoint(x: barRect.minX, y: barRect.minY))
            path.addLine(to: CGPoint(x: barRect.maxX - r, y: barRect.minY))
            path.addQuadCurve(to: CGPoint(x: barRect.maxX, y: barRect.minY + r), control: CGPoint(x: barRect.maxX, y: barRect.minY))
            path.addLine(to: CGPoint(x: barRect.maxX, y: barRect.maxY))
            path.closeSubpath()
        }
        return path
    }
}

private struct UsageTrendAreaShape: Shape {
    let samples: [UsageTrendPlotSample]; let closed: Bool

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = samples.count
        guard count > 0, isValidTrendRect(rect) else { return path }
        let usableHeight = max(1, rect.height - 8)
        if closed { path.move(to: CGPoint(x: trendSlotCenterX(index: 0, count: count, in: rect), y: rect.maxY)) }
        for idx in 0..<count {
            let pt = CGPoint(x: trendSlotCenterX(index: idx, count: count, in: rect), y: rect.maxY - max(1, (samples[idx].normalizedHeight ?? 0) * usableHeight))
            if !closed && idx == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        if closed {
            path.addLine(to: CGPoint(x: trendSlotCenterX(index: count - 1, count: count, in: rect), y: rect.maxY))
            path.closeSubpath()
        }
        return path
    }
}

private struct UsageTrendDotsShape: Shape {
    let samples: [UsageTrendPlotSample]; let filter: UsageTrendSampleFilter; let radius: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = samples.count
        guard count > 0, isValidTrendRect(rect) else { return path }
        let usableHeight = max(1, rect.height - 8)
        for idx in 0..<count where filter.matches(index: idx, sample: samples[idx]) {
            guard let h = samples[idx].normalizedHeight, h.isFinite else { continue }
            let x = trendSlotCenterX(index: idx, count: count, in: rect)
            let y = rect.maxY - max(2, h * usableHeight)
            path.addEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
        }
        return path
    }
}
