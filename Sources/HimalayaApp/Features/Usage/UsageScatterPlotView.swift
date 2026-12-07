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
        let effectiveGranularity: UsageScatterGranularity = hasMetadata ? viewModel.scatterGranularity : .request
        UsageScatterPlotCardBody(
            model: viewModel.scatterPlotModel(granularity: effectiveGranularity),
            effectiveGranularity: effectiveGranularity,
            hasConversationMetadata: hasMetadata,
            hasAnyRequests: viewModel.heroMetrics.totalRequests > 0,
            dataRevision: viewModel.rowDataRevision,
            l10n: l10n,
            onInspectPoint: { viewModel.inspectScatterPoint($0) }
        )
    }
}

/// Leaf scatter plot view isolating 120Hz pointer hover & selection strictly inside local `@State`
/// (`UsageCoyoteHoverController`), consuming pre-bucketed `UsageScatterPlotModel` layers (zero
/// 120Hz array allocation) and strictly coloring outliers from `UsageScatterOutlierReason` (C9).
private struct UsageScatterPlotCardBody: View {
    let model: UsageScatterPlotModel
    let effectiveGranularity: UsageScatterGranularity
    let hasConversationMetadata: Bool
    let hasAnyRequests: Bool
    let dataRevision: UInt64
    let l10n: L10n
    let onInspectPoint: @MainActor (UsageScatterPoint) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var measuredWidth: CGFloat = 560
    @State private var measuredPlotWidth: CGFloat = 0
    @State private var rowLayout: UsageCompactRowLayoutMachine = .unmeasured
    @State private var hoverController = UsageCoyoteHoverController()
    @State private var layerOpacity: Double = 1.0

    private static let plotInset: CGFloat = 10

    private var plotHeight: CGFloat {
        let clamped = min(max(measuredWidth * 0.36, 196), 260)
        return min(max((clamped / 16.0).rounded() * 16.0, 196), 260)
    }

    private var yAxisWidth: CGFloat { rowLayout.isCompact ? 38 : 44 }

    private var activeReadoutPoint: UsageScatterRenderedPoint? {
        hoverController.activePointID.flatMap { model.point(forID: $0) }
    }

