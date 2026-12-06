import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Pure SwiftUI, zero-`Canvas`, DisplayLink-safe trend chart embedded inside the Usage Overview card.
/// Mirrors CC Switch's metric-synchronized hourly/daily Bar & Area trend chart with smart hit-rate Y-axis scaling.
internal struct UsageTrendChartView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let series: UsageTrendSeriesSnapshot
    let style: UsageTrendChartStyle
    let l10n: L10n
    let onSelectStyle: @MainActor (UsageTrendChartStyle) -> Void

    @State private var hoveredIndex: Int? = nil

    private let plotHeight: CGFloat = 126
    private let yAxisWidth: CGFloat = 46

    private func accentColor(isDark: Bool) -> Color {
        switch series.metric {
        case .cost, .requests, .tokens:
            return theme.accent
        case .hitRate:
            return HimalayaColor.statusGreen(isDark)
        }
    }

    private var hoveredPoint: UsageTrendPointSnapshot? {
        guard let hoveredIndex, series.points.indices.contains(hoveredIndex) else {
            return nil
        }
        return series.points[hoveredIndex]
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let accent = accentColor(isDark: isDark)

        VStack(alignment: .leading, spacing: 8) {
            // Top bar: granularity / live hover readout + Bar/Area style toggle
            HStack(spacing: 10) {
                if let hovered = hoveredPoint {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(accent)
                            .frame(width: 6, height: 6)
                        Text(verbatim: hovered.tooltipLabel)
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                        Text(verbatim: hovered.formattedValue)
                            .font(.system(size: 11, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)
                        Text(verbatim: "·")
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                        Text(verbatim: hovered.secondaryDetail)
                            .font(.system(size: 11, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                    }
                } else {
                    Text(series.isHourly ? l10n.usageTrendHourlyLabel : l10n.usageTrendDailyLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                }

                Spacer(minLength: 8)

                UsageTrendStyleToggle(
                    style: style,
                    barLabel: l10n.usageTrendStyleBar,
                    areaLabel: l10n.usageTrendStyleArea,
                    isDark: isDark,
                    onSelect: onSelectStyle
                )
            }
            .frame(minHeight: 24)

            if series.points.isEmpty {
                VStack(spacing: 4) {
                    Text(l10n.usageTrendEmptyLabel)
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                }
                .frame(maxWidth: .infinity)
                .frame(height: plotHeight + 20)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(verbatim: series.yTickLabels.first ?? "")
                            .font(.system(size: 10, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        Spacer(minLength: 0)
                        Text(verbatim: series.yTickLabels.count > 1 ? series.yTickLabels[1] : "")
                            .font(.system(size: 10, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        Spacer(minLength: 0)
                        Text(verbatim: series.yTickLabels.count > 2 ? series.yTickLabels[2] : "0")
                            .font(.system(size: 10, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    }
                    .frame(width: yAxisWidth, height: plotHeight, alignment: .trailing)

                    VStack(alignment: .leading, spacing: 6) {
                        UsageTrendPlotAreaView(
                            series: series,
                            style: style,
                            isDark: isDark,
                            accent: accent,
                            reduceMotion: reduceMotion,
                            hoveredIndex: $hoveredIndex
                        )
                        .frame(maxWidth: .infinity)
                        .frame(height: plotHeight)

                        UsageTrendXAxisLabelsView(
                            ticks: selectedXAxisTicks(),
                            isDark: isDark
                        )
                    }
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
                return UsageChartXAxisTick(id: pt.id, label: pt.axisLabel, alignment: align)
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
            return UsageChartXAxisTick(id: "\(pt.id)-\(pos)", label: pt.axisLabel, alignment: align)
        }
    }
}

private struct UsageTrendPlotAreaView: View {
    let series: UsageTrendSeriesSnapshot
    let style: UsageTrendChartStyle
    let isDark: Bool
    let accent: Color
    let reduceMotion: Bool
    @Binding var hoveredIndex: Int?

    private func normalizedHeights(ySpan: Double) -> [CGFloat?] {
        series.points.map { pt in
            guard pt.hasData else { return nil }
            let raw = (pt.value - series.yMin) / ySpan
            return CGFloat(min(max(raw, 0.0), 1.0))
        }
    }

    var body: some View {
        let count = series.points.count
        let ySpan = max(1e-9, series.yMax - series.yMin)
        let heights = normalizedHeights(ySpan: ySpan)

        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let height = max(1, proxy.size.height)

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

                if let hoveredIndex, count > 0, hoveredIndex >= 0, hoveredIndex < count {
                    let slotWidth = width / CGFloat(count)
                    let centerX = (CGFloat(hoveredIndex) + 0.5) * slotWidth
                    Rectangle()
                        .fill(HimalayaColor.borderControl(isDark))
                        .frame(width: 1, height: height)
                        .position(x: max(0.5, min(width - 0.5, round(centerX) + 0.5)), y: height * 0.5)
                }

                if series.hasAnyData {
                    switch style {
                    case .bar:
                        UsageBarPlotShape(
                            normalizedHeights: heights,
                            hoveredIndex: hoveredIndex
                        )
                        .fill(accent.opacity(hoveredIndex == nil ? 0.88 : 0.58))

                        if let hoveredIndex, hoveredIndex >= 0, hoveredIndex < count {
                            UsageSingleBarShape(
                                normalizedHeights: heights,
                                targetIndex: hoveredIndex
                            )
                            .fill(accent)
                        }

                    case .area:
                        UsageAreaFillShape(normalizedHeights: heights)
                            .fill(
                                LinearGradient(
                                    colors: [accent.opacity(0.28), accent.opacity(0.02)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                        UsageAreaLineShape(normalizedHeights: heights)
                            .stroke(
                                accent,
                                style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
                            )

                        if let hoveredIndex, hoveredIndex >= 0, hoveredIndex < heights.count,
                           let h = heights[hoveredIndex] {
                            let slotWidth = width / CGFloat(max(1, count))
                            let cx = count == 1 ? width / 2.0 : (CGFloat(hoveredIndex) + 0.5) * slotWidth
                            let cy = height - max(2, h * (height - 6))
                            Circle()
                                .fill(accent)
                                .overlay(Circle().strokeBorder(HimalayaColor.cardSurface(isDark), lineWidth: 2))
                                .frame(width: 8, height: 8)
                                .position(x: cx, y: cy)
                        }
                    }
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    guard count > 0 else {
                        hoveredIndex = nil
                        return
                    }
                    let slotWidth = width / CGFloat(count)
                    let raw = Int(floor(location.x / max(1, slotWidth)))
                    let clamped = min(max(raw, 0), count - 1)
                    if hoveredIndex != clamped {
                        hoveredIndex = clamped
                    }
                case .ended:
                    if hoveredIndex != nil {
                        hoveredIndex = nil
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hoveredIndex)
    }
}

private struct UsageTrendXAxisLabelsView: View {
    let ticks: [UsageChartXAxisTick]
    let isDark: Bool

    var body: some View {
        HStack(spacing: 0) {
            ForEach(ticks) { @Sendable tick in
                UsageChartXAxisTickView(label: tick.label, alignment: tick.alignment, isDark: isDark)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

private struct UsageChartXAxisTick: Identifiable, Sendable, Equatable {
    let id: String
    let label: String
    let alignment: Alignment

    nonisolated init(id: String, label: String, alignment: Alignment) {
        self.id = id
        self.label = label
        self.alignment = alignment
    }
}

private struct UsageChartXAxisTickView: View {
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
            .font(.system(size: 10, weight: .regular))
            .monospacedDigit()
            .foregroundStyle(HimalayaColor.textTertiary(isDark))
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

private struct UsageHorizontalDashedLine: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let y = rect.midY
        path.move(to: CGPoint(x: rect.minX, y: y))
        path.addLine(to: CGPoint(x: rect.maxX, y: y))
        return path
    }
}

private struct UsageBarPlotShape: Shape {
    let normalizedHeights: [CGFloat?]
    let hoveredIndex: Int?

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = normalizedHeights.count
        guard count > 0, rect.width > 0, rect.height > 0 else { return path }

        let slotWidth = rect.width / CGFloat(count)
        let barWidth = min(28, max(3, slotWidth * 0.60))
        let topPad: CGFloat = 6
        let usableHeight = max(1, rect.height - topPad)

        for idx in 0..<count {
            if let hoveredIndex, idx == hoveredIndex { continue }
            guard let h = normalizedHeights[idx] else { continue }
            let barHeight = max(2, h * usableHeight)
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
              let h = normalizedHeights[targetIndex],
              rect.width > 0, rect.height > 0 else {
            return path
        }
        let slotWidth = rect.width / CGFloat(count)
        let barWidth = min(28, max(3, slotWidth * 0.60))
        let topPad: CGFloat = 6
        let usableHeight = max(1, rect.height - topPad)
        let barHeight = max(2, h * usableHeight)
        let x = rect.minX + (CGFloat(targetIndex) + 0.5) * slotWidth - barWidth / 2.0
        let y = rect.maxY - barHeight
        let radius = min(4.0, barWidth / 2.0, barHeight)
        addTopRoundedBar(to: &path, rect: CGRect(x: x, y: y, width: barWidth, height: barHeight), radius: radius)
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
        guard count > 0, rect.width > 0, rect.height > 0 else { return path }

        let slotWidth = rect.width / CGFloat(count)
        let topPad: CGFloat = 6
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
        guard count > 0, rect.width > 0, rect.height > 0 else { return path }

        let slotWidth = rect.width / CGFloat(count)
        let topPad: CGFloat = 6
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

private struct UsageTrendStyleToggle: View {
    let style: UsageTrendChartStyle
    let barLabel: String
    let areaLabel: String
    let isDark: Bool
    let onSelect: @MainActor (UsageTrendChartStyle) -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        HStack(spacing: 2) {
            UsageTrendStyleOptionButton(
                systemImage: "chart.bar.fill",
                accessibilityLabel: barLabel,
                isActive: style == .bar,
                isDark: isDark,
                action: { onSelect(.bar) }
            )
            UsageTrendStyleOptionButton(
                systemImage: "chart.xyaxis.line",
                accessibilityLabel: areaLabel,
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

private struct UsageTrendStyleOptionButton: View {
    let systemImage: String
    let accessibilityLabel: String
    let isActive: Bool
    let isDark: Bool
    let action: @MainActor () -> Void

    @FocusState private var isFocused: Bool
    @State private var isHovered = false
    @State private var isKeyboardFocused = false

    private let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)

    var body: some View {
        Button {
            HimalayaHaptics.snap()
            action()
        } label: {
            HimalayaIcon(systemImage, size: 11)
                .foregroundStyle(isActive ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                .frame(width: 24, height: 22)
                .background(
                    isActive
                        ? HimalayaColor.cardSurface(isDark)
                        : (isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear),
                    in: shape
                )
                .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
                .frame(minWidth: 28, minHeight: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focused($isFocused)
        .focusEffectDisabled()
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
        .help(accessibilityLabel)
        .accessibilityLabel(accessibilityLabel)
    }
}
