import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Shared 4-Bucket Cost Anatomy Palette & Geometry (Zero GeometryReader / Zero Canvas)

internal enum UsageCostAnatomyPalette {
    static func color(for kind: UsageCostAnatomyBucketKind, accent: Color) -> Color {
        switch kind {
        case .outputAndThinking: accent.opacity(1.0)
        case .cacheWrite: accent.opacity(0.60)
        case .freshInput: accent.opacity(0.35)
        case .cacheRead: Color.primary.opacity(0.18)
        }
    }

    static func localizedLabel(for kind: UsageCostAnatomyBucketKind, l10n: L10n) -> String {
        switch kind {
        case .outputAndThinking: l10n.usageSpectrumOutputThinking
        case .cacheWrite: l10n.usageSpectrumCacheWrite
        case .freshInput: l10n.usageSpectrumRegularInput
        case .cacheRead: l10n.usageSpectrumCacheRead
        }
    }
}

/// Pure nonisolated stacked-bar `Shape` rendering a single segment of a 4-bucket cost bar with `1–2pt` gaps.
internal struct UsageCostAnatomySegmentShape: Shape {
    let shares: [Double]; let segmentIndex: Int; let gap: CGFloat; let cornerRadius: CGFloat

    nonisolated init(shares: [Double], segmentIndex: Int, gap: CGFloat = 1.0, cornerRadius: CGFloat = 4.0) {
        self.shares = shares; self.segmentIndex = segmentIndex; self.gap = gap; self.cornerRadius = cornerRadius
    }

    nonisolated static func computeSegmentSpans(shares: [Double], totalWidth: CGFloat, gap: CGFloat) -> [(index: Int, minX: CGFloat, maxX: CGFloat)] {
        guard totalWidth.isFinite, totalWidth > 0, gap.isFinite, gap >= 0 else { return [] }
        let sanitized = shares.map { ($0.isFinite && $0 > 0) ? $0 : 0.0 }
        let active = sanitized.indices.filter { sanitized[$0] > 0 }
        guard !active.isEmpty else { return [] }
        let totalShare = active.reduce(0.0) { $0 + sanitized[$1] }
        let usable = max(0, totalWidth - CGFloat(max(0, active.count - 1)) * gap)
        guard totalShare.isFinite, totalShare > 0, usable > 0 else { return [] }

        let minSeg = min(2.0, usable / CGFloat(active.count))
        var widths = active.map { max(minSeg, CGFloat(sanitized[$0] / totalShare) * usable) }
        let sum = widths.reduce(0, +)
        if sum > 0 && abs(sum - usable) > 0.01 { let s = usable / sum; widths = widths.map { $0 * s } }
        var spans: [(index: Int, minX: CGFloat, maxX: CGFloat)] = []
        spans.reserveCapacity(active.count)
        var xCursor: CGFloat = 0
        for (pos, idx) in active.enumerated() {
            let x = round(xCursor)
            let nextX = (pos == active.count - 1) ? totalWidth : round(xCursor + widths[pos])
            spans.append((index: idx, minX: x, maxX: max(x + 1, nextX)))
            xCursor += widths[pos] + gap
        }
        return spans
    }

    nonisolated static func hitSegmentIndex(atX x: CGFloat, width: CGFloat, shares: [Double], gap: CGFloat = 1.0) -> Int? {
        guard x.isFinite, width.isFinite, width > 0 else { return nil }
        let cx = min(max(x, 0), width)
        return computeSegmentSpans(shares: shares, totalWidth: width, gap: gap)
            .first { cx >= $0.minX - gap && cx <= $0.maxX + gap }?.index
    }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0, gap.isFinite, gap >= 0, cornerRadius.isFinite, cornerRadius >= 0,
              shares.indices.contains(segmentIndex),
              let m = Self.computeSegmentSpans(shares: shares, totalWidth: rect.width, gap: gap).first(where: { $0.index == segmentIndex }) else {
            return path
        }
        let seg = CGRect(x: rect.minX + m.minX, y: rect.minY, width: max(1, m.maxX - m.minX), height: rect.height)
        let r = min(cornerRadius, seg.width * 0.5, seg.height * 0.5)
        path.addRoundedRect(in: seg, cornerSize: CGSize(width: r, height: r))
        return path
    }
}

// MARK: - Reusable 4-Bucket Stacked Cost Bar

internal struct UsageCostAnatomyBarView: View {
    let anatomy: UsageOverviewCostAnatomySnapshot; let height: CGFloat; let isDark: Bool; let gap: CGFloat
    let hoveredBucketID: String?
    let onHoverBucketID: (@MainActor (String?) -> Void)?
    let onHoverExit: (@MainActor () -> Void)?

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var measuredWidth: CGFloat = 0

