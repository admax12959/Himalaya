import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Shared 4-Bucket Cost Anatomy Palette & Geometry (Zero GeometryReader / Zero Canvas)

internal enum UsageCostAnatomyPalette {
    static func color(for kind: UsageCostAnatomyBucketKind, accent: Color) -> Color {
        switch kind {
        case .outputAndThinking:
            return accent.opacity(1.0)
        case .cacheWrite:
            return accent.opacity(0.60)
        case .freshInput:
            return accent.opacity(0.35)
        case .cacheRead:
            return Color.primary.opacity(0.18)
        }
    }

    static func localizedLabel(for kind: UsageCostAnatomyBucketKind, l10n: L10n) -> String {
        switch kind {
        case .outputAndThinking:
            return l10n.usageSpectrumOutputThinking
        case .cacheWrite:
            return l10n.usageSpectrumCacheWrite
        case .freshInput:
            return l10n.usageSpectrumRegularInput
        case .cacheRead:
            return l10n.usageSpectrumCacheRead
        }
    }
}

/// Pure nonisolated stacked-bar `Shape` rendering a single segment of a 4-bucket cost bar with `1–2pt` gaps.
/// Zero `GeometryReader`, zero `Canvas`, DisplayLink-safe on both `arm64` and `x86_64`.
internal struct UsageCostAnatomySegmentShape: Shape {
    let shares: [Double]
    let segmentIndex: Int
    let gap: CGFloat
    let cornerRadius: CGFloat

    nonisolated init(
        shares: [Double],
        segmentIndex: Int,
        gap: CGFloat = 1.0,
        cornerRadius: CGFloat = 4.0
    ) {
        self.shares = shares
        self.segmentIndex = segmentIndex
        self.gap = gap
        self.cornerRadius = cornerRadius
    }

    nonisolated static func computeSegmentSpans(
        shares: [Double],
        totalWidth: CGFloat,
        gap: CGFloat
    ) -> [(index: Int, minX: CGFloat, maxX: CGFloat)] {
        guard totalWidth.isFinite, totalWidth > 0, gap.isFinite, gap >= 0 else {
            return []
        }

        let sanitized: [Double] = shares.map { value in
            guard value.isFinite, value > 0 else { return 0.0 }
            return value
        }
        let activeIndices = sanitized.indices.filter { sanitized[$0] > 0 }
        guard !activeIndices.isEmpty else { return [] }

        let totalShare = activeIndices.reduce(0.0) { $0 + sanitized[$1] }
        guard totalShare.isFinite, totalShare > 0 else { return [] }

        let totalGap = CGFloat(max(0, activeIndices.count - 1)) * gap
        let usableWidth = max(0, totalWidth - totalGap)
        guard usableWidth > 0 else { return [] }

        let minSegWidth: CGFloat = min(2.0, usableWidth / CGFloat(activeIndices.count))
        var rawWidths: [CGFloat] = activeIndices.map { idx in
            max(minSegWidth, CGFloat(sanitized[idx] / totalShare) * usableWidth)
        }
        let widthSum = rawWidths.reduce(0, +)
        if widthSum > 0 && abs(widthSum - usableWidth) > 0.01 {
            let scale = usableWidth / widthSum
            rawWidths = rawWidths.map { $0 * scale }
        }

        var spans: [(index: Int, minX: CGFloat, maxX: CGFloat)] = []
        spans.reserveCapacity(activeIndices.count)
        var cursorX: CGFloat = 0
        for (pos, idx) in activeIndices.enumerated() {
            let segWidth = rawWidths[pos]
            let x = round(cursorX)
            let nextX = (pos == activeIndices.count - 1) ? totalWidth : round(cursorX + segWidth)
            spans.append((index: idx, minX: x, maxX: max(x + 1, nextX)))
            cursorX += segWidth + gap
        }
        return spans
    }