    private func outlierColor(for reason: UsageScatterOutlierReason, isDark: Bool) -> Color {
        reason == .longContextSurcharge ? HimalayaColor.statusRed(isDark) : HimalayaColor.statusAmber(isDark)
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let showFootnote = !model.isEmpty && (
            model.hasRedOutliers || model.hasAmberOutliers || model.isTruncated
                || model.unpricedOrZeroOmittedCount > 0 || !hasConversationMetadata
        )

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                readoutLines(isDark: isDark)
                    .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36, alignment: .leading)
                HimalayaHelpPopoverTrigger(
                    accessibilityLabel: l10n.usageScatterHelpTitle, helpText: l10n.usageScatterHelpTitle,
                    arrowEdge: .bottom, preferDarkPopover: true
                ) {
                    UsageScatterHelpPopoverCard(l10n: l10n, accent: theme.accent)
                }
            }
            .frame(height: 36)

            Spacer().frame(height: 10)

            if model.isEmpty {
                let isUnpricedOnly = hasAnyRequests && model.unpricedOrZeroOmittedCount > 0
                HimalayaEmptyStateView(
                    kind: .initial,
                    title: isUnpricedOnly ? l10n.usageScatterEmptyUnpriced : l10n.usageScatterEmptyNoData,
                    message: isUnpricedOnly ? l10n.usageScatterEmptyUnpricedMessage : nil
                ) { UsageModuleMark(size: 20, isSelected: false) }
                .frame(maxWidth: .infinity).frame(height: plotHeight + 20)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    yAxisColumn(isDark: isDark).frame(width: yAxisWidth, height: plotHeight)
                    VStack(alignment: .leading, spacing: 6) {
                        plotSurface(isDark: isDark)
                            .frame(maxWidth: .infinity).frame(height: plotHeight)
                            .opacity(layerOpacity)
                            .usageObserveWidth { width in
                                if abs(measuredPlotWidth - width) >= 0.5 { measuredPlotWidth = width }
                            }
                        xAxisRow(isDark: isDark).frame(maxWidth: .infinity).frame(height: 14)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(l10n.usageScatterAccessibilitySummary(count: model.plottedCount, outlierCount: model.outlierCount))

                if showFootnote {
                    Spacer().frame(height: 8)
                    footnoteRow(isDark: isDark)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .usageObserveWidth { width in
            let roundedWidth = width.rounded()
            if abs(measuredWidth - roundedWidth) >= 2 { measuredWidth = roundedWidth }
            let next = UsageCompactRowLayoutMachine.next(from: rowLayout, width: Double(width))
            if rowLayout != next { rowLayout = next }
        }
        .onChange(of: effectiveGranularity) { _, _ in
            hoverController.reset()
            guard !reduceMotion else { return }
            layerOpacity = 0.25
            withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) { layerOpacity = 1.0 }
        }
        .onChange(of: dataRevision) { _, _ in
            hoverController.send(.reconcilePoints(validIDs: Set(model.pointsSortedByX.map(\.id))))
        }
        .onKeyPress(.escape) {
            guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(), hoverController.selectedPointID != nil else { return .ignored }
            hoverController.send(.clearSelection)
            return .handled
        }
        .onDisappear { hoverController.reset() }
    }

    @ViewBuilder
    private func readoutLines(isDark: Bool) -> some View {
        if let active = activeReadoutPoint {
            let pt = active.point
            let primaryLine: String = if pt.granularity == .request, let ts = pt.timestamp {
                "\(pt.primaryModelName) · \(UsageViewModel.formatShortClockTime(ts))"
            } else { pt.label }
            let baseMetrics = "\(UsageViewModel.formatCompactTokens(pt.totalTokens)) tok · \(UsageViewModel.formatCostUSD(Decimal(pt.totalCostUSD))) · \(UsageViewModel.formatBlendedRatePerMillion(pt.blendedUSDPerMillionTokens)) · \(l10n.usageScatterCacheShort(UsageViewModel.formatWholePercent(pt.cacheHitRate)))"

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: primaryLine).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).truncationMode(.tail)
                    Text(l10n.usageScatterClickInspectHint).font(.system(size: 10.5))
                        .foregroundStyle(theme.accent).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                }
                HStack(spacing: 4) {
                    Text(verbatim: baseMetrics).font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1).truncationMode(.tail)
                    if let reason = pt.outlierReason {
                        Text(verbatim: "· \(l10n.usageScatterOutlierReason(reason))")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(outlierColor(for: reason, isDark: isDark))
                            .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text(l10n.usageScatterIdlePrompt).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
                Text(verbatim: hasConversationMetadata ? " " : l10n.usageScatterMetadataOfflineLockedHint)
                    .font(.system(size: 10.5)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1).truncationMode(.tail).accessibilityHidden(hasConversationMetadata)
            }
        }
    }

    private func yAxisColumn(isDark: Bool) -> some View {
        let inset = Self.plotInset, width = yAxisWidth, usableH = max(1, plotHeight - inset * 2)
        return ZStack(alignment: .trailing) {
            ForEach(model.yTicks) { @Sendable tick in
                UsageScatterAxisTickLabel(label: tick.label, pos: CGPoint(x: round(width * 0.5), y: round(inset + (1.0 - tick.t) * usableH)), width: width, isDark: isDark)
            }
        }
    }

    private func xAxisRow(isDark: Bool) -> some View {
        let inset = Self.plotInset, w = max(1, measuredPlotWidth), usableW = max(1, w - inset * 2)
        return ZStack(alignment: .leading) {
            if measuredPlotWidth > 0 {
                ForEach(model.xTicks) { @Sendable tick in
                    let clampedX = round(min(max(18, round(inset + tick.t * usableW)), max(18, w - 18)))
                    UsageScatterAxisTickLabel(label: tick.label, pos: CGPoint(x: clampedX, y: 7), width: nil, isDark: isDark)
                }
            }
        }
    }

    private func plotSurface(isDark: Bool) -> some View {
        let inset = Self.plotInset, isoLines = model.isoCostLines
        let cardBG = HimalayaColor.cardSurface(isDark)
        let plotShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)
        let size = CGSize(width: measuredPlotWidth, height: plotHeight)
        let plotW = max(1, size.width - inset * 2), plotH = max(1, size.height - inset * 2)

        return ZStack(alignment: .topLeading) {
            plotShape.fill(HimalayaColor.inputSurface(isDark).opacity(isDark ? 0.55 : 0.65))

            UsageScatterHorizontalGridShape(tickFractions: model.yTicks.map(\.t), inset: inset)
                .stroke(HimalayaColor.borderSubtle(isDark).opacity(0.60), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            UsageScatterIsoCostLinesShape(lines: isoLines, inset: inset)
                .stroke(HimalayaColor.borderSubtle(isDark).opacity(0.90), style: StrokeStyle(lineWidth: 1, dash: [3, 4]))

            if size.width > 0 {
                ForEach(isoLines) { @Sendable line in
                    UsageScatterIsoLabelBadge(line: line, inset: inset, plotW: plotW, plotH: plotH, size: size, isDark: isDark)
                }
            }
            if !model.normalDots.isEmpty {
                UsageScatterDotsShape(dots: model.normalDots, inset: inset).fill(theme.accent.opacity(isDark ? 0.44 : 0.34))
            }
            if !model.amberDots.isEmpty {
                UsageScatterDotsShape(dots: model.amberDots, inset: inset).fill(HimalayaColor.statusAmber(isDark).opacity(0.92))
                UsageScatterDotsShape(dots: model.amberDots, inset: inset).stroke(cardBG, lineWidth: 1)
            }
            if !model.redDots.isEmpty {
                UsageScatterDotsShape(dots: model.redDots, inset: inset).fill(HimalayaColor.statusRed(isDark).opacity(0.92))
                UsageScatterDotsShape(dots: model.redDots, inset: inset).stroke(cardBG, lineWidth: 1)
            }
            if size.width > 0, let target = activeReadoutPoint {
                ZStack {
                    Circle().strokeBorder(cardBG, lineWidth: 1.5).frame(width: round(target.diameter + 3), height: round(target.diameter + 3))
                    Circle().strokeBorder(theme.accent, lineWidth: 2).frame(width: round(target.diameter + 7), height: round(target.diameter + 7))
                }
                .position(x: round(inset + target.nx * plotW), y: round(inset + (1.0 - target.ny) * plotH))
                .allowsHitTesting(false)
            }
        }
        .clipShape(plotShape)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            guard size.width > 0 else { return }
            switch phase {
            case .active(let location):
                let nearest = model.nearestPoint(to: location, in: size, currentHoveredID: hoverController.hoveredPointID)
                hoverController.send(.pointerHovered(nearestID: nearest?.id), graceMs: PopoverHoverPhase.hoverCloseGraceMs)
            case .ended:
                hoverController.send(.pointerExited, graceMs: PopoverHoverPhase.hoverCloseGraceMs)
            }
        }
        .gesture(
            SpatialTapGesture().onEnded { value in
                guard size.width > 0,
                      let hit = model.nearestPoint(to: value.location, in: size, currentHoveredID: hoverController.hoveredPointID) else { return }
                hoverController.send(.pointTapped(pointID: hit.id), graceMs: PopoverHoverPhase.hoverCloseGraceMs) { pointID in
                    if let target = model.point(forID: pointID) {
                        HimalayaHaptics.tap()
                        onInspectPoint(target.point)
                    }
                }
            }
        )
    }

    private func footnoteRow(isDark: Bool) -> some View {
        HStack(spacing: 10) {
            if model.hasRedOutliers || model.hasAmberOutliers {
                HStack(spacing: 10) {
                    if model.hasRedOutliers {
                        HStack(spacing: 4) {
                            Circle().fill(HimalayaColor.statusRed(isDark)).frame(width: 6, height: 6)
                            Text(l10n.usageScatterLegendLongContext).font(.system(size: 10.5)).foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
                        }
                    }
                    if model.hasAmberOutliers {
                        HStack(spacing: 4) {
                            Circle().fill(HimalayaColor.statusAmber(isDark)).frame(width: 6, height: 6)
                            Text(l10n.usageScatterLegendOtherOutlier).font(.system(size: 10.5)).foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
                        }
                    }
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                if model.isTruncated {
                    Text(verbatim: l10n.usageScatterTruncatedFootnote(
                        shown: UsageViewModel.formatExactInteger(Int64(model.plottedCount)),
                        total: UsageViewModel.formatExactInteger(Int64(model.rawTotalCount))
                    ))
                    .font(.system(size: 10.5)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
                }
                if model.unpricedOrZeroOmittedCount > 0 {
                    Text(verbatim: l10n.usageScatterUnpricedOmitted(model.unpricedOrZeroOmittedCount))
                        .font(.system(size: 10.5)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
                }
            }
        }
    }
}

// MARK: - DisplayLink-Safe Nonisolated Shapes & Pure Value Labels

private nonisolated func isValidScatterPlotRect(_ rect: CGRect, inset: CGFloat) -> Bool {
    rect.minX.isFinite && rect.minY.isFinite && rect.width.isFinite && rect.height.isFinite
        && rect.width > 0 && rect.height > 0 && inset.isFinite && inset >= 0
}

internal struct UsageScatterDotsShape: Shape {
    let dots: [UsageScatterDotGeometry]; let inset: CGFloat
    nonisolated init(dots: [UsageScatterDotGeometry], inset: CGFloat) { self.dots = dots; self.inset = inset }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !dots.isEmpty, isValidScatterPlotRect(rect, inset: inset) else { return path }
        let plotW = max(1, rect.width - inset * 2), plotH = max(1, rect.height - inset * 2)
        for dot in dots where dot.nx.isFinite && dot.ny.isFinite && dot.diameter.isFinite && dot.diameter > 0 {
            let cx = round(rect.minX + inset + dot.nx * plotW), cy = round(rect.minY + inset + (1.0 - dot.ny) * plotH)
            let d = max(1, round(dot.diameter)), r = d * 0.5
            guard cx.isFinite, cy.isFinite else { continue }
            path.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: d, height: d))
        }
        return path
    }
}

