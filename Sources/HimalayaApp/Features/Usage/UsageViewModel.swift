import AppKit
import Darwin
import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import os
import UniformTypeIdentifiers

// MARK: - Explicit ViewModel Lifecycle & Feedback State Enums (Zero Loose Booleans)

/// Coalesced user/lifecycle intent queued while single-flight disk hydration is in progress.
public enum PendingActivationIntent: Sendable, Equatable, Hashable {
    case automatic, manualRescan, manualRefreshPrices
    case manualRescanAndAutoPricing, autoScanAndManualRefreshPrices, manualRescanAndManualRefreshPrices

    private enum ScanAxis: Equatable { case none, automatic, manual }
    private enum PricingAxis: Equatable { case none, automatic, manualForce }

    private var axes: (scan: ScanAxis, pricing: PricingAxis) {
        switch self {
        case .automatic: (.automatic, .automatic)
        case .manualRescan: (.manual, .none)
        case .manualRefreshPrices: (.none, .manualForce)
        case .manualRescanAndAutoPricing: (.manual, .automatic)
        case .autoScanAndManualRefreshPrices: (.automatic, .manualForce)
        case .manualRescanAndManualRefreshPrices: (.manual, .manualForce)
        }
    }

    public func coalesced(with incoming: PendingActivationIntent) -> PendingActivationIntent {
        let a = axes, b = incoming.axes
        let scan: ScanAxis = (a.scan == .manual || b.scan == .manual) ? .manual : ((a.scan == .automatic || b.scan == .automatic) ? .automatic : .none)
        let pricing: PricingAxis = (a.pricing == .manualForce || b.pricing == .manualForce) ? .manualForce : ((a.pricing == .automatic || b.pricing == .automatic) ? .automatic : .none)
        switch (scan, pricing) {
        case (.automatic, .automatic): return .automatic
        case (.manual, .none): return .manualRescan
        case (.none, .manualForce): return .manualRefreshPrices
        case (.manual, .automatic): return .manualRescanAndAutoPricing
        case (.automatic, .manualForce): return .autoScanAndManualRefreshPrices
        case (.manual, .manualForce): return .manualRescanAndManualRefreshPrices
        default: return .automatic
        }
    }
}

public enum UsageActivationState: Sendable, Equatable {
    case dormant
    case hydrating(pendingIntent: PendingActivationIntent)
    case active
}

public enum UsageScopeFilterChipKind: Sendable, Equatable, Hashable {
    case focusedBucket(id: String)
    case heatmapDrill(UsageHeatmapDrillFilter)
    case workspace(id: String)
    case attribution(UsageRequestAttributionFilter)
    case diagnostic(UsageRequestDiagnosticFilter)
}

public struct UsageScopeFilterChipSnapshot: Identifiable, Sendable, Equatable, Hashable {
    public let id, label: String
    public let kind: UsageScopeFilterChipKind
}

public struct UsageHistoricalRhythmCellReadout: Sendable, Equatable {
    public let id, primaryTitle, detailLine, copySummary: String
    public let col, row: Int
    public let isActive, isInSelectedWindow, isUnpricedOnly: Bool
    public let drillFilter: UsageHeatmapDrillFilter
}

/// Pre-bucketed immutable full-history Activity Rhythm snapshot (7×12 weekday×2h matrix + 12-week calendar)
/// with metric switching (`.cost` vs `.tokens`), amber unpriced coordinates, precomputed unpriced metadata, and O(1) drill lookup.
public struct UsageHistoricalRhythmViewSnapshot: Sendable, Equatable {
    public static let pairMatrixColumnCount: Int = 12
    public static let calendarWeekCount: Int = 12
    public static let weekdayRowCount: Int = 7

    public let metric: UsageHeatmapMetric
    public let matrixEmpty, matrixOutsideWindowEmpty, matrixBucket1, matrixBucket2, matrixBucket3, matrixBucket4, matrixUnpricedAmber, matrixPartialAmberCoords: [UsageHeatmapGridCoord]
    public let matrixReadoutsByID: [String: UsageHistoricalRhythmCellReadout]
    public let matrixReadoutGrid: [UsageHistoricalRhythmCellReadout?]
    public let matrixSummaryText: String?
    public let matrixUnpricedCountByID: [String: Int]

    public let calendarEmpty, calendarOutsideWindowEmpty, calendarBucket1, calendarBucket2, calendarBucket3, calendarBucket4, calendarUnpricedAmber, calendarPartialAmberCoords: [UsageHeatmapGridCoord]
    public let calendarReadoutsByID: [String: UsageHistoricalRhythmCellReadout]
    public let calendarReadoutGrid: [UsageHistoricalRhythmCellReadout?]
    public let calendarActiveDays: Int
    public let calendarSummaryText, calendarStartLabel, calendarMidLabel, calendarEndLabel: String
    public let calendarUnpricedCountByID: [String: Int]

    public let burnRateState: UsageBurnRateState
    public let burnRateDetail: UsageBurnRateDetail
    public let hasPricedData, hasAnyTimestampedData: Bool

    public nonisolated func readout(for mode: UsageActivityViewMode, id: String) -> UsageHistoricalRhythmCellReadout? {
        mode == .weekdayHour ? matrixReadoutsByID[id] : calendarReadoutsByID[id]
    }

    public nonisolated func cell(for mode: UsageActivityViewMode, col: Int, row: Int) -> UsageHistoricalRhythmCellReadout? {
        switch mode {
        case .weekdayHour:
            guard row >= 0, row < Self.weekdayRowCount, col >= 0, col < Self.pairMatrixColumnCount else { return nil }
            let idx = row * Self.pairMatrixColumnCount + col
            return idx < matrixReadoutGrid.count ? matrixReadoutGrid[idx] : nil
        case .calendar24Weeks:
            guard col >= 0, col < Self.calendarWeekCount, row >= 0, row < Self.weekdayRowCount else { return nil }
            let idx = col * Self.weekdayRowCount + row
            return idx < calendarReadoutGrid.count ? calendarReadoutGrid[idx] : nil
        }
    }

    public nonisolated func partialAmberCoords(for mode: UsageActivityViewMode) -> [UsageHeatmapGridCoord] {
        guard metric == .cost else { return [] }
        return mode == .weekdayHour ? matrixPartialAmberCoords : calendarPartialAmberCoords
    }

    public nonisolated func unpricedCountByID(for mode: UsageActivityViewMode) -> [String: Int] {
        mode == .weekdayHour ? matrixUnpricedCountByID : calendarUnpricedCountByID
    }
}

public enum UsageCacheTone: Sendable, Equatable {
    case warm, partial, cold, unavailable
    public static func classify(_ hitRate: Double?) -> UsageCacheTone {
        guard let hitRate, hitRate.isFinite else { return .unavailable }
        if hitRate >= 0.70 { return .warm }
        return hitRate >= 0.10 ? .partial : .cold
    }
}

public enum UsagePermissionMonitorState: Sendable, Equatable { case inactive, monitoring }
public enum UsageAutoRefreshState: Sendable, Equatable { case stopped; case running(intervalSeconds: Int, generation: UInt64) }
public enum UsageRequestQueryState: Sendable, Equatable {
    case synchronized
    case deferred(resetScroll: Bool)
    case filtering(generation: UInt64, resetScroll: Bool)
    public var isFiltering: Bool { if case .filtering = self { return true }; return false }
}

public struct UsageTrendPointSnapshot: Identifiable, Sendable, Equatable {
    public let id, axisLabel, tooltipLabel, formattedValue, secondaryDetail: String
    public let value: Double
    public let hasData, isAlert: Bool
    public let requestCount, pricedRequestCount, unpricedRequestCount, longContextRequestCount: Int
    public nonisolated var hasUnpricedTurns: Bool { unpricedRequestCount > 0 }
    public nonisolated var isCompletelyUnpriced: Bool { requestCount > 0 && pricedRequestCount == 0 }
}

public struct UsageTrendSeriesSnapshot: Sendable, Equatable {
    public let points: [UsageTrendPointSnapshot]
    public let yMin, yMax: Double
    public let yTickLabels: [String]
    public let isHourly, hasAnyData, hasAlertBuckets, hasUnpricedBuckets: Bool
    public let metric: UsageOverviewMetric
}

public struct UsageRequestModelFilterOption: Identifiable, Sendable, Equatable, Hashable {
    public var id: String { canonicalFamilyID }
    public let canonicalFamilyID, displayName: String
    public let requestCount: Int
}

private enum UsageTriggerOrigin: Sendable, Equatable { case none, automatic, manual }

// MARK: - Pre-Formatted Pure-Value Row Snapshots (DisplayLink-Safe & Memoized)

public struct UsageModelRowSnapshot: Identifiable, Sendable, Equatable {
    public let id, displayName, requestsSubtitle, estimatedSpeedText, cacheHitText, costText: String
    public let isUnpriced, showTopDivider: Bool
}

/// Compact scalar projection for the 4-metric hero strip & FinOps ledger so SwiftUI never diffs or retains `requests`.
public struct UsageHeroMetricSnapshot: Sendable, Equatable {
    public let totalCostUSD: Decimal
    public let totalRequests, pricedRequests, unpricedRequests, sessionCount: Int
    public let totalTokens, totalInputTokens, totalOutputTokens, totalCacheReadTokens, totalCacheWriteTokens: Int64
    public let overallCacheHitRate, weightedDecodeTokensPerSecond, weightedEstimatedTokensPerSecond, medianTTFTMs: Double?
    public let finOps: UsageFinOpsSummary
    public let pricingCoverage: UsagePricingCoverageState
    public let metadataAvailability: UsageMetadataAvailability

    public var hasUnpricedTurns: Bool { unpricedRequests > 0 }
    public var hasPricedData: Bool { pricingCoverage.hasPricedData }
    public var hasConversationMetadata: Bool { if case .available = metadataAvailability { return true }; return false }

    public nonisolated init(from snapshot: UsageAggregateSnapshot) {
        self.totalCostUSD = snapshot.totalCostUSD; self.totalRequests = snapshot.totalRequests
        self.pricedRequests = snapshot.pricedRequests; self.unpricedRequests = snapshot.unpricedRequests
        self.totalTokens = snapshot.totalTokens; self.totalInputTokens = snapshot.totalInputTokens
        self.totalOutputTokens = snapshot.totalOutputTokens; self.totalCacheReadTokens = snapshot.totalCacheReadTokens
        self.totalCacheWriteTokens = snapshot.totalCacheWriteTokens; self.overallCacheHitRate = snapshot.overallCacheHitRate
        self.weightedDecodeTokensPerSecond = snapshot.weightedDecodeTokensPerSecond
        self.weightedEstimatedTokensPerSecond = snapshot.weightedEstimatedTokensPerSecond
        self.medianTTFTMs = snapshot.medianTTFTMs; self.finOps = snapshot.finOps
        self.sessionCount = snapshot.sessionTrees.count; self.pricingCoverage = snapshot.pricingCoverage
        self.metadataAvailability = snapshot.metadataAvailability
    }

    internal nonisolated init(
        totalCostUSD: Decimal, totalRequests: Int, pricedRequests: Int, unpricedRequests: Int,
        totalTokens: Int64, totalInputTokens: Int64, totalOutputTokens: Int64,
        totalCacheReadTokens: Int64, totalCacheWriteTokens: Int64, overallCacheHitRate: Double?,
        pricingCoverage: UsagePricingCoverageState, base: UsageHeroMetricSnapshot
    ) {
        self.totalCostUSD = totalCostUSD; self.totalRequests = totalRequests
        self.pricedRequests = pricedRequests; self.unpricedRequests = unpricedRequests
        self.totalTokens = totalTokens; self.totalInputTokens = totalInputTokens
        self.totalOutputTokens = totalOutputTokens; self.totalCacheReadTokens = totalCacheReadTokens
        self.totalCacheWriteTokens = totalCacheWriteTokens; self.overallCacheHitRate = overallCacheHitRate
        self.weightedDecodeTokensPerSecond = base.weightedDecodeTokensPerSecond
        self.weightedEstimatedTokensPerSecond = base.weightedEstimatedTokensPerSecond
        self.medianTTFTMs = base.medianTTFTMs; self.finOps = base.finOps
        self.sessionCount = base.sessionCount; self.pricingCoverage = pricingCoverage
        self.metadataAvailability = base.metadataAvailability
    }
}

public enum UsageSignedValueTone: Sendable, Equatable, Hashable { case positive, negative, neutral, unavailable }

public struct UsageWorkspaceRowSnapshot: Identifiable, Sendable, Equatable {
    public var id: String { workspaceID }
    public let workspaceID, displayTitle, sessionCountText, requestCountText, costText, sharePctText, savingsText: String
    public let canonicalPath: String?
    public let isUnassigned, showTopDivider: Bool
    public let longContextRequestCount: Int
    public let clampedShare: Double
    public let savingsTone: UsageSignedValueTone
}

public struct UsageSubagentRowSnapshot: Identifiable, Sendable, Equatable {
    public let id, agentName, requestCountText, totalTokensText, costText: String
    public let clampedIndentLevel: Int
    public let costShareFraction: Double
}

public struct UsageSessionRowSnapshot: Identifiable, Sendable, Equatable {
    public var id: String { rootConversationID }
    public let rootConversationID, title, subtitle, requestCountText, totalTokensText, costText, amplificationText: String
    public let longContextRequestCount: Int
    public let longContextHelpText, viewAllSubagentsLabel: String?
    public let canExpand, hasAmplification, showTopDivider: Bool
    public let inlineSubagents: [UsageSubagentRowSnapshot]
}

public struct UsageSessionsViewSnapshot: Sendable, Equatable {
    public let summary: UsageSessionsSummarySnapshot
    public let rows: [UsageSessionRowSnapshot]
}

// MARK: - Usage Cost Anatomy, Top Driver & Full-Width In-Page Session Detail Snapshots

public enum UsageCostAnatomyBucketKind: String, Sendable, Equatable, Hashable, CaseIterable {
    case outputAndThinking, cacheWrite, freshInput, cacheRead
}

public struct UsageCostAnatomyBucketSnapshot: Identifiable, Sendable, Equatable {
    public var id: String { kind.rawValue }
    public let kind: UsageCostAnatomyBucketKind
    public let label, costText, sharePctText, compactTokensText, exactTokensText, helpText: String
    public let share: Double
}

public struct UsageOverviewCostAnatomySnapshot: Sendable, Equatable {
    public let hasPricedData: Bool
    public let totalTokens: Int64
    public let totalCostText: String
    public let buckets: [UsageCostAnatomyBucketSnapshot]
    public var segmentShares: [Double] { buckets.map(\.share) }
}

public struct UsageAttributionTopDriverSnapshot: Sendable, Equatable {
    public let rootConversationID, title, costText, sharePctText: String
    public let subagentShareNote: String?
    public let hasPricedData: Bool
}

public struct UsageSessionDetailKPISnapshot: Identifiable, Sendable, Equatable {
    public let id, label, value: String
    public let subtitle: String?
    public let subtitleTone: UsageSignedValueTone
}

public struct UsageSessionModelSliceRowSnapshot: Identifiable, Sendable, Equatable {
    public let id, displayName, effortLabel, requestCountText, totalTokensText, costText, sharePctText: String
    public let isStandardEffort, showTopDivider: Bool
    public let clampedShare: Double
}

public struct UsageSessionActorChipSnapshot: Identifiable, Sendable, Equatable {
    public let id, label: String
    public let actorID, costText: String?
    public let isSelected: Bool
}

public struct UsageSessionContextStepSnapshot: Identifiable, Sendable, Equatable {
    public let id, actorID: String
    public let idx: Int
    public let nx, ny: CGFloat
    public let isSubagent, usedAboveThreshold: Bool
    public let step: UsageSessionStepPoint
}

public struct UsageSessionDetailSubagentRowSnapshot: Identifiable, Sendable, Equatable {
    public var id: String { conversationID }
    public let conversationID, agentName, requestCountText, peakContextText, costText, sharePctText: String
    public let clampedIndentLevel: Int
    public let costShareFraction: Double
    public let isSelected, showTopDivider: Bool
}

public struct UsageSessionTopStepRowSnapshot: Identifiable, Sendable, Equatable {
    public let id, actorID, actorLabel, modelDisplayName, promptTokensText, outputTokensText, costText, cacheHitText, timestampText: String
    public let freshInputTokensText, cacheReadTokensText, cacheWriteTokensText, outputDetailTokensText, primarySpeedText, ttftText: String
    public let effortLabel, thinkingTokensText: String?
    public let stepIndex: Int
    public let isSubagent, usedAboveThreshold, showTopDivider: Bool
    public let miniAnatomy: UsageOverviewCostAnatomySnapshot
    public let primaryTokensPerSecond: Double?
    public let ttftMs: Int64?
    public let step: UsageSessionStepPoint
}

public struct UsageSessionDetailViewSnapshot: Sendable, Equatable {
    public let rootConversationID, title, metadataLine: String
    public let hasPricedData, show200KLine: Bool
    public let kpiItems: [UsageSessionDetailKPISnapshot]
    public let costAnatomy: UsageOverviewCostAnatomySnapshot
    public let anatomyFooterParts: [String]
    public let modelSlices: [UsageSessionModelSliceRowSnapshot]
    public let actorChips: [UsageSessionActorChipSnapshot]
    public let selectedActorID, selectedActorLabel: String?
    public let contextSteps: [UsageSessionContextStepSnapshot]
    public let maxPromptTokens: Int64
    public let yMaxTokens: Double
    public let longContextRequestCount: Int
    public let firstLongContextStepIndex: Int?
    public let subagentRows: [UsageSessionDetailSubagentRowSnapshot]
    public let topStepsSort: UsageSessionTopStepSort
    public let topSteps: [UsageSessionTopStepRowSnapshot]
}

public struct UsageEffortRowSnapshot: Identifiable, Sendable, Equatable {
    public var id: String { tier.rawValue }
    public let tier: UsageEffortTier
    public let displayTitle, requestCountText, costText, sharePctText, thinkingShareText, savingsText, helpText: String
    public let clampedShare: Double
    public let thinkingReportedRequestCount: Int
    public let savingsTone: UsageSignedValueTone
    public let showTopDivider: Bool
}

public struct UsageClientSurfaceRowSnapshot: Identifiable, Sendable, Equatable {
    public var id: String { surface.rawValue }
    public let surface: UsageClientSurface
    public let displayTitle, requestCountText, sessionCountText, costText, sharePctText, savingsText, helpText: String
    public let isUnknown, showTopDivider: Bool
    public let subagentCount: Int
    public let clampedShare: Double
    public let savingsTone: UsageSignedValueTone
}

/// Grid coordinate `(col, row)` for zero-`ForEach` nonisolated 5-layer heatmap `Shape` rendering.
public struct UsageHeatmapGridCoord: Sendable, Equatable, Hashable {
    public let col, row: Int
    public nonisolated init(col: Int, row: Int) { self.col = col; self.row = row }
}

public struct UsageActivityCellReadout: Sendable, Equatable {
    public let id, primaryTitle, detailLine, copySummary: String
    public let col, row: Int
    public let isActive, isOutsideWindow: Bool
}

public struct UsageActivityHeatmapViewSnapshot: Sendable, Equatable {
    public static let matrixColumnCount: Int = 24
    public static let calendarWeekCount: Int = 24
    public static let weekdayRowCount: Int = 7

    public let matrixOutside, matrixEmpty, matrixBucket1, matrixBucket2, matrixBucket3, matrixBucket4: [UsageHeatmapGridCoord]
    public let matrixReadoutsByID: [String: UsageActivityCellReadout]
    public let matrixReadoutGrid: [UsageActivityCellReadout?]
    public let matrixActiveCount: Int
    public let matrixSummaryText: String?

    public let calendarOutside, calendarEmpty, calendarBucket1, calendarBucket2, calendarBucket3, calendarBucket4: [UsageHeatmapGridCoord]
    public let calendarReadoutsByID: [String: UsageActivityCellReadout]
    public let calendarReadoutGrid: [UsageActivityCellReadout?]
    public let calendarActiveDays: Int
    public let calendarSummaryText, calendarStartLabel, calendarMidLabel, calendarEndLabel: String

    public let burnRateState: UsageBurnRateState
    public let hasPricedData, hasAnyTimestampedData: Bool

    public nonisolated func readout(for mode: UsageActivityViewMode, id: String) -> UsageActivityCellReadout? {
        mode == .weekdayHour ? matrixReadoutsByID[id] : calendarReadoutsByID[id]
    }

    public nonisolated func cell(for mode: UsageActivityViewMode, col: Int, row: Int) -> UsageActivityCellReadout? {
        switch mode {
        case .weekdayHour:
            guard row >= 0, row < Self.weekdayRowCount, col >= 0, col < Self.matrixColumnCount else { return nil }
            let idx = row * Self.matrixColumnCount + col
            return idx < matrixReadoutGrid.count ? matrixReadoutGrid[idx] : nil
        case .calendar24Weeks:
            guard col >= 0, col < Self.calendarWeekCount, row >= 0, row < Self.weekdayRowCount else { return nil }
            let idx = col * Self.weekdayRowCount + row
            return idx < calendarReadoutGrid.count ? calendarReadoutGrid[idx] : nil
        }
    }
}

public struct UsageSessionsSummarySnapshot: Sendable, Equatable {
    public let sessionCount, totalSubagentCount: Int
    public let subagentCostShare: Double
    public let medianAmplificationRatio: Double?
    public let hasConversationMetadata: Bool
}

public enum UsageScatterDotLayer: Sendable, Equatable { case normal, amberOutlier, redOutlier }

public struct UsageScatterDotGeometry: Sendable, Equatable {
    public let nx, ny, diameter: CGFloat
    public nonisolated init(nx: CGFloat, ny: CGFloat, diameter: CGFloat) { self.nx = nx; self.ny = ny; self.diameter = diameter }
}

public struct UsageScatterAxisTick: Identifiable, Sendable, Equatable {
    public var id: Int { power10 }
    public let power10: Int
    public let t: CGFloat
    public let label: String
}

public struct UsageScatterIsoCostLine: Identifiable, Sendable, Equatable {
    public var id: Double { ratePerMillion }
    public let ratePerMillion: Double
    public let label: String
    public let nx1, ny1, nx2, ny2: CGFloat
    public let exitsTop: Bool

    public nonisolated init(
        ratePerMillion: Double, label: String, nx1: CGFloat, ny1: CGFloat,
        nx2: CGFloat, ny2: CGFloat, exitsTop: Bool
    ) {
        self.ratePerMillion = ratePerMillion; self.label = label
        self.nx1 = nx1; self.ny1 = ny1; self.nx2 = nx2; self.ny2 = ny2; self.exitsTop = exitsTop
    }
}

public struct UsageScatterRenderedPoint: Identifiable, Sendable, Equatable {
    public var id: String { point.id }
    public let point: UsageScatterPoint
    public let nx, ny, diameter: CGFloat
    public let layer: UsageScatterDotLayer
}

/// Precomputed double-log (`log10`) scatter plot geometry, iso-cost reference lines, C9 pre-bucketed 3-layer dot arrays,
/// and X-sorted binary-search hit index cached by `(rowDataRevision, granularity, focusedBucketID)` on `UsageViewModel`.
public struct UsageScatterPlotModel: Sendable, Equatable {
    public nonisolated static let maxRequestPoints: Int = 2_000
    public nonisolated static let isoCostRatesPerMillion: [Double] = [0.1, 0.3, 1.0, 3.0, 10.0, 30.0, 100.0]
    public nonisolated static let maxIsoCostLines: Int = 4

    public let granularity: UsageScatterGranularity
    public let rawTotalCount, plottedCount, unpricedOrZeroOmittedCount: Int
    public let isTruncated, hasRedOutliers, hasAmberOutliers: Bool
    public let xMinLog, xMaxLog, yMinLog, yMaxLog: Double
    public let xTicks, yTicks: [UsageScatterAxisTick]
    public let isoCostLines: [UsageScatterIsoCostLine]
    public let pointsSortedByX: [UsageScatterRenderedPoint]
    public let normalDots, amberDots, redDots: [UsageScatterDotGeometry]

    public nonisolated var outlierCount: Int { amberDots.count + redDots.count }
    public nonisolated var isEmpty: Bool { pointsSortedByX.isEmpty }
    public nonisolated func point(forID id: String) -> UsageScatterRenderedPoint? { pointsSortedByX.first { $0.id == id } }

    public nonisolated func nearestPoint(to location: CGPoint, in size: CGSize, currentHoveredID: String?) -> UsageScatterRenderedPoint? {
        let count = pointsSortedByX.count
        guard count > 0, location.x.isFinite, location.y.isFinite,
              size.width.isFinite, size.height.isFinite, size.width > 1, size.height > 1 else { return nil }
        let inset: CGFloat = 10, plotW = max(1, size.width - inset * 2), plotH = max(1, size.height - inset * 2)
        @inline(__always) func center(_ item: UsageScatterRenderedPoint) -> CGPoint {
            CGPoint(x: round(inset + item.nx * plotW), y: round(inset + (1.0 - item.ny) * plotH))
        }
        var currentMatch: (item: UsageScatterRenderedPoint, dist: CGFloat)?
        if let currentHoveredID, let currentItem = point(forID: currentHoveredID) {
            let c = center(currentItem), d = hypot(location.x - c.x, location.y - c.y)
            if d <= 20.0 { currentMatch = (currentItem, d) }
        }
        let searchMarginPx: CGFloat = 22.0
        let minNX = max(0.0, (location.x - searchMarginPx - inset) / plotW), maxNX = min(1.0, (location.x + searchMarginPx - inset) / plotW)
        var lo = 0, hi = count
        while lo < hi { let m = lo + (hi - lo) / 2; if pointsSortedByX[m].nx < minNX { lo = m + 1 } else { hi = m } }

        var best: (item: UsageScatterRenderedPoint, dist: CGFloat)?
        var idx = lo
        while idx < count {
            let cand = pointsSortedByX[idx]
            if cand.nx > maxNX { break }
            let c = center(cand), dist = hypot(location.x - c.x, location.y - c.y)
            if dist <= max(12.0, cand.diameter * 0.5 + 6.0), best == nil || dist < best!.dist { best = (cand, dist) }
            idx += 1
        }
        if let current = currentMatch {
            if let cand = best, cand.item.id != current.item.id, cand.dist + 3.0 < current.dist { return cand.item }
            return current.item
        }
        return best?.item
    }

    public nonisolated static func build(
        from snapshot: UsageAggregateSnapshot, granularity: UsageScatterGranularity, focusedBucketInterval: DateInterval? = nil
    ) -> UsageScatterPlotModel {
        let rawPoints: [UsageScatterPoint], rawValidCount: Int, omittedCount: Int
        switch granularity {
        case .session:
            let all = focusedBucketInterval.map { snapshot.sessionScatterPoints(overlappingBucketInterval: $0) } ?? snapshot.sessionScatterPoints
            let valid = all.filter { $0.totalTokens > 0 && $0.totalCostUSD.isFinite && $0.totalCostUSD > 0 }
            rawValidCount = valid.count; omittedCount = max(0, all.count - valid.count); rawPoints = valid
        case .request:
            (rawPoints, rawValidCount, omittedCount) = buildPrunedRequestScatterPoints(from: snapshot, focusedBucketInterval: focusedBucketInterval)
        }

        guard !rawPoints.isEmpty else {
            return UsageScatterPlotModel(
                granularity: granularity, rawTotalCount: rawValidCount, plottedCount: 0, unpricedOrZeroOmittedCount: omittedCount,
                isTruncated: false, hasRedOutliers: false, hasAmberOutliers: false,
                xMinLog: 3, xMaxLog: 5, yMinLog: -2, yMaxLog: 0,
                xTicks: [], yTicks: [], isoCostLines: [], pointsSortedByX: [], normalDots: [], amberDots: [], redDots: []
            )
        }

        var minLogX = Double.infinity, maxLogX = -Double.infinity, minLogY = Double.infinity, maxLogY = -Double.infinity, maxReqCount = 1
        for pt in rawPoints {
            let lx = log10(Double(pt.totalTokens)), ly = log10(pt.totalCostUSD)
            if lx < minLogX { minLogX = lx }; if lx > maxLogX { maxLogX = lx }
            if ly < minLogY { minLogY = ly }; if ly > maxLogY { maxLogY = ly }
            if pt.requestCount > maxReqCount { maxReqCount = pt.requestCount }
        }
        var xMin = floor(minLogX), xMax = ceil(maxLogX)
        if xMax - xMin < 2.0 { let n = 2.0 - (xMax - xMin), l = floor(n / 2.0); xMin -= l; xMax += n - l }
        var yMin = floor(minLogY), yMax = ceil(maxLogY)
        if yMax - yMin < 2.0 { let n = 2.0 - (yMax - yMin), b = floor(n / 2.0); yMin -= b; yMax += n - b }
        let xSpan = max(1.0, xMax - xMin), ySpan = max(1.0, yMax - yMin)

        let xTicks = (Int(xMin)...Int(xMax)).map { UsageScatterAxisTick(power10: $0, t: CGFloat((Double($0) - xMin) / xSpan), label: UsageViewModel.formatLogTokenTick($0)) }
        let yTicks = (Int(yMin)...Int(yMax)).map { UsageScatterAxisTick(power10: $0, t: CGFloat((Double($0) - yMin) / ySpan), label: UsageViewModel.formatLogDollarTick($0)) }

        var intersectingLines: [UsageScatterIsoCostLine] = []
        for rate in isoCostRatesPerMillion {
            let c = log10(rate) - 6.0, tStart = max(xMin, yMin - c), tEnd = min(xMax, yMax - c)
            guard tEnd - tStart > 0.18 else { continue }
            let y2 = tEnd + c
            intersectingLines.append(UsageScatterIsoCostLine(
                ratePerMillion: rate, label: UsageViewModel.formatIsoCostLabel(rate),
                nx1: CGFloat(min(max((tStart - xMin) / xSpan, 0.0), 1.0)), ny1: CGFloat(min(max(((tStart + c) - yMin) / ySpan, 0.0), 1.0)),
                nx2: CGFloat(min(max((tEnd - xMin) / xSpan, 0.0), 1.0)), ny2: CGFloat(min(max((y2 - yMin) / ySpan, 0.0), 1.0)),
                exitsTop: abs(y2 - yMax) < 1e-6
            ))
        }
        let selectedIsoLines: [UsageScatterIsoCostLine] = if intersectingLines.count <= maxIsoCostLines { intersectingLines } else {
            (0..<maxIsoCostLines).reduce(into: [UsageScatterIsoCostLine]()) { picked, step in
                let line = intersectingLines[Int((Double(step) * Double(intersectingLines.count - 1) / Double(maxIsoCostLines - 1)).rounded())]
                if picked.last?.id != line.id { picked.append(line) }
            }
        }

        let maxReqD = Double(max(1, maxReqCount))
        var rendered: [UsageScatterRenderedPoint] = []; rendered.reserveCapacity(rawPoints.count)
        var normalDots: [UsageScatterDotGeometry] = [], amberDots: [UsageScatterDotGeometry] = [], redDots: [UsageScatterDotGeometry] = []
        for pt in rawPoints {
            let nx = CGFloat(min(max((log10(Double(pt.totalTokens)) - xMin) / xSpan, 0.0), 1.0))
            let ny = CGFloat(min(max((log10(pt.totalCostUSD) - yMin) / ySpan, 0.0), 1.0))
            let diameter: CGFloat = granularity == .session ? min(14.0, max(5.0, CGFloat(5.0 + 9.0 * sqrt(Double(max(1, pt.requestCount)) / maxReqD)))) : 5.0
            let layer: UsageScatterDotLayer = switch pt.outlierReason {
            case .none: .normal
            case .longContextSurcharge: .redOutlier
            case .lowCacheEfficiency, .highBlendedRate, .highAbsoluteCost: .amberOutlier
            }
            let dot = UsageScatterDotGeometry(nx: nx, ny: ny, diameter: diameter)
            switch layer { case .normal: normalDots.append(dot); case .amberOutlier: amberDots.append(dot); case .redOutlier: redDots.append(dot) }
            rendered.append(UsageScatterRenderedPoint(point: pt, nx: nx, ny: ny, diameter: diameter, layer: layer))
        }
        rendered.sort { $0.nx != $1.nx ? $0.nx < $1.nx : $0.id < $1.id }

        return UsageScatterPlotModel(
            granularity: granularity, rawTotalCount: rawValidCount, plottedCount: rendered.count,
            unpricedOrZeroOmittedCount: omittedCount, isTruncated: granularity == .request && rawValidCount > rendered.count,
            hasRedOutliers: !redDots.isEmpty, hasAmberOutliers: !amberDots.isEmpty,
            xMinLog: xMin, xMaxLog: xMax, yMinLog: yMin, yMaxLog: yMax,
            xTicks: xTicks, yTicks: yTicks, isoCostLines: selectedIsoLines, pointsSortedByX: rendered,
            normalDots: normalDots, amberDots: amberDots, redDots: redDots
        )
    }