    nonisolated static func hitSegmentIndex(
        atX x: CGFloat,
        width: CGFloat,
        shares: [Double],
        gap: CGFloat = 1.0
    ) -> Int? {
        guard x.isFinite, width.isFinite, width > 0 else { return nil }
        let clampedX = min(max(x, 0), width)
        let spans = computeSegmentSpans(shares: shares, totalWidth: width, gap: gap)
        for span in spans {
            if clampedX >= span.minX - gap && clampedX <= span.maxX + gap {
                return span.index
            }
        }
        return nil
    }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.minX.isFinite, rect.minY.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0,
              gap.isFinite, gap >= 0,
              cornerRadius.isFinite, cornerRadius >= 0,
              shares.indices.contains(segmentIndex) else {
            return path
        }

        let spans = Self.computeSegmentSpans(shares: shares, totalWidth: rect.width, gap: gap)
        guard let matched = spans.first(where: { $0.index == segmentIndex }) else {
            return path
        }
        let segRect = CGRect(
            x: rect.minX + matched.minX,
            y: rect.minY,
            width: max(1, matched.maxX - matched.minX),
            height: rect.height
        )
        let r = min(cornerRadius, segRect.width * 0.5, segRect.height * 0.5)
        path.addRoundedRect(in: segRect, cornerSize: CGSize(width: r, height: r))
        return path
    }
}

// MARK: - Reusable 4-Bucket Stacked Cost Bar (Backward-Compatible + Interactive Hover Highlight)

/// Reusable 4-bucket stacked cost bar (`8pt` Overview, `12pt` Session/Request Detail, `6pt` Top Step inline).
internal struct UsageCostAnatomyBarView: View {
    let anatomy: UsageOverviewCostAnatomySnapshot
    let height: CGFloat
    let isDark: Bool
    let gap: CGFloat
    let hoveredBucketID: String?
    let onHoverBucketID: (@MainActor (String?) -> Void)?
    let onHoverExit: (@MainActor () -> Void)?

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var measuredWidth: CGFloat = 0

    init(
        anatomy: UsageOverviewCostAnatomySnapshot,
        height: CGFloat,
        isDark: Bool,
        gap: CGFloat = 1.5,
        hoveredBucketID: String? = nil,
        onHoverBucketID: (@MainActor (String?) -> Void)? = nil,
        onHoverExit: (@MainActor () -> Void)? = nil
    ) {
        self.anatomy = anatomy
        self.height = height
        self.isDark = isDark
        self.gap = gap
        self.hoveredBucketID = hoveredBucketID
        self.onHoverBucketID = onHoverBucketID
        self.onHoverExit = onHoverExit
    }

    private func segmentOpacity(at index: Int) -> Double {
        guard let hoveredBucketID, anatomy.buckets.indices.contains(index) else {
            return 1.0
        }
        return anatomy.buckets[index].id == hoveredBucketID ? 1.0 : 0.24
    }

