import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Section wrapper for Overview Card 1: "用量 × 成本" double-log scatter plot (#4 §3).
internal struct UsageScatterPlotSectionView: View {
    @Bindable var viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        let model = viewModel.scatterPlotModel()
        let costAnatomy = viewModel.overviewCostAnatomySnapshot(l10n: l10n)
        let hasAnyRequests = viewModel.heroMetrics.totalRequests > 0

        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(l10n.usageSectionUsageVsCost)

            ConcentricCard {
                UsageScatterPlotCardBody(
                    model: model,
                    costAnatomy: costAnatomy,
                    granularity: $viewModel.scatterGranularity,
                    hasAnyRequests: hasAnyRequests,
                    dataRevision: viewModel.rowDataRevision,
                    l10n: l10n,
                    onInspectPoint: { point in
                        viewModel.inspectScatterPoint(point)
                    }
                )
            }
        }
    }
}

/// Leaf scatter plot card isolating 120Hz pointer hover & selection strictly inside local `@State`
/// (`UsageScatterInteractionMachine`), guaranteeing zero parent `@Observable UsageViewModel` invalidations on mouse move.
private struct UsageScatterPlotCardBody: View {
    let model: UsageScatterPlotModel
    let costAnatomy: UsageOverviewCostAnatomySnapshot
    @Binding var granularity: UsageScatterGranularity
    let hasAnyRequests: Bool
    let dataRevision: UInt64
    let l10n: L10n
    let onInspectPoint: @MainActor (UsageScatterPoint) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var measuredWidth: CGFloat = 760
    @State private var rowLayout: UsageCompactRowLayoutMachine = .unmeasured
    @State private var interaction: UsageScatterInteractionMachine = UsageScatterInteractionMachine()
    @State private var graceTimerTask: Task<Void, Never>? = nil
    @State private var layerOpacity: Double = 1.0

    private static let plotInset: CGFloat = 10

    private var plotHeight: CGFloat {
        let raw = measuredWidth * 0.34
        let clamped = min(max(raw, 220), 320)
        let quantized = (clamped / 20.0).rounded() * 20.0
        return min(max(quantized, 220), 320)
    }

    private var yAxisWidth: CGFloat {
        rowLayout.isCompact ? 40 : 46
    }

    private var activeReadoutPoint: UsageScatterRenderedPoint? {
        guard let activeID = interaction.activePointID else { return nil }
        return model.point(forID: activeID)
    }

