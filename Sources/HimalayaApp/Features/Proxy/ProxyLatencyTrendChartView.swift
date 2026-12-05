import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Pure SwiftUI, zero-`Canvas`, DisplayLink-safe flagship latency trend chart for any `ProbeTarget`.
/// Supports smooth cubic Bezier curves, gradient fill, P50-P95 stability band, P95 dashed reference,
/// full-height red outage bands, honest single-point cold start, and 100ms Coyote-time hover callout.
internal struct ProxyLatencyTrendChartView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let metrics: ProxyTargetMetricsSnapshot
    let selectedRange: ProxyMonitorTimeRange
    let l10n: L10n
    let onSelectRange: @MainActor @Sendable (ProxyMonitorTimeRange) -> Void

    @State private var hoveredIndex: Int? = nil
    @State private var hoverClearTask: Task<Void, Never>? = nil

    private let plotHeight: CGFloat = 166
    private let yAxisWidth: CGFloat = 42
    private let plotTopInset: CGFloat = 24
    private let plotBottomInset: CGFloat = 6

    private var hoveredPoint: ProxyLatencyChartPoint? {
        guard let hoveredIndex, metrics.chartPoints.indices.contains(hoveredIndex) else {
            return nil
        }
        return metrics.chartPoints[hoveredIndex]
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let accent = resolvedAccent(isDark: isDark)
        let points = metrics.chartPoints
        let validCount = points.filter { $0.latencyMs != nil }.count
        let outageCount = points.filter { Self.isOutagePoint($0) }.count
        let hasAnyData = validCount > 0 || outageCount > 0
        let isSinglePointColdStart = (validCount == 1 && outageCount == 0)

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(verbatim: resolvedRangeDescription(hasAnyData: hasAnyData, isSinglePoint: isSinglePointColdStart))
                    .font(.system(size: 11.5))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 6)

                ProxyRangeToggleStrip(
                    selectedRange: selectedRange,
                    l10n: l10n,
                    isDark: isDark,
                    onSelect: onSelectRange
                )
            }
            .frame(minHeight: 28)

            if !hasAnyData {
                Text(l10n.sentinelChartEmpty)
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .frame(maxWidth: .infinity)
                    .frame(height: plotHeight + 20)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    yAxisColumn(isDark: isDark)
                        .frame(width: yAxisWidth, height: plotHeight, alignment: .trailing)

                    VStack(alignment: .leading, spacing: 6) {
                        plotArea(
                            isDark: isDark,
                            accent: accent,
                            isSinglePointColdStart: isSinglePointColdStart
                        )
                        .frame(maxWidth: .infinity)
                        .frame(height: plotHeight)

                        if isSinglePointColdStart, let onlyPoint = points.first(where: { $0.latencyMs != nil }) {
                            singlePointAxisFooter(point: onlyPoint, isDark: isDark)
                        } else {
                            xAxisLabels(isDark: isDark)
                        }
                    }
                }
            }
        }
        .onDisappear {
            hoverClearTask?.cancel()
            hoverClearTask = nil
        }
        .onChange(of: metrics.target.id) { _, _ in
            cancelHoverImmediately()
        }
        .onChange(of: selectedRange) { _, _ in
            cancelHoverImmediately()
        }
    }

    private func yAxisColumn(isDark: Bool) -> some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text(verbatim: "\(metrics.chartMaxMs)")
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
            Spacer(minLength: 0)
            Text(verbatim: "\(metrics.chartMaxMs / 2)")
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
            Spacer(minLength: 0)
            Text(verbatim: "0")
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
        }
        .padding(.top, plotTopInset - 5)
        .padding(.bottom, plotBottomInset - 4)
    }

    private func resolvedRangeDescription(hasAnyData: Bool, isSinglePoint: Bool) -> String {
        guard hasAnyData else { return l10n.sentinelChartEmpty }
        if isSinglePoint {
            return l10n.sentinelChartSinglePointHint
        }
        let coverageText = Self.formatCoverageDuration(metrics.coverageSeconds)
        return l10n.sentinelChartCoverageLabel(samples: metrics.sampleCount, coverageText: coverageText)
    }

    private static func formatCoverageDuration(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.rounded()))
        if clamped < 60 {
            return "\(max(1, clamped))s"
        }
        if clamped < 3_600 {
            return "\(clamped / 60)m"
        }
        if clamped < 86_400 {
            let hours = clamped / 3_600
            let mins = (clamped % 3_600) / 60
            return mins > 0 ? "\(hours)h \(mins)m" : "\(hours)h"
        }
        let days = clamped / 86_400
        let hours = (clamped % 86_400) / 3_600
        return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
    }

    private static func isOutagePoint(_ pt: ProxyLatencyChartPoint) -> Bool {
        pt.sampleCount > 0 && (pt.status == .unreachable || pt.status == .restricted)
    }

    private func resolvedAccent(isDark: Bool) -> Color {
        guard let status = metrics.latest?.status else {
            return theme.accent
        }
        return colorForStatus(status, isDark: isDark)
    }

    private func colorForStatus(_ status: ProbeTargetStatus?, isDark: Bool) -> Color {
        switch status {
        case .ok: return HimalayaColor.statusGreen(isDark)
        case .highLatency: return HimalayaColor.statusAmber(isDark)
        case .restricted, .unreachable: return HimalayaColor.statusRed(isDark)
        case .none: return HimalayaColor.textTertiary(isDark)
        }
    }

    private func plotArea(
        isDark: Bool,
        accent: Color,
        isSinglePointColdStart: Bool
    ) -> some View {
        let points = metrics.chartPoints
        let maxMs = Double(max(300, metrics.chartMaxMs))
        let normalized: [CGFloat?] = points.map { pt in
            guard let ms = pt.latencyMs else { return nil }
            return CGFloat(min(max(Double(ms) / maxMs, 0.02), 1.0))
        }
        let outageFlags: [Bool] = points.map { Self.isOutagePoint($0) }
        let count = points.count
        let red = HimalayaColor.statusRed(isDark)
        let amber = HimalayaColor.statusAmber(isDark)
        let increasedContrast = colorSchemeContrast == .increased

        return GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let height = max(1, proxy.size.height)
            let drawableTop = plotTopInset
            let drawableBottom = max(drawableTop + 1, height - plotBottomInset)
            let drawableHeight = drawableBottom - drawableTop

            ZStack(alignment: .topLeading) {
                // 1. Horizontal Hairline Grid (0%, 50%, 100%)
                VStack(spacing: 0) {
                    SentinelDashedGridLine(color: HimalayaColor.borderSubtle(isDark))
                    Spacer(minLength: 0)
                    SentinelDashedGridLine(color: HimalayaColor.borderSubtle(isDark))
                    Spacer(minLength: 0)
                    Rectangle()
                        .fill(HimalayaColor.borderSubtle(isDark))
                        .frame(height: 1)
                }
                .padding(.top, drawableTop)
                .padding(.bottom, plotBottomInset)

                // 2. P50-to-P95 Stability Band + P95 Dashed Reference Line (multi-sample only)
                if !isSinglePointColdStart,
                   let p50 = metrics.p50Ms,
                   let p95 = metrics.p95Ms,
                   points.filter({ $0.latencyMs != nil }).count >= 2
                {
                    let y50 = drawableBottom - CGFloat(min(Double(p50) / maxMs, 1.0)) * drawableHeight
                    let y95 = drawableBottom - CGFloat(min(Double(p95) / maxMs, 1.0)) * drawableHeight
                    let bandTop = min(y50, y95)
                    let bandHeight = max(2, abs(y50 - y95))

                    Rectangle()
                        .fill(HimalayaColor.textPrimary(isDark).opacity(isDark ? 0.05 : 0.035))
                        .frame(width: width, height: bandHeight)
                        .position(x: width / 2.0, y: bandTop + bandHeight / 2.0)

                    SentinelHorizontalLineShape()
                        .stroke(amber.opacity(0.55), style: StrokeStyle(lineWidth: 1.1, dash: [4, 3]))
                        .frame(width: width, height: 1)
                        .position(x: width / 2.0, y: y95)

                    if hoveredIndex == nil {
                        Text(verbatim: "P95 \(p95)ms")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(amber)
                            .padding(.trailing, 2)
                            .frame(width: width, alignment: .trailing)
                            .position(x: width / 2.0, y: max(drawableTop + 6, y95 - 9))
                    }
                }

                // 3. Plot Body: Honest Single-Point Cold Start vs Smooth Cubic Bezier Spline
                if isSinglePointColdStart,
                   let onlyPoint = points.first(where: { $0.latencyMs != nil }),
                   let onlyMs = onlyPoint.latencyMs
                {
                    let frac = CGFloat(min(max(Double(onlyMs) / maxMs, 0.02), 1.0))
                    let cy = drawableBottom - frac * drawableHeight
                    let cx = max(12, width * 0.86)

                    SentinelHorizontalLineShape()
                        .stroke(accent.opacity(0.36), style: StrokeStyle(lineWidth: 1.4, dash: [4, 4]))
                        .frame(width: cx, height: 2)
                        .position(x: cx / 2.0, y: cy)

                    Circle()
                        .fill(accent.opacity(0.16))
                        .frame(width: 22, height: 22)
                        .position(x: cx, y: cy)

                    Circle()
                        .fill(accent)
                        .overlay(Circle().strokeBorder(HimalayaColor.cardSurface(isDark), lineWidth: 2))
                        .frame(width: 9, height: 9)
                        .position(x: cx, y: cy)
                } else {
                    // Full-height red outage bands + bottom anchor squares
                    SentinelOutageBandShape(
                        outageFlags: outageFlags,
                        topInset: drawableTop,
                        bottomInset: plotBottomInset
                    )
                    .fill(red.opacity(isDark ? 0.14 : 0.09))

                    SentinelOutageAnchorShape(
                        outageFlags: outageFlags,
                        bottomInset: plotBottomInset
                    )
                    .fill(red)

                    // Smooth area gradient under cubic Bezier curve
                    SentinelSmoothAreaShape(
                        normalizedHeights: normalized,
                        topInset: drawableTop,
                        bottomInset: plotBottomInset
                    )
                    .fill(
                        LinearGradient(
                            colors: [accent.opacity(isDark ? 0.22 : 0.16), accent.opacity(0.0)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    // Smooth cubic Bezier curve
                    SentinelSmoothLineShape(
                        normalizedHeights: normalized,
                        topInset: drawableTop,
                        bottomInset: plotBottomInset
                    )
                    .stroke(
                        accent,
                        style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
                    )

                    // Isolated single-point dots (when flanked by outages/empty buckets)
                    SentinelIsolatedDotsShape(
                        normalizedHeights: normalized,
                        topInset: drawableTop,
                        bottomInset: plotBottomInset
                    )
                    .fill(accent)

                    // Terminal dot on the latest valid point
                    if let lastValidIdx = normalized.lastIndex(where: { $0 != nil }),
                       let lastH = normalized[lastValidIdx]
                    {
                        let x = Self.pointX(index: lastValidIdx, count: count, width: width)
                        let y = drawableBottom - lastH * drawableHeight
                        Circle()
                            .fill(accent)
                            .overlay(Circle().strokeBorder(HimalayaColor.cardSurface(isDark), lineWidth: 1.8))
                            .frame(width: 7.5, height: 7.5)
                            .position(x: x, y: y)
                    }

                    // 4. Interactive Crosshair & Floating Callout Pill (100ms Coyote Linger)
                    if let hoveredIndex,
                       hoveredIndex >= 0,
                       hoveredIndex < count
                    {
                        let pt = points[hoveredIndex]
                        let x = Self.pointX(index: hoveredIndex, count: count, width: width)
                        let isOutage = Self.isOutagePoint(pt)
                        let crosshairColor = isOutage ? red.opacity(0.50) : HimalayaColor.textPrimary(isDark).opacity(0.24)

                        Rectangle()
                            .fill(crosshairColor)
                            .frame(width: 1, height: drawableHeight)
                            .position(x: round(x), y: drawableTop + drawableHeight / 2.0)

                        if let h = normalized[hoveredIndex] {
                            let y = drawableBottom - h * drawableHeight
                            let pointColor = colorForStatus(pt.status, isDark: isDark)

                            Circle()
                                .fill(pointColor.opacity(0.18))
                                .frame(width: 15, height: 15)
                                .position(x: x, y: y)

                            Circle()
                                .fill(pointColor)
                                .overlay(Circle().strokeBorder(HimalayaColor.cardSurface(isDark), lineWidth: 2))
                                .frame(width: 8, height: 8)
                                .position(x: x, y: y)
                        }

                        hoverCalloutPill(
                            point: pt,
                            anchorX: x,
                            plotWidth: width,
                            isDark: isDark,
                            increasedContrast: increasedContrast
                        )
                    }
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                guard !isSinglePointColdStart, count > 0 else { return }
                switch phase {
                case .active(let location):
                    hoverClearTask?.cancel()
                    hoverClearTask = nil
                    let clampedIdx = Self.nearestPointIndex(forX: location.x, count: count, width: width)
                    if hoveredIndex != clampedIdx {
                        hoveredIndex = clampedIdx
                    }
                case .ended:
                    scheduleHoverClear()
                }
            }
        }
    }

    @ViewBuilder
    private func hoverCalloutPill(
        point: ProxyLatencyChartPoint,
        anchorX: CGFloat,
        plotWidth: CGFloat,
        isDark: Bool,
        increasedContrast: Bool
    ) -> some View {
        let isOutage = Self.isOutagePoint(point)
        let red = HimalayaColor.statusRed(isDark)
        let calloutText: String = {
            if isOutage {
                return "\(point.tooltipLabel) · \(l10n.sentinelChartOutageBand)"
            }
            if let ms = point.latencyMs {
                if let delta = point.deltaFromP50Ms {
                    let sign = delta >= 0 ? "+" : ""
                    return "\(point.tooltipLabel) · \(ms) ms (\(sign)\(delta))"
                }
                return "\(point.tooltipLabel) · \(ms) ms"
            }
            return "\(point.tooltipLabel) · —"
        }()

        let estimatedWidth = min(plotWidth - 4, max(122, CGFloat(calloutText.count) * 7.2 + 20))
        let clampedCenterX = min(max(estimatedWidth / 2.0, anchorX), max(estimatedWidth / 2.0, plotWidth - estimatedWidth / 2.0))
        let pillShape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        Text(verbatim: calloutText)
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(isOutage ? red : HimalayaColor.textPrimary(isDark))
            .lineLimit(1)
            .padding(.horizontal, 8)
            .frame(height: 21)
            .background(HimalayaColor.cardSurface(isDark), in: pillShape)
            .overlay(
                pillShape.strokeBorder(
                    isOutage
                        ? red.opacity(0.45)
                        : HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                    lineWidth: 1
                )
            )
            .position(x: round(clampedCenterX), y: 11)
            .allowsHitTesting(false)
    }

    private func singlePointAxisFooter(point: ProxyLatencyChartPoint, isDark: Bool) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: point.axisLabel)
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(verbatim: point.tooltipLabel)
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    private func xAxisLabels(isDark: Bool) -> some View {
        let ticks = selectedAxisTicks()
        return HStack(spacing: 0) {
            ForEach(ticks) { @Sendable tick in
                SentinelAxisTickView(label: tick.label, alignment: tick.alignment, isDark: isDark)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func selectedAxisTicks() -> [SentinelAxisTick] {
        let pts = metrics.chartPoints
        let count = pts.count
        guard count > 0 else { return [] }
        let desired = min(4, count)
        var indices: [Int] = []
        for step in 0..<desired {
            let idx = Int((Double(step) * Double(count - 1) / Double(max(1, desired - 1))).rounded())
            if indices.last != idx {
                indices.append(idx)
            }
        }
        return indices.enumerated().map { pos, idx in
            let align: Alignment = pos == 0 ? .leading : (pos == indices.count - 1 ? .trailing : .center)
            return SentinelAxisTick(id: "\(idx)-\(pos)", label: pts[idx].axisLabel, alignment: align)
        }
    }

    private func scheduleHoverClear() {
        hoverClearTask?.cancel()
        hoverClearTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            hoveredIndex = nil
            hoverClearTask = nil
        }
    }

    private func cancelHoverImmediately() {
        hoverClearTask?.cancel()
        hoverClearTask = nil
        hoveredIndex = nil
    }

    nonisolated static func pointX(index: Int, count: Int, width: CGFloat) -> CGFloat {
        guard count > 1 else { return width * 0.5 }
        let usableWidth = max(1, width - 8)
        return 4 + (CGFloat(index) / CGFloat(count - 1)) * usableWidth
    }

    nonisolated static func nearestPointIndex(forX x: CGFloat, count: Int, width: CGFloat) -> Int {
        guard count > 1 else { return 0 }
        let usableWidth = max(1, width - 8)
        let frac = min(max((x - 4) / usableWidth, 0), 1)
        return Int((frac * CGFloat(count - 1)).rounded())
    }
}

private struct SentinelAxisTick: Identifiable, Sendable, Equatable {
    let id: String
    let label: String
    let alignment: Alignment

    nonisolated init(id: String, label: String, alignment: Alignment) {
        self.id = id
        self.label = label
        self.alignment = alignment
    }
}

private struct SentinelAxisTickView: View {
    let label: String
    let alignment: Alignment
    let isDark: Bool

    nonisolated init(label: String, alignment: Alignment, isDark: Bool) {
        self.label = label
        self.alignment = alignment
        self.isDark = isDark
    }

    var body: some View {
        Text(verbatim: label)
            .font(.system(size: 10.5, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(HimalayaColor.textTertiary(isDark))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: alignment)
    }
}

// MARK: - Time Range Segmented Strip (.recent / 1h / 24h / 7d)

private struct ProxyRangeToggleStrip: View {
    let selectedRange: ProxyMonitorTimeRange
    let l10n: L10n
    let isDark: Bool
    let onSelect: @MainActor @Sendable (ProxyMonitorTimeRange) -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let items: [ProxyRangeItem] = ProxyMonitorTimeRange.allCases.map {
            ProxyRangeItem(id: $0, title: l10n.sentinelRangeLabel($0))
        }
        let current = selectedRange
        let handler = onSelect

        HStack(spacing: 2) {
            ForEach(items) { @Sendable item in
                ProxyRangeOptionButton(
                    range: item.id,
                    title: item.title,
                    isSelected: current == item.id,
                    isDark: isDark,
                    onSelect: handler
                )
            }
        }
        .padding(2)
        .background(HimalayaColor.segmentedTrack(isDark), in: shape)
        .overlay(
            shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1)
        )
    }
}

private struct ProxyRangeItem: Identifiable, Sendable, Equatable {
    let id: ProxyMonitorTimeRange
    let title: String

    nonisolated init(id: ProxyMonitorTimeRange, title: String) {
        self.id = id
        self.title = title
    }
}

private struct ProxyRangeOptionButton: View {
    let range: ProxyMonitorTimeRange
    let title: String
    let isSelected: Bool
    let isDark: Bool
    let onSelect: @MainActor @Sendable (ProxyMonitorTimeRange) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        range: ProxyMonitorTimeRange,
        title: String,
        isSelected: Bool,
        isDark: Bool,
        onSelect: @escaping @MainActor @Sendable (ProxyMonitorTimeRange) -> Void
    ) {
        self.range = range
        self.title = title
        self.isSelected = isSelected
        self.isDark = isDark
        self.onSelect = onSelect
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5.5, style: .continuous)

        Button {
            HimalayaHaptics.snap()
            onSelect(range)
        } label: {
            Text(verbatim: title)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .monospacedDigit()
                .foregroundStyle(isSelected ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(
                    isSelected
                        ? HimalayaColor.cardSurface(isDark)
                        : (isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear),
                    in: shape
                )
                .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
                .frame(minHeight: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isSelected)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

// MARK: - Nonisolated Pure SwiftUI Vector Plot Shapes (Zero Canvas, DisplayLink-Safe)

private struct SentinelDashedGridLine: View {
    let color: Color

    var body: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(height: 1)
            .overlay(
                SentinelHorizontalLineShape()
                    .stroke(color.opacity(0.65), style: StrokeStyle(lineWidth: 1, dash: [2.5, 3.5]))
            )
    }
}

private struct SentinelHorizontalLineShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let y = rect.midY
        path.move(to: CGPoint(x: rect.minX, y: y))
        path.addLine(to: CGPoint(x: rect.maxX, y: y))
        return path
    }
}

private enum SentinelSplineBuilder {
    nonisolated static func runs(
        normalizedHeights: [CGFloat?],
        in rect: CGRect,
        topInset: CGFloat,
        bottomInset: CGFloat
    ) -> [[CGPoint]] {
        let count = normalizedHeights.count
        guard count > 0, rect.width > 0, rect.height > topInset + bottomInset else { return [] }
        let bottomY = rect.maxY - bottomInset
        let usableHeight = max(1, bottomY - (rect.minY + topInset))

        var runs: [[CGPoint]] = [[]]
        for idx in 0..<count {
            guard let h = normalizedHeights[idx] else {
                if !(runs.last?.isEmpty ?? true) {
                    runs.append([])
                }
                continue
            }
            let x = rect.minX + ProxyLatencyTrendChartView.pointX(index: idx, count: count, width: rect.width)
            let y = bottomY - h * usableHeight
            runs[runs.count - 1].append(CGPoint(x: x, y: y))
        }
        return runs.filter { !$0.isEmpty }
    }

    nonisolated static func appendSmoothCurve(points: [CGPoint], to path: inout Path, topY: CGFloat, bottomY: CGFloat) {
        guard let first = points.first else { return }
        path.move(to: first)
        guard points.count > 1 else { return }

        for i in 0..<(points.count - 1) {
            let p0 = points[max(0, i - 1)]
            let p1 = points[i]
            let p2 = points[i + 1]
            let p3 = points[min(points.count - 1, i + 2)]

            let cp1x = p1.x + (p2.x - p0.x) / 6.0
            let cp1y = min(bottomY, max(topY, p1.y + (p2.y - p0.y) / 6.0))
            let cp2x = p2.x - (p3.x - p1.x) / 6.0
            let cp2y = min(bottomY, max(topY, p2.y - (p3.y - p1.y) / 6.0))

            path.addCurve(
                to: p2,
                control1: CGPoint(x: cp1x, y: cp1y),
                control2: CGPoint(x: cp2x, y: cp2y)
            )
        }
    }
}

private struct SentinelSmoothLineShape: Shape {
    let normalizedHeights: [CGFloat?]
    let topInset: CGFloat
    let bottomInset: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let segments = SentinelSplineBuilder.runs(
            normalizedHeights: normalizedHeights,
            in: rect,
            topInset: topInset,
            bottomInset: bottomInset
        )
        let topY = rect.minY + topInset
        let bottomY = rect.maxY - bottomInset
        for run in segments where run.count >= 2 {
            SentinelSplineBuilder.appendSmoothCurve(points: run, to: &path, topY: topY, bottomY: bottomY)
        }
        return path
    }
}

