import Foundation
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Shared 4-Bucket Cost Anatomy Stacked Bar & Responsive Legend (Zero GeometryReader / Zero Canvas)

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
}

/// Pure nonisolated stacked-bar `Shape` rendering a single segment of a 4-bucket cost bar with `1pt` gaps.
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

        let sanitized: [Double] = shares.map { value in
            guard value.isFinite, value > 0 else { return 0.0 }
            return value
        }
        guard sanitized[segmentIndex] > 0 else { return path }

        let activeIndices = sanitized.indices.filter { sanitized[$0] > 0 }
        guard !activeIndices.isEmpty else { return path }
        let totalShare = activeIndices.reduce(0.0) { $0 + sanitized[$1] }
        guard totalShare.isFinite, totalShare > 0 else { return path }

        let totalGap = CGFloat(max(0, activeIndices.count - 1)) * gap
        let usableWidth = max(0, rect.width - totalGap)
        guard usableWidth > 0 else { return path }

        // Allocate proportional widths with a 2pt minimum for visible tiny slices, then normalize to usableWidth.
        let minSegWidth: CGFloat = min(2.0, usableWidth / CGFloat(activeIndices.count))
        var rawWidths: [CGFloat] = activeIndices.map { idx in
            max(minSegWidth, CGFloat(sanitized[idx] / totalShare) * usableWidth)
        }
        let widthSum = rawWidths.reduce(0, +)
        if widthSum > 0 && abs(widthSum - usableWidth) > 0.01 {
            let scale = usableWidth / widthSum
            rawWidths = rawWidths.map { $0 * scale }
        }

        var cursorX = rect.minX
        for (pos, idx) in activeIndices.enumerated() {
            let segWidth = rawWidths[pos]
            if idx == segmentIndex {
                let x = round(cursorX)
                let nextX = (pos == activeIndices.count - 1) ? rect.maxX : round(cursorX + segWidth)
                let w = max(1, nextX - x)
                let segRect = CGRect(x: x, y: rect.minY, width: w, height: rect.height)
                let r = min(cornerRadius, segRect.width * 0.5, segRect.height * 0.5)
                path.addRoundedRect(in: segRect, cornerSize: CGSize(width: r, height: r))
                break
            }
            cursorX += segWidth + gap
        }
        return path
    }
}

/// Reusable 4-bucket stacked cost bar (`8pt` Overview, `12pt` Session/Request Detail, `6pt` Top Step inline).
internal struct UsageCostAnatomyBarView: View {
    let anatomy: UsageOverviewCostAnatomySnapshot
    let height: CGFloat
    let isDark: Bool

    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let shares = anatomy.segmentShares
        let radius = height * 0.5
        let innerRadius = min(2.5, radius)

        ZStack(alignment: .leading) {
            Capsule(style: .continuous)
                .fill(HimalayaColor.segmentedTrack(isDark))

            if anatomy.hasPricedData {
                UsageCostAnatomySegmentShape(shares: shares, segmentIndex: 0, gap: 1.0, cornerRadius: innerRadius)
                    .fill(UsageCostAnatomyPalette.color(for: .outputAndThinking, accent: theme.accent))
                UsageCostAnatomySegmentShape(shares: shares, segmentIndex: 1, gap: 1.0, cornerRadius: innerRadius)
                    .fill(UsageCostAnatomyPalette.color(for: .cacheWrite, accent: theme.accent))
                UsageCostAnatomySegmentShape(shares: shares, segmentIndex: 2, gap: 1.0, cornerRadius: innerRadius)
                    .fill(UsageCostAnatomyPalette.color(for: .freshInput, accent: theme.accent))
                UsageCostAnatomySegmentShape(shares: shares, segmentIndex: 3, gap: 1.0, cornerRadius: innerRadius)
                    .fill(UsageCostAnatomyPalette.color(for: .cacheRead, accent: theme.accent))
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .clipShape(Capsule(style: .continuous))
    }
}

/// Reusable 4-bucket Cost Anatomy block with stacked bar + responsive 4-column (`>=700pt`) / `2×2` (`<700pt`) legend.
internal struct UsageCostAnatomyBlockView: View {
    let anatomy: UsageOverviewCostAnatomySnapshot
    let barHeight: CGFloat
    let showInlineTokens: Bool
    let title: String?
    let l10n: L10n
    let isDark: Bool

    @Environment(\.himalayaTheme) private var theme
    @State private var legendLayout: UsageCostAnatomyLegendLayoutMachine = .unmeasured

    var body: some View {
        let accent = theme.accent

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
                isDark: isDark
            )

            Spacer().frame(height: 12)

            if legendLayout.isFourColumns {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(anatomy.buckets) { @Sendable bucket in
                        UsageCostAnatomyLegendItemView(
                            bucket: bucket,
                            showInlineTokens: showInlineTokens,
                            accent: accent,
                            isDark: isDark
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
                                isDark: isDark
                            )
                        }
                        if anatomy.buckets.indices.contains(1) {
                            UsageCostAnatomyLegendItemView(
                                bucket: anatomy.buckets[1],
                                showInlineTokens: showInlineTokens,
                                accent: accent,
                                isDark: isDark
                            )
                        }
                    }
                    HStack(alignment: .top, spacing: 12) {
                        if anatomy.buckets.indices.contains(2) {
                            UsageCostAnatomyLegendItemView(
                                bucket: anatomy.buckets[2],
                                showInlineTokens: showInlineTokens,
                                accent: accent,
                                isDark: isDark
                            )
                        }
                        if anatomy.buckets.indices.contains(3) {
                            UsageCostAnatomyLegendItemView(
                                bucket: anatomy.buckets[3],
                                showInlineTokens: showInlineTokens,
                                accent: accent,
                                isDark: isDark
                            )
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
    }
}

private struct UsageCostAnatomyLegendItemView: View {
    let bucket: UsageCostAnatomyBucketSnapshot
    let showInlineTokens: Bool
    let accent: Color
    let isDark: Bool

    nonisolated init(
        bucket: UsageCostAnatomyBucketSnapshot,
        showInlineTokens: Bool,
        accent: Color,
        isDark: Bool
    ) {
        self.bucket = bucket
        self.showInlineTokens = showInlineTokens
        self.accent = accent
        self.isDark = isDark
    }

    var body: some View {
        let swatchColor = UsageCostAnatomyPalette.color(for: bucket.kind, accent: accent)

        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(swatchColor)
                    .frame(width: 8, height: 8)

                Text(verbatim: bucket.label)
                    .font(.caption)
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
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
        .help(bucket.helpText)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(bucket.label): \(bucket.costText), \(bucket.sharePctText)")
    }
}