    var body: some View {
        let shares = anatomy.segmentShares
        let radius = height * 0.5
        let innerRadius = min(2.5, radius)

        ZStack(alignment: .leading) {
            Capsule(style: .continuous)
                .fill(HimalayaColor.segmentedTrack(isDark))

            if anatomy.hasPricedData {
                UsageCostAnatomySegmentShape(shares: shares, segmentIndex: 0, gap: gap, cornerRadius: innerRadius)
                    .fill(UsageCostAnatomyPalette.color(for: .outputAndThinking, accent: theme.accent))
                    .opacity(segmentOpacity(at: 0))
                UsageCostAnatomySegmentShape(shares: shares, segmentIndex: 1, gap: gap, cornerRadius: innerRadius)
                    .fill(UsageCostAnatomyPalette.color(for: .cacheWrite, accent: theme.accent))
                    .opacity(segmentOpacity(at: 1))
                UsageCostAnatomySegmentShape(shares: shares, segmentIndex: 2, gap: gap, cornerRadius: innerRadius)
                    .fill(UsageCostAnatomyPalette.color(for: .freshInput, accent: theme.accent))
                    .opacity(segmentOpacity(at: 2))
                UsageCostAnatomySegmentShape(shares: shares, segmentIndex: 3, gap: gap, cornerRadius: innerRadius)
                    .fill(UsageCostAnatomyPalette.color(for: .cacheRead, accent: theme.accent))
                    .opacity(segmentOpacity(at: 3))
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .clipShape(Capsule(style: .continuous))
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoveredBucketID)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            if width > 0, abs(measuredWidth - width) > 0.5 {
                measuredWidth = width
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            guard onHoverBucketID != nil || onHoverExit != nil else { return }
            switch phase {
            case .active(let location):
                guard anatomy.hasPricedData, measuredWidth > 0 else {
                    onHoverBucketID?(nil)
                    return
                }
                if let idx = UsageCostAnatomySegmentShape.hitSegmentIndex(
                    atX: location.x,
                    width: measuredWidth,
                    shares: shares,
                    gap: gap
                ), anatomy.buckets.indices.contains(idx) {
                    onHoverBucketID?(anatomy.buckets[idx].id)
                } else {
                    onHoverBucketID?(nil)
                }
            case .ended:
                onHoverExit?()
            }
        }
    }
}

// MARK: - Atelier Inline 8pt 4-Bucket Spectrum (Hero Embedded, 120ms Coyote-Time Leaf Hover)

/// Borderless Atelier 8pt 4-bucket cost spectrum bar + single-line quiet legend (degrades to 2×2 under 700pt).
/// Hover state is strictly isolated in leaf `@State` (`UsageScatterInteractionMachine` with 120ms Coyote time).
internal struct UsageCostSpectrumInlineView: View {
    let anatomy: UsageOverviewCostAnatomySnapshot
    let contextNote: String?
    let l10n: L10n
    let isDark: Bool

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var interaction: UsageScatterInteractionMachine = UsageScatterInteractionMachine()
    @State private var graceTimerTask: Task<Void, Never>?
    @State private var legendLayout: UsageCostAnatomyLegendLayoutMachine = .unmeasured

    init(
        anatomy: UsageOverviewCostAnatomySnapshot,
        contextNote: String? = nil,
        l10n: L10n,
        isDark: Bool
    ) {
        self.anatomy = anatomy
        self.contextNote = contextNote
        self.l10n = l10n
        self.isDark = isDark
    }