    private var showFootnote: Bool {
        !model.isEmpty && (
            model.hasRedOutliers
                || model.hasAmberOutliers
                || model.isTruncated
                || model.unpricedOrZeroOmittedCount > 0
        )
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let outlierCount = model.amberDots.count + model.redDots.count

        VStack(alignment: .leading, spacing: 0) {
            readoutHeaderBar(isDark: isDark)

            Spacer().frame(height: 12)

            if model.isEmpty {
                emptyPlotState(isDark: isDark)
                    .frame(maxWidth: .infinity)
                    .frame(height: plotHeight + 22)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    yAxisColumn(isDark: isDark)
                        .frame(width: yAxisWidth, height: plotHeight)

                    VStack(alignment: .leading, spacing: 6) {
                        plotSurface(isDark: isDark)
                            .frame(maxWidth: .infinity)
                            .frame(height: plotHeight)
                            .opacity(layerOpacity)

                        xAxisRow(isDark: isDark)
                            .frame(height: 14)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    l10n.usageScatterAccessibilitySummary(
                        count: model.plottedCount,
                        outlierCount: outlierCount
                    )
                )

                if showFootnote {
                    Spacer().frame(height: 8)
                    footnoteRow(isDark: isDark)
                }
            }

            if costAnatomy.totalTokens > 0 {
                Spacer().frame(height: 16)
                HimalayaRowDivider()
                Spacer().frame(height: 12)
                UsageCostAnatomyBlockView(
                    anatomy: costAnatomy,
                    barHeight: 8,
                    showInlineTokens: false,
                    title: l10n.usageCostAnatomyTitle,
                    l10n: l10n,
                    isDark: isDark
                )
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let roundedWidth = width.rounded()
            if abs(measuredWidth - roundedWidth) >= 2 {
                measuredWidth = roundedWidth
            }
            let nextLayout = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
            if rowLayout != nextLayout {
                rowLayout = nextLayout
            }
        }
        .onChange(of: granularity) { _, _ in
            applyInteractionEvent(.reset)
            guard !reduceMotion else { return }
            layerOpacity = 0.25
            withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                layerOpacity = 1.0
            }
        }
        .onChange(of: dataRevision) { _, _ in
            let validIDs = Set(model.pointsSortedByX.map(\.id))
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
            case .openTarget(let pointID):
                if let hit = model.point(forID: pointID) {
                    HimalayaHaptics.tap()
                    onInspectPoint(hit.point)
                }
            }
        }
    }

    // MARK: - Readout Header Bar (Fixed 36pt Two-Line Readout + Controls)

    @ViewBuilder
    private func readoutHeaderBar(isDark: Bool) -> some View {
        let granularityOptions: [HimalayaSegmentedOption<UsageScatterGranularity>] = [
            HimalayaSegmentedOption(.session, title: l10n.usageScatterGranularitySessions),
            HimalayaSegmentedOption(.request, title: l10n.usageScatterGranularityRequests)
        ]

        let controls = HStack(spacing: 4) {
            HimalayaSegmentedControl(
                options: granularityOptions,
                selection: $granularity
            )

            HimalayaHelpPopoverTrigger(
                accessibilityLabel: l10n.usageScatterHelpTitle,
                helpText: l10n.usageScatterHelpTitle,
                arrowEdge: .bottom,
                preferDarkPopover: true
            ) {
                UsageScatterHelpPopoverCard(l10n: l10n, accent: theme.accent)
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
        if let active = activeReadoutPoint {
            let pt = active.point
            let primaryLine: String = {
                if pt.granularity == .request, let ts = pt.timestamp {
                    return "\(pt.primaryModelName) · \(UsageViewModel.formatShortClockTime(ts))"
                }
                return pt.label
            }()
            let tokensText = UsageViewModel.formatCompactTokens(pt.totalTokens)
            let costText = UsageViewModel.formatCostUSD(Decimal(pt.totalCostUSD))
            let rateText = UsageViewModel.formatBlendedRatePerMillion(pt.blendedUSDPerMillionTokens)
            let cacheText = l10n.usageScatterCacheShort(UsageViewModel.formatWholePercent(pt.cacheHitRate))
            let baseMetrics = "\(tokensText) tok · \(costText) · \(rateText) · \(cacheText)"

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: primaryLine)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 4) {
                    Text(verbatim: baseMetrics)
                        .font(.system(size: 11, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if pt.isOutlier, let reason = pt.outlierReason {
                        Text(verbatim: "· \(l10n.usageScatterOutlierReason(reason))")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(
                                active.layer == .redOutlier
                                    ? HimalayaColor.statusRed(isDark)
                                    : HimalayaColor.statusAmber(isDark)
                            )
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text(l10n.usageScatterIdlePrompt)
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

    // MARK: - Axes

    private func yAxisColumn(isDark: Bool) -> some View {
        let ticks = model.yTicks
        let inset = Self.plotInset
        return GeometryReader { proxy in
            let w = proxy.size.width
            let usableH = max(1, proxy.size.height - inset * 2)
            ZStack(alignment: .trailing) {
                ForEach(ticks) { @Sendable tick in
                    UsageScatterYTickLabel(
                        label: tick.label,
                        y: round(inset + (1.0 - tick.t) * usableH),
                        width: w,
                        isDark: isDark
                    )
                }
            }
        }
    }

    private func xAxisRow(isDark: Bool) -> some View {
        let ticks = model.xTicks
        let inset = Self.plotInset
        return GeometryReader { proxy in
            let w = proxy.size.width
            let usableW = max(1, w - inset * 2)
            ZStack(alignment: .leading) {
                ForEach(ticks) { @Sendable tick in
                    UsageScatterXTickLabel(
                        label: tick.label,
                        x: round(inset + tick.t * usableW),
                        containerWidth: w,
                        isDark: isDark
                    )
                }
            }
        }
    }

    // MARK: - 3-Layer DisplayLink-Safe Plot Surface

    private func plotSurface(isDark: Bool) -> some View {
        let inset = Self.plotInset
        let normalOpacity = isDark ? 0.42 : 0.32
        let yTickFractions = model.yTicks.map(\.t)
        let isoLines = model.isoCostLines
        let normalDots = model.normalDots
        let amberDots = model.amberDots
        let redDots = model.redDots
        let cardBG = HimalayaColor.cardSurface(isDark)
        let ringTarget = activeReadoutPoint

        return GeometryReader { proxy in
            let size = proxy.size
            let plotW = max(1, size.width - inset * 2)
            let plotH = max(1, size.height - inset * 2)

            ZStack(alignment: .topLeading) {
                UsageScatterHorizontalGridShape(tickFractions: yTickFractions, inset: inset)
                    .stroke(
                        HimalayaColor.borderSubtle(isDark).opacity(0.65),
                        style: StrokeStyle(lineWidth: 1, dash: [3, 3])
                    )

                UsageScatterIsoCostLinesShape(lines: isoLines, inset: inset)
                    .stroke(
                        HimalayaColor.borderSubtle(isDark),
                        style: StrokeStyle(lineWidth: 1)
                    )

                ForEach(isoLines) { @Sendable line in
                    UsageScatterIsoLabelBadge(
                        line: line,
                        inset: inset,
                        plotW: plotW,
                        plotH: plotH,
                        size: size,
                        isDark: isDark
                    )
                }

                // Layer 1: Normal dots
                UsageScatterDotsShape(dots: normalDots, inset: inset)
                    .fill(HimalayaColor.textSecondary(isDark).opacity(normalOpacity))

                // Layer 2: Amber outlier dots
                if !amberDots.isEmpty {
                    UsageScatterDotsShape(dots: amberDots, inset: inset)
                        .fill(HimalayaColor.statusAmber(isDark).opacity(0.90))
                    UsageScatterDotsShape(dots: amberDots, inset: inset)
                        .stroke(cardBG, lineWidth: 1)
                }

                // Layer 3: Red >200K outlier dots (top layer)
                if !redDots.isEmpty {
                    UsageScatterDotsShape(dots: redDots, inset: inset)
                        .fill(HimalayaColor.statusRed(isDark).opacity(0.90))
                    UsageScatterDotsShape(dots: redDots, inset: inset)
                        .stroke(cardBG, lineWidth: 1)
                }

                // Concentric hover / selection ring
                if let target = ringTarget {
                    let cx = round(inset + target.nx * plotW)
                    let cy = round(inset + (1.0 - target.ny) * plotH)
                    let innerDiameter = round(target.diameter + 3)
                    let outerDiameter = round(target.diameter + 7)
                    ZStack {
                        Circle()
                            .strokeBorder(cardBG, lineWidth: 1.5)
                            .frame(width: innerDiameter, height: innerDiameter)
                        Circle()
                            .strokeBorder(theme.accent, lineWidth: 2)
                            .frame(width: outerDiameter, height: outerDiameter)
                    }
                    .position(x: cx, y: cy)
                    .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    let nearest = model.nearestPoint(
                        to: location,
                        in: size,
                        currentHoveredID: interaction.hoveredPointID
                    )
                    applyInteractionEvent(.pointerHovered(nearestID: nearest?.id))
                case .ended:
                    applyInteractionEvent(.pointerExited)
                }
            }
            .gesture(
                SpatialTapGesture()
                    .onEnded { value in
                        let hit = model.nearestPoint(
                            to: value.location,
                            in: size,
                            currentHoveredID: interaction.hoveredPointID
                        )
                        if let hit {
                            applyInteractionEvent(.pointTapped(pointID: hit.id))
                        }
                    }
            )
        }
    }

    // MARK: - Footnote & Empty State

    private func footnoteRow(isDark: Bool) -> some View {
        HStack(spacing: 12) {
            if model.hasRedOutliers || model.hasAmberOutliers {
                HStack(spacing: 10) {
                    if model.hasRedOutliers {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(HimalayaColor.statusRed(isDark))
                                .frame(width: 6, height: 6)
                            Text(l10n.usageScatterLegendLongContext)
                                .font(.system(size: 10.5, weight: .regular))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                        }
                    }
                    if model.hasAmberOutliers {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(HimalayaColor.statusAmber(isDark))
                                .frame(width: 6, height: 6)
                            Text(l10n.usageScatterLegendOtherOutlier)
                                .font(.system(size: 10.5, weight: .regular))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                        }
                    }
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                if model.isTruncated {
                    Text(
                        verbatim: l10n.usageScatterTruncatedFootnote(
                            shown: UsageViewModel.formatExactInteger(Int64(model.plottedCount)),
                            total: UsageViewModel.formatExactInteger(Int64(model.rawTotalCount))
                        )
                    )
                    .font(.system(size: 10.5, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                }
                if model.unpricedOrZeroOmittedCount > 0 {
                    Text(verbatim: l10n.usageScatterUnpricedOmitted(model.unpricedOrZeroOmittedCount))
                        .font(.system(size: 10.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                }
            }
        }
    }

    @ViewBuilder
    private func emptyPlotState(isDark: Bool) -> some View {
        let isUnpricedOnly = hasAnyRequests && model.unpricedOrZeroOmittedCount > 0
        VStack {
            Spacer(minLength: 0)
            HimalayaEmptyStateView(
                kind: .initial,
                title: isUnpricedOnly ? l10n.usageScatterEmptyUnpriced : l10n.usageScatterEmptyNoData,
                message: isUnpricedOnly ? l10n.usageScatterEmptyUnpricedMessage : nil
            ) {
                UsageModuleMark(size: 20, isSelected: false)
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: - DisplayLink-Safe Nonisolated Shapes & Pure Value Labels

internal struct UsageScatterDotsShape: Shape {
    let dots: [UsageScatterDotGeometry]
    let inset: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !dots.isEmpty,
              rect.minX.isFinite, rect.minY.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0,
              inset.isFinite, inset >= 0 else {
            return path
        }
        let plotW = max(1, rect.width - inset * 2)
        let plotH = max(1, rect.height - inset * 2)
        for dot in dots {
            guard dot.nx.isFinite, dot.ny.isFinite, dot.diameter.isFinite, dot.diameter > 0 else { continue }
            let cx = round(rect.minX + inset + dot.nx * plotW)
            let cy = round(rect.minY + inset + (1.0 - dot.ny) * plotH)
            let d = max(1, round(dot.diameter))
            let r = d * 0.5
            guard cx.isFinite, cy.isFinite else { continue }
            path.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: d, height: d))
        }
        return path
    }
}

internal struct UsageScatterHorizontalGridShape: Shape {
    let tickFractions: [CGFloat]
    let inset: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.minX.isFinite, rect.minY.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0,
              inset.isFinite, inset >= 0 else {
            return path
        }
        let plotH = max(1, rect.height - inset * 2)
        for t in tickFractions {
            guard t.isFinite else { continue }
            let y = round(rect.minY + inset + (1.0 - t) * plotH) + 0.5
            guard y.isFinite else { continue }
            path.move(to: CGPoint(x: rect.minX, y: y))
            path.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        return path
    }
}

internal struct UsageScatterIsoCostLinesShape: Shape {
    let lines: [UsageScatterIsoCostLine]
    let inset: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !lines.isEmpty,
              rect.minX.isFinite, rect.minY.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0,
              inset.isFinite, inset >= 0 else {
            return path
        }
        let plotW = max(1, rect.width - inset * 2)
        let plotH = max(1, rect.height - inset * 2)
        for line in lines {
            guard line.nx1.isFinite, line.ny1.isFinite, line.nx2.isFinite, line.ny2.isFinite else { continue }
            let p1 = CGPoint(
                x: round(rect.minX + inset + line.nx1 * plotW),
                y: round(rect.minY + inset + (1.0 - line.ny1) * plotH)
            )
            let p2 = CGPoint(
                x: round(rect.minX + inset + line.nx2 * plotW),
                y: round(rect.minY + inset + (1.0 - line.ny2) * plotH)
            )
            guard p1.x.isFinite, p1.y.isFinite, p2.x.isFinite, p2.y.isFinite else { continue }
            path.move(to: p1)
            path.addLine(to: p2)
        }
        return path
    }
}

private struct UsageScatterYTickLabel: View {
    let label: String
    let y: CGFloat
    let width: CGFloat
    let isDark: Bool

    nonisolated init(label: String, y: CGFloat, width: CGFloat, isDark: Bool) {
        self.label = label
        self.y = y
        self.width = width
        self.isDark = isDark
    }

    var body: some View {
        Text(verbatim: label)
            .font(.system(size: 10, weight: .regular))
            .monospacedDigit()
            .foregroundStyle(HimalayaColor.textTertiary(isDark))
            .lineLimit(1)
            .frame(width: width, alignment: .trailing)
            .position(x: round(width * 0.5), y: y)
    }
}

private struct UsageScatterXTickLabel: View {
    let label: String
    let x: CGFloat
    let containerWidth: CGFloat
    let isDark: Bool

    nonisolated init(label: String, x: CGFloat, containerWidth: CGFloat, isDark: Bool) {
        self.label = label
        self.x = x
        self.containerWidth = containerWidth
        self.isDark = isDark
    }

    var body: some View {
        let clampedX = min(max(18, x), max(18, containerWidth - 18))
        Text(verbatim: label)
            .font(.system(size: 10, weight: .regular))
            .monospacedDigit()
            .foregroundStyle(HimalayaColor.textTertiary(isDark))
            .lineLimit(1)
            .position(x: round(clampedX), y: 7)
    }
}

private struct UsageScatterIsoLabelBadge: View {
    let line: UsageScatterIsoCostLine
    let inset: CGFloat
    let plotW: CGFloat
    let plotH: CGFloat
    let size: CGSize
    let isDark: Bool

    nonisolated init(
        line: UsageScatterIsoCostLine,
        inset: CGFloat,
        plotW: CGFloat,
        plotH: CGFloat,
        size: CGSize,
        isDark: Bool
    ) {
        self.line = line
        self.inset = inset
        self.plotW = plotW
        self.plotH = plotH
        self.size = size
        self.isDark = isDark
    }

    var body: some View {
        let endX = inset + line.nx2 * plotW
        let endY = inset + (1.0 - line.ny2) * plotH
        let badgeX: CGFloat = line.exitsTop
            ? min(max(30, endX), max(30, size.width - 30))
            : max(30, size.width - 28)
        let badgeY: CGFloat = line.exitsTop
            ? 10
            : min(max(12, endY), max(12, size.height - 12))

        Text(verbatim: line.label)
            .font(.system(size: 10, weight: .regular))
            .monospacedDigit()
            .foregroundStyle(HimalayaColor.textTertiary(isDark))
            .lineLimit(1)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(
                HimalayaColor.cardSurface(isDark).opacity(0.92),
                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
            )
            .position(x: round(badgeX), y: round(badgeY))
            .allowsHitTesting(false)
    }
}

private struct UsageScatterHelpPopoverCard: View {
    let l10n: L10n
    let accent: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Circle()
                    .fill(accent)
                    .frame(width: 7, height: 7)
                Text(l10n.usageScatterHelpTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white)
            }
            Text(l10n.usageScatterHelpDetail)
                .font(.system(size: 11))
                .foregroundStyle(Color.white.opacity(0.76))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 268)
        .background(Color(red: 0.085, green: 0.095, blue: 0.120))
        .preferredColorScheme(.dark)
    }
}