    private nonisolated static func buildPrunedRequestScatterPoints(
        from snapshot: UsageAggregateSnapshot, focusedBucketInterval: DateInterval?
    ) -> (points: [UsageScatterPoint], rawValidCount: Int, omittedCount: Int) {
        let requests = snapshot.requests
        guard !requests.isEmpty else { return ([], 0, 0) }
        struct NumericRow {
            let recordIdx: Int; let totalTokens: Int64; let costD, blended, timestampRef: Double
            let cacheHitRate: Double?; let usedAboveThreshold: Bool
        }
        var rows: [NumericRow] = []; rows.reserveCapacity(min(requests.count, 4_096))
        var posCosts: [Double] = [], posRates: [Double] = []
        posCosts.reserveCapacity(requests.count); posRates.reserveCapacity(requests.count)
        var scopedCount = 0

        requests.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for i in 0..<buf.count {
                let rec = base.advanced(by: i)
                if let iv = focusedBucketInterval { guard let ts = rec.pointee.timestamp, ts >= iv.start && ts < iv.end else { continue } }
                scopedCount += 1
                guard rec.pointee.isPriced, rec.pointee.totalTokens > 0, let costUSD = rec.pointee.totalCostUSD else { continue }
                let costD = UsageViewModel.decimalToDouble(costUSD)
                guard costD.isFinite, costD > 0 else { continue }
                let blended = costD / (Double(rec.pointee.totalTokens) / 1_000_000.0)
                rows.append(NumericRow(recordIdx: i, totalTokens: rec.pointee.totalTokens, costD: costD, blended: blended,
                                       timestampRef: rec.pointee.timestamp?.timeIntervalSince1970 ?? -.infinity,
                                       cacheHitRate: rec.pointee.cacheHitRate, usedAboveThreshold: rec.pointee.costBreakdown.usedAboveThresholdRates))
                posCosts.append(costD); if blended > 0 { posRates.append(blended) }
            }
        }
        let rawValidCount = rows.count, omittedCount = max(0, scopedCount - rawValidCount)
        guard !rows.isEmpty else { return ([], 0, omittedCount) }

        func pct(_ s: [Double], q: Double) -> Double {
            guard !s.isEmpty else { return 0 }; if s.count == 1 { return s[0] }
            let p = min(max(q, 0.0), 1.0) * Double(s.count - 1), lo = Int(p.rounded(.down)), hi = Int(p.rounded(.up))
            return lo == hi ? s[lo] : s[lo] + (s[hi] - s[lo]) * (p - Double(lo))
        }
        posCosts.sort(); posRates.sort()
        let hasPeers = posCosts.count >= 4 && posRates.count >= 4
        let cQ1 = pct(posCosts, q: 0.25), cMed = pct(posCosts, q: 0.50), cQ3 = pct(posCosts, q: 0.75)
        let costFence = max(0, cQ3 - cQ1) > 0 ? (cQ3 + 1.5 * max(0, cQ3 - cQ1)) : (cMed * 2.5)
        let rQ1 = pct(posRates, q: 0.25), rMed = pct(posRates, q: 0.50), rQ3 = pct(posRates, q: 0.75)
        let rateFence = max(0, rQ3 - rQ1) > 0 ? (rQ3 + 1.5 * max(0, rQ3 - rQ1)) : (rMed * 2.0)

        struct Classified { let rowIdx: Int; let reason: UsageScatterOutlierReason? }
        var outliers: [Classified] = [], normals: [Classified] = []
        normals.reserveCapacity(min(rows.count, maxRequestPoints))
        for (idx, r) in rows.enumerated() {
            var reason: UsageScatterOutlierReason? = nil
            if r.usedAboveThreshold {
                if (r.cacheHitRate ?? 0) < 0.65 || (hasPeers && (r.costD > costFence || r.blended > rateFence)) { reason = .longContextSurcharge }
            } else if hasPeers {
                if r.blended > rateFence && r.blended > rMed * 1.35 {
                    if (r.cacheHitRate ?? 1) < 0.35 { reason = .lowCacheEfficiency }
                    else if r.blended > rMed * 1.5 { reason = .highBlendedRate }
                } else if r.costD > costFence && r.costD > cMed * 2.0 { reason = .highAbsoluteCost }
            }
            if reason != nil { outliers.append(Classified(rowIdx: idx, reason: reason)) } else { normals.append(Classified(rowIdx: idx, reason: nil)) }
        }

        @inline(__always) func compareID(_ lIdx: Int, _ rIdx: Int) -> Bool {
            let l = requests[lIdx].turnKey, r = requests[rIdx].turnKey
            return "\(l.conversationID)#\(l.stepIndex)" < "\(r.conversationID)#\(r.stepIndex)"
        }
        let selected: [Classified]
        if rawValidCount > maxRequestPoints {
            outliers.sort { let lc = rows[$0.rowIdx].costD, rc = rows[$1.rowIdx].costD; return lc != rc ? lc > rc : compareID(rows[$0.rowIdx].recordIdx, rows[$1.rowIdx].recordIdx) }
            if outliers.count >= maxRequestPoints { selected = Array(outliers.prefix(maxRequestPoints)) }
            else {
                let budget = maxRequestPoints - outliers.count
                normals.sort { let lt = rows[$0.rowIdx].timestampRef, rt = rows[$1.rowIdx].timestampRef; return lt != rt ? lt > rt : compareID(rows[$0.rowIdx].recordIdx, rows[$1.rowIdx].recordIdx) }
                var combined: [Classified] = []; combined.reserveCapacity(maxRequestPoints)
                combined.append(contentsOf: outliers); combined.append(contentsOf: normals.prefix(budget))
                selected = combined
            }
        } else { selected = outliers + normals }

        var ctxByConv: [String: (title: String, ws: String, agent: String?)] = [:]
        ctxByConv.reserveCapacity(snapshot.sessionTrees.count * 2)
        for t in snapshot.sessionTrees {
            ctxByConv[t.rootConversationID] = (t.title, t.workspaceName, nil)
            for s in t.subagents { ctxByConv[s.conversationID] = (t.title, t.workspaceName, s.agentName) }
        }
        let points = selected.map { item -> UsageScatterPoint in
            let row = rows[item.rowIdx], rec = requests[row.recordIdx], convID = rec.turnKey.conversationID, stepIdx = rec.turnKey.stepIndex
            let (label, subtitle): (String, String) = if let ctx = ctxByConv[convID] {
                (ctx.agent.map { "\($0) · \(rec.displayName)" } ?? "\(rec.displayName) · Step #\(stepIdx)",
                 ctx.agent != nil ? "\(ctx.ws) · \(ctx.title) · Step #\(stepIdx)" : "\(ctx.ws) · \(ctx.title)")
            } else { ("\(rec.displayName) · Step #\(stepIdx)", "Step #\(stepIdx)") }
            return UsageScatterPoint(
                id: "req:\(convID)#\(stepIdx)", granularity: .request, label: label, subtitle: subtitle,
                primaryModelFamilyID: rec.canonicalFamilyID, primaryModelName: rec.displayName, requestCount: 1,
                totalTokens: rec.totalTokens, outputTokens: rec.outputTokens, totalPromptTokens: rec.totalPromptTokens,
                totalCostUSD: row.costD, blendedUSDPerMillionTokens: row.blended, cacheHitRate: rec.cacheHitRate,
                usedAboveThreshold: row.usedAboveThreshold, isOutlier: item.reason != nil, outlierReason: item.reason,
                timestamp: rec.timestamp, conversationID: convID, stepIndex: stepIdx
            )
        }
        return (points, rawValidCount, omittedCount)
    }
}

// MARK: - UsageViewModel

@MainActor
@Observable
public final class UsageViewModel {
    private nonisolated static let logger = Logger(subsystem: "dev.himalaya.app", category: "UsageViewModel")
    private nonisolated static let posixLocale = Locale(identifier: "en_US_POSIX")
    private nonisolated static let usdSubMilliThreshold = Decimal(sign: .plus, exponent: -3, significand: 1)
    private nonisolated static let usdCentThreshold = Decimal(sign: .plus, exponent: -2, significand: 1)
    private nonisolated static let usdSubTenthMilliThreshold = Decimal(sign: .plus, exponent: -4, significand: 1)
    private nonisolated static let usdTenthDollarThreshold = Decimal(sign: .plus, exponent: -1, significand: 1)

    // Explicit formal state machines (zero loose boolean flags)
    public private(set) var telemetryMachine: UsageTelemetryMachine { didSet { if telemetryMachine != oldValue { syncSidebarBadgeTone() } } }
    public private(set) var pricingMachine: PricingCatalogMachine { didSet { if pricingMachine != oldValue { syncSidebarBadgeTone() } } }
    public private(set) var activationState: UsageActivationState { didSet { if activationState != oldValue { syncSidebarBadgeTone() } } }
    public private(set) var hitstopMachine: UsageHitstopConfirmationMachine = UsageHitstopConfirmationMachine()
    public private(set) var customDateDraftMachine: UsageCustomDateDraftMachine = UsageCustomDateDraftMachine()
    public private(set) var searchMachine: UsageDebouncedSearchMachine = UsageDebouncedSearchMachine()
    public private(set) var autoRefreshState: UsageAutoRefreshState = .stopped
    public private(set) var activeScanTaskID: UInt64 = 0

    // Observable telemetry & pricing projections
    public private(set) var snapshot: UsageAggregateSnapshot
    public private(set) var heroMetrics: UsageHeroMetricSnapshot
    public private(set) var hasRequestsInWindow: Bool
    public private(set) var sidebarBadgeTone: StatusDotTone?
    public private(set) var sortedModels: [ModelUsageSummary]
    public private(set) var availableRequestModels: [UsageRequestModelFilterOption] = []
    public private(set) var catalog: PricingCatalog
    public private(set) var rowDataRevision: UInt64 = 0
    public private(set) var requestDataRevision: UInt64 = 0
    public private(set) var requestScrollToTopToken: UInt64 = 0
    public private(set) var requestQueryState: UsageRequestQueryState = .synchronized
    public private(set) var lastPricingRefreshedAt: Date?
    public private(set) var backoffUntil: Date?
    public private(set) var lastScanErrorMessage: String?
    public private(set) var pricingTierReport: PricingTierAttemptReport
    public private(set) var navigationMachine: UsageNavigationMachine = UsageNavigationMachine()
    public private(set) var exportMachine: UsageExportMachine = UsageExportMachine()

    public var isExporting: Bool { exportMachine.isRunning }
    public var activeTab: UsageViewTab {
        get { navigationMachine.activeTab }
        set {
            guard newValue != navigationMachine.activeTab else { return }
            navigationMachine.transition(.selectTab(newValue))
            if newValue == .requests, case .deferred(let resetScroll) = requestQueryState {
                refreshFilteredRequests(resetScroll: resetScroll, clearStaleOnAsyncStart: true)
            }
        }
    }
    public var attributionLens: UsageAttributionLens {
        get { navigationMachine.attributionLens }
        set { if navigationMachine.attributionLens != newValue { navigationMachine.transition(.selectAttributionLens(newValue)) } }
    }
    public var activityViewMode: UsageActivityViewMode {
        get { navigationMachine.activityViewMode }
        set { if navigationMachine.activityViewMode != newValue { navigationMachine.transition(.selectActivityViewMode(newValue)) } }
    }
    public var exploreLens: UsageExploreLens {
        get { navigationMachine.exploreLens }
        set { if navigationMachine.exploreLens != newValue { navigationMachine.transition(.selectExploreLens(newValue)) } }
    }
    public var heatmapMetric: UsageHeatmapMetric {
        get { navigationMachine.heatmapMetric }
        set {
            guard navigationMachine.heatmapMetric != newValue else { return }
            navigationMachine.transition(.selectHeatmapMetric(newValue))
            revisionCaches.historicalRhythm = nil; bumpRowDataRevision()
        }
    }
    public var scatterGranularity: UsageScatterGranularity = .session
    public var sessionSortKey: UsageSessionSortKey {
        get { navigationMachine.sessionSort }
        set { if navigationMachine.sessionSort != newValue { navigationMachine.transition(.selectSessionSort(newValue)) } }
    }
    public var workspaceFilterState: UsageWorkspaceFilterState { navigationMachine.workspaceFilter }
    public var expandedSessionIDs: Set<String> { navigationMachine.expandedSessionIDs }

    // MARK: - Unified Time Window & Scope Projections

    public var timeWindowSelection: UsageTimeWindowSelection { navigationMachine.timeWindowSelection }
    public var selectedPresetSelection: UsageRangePreset? { navigationMachine.selectedRangePreset }
    public var customDateRange: UsageCustomDateRange? { navigationMachine.customDateRange }
    public var customDateDraft: UsageCustomDateDraftMachine.State { customDateDraftMachine.state }
    public var selectedRangePreset: UsageRangePreset { navigationMachine.selectedRangePreset ?? UsageRangePreset.from(navigationMachine.equivalentTimeRange) }
    public var selectedTimeRange: UsageTimeRange { get { navigationMachine.equivalentTimeRange } set { selectPresetRange(UsageRangePreset.from(newValue)) } }
    public var focusedBucketID: String? { navigationMachine.focusedBucketID }
    public var focusedBucket: UsageTrendBucketFocus? {
        navigationMachine.focusedBucketID.flatMap { snapshot.bucketFocus(forBucketID: $0, isHourly: navigationMachine.timeWindowSelection.isHourlyTrend, calendar: .current) }
    }
    public var heatmapDrillState: UsageHeatmapDrillState { navigationMachine.heatmapDrillState }
    public var heatmapDrillFilter: UsageHeatmapDrillFilter? { navigationMachine.heatmapDrillFilter }
    public var requestDiagnosticFilter: UsageRequestDiagnosticFilter { navigationMachine.requestDiagnosticFilter }
    public var requestAttributionFilter: UsageRequestAttributionFilter? { navigationMachine.requestAttributionFilter }
    public var hasActiveScopeFilters: Bool { navigationMachine.hasActiveScopeFilters }
    public var searchQueryText: String { searchMachine.activeQuery }
    public var appliedSearchQuery: String { searchMachine.appliedQuery }
    public var isSearchPending: Bool { searchMachine.isDebouncing || searchMachine.isApplying }

    public var activeOverviewMetric: UsageOverviewMetric = .tokens
    public var trendChartStyle: UsageTrendChartStyle = .bar
    public var visibleRequestColumns: Set<UsageRequestColumnID> = UsageRequestColumnID.defaultVisibleSet
    public var sortKey: UsageModelSortKey { didSet { if sortKey != oldValue { resortInMemory() } } }
    public var requestSortKey: UsageRequestSortKey = .timeDescending { didSet { if requestSortKey != oldValue { refreshFilteredRequests(resetScroll: true) } } }
    public var selectedRequestModelFilter: String? = nil { didSet { if selectedRequestModelFilter != oldValue { refreshFilteredRequests(resetScroll: true) } } }
    public var requestTimingFilter: UsageRequestTimingFilter = .all { didSet { if requestTimingFilter != oldValue { refreshFilteredRequests(resetScroll: true) } } }
    public var selectedRequestKey: TurnKey? = nil
    public var detailRoute: UsageDetailRoute { navigationMachine.detailRoute }

    public var inspectionTarget: UsageInspectionTarget? {
        get { navigationMachine.inspectionTarget }
        set { if let t = newValue { navigationMachine.transition(.openInspection(t)) } else { navigationMachine.transition(.popDetail) } }
    }
    public var inspectedRequestKey: TurnKey? {
        get { navigationMachine.detailRoute.requestKey }
        set { if let k = newValue { navigationMachine.transition(.pushRequestDetail(turnKey: k)) } else if case .requestDetail = navigationMachine.detailRoute { navigationMachine.transition(.popDetail) } }
    }
    public var inspectedSessionID: String? {
        get { navigationMachine.detailRoute.sessionID }
        set { if let id = newValue { navigationMachine.transition(.pushSessionDetail(rootConversationID: id)) } else if case .sessionDetail = navigationMachine.detailRoute { navigationMachine.transition(.popDetail) } }
    }
    public var refreshInterval: UsageRefreshInterval {
        didSet {
            guard refreshInterval != oldValue else { return }
            if let preferencesController, preferencesController.usageRefreshInterval != refreshInterval { preferencesController.usageRefreshInterval = refreshInterval }
            syncAutoRefreshLoop()
        }
    }
    public let enableIO: Bool
    @ObservationIgnored public var onTodayEstimatedCostUpdated: (@MainActor (Double, Date) -> Void)?

    public var todayEstimatedCostUSD: Double {
        let now = overrideReferenceDate ?? Date()
        let todayKey = UsageBudgetAlertMachine.dayKey(for: now)
        let buckets = (precomputedRanges?.key == activeSnapshotKey ? precomputedRanges?.bundle.all.dailyBuckets : nil)
            ?? snapshot.dailyBuckets
        guard let todayBucket = buckets.last(where: { $0.dayKey == todayKey }) else { return 0 }
        return Self.decimalToDouble(todayBucket.totalCostUSD)
    }

    private struct PreparedCacheKey: Sendable, Equatable, Hashable { let turnsGeneration, catalogGeneration: UInt64 }
    private struct PrecomputedRangesCache: Sendable { let key: PreparedCacheKey; let bundle: UsageTimeRangeSnapshotBundle }
    private struct RowSnapshotCacheKey: Hashable {
        let snapshotKey: PreparedCacheKey; let windowRange: Range<Int>; let timeWindowSelection: UsageTimeWindowSelection
        let sortKey: UsageModelSortKey; let language: ResolvedLanguage
    }
    private struct RequestQueryCacheKey: Sendable, Hashable {
        let snapshotKey: PreparedCacheKey; let windowRange: Range<Int>; let timeWindowSelection: UsageTimeWindowSelection
        let modelFilter: String?; let timingFilter: UsageRequestTimingFilter; let focusedBucketID: String?
        let heatmapDrillFilter: UsageHeatmapDrillFilter?; let diagnosticFilter: UsageRequestDiagnosticFilter
        let attributionFilter: UsageRequestAttributionFilter?; let searchQuery: String; let sortKey: UsageRequestSortKey
    }
    private struct ResliceTarget: Equatable { let key: PreparedCacheKey; let day24h, days7, days30, all: Int? }
    private struct InFlightReslice: Equatable { let target: ResliceTarget; let isInteractive: Bool }
    private struct PresetSnapshotCacheEntry: Sendable { let key: PreparedCacheKey; let selection: UsageTimeWindowSelection; let windowRange: Range<Int>; let snapshot: UsageAggregateSnapshot }
    private struct TrendSeriesCacheEntry { let revision: UInt64; let metric: UsageOverviewMetric; let selection: UsageTimeWindowSelection; let language: ResolvedLanguage; let series: UsageTrendSeriesSnapshot }
    private struct RevisionDerivedCaches {
        var workspaceRows: (revision: UInt64, language: ResolvedLanguage, rows: [UsageWorkspaceRowSnapshot])?
        var effortRows: (revision: UInt64, language: ResolvedLanguage, rows: [UsageEffortRowSnapshot])?
        var clientSurfaceRows: (revision: UInt64, language: ResolvedLanguage, rows: [UsageClientSurfaceRowSnapshot])?
        var activityHeatmap: (revision: UInt64, language: ResolvedLanguage, snapshot: UsageActivityHeatmapViewSnapshot)?
        var historicalRhythm: (revision: UInt64, metric: UsageHeatmapMetric, language: ResolvedLanguage, snapshot: UsageHistoricalRhythmViewSnapshot)?
        var overviewCostAnatomy: (revision: UInt64, language: ResolvedLanguage, snapshot: UsageOverviewCostAnatomySnapshot)?
        var attributionTopDriver: (revision: UInt64, language: ResolvedLanguage, driver: UsageAttributionTopDriverSnapshot?)?
        var sessionDetail: (revision: UInt64, sessionID: String, selectedActorID: String?, topStepsSort: UsageSessionTopStepSort, language: ResolvedLanguage, snapshot: UsageSessionDetailViewSnapshot)?
        var sessionView: (revision: UInt64, workspaceFilter: UsageWorkspaceFilterState, focusedBucketID: String?, sortKey: UsageSessionSortKey, language: ResolvedLanguage, viewSnapshot: UsageSessionsViewSnapshot)?
        var trendSeries: TrendSeriesCacheEntry?
        var scatterPlot: (revision: UInt64, granularity: UsageScatterGranularity, focusedBucketID: String?, model: UsageScatterPlotModel)?
    }

    @ObservationIgnored private let proxyHub: ProxyHubViewModel?
    @ObservationIgnored private let preferencesController: AppPreferencesController?
    @ObservationIgnored private let collector: AntigravityUsageCollector
    @ObservationIgnored private let directoryWatcher: UsageDirectoryWatcher?
    @ObservationIgnored private let pricingService: ModelPricingService
    @ObservationIgnored private let overrideSnapshot: UsageAggregateSnapshot?
    @ObservationIgnored private let overrideReferenceDate: Date?
    @ObservationIgnored private let autoRefreshSleepProvider: (@Sendable (Int) async throws -> Void)?
    @ObservationIgnored private let collectOverride: (@Sendable (Date) async throws -> UsageCollectionResult)?
    @ObservationIgnored private let scanTimeoutSeconds: TimeInterval
    @ObservationIgnored private let pricingRefreshTimeoutSeconds: TimeInterval

    @ObservationIgnored private var rawTurns: [RawUsageTurn] = []
    @ObservationIgnored private var rawConversationMetadata: [String: UsageConversationMetadata] = [:]
    @ObservationIgnored private var rawTurnsGeneration: UInt64 = 0
    @ObservationIgnored private var catalogGeneration: UInt64 = 0
    @ObservationIgnored private var lastHandledContentRevision: UInt64?
    @ObservationIgnored private var activeSnapshotKey = PreparedCacheKey(turnsGeneration: 0, catalogGeneration: 0)
    @ObservationIgnored private var activeWindowRange: Range<Int> = 0..<0
    @ObservationIgnored private var activeTimeWindowSelection: UsageTimeWindowSelection = .preset(.all)
    @ObservationIgnored private var preparedIndex: (key: PreparedCacheKey, index: UsagePreparedIndex)?
    @ObservationIgnored private var precomputedRanges: PrecomputedRangesCache?
    @ObservationIgnored private var windowSelectionSnapshotCache: [UsageTimeWindowSelection: PresetSnapshotCacheEntry] = [:]
    @ObservationIgnored private var windowSelectionCacheOrder: [UsageTimeWindowSelection] = []
    @ObservationIgnored private var inFlightRebuildKey: PreparedCacheKey?
    @ObservationIgnored private var inFlightReslice: InFlightReslice?
    @ObservationIgnored private var overrideRequestByKey: [TurnKey: (record: UsageRequestRecord, index: Int)] = [:]
    @ObservationIgnored private var activeFilteredIndices: [Int32]? = []
    @ObservationIgnored private var lazyFilteredRequestsCache: (revision: UInt64, records: [UsageRequestRecord])?

    @ObservationIgnored private var rowSnapshotCache: (revision: UInt64, language: ResolvedLanguage, rows: [UsageModelRowSnapshot])?
    @ObservationIgnored private var rowSnapshotsByKey: [RowSnapshotCacheKey: [UsageModelRowSnapshot]] = [:]
    @ObservationIgnored private var revisionCaches = RevisionDerivedCaches()
    @ObservationIgnored private var requestQueryCache: [RequestQueryCacheKey: [Int32]] = [:]
    @ObservationIgnored private var requestQueryCacheOrder: [RequestQueryCacheKey] = []

    @ObservationIgnored private var lastPricingErrorMessage: String?
    @ObservationIgnored private var lastCollectionResult: UsageCollectionResult?
    @ObservationIgnored private var scanTriggerOrigin: UsageTriggerOrigin = .none
    @ObservationIgnored private var pricingTriggerOrigin: UsageTriggerOrigin = .none
    @ObservationIgnored private var nextScanTaskID: UInt64 = 0
    @ObservationIgnored private var scanGeneration: UInt64 = 0
    @ObservationIgnored private var pricingGeneration: UInt64 = 0
    @ObservationIgnored private var aggregationGeneration: UInt64 = 0
    @ObservationIgnored private var requestFilterGeneration: UInt64 = 0
    @ObservationIgnored private var autoRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var autoRefreshWatcherAttempted = false
    @ObservationIgnored private var hasLoggedPermissionDenied = false

    private enum ManagedTaskSlot: Hashable, Sendable {
        case autoRefresh, didBecomeActive, scan, pricing, hydration, aggregation, requestFilter, searchDebounce, confirmation, backoff, export
    }
    @ObservationIgnored private let managedTasksLock = OSAllocatedUnfairLock<[ManagedTaskSlot: Task<Void, Never>]>(initialState: [:])
    @ObservationIgnored private var permissionMonitorState: UsagePermissionMonitorState = .inactive
    @ObservationIgnored private var viewVisibilityState: UsageVisibilityState = .hidden
    @ObservationIgnored private var windowActivityState: UsageWindowActivityState = .active
    @ObservationIgnored private var lastValidSnapshotAt: Date?
    private enum UsageVisibilityState: Equatable { case hidden, visible }
    private enum UsageWindowActivityState: Equatable { case inactive, active }

    private nonisolated static let backgroundAggregationThreshold = 500
    private nonisolated static let backgroundResliceThreshold = 2_000
    private nonisolated static let asyncRequestSortThreshold = 2_000
    private nonisolated static let maxRequestQueryCacheEntries = 8
    private nonisolated static let maxRowSnapshotCacheEntries = 16
    private nonisolated static let maxWindowSelectionCacheEntries = 12
    private nonisolated static let watcherFallbackIntervalSeconds = 60
    private nonisolated static let coldStartRecentWindowSeconds: TimeInterval = 7 * 86_400

