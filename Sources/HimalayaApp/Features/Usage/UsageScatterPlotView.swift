import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Atelier embedded scatter plot content rendered inside the left Explore card of
/// `UsageExploreAttributionGridView`. Header lens & granularity controls live in the parent card.
internal struct UsageScatterPlotContentView: View {
    @Bindable var viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        let hasMetadata = viewModel.hasConversationMetadata
        let effectiveGranularity: UsageScatterGranularity = hasMetadata
            ? viewModel.scatterGranularity
            : .request
        let model = viewModel.scatterPlotModel(granularity: effectiveGranularity)
        let hasAnyRequests = viewModel.heroMetrics.totalRequests > 0

        UsageScatterPlotCardBody(
            model: model,
            granularity: $viewModel.scatterGranularity,
            effectiveGranularity: effectiveGranularity,
            hasConversationMetadata: hasMetadata,
            hasAnyRequests: hasAnyRequests,
            dataRevision: viewModel.rowDataRevision,
            showGranularityControl: false,
            l10n: l10n,
            onInspectPoint: { point in
                viewModel.inspectScatterPoint(point)
            }
        )
    }
}

/// Backward-compatible standalone section wrapper for legacy `UsageModuleView` call sites
/// prior to Step 2.D final assembly.
internal struct UsageScatterPlotSectionView: View {
    @Bindable var viewModel: UsageViewModel
    let l10n: L10n

    var body: some View {
        let hasMetadata = viewModel.hasConversationMetadata
        let effectiveGranularity: UsageScatterGranularity = hasMetadata
            ? viewModel.scatterGranularity
            : .request
        let model = viewModel.scatterPlotModel(granularity: effectiveGranularity)
        let hasAnyRequests = viewModel.heroMetrics.totalRequests > 0

        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(l10n.usageSectionUsageVsCost)

            ConcentricCard {
                UsageScatterPlotCardBody(
                    model: model,
                    granularity: $viewModel.scatterGranularity,
                    effectiveGranularity: effectiveGranularity,
                    hasConversationMetadata: hasMetadata,
                    hasAnyRequests: hasAnyRequests,
                    dataRevision: viewModel.rowDataRevision,
                    showGranularityControl: true,
                    l10n: l10n,
                    onInspectPoint: { point in
                        viewModel.inspectScatterPoint(point)
                    }
                )
            }
        }
    }
}

/// Leaf scatter plot view isolating 120Hz pointer hover & selection strictly inside local `@State`
/// (`UsageScatterInteractionMachine`, 120ms Coyote time), guaranteeing zero `@Observable UsageViewModel`
/// mutations on pointer motion and strictly coloring outliers from `UsageScatterOutlierReason` (C9).
private struct UsageScatterPlotCardBody: View {
    let model: UsageScatterPlotModel
    @Binding var granularity: UsageScatterGranularity
    let effectiveGranularity: UsageScatterGranularity
    let hasConversationMetadata: Bool
    let hasAnyRequests: Bool
    let dataRevision: UInt64
    let showGranularityControl: Bool
    let l10n: L10n
    let onInspectPoint: @MainActor (UsageScatterPoint) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var measuredWidth: CGFloat = 560
    @State private var measuredPlotWidth: CGFloat = 0
    @State private var rowLayout: UsageCompactRowLayoutMachine = .unmeasured
    @State private var interaction: UsageScatterInteractionMachine = UsageScatterInteractionMachine()
    @State private var graceTimerTask: Task<Void, Never>? = nil
    @State private var layerOpacity: Double = 1.0

    private static let plotInset: CGFloat = 10

    /// Single source of truth for scatter dot coloring (C9): exclusively driven by `UsageScatterOutlierReason`.
    private nonisolated static func dotLayer(for reason: UsageScatterOutlierReason?) -> UsageScatterDotLayer {
        switch reason {
        case .none:
            return .normal
        case .longContextSurcharge:
            return .redOutlier
        case .lowCacheEfficiency, .highBlendedRate, .highAbsoluteCost:
            return .amberOutlier
        }
    }

    private struct PartitionedDots: Sendable {
        let normal: [UsageScatterDotGeometry]
        let amber: [UsageScatterDotGeometry]
        let red: [UsageScatterDotGeometry]

        var hasRed: Bool { !red.isEmpty }
        var hasAmber: Bool { !amber.isEmpty }
        var outlierCount: Int { amber.count + red.count }
    }

    private var partitionedDots: PartitionedDots {
        var normal: [UsageScatterDotGeometry] = []
        var amber: [UsageScatterDotGeometry] = []
        var red: [UsageScatterDotGeometry] = []
        normal.reserveCapacity(model.pointsSortedByX.count)

        for rendered in model.pointsSortedByX {
            let dot = UsageScatterDotGeometry(
                nx: rendered.nx,
                ny: rendered.ny,
                diameter: rendered.diameter
            )
            switch Self.dotLayer(for: rendered.point.outlierReason) {
            case .normal:
                normal.append(dot)
            case .amberOutlier:
                amber.append(dot)
            case .redOutlier:
                red.append(dot)
            }
        }
        return PartitionedDots(normal: normal, amber: amber, red: red)
    }

