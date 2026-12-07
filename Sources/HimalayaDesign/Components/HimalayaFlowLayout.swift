public import SwiftUI

// MARK: - Shared Cached Flow Layout (Deterministic, Finite/Overflow-Guarded)

public struct HimalayaFlowLayoutCache: Sendable {
    internal var measuredSizes: [CGSize] = []
}

public struct HimalayaFlowLayout: Layout, Sendable {
    public let horizontalSpacing: CGFloat
    public let verticalSpacing: CGFloat

    public nonisolated init(horizontalSpacing: CGFloat = 8, verticalSpacing: CGFloat = 8) {
        self.horizontalSpacing = max(0, horizontalSpacing.isFinite ? horizontalSpacing : 8)
        self.verticalSpacing = max(0, verticalSpacing.isFinite ? verticalSpacing : 8)
    }

    public nonisolated func makeCache(subviews: Subviews) -> HimalayaFlowLayoutCache {
        HimalayaFlowLayoutCache(
            measuredSizes: subviews.map { Self.sanitizeRawSize($0.sizeThatFits(.unspecified)) }
        )
    }

    public nonisolated func updateCache(_ cache: inout HimalayaFlowLayoutCache, subviews: Subviews) {
        cache.measuredSizes = subviews.map { Self.sanitizeRawSize($0.sizeThatFits(.unspecified)) }
    }

    nonisolated private static func sanitizeWidth(_ width: CGFloat?) -> CGFloat? {
        guard let width, width.isFinite, width > 0 else { return nil }
        return width
    }

    nonisolated private static func sanitizeRawSize(_ raw: CGSize) -> CGSize {
        CGSize(
            width: raw.width.isFinite ? max(0, raw.width) : 0,
            height: raw.height.isFinite ? max(0, raw.height) : 0
        )
    }

    nonisolated private static func clampedSize(_ raw: CGSize, maxWidth: CGFloat?) -> CGSize {
        if let maxWidth {
            return CGSize(width: min(raw.width, maxWidth), height: raw.height)
        }
        return raw
    }

    public nonisolated func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout HimalayaFlowLayoutCache
    ) -> CGSize {
        guard !subviews.isEmpty else {
            return CGSize(width: Self.sanitizeWidth(proposal.width) ?? 0, height: 0)
        }

        if cache.measuredSizes.count != subviews.count {
            updateCache(&cache, subviews: subviews)
        }

        let boundedWidth = Self.sanitizeWidth(proposal.width)
        let wrapLimit = boundedWidth ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for rawSize in cache.measuredSizes {
            let size = Self.clampedSize(rawSize, maxWidth: boundedWidth)
            if currentX > 0 && currentX + size.width > wrapLimit {
                currentY += rowHeight + verticalSpacing
                currentX = 0
                rowHeight = 0
            }
            rowHeight = max(rowHeight, size.height)
            currentX += size.width + horizontalSpacing
            maxRowWidth = max(maxRowWidth, currentX - horizontalSpacing)
        }

        let totalHeight = currentY + rowHeight
        return CGSize(
            width: boundedWidth ?? maxRowWidth,
            height: totalHeight.isFinite ? max(0, totalHeight) : 0
        )
    }

    public nonisolated func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout HimalayaFlowLayoutCache
    ) {
        guard !subviews.isEmpty,
              bounds.minX.isFinite,
              bounds.minY.isFinite
        else { return }

        if cache.measuredSizes.count != subviews.count {
            updateCache(&cache, subviews: subviews)
        }

        let boundedWidth = Self.sanitizeWidth(bounds.width)
        let maxX = boundedWidth.map { bounds.minX + $0 } ?? .infinity
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for (index, subview) in subviews.enumerated() {
            let size = Self.clampedSize(cache.measuredSizes[index], maxWidth: boundedWidth)
            if currentX > bounds.minX && currentX + size.width > maxX {
                currentY += rowHeight + verticalSpacing
                currentX = bounds.minX
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: size.width, height: size.height)
            )
            rowHeight = max(rowHeight, size.height)
            currentX += size.width + horizontalSpacing
        }
    }
}