    public init(
        proxyHub: ProxyHubViewModel? = nil, preferencesController: AppPreferencesController? = nil,
        paths: AppSupportPaths = AppSupportPaths(), enableIO: Bool = true,
        collector: AntigravityUsageCollector? = nil, pricingService: ModelPricingService? = nil,
        overrideSnapshot: UsageAggregateSnapshot? = nil, overridePricingBaseline: PricingCatalogMachine.Baseline? = nil,
        overridePricingRefreshedAt: Date? = nil, overrideReferenceDate: Date? = nil,
        autoRefreshSleepProvider: (@Sendable (Int) async throws -> Void)? = nil,
        scanTimeoutSeconds: TimeInterval = 30.0, pricingRefreshTimeoutSeconds: TimeInterval = 20.0,
        collectOverride: (@Sendable (Date) async throws -> UsageCollectionResult)? = nil
    ) {
        self.proxyHub = proxyHub; self.preferencesController = preferencesController; self.enableIO = enableIO
        self.overrideSnapshot = overrideSnapshot; self.overrideReferenceDate = overrideReferenceDate ?? overrideSnapshot?.generatedAt
        self.autoRefreshSleepProvider = autoRefreshSleepProvider; self.scanTimeoutSeconds = scanTimeoutSeconds
        self.pricingRefreshTimeoutSeconds = pricingRefreshTimeoutSeconds; self.collectOverride = collectOverride
        self.refreshInterval = preferencesController?.usageRefreshInterval ?? .seconds60

        let resolvedCollector = collector ?? AntigravityUsageCollector(
            roots: AntigravityUsageCollector.defaultRoots(),
            cacheFileURL: enableIO ? AntigravityUsageCollector.defaultCacheFileURL(paths: paths) : nil
        )
        self.collector = resolvedCollector
        self.directoryWatcher = (enableIO && autoRefreshSleepProvider == nil) ? UsageDirectoryWatcher(roots: resolvedCollector.roots, debounceInterval: 0.25) : nil
        self.pricingService = pricingService ?? ModelPricingService(cacheDirectory: enableIO ? ModelPricingService.defaultCacheDirectory(paths: paths) : nil)
        self.catalog = BundledPricingSnapshot.defaultCatalog
        self.sortKey = .costDescending

        if let overrideSnapshot {
            let sel = UsageTimeWindowSelection.timeRange(overrideSnapshot.timeRange)
            let baseline = overridePricingBaseline ?? .remoteCached(source: .modelsDev, isStale: false)
            self.navigationMachine = UsageNavigationMachine(activeTab: .overview, timeWindowSelection: sel)
            self.activeWindowRange = 0..<overrideSnapshot.requests.count; self.activeTimeWindowSelection = sel
            self.snapshot = overrideSnapshot; self.heroMetrics = UsageHeroMetricSnapshot(from: overrideSnapshot)
            self.hasRequestsInWindow = !overrideSnapshot.requests.isEmpty; self.sortedModels = overrideSnapshot.sortedModels(by: .costDescending)
            self.telemetryMachine = UsageTelemetryMachine(initialState: .ready(presence: overrideSnapshot.isEmpty ? .empty : .populated))
            self.pricingMachine = PricingCatalogMachine(initialState: .idle(baseline))
            self.pricingTierReport = Self.resolveInitialTierReport(baseline: baseline)
            self.lastPricingRefreshedAt = overridePricingRefreshedAt ?? overrideSnapshot.generatedAt
            self.lastValidSnapshotAt = overrideSnapshot.isEmpty ? nil : overrideSnapshot.generatedAt
            self.activationState = .active
            self.sidebarBadgeTone = Self.resolveSidebarBadgeTone(telemetryMachine: self.telemetryMachine, pricingMachine: self.pricingMachine, activationState: self.activationState, hasUnpricedTurns: overrideSnapshot.hasUnpricedTurns)
            self.syncOverrideRequestIndexes(from: overrideSnapshot, resetScroll: false)
        } else {
            let initialPreset: UsageRangePreset = (preferencesController != nil) ? .today : .days7
            let baseline = overridePricingBaseline ?? .bundledOnly
            self.navigationMachine = UsageNavigationMachine(activeTab: .overview, timeWindowSelection: .preset(initialPreset))
            self.activeTimeWindowSelection = .preset(initialPreset)
            let empty = UsageAggregateSnapshot.empty(timeRange: initialPreset.equivalentTimeRange)
            self.snapshot = empty; self.heroMetrics = UsageHeroMetricSnapshot(from: empty)
            self.hasRequestsInWindow = false; self.sortedModels = []
            self.telemetryMachine = UsageTelemetryMachine(initialState: .idle)
            self.pricingMachine = PricingCatalogMachine(initialState: .idle(baseline))
            self.pricingTierReport = Self.resolveInitialTierReport(baseline: baseline)
            self.lastPricingRefreshedAt = overridePricingRefreshedAt; self.activationState = .dormant
            self.sidebarBadgeTone = Self.resolveSidebarBadgeTone(telemetryMachine: self.telemetryMachine, pricingMachine: self.pricingMachine, activationState: self.activationState, hasUnpricedTurns: false)
        }
    }

    deinit {
        directoryWatcher?.stop()
        let tasks = managedTasksLock.withLock { table -> [Task<Void, Never>] in let a = Array(table.values); table.removeAll(); return a }
        for task in tasks { task.cancel() }
    }

    private func setManagedTask(_ task: Task<Void, Never>?, for slot: ManagedTaskSlot) {
        let previous = managedTasksLock.withLock { table -> Task<Void, Never>? in
            let old = table[slot]; if let task { table[slot] = task } else { table.removeValue(forKey: slot) }; return old
        }
        if let previous, previous != task { previous.cancel() }
    }
    private func hasManagedTask(_ slot: ManagedTaskSlot) -> Bool { managedTasksLock.withLock { $0[slot] != nil } }
    private static func nextNonZeroGen(_ value: inout UInt64) -> UInt64 { value &+= 1; if value == 0 { value = 1 }; return value }

    // MARK: - Zero-Copy Request Ledger Access & Backward-Compatible Lazy Projection

    private var activeBackingRecords: [UsageRequestRecord] {
        if let prepared = preparedIndex, prepared.key == activeSnapshotKey { return prepared.index.records }
        return snapshot.requests
    }

    public var filteredRequestCount: Int { _ = requestDataRevision; return activeFilteredIndices?.count ?? activeWindowRange.count }

    public func filteredRequestIndex(at row: Int) -> Int32? {
        _ = requestDataRevision
        if let indices = activeFilteredIndices { return (row >= 0 && row < indices.count) ? indices[row] : nil }
        return (row >= 0 && row < activeWindowRange.count) ? Int32(activeWindowRange.lowerBound + row) : nil
    }

    public func filteredRequestRecord(at row: Int) -> UsageRequestRecord? {
        _ = requestDataRevision
        let records = activeBackingRecords
        let idx: Int
        if let indices = activeFilteredIndices {
            guard row >= 0, row < indices.count else { return nil }; idx = Int(indices[row])
        } else {
            guard row >= 0, row < activeWindowRange.count else { return nil }; idx = activeWindowRange.lowerBound + row
        }
        return (idx >= 0 && idx < records.count) ? records[idx] : nil
    }

    public var filteredRequests: [UsageRequestRecord] {
        let rev = requestDataRevision
        guard let indices = activeFilteredIndices else { return snapshot.requests }
        if indices.isEmpty { return [] }
        if let cached = lazyFilteredRequestsCache, cached.revision == rev { return cached.records }
        let records = activeBackingRecords
        let materialized = indices.compactMap { i -> UsageRequestRecord? in let idx = Int(i); return (idx >= 0 && idx < records.count) ? records[idx] : nil }
        lazyFilteredRequestsCache = (revision: rev, records: materialized)
        return materialized
    }

    // MARK: - Derived Projections

    public var isScanning: Bool { telemetryMachine.isScanning }
    public var isRefreshingPrices: Bool { pricingMachine.isRefreshing }
    public var isScanConfirmed: Bool { hitstopMachine.isConfirmed(.rescan) }
    public var isPricingRefreshConfirmed: Bool { hitstopMachine.isConfirmed(.refreshPrices) }
    public func isCopyConfirmed(_ target: UsageHitstopTarget) -> Bool { hitstopMachine.isConfirmed(target) }
    public var skippedBusyDatabases: Int { lastCollectionResult?.skippedBusyDatabases ?? 0 }
    public var skippedBusySummaryDBs: Int { lastCollectionResult?.skippedBusySummaryDBs ?? 0 }
    public var totalSkippedBusyDBs: Int { skippedBusyDatabases + skippedBusySummaryDBs }
    public var pricingCoverage: UsagePricingCoverageState { heroMetrics.pricingCoverage }
    public var hasUnpricedRequests: Bool { heroMetrics.unpricedRequests > 0 }
    public var isPartiallyPriced: Bool { if case .partiallyPriced = heroMetrics.pricingCoverage { return true }; return false }
    public var isAllUnpriced: Bool { heroMetrics.pricingCoverage == .completelyUnpriced }
    public var pricedRequestCount: Int { heroMetrics.pricedRequests }
    public var unpricedRequestCount: Int { heroMetrics.unpricedRequests }
    public var hasConversationMetadata: Bool { heroMetrics.hasConversationMetadata }
    public var historicalRhythm: UsageHistoricalRhythmSnapshot { snapshot.historicalRhythm }
    public var rolling5hBurnRate: UsageBurnRateState { snapshot.rolling5hBurnRate }
    public var rolling5hBurnRateDetail: UsageBurnRateDetail { snapshot.rolling5hBurnRateDetail }
    public var effectiveReferenceDate: Date { overrideReferenceDate ?? Date() }
    public var isPermissionDenied: Bool { telemetryMachine.errorKind == .permissionDenied }

    /// C6: Switches ONLY the 4 primary hero scalars and pricing coverage when a trend bucket is focused.
    public var focusedHeroMetrics: UsageHeroMetricSnapshot {
        guard let focus = focusedBucket else { return heroMetrics }
        if focus.isHourly, let b = snapshot.hourlyBuckets.first(where: { $0.hourKey == focus.bucketID }) {
            return UsageHeroMetricSnapshot(
                totalCostUSD: b.totalCostUSD, totalRequests: b.requestCount, pricedRequests: b.pricedRequestCount,
                unpricedRequests: b.unpricedRequestCount, totalTokens: b.totalTokens, totalInputTokens: b.inputTokens,
                totalOutputTokens: b.outputTokens, totalCacheReadTokens: b.cacheReadTokens, totalCacheWriteTokens: b.cacheWriteTokens,
                overallCacheHitRate: b.cacheHitRate, pricingCoverage: b.pricingCoverage, base: heroMetrics
            )
        }
        if !focus.isHourly, let b = snapshot.dailyBuckets.first(where: { $0.dayKey == focus.bucketID }) {
            return UsageHeroMetricSnapshot(
                totalCostUSD: b.totalCostUSD, totalRequests: b.requestCount, pricedRequests: b.pricedRequestCount,
                unpricedRequests: b.unpricedRequestCount, totalTokens: b.totalTokens, totalInputTokens: b.inputTokens,
                totalOutputTokens: b.outputTokens, totalCacheReadTokens: b.cacheReadTokens, totalCacheWriteTokens: b.cacheWriteTokens,
                overallCacheHitRate: b.cacheHitRate, pricingCoverage: b.pricingCoverage, base: heroMetrics
            )
        }
        return heroMetrics
    }

    private nonisolated static func resolveInitialTierReport(baseline: PricingCatalogMachine.Baseline) -> PricingTierAttemptReport {
        switch baseline { case .bundledOnly: .bundledOnly; case .remoteCached(let s, let stale): .forHydratedCache(source: s, isStale: stale) }
    }

    private func syncSidebarBadgeTone() {
        let next = Self.resolveSidebarBadgeTone(telemetryMachine: telemetryMachine, pricingMachine: pricingMachine, activationState: activationState, hasUnpricedTurns: snapshot.hasUnpricedTurns)
        if sidebarBadgeTone != next { sidebarBadgeTone = next }
    }

    private nonisolated static func resolveSidebarBadgeTone(
        telemetryMachine: UsageTelemetryMachine, pricingMachine: PricingCatalogMachine, activationState: UsageActivationState, hasUnpricedTurns: Bool
    ) -> StatusDotTone? {
        if telemetryMachine.errorKind != nil { return .red }
        if hasUnpricedTurns || pricingMachine.backoffReason != nil { return .amber }
        if telemetryMachine.snapshotPresence == .populated { return .green }
        return activationState == .dormant ? nil : .neutral
    }

    public var pricingBadgeTone: StatusDotTone {
        if pricingMachine.backoffReason != nil { return .amber }
        switch pricingMachine.baseline { case .bundledOnly: return .neutral; case .remoteCached(_, let stale): return stale ? .amber : .green }
    }

    public var isOfflineSnapshotDegraded: Bool {
        guard telemetryMachine.snapshotPresence == .populated else { return false }
        return telemetryMachine.errorKind != nil || pricingMachine.backoffReason != nil || (activationState == .active && pricingMachine.baseline == .bundledOnly)
    }

    public func offlineSnapshotBadgeText(l10n: L10n) -> String {
        lastValidSnapshotAt.map { l10n.usageOfflineSnapshotWithTime(Self.formatShortClockTime($0)) } ?? l10n.usageOfflineSnapshotLabel
    }

    public func resolvePricingNetworkPolicy() -> PricingNetworkPolicy {
        let updatePolicy = preferencesController?.preferences.updateProxyPolicy ?? .automatic
        let probeReport: AppUpdateProxyProbeReport? = if case .completed(let r, _) = proxyHub?.probeState {
            AppUpdateProxyProbeReport(socksReachable: r.socksReachable, httpOnlyDetected: r.httpOnlyDetected, httpsReachable: r.httpsReachable)
        } else { nil }
        switch AppUpdateRouteResolver.resolve(policy: updatePolicy, config: proxyHub?.config, probeCompletedReport: probeReport) {
        case .systemProxy: return .systemProxy
        case .appProxy(let cfg, let transport): return .useProxy(cfg, transport: transport == .socks5 ? .socks5 : .httpConnect)
        case .blockedFailClosed: return .blockedFailClosed
        case .needsExternalProbe: return updatePolicy == .appProxyOnly ? .blockedFailClosed : .systemProxy
        }
    }

    private func resolveEffectivePricingRoutePreflightAsync() async -> AppUpdateRoutePreflightOutcome {
        await AppUpdateRouteCoordinator.resolve(
            policyProvider: { [weak self] in await MainActor.run { self?.preferencesController?.preferences.updateProxyPolicy ?? .automatic } },
            configProvider: { [weak self] in await MainActor.run { self?.proxyHub?.config } },
            probe: { [weak self] config, timeoutMs in
                if let proxyHub = await MainActor.run(body: { self?.proxyHub }) { return await proxyHub.probeForGate(config: config, timeoutMs: timeoutMs) }
                return await ProxyHealthProbe.probe(config: config, timeoutMs: timeoutMs)
            },
            timeoutMs: 1_500
        )
    }

    private nonisolated static func pricingPolicy(from route: HTTPProxyRoute) -> PricingNetworkPolicy {
        switch route { case .direct: .direct; case .systemProxy: .systemProxy; case .appProxy(let c, let t): .useProxy(c, transport: t) }
    }

    // MARK: - Visibility, Window Activity, Auto-Refresh & FDA Auto-Recheck

    public func setVisible(_ visible: Bool) {
        let next: UsageVisibilityState = visible ? .visible : .hidden
        guard viewVisibilityState != next else { return }
        viewVisibilityState = next; syncPermissionRecheckMonitoring(); syncAutoRefreshLoop()
        if visible, enableIO, activationState == .active, telemetryMachine.errorKind == .permissionDenied, !telemetryMachine.isScanning {
            requestScan(origin: .automatic)
        }
    }
    public func setWindowActive(_ active: Bool) {
        let next: UsageWindowActivityState = active ? .active : .inactive
        guard windowActivityState != next else { return }
        windowActivityState = next; syncAutoRefreshLoop()
    }
    public func selectRefreshInterval(_ interval: UsageRefreshInterval) { if refreshInterval != interval { refreshInterval = interval } }
    public func handleExternalRefreshIntervalChanged(_ interval: UsageRefreshInterval) { if refreshInterval != interval { refreshInterval = interval } }
    public func resetTimeRangeFilter() { selectPresetRange(.all) }
    public func selectRangePreset(_ preset: UsageRangePreset) { selectPresetRange(preset) }
    public func selectPresetRange(_ preset: UsageRangePreset) { selectTimeWindow(.preset(preset)) }
    public func selectCustomDateRange(_ range: UsageCustomDateRange) { selectTimeWindow(.custom(range)) }

    public func selectTimeWindow(_ selection: UsageTimeWindowSelection) {
        if customDateDraftMachine.isOpen { customDateDraftMachine.transition(.cancel) }
        guard navigationMachine.timeWindowSelection != selection else { return }
        cancelSearchDebounceAndReset(); navigationMachine.transition(.selectTimeWindow(selection)); applySelectedTimeWindowChange()
    }

    // MARK: - Custom Date Draft FSM Actions

    private var currentMaxDayKey: String { Self.localDayKey(for: effectiveReferenceDate) }
    public func openCustomDateDraft() {
        let maxDay = currentMaxDayKey
        let defaultStart: String = switch navigationMachine.timeWindowSelection {
        case .custom(let range): range.startDay
        case .preset(let preset): preset.cutoffDate(relativeTo: effectiveReferenceDate, calendar: .current).map { Self.localDayKey(for: $0) } ?? snapshot.dailyBuckets.first?.dayKey ?? maxDay
        }
        _ = customDateDraftMachine.transition(.openFromSelection(navigationMachine.timeWindowSelection, defaultStartDay: defaultStart, defaultEndDay: maxDay, maxDay: maxDay))
    }
    public func updateCustomDateStart(_ day: String) { _ = customDateDraftMachine.transition(.updateStartDay(day, maxDay: currentMaxDayKey)) }
    public func updateCustomDateEnd(_ day: String) { _ = customDateDraftMachine.transition(.updateEndDay(day, maxDay: currentMaxDayKey)) }
    @discardableResult public func applyQuickCustomDateRange(startDay: String, endDay: String) -> Bool {
        for e in customDateDraftMachine.transition(.applyQuickRange(startDay: startDay, endDay: endDay, maxDay: currentMaxDayKey)) {
            if case .commitRange(let r) = e { selectCustomDateRange(r); return true }
        }
        return false
    }
    @discardableResult public func commitCustomDateDraft() -> Bool {
        for e in customDateDraftMachine.transition(.commit(maxDay: currentMaxDayKey)) {
            if case .commitRange(let r) = e { selectCustomDateRange(r); return true }
        }
        return false
    }
    public func cancelCustomDateDraft() { _ = customDateDraftMachine.transition(.cancel) }

    // MARK: - Explore Lens, Bucket Focus, Heatmap Drill (C3), Diagnostics & Attribution Scope Filters

    public func selectExploreLens(_ lens: UsageExploreLens) { if navigationMachine.exploreLens != lens { navigationMachine.transition(.selectExploreLens(lens)) } }
    public func selectHeatmapMetric(_ metric: UsageHeatmapMetric) {
        guard navigationMachine.heatmapMetric != metric else { return }
        navigationMachine.transition(.selectHeatmapMetric(metric)); revisionCaches.historicalRhythm = nil; bumpRowDataRevision()
    }
    public func toggleFocusedBucket(_ bucketID: String) { navigationMachine.transition(.toggleFocusedBucket(bucketID)); refreshFilteredRequests(resetScroll: true); bumpRowDataRevision() }
    public func clearFocusedBucket() {
        guard navigationMachine.focusedBucketID != nil else { return }
        navigationMachine.transition(.clearFocusedBucket); refreshFilteredRequests(resetScroll: true); bumpRowDataRevision()
    }
    public func drillIntoHeatmapCell(_ filter: UsageHeatmapDrillFilter) {
        let switchedWindow = resolveHeatmapDrillTargetWindow(for: filter)
        if switchedWindow != nil {
            if customDateDraftMachine.isOpen { customDateDraftMachine.transition(.cancel) }
            cancelSearchDebounceAndReset()
        }
        navigationMachine.transition(.drillIntoHeatmapCell(filter, timeWindow: switchedWindow))
        if switchedWindow != nil { applySelectedTimeWindowChange() }
        else { refreshFilteredRequests(resetScroll: true); bumpRowDataRevision() }
    }
    public func clearHeatmapDrillFilter() {
        guard navigationMachine.heatmapDrillState.isActive else { return }
        navigationMachine.transition(.clearHeatmapDrillFilter); refreshFilteredRequests(resetScroll: true); bumpRowDataRevision()
    }
    public func returnFromHeatmapDrill() {
        guard navigationMachine.heatmapDrillState.isActive else { return }
        navigationMachine.transition(.returnFromHeatmapDrill); refreshFilteredRequests(resetScroll: true); bumpRowDataRevision()
    }

    private func resolveHeatmapDrillTargetWindow(for filter: UsageHeatmapDrillFilter) -> UsageTimeWindowSelection? {
        let currentSelection = navigationMachine.timeWindowSelection
        if case .preset(.all) = currentSelection { return nil }
        let hasMatches: Bool = if let prepared = preparedIndex, prepared.key == activeSnapshotKey {
            !prepared.index.filterAndSortRequestIndices(in: activeWindowRange, calendar: .current, heatmapDrillFilter: filter).isEmpty
        } else {
            !UsageAggregator.filterAndSortRequests(snapshot.requests, assumePreSortedByTimeDescending: true, heatmapDrillFilter: filter, calendar: .current).isEmpty
        }
        if hasMatches { return nil }
        switch filter {
        case .calendarDay(let dayKey):
            guard let targetRange = UsageCustomDateRange.singleDay(dayKey) else { return nil }
            let targetSelection = UsageTimeWindowSelection.custom(targetRange)
            return currentSelection == targetSelection ? nil : targetSelection
        case .weekdayHourPair: return .preset(.all)
        }
    }

    public func selectRequestDiagnosticFilter(_ filter: UsageRequestDiagnosticFilter) {
        guard navigationMachine.requestDiagnosticFilter != filter else { return }
        navigationMachine.transition(.selectRequestDiagnosticFilter(filter)); refreshFilteredRequests(resetScroll: true)
    }
    public func drillIntoDiagnosticRequests(_ filter: UsageRequestDiagnosticFilter) {
        let changed = (navigationMachine.requestDiagnosticFilter != filter)
        navigationMachine.transition(.drillIntoDiagnosticRequests(filter))
        if changed { refreshFilteredRequests(resetScroll: true) }
        else if case .deferred(let r) = requestQueryState { refreshFilteredRequests(resetScroll: r, clearStaleOnAsyncStart: true) }
        else { requestScrollToTopToken &+= 1 }
    }
    public func selectRequestAttributionFilter(_ filter: UsageRequestAttributionFilter?) {
        guard navigationMachine.requestAttributionFilter != filter else { return }
        navigationMachine.transition(.selectRequestAttributionFilter(filter)); refreshFilteredRequests(resetScroll: true)
    }
    public func drillIntoAttributionRequests(_ filter: UsageRequestAttributionFilter) {
        let changed = (navigationMachine.requestAttributionFilter != filter)
        navigationMachine.transition(.drillIntoAttributionRequests(filter))
        if changed { refreshFilteredRequests(resetScroll: true) }
        else if case .deferred(let r) = requestQueryState { refreshFilteredRequests(resetScroll: r, clearStaleOnAsyncStart: true) }
        else { requestScrollToTopToken &+= 1 }
    }

    public func activeScopeChips(l10n: L10n) -> [UsageScopeFilterChipSnapshot] {
        var chips: [UsageScopeFilterChipSnapshot] = []
        if let bucketID = navigationMachine.focusedBucketID {
            let label: String
            if bucketID.count >= 13, let tIdx = bucketID.firstIndex(of: "T") {
                let h = Int(bucketID[bucketID.index(after: tIdx)...]) ?? 0
                let span = "\(Self.twoDigitString(h)):00–\(Self.twoDigitString((h + 1) % 24)):00"
                label = (navigationMachine.customDateRange?.dayCount ?? 0) > 1 ? "\(bucketID[..<tIdx]) \(span)" : span
            } else { label = bucketID }
            chips.append(UsageScopeFilterChipSnapshot(id: "bucket:\(bucketID)", label: l10n.usageScopeChipFormatted(prefix: l10n.usageScopeChipPrefixFocus, value: label), kind: .focusedBucket(id: bucketID)))
        }
        if let drill = navigationMachine.heatmapDrillFilter {
            let v = l10n.usageHeatmapDrillChipLabel(drill)
            chips.append(UsageScopeFilterChipSnapshot(id: "heatmap:\(v)", label: l10n.usageScopeChipFormatted(prefix: l10n.usageScopeChipPrefixRhythm, value: v), kind: .heatmapDrill(drill)))
        }
        if let wsName = selectedWorkspaceFilterDisplayName(l10n: l10n), let wsID = navigationMachine.workspaceFilter.workspaceID {
            chips.append(UsageScopeFilterChipSnapshot(id: "workspace:\(wsID)", label: l10n.usageScopeChipFormatted(prefix: l10n.usageScopeChipPrefixProject, value: wsName), kind: .workspace(id: wsID)))
        }
        if let attr = navigationMachine.requestAttributionFilter {
            let (prefix, val): (String, String) = switch attr {
            case .modelFamily(let famID): (l10n.usageScopeChipPrefixModel, availableRequestModels.first(where: { $0.canonicalFamilyID == famID })?.displayName ?? snapshot.models.first(where: { $0.canonicalFamilyID == famID })?.displayName ?? famID)
            case .effortTier(let tier): (l10n.usageScopeChipPrefixEffort, l10n.usageEffortTierLabel(tier))
            case .clientSurface(let s): (l10n.usageScopeChipPrefixClient, l10n.usageClientSurfaceLabel(s))
            }
            chips.append(UsageScopeFilterChipSnapshot(id: "attribution:\(val)", label: l10n.usageScopeChipFormatted(prefix: prefix, value: val), kind: .attribution(attr)))
        }
        if navigationMachine.requestDiagnosticFilter != .all {
            let diag = navigationMachine.requestDiagnosticFilter
            chips.append(UsageScopeFilterChipSnapshot(id: "diagnostic:\(diag.rawValue)", label: l10n.usageScopeChipFormatted(prefix: l10n.usageScopeChipPrefixDiagnostic, value: l10n.usageRequestDiagnosticFilterLabel(diag)), kind: .diagnostic(diag)))
        }
        return chips
    }

    public func removeScopeChip(_ kind: UsageScopeFilterChipKind) {
        switch kind {
        case .focusedBucket: clearFocusedBucket(); case .heatmapDrill: clearHeatmapDrillFilter()
        case .workspace: clearWorkspaceFilter(); case .attribution: selectRequestAttributionFilter(nil); case .diagnostic: selectRequestDiagnosticFilter(.all)
        }
    }

    public func resetAllFilters() {
        let hadScope = navigationMachine.hasActiveScopeFilters, hadBucket = navigationMachine.focusedBucketID != nil
        let hadSearch = !searchMachine.isIdle, hadLegacy = (selectedRequestModelFilter != nil) || (requestTimingFilter != .all)
        navigationMachine.transition(.resetAllFilters)
        selectedRequestModelFilter = nil; requestTimingFilter = .all; cancelSearchDebounceAndReset()
        if hadBucket { bumpRowDataRevision() }
        if hadScope || hadSearch || hadLegacy { refreshFilteredRequests(resetScroll: true) }
    }

    @discardableResult public func handleEscape() -> Bool {
        if customDateDraftMachine.isOpen { cancelCustomDateDraft(); return true }
        let prev = navigationMachine; navigationMachine.transition(.handleEscape)
        guard navigationMachine != prev else { return false }
        if prev.focusedBucketID != navigationMachine.focusedBucketID { bumpRowDataRevision() }
        if prev.hasActiveScopeFilters != navigationMachine.hasActiveScopeFilters || prev.heatmapDrillFilter != navigationMachine.heatmapDrillFilter
            || prev.focusedBucketID != navigationMachine.focusedBucketID || prev.requestAttributionFilter != navigationMachine.requestAttributionFilter
            || prev.requestDiagnosticFilter != navigationMachine.requestDiagnosticFilter {
            refreshFilteredRequests(resetScroll: true)
        }
        return true
    }

    @discardableResult public func handleTabShortcut(_ keyNumber: Int) -> Bool {
        let prev = navigationMachine; navigationMachine.transition(.handleTabShortcut(keyNumber))
        guard navigationMachine != prev else { return false }
        if navigationMachine.activeTab == .requests, case .deferred(let r) = requestQueryState { refreshFilteredRequests(resetScroll: r, clearStaleOnAsyncStart: true) }
        return true
    }

    // MARK: - 150ms Linearized Debounced Search & View Actions

    public func updateRequestSearchQuery(_ rawQuery: String) { applySearchEffects(searchMachine.transition(.queryChanged(rawQuery))) }
    public func submitRequestSearchImmediately(_ rawQuery: String) { applySearchEffects(searchMachine.transition(.submitImmediate(rawQuery))) }
    public func clearRequestSearch() { applySearchEffects(searchMachine.transition(.clear)) }
    private func cancelSearchDebounceAndReset() { setManagedTask(nil, for: .searchDebounce); _ = searchMachine.transition(.reset) }