internal struct UsageScatterHorizontalGridShape: Shape {
    let tickFractions: [CGFloat]; let inset: CGFloat
    nonisolated init(tickFractions: [CGFloat], inset: CGFloat) { self.tickFractions = tickFractions; self.inset = inset }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard isValidScatterPlotRect(rect, inset: inset) else { return path }
        let plotH = max(1, rect.height - inset * 2)
        for t in tickFractions where t.isFinite {
            let y = round(rect.minY + inset + (1.0 - t) * plotH) + 0.5
            guard y.isFinite else { continue }
            path.move(to: CGPoint(x: rect.minX, y: y)); path.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        return path
    }
}

internal struct UsageScatterIsoCostLinesShape: Shape {
    let lines: [UsageScatterIsoCostLine]; let inset: CGFloat
    nonisolated init(lines: [UsageScatterIsoCostLine], inset: CGFloat) { self.lines = lines; self.inset = inset }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !lines.isEmpty, isValidScatterPlotRect(rect, inset: inset) else { return path }
        let plotW = max(1, rect.width - inset * 2), plotH = max(1, rect.height - inset * 2)
        for line in lines where line.nx1.isFinite && line.ny1.isFinite && line.nx2.isFinite && line.ny2.isFinite {
            let p1 = CGPoint(x: round(rect.minX + inset + line.nx1 * plotW), y: round(rect.minY + inset + (1.0 - line.ny1) * plotH))
            let p2 = CGPoint(x: round(rect.minX + inset + line.nx2 * plotW), y: round(rect.minY + inset + (1.0 - line.ny2) * plotH))
            guard p1.x.isFinite, p1.y.isFinite, p2.x.isFinite, p2.y.isFinite else { continue }
            path.move(to: p1); path.addLine(to: p2)
        }
        return path
    }
}

