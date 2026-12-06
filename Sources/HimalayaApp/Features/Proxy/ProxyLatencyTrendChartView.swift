import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Precomputed Equatable Static Plot Payload (Zero Hover Re-Tessellation)

internal struct StaticLatencyPlotPayload: Sendable, Equatable {
    let normalizedHeights: [CGFloat?]
    let outageFlags: [Bool]
    let validCount: Int
    let outageCount: Int
    let chartMaxMs: Int
    let p50Fraction: CGFloat?
    let p95Fraction: CGFloat?
    let p95Ms: Int?
    let lastValidIndex: Int?
    let isSinglePointColdStart: Bool
    let singlePointFraction: CGFloat?
    let latestStatus: ProbeTargetStatus?
    let isDark: Bool
    let palette: AccentPalette

    nonisolated init(metrics: ProxyTargetMetricsSnapshot, isDark: Bool, palette: AccentPalette) {
        let points = metrics.chartPoints
        let maxMs = Double(max(300, metrics.chartMaxMs))
        var normalized: [CGFloat?] = []
        var outages: [Bool] = []
        normalized.reserveCapacity(points.count)
        outages.reserveCapacity(points.count)

        var valid = 0
        var outage = 0
        var lastValid: Int? = nil
        var singleFrac: CGFloat? = nil

        for (idx, pt) in points.enumerated() {
            let isOutage = pt.sampleCount > 0 && (pt.status == .unreachable || pt.status == .restricted)
            outages.append(isOutage)
            if isOutage { outage += 1 }
            if let ms = pt.latencyMs {
                let frac = CGFloat(min(max(Double(ms) / maxMs, 0.02), 1.0))
                normalized.append(frac)
                valid += 1
                lastValid = idx
                if singleFrac == nil { singleFrac = frac }
            } else {
                normalized.append(nil)
            }
        }

        self.normalizedHeights = normalized
        self.outageFlags = outages
        self.validCount = valid
        self.outageCount = outage
        self.chartMaxMs = metrics.chartMaxMs
        self.p50Fraction = metrics.p50Ms.map { CGFloat(min(Double($0) / maxMs, 1.0)) }
        self.p95Fraction = metrics.p95Ms.map { CGFloat(min(Double($0) / maxMs, 1.0)) }
        self.p95Ms = metrics.p95Ms
        self.lastValidIndex = lastValid
        self.isSinglePointColdStart = (valid == 1 && outage == 0)
        self.singlePointFraction = singleFrac
        self.latestStatus = metrics.latest?.status
        self.isDark = isDark
        self.palette = palette
    }
}