    var body: some View {
        let hoveredID = interaction.hoveredPointID
        let accent = theme.accent
        let validBucketIDs = Set(anatomy.buckets.map(\.id))
        let currentL10n = l10n
        let onHoverBucket: @MainActor (String?) -> Void = { bucketID in
            if let bucketID {
                applyInteractionEvent(.pointerHovered(nearestID: bucketID))
            } else {
                applyInteractionEvent(.pointerExited)
            }
        }

        VStack(alignment: .leading, spacing: 10) {
            UsageCostAnatomyBarView(
                anatomy: anatomy,
                height: 8,
                isDark: isDark,
                gap: 2.0,
                hoveredBucketID: hoveredID,
                onHoverBucketID: { bucketID in
                    applyInteractionEvent(.pointerHovered(nearestID: bucketID))
                },
                onHoverExit: {
                    applyInteractionEvent(.pointerExited)
                }
            )

            if legendLayout.isFourColumns {
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    if anatomy.buckets.indices.contains(0) {
                        UsageSpectrumInlineLegendChip(
                            bucket: anatomy.buckets[0],
                            l10n: currentL10n,
                            accent: accent,
                            isDark: isDark,
                            hoveredBucketID: hoveredID,
                            onHoverBucket: onHoverBucket
                        )
                    }
                    if anatomy.buckets.indices.contains(1) {
                        UsageSpectrumInlineLegendChip(
                            bucket: anatomy.buckets[1],
                            l10n: currentL10n,
                            accent: accent,
                            isDark: isDark,
                            hoveredBucketID: hoveredID,
                            onHoverBucket: onHoverBucket
                        )
                    }
                    if anatomy.buckets.indices.contains(2) {
                        UsageSpectrumInlineLegendChip(
                            bucket: anatomy.buckets[2],
                            l10n: currentL10n,
                            accent: accent,
                            isDark: isDark,
                            hoveredBucketID: hoveredID,
                            onHoverBucket: onHoverBucket
                        )
                    }
                    if anatomy.buckets.indices.contains(3) {
                        UsageSpectrumInlineLegendChip(
                            bucket: anatomy.buckets[3],
                            l10n: currentL10n,
                            accent: accent,
                            isDark: isDark,
                            hoveredBucketID: hoveredID,
                            onHoverBucket: onHoverBucket
                        )
                    }

                    Spacer(minLength: 8)

                    if let contextNote {
                        Text(verbatim: contextNote)
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                    }
                }
                .frame(minHeight: 18)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 12) {
                        if anatomy.buckets.indices.contains(0) {
                            UsageSpectrumInlineLegendChip(
                                bucket: anatomy.buckets[0],
                                l10n: currentL10n,
                                accent: accent,
                                isDark: isDark,
                                hoveredBucketID: hoveredID,
                                fillWidth: true,
                                onHoverBucket: onHoverBucket
                            )
                        }
                        if anatomy.buckets.indices.contains(1) {
                            UsageSpectrumInlineLegendChip(
                                bucket: anatomy.buckets[1],
                                l10n: currentL10n,
                                accent: accent,
                                isDark: isDark,
                                hoveredBucketID: hoveredID,
                                fillWidth: true,
                                onHoverBucket: onHoverBucket
                            )
                        }
                    }

                    HStack(alignment: .top, spacing: 12) {
                        if anatomy.buckets.indices.contains(2) {
                            UsageSpectrumInlineLegendChip(
                                bucket: anatomy.buckets[2],
                                l10n: currentL10n,
                                accent: accent,
                                isDark: isDark,
                                hoveredBucketID: hoveredID,
                                fillWidth: true,
                                onHoverBucket: onHoverBucket
                            )
                        }
                        if anatomy.buckets.indices.contains(3) {
                            UsageSpectrumInlineLegendChip(
                                bucket: anatomy.buckets[3],
                                l10n: currentL10n,
                                accent: accent,
                                isDark: isDark,
                                hoveredBucketID: hoveredID,
                                fillWidth: true,
                                onHoverBucket: onHoverBucket
                            )
                        }
                    }

                    if let contextNote {
                        Text(verbatim: contextNote)
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoveredID)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let next = UsageCostAnatomyLegendLayoutMachine.next(from: legendLayout, width: Double(width))
            if legendLayout != next {
                legendLayout = next
            }
        }
        .onChange(of: anatomy) { _, _ in
            applyInteractionEvent(.reconcilePoints(validIDs: validBucketIDs))
        }
        .onDisappear {
            graceTimerTask?.cancel()
            graceTimerTask = nil
            _ = interaction.transition(.reset)
        }
    }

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
}

private struct UsageSpectrumInlineLegendChip: View {
    let bucket: UsageCostAnatomyBucketSnapshot
    let l10n: L10n
    let accent: Color
    let isDark: Bool
    let hoveredBucketID: String?
    let fillWidth: Bool
    let onHoverBucket: @MainActor (String?) -> Void

    nonisolated init(
        bucket: UsageCostAnatomyBucketSnapshot,
        l10n: L10n,
        accent: Color,
        isDark: Bool,
        hoveredBucketID: String?,
        fillWidth: Bool = false,
        onHoverBucket: @escaping @MainActor (String?) -> Void
    ) {
        self.bucket = bucket
        self.l10n = l10n
        self.accent = accent
        self.isDark = isDark
        self.hoveredBucketID = hoveredBucketID
        self.fillWidth = fillWidth
        self.onHoverBucket = onHoverBucket
    }