    private func applySearchEffects(_ effects: [UsageDebouncedSearchMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .none: break
            case .cancelDebounce: setManagedTask(nil, for: .searchDebounce)
            case .scheduleDebounce(_, let gen, let delayMs):
                setManagedTask(Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(delayMs)) } catch { return }
                    guard !Task.isCancelled, let self else { return }
                    self.setManagedTask(nil, for: .searchDebounce)
                    self.applySearchEffects(self.searchMachine.transition(.debounceFired(generation: gen)))
                }, for: .searchDebounce)
            case .cancelApply: cancelPendingRequestFilter()
            case .beginApply(_, let gen): refreshFilteredRequests(resetScroll: true, searchGeneration: gen)
            case .clearAppliedQuery: refreshFilteredRequests(resetScroll: true)
            }
        }
    }

    public func selectOverviewMetric(_ metric: UsageOverviewMetric) { if activeOverviewMetric != metric { activeOverviewMetric = metric } }
    public func selectTrendChartStyle(_ style: UsageTrendChartStyle) { if trendChartStyle != style { trendChartStyle = style } }
    public var inspectedRequest: UsageRequestRecord? { inspectedRequestKey.flatMap { lookupRequestInActiveWindow(for: $0) } }
    public var hasActiveRequestFilters: Bool { selectedRequestModelFilter != nil || requestTimingFilter != .all || navigationMachine.hasActiveScopeFilters || !searchMachine.activeQuery.isEmpty }
    public func selectActiveTab(_ tab: UsageViewTab) { if activeTab != tab { activeTab = tab } }
    public func selectRequestSortKey(_ key: UsageRequestSortKey) { if requestSortKey != key { requestSortKey = key } }
    public func selectRequestModelFilter(_ canonicalFamilyID: String?) { if selectedRequestModelFilter != canonicalFamilyID { selectedRequestModelFilter = canonicalFamilyID } }
    public func toggleTimedOnlyFilter() { requestTimingFilter = (requestTimingFilter == .all) ? .timedOnly : .all }

    public func resetRequestFilters() {
        let hadBucket = navigationMachine.focusedBucketID != nil
        navigationMachine.transition(.resetAllFilters)
        selectedRequestModelFilter = nil; requestTimingFilter = .all
        if !searchMachine.isIdle { cancelSearchDebounceAndReset() }
        if hadBucket { bumpRowDataRevision() }
        refreshFilteredRequests(resetScroll: true)
    }

    public func inspectRequests(forModelFamilyID canonicalFamilyID: String) {
        let filterChanged = (selectedRequestModelFilter != canonicalFamilyID), needsTabSwitch = (activeTab != .requests)
        if filterChanged {
            selectedRequestModelFilter = canonicalFamilyID; if needsTabSwitch { activeTab = .requests }
        } else if needsTabSwitch {
            if case .deferred = requestQueryState { requestQueryState = .deferred(resetScroll: true); activeTab = .requests }
            else { activeTab = .requests; requestScrollToTopToken &+= 1 }
        } else { requestScrollToTopToken &+= 1 }
    }

    public func selectRequestRow(_ key: TurnKey?) { selectedRequestKey = key }
    public func inspectRequest(_ key: TurnKey) { selectedRequestKey = key; navigationMachine.transition(.pushRequestDetail(turnKey: key)) }
    public func pushRequestDetail(_ key: TurnKey) { inspectRequest(key) }
    public func dismissRequestDetail() { if case .requestDetail = navigationMachine.detailRoute { navigationMachine.transition(.popDetail) } }

    public var inspectedSession: UsageSessionTreeSummary? {
        navigationMachine.detailRoute.sessionID.flatMap { id in snapshot.sessionTrees.first { $0.rootConversationID == id } }
    }
    public func inspectSession(_ rootConversationID: String) { navigationMachine.transition(.pushSessionDetail(rootConversationID: rootConversationID)) }
    public func pushSessionDetail(_ rootConversationID: String) { inspectSession(rootConversationID) }
    public func popDetail() { navigationMachine.transition(.popDetail) }
    public func dismissInspection() { navigationMachine.transition(.popDetail) }
    public func selectDetailActorFilter(_ actorID: String?) { navigationMachine.transition(.selectDetailActorFilter(actorID)) }
    public func selectDetailTopStepSort(_ sort: UsageSessionTopStepSort) { navigationMachine.transition(.selectDetailTopStepSort(sort)) }
    public func toggleDetailExpandedStep(_ stepID: String) { navigationMachine.transition(.toggleDetailExpandedStep(stepID)) }
    public func toggleSessionExpanded(_ rootConversationID: String) { navigationMachine.transition(.toggleSessionExpanded(rootConversationID: rootConversationID)) }

    public func copySessionID(_ sessionID: String, l10n: L10n) { copyWithToast(sessionID, target: .copySessionID, message: l10n.usageSessionSheetIDCopied) }

    public func copySessionSummary(_ session: UsageSessionTreeSummary, l10n: L10n) {
        let hasP = heroMetrics.hasPricedData
        let amp = (heroMetrics.hasConversationMetadata && session.subagentCount > 0) ? Self.formatAmplification(session.subagentAmplificationRatio) : "—"
        let text = [
            "Session: \(session.title) (\(session.rootConversationID))",
            "Project: \(session.workspacePath ?? l10n.usageWorkspaceUnassigned) | Model: \(session.primaryModelName) | Client: \(l10n.usageClientSurfaceLabel(session.clientSurface))",
            "Cost: \(hasP ? Self.formatCostUSD(session.totalCostUSD) : "—") (Main \(hasP ? Self.formatCostUSD(session.rootCostUSD) : "—") / Subagents \(hasP ? Self.formatCostUSD(session.subagentCostUSD) : "—"), Amp \(amp))",
            "Requests: \(session.requestCount) | Tokens: \(Self.formatCCSwitchTokens(session.totalTokens)) | Max Prompt: \(Self.formatCompactTokens(session.maxPromptTokens)) | Cache Hit: \(Self.formatCCSwitchHitRate(session.cacheHitRate))"
        ].joined(separator: "\n")
        copyWithToast(text, target: .copySessionSummary, message: l10n.usageSessionSheetSummaryCopied)
    }

    public func copySessionStepSummary(_ step: UsageSessionStepPoint, l10n: L10n) {
        let role = step.isSubagent ? (step.agentName ?? l10n.usageSessionSheetSubagentCost) : l10n.usageSessionSheetMainAgentLabel
        let text = "#\(step.stepIndex) [\(role)] Prompt \(Self.formatCompactTokens(step.totalPromptTokens)) · Out \(Self.formatCompactTokens(step.outputTokens)) · \(heroMetrics.hasPricedData ? Self.formatCostUSD(step.costUSD) : "—") · Cache \(Self.formatWholePercent(step.cacheHitRate)) · \(step.modelDisplayName)\(step.usedAboveThreshold ? " [>200K]" : "")"
        copyWithToast(text, target: .copyStepSummary, message: l10n.usageSessionSheetStepCopied)
    }

    public func selectAttributionLens(_ lens: UsageAttributionLens) { if navigationMachine.attributionLens != lens { navigationMachine.transition(.selectAttributionLens(lens)) } }
    public func selectActivityViewMode(_ mode: UsageActivityViewMode) { if navigationMachine.activityViewMode != mode { navigationMachine.transition(.selectActivityViewMode(mode)) } }
    public func copyActivityCellSummary(_ summary: String, l10n: L10n) { copyWithToast(summary, target: .copyActivityCell, message: l10n.usageActivityCellCopied) }
    public func triggerCopyConfirmation(_ target: UsageHitstopTarget) { applyHitstopEffects(hitstopMachine.transition(.trigger(target))) }

    private func copyWithToast(_ text: String, target: UsageHitstopTarget, message: String) {
        copyToPasteboard(text); triggerCopyConfirmation(target); _ = HimalayaToastCenter.shared.show(message, tone: .success)
    }

    // MARK: - Structured CSV / JSON Export & Cached Attribution/Heatmap/Session Builders

    public func promptAndExportUsageData(scope: UsageExportScope, format: UsageExportFormat, l10n: L10n) {
        guard !exportMachine.isRunning else { return }
        let panel = NSSavePanel(); panel.canCreateDirectories = true; panel.isExtensionHidden = false
        let slug: String = switch navigationMachine.timeWindowSelection {
        case .preset(.today): "today"; case .preset(.last24h): "24h"; case .preset(.days7): "7d"
        case .preset(.days14): "14d"; case .preset(.days30): "30d"; case .preset(.all): "all"
        case .custom(let r): "\(r.startDay)_\(r.endDay)"
        }
        panel.nameFieldStringValue = "himalaya-usage-\(scope.rawValue)-\(slug)-\(Self.formatCompactUTCDateStamp(effectiveReferenceDate)).\(format.fileExtension)"
        panel.allowedContentTypes = format == .csv ? [.commaSeparatedText] : [.json]
        guard panel.runModal() == .OK, let destinationURL = panel.url else { return }
        exportUsageData(scope: scope, format: format, to: destinationURL, l10n: l10n)
    }

    @discardableResult
    public func exportUsageData(
        scope: UsageExportScope, format: UsageExportFormat, to destinationURL: URL,
        l10n: L10n, toastCenter: HimalayaToastCenter = .shared
    ) -> Bool {
        var activeGen: UInt64?
        for e in exportMachine.transition(.start(scope: scope, format: format)) { if case .beginExport(let g, _, _) = e { activeGen = g } }
        guard let generation = activeGen else { return false }
        let activeSnapshot = snapshot
        let exportTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let doc = try UsageExporter.export(snapshot: activeSnapshot, scope: scope, format: format)
                guard !Task.isCancelled else {
                    await MainActor.run { [weak self] in _ = self?.exportMachine.transition(.cancel(generation: generation)); self?.setManagedTask(nil, for: .export) }
                    return
                }
                try AtomicFileStore.writeAtomically(doc.data, to: destinationURL, permissions: 0o644)
                let filename = destinationURL.lastPathComponent, rowCount = doc.rowCount
                await MainActor.run { [weak self] in
                    guard let self, self.exportMachine.phase.activeGeneration == generation else { return }
                    _ = self.exportMachine.transition(.finish(generation: generation)); self.setManagedTask(nil, for: .export)
                    _ = toastCenter.show(l10n.usageExportSuccessToast(filename: filename, rows: rowCount), tone: .success)
                }
            } catch {
                let detail = error.localizedDescription
                await MainActor.run { [weak self] in
                    guard let self, self.exportMachine.phase.activeGeneration == generation else { return }
                    _ = self.exportMachine.transition(.fail(generation: generation)); self.setManagedTask(nil, for: .export)
                    _ = toastCenter.show(l10n.usageExportFailureToast(detail), tone: .error)
                }
            }
        }
        setManagedTask(exportTask, for: .export); return true
    }

    public func cancelActiveExport() {
        guard let gen = exportMachine.phase.activeGeneration else { return }
        _ = exportMachine.transition(.cancel(generation: gen)); setManagedTask(nil, for: .export)
    }

    private nonisolated static func signedSavings(_ value: Decimal, hasPricedData: Bool) -> (text: String, tone: UsageSignedValueTone) {
        let text = formatSignedCostUSD(value, hasPricedData: hasPricedData, includeNegativeSign: true)
        guard hasPricedData else { return (text, .unavailable) }
        return value > .zero ? (text, .positive) : (value < .zero ? (text, .negative) : (text, .neutral))
    }

    public func effortRowSnapshots(l10n: L10n) -> [UsageEffortRowSnapshot] {
        if let c = revisionCaches.effortRows, c.revision == rowDataRevision, c.language == l10n.lang { return c.rows }
        let hasPriced = heroMetrics.hasPricedData
        let rows = snapshot.effortTiers.enumerated().map { idx, item -> UsageEffortRowSnapshot in
            let rp = hasPriced && item.hasPricedTurns, thinkText = Self.formatWholePercent(item.thinkingShareOfOutput)
            let sav = Self.signedSavings(item.cacheNetSavingsUSD, hasPricedData: rp), reqText = Self.formatExactInteger(Int64(item.requestCount))
            let avgTok = item.requestCount > 0 ? item.totalTokens / Int64(item.requestCount) : 0
            return UsageEffortRowSnapshot(
                tier: item.tier, displayTitle: l10n.usageEffortTierLabel(item.tier), requestCountText: reqText,
                costText: rp ? Self.formatCostUSD(item.estimatedCostUSD) : "—", sharePctText: Self.formatWholePercent(rp ? item.costShare : item.tokenShare),
                thinkingShareText: thinkText, savingsText: sav.text,
                helpText: l10n.usageEffortRowHelp(requests: reqText, avgTokens: Self.formatCompactTokens(avgTok), thinkingPct: thinkText),
                clampedShare: min(max(rp ? item.costShare : item.tokenShare, 0.0), 1.0),
                thinkingReportedRequestCount: max(0, item.thinkingReportedRequestCount), savingsTone: sav.tone, showTopDivider: idx > 0
            )
        }
        revisionCaches.effortRows = (rowDataRevision, l10n.lang, rows); return rows
    }

    public func clientSurfaceRowSnapshots(l10n: L10n) -> [UsageClientSurfaceRowSnapshot] {
        if let c = revisionCaches.clientSurfaceRows, c.revision == rowDataRevision, c.language == l10n.lang { return c.rows }
        let hasPriced = heroMetrics.hasPricedData
        let rows = snapshot.clientSurfaces.enumerated().map { idx, item -> UsageClientSurfaceRowSnapshot in
            let rp = hasPriced && item.hasPricedTurns, costShareText = rp ? Self.formatWholePercent(item.costShare) : "—"
            let tokShareText = Self.formatWholePercent(item.tokenShare), sav = Self.signedSavings(item.cacheNetSavingsUSD, hasPricedData: rp)
            let reqText = Self.formatExactInteger(Int64(item.requestCount))
            return UsageClientSurfaceRowSnapshot(
                surface: item.surface, displayTitle: l10n.usageClientSurfaceLabel(item.surface), requestCountText: reqText,
                sessionCountText: Self.formatExactInteger(Int64(item.sessionCount)), costText: rp ? Self.formatCostUSD(item.estimatedCostUSD) : "—",
                sharePctText: rp ? costShareText : tokShareText, savingsText: sav.text,
                helpText: l10n.usageClientRowHelp(requests: reqText, tokenShare: tokShareText, costShare: costShareText),
                isUnknown: item.surface == .unknown, showTopDivider: idx > 0, subagentCount: max(0, item.subagentCount),
                clampedShare: min(max(rp ? item.costShare : item.tokenShare, 0.0), 1.0), savingsTone: sav.tone
            )
        }
        revisionCaches.clientSurfaceRows = (rowDataRevision, l10n.lang, rows); return rows
    }

    private nonisolated static func formatHeatmapDetail(tokens: Int64, cost: Decimal, reqs: Int, share: Double, showCost: Bool, l10n: L10n) -> String {
        "\(formatCompactTokens(tokens)) tok · \(showCost ? formatCostUSD(cost) : "—") · \(formatExactInteger(Int64(reqs))) \(l10n.usageRequestsShort) · \(l10n.usageActivityShareOfPeak(formatWholePercent(share)))"
    }

    public func activityHeatmapSnapshot(l10n: L10n) -> UsageActivityHeatmapViewSnapshot {
        if let c = revisionCaches.activityHeatmap, c.revision == rowDataRevision, c.language == l10n.lang { return c.snapshot }
        let hasPriced = heroMetrics.hasPricedData, matrix = snapshot.activityMatrix, calendar = snapshot.calendarHeatmap
        struct GridInput {
            let id: String; let col, row, reqs, gi: Int; let st: UsageHeatmapCellState
            let tok: Int64; let cost: Decimal; let title: String
        }
        func buildGrid(inputs: [GridInput], size: Int, maxTok: Int64)
            -> (out: [UsageHeatmapGridCoord], empty: [UsageHeatmapGridCoord], b1: [UsageHeatmapGridCoord], b2: [UsageHeatmapGridCoord], b3: [UsageHeatmapGridCoord], b4: [UsageHeatmapGridCoord], byID: [String: UsageActivityCellReadout], grid: [UsageActivityCellReadout?]) {
            var out: [UsageHeatmapGridCoord] = [], empty: [UsageHeatmapGridCoord] = [], b1: [UsageHeatmapGridCoord] = [], b2: [UsageHeatmapGridCoord] = [], b3: [UsageHeatmapGridCoord] = [], b4: [UsageHeatmapGridCoord] = []
            var byID: [String: UsageActivityCellReadout] = [:]; byID.reserveCapacity(size)
            var grid = Array<UsageActivityCellReadout?>(repeating: nil, count: size); let denom = Double(max(Int64(1), maxTok))
            for c in inputs {
                let coord = UsageHeatmapGridCoord(col: c.col, row: c.row); let isOut: Bool, isAct: Bool
                switch c.st {
                case .outsideWindow: out.append(coord); isOut = true; isAct = false
                case .empty: empty.append(coord); isOut = false; isAct = false
                case .active(let b): isOut = false; isAct = true; switch b { case 1: b1.append(coord); case 2: b2.append(coord); case 3: b3.append(coord); default: b4.append(coord) }
                }
                let detail = isOut ? l10n.usageActivityOutsideWindowNote : (!isAct ? l10n.usageActivityNoRequestsInSlot : Self.formatHeatmapDetail(tokens: c.tok, cost: c.cost, reqs: c.reqs, share: Double(c.tok) / denom, showCost: hasPriced, l10n: l10n))
                let r = UsageActivityCellReadout(id: c.id, primaryTitle: c.title, detailLine: detail, copySummary: "\(c.title) — \(detail)", col: c.col, row: c.row, isActive: isAct, isOutsideWindow: isOut)
                byID[c.id] = r; if c.gi >= 0, c.gi < size { grid[c.gi] = r }
            }
            return (out, empty, b1, b2, b3, b4, byID, grid)
        }
        var peakTitle: String?
        let mInputs = matrix.cells.map { cell -> GridInput in
            let hs = "\(Self.twoDigitString(cell.hour)):00", he = "\(Self.twoDigitString((cell.hour + 1) % 24)):00", w = l10n.usageActivityWeekdayFull(cell.weekdayIndex)
            if cell.id == matrix.peakCellID { peakTitle = "\(w) \(hs)" }
            let gi = (cell.weekdayIndex >= 0 && cell.weekdayIndex < 7 && cell.hour >= 0 && cell.hour < 24) ? (cell.weekdayIndex * 24 + cell.hour) : -1
            return GridInput(id: cell.id, col: cell.hour, row: cell.weekdayIndex, reqs: cell.requestCount, gi: gi, st: cell.state, tok: cell.totalTokens, cost: cell.estimatedCostUSD, title: "\(w) \(hs)–\(he)")
        }
        let m = buildGrid(inputs: mInputs, size: 168, maxTok: matrix.maxCellTokens)
        let cw = UsageActivityHeatmapViewSnapshot.calendarWeekCount
        let calInputs = calendar.cells.map { cell -> GridInput in
            let gi = (cell.weekIndex >= 0 && cell.weekIndex < cw && cell.weekdayIndex >= 0 && cell.weekdayIndex < 7) ? (cell.weekIndex * 7 + cell.weekdayIndex) : -1
            return GridInput(id: cell.id, col: cell.weekIndex, row: cell.weekdayIndex, reqs: cell.requestCount, gi: gi, st: cell.state, tok: cell.totalTokens, cost: cell.estimatedCostUSD, title: "\(cell.id) · \(l10n.usageActivityWeekdayFull(cell.weekdayIndex))")
        }
        let cal = buildGrid(inputs: calInputs, size: cw * 7, maxTok: calendar.maxDayTokens)
        let built = UsageActivityHeatmapViewSnapshot(
            matrixOutside: m.out, matrixEmpty: m.empty, matrixBucket1: m.b1, matrixBucket2: m.b2, matrixBucket3: m.b3, matrixBucket4: m.b4,
            matrixReadoutsByID: m.byID, matrixReadoutGrid: m.grid, matrixActiveCount: matrix.activeCellCount,
            matrixSummaryText: peakTitle.map { l10n.usageActivityMatrixSummary(activeCells: matrix.activeCellCount, peakLabel: $0) },
            calendarOutside: cal.out, calendarEmpty: cal.empty, calendarBucket1: cal.b1, calendarBucket2: cal.b2, calendarBucket3: cal.b3, calendarBucket4: cal.b4,
            calendarReadoutsByID: cal.byID, calendarReadoutGrid: cal.grid, calendarActiveDays: calendar.activeDayCount,
            calendarSummaryText: l10n.usageActivityCalendarSummary(activeDays: calendar.activeDayCount, streak: calendar.currentStreakDays, longest: calendar.longestStreakDays),
            calendarStartLabel: calendar.cells.first.map { String($0.id.dropFirst(5)) } ?? "",
            calendarMidLabel: calendar.cells.indices.contains(calendar.cells.count / 2) ? String(calendar.cells[calendar.cells.count / 2].id.dropFirst(5)) : "",
            calendarEndLabel: (calendar.referenceDayID ?? calendar.cells.last?.id).map { String($0.dropFirst(5)) } ?? "",
            burnRateState: snapshot.rolling5hBurnRate, hasPricedData: hasPriced, hasAnyTimestampedData: matrix.timestampedTurnCount > 0 || calendar.activeDayCount > 0
        )
        revisionCaches.activityHeatmap = (rowDataRevision, l10n.lang, built); return built
    }

    public func historicalRhythmSnapshot(metric: UsageHeatmapMetric? = nil, l10n: L10n) -> UsageHistoricalRhythmViewSnapshot {
        let targetMetric = metric ?? navigationMachine.heatmapMetric
        if let c = revisionCaches.historicalRhythm, c.revision == rowDataRevision, c.metric == targetMetric, c.language == l10n.lang { return c.snapshot }
        let rhythm = snapshot.historicalRhythm
        let hasPriced = heroMetrics.hasPricedData || rhythm.maxDayCostUSD12Weeks > .zero || rhythm.maxPairCostUSD > .zero

        struct RhythmInput {
            let id: String; let col, row, reqs, priced, unpriced, bucket, gi: Int
            let unpricedOnly, inWin: Bool; let tok: Int64; let cost: Decimal; let drill: UsageHeatmapDrillFilter; let title: String
        }
        func buildGrid(inputs: [RhythmInput], size: Int, maxTok: Int64, maxCost: Decimal)
            -> (empty: [UsageHeatmapGridCoord], out: [UsageHeatmapGridCoord], b1: [UsageHeatmapGridCoord], b2: [UsageHeatmapGridCoord], b3: [UsageHeatmapGridCoord], b4: [UsageHeatmapGridCoord], amber: [UsageHeatmapGridCoord], pAmber: [UsageHeatmapGridCoord], uCounts: [String: Int], byID: [String: UsageHistoricalRhythmCellReadout], grid: [UsageHistoricalRhythmCellReadout?], active: Int) {
            var empty: [UsageHeatmapGridCoord] = [], out: [UsageHeatmapGridCoord] = [], b1: [UsageHeatmapGridCoord] = [], b2: [UsageHeatmapGridCoord] = [], b3: [UsageHeatmapGridCoord] = [], b4: [UsageHeatmapGridCoord] = []
            var amber: [UsageHeatmapGridCoord] = [], pAmber: [UsageHeatmapGridCoord] = [], uCounts: [String: Int] = [:], byID: [String: UsageHistoricalRhythmCellReadout] = [:]
            byID.reserveCapacity(size); var grid = Array<UsageHistoricalRhythmCellReadout?>(repeating: nil, count: size)
            let tokD = Double(max(Int64(1), maxTok)), maxCostD = Self.decimalToDouble(maxCost); var active = 0
            for c in inputs {
                let coord = UsageHeatmapGridCoord(col: c.col, row: c.row), isAct = c.reqs > 0
                if isAct { active += 1 }
                if c.unpriced > 0 { uCounts[c.id] = c.unpriced; if !c.unpricedOnly { pAmber.append(coord) } }
                if !isAct { if c.inWin { empty.append(coord) } else { out.append(coord) } }
                else if targetMetric == .cost && c.unpricedOnly { amber.append(coord) }
                else { switch c.bucket { case 1: b1.append(coord); case 2: b2.append(coord); case 3: b3.append(coord); case 4: b4.append(coord); default: if c.inWin { empty.append(coord) } else { out.append(coord) } } }
                let detail = !isAct ? l10n.usageActivityNoRequestsInSlot : Self.formatHeatmapDetail(
                    tokens: c.tok, cost: c.cost, reqs: c.reqs,
                    share: targetMetric == .tokens ? Double(c.tok) / tokD : ((c.priced > 0 && maxCostD > 0) ? Self.decimalToDouble(c.cost) / maxCostD : 0.0),
                    showCost: c.priced > 0, l10n: l10n
                )
                let r = UsageHistoricalRhythmCellReadout(id: c.id, primaryTitle: c.title, detailLine: detail, copySummary: "\(c.title) — \(detail)", col: c.col, row: c.row, isActive: isAct, isInSelectedWindow: c.inWin, isUnpricedOnly: c.unpricedOnly, drillFilter: c.drill)
                byID[c.id] = r; if c.gi >= 0, c.gi < size { grid[c.gi] = r }
            }
            return (empty, out, b1, b2, b3, b4, amber, pAmber, uCounts, byID, grid, active)
        }
        var peakTitle: String?
        let mInputs = rhythm.weekdayHourPairs.map { cell -> RhythmInput in
            let col = cell.hourPairStart / 2, hs = "\(Self.twoDigitString(cell.hourPairStart)):00", he = "\(Self.twoDigitString((cell.hourPairStart + 2) % 24)):00", w = l10n.usageActivityWeekdayFull(cell.weekdayIndex)
            if cell.id == rhythm.peakPairID { peakTitle = "\(w) \(hs)" }
            let gi = (cell.weekdayIndex >= 0 && cell.weekdayIndex < 7 && col >= 0 && col < 12) ? (cell.weekdayIndex * 12 + col) : -1
            return RhythmInput(id: cell.id, col: col, row: cell.weekdayIndex, reqs: cell.requestCount, priced: cell.pricedRequestCount, unpriced: cell.unpricedRequestCount, bucket: cell.intensityBucket(for: targetMetric), gi: gi, unpricedOnly: cell.isUnpricedOnly, inWin: cell.inSelectedWindow, tok: cell.totalTokens, cost: cell.estimatedCostUSD, drill: cell.drillFilter, title: "\(w) \(hs)–\(he)")
        }
        let m = buildGrid(inputs: mInputs, size: UsageHistoricalRhythmSnapshot.pairMatrixCellCount, maxTok: rhythm.maxPairTokens, maxCost: rhythm.maxPairCostUSD)
        let cw = UsageHistoricalRhythmViewSnapshot.calendarWeekCount
        let calInputs = rhythm.calendar12Weeks.map { cell -> RhythmInput in
            let gi = (cell.weekIndex >= 0 && cell.weekIndex < cw && cell.weekdayIndex >= 0 && cell.weekdayIndex < 7) ? (cell.weekIndex * 7 + cell.weekdayIndex) : -1
            return RhythmInput(id: cell.id, col: cell.weekIndex, row: cell.weekdayIndex, reqs: cell.requestCount, priced: cell.pricedRequestCount, unpriced: cell.unpricedRequestCount, bucket: cell.intensityBucket(for: targetMetric), gi: gi, unpricedOnly: cell.isUnpricedOnly, inWin: cell.inSelectedWindow, tok: cell.totalTokens, cost: cell.estimatedCostUSD, drill: cell.drillFilter, title: "\(cell.id) · \(l10n.usageActivityWeekdayFull(cell.weekdayIndex))")
        }
        let cal = buildGrid(inputs: calInputs, size: cw * 7, maxTok: rhythm.maxDayTokens12Weeks, maxCost: rhythm.maxDayCostUSD12Weeks)
        let built = UsageHistoricalRhythmViewSnapshot(
            metric: targetMetric, matrixEmpty: m.empty, matrixOutsideWindowEmpty: m.out,
            matrixBucket1: m.b1, matrixBucket2: m.b2, matrixBucket3: m.b3, matrixBucket4: m.b4,
            matrixUnpricedAmber: m.amber, matrixPartialAmberCoords: m.pAmber,
            matrixReadoutsByID: m.byID, matrixReadoutGrid: m.grid,
            matrixSummaryText: peakTitle.map { l10n.usageActivityMatrixSummary(activeCells: m.active, peakLabel: $0) },
            matrixUnpricedCountByID: m.uCounts,
            calendarEmpty: cal.empty, calendarOutsideWindowEmpty: cal.out,
            calendarBucket1: cal.b1, calendarBucket2: cal.b2, calendarBucket3: cal.b3, calendarBucket4: cal.b4,
            calendarUnpricedAmber: cal.amber, calendarPartialAmberCoords: cal.pAmber,
            calendarReadoutsByID: cal.byID, calendarReadoutGrid: cal.grid, calendarActiveDays: rhythm.activeDayCount12Weeks,
            calendarSummaryText: l10n.usageActivityCalendarSummary(activeDays: rhythm.activeDayCount12Weeks, streak: rhythm.currentStreakDays, longest: rhythm.longestStreakDays),
            calendarStartLabel: rhythm.calendar12Weeks.first.map { String($0.id.dropFirst(5)) } ?? "",
            calendarMidLabel: rhythm.calendar12Weeks.indices.contains(rhythm.calendar12Weeks.count / 2) ? String(rhythm.calendar12Weeks[rhythm.calendar12Weeks.count / 2].id.dropFirst(5)) : "",
            calendarEndLabel: (rhythm.referenceDayID ?? rhythm.calendar12Weeks.last?.id).map { String($0.dropFirst(5)) } ?? "",
            calendarUnpricedCountByID: cal.uCounts,
            burnRateState: snapshot.rolling5hBurnRate, burnRateDetail: snapshot.rolling5hBurnRateDetail,
            hasPricedData: hasPriced, hasAnyTimestampedData: rhythm.timestampedTurnCount > 0 || rhythm.activeDayCount12Weeks > 0
        )
        revisionCaches.historicalRhythm = (rowDataRevision, targetMetric, l10n.lang, built); return built
    }

    public func selectSessionSortKey(_ key: UsageSessionSortKey) { if navigationMachine.sessionSort != key { navigationMachine.transition(.selectSessionSort(key)) } }
    public func inspectWorkspaceSessions(_ workspaceID: String) {
        let name = snapshot.workspaces.first(where: { $0.workspaceID == workspaceID })?.displayName ?? workspaceID
        navigationMachine.transition(.drillIntoWorkspace(id: workspaceID, displayName: name))
    }
    public func clearWorkspaceFilter() { navigationMachine.transition(.clearWorkspaceFilter) }
    public func selectedWorkspaceFilterDisplayName(l10n: L10n) -> String? {
        guard case .workspace(let id, let fallback) = navigationMachine.workspaceFilter else { return nil }
        return snapshot.workspaces.first(where: { $0.workspaceID == id }).map { $0.isUnassigned ? l10n.usageWorkspaceUnassigned : $0.displayName } ?? fallback
    }
    public func inspectScatterPoint(_ point: UsageScatterPoint) {
        switch point.granularity {
        case .session: if !point.conversationID.isEmpty { inspectSession(point.conversationID) }
        case .request: if !point.conversationID.isEmpty, let step = point.stepIndex { inspectRequest(TurnKey(conversationID: point.conversationID, stepIndex: step)) }
        }
    }
    public func scatterPlotModel(granularity: UsageScatterGranularity? = nil) -> UsageScatterPlotModel {
        let g = granularity ?? scatterGranularity, bid = navigationMachine.focusedBucketID
        if let c = revisionCaches.scatterPlot, c.revision == rowDataRevision, c.granularity == g, c.focusedBucketID == bid { return c.model }
        let built = UsageScatterPlotModel.build(from: snapshot, granularity: g, focusedBucketInterval: focusedBucket?.interval)
        revisionCaches.scatterPlot = (rowDataRevision, g, bid, built); return built
    }

    public nonisolated static func decimalToDouble(_ value: Decimal) -> Double {
        if value.isNaN || value.isZero { return 0.0 }
        let length = Int(value._length); guard length > 0 else { return 0.0 }
        let m = value._mantissa; var acc = 0.0
        switch length {
        case 8: acc = acc * 65536.0 + Double(m.7); fallthrough; case 7: acc = acc * 65536.0 + Double(m.6); fallthrough
        case 6: acc = acc * 65536.0 + Double(m.5); fallthrough; case 5: acc = acc * 65536.0 + Double(m.4); fallthrough
        case 4: acc = acc * 65536.0 + Double(m.3); fallthrough; case 3: acc = acc * 65536.0 + Double(m.2); fallthrough
        case 2: acc = acc * 65536.0 + Double(m.1); fallthrough; case 1: acc = acc * 65536.0 + Double(m.0)
        default: return 0.0
        }
        let scaled = acc * pow(10.0, Double(value._exponent))
        guard scaled.isFinite else { return 0.0 }
        return value._isNegative != 0 ? -scaled : scaled
    }

    public nonisolated static func buildCostAnatomySnapshot(from anatomy: UsageCostAnatomy, hasPricedData: Bool, l10n: L10n) -> UsageOverviewCostAnatomySnapshot {
        let pricedPos = hasPricedData && anatomy.totalCostUSD > .zero
        func bucket(_ kind: UsageCostAnatomyBucketKind, _ label: String, _ tokens: Int64, _ cost: Decimal, _ share: Double, thinking: Int64? = nil) -> UsageCostAnatomyBucketSnapshot {
            let clamped = pricedPos ? min(max(share.isFinite ? share : 0.0, 0.0), 1.0) : 0.0, exact = formatExactInteger(tokens)
            return UsageCostAnatomyBucketSnapshot(
                kind: kind, label: label, costText: hasPricedData ? formatCostUSD(cost) : "—",
                sharePctText: pricedPos ? formatWholePercent(clamped) : "—", compactTokensText: formatCompactTokens(tokens), exactTokensText: exact,
                helpText: l10n.usageCostAnatomyBucketHelp(label: label, exactTokens: exact, thinkingTokens: (thinking ?? 0) > 0 ? formatExactInteger(thinking!) : nil),
                share: clamped
            )
        }
        return UsageOverviewCostAnatomySnapshot(
            hasPricedData: hasPricedData, totalTokens: anatomy.totalTokens, totalCostText: hasPricedData ? formatCostUSD(anatomy.totalCostUSD) : "—",
            buckets: [
                bucket(.outputAndThinking, l10n.usageCostAnatomyOutputThinking, anatomy.outputTokens, anatomy.outputCostUSD, anatomy.outputShare, thinking: anatomy.thinkingTokens),
                bucket(.cacheWrite, l10n.usageCostAnatomyCacheWrite, anatomy.cacheWriteTokens, anatomy.cacheWriteCostUSD, anatomy.cacheWriteShare),
                bucket(.freshInput, l10n.usageCostAnatomyFreshInput, anatomy.freshInputTokens, anatomy.freshInputCostUSD, anatomy.freshInputShare),
                bucket(.cacheRead, l10n.usageCostAnatomyCacheRead, anatomy.cacheReadTokens, anatomy.cacheReadCostUSD, anatomy.cacheReadShare)
            ]
        )
    }

    public nonisolated static func requestCostAnatomySnapshot(for record: UsageRequestRecord, l10n: L10n) -> UsageOverviewCostAnatomySnapshot {
        let cwCost = (record.costBreakdown.cacheWrite5mUSD ?? .zero) + (record.costBreakdown.cacheWrite1hUSD ?? .zero)
        let anatomy = UsageCostAnatomy(
            freshInputTokens: record.inputTokens, freshInputCostUSD: record.costBreakdown.inputUSD ?? .zero,
            cacheReadTokens: record.cacheReadTokens, cacheReadCostUSD: record.costBreakdown.cacheReadUSD ?? .zero,
            cacheWriteTokens: record.cacheWriteTokens, cacheWriteCostUSD: cwCost,
            outputTokens: record.outputTokens, outputCostUSD: record.costBreakdown.outputUSD ?? .zero, thinkingTokens: record.thinkingTokens ?? 0
        )
        return buildCostAnatomySnapshot(from: anatomy, hasPricedData: record.isPriced, l10n: l10n)
    }

    public func overviewCostAnatomySnapshot(l10n: L10n) -> UsageOverviewCostAnatomySnapshot {
        if let c = revisionCaches.overviewCostAnatomy, c.revision == rowDataRevision, c.language == l10n.lang { return c.snapshot }
        let effective = snapshot.costAnatomy.hasUnpricedTurns ? snapshot.costAnatomy.pricedSubsetAnatomy : snapshot.costAnatomy
        let built = Self.buildCostAnatomySnapshot(from: effective, hasPricedData: heroMetrics.hasPricedData, l10n: l10n)
        revisionCaches.overviewCostAnatomy = (rowDataRevision, l10n.lang, built); return built
    }

    public func attributionTopDriverSnapshot(l10n: L10n) -> UsageAttributionTopDriverSnapshot? {
        if let c = revisionCaches.attributionTopDriver, c.revision == rowDataRevision, c.language == l10n.lang { return c.driver }
        guard let top = snapshot.sessionTrees.max(by: {
            if $0.totalCostUSD != $1.totalCostUSD { return $0.totalCostUSD < $1.totalCostUSD }
            return $0.totalTokens != $1.totalTokens ? $0.totalTokens < $1.totalTokens : $0.rootConversationID > $1.rootConversationID
        }) else { revisionCaches.attributionTopDriver = (rowDataRevision, l10n.lang, nil); return nil }
        let hasPriced = heroMetrics.hasPricedData, totalCostD = Self.decimalToDouble(snapshot.totalCostUSD)
        let share = (hasPriced && totalCostD > 0) ? min(max(Self.decimalToDouble(top.totalCostUSD) / totalCostD, 0.0), 1.0) : 0.0
        let subNote = (heroMetrics.hasConversationMetadata && top.subagentCount > 0 && top.subagentCostShare > 0) ? l10n.usageAttributionTopDriverSubagentShare(Self.formatWholePercent(top.subagentCostShare)) : nil
        let driver = UsageAttributionTopDriverSnapshot(
            rootConversationID: top.rootConversationID, title: top.title,
            costText: hasPriced ? Self.formatCostUSD(top.totalCostUSD) : "—",
            sharePctText: hasPriced ? Self.formatWholePercent(share) : "—",
            subagentShareNote: subNote, hasPricedData: hasPriced
        )
        revisionCaches.attributionTopDriver = (rowDataRevision, l10n.lang, driver); return driver
    }

    public func sessionDetailViewSnapshot(l10n: L10n) -> UsageSessionDetailViewSnapshot? {
        guard case .sessionDetail(let rootID, _, let actorID, let topSort, _) = navigationMachine.detailRoute,
              let session = snapshot.sessionTrees.first(where: { $0.rootConversationID == rootID }) else { return nil }
        if let c = revisionCaches.sessionDetail, c.revision == rowDataRevision, c.sessionID == rootID,
           c.selectedActorID == actorID, c.topStepsSort == topSort, c.language == l10n.lang { return c.snapshot }
        let built = Self.buildSessionDetailViewSnapshot(
            session: session, selectedActorID: actorID, topStepsSort: topSort,
            hasPricedData: heroMetrics.hasPricedData, hasConversationMetadata: heroMetrics.hasConversationMetadata,
            requestLookup: { [self] in lookupRequestInActiveWindow(for: $0) }, l10n: l10n
        )
        revisionCaches.sessionDetail = (rowDataRevision, rootID, actorID, topSort, l10n.lang, built); return built
    }

    private static func buildSessionDetailViewSnapshot(
        session: UsageSessionTreeSummary, selectedActorID: String?, topStepsSort: UsageSessionTopStepSort,
        hasPricedData: Bool, hasConversationMetadata: Bool, requestLookup: (TurnKey) -> UsageRequestRecord?, l10n: L10n
    ) -> UsageSessionDetailViewSnapshot {
        let hasSub = hasConversationMetadata && session.subagentCount > 0
        let (mainSubVal, mainSubSub): (String, String?) = if hasSub && hasPricedData {
            ("\(formatCostUSD(session.rootCostUSD)) / \(formatCostUSD(session.subagentCostUSD))",
             "\(l10n.usageSessionSheetMainAgentLabel) \(formatWholePercent(max(0.0, 1.0 - session.subagentCostShare))) · \(l10n.usageSessionSheetSubagentCost) \(formatWholePercent(session.subagentCostShare))")
        } else if hasPricedData { (formatCostUSD(session.rootCostUSD), "\(l10n.usageSessionSheetMainAgentLabel) 100%") } else { ("—", nil) }
        let reqSub: String? = (hasConversationMetadata && session.subagentRequestCount > 0)
            ? "\(l10n.usageSessionSheetMainAgentLabel) \(formatExactInteger(Int64(session.rootRequestCount))) · \(l10n.usageSessionSheetSubagentCost) \(formatExactInteger(Int64(session.subagentRequestCount)))" : nil
        let peakTone: UsageSignedValueTone = session.longContextRequestCount > 0 ? .negative : (UsageCacheTone.classify(session.cacheHitRate) == .warm ? .positive : .neutral)
        let kpiItems = [
            UsageSessionDetailKPISnapshot(id: "totalCost", label: l10n.usageSessionSheetTotalCost, value: hasPricedData ? formatCostUSD(session.totalCostUSD) : "—", subtitle: nil, subtitleTone: .neutral),
            UsageSessionDetailKPISnapshot(id: "mainSub", label: l10n.usageSessionDetailKPIMainSub, value: mainSubVal, subtitle: mainSubSub, subtitleTone: .neutral),
            UsageSessionDetailKPISnapshot(id: "amplification", label: l10n.usageSessionSheetAmplification, value: hasSub ? formatAmplification(session.subagentAmplificationRatio) : "—", subtitle: hasSub ? l10n.usageSessionSubagentCount(session.subagentCount) : nil, subtitleTone: .neutral),
            UsageSessionDetailKPISnapshot(id: "requests", label: l10n.usageSessionSheetRequests, value: formatExactInteger(Int64(session.requestCount)), subtitle: reqSub, subtitleTone: .neutral),
            UsageSessionDetailKPISnapshot(id: "totalTokens", label: l10n.usageSessionDetailKPITotalTokens, value: formatCCSwitchTokens(session.totalTokens), subtitle: "\(formatCompactTokens(session.totalPromptTokens)) in · \(formatCompactTokens(session.totalOutputTokens)) out", subtitleTone: .neutral),
            UsageSessionDetailKPISnapshot(id: "peakContext", label: l10n.usageSessionDetailKPIPeakContext, value: formatCompactTokens(session.maxPromptTokens), subtitle: "\(l10n.usageSessionSheetCacheHit) \(formatCCSwitchHitRate(session.cacheHitRate))", subtitleTone: peakTone)
        ]

        var footerParts: [String] = []
        if hasPricedData && session.costAnatomy.cacheReadTokens > 0 && session.costAnatomy.freshInputTokens > 0 {
            let freshPerTok = decimalToDouble(session.costAnatomy.freshInputCostUSD) / Double(session.costAnatomy.freshInputTokens)
            let readPerTok = decimalToDouble(session.costAnatomy.cacheReadCostUSD) / Double(session.costAnatomy.cacheReadTokens)
            let net = freshPerTok * Double(session.costAnatomy.cacheReadTokens + session.costAnatomy.cacheWriteTokens) - (readPerTok * Double(session.costAnatomy.cacheReadTokens) + decimalToDouble(session.costAnatomy.cacheWriteCostUSD))
            if net.isFinite && abs(net) >= 0.0005 {
                footerParts.append("\(net >= 0 ? l10n.usageFinOpsCacheNetSavings : l10n.usageFinOpsCacheNetLoss) \(formatSignedCostUSD(Decimal(net), hasPricedData: true, includeNegativeSign: true))")
            }
        }
        if session.longContextRequestCount > 0 { footerParts.append(l10n.usageSessionDetailFooterLongContext(session.longContextRequestCount)) }
        if let ts = session.costAnatomy.thinkingShareOfOutput, session.costAnatomy.thinkingTokens > 0 { footerParts.append(l10n.usageSessionDetailFooterThinking(formatWholePercent(ts))) }

        let modelSlices = session.modelBreakdown.enumerated().map { idx, s in
            UsageSessionModelSliceRowSnapshot(
                id: s.id, displayName: s.displayName, effortLabel: l10n.usageEffortTierLabel(s.effortTier),
                requestCountText: formatExactInteger(Int64(s.requestCount)), totalTokensText: formatCCSwitchTokens(s.totalTokens),
                costText: hasPricedData ? formatCostUSD(s.estimatedCostUSD) : "—", sharePctText: hasPricedData ? formatWholePercent(s.costShare) : "—",
                isStandardEffort: s.effortTier == .standard, showTopDivider: idx > 0, clampedShare: hasPricedData ? min(max(s.costShare, 0.0), 1.0) : 0.0
            )
        }

        var peakPromptByActor: [String: Int64] = [:]
        for step in session.stepTrajectory where step.totalPromptTokens > (peakPromptByActor[step.conversationID] ?? 0) { peakPromptByActor[step.conversationID] = step.totalPromptTokens }
        let parentCostD = decimalToDouble(session.totalCostUSD)
        let sortedSubagents = session.subagents.sorted { $0.totalCostUSD != $1.totalCostUSD ? $0.totalCostUSD > $1.totalCostUSD : ($0.totalTokens != $1.totalTokens ? $0.totalTokens > $1.totalTokens : $0.conversationID < $1.conversationID) }
        let subagentRows = sortedSubagents.enumerated().map { idx, sub in
            let share = (hasPricedData && parentCostD > 0) ? min(max(decimalToDouble(sub.totalCostUSD) / parentCostD, 0.0), 1.0) : 0.0
            let peak = peakPromptByActor[sub.conversationID] ?? 0
            return UsageSessionDetailSubagentRowSnapshot(
                conversationID: sub.conversationID, agentName: sub.agentName, requestCountText: formatExactInteger(Int64(sub.requestCount)),
                peakContextText: peak > 0 ? formatCompactTokens(peak) : "—", costText: hasPricedData ? formatCostUSD(sub.totalCostUSD) : "—",
                sharePctText: hasPricedData ? formatWholePercent(share) : "—", clampedIndentLevel: min(max(0, sub.nestingDepth - 1), 1),
                costShareFraction: share, isSelected: selectedActorID == sub.conversationID, showTopDivider: idx > 0
            )
        }

        let actorChips = [
            UsageSessionActorChipSnapshot(id: "all", label: l10n.usageSessionDetailFilterAll, actorID: nil, costText: hasPricedData ? formatCostUSD(session.totalCostUSD) : nil, isSelected: selectedActorID == nil),
            UsageSessionActorChipSnapshot(id: session.rootConversationID, label: l10n.usageSessionSheetMainAgentLabel, actorID: session.rootConversationID, costText: hasPricedData ? formatCostUSD(session.rootCostUSD) : nil, isSelected: selectedActorID == session.rootConversationID)
        ] + sortedSubagents.map {
            UsageSessionActorChipSnapshot(id: $0.conversationID, label: $0.agentName, actorID: $0.conversationID, costText: hasPricedData ? formatCostUSD($0.totalCostUSD) : nil, isSelected: selectedActorID == $0.conversationID)
        }
        let selectedActorLabel = selectedActorID.flatMap { id in id == session.rootConversationID ? l10n.usageSessionSheetMainAgentLabel : sortedSubagents.first(where: { $0.conversationID == id })?.agentName }

        let show200K = session.maxPromptTokens >= 150_000
        let targetY = show200K ? max(Double(max(session.maxPromptTokens, 1_000)) * 1.10, 220_000.0) : Double(max(session.maxPromptTokens, 1_000)) * 1.12
        let mag = pow(10.0, floor(log10(max(targetY, 1.0))))
        let yMaxTokens = max(ceil(targetY / (mag * 0.5)) * (mag * 0.5), 1_000.0)
        let denom = max(1, session.stepTrajectory.count - 1)
        let contextSteps = session.stepTrajectory.enumerated().map { idx, step in
            UsageSessionContextStepSnapshot(
                id: step.id, actorID: step.conversationID, idx: idx,
                nx: session.stepTrajectory.count == 1 ? 0.5 : CGFloat(idx) / CGFloat(denom),
                ny: CGFloat(min(max(Double(step.totalPromptTokens) / yMaxTokens, 0.0), 1.0)),
                isSubagent: step.isSubagent, usedAboveThreshold: step.usedAboveThreshold, step: step
            )
        }

        let filteredSteps = selectedActorID.map { id in session.stepTrajectory.filter { $0.conversationID == id } } ?? session.stepTrajectory
        let rankedSteps: [UsageSessionStepPoint] = switch topStepsSort {
        case .costDescending:
            selectedActorID == nil ? session.topStepsByCost(limit: 12) : Array(filteredSteps.sorted {
                if $0.costUSD != $1.costUSD { return $0.costUSD > $1.costUSD }
                if $0.totalPromptTokens != $1.totalPromptTokens { return $0.totalPromptTokens > $1.totalPromptTokens }
                return $0.stepIndex != $1.stepIndex ? $0.stepIndex < $1.stepIndex : $0.conversationID < $1.conversationID
            }.prefix(12))
        case .promptDescending:
            Array(filteredSteps.sorted {
                if $0.totalPromptTokens != $1.totalPromptTokens { return $0.totalPromptTokens > $1.totalPromptTokens }
                if $0.costUSD != $1.costUSD { return $0.costUSD > $1.costUSD }
                return $0.stepIndex != $1.stepIndex ? $0.stepIndex < $1.stepIndex : $0.conversationID < $1.conversationID
            }.prefix(12))
        }

        let topSteps = rankedSteps.enumerated().map { idx, step -> UsageSessionTopStepRowSnapshot in
            let rec = requestLookup(TurnKey(conversationID: step.conversationID, stepIndex: step.stepIndex))
            let effort = rec.map { ModelIDNormalizer.extractEffortTier(rawModelID: $0.rawModelID, displayLabel: $0.displayName) }
                ?? ModelIDNormalizer.extractEffortTier(rawModelID: step.modelDisplayName, displayLabel: step.modelDisplayName)
            let miniAnatomy: UsageOverviewCostAnatomySnapshot; let fTok, rTok, wTok, oTok, tTok: Int64
            if let rec {
                miniAnatomy = requestCostAnatomySnapshot(for: rec, l10n: l10n)
                fTok = rec.inputTokens; rTok = rec.cacheReadTokens; wTok = rec.cacheWriteTokens; oTok = rec.outputTokens; tTok = rec.thinkingTokens ?? 0
            } else {
                let approxR = Int64((Double(step.totalPromptTokens) * (step.cacheHitRate ?? 0.0)).rounded()), approxF = max(Int64(0), step.totalPromptTokens - approxR)
                miniAnatomy = buildCostAnatomySnapshot(from: UsageCostAnatomy(freshInputTokens: approxF, freshInputCostUSD: step.costUSD, cacheReadTokens: approxR, cacheReadCostUSD: .zero, cacheWriteTokens: 0, cacheWriteCostUSD: .zero, outputTokens: step.outputTokens, outputCostUSD: .zero, thinkingTokens: 0), hasPricedData: hasPricedData, l10n: l10n)
                fTok = approxF; rTok = approxR; wTok = 0; oTok = step.outputTokens; tTok = 0
            }
            return UsageSessionTopStepRowSnapshot(
                id: step.id, actorID: step.conversationID, actorLabel: step.isSubagent ? (step.agentName ?? l10n.usageSessionSheetSubagentCost) : l10n.usageSessionSheetMainAgentLabel,
                modelDisplayName: step.modelDisplayName, promptTokensText: formatCompactTokens(step.totalPromptTokens), outputTokensText: formatCompactTokens(step.outputTokens),
                costText: hasPricedData ? formatCostUSD(step.costUSD) : "—", cacheHitText: formatWholePercent(step.cacheHitRate), timestampText: formatRequestFullTime(step.timestamp),
                freshInputTokensText: formatExactInteger(fTok), cacheReadTokensText: formatExactInteger(rTok), cacheWriteTokensText: formatExactInteger(wTok),
                outputDetailTokensText: formatExactInteger(oTok), primarySpeedText: rec.map { formatPrimaryRequestSpeed($0, l10n: l10n) } ?? "—",
                ttftText: (rec?.ttftMs).map { formatExactSeconds(Double($0)) } ?? "—",
                effortLabel: effort == .standard ? nil : l10n.usageEffortTierLabel(effort), thinkingTokensText: tTok > 0 ? formatExactInteger(tTok) : nil,
                stepIndex: step.stepIndex, isSubagent: step.isSubagent, usedAboveThreshold: step.usedAboveThreshold, showTopDivider: idx > 0,
                miniAnatomy: miniAnatomy, primaryTokensPerSecond: rec?.primaryTokensPerSecond, ttftMs: rec?.ttftMs, step: step
            )
        }

        return UsageSessionDetailViewSnapshot(
            rootConversationID: session.rootConversationID, title: session.title,
            metadataLine: "\(session.workspacePath ?? l10n.usageWorkspaceUnassigned) · \(session.primaryModelName) · \(l10n.usageClientSurfaceLabel(session.clientSurface))",
            hasPricedData: hasPricedData, show200KLine: show200K, kpiItems: kpiItems,
            costAnatomy: buildCostAnatomySnapshot(from: session.costAnatomy, hasPricedData: hasPricedData, l10n: l10n),
            anatomyFooterParts: footerParts, modelSlices: modelSlices, actorChips: actorChips,
            selectedActorID: selectedActorID, selectedActorLabel: selectedActorLabel, contextSteps: contextSteps,
            maxPromptTokens: session.maxPromptTokens, yMaxTokens: yMaxTokens,
            longContextRequestCount: session.longContextRequestCount, firstLongContextStepIndex: session.firstLongContextStepIndex,
            subagentRows: subagentRows, topStepsSort: topStepsSort, topSteps: topSteps
        )
    }

    public func workspaceRowSnapshots(l10n: L10n) -> [UsageWorkspaceRowSnapshot] {
        if let c = revisionCaches.workspaceRows, c.revision == rowDataRevision, c.language == l10n.lang { return c.rows }
        let hasPriced = heroMetrics.hasPricedData
        let rows = snapshot.workspaces.enumerated().map { idx, ws -> UsageWorkspaceRowSnapshot in
            let sav = Self.signedSavings(ws.cacheNetSavingsUSD, hasPricedData: hasPriced)
            return UsageWorkspaceRowSnapshot(
                workspaceID: ws.workspaceID, displayTitle: ws.isUnassigned ? l10n.usageWorkspaceUnassigned : ws.displayName,
                sessionCountText: Self.formatExactInteger(Int64(ws.sessionCount)), requestCountText: Self.formatExactInteger(Int64(ws.requestCount)),
                costText: hasPriced ? Self.formatCostUSD(ws.totalCostUSD) : "—", sharePctText: hasPriced ? Self.formatWholePercent(ws.costShare) : "—",
                savingsText: sav.text, canonicalPath: ws.canonicalPath, isUnassigned: ws.isUnassigned, showTopDivider: idx > 0,
                longContextRequestCount: max(0, ws.longContextRequestCount), clampedShare: min(max(ws.costShare, 0.0), 1.0), savingsTone: sav.tone
            )
        }
        revisionCaches.workspaceRows = (rowDataRevision, l10n.lang, rows); return rows
    }

    public func sessionsViewSnapshot(l10n: L10n, maxInlineSubagents: Int = 6) -> UsageSessionsViewSnapshot {
        let filter = navigationMachine.workspaceFilter, bucketID = navigationMachine.focusedBucketID, sort = navigationMachine.sessionSort
        if let c = revisionCaches.sessionView, c.revision == rowDataRevision, c.workspaceFilter == filter,
           c.focusedBucketID == bucketID, c.sortKey == sort, c.language == l10n.lang { return c.viewSnapshot }
        let sessions = filteredAndSortedSessions(), summary = computeSessionsSummary(from: sessions)
        let hasPriced = heroMetrics.hasPricedData, hasMeta = summary.hasConversationMetadata, refDate = effectiveReferenceDate
        let rows = sessions.enumerated().map { idx, s -> UsageSessionRowSnapshot in
            let canExpand = hasMeta && !s.subagents.isEmpty
            let amp = (hasMeta && s.subagentCount > 0) ? Self.formatAmplification(s.subagentAmplificationRatio) : "—"
            var parts = [s.workspacePath == nil ? l10n.usageWorkspaceUnassigned : s.workspaceName, s.primaryModelName]
            if canExpand { parts.append(l10n.usageSessionSubagentCount(s.subagentCount)) }
            parts.append(Self.formatRelativeSessionTime(s.lastActivityAt ?? s.startedAt, referenceDate: refDate, l10n: l10n))
            let subs: [UsageSubagentRowSnapshot] = if canExpand {
                s.subagents.sorted { $0.totalCostUSD != $1.totalCostUSD ? $0.totalCostUSD > $1.totalCostUSD : ($0.totalTokens != $1.totalTokens ? $0.totalTokens > $1.totalTokens : $0.conversationID < $1.conversationID) }
                    .prefix(maxInlineSubagents).map { sub in
                        let parentD = Self.decimalToDouble(s.totalCostUSD)
                        return UsageSubagentRowSnapshot(
                            id: sub.conversationID, agentName: sub.agentName, requestCountText: Self.formatExactInteger(Int64(sub.requestCount)),
                            totalTokensText: Self.formatCCSwitchTokens(sub.totalTokens), costText: hasPriced ? Self.formatCostUSD(sub.totalCostUSD) : "—",
                            clampedIndentLevel: min(max(0, sub.nestingDepth - 1), 1),
                            costShareFraction: (hasPriced && parentD > 0) ? min(max(Self.decimalToDouble(sub.totalCostUSD) / parentD, 0.0), 1.0) : 0.0
                        )
                    }
            } else { [] }
            return UsageSessionRowSnapshot(
                rootConversationID: s.rootConversationID, title: s.title, subtitle: parts.joined(separator: " · "),
                requestCountText: Self.formatExactInteger(Int64(s.requestCount)), totalTokensText: Self.formatCCSwitchTokens(s.totalTokens),
                costText: hasPriced ? Self.formatCostUSD(s.totalCostUSD) : "—", amplificationText: amp,
                longContextRequestCount: s.longContextRequestCount,
                longContextHelpText: s.longContextRequestCount > 0 ? l10n.usageSessionLongContextHelp(s.longContextRequestCount) : nil,
                viewAllSubagentsLabel: (canExpand && s.subagents.count > maxInlineSubagents) ? l10n.usageSessionViewAllSubagents(s.subagents.count) : nil,
                canExpand: canExpand, hasAmplification: amp != "—", showTopDivider: idx > 0, inlineSubagents: subs
            )
        }
        let built = UsageSessionsViewSnapshot(summary: summary, rows: rows)
        revisionCaches.sessionView = (rowDataRevision, filter, bucketID, sort, l10n.lang, built); return built
    }

    public func filteredAndSortedSessions() -> [UsageSessionTreeSummary] {
        let bucketScoped = focusedBucket.map { snapshot.sessionTrees(overlappingBucketInterval: $0.interval) } ?? snapshot.sessionTrees
        let base: [UsageSessionTreeSummary]
        if case .workspace(let wsID, _) = navigationMachine.workspaceFilter {
            let matched = snapshot.workspaces.first { $0.workspaceID == wsID }
            base = bucketScoped.filter { s in
                guard let ws = matched else { return s.workspacePath == wsID || s.workspaceName == wsID }
                if ws.isUnassigned { return s.workspacePath == nil }
                if let wp = ws.canonicalPath, let sp = s.workspacePath { return sp == wp }
                return s.workspaceName == ws.displayName
            }
        } else { base = bucketScoped }
        let sort = navigationMachine.sessionSort
        return base.sorted { l, r in
            switch sort {
            case .costDescending: return l.totalCostUSD != r.totalCostUSD ? l.totalCostUSD > r.totalCostUSD : (l.totalTokens != r.totalTokens ? l.totalTokens > r.totalTokens : l.rootConversationID < r.rootConversationID)
            case .recentDescending:
                let lt = (l.lastActivityAt ?? l.startedAt)?.timeIntervalSince1970 ?? -.infinity, rt = (r.lastActivityAt ?? r.startedAt)?.timeIntervalSince1970 ?? -.infinity
                return lt != rt ? lt > rt : l.rootConversationID < r.rootConversationID
            case .amplificationDescending:
                let la = l.subagentAmplificationRatio ?? -1.0, ra = r.subagentAmplificationRatio ?? -1.0
                return la != ra ? la > ra : (l.totalCostUSD != r.totalCostUSD ? l.totalCostUSD > r.totalCostUSD : l.rootConversationID < r.rootConversationID)
            case .tokensDescending: return l.totalTokens != r.totalTokens ? l.totalTokens > r.totalTokens : l.rootConversationID < r.rootConversationID
            }
        }
    }

    private func computeSessionsSummary(from sessions: [UsageSessionTreeSummary]) -> UsageSessionsSummarySnapshot {
        let totalCostD = Self.decimalToDouble(sessions.reduce(Decimal(0)) { $0 + $1.totalCostUSD })
        let subCostD = Self.decimalToDouble(sessions.reduce(Decimal(0)) { $0 + $1.subagentCostUSD })
        let ratios = sessions.filter { $0.subagentCount > 0 }.compactMap(\.subagentAmplificationRatio).filter { $0.isFinite && $0 > 0 }.sorted()
        let medianAmp: Double? = ratios.isEmpty ? nil : (ratios.count % 2 == 1 ? ratios[ratios.count / 2] : (ratios[ratios.count / 2 - 1] + ratios[ratios.count / 2]) / 2.0)
        return UsageSessionsSummarySnapshot(
            sessionCount: sessions.count, totalSubagentCount: sessions.reduce(0) { $0 + $1.subagentCount },
            subagentCostShare: min(max(totalCostD > 0 ? subCostD / totalCostD : 0.0, 0.0), 1.0),
            medianAmplificationRatio: medianAmp, hasConversationMetadata: snapshot.hasConversationMetadata
        )
    }

    public func copyRequestSummary(_ record: UsageRequestRecord, l10n: L10n) {
        let text = "\(Self.formatRequestFullTime(record.timestamp)) | \(record.displayName) (#\(record.turnKey.stepIndex)) | \(Self.formatPrimaryRequestSpeed(record)) | TTFT \(Self.formatLatencyMs(record.ttftMs.map(Double.init))) | Tokens \(Self.formatExactInteger(record.totalTokens)) (in \(Self.formatExactInteger(record.inputTokens)) / out \(Self.formatExactInteger(record.outputTokens)) / cacheR \(Self.formatExactInteger(record.cacheReadTokens))) | Cost \(Self.formatDetailedCostUSD(record.totalCostUSD))"
        copyWithToast(text, target: .copyStepSummary, message: l10n.usageRequestSummaryCopied)
    }

    public func copyRequestJSON(_ record: UsageRequestRecord, l10n: L10n) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { d, enc in var c = enc.singleValueContainer(); try c.encode(UsageExporter.formatISO8601UTC(d)) }
        copyWithToast((try? encoder.encode(record)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}", target: .copyRequestJSON, message: l10n.usageRequestJSONCopied)
    }

    public func copyRequestField(_ value: String, toastMessage: String) { copyWithToast(value, target: .copyRequestField, message: toastMessage) }
    private func copyToPasteboard(_ text: String) { let pb = NSPasteboard.general; pb.clearContents(); pb.setString(text, forType: .string) }
    internal var isDirectoryWatcherActiveForTesting: Bool { directoryWatcher?.isRunning ?? false }

    private func syncAutoRefreshLoop() {
        let shouldRun = enableIO && viewVisibilityState == .visible && windowActivityState == .active && telemetryMachine.errorKind != .permissionDenied
        guard shouldRun, let seconds = refreshInterval.intervalSeconds else { stopAutoRefreshLoop(); return }
        let isWatcherRunning = (autoRefreshSleepProvider == nil) && (directoryWatcher?.isRunning == true)
        let expectedEffectiveSeconds = isWatcherRunning ? max(seconds, Self.watcherFallbackIntervalSeconds) : seconds
        if case .running(let activeSeconds, _) = autoRefreshState, activeSeconds == expectedEffectiveSeconds,
           (isWatcherRunning || autoRefreshWatcherAttempted || autoRefreshSleepProvider != nil || directoryWatcher == nil) { return }
        stopAutoRefreshLoop()
        let gen = Self.nextNonZeroGen(&autoRefreshGeneration)
        var watcherActive = false
        if let watcher = directoryWatcher, autoRefreshSleepProvider == nil {
            autoRefreshWatcherAttempted = true
            watcherActive = watcher.start { [weak self] _ in Task { @MainActor [weak self] in self?.handleDirectoryWatcherChange(generation: gen) } }
        }
        let effectiveSeconds = watcherActive ? max(seconds, Self.watcherFallbackIntervalSeconds) : seconds
        autoRefreshState = .running(intervalSeconds: effectiveSeconds, generation: gen)
        let sleepProvider = autoRefreshSleepProvider
        setManagedTask(Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { if let sleepProvider { try await sleepProvider(effectiveSeconds) } else { try await Task.sleep(for: .seconds(effectiveSeconds)) } } catch { return }
                guard !Task.isCancelled, let self, case .running(_, let activeGen) = self.autoRefreshState, activeGen == gen else { return }
                guard self.viewVisibilityState == .visible, self.windowActivityState == .active, self.telemetryMachine.errorKind != .permissionDenied else { self.stopAutoRefreshLoop(); return }
                if !self.telemetryMachine.isScanning && self.inFlightRebuildKey == nil {
                    if self.activationState == .dormant { self.activateIfNeeded() } else if self.activationState == .active { self.requestScan(origin: .automatic) }
                }
            }
        }, for: .autoRefresh)
    }

    private func handleDirectoryWatcherChange(generation: UInt64) {
        guard case .running(_, let activeGen) = autoRefreshState, activeGen == generation else { return }
        guard enableIO, viewVisibilityState == .visible, windowActivityState == .active, telemetryMachine.errorKind != .permissionDenied else { stopAutoRefreshLoop(); return }
        guard !telemetryMachine.isScanning, inFlightRebuildKey == nil else { return }
        if activationState == .dormant { activateIfNeeded() } else if activationState == .active { requestScan(origin: .automatic) }
    }

    private func stopAutoRefreshLoop() { directoryWatcher?.stop(); autoRefreshWatcherAttempted = false; autoRefreshState = .stopped; setManagedTask(nil, for: .autoRefresh) }

    private func syncPermissionRecheckMonitoring() {
        guard enableIO && viewVisibilityState == .visible && telemetryMachine.errorKind == .permissionDenied else {
            permissionMonitorState = .inactive; setManagedTask(nil, for: .didBecomeActive); return
        }
        guard permissionMonitorState == .inactive else { return }
        permissionMonitorState = .monitoring
        setManagedTask(Self.makeDidBecomeActiveTask { [weak self] in
            guard let self else { return false }
            guard self.viewVisibilityState == .visible, self.telemetryMachine.errorKind == .permissionDenied else {
                self.permissionMonitorState = .inactive
                self.setManagedTask(nil, for: .didBecomeActive)
                return false
            }
            if !self.telemetryMachine.isScanning { self.requestScan(origin: .automatic) }
            return true
        }, for: .didBecomeActive)
    }

    private nonisolated static func makeDidBecomeActiveTask(onActive: @escaping @MainActor @Sendable () -> Bool) -> Task<Void, Never> {
        Task {
            for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
                if Task.isCancelled { break }
                let shouldContinue = await onActive()
                if !shouldContinue { break }
            }
        }
    }

    public nonisolated static func formatShortClockTime(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        return "\(twoDigitString(c.hour ?? 0)):\(twoDigitString(c.minute ?? 0))"
    }

    // MARK: - Lifecycle & User Actions

    public func activateIfNeeded() {
        guard enableIO else { return }
        switch activationState {
        case .dormant: beginHydration(initialIntent: .automatic)
        case .hydrating(let p): activationState = .hydrating(pendingIntent: p.coalesced(with: .automatic))
        case .active: reconcileBackoffAndTTL(now: effectiveReferenceDate); requestScan(origin: .automatic); requestAutoPricingRefresh()
        }
    }

    public func manualRescan() {
        guard enableIO else { flashConfirmation(.rescan); return }
        hasLoggedPermissionDenied = false; clearConfirmationIfShowing(.rescan)
        switch activationState {
        case .dormant: beginHydration(initialIntent: .manualRescan)
        case .hydrating(let p): activationState = .hydrating(pendingIntent: p.coalesced(with: .manualRescan))
        case .active: requestScan(origin: .manual)
        }
    }

    public func cancelActiveScan() {
        _ = Self.nextNonZeroGen(&scanGeneration); setManagedTask(nil, for: .scan)
        activeScanTaskID = 0; scanTriggerOrigin = .none; restoreTelemetryStateAfterCancellation()
    }

    public func manualRefreshPrices() {
        guard enableIO else { flashConfirmation(.refreshPrices); return }
        clearConfirmationIfShowing(.refreshPrices)
        switch activationState {
        case .dormant: beginHydration(initialIntent: .manualRefreshPrices)
        case .hydrating(let p): activationState = .hydrating(pendingIntent: p.coalesced(with: .manualRefreshPrices))
        case .active: executeManualRefreshPrices()
        }
    }

    public func cancelActivePricingRefresh() {
        _ = Self.nextNonZeroGen(&pricingGeneration); setManagedTask(nil, for: .pricing)
        pricingTriggerOrigin = .none; restorePricingStateAfterCancellation()
    }

    public func fastRowIndexInFilteredRequests(for key: TurnKey) -> Int? {
        guard requestQueryState == .synchronized, selectedRequestModelFilter == nil, requestTimingFilter == .all,
              !navigationMachine.hasActiveScopeFilters, searchMachine.appliedQuery.isEmpty, requestSortKey == .timeDescending,
              let prepared = preparedIndex, prepared.key == activeSnapshotKey,
              let idx = prepared.index.recordIndexByKey[key], activeWindowRange.contains(idx) else { return nil }
        return idx - activeWindowRange.lowerBound
    }

    public func rowSnapshots(l10n: L10n) -> [UsageModelRowSnapshot] {
        let revision = rowDataRevision
        if let c = rowSnapshotCache, c.revision == revision, c.language == l10n.lang { return c.rows }
        let multiKey = RowSnapshotCacheKey(snapshotKey: activeSnapshotKey, windowRange: activeWindowRange, timeWindowSelection: navigationMachine.timeWindowSelection, sortKey: sortKey, language: l10n.lang)
        if let memoized = rowSnapshotsByKey[multiKey] { rowSnapshotCache = (revision, l10n.lang, memoized); return memoized }
        let built = buildRowSnapshots(models: sortedModels, l10n: l10n)
        if rowSnapshotsByKey.count >= Self.maxRowSnapshotCacheEntries { rowSnapshotsByKey.removeAll(keepingCapacity: true) }
        rowSnapshotsByKey[multiKey] = built; rowSnapshotCache = (revision, l10n.lang, built)
        return built
    }

    public func trendChartSeries(l10n: L10n) -> UsageTrendSeriesSnapshot {
        let rev = rowDataRevision, metric = activeOverviewMetric, sel = navigationMachine.timeWindowSelection
        if let c = revisionCaches.trendSeries, c.revision == rev, c.metric == metric, c.selection == sel, c.language == l10n.lang { return c.series }
        let built = buildTrendChartSeries(snapshot: snapshot, metric: metric, selection: sel, referenceDate: effectiveReferenceDate, l10n: l10n)
        revisionCaches.trendSeries = TrendSeriesCacheEntry(revision: rev, metric: metric, selection: sel, language: l10n.lang, series: built)
        return built
    }

    private func buildTrendChartSeries(
        snapshot: UsageAggregateSnapshot, metric: UsageOverviewMetric, selection: UsageTimeWindowSelection, referenceDate: Date, l10n: L10n
    ) -> UsageTrendSeriesSnapshot {
        let calendar = Calendar.current
        let useHourly = selection.isHourlyTrend && (!snapshot.hourlyBuckets.isEmpty || snapshot.dailyBuckets.isEmpty)
        struct Slot {
            let id, axis, tip: String; let reqs, priced, unpriced, longCtx: Int
            let isAlert: Bool; let tokens: Int64; let cost: Decimal; let hitRate: Double?
        }
        func slot(_ id: String, _ axis: String, _ tip: String, _ r: Int, _ p: Int, _ u: Int, _ l: Int, _ a: Bool, _ t: Int64, _ c: Decimal, _ h: Double?) -> Slot {
            Slot(id: id, axis: axis, tip: tip, reqs: r, priced: p, unpriced: u, longCtx: l, isAlert: a, tokens: t, cost: c, hitRate: h)
        }

        var slots: [Slot] = []
        if useHourly {
            let byHour = Dictionary(snapshot.hourlyBuckets.map { ($0.hourKey, $0) }, uniquingKeysWith: { _, l in l })
            let startHour: Date, count: Int, showMidnightDate: Bool
            switch selection {
            case .preset(.today):
                startHour = calendar.startOfDay(for: referenceDate); count = 24; showMidnightDate = false
            case .custom(let r):
                startHour = r.startDate(calendar: calendar) ?? calendar.startOfDay(for: referenceDate)
                count = max(1, min(r.dayCount, 2)) * 24; showMidnightDate = r.dayCount > 1
            default:
                let cur = calendar.dateInterval(of: .hour, for: referenceDate)?.start ?? referenceDate
                startHour = calendar.date(byAdding: .hour, value: -23, to: cur) ?? cur.addingTimeInterval(-23 * 3_600)
                count = 24; showMidnightDate = true
            }
            slots.reserveCapacity(count)
            for off in 0..<count {
                let d = calendar.date(byAdding: .hour, value: off, to: startHour) ?? startHour.addingTimeInterval(Double(off) * 3_600)
                let c = calendar.dateComponents([.year, .month, .day, .hour], from: d)
                let mo = c.month ?? 1, day = c.day ?? 1, h = c.hour ?? 0
                let dayKey = Self.formatCalendarDayKey(year: c.year ?? 1970, month: mo, day: day)
                let hh = Self.twoDigitString(h), key = "\(dayKey)T\(hh)", b = byHour[key]
                let axis = (showMidnightDate && h == 0 && off > 0) ? "\(Self.twoDigitString(mo))-\(Self.twoDigitString(day))" : "\(hh):00"
                slots.append(slot(key, axis, "\(dayKey) \(hh):00", b?.requestCount ?? 0, b?.pricedRequestCount ?? 0, b?.unpricedRequestCount ?? 0, b?.longContextRequestCount ?? 0, b?.isAlert ?? false, b?.totalTokens ?? 0, b?.totalCostUSD ?? .zero, b?.cacheHitRate))
            }
        } else {
            let byDay = Dictionary(snapshot.dailyBuckets.map { ($0.dayKey, $0) }, uniquingKeysWith: { _, l in l })
            let dayRange: (start: Date, count: Int)?
            switch selection {
            case .custom(let r):
                dayRange = (r.startDate(calendar: calendar) ?? calendar.startOfDay(for: referenceDate), max(1, r.dayCount))
            case .preset(let p) where p == .days7 || p == .days14 || p == .days30:
                let n = (p == .days7 ? 7 : (p == .days14 ? 14 : 30)), today = calendar.startOfDay(for: referenceDate)
                dayRange = (calendar.date(byAdding: .day, value: -(n - 1), to: today) ?? today, n)
            default:
                dayRange = nil
            }
            if let dayRange {
                slots.reserveCapacity(dayRange.count)
                for off in 0..<dayRange.count {
                    let d = calendar.date(byAdding: .day, value: off, to: dayRange.start) ?? dayRange.start.addingTimeInterval(Double(off) * 86_400)
                    let c = calendar.dateComponents([.year, .month, .day], from: d)
                    let mo = c.month ?? 1, day = c.day ?? 1, key = Self.formatCalendarDayKey(year: c.year ?? 1970, month: mo, day: day), b = byDay[key]
                    slots.append(slot(key, "\(Self.twoDigitString(mo))-\(Self.twoDigitString(day))", key, b?.requestCount ?? 0, b?.pricedRequestCount ?? 0, b?.unpricedRequestCount ?? 0, b?.longContextRequestCount ?? 0, b?.isAlert ?? false, b?.totalTokens ?? 0, b?.totalCostUSD ?? .zero, b?.cacheHitRate))
                }
            } else {
                slots = snapshot.dailyBuckets.map { b in
                    slot(b.dayKey, b.dayKey.count >= 10 ? String(b.dayKey.dropFirst(5)) : b.dayKey, b.dayKey, b.requestCount, b.pricedRequestCount, b.unpricedRequestCount, b.longContextRequestCount, b.isAlert, b.totalTokens, b.totalCostUSD, b.cacheHitRate)
                }
            }
        }

        var hasAny = false, hasAlert = false, hasUnpriced = false, rawMax = 0.0
        var hitRates: [Double?] = []; if metric == .hitRate { hitRates.reserveCapacity(slots.count) }
        var points: [UsageTrendPointSnapshot] = []; points.reserveCapacity(slots.count)
        for s in slots {
            let hasPt = s.reqs > 0; if hasPt { hasAny = true }; if s.isAlert { hasAlert = true }; if s.unpriced > 0 { hasUnpriced = true }
            let unpricedOnly = s.reqs > 0 && s.priced == 0
            let val: Double, fmt: String
            switch metric {
            case .cost:
                let c = max(0.0, Self.decimalToDouble(s.cost))
                val = (c.isFinite && !unpricedOnly) ? c : 0.0
                fmt = unpricedOnly ? "—" : Self.formatCostUSD(s.cost)
            case .requests:
                val = Double(max(0, s.reqs)); fmt = Self.formatExactInteger(Int64(s.reqs))
            case .tokens:
                val = Double(max(0, s.tokens)); fmt = Self.formatCCSwitchTokens(s.tokens)
            case .hitRate:
                let r = hasPt ? s.hitRate : nil; hitRates.append(r)
                val = r ?? 0.0; fmt = Self.formatCCSwitchHitRate(r)
            }
            if val > rawMax { rawMax = val }
            points.append(UsageTrendPointSnapshot(
                id: s.id, axisLabel: s.axis, tooltipLabel: s.tip, formattedValue: fmt,
                secondaryDetail: "\(Self.formatExactInteger(Int64(s.reqs))) \(l10n.usageRequestsShort) · \(unpricedOnly ? "—" : Self.formatCostUSD(s.cost))",
                value: val, hasData: metric == .hitRate ? (hasPt && s.hitRate != nil) : hasPt, isAlert: s.isAlert,
                requestCount: s.reqs, pricedRequestCount: s.priced, unpricedRequestCount: s.unpriced, longContextRequestCount: s.longCtx
            ))
        }

        let yMin: Double, yMax: Double, yTicks: [String]
        switch metric {
        case .hitRate:
            let minR = hitRates.compactMap { ($0?.isFinite == true) ? $0 : nil }.min()
            let f = minR.map { let s = floor(($0 - max((1.0 - $0) / 2.0, 0.02)) * 20.0 + 1e-9) / 20.0; return s < 0.5 ? 0.0 : min(s, 0.95) } ?? 0.0
            yMin = f; yMax = 1.0
            yTicks = ["100%", Self.formatCCSwitchHitRate((f + 1.0) / 2.0), "\(Int((f * 100.0).rounded()))%"]
        case .cost:
            let ym = Self.niceAxisCeiling(rawMax > 0 ? rawMax : 1.0)
            yMin = 0.0; yMax = ym; yTicks = [Self.formatAxisCostTick(ym), Self.formatAxisCostTick(ym / 2.0), "$0"]
        case .requests, .tokens:
            let ym = max(1.0, Self.niceAxisCeiling(rawMax > 0 ? rawMax : (metric == .requests ? 4.0 : 1_000.0)))
            yMin = 0.0; yMax = ym; yTicks = [Self.formatCCSwitchTokens(Int64(ym.rounded())), Self.formatCCSwitchTokens(Int64((ym / 2.0).rounded())), "0"]
        }
        return UsageTrendSeriesSnapshot(points: points, yMin: yMin, yMax: yMax, yTickLabels: yTicks, isHourly: useHourly, hasAnyData: hasAny, hasAlertBuckets: hasAlert, hasUnpricedBuckets: hasUnpriced, metric: metric)
    }

    private nonisolated static func niceAxisCeiling(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 1.0 }
        let base = pow(10.0, floor(log10(value))), norm = value / base
        let nice: Double = norm <= 1.0 ? 1.0 : (norm <= 1.5 ? 1.5 : (norm <= 2.0 ? 2.0 : (norm <= 3.0 ? 3.0 : (norm <= 5.0 ? 5.0 : (norm <= 8.0 ? 8.0 : 10.0)))))
        return nice * base
    }

    private nonisolated static func formatAxisCostTick(_ usd: Double) -> String {
        if usd <= 0 { return "$0" }
        if usd >= 10 { return "$\(formatExactInteger(Int64(usd.rounded())))" }
        return usd >= 1 ? "$" + trimTrailingDecimalZeros(formatPositiveFixedDecimal(usd, fractionDigits: 1, suffix: "")) : formatCostUSD(Decimal(usd))
    }

    private nonisolated static func formatCalendarDayKey(year: Int, month: Int, day: Int) -> String {
        let y = min(max(0, year), 9999)
        let ys = y >= 1000 ? "\(y)" : (y >= 100 ? "0\(y)" : (y >= 10 ? "00\(y)" : "000\(y)"))
        return "\(ys)-\(twoDigitString(month))-\(twoDigitString(day))"
    }

    private nonisolated static func twoDigitString(_ value: Int) -> String { let c = min(max(0, value), 99); return c >= 10 ? "\(c)" : "0\(c)" }

    public func localizedScanErrorBanner(l10n: L10n) -> String? {
        guard let kind = telemetryMachine.errorKind else { return nil }
        if let detail = lastScanErrorMessage, !detail.isEmpty { return "\(l10n.usageScanErrorTitle(kind)) · \(detail)" }
        return l10n.usageScanErrorTitle(kind)
    }

    public func pricingStatusPillText(l10n: L10n) -> String {
        if pricingMachine.backoffReason == .proxyBlockedFailClosed { return l10n.usagePricingFailClosed }
        switch pricingMachine.baseline {
        case .bundledOnly: return l10n.usagePricingOffline
        case .remoteCached(let source, _):
            let name = source == .modelsDev ? "models.dev" : "LiteLLM"
            return formattedPricingAge(l10n: l10n).map { "\(name) · \($0)" } ?? name
        }
    }

    // MARK: - Formatting Helpers (Pure, POSIX Decimal, Zero-ICU)

    public nonisolated static func formatCostUSD(_ cost: Decimal?) -> String {
        guard let cost, !cost.isNaN else { return "—" }
        if cost <= .zero { return "$0.00" }
        if cost < usdSubMilliThreshold { return "<$0.001" }
        var src = cost, rnd = Decimal(); let d = cost < usdCentThreshold ? 3 : 2
        NSDecimalRound(&rnd, &src, d, .bankers); return formatDecimalUSD(rnd, fractionDigits: d, grouped: true)
    }

    public nonisolated static func formatDetailedCostUSD(_ cost: Decimal?) -> String {
        guard let cost, !cost.isNaN else { return "—" }
        if cost <= .zero { return "$0.0000" }
        if cost < usdSubTenthMilliThreshold { return "<$0.0001" }
        var src = cost, rnd = Decimal(); NSDecimalRound(&rnd, &src, 4, .bankers)
        return formatDecimalUSD(rnd, fractionDigits: 4, grouped: true)
    }

    public nonisolated static func formatRatePerMillion(_ rate: Decimal) -> String {
        guard !rate.isNaN else { return "—" }
        if rate == .zero { return "$0" }
        var src = rate, rnd = Decimal()
        if rate > .zero && rate < usdTenthDollarThreshold {
            NSDecimalRound(&rnd, &src, 3, .bankers); let f = formatDecimalUSD(rnd, fractionDigits: 3, grouped: false)
            return f.hasSuffix("0") ? String(f.dropLast()) : f
        }
        NSDecimalRound(&rnd, &src, 2, .bankers); return formatDecimalUSD(rnd, fractionDigits: 2, grouped: false)
    }

    private nonisolated static func formatDecimalUSD(_ rounded: Decimal, fractionDigits: Int, grouped: Bool) -> String {
        var copy = rounded; let raw = NSDecimalString(&copy, nil), utf8 = raw.utf8, isNeg = utf8.first == 0x2D
        let body = utf8[(isNeg ? utf8.index(after: utf8.startIndex) : utf8.startIndex)...]
        let dot = body.firstIndex(of: 0x2E), intS = dot.map { body[..<$0] } ?? body[...], fracS = dot.map { body[body.index(after: $0)...] } ?? body[body.endIndex..<body.endIndex]
        let intC = intS.isEmpty ? 1 : intS.count, commas = (grouped && intC > 3) ? (intC - 1) / 3 : 0
        return String(unsafeUninitializedCapacity: 1 + (isNeg ? 1 : 0) + intC + commas + 1 + fractionDigits) { buf in
            var w = 0; buf[w] = 0x24; w += 1; if isNeg { buf[w] = 0x2D; w += 1 }
            if intS.isEmpty { buf[w] = 0x30; w += 1 } else {
                var off = 0; for b in intS { if grouped && off > 0 && (intC - off) % 3 == 0 { buf[w] = 0x2C; w += 1 }; buf[w] = b; w += 1; off += 1 }
            }
            buf[w] = 0x2E; w += 1; var fw = 0
            for b in fracS where fw < fractionDigits { buf[w] = b; w += 1; fw += 1 }
            while fw < fractionDigits { buf[w] = 0x30; w += 1; fw += 1 }
            return w
        }
    }

    public nonisolated static func formatCompactTokens(_ count: Int64) -> String {
        let c = max(0, count)
        if c < 1_000 { return "\(c)" }
        if c < 100_000 { return formatPositiveFixedDecimal(Double(c) / 1_000.0, fractionDigits: 1, suffix: "K") }
        if c < 1_000_000 { return "\(Int64((Double(c) / 1_000.0).rounded(.toNearestOrEven)))K" }
        if c < 100_000_000 { return formatPositiveFixedDecimal(Double(c) / 1_000_000.0, fractionDigits: 2, suffix: "M") }
        if c < 1_000_000_000 { return formatPositiveFixedDecimal(Double(c) / 1_000_000.0, fractionDigits: 1, suffix: "M") }
        return formatPositiveFixedDecimal(Double(c) / 1_000_000_000.0, fractionDigits: 2, suffix: "B")
    }

    public nonisolated static func formatExactInteger(_ count: Int64) -> String {
        let clamped = max(0, count); if clamped == 0 { return "0" }
        var tmp = UInt64(clamped), digits = 0; while tmp > 0 { tmp /= 10; digits += 1 }
        let bytes = digits + (digits - 1) / 3
        return String(unsafeUninitializedCapacity: bytes) { buf in
            var rem = UInt64(clamped), w = bytes, grp = 0
            while rem > 0 { if grp == 3 { w -= 1; buf[w] = 0x2C; grp = 0 }; w -= 1; buf[w] = 0x30 &+ UInt8(rem % 10); rem /= 10; grp += 1 }
            return bytes
        }
    }

    public nonisolated static func formatCacheHitRate(_ rate: Double?) -> String {
        guard let rate, rate.isFinite else { return "—" }
        return formatPositiveFixedDecimal(min(max(rate * 100.0, 0.0), 100.0), fractionDigits: 1, suffix: "%")
    }
    public nonisolated static func formatSpeedNumber(_ tokPerSec: Double?) -> String {
        guard let t = tokPerSec, t.isFinite, t > 0 else { return "—" }; return formatPositiveFixedDecimal(t, fractionDigits: 1, suffix: "")
    }
    public nonisolated static func formatSpeedWithUnit(_ tokPerSec: Double?) -> String {
        guard let t = tokPerSec, t.isFinite, t > 0 else { return "—" }; return formatPositiveFixedDecimal(t, fractionDigits: 1, suffix: " tok/s")
    }
    public nonisolated static func formatLatencyMs(_ ms: Double?) -> String {
        guard let ms, ms.isFinite, ms >= 0 else { return "—" }
        return ms < 1_000.0 ? "\(Int(ms.rounded()))ms" : formatPositiveFixedDecimal(ms / 1_000.0, fractionDigits: 2, suffix: "s")
    }

    public nonisolated static func formatCCSwitchTokens(_ count: Int64) -> String {
        let clamped = max(0, count); if clamped < 10_000 { return formatExactInteger(clamped) }
        let d = Double(clamped), units: [(Double, String)] = [(1_000_000_000.0, "B"), (1_000_000.0, "M"), (1_000.0, "K")]
        for i in units.indices where d >= units[i].0 {
            let raw = d / units[i].0
            if raw >= 999.5, i > 0 { return formatThreeSigFigs(d / units[i - 1].0) + units[i - 1].1 }
            return formatThreeSigFigs(raw) + units[i].1
        }
        return formatExactInteger(clamped)
    }

    private nonisolated static func formatThreeSigFigs(_ value: Double) -> String {
        let v = max(0.0, value); if v >= 99.95 { return "\(Int64(v.rounded(.toNearestOrEven)))" }
        return trimTrailingDecimalZeros(formatPositiveFixedDecimal(v, fractionDigits: v >= 9.995 ? 1 : 2, suffix: ""))
    }

    private nonisolated static func trimTrailingDecimalZeros(_ raw: String) -> String {
        guard raw.contains(".") else { return raw }
        var end = raw.endIndex
        while end > raw.startIndex { let p = raw.index(before: end); if raw[p] == "0" { end = p } else if raw[p] == "." { end = p; break } else { break } }
        return String(raw[..<end])
    }

    public nonisolated static func formatCCSwitchHitRate(_ rate: Double?) -> String {
        guard let rate, rate.isFinite else { return "—" }
        let pct = min(max(rate * 100.0, 0.0), 100.0)
        return pct >= 99.95 ? "100%" : formatPositiveFixedDecimal(pct, fractionDigits: 1, suffix: "%")
    }

    private nonisolated static let maxSafeIntegerSpeedDouble: Double = Double(Int64.max / 2)
    private nonisolated static func formatThroughput(_ tps: Double?, prefix: String, unit: String) -> String {
        guard let tps, tps.isFinite, tps > 0, tps < maxSafeIntegerSpeedDouble else { return "—" }
        if tps >= 1.0 { return "\(prefix)\(formatExactInteger(Int64(tps.rounded(.toNearestOrEven))))\(unit)" }
        return tps < 0.05 ? "\(prefix)<0.1\(unit)" : "\(prefix)\(formatPositiveFixedDecimal(tps, fractionDigits: 1, suffix: ""))\(unit)"
    }

    public nonisolated static func formatCCSwitchEstimatedSpeed(_ tps: Double?) -> String { formatThroughput(tps, prefix: "≈", unit: " tok/s") }
    public nonisolated static func formatExactSpeedInteger(_ tps: Double?) -> String { formatThroughput(tps, prefix: "", unit: " tok/s") }
    public nonisolated static func formatBufferedE2ESpeed(_ tps: Double?, suffix: String = "E2E") -> String { formatThroughput(tps, prefix: "", unit: "/s \(suffix)") }
    public nonisolated static func formatCCSwitchSeconds(_ ms: Double?) -> String { guard let ms, ms.isFinite, ms >= 0 else { return "—" }; return "≈" + formatPositiveFixedDecimal(ms / 1_000.0, fractionDigits: 1, suffix: "s") }
    public nonisolated static func formatExactSeconds(_ ms: Double?) -> String { guard let ms, ms.isFinite, ms >= 0 else { return "—" }; return formatPositiveFixedDecimal(ms / 1_000.0, fractionDigits: 1, suffix: "s") }

    public nonisolated static func formatPrimaryRequestSpeed(_ record: UsageRequestRecord, l10n: L10n? = nil) -> String {
        switch record.speedMeasurementKind {
        case .exactDecode: formatExactSpeedInteger(record.decodeTokensPerSecond)
        case .bufferedE2E: formatBufferedE2ESpeed(record.e2eTokensPerSecond, suffix: l10n?.usageSpeedBufferedSuffix ?? "E2E")
        case .unmeasured: "—"
        }
    }

    public nonisolated static func speedTooltip(for record: UsageRequestRecord, l10n: L10n) -> String {
        switch record.speedMeasurementKind {
        case .exactDecode: l10n.usageSpeedTooltipExactDecode
        case .bufferedE2E: l10n.usageSpeedTooltipBufferedE2E(record.speedExclusionReason)
        case .unmeasured: l10n.usageSpeedExclusionDetail(record.speedExclusionReason ?? .noNativeTiming, hasE2EFallback: false)
        }
    }

    public nonisolated static func formatSignedCostUSD(_ value: Decimal?, hasPricedData: Bool, includeNegativeSign: Bool = true) -> String {
        guard hasPricedData, let value, !value.isNaN else { return "—" }
        if value == .zero { return "$0" }
        let isNeg = value < .zero, mag = formatCostUSD(isNeg ? -value : value)
        return (isNeg && includeNegativeSign) ? "-\(mag)" : mag
    }
    public nonisolated static func formatCompactDollarOrZero(_ value: Decimal, hasPricedData: Bool) -> String {
        guard hasPricedData, !value.isNaN else { return "—" }; return value <= .zero ? "$0" : formatCostUSD(value)
    }
    public nonisolated static func formatAmplification(_ ratio: Double?) -> String {
        guard let ratio, ratio.isFinite, ratio > 0 else { return "—" }; return formatPositiveFixedDecimal(ratio, fractionDigits: 1, suffix: "×")
    }
    public nonisolated static func formatWholePercent(_ ratio: Double?) -> String {
        guard let ratio, ratio.isFinite else { return "—" }; return "\(Int64(min(max(ratio * 100.0, 0.0), 100.0).rounded(.toNearestOrEven)))%"
    }
    public nonisolated static func formatLogTokenTick(_ power10: Int) -> String {
        switch power10 { case ..<0: "0"; case 0: "1"; case 1: "10"; case 2: "100"; case 3: "1K"; case 4: "10K"; case 5: "100K"; case 6: "1M"; case 7: "10M"; case 8: "100M"; case 9: "1B"; default: "10^\(power10)" }
    }
    public nonisolated static func formatLogDollarTick(_ power10: Int) -> String {
        switch power10 { case -4: "$0.0001"; case -3: "$0.001"; case -2: "$0.01"; case -1: "$0.1"; case 0: "$1"; case 1: "$10"; case 2: "$100"; case 3: "$1K"; case 4: "$10K"; default: power10 < -4 ? "<$0.0001" : "$10^\(power10)" }
    }
    public nonisolated static func formatIsoCostLabel(_ ratePerMillion: Double) -> String {
        ratePerMillion < 1.0 ? "$" + formatPositiveFixedDecimal(ratePerMillion, fractionDigits: 1, suffix: "/1M") : "$\(Int64(ratePerMillion.rounded(.toNearestOrEven)))/1M"
    }
    public nonisolated static func formatBlendedRatePerMillion(_ usdPerMillion: Double?) -> String {
        guard let r = usdPerMillion, r.isFinite, r >= 0 else { return "—" }; return r == 0 ? "$0/1M" : "$" + formatPositiveFixedDecimal(r, fractionDigits: r < 10.0 ? 2 : 1, suffix: "/1M")
    }
    private nonisolated static func formatRelativeSessionTime(_ date: Date?, referenceDate: Date, l10n: L10n) -> String {
        guard let date else { return "—" }
        let m = Int(max(0, referenceDate.timeIntervalSince(date)) / 60)
        if m < 1 { return l10n.usageRelativeJustNow }; if m < 60 { return l10n.usageRelativeMinutesAgo(m) }
        let h = m / 60; return h < 24 ? l10n.usageRelativeHoursAgo(h) : l10n.usageRelativeDaysAgo(h / 24)
    }

    private nonisolated static func formatPositiveFixedDecimal(_ value: Double, fractionDigits: Int, suffix: StaticString) -> String {
        let clamped = max(0.0, value), scale: Double = fractionDigits == 1 ? 10.0 : 100.0
        let scaledD = (clamped * scale).rounded(.toNearestOrEven)
        guard scaledD.isFinite, scaledD < Double(UInt64.max / 2) else {
            return String(format: fractionDigits == 1 ? "%.1f%s" : "%.2f%s", locale: posixLocale, clamped, suffix.utf8Start)
        }
        let scaledI = UInt64(scaledD), div: UInt64 = fractionDigits == 1 ? 10 : 100, intP = scaledI / div, fracP = scaledI % div
        var intDigits = 1, tmp = intP / 10; while tmp > 0 { intDigits += 1; tmp /= 10 }
        let sc = suffix.utf8CodeUnitCount
        return String(unsafeUninitializedCapacity: intDigits + 1 + fractionDigits + sc) { buf in
            var rem = intP, w = intDigits; repeat { w -= 1; buf[w] = 0x30 &+ UInt8(rem % 10); rem /= 10 } while rem > 0
            var c = intDigits; buf[c] = 0x2E; c += 1
            if fractionDigits == 1 { buf[c] = 0x30 &+ UInt8(fracP); c += 1 }
            else { buf[c] = 0x30 &+ UInt8(fracP / 10); buf[c + 1] = 0x30 &+ UInt8(fracP % 10); c += 2 }
            if sc > 0 { let s = suffix.utf8Start; for i in 0..<sc { buf[c + i] = s[i] }; c += sc }
            return c
        }
    }

    private nonisolated static let minSafePosixEpochSeconds: Double = -62_135_596_800.0
    private nonisolated static let maxSafePosixEpochSeconds: Double = 253_402_300_799.0

    private nonisolated static func localTm(for date: Date) -> tm? {
        let floored = floor(date.timeIntervalSince1970)
        guard floored.isFinite, floored >= minSafePosixEpochSeconds, floored <= maxSafePosixEpochSeconds else { return nil }
        var epochSec = time_t(floored), local = tm(); return localtime_r(&epochSec, &local) != nil ? local : nil
    }
    public nonisolated static func localYearAndDay(for date: Date) -> (year: Int32, yearDay: Int32) {
        localTm(for: date).map { ($0.tm_year, $0.tm_yday) } ?? (70, 0)
    }

    private nonisolated static func formatCompactRowTimestamp(sameDay: Bool, month: Int, day: Int, hour: Int, minute: Int, second: Int) -> String {
        let hh = clampTwoDigits(hour), mm = clampTwoDigits(minute)
        if sameDay {
            let ss = clampTwoDigits(second)
            return String(unsafeUninitializedCapacity: 8) { b in writeTwoDigits(hh, into: b, at: 0); b[2] = 0x3A; writeTwoDigits(mm, into: b, at: 3); b[5] = 0x3A; writeTwoDigits(ss, into: b, at: 6); return 8 }
        }
        let mo = clampTwoDigits(month), dd = clampTwoDigits(day)
        return String(unsafeUninitializedCapacity: 11) { b in writeTwoDigits(mo, into: b, at: 0); b[2] = 0x2D; writeTwoDigits(dd, into: b, at: 3); b[5] = 0x20; writeTwoDigits(hh, into: b, at: 6); b[8] = 0x3A; writeTwoDigits(mm, into: b, at: 9); return 11 }
    }

    public nonisolated static func formatLocalRequestRowTime(_ date: Date?, referenceYear: Int32, referenceYearDay: Int32) -> String {
        guard let date, let t = localTm(for: date) else { return "—" }
        return formatCompactRowTimestamp(sameDay: t.tm_year == referenceYear && t.tm_yday == referenceYearDay, month: Int(t.tm_mon) + 1, day: Int(t.tm_mday), hour: Int(t.tm_hour), minute: Int(t.tm_min), second: Int(t.tm_sec))
    }

    public nonisolated static func formatRequestRowTime(_ date: Date?, referenceDate: Date, calendar: Calendar = .current) -> String {
        guard let date else { return "—" }
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let r = calendar.dateComponents([.year, .month, .day], from: referenceDate)
        return formatCompactRowTimestamp(sameDay: c.year == r.year && c.month == r.month && c.day == r.day, month: c.month ?? 1, day: c.day ?? 1, hour: c.hour ?? 0, minute: c.minute ?? 0, second: c.second ?? 0)
    }

    public nonisolated static func formatRequestFullTime(_ date: Date?, calendar: Calendar = .current) -> String {
        guard let date else { return "—" }
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date), y = min(max(0, c.year ?? 1970), 9999)
        return String(unsafeUninitializedCapacity: 19) { b in
            b[0] = 0x30 &+ UInt8((y / 1000) % 10); b[1] = 0x30 &+ UInt8((y / 100) % 10); b[2] = 0x30 &+ UInt8((y / 10) % 10); b[3] = 0x30 &+ UInt8(y % 10)
            b[4] = 0x2D; writeTwoDigits(clampTwoDigits(c.month ?? 1), into: b, at: 5); b[7] = 0x2D; writeTwoDigits(clampTwoDigits(c.day ?? 1), into: b, at: 8)
            b[10] = 0x20; writeTwoDigits(clampTwoDigits(c.hour ?? 0), into: b, at: 11); b[13] = 0x3A; writeTwoDigits(clampTwoDigits(c.minute ?? 0), into: b, at: 14)
            b[16] = 0x3A; writeTwoDigits(clampTwoDigits(c.second ?? 0), into: b, at: 17); return 19
        }
    }

    private nonisolated static func formatCompactUTCDateStamp(_ date: Date) -> String {
        let iso = UsageExporter.formatISO8601UTC(date); return iso.count >= 10 ? iso.prefix(10).replacingOccurrences(of: "-", with: "") : "export"
    }
    private nonisolated static func clampTwoDigits(_ value: Int) -> UInt8 { UInt8(min(max(0, value), 99)) }
    private nonisolated static func writeTwoDigits(_ value: UInt8, into b: UnsafeMutableBufferPointer<UInt8>, at i: Int) { b[i] = 0x30 &+ (value / 10); b[i + 1] = 0x30 &+ (value % 10) }

    // MARK: - Private Orchestration

    private func beginHydration(initialIntent: PendingActivationIntent) {
        activationState = .hydrating(pendingIntent: initialIntent)
        let ref = effectiveReferenceDate
        setManagedTask(Task { [weak self] in
            guard let self else { return }
            defer { self.setManagedTask(nil, for: .hydration) }
            let cached = await self.pricingService.loadCachedState(now: ref)
            guard !Task.isCancelled else { return }
            self.completeHydration(catalog: cached.catalog, source: cached.source, isStale: cached.isStale, refreshedAt: cached.lastRefreshedAt)
        }, for: .hydration)
    }

    private func completeHydration(catalog hydratedCatalog: PricingCatalog, source: RemotePricingSource?, isStale: Bool, refreshedAt: Date?) {
        let pendingIntent: PendingActivationIntent
        switch activationState {
        case .hydrating(let i): pendingIntent = i
        case .dormant: pendingIntent = .automatic
        case .active: return
        }
        setManagedTask(nil, for: .hydration); activationState = .active
        if !pricingMachine.baseline.isRemoteCached {
            let changed = self.catalog != hydratedCatalog; self.catalog = hydratedCatalog; self.lastPricingRefreshedAt = refreshedAt
            if let source { _ = pricingMachine.transition(event: .hydratedFromDisk(source: source, isStale: isStale)) }
            self.pricingTierReport = PricingTierAttemptReport.forHydratedCache(source: source, isStale: isStale)
            if changed { self.catalogGeneration &+= 1; clearDerivedDataCaches(); if !rawTurns.isEmpty { rebuildPreparedIndexAndApply() } else { bumpRowDataRevision() } }
            else { bumpRowDataRevision() }
        }
        switch pendingIntent {
        case .automatic: requestScan(origin: .automatic); requestAutoPricingRefresh()
        case .manualRescan: requestScan(origin: .manual)
        case .manualRefreshPrices: executeManualRefreshPrices()
        case .manualRescanAndAutoPricing: requestScan(origin: .manual); requestAutoPricingRefresh()
        case .autoScanAndManualRefreshPrices: requestScan(origin: .automatic); executeManualRefreshPrices()
        case .manualRescanAndManualRefreshPrices: requestScan(origin: .manual); executeManualRefreshPrices()
        }
    }

    private func executeManualRefreshPrices() {
        setManagedTask(nil, for: .backoff); backoffUntil = nil; pricingTriggerOrigin = .manual
        if case .fetchRemote(let force) = pricingMachine.transition(event: .forceRefreshRequested) { launchPricingRefreshTask(force: force) }
    }

    private func reconcileBackoffAndTTL(now: Date) {
        if let until = backoffUntil, now >= until { setManagedTask(nil, for: .backoff); backoffUntil = nil; _ = pricingMachine.transition(event: .backoffElapsed) }
        if let lastRefreshed = lastPricingRefreshedAt, now.timeIntervalSince(lastRefreshed) >= pricingService.ttl { _ = pricingMachine.transition(event: .cacheExpired) }
    }

    private func requestScan(origin: UsageTriggerOrigin) {
        if origin == .manual { scanTriggerOrigin = .manual } else if scanTriggerOrigin == .none { scanTriggerOrigin = .automatic }
        if telemetryMachine.transition(event: .scanRequested) == .startScan { launchScanTask() }
    }

    private func requestAutoPricingRefresh() {
        reconcileBackoffAndTTL(now: effectiveReferenceDate)
        if pricingTriggerOrigin == .none { pricingTriggerOrigin = .automatic }
        let effect = pricingMachine.transition(event: .autoRefreshRequested)
        if case .fetchRemote(let force) = effect { launchPricingRefreshTask(force: force) }
        else if pricingTriggerOrigin == .automatic && !pricingMachine.isRefreshing { pricingTriggerOrigin = .none }
    }

    private func launchScanTask(forcedScope: UsageCollectionScope? = nil) {
        _ = Self.nextNonZeroGen(&nextScanTaskID); let gen = Self.nextNonZeroGen(&scanGeneration)
        activeScanTaskID = nextScanTaskID
        let ref = effectiveReferenceDate, timeout = scanTimeoutSeconds, collectorRef = collector, overrideCollect = collectOverride
        let scope: UsageCollectionScope = forcedScope ?? (enableIO && rawTurns.isEmpty && lastCollectionResult == nil ? .recentPriority(windowSeconds: Self.coldStartRecentWindowSeconds) : .full)
        setManagedTask(Task { [weak self] in
            guard let self else { return }
            defer { if self.scanGeneration == gen { self.setManagedTask(nil, for: .scan) } }
            do {
                let result = try await Self.runWithTimeout(seconds: timeout, timeoutError: .scanTimedOut(seconds: timeout)) {
                    if let overrideCollect { return try await overrideCollect(ref) }
                    return try await collectorRef.collect(now: ref, scope: scope)
                }
                guard self.scanGeneration == gen else { return }
                guard !Task.isCancelled else { self.activeScanTaskID = 0; self.scanTriggerOrigin = .none; self.restoreTelemetryStateAfterCancellation(); return }
                self.handleScanSucceeded(result, completedScope: scope)
            } catch is CancellationError {
                guard self.scanGeneration == gen else { return }
                self.activeScanTaskID = 0; self.scanTriggerOrigin = .none; self.restoreTelemetryStateAfterCancellation()
            } catch {
                guard self.scanGeneration == gen else { return }
                if Task.isCancelled { self.activeScanTaskID = 0; self.scanTriggerOrigin = .none; self.restoreTelemetryStateAfterCancellation(); return }
                self.handleScanFailed(error)
            }
        }, for: .scan)
    }

    private func restoreTelemetryStateAfterCancellation() {
        if case .scanning(let prev, _) = telemetryMachine.state {
            telemetryMachine = UsageTelemetryMachine(initialState: prev == .none ? .idle : .ready(presence: prev))
            syncPermissionRecheckMonitoring(); syncAutoRefreshLoop()
        }
    }

    private func handleScanSucceeded(_ result: UsageCollectionResult, completedScope: UsageCollectionScope = .full) {
        activeScanTaskID = 0; hasLoggedPermissionDenied = false
        let ignorePartial = result.isPartialHydration && !rawTurns.isEmpty && (lastCollectionResult?.isPartialHydration == false)
        if !ignorePartial {
            lastCollectionResult = result; lastScanErrorMessage = nil
            if !result.turns.isEmpty { lastValidSnapshotAt = result.collectedAt }
            let currentKey = currentPreparedCacheKey
            let unchanged: Bool = {
                guard result.conversationMetadata == rawConversationMetadata else { return false }
                if let rev = result.contentRevision, let lastRev = lastHandledContentRevision, rev == lastRev, result.turns.count == rawTurns.count { return true }
                guard result.scannedDatabases == 0, result.scannedTranscripts == 0, result.turns.count == rawTurns.count else { return false }
                return result.turns == rawTurns
            }()
            if unchanged {
                if let prepared = preparedIndex, prepared.key == currentKey {
                    let liveCounts = prepared.index.windowCounts(now: result.collectedAt)
                    if let cached = precomputedRanges, cached.key == currentKey, cached.bundle.windowCounts == liveCounts {
                        let sel = navigationMachine.timeWindowSelection
                        if sel.preset?.directTimeRange == nil {
                            let liveRange = prepared.index.windowRange(for: sel, now: result.collectedAt), cachedEntry = windowSelectionSnapshotCache[sel]
                            if cachedEntry?.key != currentKey || cachedEntry?.windowRange != liveRange || activeWindowRange != liveRange || activeTimeWindowSelection != sel {
                                commitSelectionFromPreparedIndex(index: prepared.index, cacheKey: currentKey, selection: sel, now: result.collectedAt)
                            }
                        }
                    } else { reslicePreparedIndexAndApply(index: prepared.index, cacheKey: currentKey, liveCounts: liveCounts, now: result.collectedAt, upTo: .days30, isInteractive: false) }
                } else if hasManagedTask(.aggregation) && inFlightRebuildKey == currentKey {
                } else if !rawTurns.isEmpty { rebuildPreparedIndexAndApply(now: result.collectedAt) }
            } else {
                let oldT = rawTurns, oldM = rawConversationMetadata
                rawTurns = result.turns; rawConversationMetadata = result.conversationMetadata
                releaseInBackground(oldT); releaseInBackground(oldM)
                lastHandledContentRevision = result.isPartialHydration ? nil : result.contentRevision
                rawTurnsGeneration &+= 1; windowSelectionSnapshotCache.removeAll(keepingCapacity: true); windowSelectionCacheOrder.removeAll(keepingCapacity: true)
                rebuildPreparedIndexAndApply(now: result.collectedAt)
            }
        }
        logApp(.info, "Usage scan completed (turns=\(result.turns.count), dbs=\(result.scannedDatabases), transcripts=\(result.scannedTranscripts), cacheHits=\(result.cacheHits), busySkipped=\(result.skippedBusyDatabases), busySummarySkipped=\(result.skippedBusySummaryDBs), partial=\(result.isPartialHydration))")

        let nextEffect = telemetryMachine.transition(event: .scanSucceeded(isEmpty: rawTurns.isEmpty))
        syncPermissionRecheckMonitoring(); syncAutoRefreshLoop()
        if nextEffect == .startScan { launchScanTask(forcedScope: .full); return }
        if result.isPartialHydration && completedScope != .full, telemetryMachine.transition(event: .scanRequested) == .startScan { launchScanTask(forcedScope: .full); return }
        let completedOrigin = scanTriggerOrigin; scanTriggerOrigin = .none
        if completedOrigin == .manual { flashConfirmation(.rescan) }
    }

    private func handleScanFailed(_ error: any Error) {
        activeScanTaskID = 0
        let kind = (error as? AntigravityUsageCollectorError)?.scanErrorKind ?? .ioFailure
        lastScanErrorMessage = error.localizedDescription
        if kind == .permissionDenied && hasLoggedPermissionDenied && scanTriggerOrigin != .manual {
            logApp(.debug, "Usage telemetry scan retry still lacks Full Disk Access: \(error.localizedDescription)")
        } else {
            if kind == .permissionDenied { hasLoggedPermissionDenied = true }
            Self.logger.error("Usage telemetry scan failed (\(kind.rawValue, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            logApp(.error, "Usage telemetry scan failed (\(kind.rawValue)): \(error.localizedDescription)")
        }
        let nextEffect = telemetryMachine.transition(event: .scanFailed(kind: kind))
        syncPermissionRecheckMonitoring(); syncAutoRefreshLoop()
        if nextEffect == .startScan { launchScanTask(); return }
        scanTriggerOrigin = .none
    }

    private func launchPricingRefreshTask(force: Bool) {
        let gen = Self.nextNonZeroGen(&pricingGeneration)
        let ref = effectiveReferenceDate, timeout = pricingRefreshTimeoutSeconds, ps = pricingService, origin = pricingTriggerOrigin
        setManagedTask(Task { [weak self] in
            guard let self else { return }
            defer { if self.pricingGeneration == gen { self.setManagedTask(nil, for: .pricing) } }
            do {
                let outcomeRoute = await self.resolveEffectivePricingRoutePreflightAsync()
                guard self.pricingGeneration == gen else { return }
                guard !Task.isCancelled else { self.pricingTriggerOrigin = .none; self.restorePricingStateAfterCancellation(); return }
                let policy: PricingNetworkPolicy
                switch outcomeRoute {
                case .blockedFailClosed:
                    policy = .blockedFailClosed
                case .route(let r, let note):
                    if let note { self.logApp(origin == .manual ? .warning : .debug, note) }
                    policy = Self.pricingPolicy(from: r)
                }
                self.logApp(.debug, "Starting pricing refresh (force=\(force), policy=\(Self.policyDescription(policy)))")
                let outcome = try await Self.runWithTimeout(seconds: timeout, timeoutError: .pricingRefreshTimedOut(seconds: timeout)) { try await ps.refreshRemote(policy: policy, now: ref) }
                guard self.pricingGeneration == gen else { return }
                guard !Task.isCancelled else { self.pricingTriggerOrigin = .none; self.restorePricingStateAfterCancellation(); return }
                self.handlePricingRefreshSucceeded(outcome)
            } catch is CancellationError {
                guard self.pricingGeneration == gen else { return }
                self.pricingTriggerOrigin = .none; self.restorePricingStateAfterCancellation()
            } catch {
                guard self.pricingGeneration == gen else { return }
                if Task.isCancelled { self.pricingTriggerOrigin = .none; self.restorePricingStateAfterCancellation(); return }
                self.handlePricingRefreshFailed(error)
            }
        }, for: .pricing)
    }

    private func restorePricingStateAfterCancellation() {
        if case .refreshing(let baseline, _) = pricingMachine.state { pricingMachine = PricingCatalogMachine(initialState: .idle(baseline)) }
    }

    private func handlePricingRefreshSucceeded(_ outcome: PricingRefreshOutcome) {
        setManagedTask(nil, for: .backoff); backoffUntil = nil; lastPricingErrorMessage = nil
        let changed = !outcome.wasNotModified || catalog != outcome.catalog
        catalog = outcome.catalog; lastPricingRefreshedAt = outcome.refreshedAt; pricingTierReport = outcome.tierReport
        if changed { catalogGeneration &+= 1; clearDerivedDataCaches(); rebuildPreparedIndexAndApply() } else { bumpRowDataRevision() }
        logApp(.info, "Pricing catalog refreshed (source=\(outcome.source.rawValue), notModified=\(outcome.wasNotModified), models=\(outcome.catalog.totalModelCount))")
        let next = pricingMachine.transition(event: outcome.wasNotModified ? .refreshNotModified(source: outcome.source) : .refreshSucceeded(source: outcome.source))
        if case .fetchRemote(let nf) = next { launchPricingRefreshTask(force: nf); return }
        let origin = pricingTriggerOrigin; pricingTriggerOrigin = .none
        if origin == .manual { flashConfirmation(.refreshPrices) }
    }

    private func handlePricingRefreshFailed(_ error: any Error) {
        let pe = error as? PricingRefreshError, reason: PricingRefreshFailureKind = pe?.failureKind ?? .networkError
        lastPricingErrorMessage = error.localizedDescription
        pricingTierReport = pe?.tierReport ?? PricingTierAttemptReport.externalFailure(reason, hasRemoteCache: pricingMachine.baseline.isRemoteCached)
        Self.logger.warning("Pricing refresh failed (\(reason.rawValue, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        logApp(.warning, "Pricing refresh failed (\(reason.rawValue)): \(error.localizedDescription)")
        if case .fetchRemote(let nf) = pricingMachine.transition(event: .refreshFailed(reason: reason)) { launchPricingRefreshTask(force: nf); return }
        pricingTriggerOrigin = .none; scheduleBackoffTimer(from: effectiveReferenceDate)
    }

    private func scheduleBackoffTimer(from now: Date) {
        let interval = pricingService.backoffInterval; backoffUntil = now.addingTimeInterval(interval)
        setManagedTask(Task { [weak self] in
            if interval > 0 { do { try await Task.sleep(for: .seconds(interval)) } catch { return } }
            guard !Task.isCancelled, let self else { return }
            self.setManagedTask(nil, for: .backoff); self.backoffUntil = nil
            _ = self.pricingMachine.transition(event: .backoffElapsed)
        }, for: .backoff)
    }

    private var currentPreparedCacheKey: PreparedCacheKey { PreparedCacheKey(turnsGeneration: rawTurnsGeneration, catalogGeneration: catalogGeneration) }

    private func applySelectedTimeWindowChange() {
        if rawTurns.isEmpty, let overrideSnapshot { commitOverrideSnapshot(overrideSnapshot); return }
        let cacheKey = currentPreparedCacheKey, ref = effectiveReferenceDate, sel = navigationMachine.timeWindowSelection
        if sel.preset?.directTimeRange == nil, let prepared = preparedIndex, prepared.key == cacheKey {
            commitSelectionFromPreparedIndex(index: prepared.index, cacheKey: cacheKey, selection: sel, now: ref); return
        }
        let targetRange = sel.equivalentTimeRange
        if let cached = precomputedRanges, cached.key == cacheKey {
            if overrideReferenceDate != nil {
                let s = cached.bundle[targetRange]
                commitActiveWindowSnapshot(s, windowRange: 0..<s.requests.count, preSortedModels: sortKey == .costDescending ? s.models : nil, resetScroll: false); return
            }
            if let prepared = preparedIndex, prepared.key == cacheKey {
                let liveCounts = prepared.index.windowCounts(now: ref)
                if cached.bundle.windowCounts == liveCounts || cached.bundle.windowCounts[targetRange] == liveCounts[targetRange] {
                    let s = cached.bundle[targetRange]
                    commitActiveWindowSnapshot(s, windowRange: 0..<s.requests.count, preSortedModels: sortKey == .costDescending ? s.models : nil, resetScroll: false); return
                }
                reslicePreparedIndexAndApply(index: prepared.index, cacheKey: cacheKey, liveCounts: liveCounts, now: ref, upTo: targetRange, isInteractive: true); return
            }
        }
        if let prepared = preparedIndex, prepared.key == cacheKey {
            reslicePreparedIndexAndApply(index: prepared.index, cacheKey: cacheKey, liveCounts: prepared.index.windowCounts(now: ref), now: ref, upTo: .all, isInteractive: true); return
        }
        if hasManagedTask(.aggregation) { return }
        rebuildPreparedIndexAndApply(now: ref)
    }

    private func cacheWindowSelectionSnapshot(_ entry: PresetSnapshotCacheEntry) {
        if let idx = windowSelectionCacheOrder.firstIndex(of: entry.selection) { windowSelectionCacheOrder.remove(at: idx) }
        windowSelectionCacheOrder.append(entry.selection); windowSelectionSnapshotCache[entry.selection] = entry
        while windowSelectionCacheOrder.count > Self.maxWindowSelectionCacheEntries {
            windowSelectionSnapshotCache.removeValue(forKey: windowSelectionCacheOrder.removeFirst())
        }
    }

    private func commitSelectionFromPreparedIndex(index: UsagePreparedIndex, cacheKey: PreparedCacheKey, selection: UsageTimeWindowSelection, now refDate: Date) {
        let liveRange = index.windowRange(for: selection, now: refDate)
        if let cached = windowSelectionSnapshotCache[selection], cached.key == cacheKey, cached.windowRange == liveRange {
            activeSnapshotKey = cacheKey
            commitActiveWindowSnapshot(cached.snapshot, windowRange: liveRange, preSortedModels: sortKey == .costDescending ? cached.snapshot.models : nil, resetScroll: false); return
        }
        let computed = index.aggregate(selection: selection, now: refDate)
        cacheWindowSelectionSnapshot(PresetSnapshotCacheEntry(key: cacheKey, selection: selection, windowRange: liveRange, snapshot: computed))
        activeSnapshotKey = cacheKey
        commitActiveWindowSnapshot(computed, windowRange: liveRange, preSortedModels: sortKey == .costDescending ? computed.models : nil, resetScroll: false)
    }

    private func cancelPendingAggregation() { setManagedTask(nil, for: .aggregation); inFlightRebuildKey = nil; inFlightReslice = nil; _ = Self.nextNonZeroGen(&aggregationGeneration) }
    private func cancelPendingRequestFilter() { setManagedTask(nil, for: .requestFilter); _ = Self.nextNonZeroGen(&requestFilterGeneration) }

    private nonisolated static func buildPreparedIndexAndBundle(
        turns: [RawUsageTurn], metadata: [String: UsageConversationMetadata], catalog: PricingCatalog, previous: UsagePreparedIndex?, referenceDate: Date
    ) -> (index: UsagePreparedIndex, bundle: UsageTimeRangeSnapshotBundle) {
        let index: UsagePreparedIndex = if let previous {
            UsageAggregator.updatePreparedIndex(previous: previous, turns: turns, pricingCatalog: catalog, calendar: .current, conversationMetadata: metadata).index
        } else {
            UsageAggregator.prepareIndex(turns: turns, catalog: catalog, assumeDeduplicated: true, conversationMetadata: metadata)
        }
        return (index, index.aggregateAllRanges(now: referenceDate))
    }

    private func applyBuiltPreparedBundle(
        index: UsagePreparedIndex, bundle: UsageTimeRangeSnapshotBundle, cacheKey: PreparedCacheKey, referenceDate: Date,
        preSelectionEntry: PresetSnapshotCacheEntry? = nil, expectedSelection: UsageTimeWindowSelection? = nil, expectedModelSort: UsageModelSortKey? = nil,
        preSortedModels: [ModelUsageSummary]? = nil, preFiltered: (modelFilter: String?, timingFilter: UsageRequestTimingFilter, sortKey: UsageRequestSortKey, indices: [Int32]?)? = nil
    ) {
        replacePreparedIndex(with: (cacheKey, index)); replacePrecomputedRanges(with: PrecomputedRangesCache(key: cacheKey, bundle: bundle)); clearDerivedDataCaches()
        if let preSelectionEntry { cacheWindowSelectionSnapshot(preSelectionEntry) }
        activeSnapshotKey = cacheKey
        let liveSel = navigationMachine.timeWindowSelection
        if let expectedSelection, liveSel == expectedSelection, let expectedModelSort, sortKey == expectedModelSort {
            let snap = preSelectionEntry?.snapshot ?? bundle[liveSel.equivalentTimeRange]
            let wr = preSelectionEntry?.windowRange ?? (0..<snap.requests.count)
            commitActiveWindowSnapshot(snap, windowRange: wr, preSortedModels: preSortedModels, preFilteredIndices: preFiltered, resetScroll: false)
        } else if liveSel.preset?.directTimeRange == nil {
            commitSelectionFromPreparedIndex(index: index, cacheKey: cacheKey, selection: liveSel, now: referenceDate)
        } else {
            let liveSnap = bundle[liveSel.equivalentTimeRange]
            commitActiveWindowSnapshot(liveSnap, windowRange: 0..<liveSnap.requests.count, preSortedModels: sortKey == .costDescending ? liveSnap.models : nil, resetScroll: false)
        }
    }

    private func rebuildPreparedIndexAndApply(now: Date? = nil) {
        cancelPendingAggregation()
        if rawTurns.isEmpty, let overrideSnapshot { commitOverrideSnapshot(overrideSnapshot); return }
        let turns = rawTurns, metadata = rawConversationMetadata, activeCatalog = catalog
        let cacheKey = currentPreparedCacheKey, ref = now ?? effectiveReferenceDate
        let prevDelta: UsagePreparedIndex? = (preparedIndex?.key.catalogGeneration == cacheKey.catalogGeneration) ? preparedIndex?.index : nil

        if turns.isEmpty {
            let empty = UsageAggregateSnapshot.empty(timeRange: selectedTimeRange, generatedAt: ref, hasConversationMetadata: !metadata.isEmpty)
            replacePreparedIndex(with: nil); replacePrecomputedRanges(with: nil); clearDerivedDataCaches()
            activeSnapshotKey = cacheKey; commitActiveWindowSnapshot(empty, windowRange: 0..<0, resetScroll: false); return
        }

        if enableIO && turns.count >= Self.backgroundAggregationThreshold {
            let gen = aggregationGeneration, expSel = navigationMachine.timeWindowSelection, expTab = activeTab, expMSort = sortKey
            let expMFilter = selectedRequestModelFilter, expTFilter = requestTimingFilter, expRSort = requestSortKey, hasExtra = hasActiveRequestLevelScopeFilters
            inFlightRebuildKey = cacheKey
            setManagedTask(Task.detached(priority: .userInitiated) { [weak self] in
                guard !Task.isCancelled else { return }
                let (index, bundle) = Self.buildPreparedIndexAndBundle(turns: turns, metadata: metadata, catalog: activeCatalog, previous: prevDelta, referenceDate: ref)
                guard !Task.isCancelled else { return }
                var preEntry: PresetSnapshotCacheEntry? = nil
                let expSnap: UsageAggregateSnapshot, expWR: Range<Int>
                if expSel.preset?.directTimeRange == nil {
                    let s = index.aggregate(selection: expSel, now: ref), r = index.windowRange(for: expSel, now: ref)
                    preEntry = PresetSnapshotCacheEntry(key: cacheKey, selection: expSel, windowRange: r, snapshot: s); expSnap = s; expWR = r
                } else { expSnap = bundle[expSel.equivalentTimeRange]; expWR = 0..<expSnap.requests.count }
                let preSorted = (expMSort == .costDescending) ? expSnap.models : expSnap.sortedModels(by: expMSort)
                let preEff = expMFilter.flatMap { f in expSnap.models.contains(where: { $0.canonicalFamilyID == f }) ? f : nil }
                let shouldPre = !hasExtra && ((expTab == .requests) || (preEff == nil && expTFilter == .all && expRSort == .timeDescending))
                let preIdx: [Int32]? = (shouldPre && !(preEff == nil && expTFilter == .all && expRSort == .timeDescending))
                    ? index.filterAndSortRequestIndices(in: expWR, calendar: .current, modelFamilyID: preEff, timingFilter: expTFilter, sortKey: expRSort) : nil
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard !Task.isCancelled, let self, self.aggregationGeneration == gen else { return }
                    self.setManagedTask(nil, for: .aggregation); self.inFlightRebuildKey = nil; self.inFlightReslice = nil
                    self.applyBuiltPreparedBundle(
                        index: index, bundle: bundle, cacheKey: cacheKey, referenceDate: ref, preSelectionEntry: preEntry,
                        expectedSelection: expSel, expectedModelSort: expMSort, preSortedModels: preSorted,
                        preFiltered: shouldPre ? (modelFilter: preEff, timingFilter: expTFilter, sortKey: expRSort, indices: preIdx) : nil
                    )
                }
            }, for: .aggregation)
            return
        }
        let (index, bundle) = Self.buildPreparedIndexAndBundle(turns: turns, metadata: metadata, catalog: activeCatalog, previous: prevDelta, referenceDate: ref)
        applyBuiltPreparedBundle(index: index, bundle: bundle, cacheKey: cacheKey, referenceDate: ref)
    }

    private func applyReslicedBundle(index: UsagePreparedIndex, bundle: UsageTimeRangeSnapshotBundle, cacheKey: PreparedCacheKey, referenceDate: Date) {
        replacePrecomputedRanges(with: PrecomputedRangesCache(key: cacheKey, bundle: bundle))
        let sel = navigationMachine.timeWindowSelection
        if sel.preset?.directTimeRange == nil { commitSelectionFromPreparedIndex(index: index, cacheKey: cacheKey, selection: sel, now: referenceDate); return }
        let liveRange = sel.equivalentTimeRange, liveSnap = bundle[liveRange], liveWR = 0..<liveSnap.requests.count
        let already = (activeSnapshotKey == cacheKey && snapshot.timeRange == liveRange && activeWindowRange == liveWR && activeTimeWindowSelection == sel)
        activeSnapshotKey = cacheKey
        if !already { commitActiveWindowSnapshot(liveSnap, windowRange: liveWR, preSortedModels: sortKey == .costDescending ? liveSnap.models : nil, resetScroll: false) }
    }

    private func reslicePreparedIndexAndApply(
        index: UsagePreparedIndex, cacheKey: PreparedCacheKey, liveCounts: UsageTimeRangeWindowCounts,
        now referenceDate: Date, upTo maxRange: UsageTimeRange, isInteractive: Bool
    ) {
        let prevCache = (precomputedRanges?.key == cacheKey) ? precomputedRanges : nil
        let target: ResliceTarget, workCount: Int
        if let prevCache {
            let p = prevCache.bundle.windowCounts
            target = ResliceTarget(key: cacheKey, day24h: liveCounts.day24h != p.day24h ? liveCounts.day24h : nil, days7: maxRange != .day24h && liveCounts.days7 != p.days7 ? liveCounts.days7 : nil, days30: (maxRange == .days30 || maxRange == .all) && liveCounts.days30 != p.days30 ? liveCounts.days30 : nil, all: maxRange == .all && liveCounts.all != p.all ? liveCounts.all : nil)
            workCount = UsagePreparedIndex.resliceWorkCount(from: p, to: liveCounts, upTo: maxRange)
        } else {
            target = ResliceTarget(key: cacheKey, day24h: liveCounts.day24h, days7: liveCounts.days7, days30: liveCounts.days30, all: liveCounts.all); workCount = index.records.count
        }
        if hasManagedTask(.aggregation), let active = inFlightReslice, active.target == target || (!isInteractive && active.isInteractive) { return }

        if enableIO && (!isInteractive || workCount >= Self.backgroundResliceThreshold) {
            cancelPendingAggregation(); let gen = aggregationGeneration; inFlightReslice = InFlightReslice(target: target, isInteractive: isInteractive)
            setManagedTask(Task.detached(priority: isInteractive ? .userInitiated : .utility) { [weak self] in
                guard !Task.isCancelled else { return }
                let bundle = prevCache.map { index.resliceChangedRanges(from: $0.bundle, now: referenceDate, upTo: maxRange) } ?? index.aggregateAllRanges(now: referenceDate)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard !Task.isCancelled, let self, self.aggregationGeneration == gen else { return }
                    self.setManagedTask(nil, for: .aggregation); self.inFlightReslice = nil
                    self.applyReslicedBundle(index: index, bundle: bundle, cacheKey: cacheKey, referenceDate: referenceDate)
                }
            }, for: .aggregation)
            return
        }
        cancelPendingAggregation()
        let bundle = prevCache.map { index.resliceChangedRanges(from: $0.bundle, now: referenceDate, upTo: maxRange) } ?? index.aggregateAllRanges(now: referenceDate)
        applyReslicedBundle(index: index, bundle: bundle, cacheKey: cacheKey, referenceDate: referenceDate)
    }

    internal func loadSyntheticTurnsForSmoke(_ turns: [RawUsageTurn], conversationMetadata: [String: UsageConversationMetadata] = [:], collectedAt: Date) {
        let rev = (lastHandledContentRevision ?? 0) &+ 1
        handleScanSucceeded(UsageCollectionResult(turns: UsageAggregator.deduplicateTurns(turns), scannedDatabases: 1, scannedTranscripts: 0, skippedBusyDatabases: 0, cacheHits: 0, collectedAt: collectedAt, contentRevision: rev, conversationMetadata: conversationMetadata))
    }
    internal func simulateCacheHitAutoRefreshForSmoke(collectedAt: Date) {
        handleScanSucceeded(UsageCollectionResult(turns: rawTurns, scannedDatabases: 0, scannedTranscripts: 0, skippedBusyDatabases: 0, cacheHits: 1, collectedAt: collectedAt, contentRevision: lastHandledContentRevision, conversationMetadata: rawConversationMetadata))
    }
    internal var hasPendingAsyncWorkForSmoke: Bool { hasManagedTask(.aggregation) || hasManagedTask(.requestFilter) }
    internal var aggregationGenerationForSmoke: UInt64 { aggregationGeneration }

    private func replacePreparedIndex(with next: (key: PreparedCacheKey, index: UsagePreparedIndex)?) { let p = preparedIndex; preparedIndex = next; if let p { releaseInBackground(p.index) } }
    private func replacePrecomputedRanges(with next: PrecomputedRangesCache?) { let p = precomputedRanges; precomputedRanges = next; if let p { releaseInBackground(p) } }

    private func clearDerivedDataCaches() {
        rowSnapshotCache = nil; revisionCaches = RevisionDerivedCaches()
        windowSelectionSnapshotCache.removeAll(keepingCapacity: true); windowSelectionCacheOrder.removeAll(keepingCapacity: true)
        rowSnapshotsByKey.removeAll(keepingCapacity: true)
        if !requestQueryCache.isEmpty { let old = requestQueryCache; requestQueryCache.removeAll(keepingCapacity: true); requestQueryCacheOrder.removeAll(keepingCapacity: true); releaseInBackground(old) }
    }

    private func cacheRequestQueryResult(_ indices: [Int32], for key: RequestQueryCacheKey) {
        if let idx = requestQueryCacheOrder.firstIndex(of: key) { requestQueryCacheOrder.remove(at: idx) }
        requestQueryCacheOrder.append(key); requestQueryCache[key] = indices
        while requestQueryCacheOrder.count > Self.maxRequestQueryCacheEntries { requestQueryCache.removeValue(forKey: requestQueryCacheOrder.removeFirst()) }
    }

    private func releaseInBackground<T: Sendable>(_ value: T) { if enableIO { Task.detached(priority: .utility) { _ = value } } }

    private func commitOverrideSnapshot(_ overrideSnapshot: UsageAggregateSnapshot) {
        activeTimeWindowSelection = navigationMachine.timeWindowSelection; snapshot = overrideSnapshot
        let nextHero = UsageHeroMetricSnapshot(from: overrideSnapshot); if heroMetrics != nextHero { heroMetrics = nextHero }
        let hasReqs = !overrideSnapshot.requests.isEmpty; if hasRequestsInWindow != hasReqs { hasRequestsInWindow = hasReqs }
        sortedModels = overrideSnapshot.sortedModels(by: sortKey); syncSidebarBadgeTone()
        syncOverrideRequestIndexes(from: overrideSnapshot, resetScroll: false); bumpRowDataRevision()
        onTodayEstimatedCostUpdated?(todayEstimatedCostUSD, overrideReferenceDate ?? Date())
    }

    private var effectiveAppliedSearchQuery: String {
        switch searchMachine.phase { case .applying(let q, _), .applied(let q, _): q; case .idle, .debouncing: "" }
    }
    private var hasActiveRequestLevelScopeFilters: Bool {
        navigationMachine.focusedBucketID != nil || navigationMachine.heatmapDrillState.isActive
            || navigationMachine.requestAttributionFilter != nil || navigationMachine.requestDiagnosticFilter != .all || !effectiveAppliedSearchQuery.isEmpty
    }

    private func commitActiveWindowSnapshot(
        _ updated: UsageAggregateSnapshot, windowRange: Range<Int>, preSortedModels: [ModelUsageSummary]? = nil,
        preFilteredIndices: (modelFilter: String?, timingFilter: UsageRequestTimingFilter, sortKey: UsageRequestSortKey, indices: [Int32]?)? = nil, resetScroll: Bool
    ) {
        cancelPendingRequestFilter(); activeWindowRange = windowRange; activeTimeWindowSelection = navigationMachine.timeWindowSelection; snapshot = updated
        let nextHero = UsageHeroMetricSnapshot(from: updated); if heroMetrics != nextHero { heroMetrics = nextHero }
        let hasReqs = !updated.requests.isEmpty; if hasRequestsInWindow != hasReqs { hasRequestsInWindow = hasReqs }
        sortedModels = preSortedModels ?? updated.sortedModels(by: sortKey)
        let modelOptions = Self.buildModelFilterOptions(from: updated.models); if availableRequestModels != modelOptions { availableRequestModels = modelOptions }
        syncSidebarBadgeTone()
        if let liveFilter = selectedRequestModelFilter, !modelOptions.contains(where: { $0.canonicalFamilyID == liveFilter }) {
            selectedRequestModelFilter = nil; bumpRowDataRevision(); return
        }
        if let pre = preFilteredIndices, !hasActiveRequestLevelScopeFilters, selectedRequestModelFilter == pre.modelFilter, requestTimingFilter == pre.timingFilter, requestSortKey == pre.sortKey {
            if let indices = pre.indices, (pre.modelFilter != nil || pre.timingFilter != .all || pre.sortKey != .timeDescending) {
                cacheRequestQueryResult(indices, for: RequestQueryCacheKey(
                    snapshotKey: activeSnapshotKey, windowRange: windowRange, timeWindowSelection: navigationMachine.timeWindowSelection,
                    modelFilter: pre.modelFilter, timingFilter: pre.timingFilter, focusedBucketID: nil, heatmapDrillFilter: nil,
                    diagnosticFilter: .all, attributionFilter: nil, searchQuery: "", sortKey: pre.sortKey
                ))
            }
            commitFilteredRequestIndices(pre.indices, resetScroll: resetScroll, searchGeneration: nil)
        } else { refreshFilteredRequests(resetScroll: resetScroll) }
        bumpRowDataRevision()
        onTodayEstimatedCostUpdated?(todayEstimatedCostUSD, overrideReferenceDate ?? Date())
    }

    private func syncOverrideRequestIndexes(from snapshot: UsageAggregateSnapshot, resetScroll: Bool) {
        var byKey: [TurnKey: (record: UsageRequestRecord, index: Int)] = [:]; byKey.reserveCapacity(snapshot.requests.count)
        for (i, r) in snapshot.requests.enumerated() { byKey[r.turnKey] = (r, i) }
        overrideRequestByKey = byKey; activeWindowRange = 0..<snapshot.requests.count
        let options = Self.buildModelFilterOptions(from: snapshot.models); if availableRequestModels != options { availableRequestModels = options }
        if let f = selectedRequestModelFilter, !availableRequestModels.contains(where: { $0.canonicalFamilyID == f }) { selectedRequestModelFilter = nil; return }
        refreshFilteredRequests(resetScroll: resetScroll)
    }

    private func commitFilteredRequestIndices(_ indices: [Int32]?, resetScroll: Bool, searchGeneration: UInt64?) {
        if requestQueryState != .synchronized { requestQueryState = .synchronized }
        activeFilteredIndices = indices; lazyFilteredRequestsCache = nil
        if let searchGeneration { _ = searchMachine.transition(.applyCompleted(generation: searchGeneration)) }
        reconcileRequestSelections(); requestDataRevision &+= 1
        if resetScroll { requestScrollToTopToken &+= 1 }
    }

    private nonisolated static func computeFilteredIndices(
        prepared: UsagePreparedIndex?, windowRange: Range<Int>, overrideRequests: [UsageRequestRecord], overrideIndexByKey: [TurnKey: Int],
        modelFamilyID: String?, timingFilter: UsageRequestTimingFilter, sortKey: UsageRequestSortKey, focusedBucketInterval: DateInterval?,
        heatmapDrillFilter: UsageHeatmapDrillFilter?, diagnosticFilter: UsageRequestDiagnosticFilter, requestAttributionFilter: UsageRequestAttributionFilter?,
        searchQuery: String?, conversationMetadata: [String: UsageConversationMetadata]
    ) -> [Int32] {
        if let prepared {
            return prepared.filterAndSortRequestIndices(in: windowRange, calendar: .current, modelFamilyID: modelFamilyID, timingFilter: timingFilter, sortKey: sortKey, focusedBucketInterval: focusedBucketInterval, heatmapDrillFilter: heatmapDrillFilter, diagnosticFilter: diagnosticFilter, requestAttributionFilter: requestAttributionFilter, searchQuery: searchQuery)
        }
        return UsageAggregator.filterAndSortRequests(overrideRequests, modelFamilyID: modelFamilyID, timingFilter: timingFilter, sortKey: sortKey, assumePreSortedByTimeDescending: true, focusedBucketInterval: focusedBucketInterval, heatmapDrillFilter: heatmapDrillFilter, diagnosticFilter: diagnosticFilter, requestAttributionFilter: requestAttributionFilter, searchQuery: searchQuery, conversationMetadata: conversationMetadata, calendar: .current)
            .compactMap { overrideIndexByKey[$0.turnKey].map(Int32.init) }
    }

    private func refreshFilteredRequests(resetScroll: Bool, clearStaleOnAsyncStart: Bool = false, searchGeneration: UInt64? = nil) {
        cancelPendingRequestFilter()
        let windowRange = activeWindowRange, modelFilter = selectedRequestModelFilter, timingFilter = requestTimingFilter
        let focusedBucketID = navigationMachine.focusedBucketID, focusedInterval = focusedBucket?.interval
        let heatmapDrill = navigationMachine.heatmapDrillFilter, diagnosticFilter = navigationMachine.requestDiagnosticFilter
        let attributionFilter = navigationMachine.requestAttributionFilter, appliedQuery = effectiveAppliedSearchQuery
        let conversationMetadata = rawConversationMetadata, reqSort = requestSortKey

        if windowRange.isEmpty { commitFilteredRequestIndices([], resetScroll: resetScroll, searchGeneration: searchGeneration); return }
        if modelFilter == nil, timingFilter == .all, focusedBucketID == nil, heatmapDrill == nil, diagnosticFilter == .all, attributionFilter == nil, appliedQuery.isEmpty, reqSort == .timeDescending {
            commitFilteredRequestIndices(nil, resetScroll: resetScroll, searchGeneration: searchGeneration); return
        }
        let queryKey = RequestQueryCacheKey(
            snapshotKey: activeSnapshotKey, windowRange: windowRange, timeWindowSelection: navigationMachine.timeWindowSelection,
            modelFilter: modelFilter, timingFilter: timingFilter, focusedBucketID: focusedBucketID, heatmapDrillFilter: heatmapDrill,
            diagnosticFilter: diagnosticFilter, attributionFilter: attributionFilter, searchQuery: appliedQuery, sortKey: reqSort
        )
        if let cached = requestQueryCache[queryKey] { commitFilteredRequestIndices(cached, resetScroll: resetScroll, searchGeneration: searchGeneration); return }
        if enableIO && activeTab != .requests && searchGeneration == nil {
            let mergedReset = if case .deferred(let e) = requestQueryState { e || resetScroll } else { resetScroll }
            requestQueryState = .deferred(resetScroll: mergedReset); reconcileRequestSelections(); return
        }

        let activePrepared: UsagePreparedIndex? = (preparedIndex?.key == activeSnapshotKey) ? preparedIndex?.index : nil
        let overrideReqs = activePrepared == nil ? snapshot.requests : []
        let overrideIdxByKey = activePrepared == nil ? overrideRequestByKey.mapValues(\.index) : [:]
        let queryStr = appliedQuery.isEmpty ? nil : appliedQuery

        if enableIO && windowRange.count >= Self.asyncRequestSortThreshold {
            let gen = requestFilterGeneration; requestQueryState = .filtering(generation: gen, resetScroll: resetScroll)
            if clearStaleOnAsyncStart && filteredRequestCount > 0 { activeFilteredIndices = []; lazyFilteredRequestsCache = nil; requestDataRevision &+= 1 }
            reconcileRequestSelections()
            setManagedTask(Task.detached(priority: .userInitiated) { [weak self] in
                guard !Task.isCancelled else {
                    if let searchGeneration { await MainActor.run { [weak self] in _ = self?.searchMachine.transition(.applyFailedOrCancelled(generation: searchGeneration)) } }
                    return
                }
                let computed = Self.computeFilteredIndices(
                    prepared: activePrepared, windowRange: windowRange, overrideRequests: overrideReqs, overrideIndexByKey: overrideIdxByKey,
                    modelFamilyID: modelFilter, timingFilter: timingFilter, sortKey: reqSort, focusedBucketInterval: focusedInterval,
                    heatmapDrillFilter: heatmapDrill, diagnosticFilter: diagnosticFilter, requestAttributionFilter: attributionFilter,
                    searchQuery: queryStr, conversationMetadata: conversationMetadata
                )
                guard !Task.isCancelled else {
                    if let searchGeneration { await MainActor.run { [weak self] in _ = self?.searchMachine.transition(.applyFailedOrCancelled(generation: searchGeneration)) } }
                    return
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    guard !Task.isCancelled, self.requestFilterGeneration == gen else {
                        if let searchGeneration { _ = self.searchMachine.transition(.applyFailedOrCancelled(generation: searchGeneration)) }; return
                    }
                    self.setManagedTask(nil, for: .requestFilter)
                    if self.activeSnapshotKey == queryKey.snapshotKey && self.activeWindowRange == queryKey.windowRange { self.cacheRequestQueryResult(computed, for: queryKey) }
                    self.commitFilteredRequestIndices(computed, resetScroll: resetScroll, searchGeneration: searchGeneration)
                }
            }, for: .requestFilter)
            return
        }

        let computed = Self.computeFilteredIndices(
            prepared: activePrepared, windowRange: windowRange, overrideRequests: overrideReqs, overrideIndexByKey: overrideIdxByKey,
            modelFamilyID: modelFilter, timingFilter: timingFilter, sortKey: reqSort, focusedBucketInterval: focusedInterval,
            heatmapDrillFilter: heatmapDrill, diagnosticFilter: diagnosticFilter, requestAttributionFilter: attributionFilter,
            searchQuery: queryStr, conversationMetadata: conversationMetadata
        )
        cacheRequestQueryResult(computed, for: queryKey)
        commitFilteredRequestIndices(computed, resetScroll: resetScroll, searchGeneration: searchGeneration)
    }

    private func lookupRequestInActiveWindow(for key: TurnKey) -> UsageRequestRecord? {
        if let prepared = preparedIndex, prepared.key == activeSnapshotKey { return prepared.index.record(for: key, inRange: activeWindowRange) }
        return overrideRequestByKey[key]?.record
    }

    private func matchesActiveRequestFilters(_ record: UsageRequestRecord) -> Bool {
        if let m = selectedRequestModelFilter, record.canonicalFamilyID != m { return false }
        if requestTimingFilter == .timedOnly && record.primaryTokensPerSecond == nil { return false }
        if hasActiveRequestLevelScopeFilters {
            let q = effectiveAppliedSearchQuery
            return !UsageAggregator.filterAndSortRequests(
                [record], modelFamilyID: selectedRequestModelFilter, timingFilter: requestTimingFilter, sortKey: .timeDescending,
                assumePreSortedByTimeDescending: true, focusedBucketInterval: focusedBucket?.interval,
                heatmapDrillFilter: navigationMachine.heatmapDrillFilter, diagnosticFilter: navigationMachine.requestDiagnosticFilter,
                requestAttributionFilter: navigationMachine.requestAttributionFilter, searchQuery: q.isEmpty ? nil : q,
                conversationMetadata: rawConversationMetadata, calendar: .current
            ).isEmpty
        }
        return true
    }

    private func reconcileRequestSelections() {
        let validWS = Set(snapshot.workspaces.map(\.workspaceID)), validSess = Set(snapshot.sessionTrees.map(\.rootConversationID))
        let wsNames = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map { ($0.workspaceID, $0.displayName) })
        let validBuckets = navigationMachine.timeWindowSelection.isHourlyTrend ? Set(snapshot.hourlyBuckets.map(\.hourKey)) : Set(snapshot.dailyBuckets.map(\.dayKey))
        var validDrills: Set<UsageHeatmapDrillFilter> = []
        if let d = navigationMachine.heatmapDrillFilter {
            let has = (preparedIndex?.key == activeSnapshotKey)
                ? !(preparedIndex?.index.filterAndSortRequestIndices(in: activeWindowRange, calendar: .current, heatmapDrillFilter: d).isEmpty ?? true)
                : !UsageAggregator.filterAndSortRequests(snapshot.requests, assumePreSortedByTimeDescending: true, heatmapDrillFilter: d, calendar: .current).isEmpty
            if has { validDrills.insert(d) }
        }
        var validAttrs: Set<UsageRequestAttributionFilter> = []
        for m in snapshot.models { validAttrs.insert(.modelFamily(m.canonicalFamilyID)) }
        for e in snapshot.effortTiers where e.requestCount > 0 { validAttrs.insert(.effortTier(e.tier)) }
        for c in snapshot.clientSurfaces where c.requestCount > 0 { validAttrs.insert(.clientSurface(c.surface)) }
        let validReqs: Set<TurnKey> = if case .requestDetail(let k, _) = navigationMachine.detailRoute, lookupRequestInActiveWindow(for: k) != nil { [k] } else { [] }
        var validActors: Set<String> = [], validSteps: Set<String> = []
        if case .sessionDetail(let rID, _, _, _, _) = navigationMachine.detailRoute, let s = snapshot.sessionTrees.first(where: { $0.rootConversationID == rID }) {
            validActors.insert(s.rootConversationID); for sub in s.subagents { validActors.insert(sub.conversationID) }; for st in s.stepTrajectory { validSteps.insert(st.id) }
        }
        navigationMachine.transition(.reconcileSnapshot(
            validWorkspaceIDs: validWS, validSessionIDs: validSess, validRequestKeys: validReqs, validDetailActorIDs: validActors,
            validDetailStepIDs: validSteps, workspaceDisplayNames: wsNames, validBucketIDs: validBuckets, validHeatmapDrillFilters: validDrills, validAttributionFilters: validAttrs
        ))
        if let sel = selectedRequestKey, let rec = lookupRequestInActiveWindow(for: sel), matchesActiveRequestFilters(rec) { return }
        if selectedRequestKey != nil { selectedRequestKey = nil }
    }

    private nonisolated static func buildModelFilterOptions(from models: [ModelUsageSummary]) -> [UsageRequestModelFilterOption] {
        models.sorted { $0.requestCount != $1.requestCount ? $0.requestCount > $1.requestCount : $0.canonicalFamilyID < $1.canonicalFamilyID }
            .map { UsageRequestModelFilterOption(canonicalFamilyID: $0.canonicalFamilyID, displayName: $0.displayName, requestCount: $0.requestCount) }
    }

    private func resortInMemory() { sortedModels = snapshot.sortedModels(by: sortKey); bumpRowDataRevision() }
    private func bumpRowDataRevision() { rowDataRevision &+= 1; rowSnapshotCache = nil; revisionCaches = RevisionDerivedCaches() }

    private func buildRowSnapshots(models: [ModelUsageSummary], l10n: L10n) -> [UsageModelRowSnapshot] {
        models.enumerated().map { idx, m in
            let speed = m.decodeTokensPerSecond.map { Self.formatExactSpeedInteger($0) }
                ?? m.e2eTokensPerSecond.map { Self.formatBufferedE2ESpeed($0, suffix: l10n.usageSpeedBufferedSuffix) } ?? "—"
            return UsageModelRowSnapshot(
                id: m.canonicalFamilyID, displayName: m.displayName, requestsSubtitle: "\(m.requestCount) \(l10n.usageRequestsShort)",
                estimatedSpeedText: speed, cacheHitText: Self.formatCCSwitchHitRate(m.cacheHitRate), costText: Self.formatCostUSD(m.totalCostUSD),
                isUnpriced: !m.costProvenance.isPriced || m.totalCostUSD == nil, showTopDivider: idx > 0
            )
        }
    }

    private nonisolated static func localDayKey(for date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return formatCalendarDayKey(year: c.year ?? 1970, month: c.month ?? 1, day: c.day ?? 1)
    }

    private func clearConfirmationIfShowing(_ target: UsageHitstopTarget) { applyHitstopEffects(hitstopMachine.transition(.clearTarget(target))) }
    private func flashConfirmation(_ target: UsageHitstopTarget) { applyHitstopEffects(hitstopMachine.transition(.trigger(target))) }
    private func applyHitstopEffects(_ effects: [UsageHitstopConfirmationMachine.Effect]) {
        for e in effects {
            switch e {
            case .none: break
            case .cancelTimer: setManagedTask(nil, for: .confirmation)
            case .scheduleTimer(let gen, let ms):
                setManagedTask(Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(ms)) } catch { return }
                    guard !Task.isCancelled, let self else { return }
                    self.setManagedTask(nil, for: .confirmation)
                    self.applyHitstopEffects(self.hitstopMachine.transition(.timerFired(generation: gen)))
                }, for: .confirmation)
            }
        }
    }

    private enum UsageOperationTimeoutError: LocalizedError, Sendable {
        case scanTimedOut(seconds: TimeInterval), pricingRefreshTimedOut(seconds: TimeInterval)
        var errorDescription: String? {
            switch self { case .scanTimedOut(let s): "Usage telemetry scan timed out after \(Int(ceil(s)))s"; case .pricingRefreshTimedOut(let s): "Model pricing refresh timed out after \(Int(ceil(s)))s" }
        }
    }

    private nonisolated static func runWithTimeout<T: Sendable>(
        seconds: TimeInterval, timeoutError: UsageOperationTimeoutError, operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard seconds > 0 else { return try await operation() }
        return try await withThrowingTaskGroup(of: T.self) { g in
            g.addTask { try await operation() }
            g.addTask { try await Task.sleep(for: .seconds(seconds)); try Task.checkCancellation(); throw timeoutError }
            defer { g.cancelAll() }
            guard let first = try await g.next() else { throw CancellationError() }
            return first
        }
    }

    private func formattedPricingAge(l10n: L10n) -> String? {
        guard let r = lastPricingRefreshedAt else { return nil }
        let d = max(0, effectiveReferenceDate.timeIntervalSince(r))
        if d < 60 { return l10n.usageAgeJustNow }
        let m = Int(d / 60); if m < 60 { return "\(m)m" }
        let h = Int(d / 3_600); return h < 24 ? "\(h)h" : "\(Int(d / 86_400))d"
    }

    private static func policyDescription(_ policy: PricingNetworkPolicy) -> String {
        switch policy {
        case .useProxy(let c, let t): "proxy(\(t.rawValue):\(c.normalizedHost):\(t == .httpConnect ? c.effectiveHttpsPort : c.effectiveSocksPort))"
        case .systemProxy: "systemProxy"; case .direct: "direct"; case .blockedFailClosed: "blockedFailClosed"
        }
    }

    private func logApp(_ level: AppLogLevel, _ message: String) {
        if enableIO { AppLogCenter.shared.log(level, category: .antigravity, source: "UsageViewModel", message) }
    }
}