/// Pure SwiftUI, zero-`Canvas`, DisplayLink-safe 2-layer flagship latency trend chart.
/// - Layer 1 (`SentinelStaticLatencyPlotLayer`, `.equatable()`): Grid, P50–P95 stability band,
///   dedicated right-gutter P95 annotation (zero curve collision), outage bands, smooth cubic Bezier
///   curve & area. NEVER re-evaluates or re-tessellates paths during cursor hover.
/// - Layer 2 (`SentinelChartHoverOverlayLayer`): Lightweight sibling crosshair & floating callout pill
///   with 100ms Coyote-time hover linger.
internal struct ProxyLatencyTrendChartView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    let metrics: ProxyTargetMetricsSnapshot
    let selectedRange: ProxyMonitorTimeRange
    let l10n: L10n
    let onSelectRange: @MainActor @Sendable (ProxyMonitorTimeRange) -> Void

    private let plotHeight: CGFloat = 168
    private let emptyPlotHeight: CGFloat = 84
    private let yAxisWidth: CGFloat = 40
    private let rightAnnotationGutterWidth: CGFloat = 62
    private let plotTopInset: CGFloat = 24
    private let plotBottomInset: CGFloat = 6

    var body: some View {
        let isDark = colorScheme == .dark
        let payload = StaticLatencyPlotPayload(metrics: metrics, isDark: isDark, palette: theme.palette)
        let hasAnyData = payload.validCount > 0 || payload.outageCount > 0

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if hasAnyData {
                    Text(verbatim: resolvedRangeDescription(hasAnyData: hasAnyData, isSinglePoint: payload.isSinglePointColdStart))
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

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
                    .frame(height: emptyPlotHeight)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    SentinelYAxisColumn(
                        chartMaxMs: payload.chartMaxMs,
                        topInset: plotTopInset,
                        bottomInset: plotBottomInset,
                        isDark: isDark
                    )
                    .equatable()
                    .frame(width: yAxisWidth, height: plotHeight, alignment: .trailing)

                    VStack(alignment: .leading, spacing: 6) {
                        ZStack(alignment: .topLeading) {
                            // LAYER 1: Isolated Equatable Static Vector Plot (Zero Hover Recompute)
                            SentinelStaticLatencyPlotLayer(
                                payload: payload,
                                topInset: plotTopInset,
                                bottomInset: plotBottomInset,
                                rightGutterWidth: rightAnnotationGutterWidth
                            )
                            .equatable()

                            // LAYER 2: Lightweight Hover Crosshair + Floating Callout Pill
                            if !payload.isSinglePointColdStart {
                                SentinelChartHoverOverlayLayer(
                                    targetID: metrics.target.id,
                                    selectedRange: selectedRange,
                                    points: metrics.chartPoints,
                                    normalizedHeights: payload.normalizedHeights,
                                    outageFlags: payload.outageFlags,
                                    topInset: plotTopInset,
                                    bottomInset: plotBottomInset,
                                    rightGutterWidth: rightAnnotationGutterWidth,
                                    l10n: l10n
                                )
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: plotHeight)

                        if payload.isSinglePointColdStart,
                           let onlyPoint = metrics.chartPoints.first(where: { $0.latencyMs != nil })
                        {
                            singlePointAxisFooter(point: onlyPoint, isDark: isDark)
                                .padding(.trailing, rightAnnotationGutterWidth)
                        } else {
                            SentinelXAxisRow(
                                ticks: Self.selectedAxisTicks(points: metrics.chartPoints),
                                isDark: isDark
                            )
                            .equatable()
                            .padding(.trailing, rightAnnotationGutterWidth)
                        }
                    }
                }
            }
        }
    }

    private func resolvedRangeDescription(hasAnyData: Bool, isSinglePoint: Bool) -> String {
        guard hasAnyData else { return l10n.sentinelChartEmpty }
        if isSinglePoint {
            return l10n.sentinelChartSinglePointHint
        }
        let coverageText = Self.formatCoverageDuration(metrics.coverageSeconds)
        return l10n.sentinelChartCoverageLabel(samples: metrics.sampleCount, coverageText: coverageText)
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

    private static func formatCoverageDuration(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.rounded()))
        if clamped < 60 { return "\(max(1, clamped))s" }
        if clamped < 3_600 { return "\(clamped / 60)m" }
        if clamped < 86_400 {
            let hours = clamped / 3_600
            let mins = (clamped % 3_600) / 60
            return mins > 0 ? "\(hours)h \(mins)m" : "\(hours)h"
        }
        let days = clamped / 86_400
        let hours = (clamped % 86_400) / 3_600
        return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
    }

    private static func selectedAxisTicks(points: [ProxyLatencyChartPoint]) -> [SentinelAxisTick] {
        let count = points.count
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
            let align: SentinelTickAlignment = pos == 0 ? .leading : (pos == indices.count - 1 ? .trailing : .center)
            return SentinelAxisTick(id: "\(idx)-\(pos)", label: points[idx].axisLabel, alignment: align)
        }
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

    nonisolated static func colorForStatus(_ status: ProbeTargetStatus?, isDark: Bool, palette: AccentPalette) -> Color {
        switch status {
        case .ok: return HimalayaColor.statusGreen(isDark)
        case .highLatency: return HimalayaColor.statusAmber(isDark)
        case .restricted, .unreachable: return HimalayaColor.statusRed(isDark)
        case .none: return HimalayaTheme.accentColor(for: palette, isDark: isDark)
        }
    }
}