    private var plotHeight: CGFloat {
        let raw = measuredWidth * 0.36
        let clamped = min(max(raw, 196), 260)
        let quantized = (clamped / 16.0).rounded() * 16.0
        return min(max(quantized, 196), 260)
    }

    private var yAxisWidth: CGFloat {
        rowLayout.isCompact ? 38 : 44
    }

    private var activeReadoutPoint: UsageScatterRenderedPoint? {
        guard let activeID = interaction.activePointID else { return nil }
        return model.point(forID: activeID)
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let dots = partitionedDots
        let showFootnote = !model.isEmpty && (
            dots.hasRed
                || dots.hasAmber
                || model.isTruncated
                || model.unpricedOrZeroOmittedCount > 0
                || !hasConversationMetadata
        )

        VStack(alignment: .leading, spacing: 0) {
            readoutHeaderBar(isDark: isDark)

            Spacer().frame(height: 10)

            if model.isEmpty {
                emptyPlotState(isDark: isDark)
                    .frame(maxWidth: .infinity)
                    .frame(height: plotHeight + 20)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    yAxisColumn(isDark: isDark)
                        .frame(width: yAxisWidth, height: plotHeight)

                    VStack(alignment: .leading, spacing: 6) {
                        plotSurface(dots: dots, isDark: isDark)
                            .frame(maxWidth: .infinity)
                            .frame(height: plotHeight)
                            .opacity(layerOpacity)
                            .background(
                                Color.clear
                                    .onGeometryChange(for: CGFloat.self) { proxy in
                                        proxy.size.width
                                    } action: { width in
                                        guard width.isFinite, width > 0 else { return }
                                        if abs(measuredPlotWidth - width) >= 0.5 {
                                            measuredPlotWidth = width
                                        }
                                    }
                            )

                        xAxisRow(isDark: isDark)
                            .frame(maxWidth: .infinity)
                            .frame(height: 14)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    l10n.usageScatterAccessibilitySummary(
                        count: model.plottedCount,
                        outlierCount: dots.outlierCount
                    )
                )

                if showFootnote {
                    Spacer().frame(height: 8)
                    footnoteRow(dots: dots, isDark: isDark)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.clear
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    guard width.isFinite, width > 0 else { return }
                    let roundedWidth = width.rounded()
                    if abs(measuredWidth - roundedWidth) >= 2 {
                        measuredWidth = roundedWidth
                    }
                    let nextLayout = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
                    if rowLayout != nextLayout {
                        rowLayout = nextLayout
                    }
                }
        )
        .onChange(of: effectiveGranularity) { _, _ in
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

    // MARK: - Readout Header Bar (Fixed 36pt Two-Line Readout, Zero CLS)

    @ViewBuilder
    private func readoutHeaderBar(isDark: Bool) -> some View {
        let helpButton = HimalayaHelpPopoverTrigger(
            accessibilityLabel: l10n.usageScatterHelpTitle,
            helpText: l10n.usageScatterHelpTitle,
            arrowEdge: .bottom,
            preferDarkPopover: true
        ) {
            UsageScatterHelpPopoverCard(l10n: l10n, accent: theme.accent)
        }

        if showGranularityControl {
            let controls = HStack(spacing: 6) {
                if hasConversationMetadata {
                    let granularityOptions: [HimalayaSegmentedOption<UsageScatterGranularity>] = [
                        HimalayaSegmentedOption(.session, title: l10n.usageScatterBySession),
                        HimalayaSegmentedOption(.request, title: l10n.usageScatterByRequest)
                    ]
                    HimalayaSegmentedControl(
                        options: granularityOptions,
                        selection: $granularity
                    )
                } else {
                    HimalayaBadge(
                        l10n.usageScatterByRequest,
                        tone: .neutral,
                        leading: .symbol("lock")
                    )
                    .help(l10n.usageScatterMetadataOfflineLockedHint)
                }

                helpButton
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
                HStack(alignment: .center, spacing: 10) {
                    readoutLines(isDark: isDark)
                        .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36, alignment: .leading)

                    controls
                }
                .frame(height: 36)
            }
        } else {
            HStack(alignment: .center, spacing: 8) {
                readoutLines(isDark: isDark)
                    .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36, alignment: .leading)

                helpButton
            }
            .frame(height: 36)
        }
    }

    @ViewBuilder
    private func readoutLines(isDark: Bool) -> some View {
        if let active = activeReadoutPoint {
            let pt = active.point
            let layer = Self.dotLayer(for: pt.outlierReason)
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
                HStack(spacing: 6) {
                    Text(verbatim: primaryLine)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(l10n.usageScatterClickInspectHint)
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(theme.accent)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                HStack(spacing: 4) {
                    Text(verbatim: baseMetrics)
                        .font(.system(size: 11, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let reason = pt.outlierReason {
                        Text(verbatim: "· \(l10n.usageScatterOutlierReason(reason))")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(
                                layer == .redOutlier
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

                Text(verbatim: hasConversationMetadata ? " " : l10n.usageScatterMetadataOfflineLockedHint)
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityHidden(hasConversationMetadata)
            }
        }
    }

    // MARK: - Axes (Zero GeometryReader — Pure Value Positions)

    private func yAxisColumn(isDark: Bool) -> some View {
        let ticks = model.yTicks
        let inset = Self.plotInset
        let width = yAxisWidth
        let usableH = max(1, plotHeight - inset * 2)

        return ZStack(alignment: .trailing) {
            ForEach(ticks) { @Sendable tick in
                UsageScatterYTickLabel(
                    label: tick.label,
                    y: round(inset + (1.0 - tick.t) * usableH),
                    width: width,
                    isDark: isDark
                )
            }
        }
    }

    private func xAxisRow(isDark: Bool) -> some View {
        let ticks = model.xTicks
        let inset = Self.plotInset
        let w = max(1, measuredPlotWidth)
        let usableW = max(1, w - inset * 2)

        return ZStack(alignment: .leading) {
            if measuredPlotWidth > 0 {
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

    // MARK: - 3-Layer DisplayLink-Safe Nonisolated Shape Surface

    private func plotSurface(dots: PartitionedDots, isDark: Bool) -> some View {
        let inset = Self.plotInset
        let normalOpacity = isDark ? 0.44 : 0.34
        let yTickFractions = model.yTicks.map(\.t)
        let isoLines = model.isoCostLines
        let cardBG = HimalayaColor.cardSurface(isDark)
        let surfaceTint = HimalayaColor.inputSurface(isDark).opacity(isDark ? 0.55 : 0.65)
        let plotShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)
        let ringTarget = activeReadoutPoint
        let size = CGSize(width: measuredPlotWidth, height: plotHeight)
        let plotW = max(1, size.width - inset * 2)
        let plotH = max(1, size.height - inset * 2)

        return ZStack(alignment: .topLeading) {
            plotShape
                .fill(surfaceTint)

            UsageScatterHorizontalGridShape(tickFractions: yTickFractions, inset: inset)
                .stroke(
                    HimalayaColor.borderSubtle(isDark).opacity(0.60),
                    style: StrokeStyle(lineWidth: 1, dash: [3, 3])
                )

            UsageScatterIsoCostLinesShape(lines: isoLines, inset: inset)
                .stroke(
                    HimalayaColor.borderSubtle(isDark).opacity(0.90),
                    style: StrokeStyle(lineWidth: 1, dash: [3, 4])
                )

            if size.width > 0 {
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
            }

            // Layer 1: Normal dots (outlierReason == nil)
            if !dots.normal.isEmpty {
                UsageScatterDotsShape(dots: dots.normal, inset: inset)
                    .fill(theme.accent.opacity(normalOpacity))
            }

            // Layer 2: Amber outlier dots (lowCacheEfficiency / highBlendedRate / highAbsoluteCost)
            if !dots.amber.isEmpty {
                UsageScatterDotsShape(dots: dots.amber, inset: inset)
                    .fill(HimalayaColor.statusAmber(isDark).opacity(0.92))
                UsageScatterDotsShape(dots: dots.amber, inset: inset)
                    .stroke(cardBG, lineWidth: 1)
            }

            // Layer 3: Red >200K outlier dots (longContextSurcharge)
            if !dots.red.isEmpty {
                UsageScatterDotsShape(dots: dots.red, inset: inset)
                    .fill(HimalayaColor.statusRed(isDark).opacity(0.92))
                UsageScatterDotsShape(dots: dots.red, inset: inset)
                    .stroke(cardBG, lineWidth: 1)
            }

            // Concentric hover / selection focus ring
            if size.width > 0, let target = ringTarget {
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
        .clipShape(plotShape)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            guard size.width > 0 else { return }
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
                    guard size.width > 0 else { return }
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

    // MARK: - Footnote & Empty State

    private func footnoteRow(dots: PartitionedDots, isDark: Bool) -> some View {
        HStack(spacing: 10) {
            if dots.hasRed || dots.hasAmber {
                HStack(spacing: 10) {
                    if dots.hasRed {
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
                    if dots.hasAmber {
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

    nonisolated init(dots: [UsageScatterDotGeometry], inset: CGFloat) {
        self.dots = dots
        self.inset = inset
    }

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

    nonisolated init(tickFractions: [CGFloat], inset: CGFloat) {
        self.tickFractions = tickFractions
        self.inset = inset
    }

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

    nonisolated init(lines: [UsageScatterIsoCostLine], inset: CGFloat) {
        self.lines = lines
        self.inset = inset
    }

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