    init(
        anatomy: UsageOverviewCostAnatomySnapshot, height: CGFloat, isDark: Bool, gap: CGFloat = 1.5,
        hoveredBucketID: String? = nil,
        onHoverBucketID: (@MainActor (String?) -> Void)? = nil,
        onHoverExit: (@MainActor () -> Void)? = nil
    ) {
        self.anatomy = anatomy; self.height = height; self.isDark = isDark; self.gap = gap
        self.hoveredBucketID = hoveredBucketID; self.onHoverBucketID = onHoverBucketID; self.onHoverExit = onHoverExit
    }

    var body: some View {
        let shares = anatomy.segmentShares, innerR = min(2.5, height * 0.5), barGap = gap, accent = theme.accent
        let colors: [Color] = [
            UsageCostAnatomyPalette.color(for: .outputAndThinking, accent: accent),
            UsageCostAnatomyPalette.color(for: .cacheWrite, accent: accent),
            UsageCostAnatomyPalette.color(for: .freshInput, accent: accent),
            UsageCostAnatomyPalette.color(for: .cacheRead, accent: accent)
        ]
        let opacities: [Double] = (0..<4).map { idx in
            guard let hoveredBucketID, anatomy.buckets.indices.contains(idx) else { return 1.0 }
            return anatomy.buckets[idx].id == hoveredBucketID ? 1.0 : 0.24
        }

        ZStack(alignment: .leading) {
            Capsule(style: .continuous).fill(HimalayaColor.segmentedTrack(isDark))
            if anatomy.hasPricedData {
                ForEach(0..<4, id: \.self) { @Sendable idx in
                    UsageCostAnatomySegmentShape(shares: shares, segmentIndex: idx, gap: barGap, cornerRadius: innerR)
                        .fill(colors[idx]).opacity(opacities[idx])
                }
            }
        }
        .frame(maxWidth: .infinity).frame(height: height)
        .clipShape(Capsule(style: .continuous))
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoveredBucketID)
        .usageObserveWidth { if abs(measuredWidth - $0) > 0.5 { measuredWidth = $0 } }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            guard onHoverBucketID != nil || onHoverExit != nil else { return }
            switch phase {
            case .active(let loc):
                guard anatomy.hasPricedData, measuredWidth > 0,
                      let idx = UsageCostAnatomySegmentShape.hitSegmentIndex(atX: loc.x, width: measuredWidth, shares: shares, gap: gap),
                      anatomy.buckets.indices.contains(idx) else { onHoverBucketID?(nil); return }
                onHoverBucketID?(anatomy.buckets[idx].id)
            case .ended: onHoverExit?()
            }
        }
    }
}

// MARK: - Unified 4-Bucket Spectrum (Inline Hero & Detailed Session/Request Card)

internal struct UsageCostSpectrumInlineView: View {
    let anatomy: UsageOverviewCostAnatomySnapshot; let contextNote: String?; let l10n: L10n; let isDark: Bool
    init(anatomy: UsageOverviewCostAnatomySnapshot, contextNote: String? = nil, l10n: L10n, isDark: Bool) {
        self.anatomy = anatomy; self.contextNote = contextNote; self.l10n = l10n; self.isDark = isDark
    }
    var body: some View {
        UsageCostAnatomySurfaceView(anatomy: anatomy, style: .inline(contextNote: contextNote), barHeight: 8, gap: 2.0, l10n: l10n, isDark: isDark)
    }
}

internal struct UsageCostAnatomyBlockView: View {
    let anatomy: UsageOverviewCostAnatomySnapshot; let barHeight: CGFloat; let showInlineTokens: Bool
    let title: String?; let l10n: L10n; let isDark: Bool
    var body: some View {
        UsageCostAnatomySurfaceView(anatomy: anatomy, style: .detailed(title: title, showInlineTokens: showInlineTokens), barHeight: barHeight, gap: 1.5, l10n: l10n, isDark: isDark)
    }
}

private enum UsageCostAnatomySurfaceStyle: Equatable {
    case inline(contextNote: String?)
    case detailed(title: String?, showInlineTokens: Bool)
}

private struct UsageCostAnatomySurfaceView: View {
    let anatomy: UsageOverviewCostAnatomySnapshot; let style: UsageCostAnatomySurfaceStyle
    let barHeight: CGFloat; let gap: CGFloat; let l10n: L10n; let isDark: Bool

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverController = UsageCoyoteHoverController()
    @State private var legendLayout: UsageCostAnatomyLegendLayoutMachine = .unmeasured