    var body: some View {
        let displayLabel = UsageCostAnatomyPalette.localizedLabel(for: bucket.kind, l10n: l10n)
        let isHighlighted = hoveredBucketID == bucket.id
        let isDimmed = hoveredBucketID != nil && !isHighlighted
        let swatchColor = UsageCostAnatomyPalette.color(for: bucket.kind, accent: accent)

        HStack(spacing: 5) {
            Circle()
                .fill(swatchColor)
                .frame(width: 6, height: 6)

            Text(verbatim: displayLabel)
                .font(.system(size: 11.5, weight: isHighlighted ? .semibold : .regular))
                .foregroundStyle(isHighlighted ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                .lineLimit(1)

            Text(verbatim: bucket.costText)
                .font(.system(size: 11.5, weight: isHighlighted ? .semibold : .medium))
                .monospacedDigit()
                .foregroundStyle(
                    bucket.costText == "—"
                        ? HimalayaColor.textTertiary(isDark)
                        : HimalayaColor.textPrimary(isDark)
                )
                .lineLimit(1)

            Text(verbatim: "\(bucket.sharePctText) · \(bucket.compactTokensText)")
                .font(.system(size: 11, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
        }
        .frame(maxWidth: fillWidth ? .infinity : nil, alignment: .leading)
        .opacity(isDimmed ? 0.42 : 1.0)
        .contentShape(Rectangle())
        .onHover { hovering in
            onHoverBucket(hovering ? bucket.id : nil)
        }
        .help(bucket.helpText)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(displayLabel): \(bucket.costText), \(bucket.sharePctText), \(bucket.compactTokensText)")
    }
}

// MARK: - Backward-Compatible Detailed Cost Anatomy Block (Session Detail / Request Detail)

/// Reusable 4-bucket Cost Anatomy block with stacked bar + responsive 4-column (`>=700pt`) / `2×2` (`<700pt`) legend
/// enhanced with 120ms Coyote-time hover highlighting via `UsageScatterInteractionMachine`.
internal struct UsageCostAnatomyBlockView: View {
    let anatomy: UsageOverviewCostAnatomySnapshot
    let barHeight: CGFloat
    let showInlineTokens: Bool
    let title: String?
    let l10n: L10n
    let isDark: Bool

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var legendLayout: UsageCostAnatomyLegendLayoutMachine = .unmeasured
    @State private var interaction: UsageScatterInteractionMachine = UsageScatterInteractionMachine()
    @State private var graceTimerTask: Task<Void, Never>?

    var body: some View {
        let accent = theme.accent
        let hoveredID = interaction.hoveredPointID
        let validBucketIDs = Set(anatomy.buckets.map(\.id))
        let onHoverBucket: @MainActor (String?) -> Void = { bucketID in
            if let bucketID {
                applyInteractionEvent(.pointerHovered(nearestID: bucketID))
            } else {
                applyInteractionEvent(.pointerExited)
            }
        }

        VStack(alignment: .leading, spacing: 0) {
            if let title {
                HStack(spacing: 8) {
                    Text(verbatim: title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    Text(verbatim: anatomy.totalCostText)
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                }
                .padding(.bottom, 8)
            }

            UsageCostAnatomyBarView(
                anatomy: anatomy,
                height: barHeight,
                isDark: isDark,
                gap: 1.5,
                hoveredBucketID: hoveredID,
                onHoverBucketID: { bucketID in
                    applyInteractionEvent(.pointerHovered(nearestID: bucketID))
                },
                onHoverExit: {
                    applyInteractionEvent(.pointerExited)
                }
            )

            Spacer().frame(height: 12)

            if legendLayout.isFourColumns {
                HStack(alignment: .top, spacing: 12) {
                    if anatomy.buckets.indices.contains(0) {
                        UsageCostAnatomyLegendItemView(
                            bucket: anatomy.buckets[0],
                            showInlineTokens: showInlineTokens,
                            accent: accent,
                            isDark: isDark,
                            hoveredBucketID: hoveredID,
                            onHoverBucket: onHoverBucket
                        )
                    }
                    if anatomy.buckets.indices.contains(1) {
                        UsageCostAnatomyLegendItemView(
                            bucket: anatomy.buckets[1],
                            showInlineTokens: showInlineTokens,
                            accent: accent,
                            isDark: isDark,
                            hoveredBucketID: hoveredID,
                            onHoverBucket: onHoverBucket
                        )
                    }
                    if anatomy.buckets.indices.contains(2) {
                        UsageCostAnatomyLegendItemView(
                            bucket: anatomy.buckets[2],
                            showInlineTokens: showInlineTokens,
                            accent: accent,
                            isDark: isDark,
                            hoveredBucketID: hoveredID,
                            onHoverBucket: onHoverBucket
                        )
                    }
                    if anatomy.buckets.indices.contains(3) {
                        UsageCostAnatomyLegendItemView(
                            bucket: anatomy.buckets[3],
                            showInlineTokens: showInlineTokens,
                            accent: accent,
                            isDark: isDark,
                            hoveredBucketID: hoveredID,
                            onHoverBucket: onHoverBucket
                        )
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 12) {
                        if anatomy.buckets.indices.contains(0) {
                            UsageCostAnatomyLegendItemView(
                                bucket: anatomy.buckets[0],
                                showInlineTokens: showInlineTokens,
                                accent: accent,
                                isDark: isDark,
                                hoveredBucketID: hoveredID,
                                onHoverBucket: onHoverBucket
                            )
                        }
                        if anatomy.buckets.indices.contains(1) {
                            UsageCostAnatomyLegendItemView(
                                bucket: anatomy.buckets[1],
                                showInlineTokens: showInlineTokens,
                                accent: accent,
                                isDark: isDark,
                                hoveredBucketID: hoveredID,
                                onHoverBucket: onHoverBucket
                            )
                        }
                    }
                    HStack(alignment: .top, spacing: 12) {
                        if anatomy.buckets.indices.contains(2) {
                            UsageCostAnatomyLegendItemView(
                                bucket: anatomy.buckets[2],
                                showInlineTokens: showInlineTokens,
                                accent: accent,
                                isDark: isDark,
                                hoveredBucketID: hoveredID,
                                onHoverBucket: onHoverBucket
                            )
                        }
                        if anatomy.buckets.indices.contains(3) {
                            UsageCostAnatomyLegendItemView(
                                bucket: anatomy.buckets[3],
                                showInlineTokens: showInlineTokens,
                                accent: accent,
                                isDark: isDark,
                                hoveredBucketID: hoveredID,
                                onHoverBucket: onHoverBucket
                            )
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoveredID)
        .background(
            Color.clear
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    guard width > 0 else { return }
                    let next = UsageCostAnatomyLegendLayoutMachine.next(from: legendLayout, width: Double(width))
                    if legendLayout != next {
                        legendLayout = next
                    }
                }
        )
        .onChange(of: anatomy) { _, _ in
            applyInteractionEvent(.reconcilePoints(validIDs: validBucketIDs))
        }
        .onDisappear {
            graceTimerTask?.cancel()
            graceTimerTask = nil
            _ = interaction.transition(.reset)
        }
    }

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
}

private struct UsageCostAnatomyLegendItemView: View {
    let bucket: UsageCostAnatomyBucketSnapshot
    let showInlineTokens: Bool
    let accent: Color
    let isDark: Bool
    let hoveredBucketID: String?
    let onHoverBucket: @MainActor (String?) -> Void

    nonisolated init(
        bucket: UsageCostAnatomyBucketSnapshot,
        showInlineTokens: Bool,
        accent: Color,
        isDark: Bool,
        hoveredBucketID: String? = nil,
        onHoverBucket: @escaping @MainActor (String?) -> Void = { _ in }
    ) {
        self.bucket = bucket
        self.showInlineTokens = showInlineTokens
        self.accent = accent
        self.isDark = isDark
        self.hoveredBucketID = hoveredBucketID
        self.onHoverBucket = onHoverBucket
    }

    var body: some View {
        let swatchColor = UsageCostAnatomyPalette.color(for: bucket.kind, accent: accent)
        let isHighlighted = hoveredBucketID == bucket.id
        let isDimmed = hoveredBucketID != nil && !isHighlighted

        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(swatchColor)
                    .frame(width: 8, height: 8)

                Text(verbatim: bucket.label)
                    .font(.caption.weight(isHighlighted ? .semibold : .regular))
                    .foregroundStyle(isHighlighted ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: bucket.costText)
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(
                        bucket.costText == "—"
                            ? HimalayaColor.textTertiary(isDark)
                            : HimalayaColor.textPrimary(isDark)
                    )
                    .lineLimit(1)

                Text(verbatim: bucket.sharePctText)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
            }

            if showInlineTokens {
                Text(verbatim: "\(bucket.compactTokensText) tok")
                    .font(.system(size: 10.5, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(isDimmed ? 0.42 : 1.0)
        .contentShape(Rectangle())
        .onHover { hovering in
            onHoverBucket(hovering ? bucket.id : nil)
        }
        .help(bucket.helpText)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(bucket.label): \(bucket.costText), \(bucket.sharePctText)")
    }
}