// MARK: - Layer 1: Equatable Static Vector Plot (Zero Hover Invalidations, Dedicated Right P95 Gutter)

private struct SentinelStaticLatencyPlotLayer: View, Equatable {
    let payload: StaticLatencyPlotPayload
    let topInset: CGFloat
    let bottomInset: CGFloat
    let rightGutterWidth: CGFloat

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.payload == rhs.payload
            && lhs.topInset == rhs.topInset
            && lhs.bottomInset == rhs.bottomInset
            && lhs.rightGutterWidth == rhs.rightGutterWidth
    }

    var body: some View {
        let isDark = payload.isDark
        let accent = ProxyLatencyTrendChartView.colorForStatus(payload.latestStatus, isDark: isDark, palette: payload.palette)
        let red = HimalayaColor.statusRed(isDark)
        let amber = HimalayaColor.statusAmber(isDark)
        let count = payload.normalizedHeights.count

        GeometryReader { proxy in
            let totalWidth = max(1, proxy.size.width)
            let plotWidth = max(48, totalWidth - rightGutterWidth)
            let height = max(1, proxy.size.height)
            let drawableTop = topInset
            let drawableBottom = max(drawableTop + 1, height - bottomInset)
            let drawableHeight = drawableBottom - drawableTop

            ZStack(alignment: .topLeading) {
                // 1. Horizontal Hairline Grid constrained strictly to curve plotWidth
                VStack(spacing: 0) {
                    SentinelDashedGridLine(color: HimalayaColor.borderSubtle(isDark))
                    Spacer(minLength: 0)
                    SentinelDashedGridLine(color: HimalayaColor.borderSubtle(isDark))
                    Spacer(minLength: 0)
                    Rectangle()
                        .fill(HimalayaColor.borderSubtle(isDark))
                        .frame(height: 1)
                }
                .frame(width: plotWidth)
                .padding(.top, drawableTop)
                .padding(.bottom, bottomInset)

                // 2. P50-to-P95 Stability Band + P95 Reference Line extending cleanly into dedicated right gutter
                if !payload.isSinglePointColdStart,
                   let p50Frac = payload.p50Fraction,
                   let p95Frac = payload.p95Fraction,
                   let p95Ms = payload.p95Ms,
                   payload.validCount >= 2
                {
                    let y50 = drawableBottom - p50Frac * drawableHeight
                    let y95 = drawableBottom - p95Frac * drawableHeight
                    let bandTop = min(y50, y95)
                    let bandHeight = max(2, abs(y50 - y95))
                    let clampedLabelY = min(max(drawableTop + 7, y95), drawableBottom - 7)

                    Rectangle()
                        .fill(HimalayaColor.textPrimary(isDark).opacity(isDark ? 0.05 : 0.032))
                        .frame(width: plotWidth, height: bandHeight)
                        .position(x: plotWidth / 2.0, y: bandTop + bandHeight / 2.0)

                    SentinelHorizontalLineShape()
                        .stroke(amber.opacity(0.55), style: StrokeStyle(lineWidth: 1.1, dash: [4, 3]))
                        .frame(width: plotWidth + 5, height: 1)
                        .position(x: (plotWidth + 5) / 2.0, y: y95)

                    // Dedicated right gutter label — mathematically guaranteed ZERO collision with the curve
                    Text(verbatim: "P95 \(p95Ms)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(amber)
                        .lineLimit(1)
                        .frame(width: rightGutterWidth - 8, alignment: .leading)
                        .position(x: plotWidth + 8 + (rightGutterWidth - 8) / 2.0, y: round(clampedLabelY))
                }

                // 3. Plot Geometry (Strictly within plotWidth)
                ZStack(alignment: .topLeading) {
                    if payload.isSinglePointColdStart, let singleFrac = payload.singlePointFraction {
                        let cy = drawableBottom - singleFrac * drawableHeight
                        let cx = max(12, plotWidth * 0.86)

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
                            .overlay(Circle().strokeBorder(HimalayaColor.canvas(isDark), lineWidth: 2))
                            .frame(width: 9, height: 9)
                            .position(x: cx, y: cy)
                    } else {
                        SentinelOutageBandShape(
                            outageFlags: payload.outageFlags,
                            topInset: drawableTop,
                            bottomInset: bottomInset
                        )
                        .fill(red.opacity(isDark ? 0.14 : 0.09))

                        SentinelOutageAnchorShape(
                            outageFlags: payload.outageFlags,
                            bottomInset: bottomInset
                        )
                        .fill(red)

                        SentinelSmoothAreaShape(
                            normalizedHeights: payload.normalizedHeights,
                            topInset: drawableTop,
                            bottomInset: bottomInset
                        )
                        .fill(
                            LinearGradient(
                                colors: [accent.opacity(isDark ? 0.22 : 0.15), accent.opacity(0.0)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                        SentinelSmoothLineShape(
                            normalizedHeights: payload.normalizedHeights,
                            topInset: drawableTop,
                            bottomInset: bottomInset
                        )
                        .stroke(
                            accent,
                            style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
                        )

                        SentinelIsolatedDotsShape(
                            normalizedHeights: payload.normalizedHeights,
                            topInset: drawableTop,
                            bottomInset: bottomInset
                        )
                        .fill(accent)

                        if let lastIdx = payload.lastValidIndex,
                           let lastH = payload.normalizedHeights[lastIdx]
                        {
                            let x = ProxyLatencyTrendChartView.pointX(index: lastIdx, count: count, width: plotWidth)
                            let y = drawableBottom - lastH * drawableHeight
                            Circle()
                                .fill(accent)
                                .overlay(Circle().strokeBorder(HimalayaColor.canvas(isDark), lineWidth: 1.8))
                                .frame(width: 8, height: 8)
                                .position(x: x, y: y)
                        }
                    }
                }
                .frame(width: plotWidth, height: height, alignment: .topLeading)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Layer 2: Lightweight Hover Crosshair Overlay (100ms Coyote Time, Isolated @State)

private struct SentinelChartHoverOverlayLayer: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme

    let targetID: String
    let selectedRange: ProxyMonitorTimeRange
    let points: [ProxyLatencyChartPoint]
    let normalizedHeights: [CGFloat?]
    let outageFlags: [Bool]
    let topInset: CGFloat
    let bottomInset: CGFloat
    let rightGutterWidth: CGFloat
    let l10n: L10n

    @State private var hoveredIndex: Int? = nil
    @State private var hoverClearTask: Task<Void, Never>? = nil

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let red = HimalayaColor.statusRed(isDark)
        let count = points.count

        GeometryReader { proxy in
            let totalWidth = max(1, proxy.size.width)
            let plotWidth = max(48, totalWidth - rightGutterWidth)
            let height = max(1, proxy.size.height)
            let drawableTop = topInset
            let drawableBottom = max(drawableTop + 1, height - bottomInset)
            let drawableHeight = drawableBottom - drawableTop

            ZStack(alignment: .topLeading) {
                Color.clear
                    .frame(width: plotWidth, height: height)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard count > 0 else { return }
                        switch phase {
                        case .active(let location):
                            hoverClearTask?.cancel()
                            hoverClearTask = nil
                            let idx = ProxyLatencyTrendChartView.nearestPointIndex(
                                forX: location.x,
                                count: count,
                                width: plotWidth
                            )
                            if hoveredIndex != idx {
                                hoveredIndex = idx
                            }
                        case .ended:
                            scheduleHoverClear()
                        }
                    }

                if let idx = hoveredIndex,
                   idx >= 0,
                   idx < count
                {
                    let pt = points[idx]
                    let x = ProxyLatencyTrendChartView.pointX(index: idx, count: count, width: plotWidth)
                    let isOutage = outageFlags[idx]
                    let crosshairColor = isOutage
                        ? red.opacity(0.50)
                        : HimalayaColor.textPrimary(isDark).opacity(0.24)

                    Rectangle()
                        .fill(crosshairColor)
                        .frame(width: 1, height: drawableHeight)
                        .position(x: round(x), y: drawableTop + drawableHeight / 2.0)
                        .allowsHitTesting(false)

                    if let h = normalizedHeights[idx] {
                        let y = drawableBottom - h * drawableHeight
                        let pointColor = ProxyLatencyTrendChartView.colorForStatus(
                            pt.status,
                            isDark: isDark,
                            palette: theme.palette
                        )

                        Circle()
                            .fill(pointColor.opacity(0.18))
                            .frame(width: 15, height: 15)
                            .position(x: x, y: y)
                            .allowsHitTesting(false)

                        Circle()
                            .fill(pointColor)
                            .overlay(Circle().strokeBorder(HimalayaColor.canvas(isDark), lineWidth: 2))
                            .frame(width: 8, height: 8)
                            .position(x: x, y: y)
                            .allowsHitTesting(false)
                    }

                    hoverCalloutPill(
                        point: pt,
                        isOutage: isOutage,
                        anchorX: x,
                        plotWidth: plotWidth,
                        isDark: isDark,
                        increasedContrast: increasedContrast
                    )
                }
            }
        }
        .onDisappear {
            cancelHoverImmediately()
        }
        .onChange(of: targetID) { _, _ in
            cancelHoverImmediately()
        }
        .onChange(of: selectedRange) { _, _ in
            cancelHoverImmediately()
        }
    }

    @ViewBuilder
    private func hoverCalloutPill(
        point: ProxyLatencyChartPoint,
        isOutage: Bool,
        anchorX: CGFloat,
        plotWidth: CGFloat,
        isDark: Bool,
        increasedContrast: Bool
    ) -> some View {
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
}

// MARK: - Equatable Axis Views

private struct SentinelYAxisColumn: View, Equatable {
    let chartMaxMs: Int
    let topInset: CGFloat
    let bottomInset: CGFloat
    let isDark: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text(verbatim: "\(chartMaxMs)")
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
            Spacer(minLength: 0)
            Text(verbatim: "\(chartMaxMs / 2)")
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
            Spacer(minLength: 0)
            Text(verbatim: "0")
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
        }
        .padding(.top, topInset - 5)
        .padding(.bottom, bottomInset - 4)
    }
}

private enum SentinelTickAlignment: Sendable, Equatable {
    case leading
    case center
    case trailing

    var swiftUIAlignment: Alignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

private struct SentinelAxisTick: Identifiable, Sendable, Equatable {
    let id: String
    let label: String
    let alignment: SentinelTickAlignment

    nonisolated init(id: String, label: String, alignment: SentinelTickAlignment) {
        self.id = id
        self.label = label
        self.alignment = alignment
    }
}

private struct SentinelXAxisRow: View, Equatable {
    let ticks: [SentinelAxisTick]
    let isDark: Bool

    var body: some View {
        HStack(spacing: 0) {
            ForEach(ticks) { @Sendable tick in
                SentinelAxisTickView(label: tick.label, alignment: tick.alignment, isDark: isDark)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

private struct SentinelAxisTickView: View {
    let label: String
    let alignment: SentinelTickAlignment
    let isDark: Bool

    nonisolated init(label: String, alignment: SentinelTickAlignment, isDark: Bool) {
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
            .frame(maxWidth: .infinity, alignment: alignment.swiftUIAlignment)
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