    var body: some View {
        let hoveredID = hoverController.hoveredPointID
        let validIDs = Set(anatomy.buckets.map(\.id))
        let isFourCols = legendLayout.isFourColumns
        let onHoverBucket: @MainActor (String?) -> Void = { id in
            hoverController.send(id.map { .pointerHovered(nearestID: $0) } ?? .pointerExited)
        }

        VStack(alignment: .leading, spacing: 0) {
            if case .detailed(let title?, _) = style {
                HStack(spacing: 8) {
                    Text(verbatim: title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(verbatim: anatomy.totalCostText).font(.system(size: 11.5, weight: .medium)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
                }.padding(.bottom, 8)
            }
            UsageCostAnatomyBarView(
                anatomy: anatomy, height: barHeight, isDark: isDark, gap: gap, hoveredBucketID: hoveredID,
                onHoverBucketID: { hoverController.send(.pointerHovered(nearestID: $0)) },
                onHoverExit: { hoverController.send(.pointerExited) }
            )
            switch style {
            case .inline(let contextNote):
                inlineLegend(isFourCols: isFourCols, hoveredID: hoveredID, contextNote: contextNote, onHover: onHoverBucket).padding(.top, 10)
            case .detailed(_, let showTokens):
                UsageResponsiveQuadGrid(items: anatomy.buckets, isFourColumns: isFourCols) { _, bucket in
                    legendChip(bucket, inline: false, showTokens: showTokens, hoveredID: hoveredID, fillWidth: true, onHover: onHoverBucket)
                }.padding(.top, 12)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoveredID)
        .usageObserveWidth { width in
            let next = UsageCostAnatomyLegendLayoutMachine.next(from: legendLayout, width: Double(width))
            if legendLayout != next { legendLayout = next }
        }
        .onChange(of: anatomy) { _, _ in hoverController.send(.reconcilePoints(validIDs: validIDs)) }
        .onDisappear { hoverController.reset() }
    }

    @ViewBuilder
    private func inlineLegend(isFourCols: Bool, hoveredID: String?, contextNote: String?, onHover: @escaping @MainActor (String?) -> Void) -> some View {
        let noteView: Text? = contextNote.map {
            Text(verbatim: $0).font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark))
        }
        if isFourCols {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                UsageResponsiveQuadGrid(items: anatomy.buckets, isFourColumns: true, wideSpacing: 16, alignment: .firstTextBaseline) { _, bucket in
                    legendChip(bucket, inline: true, showTokens: false, hoveredID: hoveredID, fillWidth: false, onHover: onHover)
                }
                Spacer(minLength: 8)
                noteView?.lineLimit(1)
            }.frame(minHeight: 18)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                UsageResponsiveQuadGrid(items: anatomy.buckets, isFourColumns: false, narrowColumnSpacing: 12, narrowRowSpacing: 8) { _, bucket in
                    legendChip(bucket, inline: true, showTokens: false, hoveredID: hoveredID, fillWidth: true, onHover: onHover)
                }
                noteView?.lineLimit(1)
            }
        }
    }

    private func legendChip(
        _ bucket: UsageCostAnatomyBucketSnapshot, inline: Bool, showTokens: Bool,
        hoveredID: String?, fillWidth: Bool, onHover: @escaping @MainActor (String?) -> Void
    ) -> some View {
        let swatch = UsageCostAnatomyPalette.color(for: bucket.kind, accent: theme.accent)
        let hi = hoveredID == bucket.id
        let costColor = bucket.costText == "—" ? HimalayaColor.textTertiary(isDark) : HimalayaColor.textPrimary(isDark)
        let titleText = inline ? UsageCostAnatomyPalette.localizedLabel(for: bucket.kind, l10n: l10n) : bucket.label
        let a11y = inline ? "\(titleText): \(bucket.costText), \(bucket.sharePctText), \(bucket.compactTokensText)"
            : "\(titleText): \(bucket.costText), \(bucket.sharePctText)"

        return VStack(alignment: .leading, spacing: 3) {
            if inline {
                HStack(spacing: 5) {
                    Circle().fill(swatch).frame(width: 6, height: 6)
                    Text(verbatim: titleText).font(.system(size: 11.5, weight: hi ? .semibold : .regular))
                        .foregroundStyle(hi ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark)).lineLimit(1)
                    Text(verbatim: bucket.costText).font(.system(size: 11.5, weight: hi ? .semibold : .medium)).monospacedDigit().foregroundStyle(costColor).lineLimit(1)
                    Text(verbatim: "\(bucket.sharePctText) · \(bucket.compactTokensText)").font(.system(size: 11)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
                }
            } else {
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous).fill(swatch).frame(width: 8, height: 8)
                    Text(verbatim: titleText).font(.caption.weight(hi ? .semibold : .regular))
                        .foregroundStyle(hi ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark)).lineLimit(1).truncationMode(.tail)
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: bucket.costText).font(.callout.weight(.semibold)).monospacedDigit().foregroundStyle(costColor).lineLimit(1)
                    Text(verbatim: bucket.sharePctText).font(.caption).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
                }
                if showTokens {
                    Text(verbatim: "\(bucket.compactTokensText) tok").font(.system(size: 10.5)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
                }
            }
        }
        .frame(maxWidth: fillWidth ? .infinity : nil, alignment: .leading)
        .opacity((hoveredID != nil && !hi) ? 0.42 : 1.0)
        .contentShape(Rectangle())
        .onHover { onHover($0 ? bucket.id : nil) }
        .help(bucket.helpText)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(a11y)
    }
}