private struct UsageScatterAxisTickLabel: View {
    let label: String; let pos: CGPoint; let width: CGFloat?; let isDark: Bool

    nonisolated init(label: String, pos: CGPoint, width: CGFloat?, isDark: Bool) {
        self.label = label; self.pos = pos; self.width = width; self.isDark = isDark
    }

    var body: some View {
        Text(verbatim: label).font(.system(size: 10)).monospacedDigit()
            .foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
            .frame(width: width, alignment: .trailing)
            .position(pos)
    }
}

private struct UsageScatterIsoLabelBadge: View {
    let line: UsageScatterIsoCostLine; let inset: CGFloat; let plotW: CGFloat; let plotH: CGFloat; let size: CGSize; let isDark: Bool

    nonisolated init(line: UsageScatterIsoCostLine, inset: CGFloat, plotW: CGFloat, plotH: CGFloat, size: CGSize, isDark: Bool) {
        self.line = line; self.inset = inset; self.plotW = plotW; self.plotH = plotH; self.size = size; self.isDark = isDark
    }

    var body: some View {
        let badgeX = line.exitsTop ? min(max(30, inset + line.nx2 * plotW), max(30, size.width - 30)) : max(30, size.width - 28)
        let badgeY = line.exitsTop ? 10 : min(max(12, inset + (1.0 - line.ny2) * plotH), max(12, size.height - 12))

        Text(verbatim: line.label).font(.system(size: 10)).monospacedDigit()
            .foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(HimalayaColor.cardSurface(isDark).opacity(0.92), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .position(x: round(badgeX), y: round(badgeY))
            .allowsHitTesting(false)
    }
}

private struct UsageScatterHelpPopoverCard: View {
    let l10n: L10n; let accent: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Circle().fill(accent).frame(width: 7, height: 7)
                Text(l10n.usageScatterHelpTitle).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color.white)
            }
            Text(l10n.usageScatterHelpDetail).font(.system(size: 11)).foregroundStyle(Color.white.opacity(0.76)).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14).frame(width: 268).background(Color(red: 0.085, green: 0.095, blue: 0.120)).preferredColorScheme(.dark)
    }
}