private struct SentinelSmoothAreaShape: Shape {
    let normalizedHeights: [CGFloat?]
    let topInset: CGFloat
    let bottomInset: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let segments = SentinelSplineBuilder.runs(
            normalizedHeights: normalizedHeights,
            in: rect,
            topInset: topInset,
            bottomInset: bottomInset
        )
        let topY = rect.minY + topInset
        let bottomY = rect.maxY - bottomInset
        for run in segments where run.count >= 2 {
            SentinelSplineBuilder.appendSmoothCurve(points: run, to: &path, topY: topY, bottomY: bottomY)
            if let last = run.last, let first = run.first {
                path.addLine(to: CGPoint(x: last.x, y: bottomY))
                path.addLine(to: CGPoint(x: first.x, y: bottomY))
                path.closeSubpath()
            }
        }
        return path
    }
}

private struct SentinelOutageBandShape: Shape {
    let outageFlags: [Bool]
    let topInset: CGFloat
    let bottomInset: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = outageFlags.count
        guard count > 0, rect.width > 0, rect.height > topInset + bottomInset else { return path }

        let topY = rect.minY + topInset
        let bandHeight = max(1, (rect.maxY - bottomInset) - topY)
        let stepX = count > 1 ? (rect.width - 8) / CGFloat(count - 1) : rect.width
        let bandWidth = min(28, max(10, stepX * 0.64))

        for idx in 0..<count where outageFlags[idx] {
            let cx = rect.minX + ProxyLatencyTrendChartView.pointX(index: idx, count: count, width: rect.width)
            let x = max(rect.minX, min(rect.maxX - bandWidth, cx - bandWidth / 2.0))
            path.addRoundedRect(
                in: CGRect(x: x, y: topY, width: bandWidth, height: bandHeight),
                cornerSize: CGSize(width: 4, height: 4)
            )
        }
        return path
    }
}

private struct SentinelOutageAnchorShape: Shape {
    let outageFlags: [Bool]
    let bottomInset: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = outageFlags.count
        guard count > 0, rect.width > 0, rect.height > bottomInset + 8 else { return path }

        let size: CGFloat = 7
        let y = rect.maxY - bottomInset - size

        for idx in 0..<count where outageFlags[idx] {
            let cx = rect.minX + ProxyLatencyTrendChartView.pointX(index: idx, count: count, width: rect.width)
            path.addRoundedRect(
                in: CGRect(x: cx - size / 2.0, y: y, width: size, height: size),
                cornerSize: CGSize(width: 2, height: 2)
            )
        }
        return path
    }
}

private struct SentinelIsolatedDotsShape: Shape {
    let normalizedHeights: [CGFloat?]
    let topInset: CGFloat
    let bottomInset: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let segments = SentinelSplineBuilder.runs(
            normalizedHeights: normalizedHeights,
            in: rect,
            topInset: topInset,
            bottomInset: bottomInset
        )
        let r: CGFloat = 3.0
        for run in segments where run.count == 1 {
            let pt = run[0]
            path.addEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
        }
        return path
    }
}
