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
    case automatic
    case manualRescan
    case manualRefreshPrices
    case manualRescanAndAutoPricing
    case autoScanAndManualRefreshPrices
    case manualRescanAndManualRefreshPrices

    private enum ScanAxis: Equatable {
        case none
        case automatic
        case manual

        func merged(with other: ScanAxis) -> ScanAxis {
            switch (self, other) {
            case (.manual, _), (_, .manual): return .manual
            case (.automatic, _), (_, .automatic): return .automatic
            case (.none, .none): return .none
            }
        }
    }

    private enum PricingAxis: Equatable {
        case none
        case automatic
        case manualForce

        func merged(with other: PricingAxis) -> PricingAxis {
            switch (self, other) {
            case (.manualForce, _), (_, .manualForce): return .manualForce
            case (.automatic, _), (_, .automatic): return .automatic
            case (.none, .none): return .none
            }
        }
    }

    private var scanAxis: ScanAxis {
        switch self {
        case .automatic, .autoScanAndManualRefreshPrices:
            return .automatic
        case .manualRescan, .manualRescanAndAutoPricing, .manualRescanAndManualRefreshPrices:
            return .manual
        case .manualRefreshPrices:
            return .none
        }
    }

    private var pricingAxis: PricingAxis {
        switch self {
        case .automatic, .manualRescanAndAutoPricing:
            return .automatic
        case .manualRefreshPrices, .autoScanAndManualRefreshPrices, .manualRescanAndManualRefreshPrices:
            return .manualForce
        case .manualRescan:
            return .none
        }
    }

    public func coalesced(with incoming: PendingActivationIntent) -> PendingActivationIntent {
        let mergedScan = scanAxis.merged(with: incoming.scanAxis)
        let mergedPricing = pricingAxis.merged(with: incoming.pricingAxis)
        switch (mergedScan, mergedPricing) {
        case (.automatic, .automatic):
            return .automatic
        case (.manual, .none):
            return .manualRescan
        case (.none, .manualForce):
            return .manualRefreshPrices
        case (.manual, .automatic):
            return .manualRescanAndAutoPricing
        case (.automatic, .manualForce):
            return .autoScanAndManualRefreshPrices
        case (.manual, .manualForce):
            return .manualRescanAndManualRefreshPrices
        case (.automatic, .none), (.none, .automatic), (.none, .none):
            return .automatic
        }
    }
}

public enum UsageActivationState: Sendable, Equatable {
    case dormant
    case hydrating(pendingIntent: PendingActivationIntent)
    case active
}

// Bridge for Track 2A/2B/2C (remove in Step 2.D once UsageModuleView drops legacy hero breakdown)
public enum UsageTokenBreakdownState: Sendable, Equatable {
    case collapsed
    case expanded
}

public enum UsageScopeFilterChipKind: Sendable, Equatable, Hashable {
    case focusedBucket(id: String)
    case heatmapDrill(UsageHeatmapDrillFilter)
    case workspace(id: String)
    case attribution(UsageRequestAttributionFilter)
    case diagnostic(UsageRequestDiagnosticFilter)
}

public struct UsageScopeFilterChipSnapshot: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let kind: UsageScopeFilterChipKind
    public let label: String

    public nonisolated init(id: String, kind: UsageScopeFilterChipKind, label: String) {
        self.id = id
        self.kind = kind
        self.label = label
    }
}

public struct UsageHistoricalRhythmCellReadout: Sendable, Equatable {
    public let id: String
    public let col: Int
    public let row: Int
    public let primaryTitle: String
    public let detailLine: String
    public let copySummary: String
    public let isActive: Bool
    public let isInSelectedWindow: Bool
    public let isUnpricedOnly: Bool
    public let drillFilter: UsageHeatmapDrillFilter

    public nonisolated init(
        id: String,
        col: Int,
        row: Int,
        primaryTitle: String,
        detailLine: String,
        copySummary: String,
        isActive: Bool,
        isInSelectedWindow: Bool,
        isUnpricedOnly: Bool,
        drillFilter: UsageHeatmapDrillFilter
    ) {
        self.id = id
        self.col = col
        self.row = row
        self.primaryTitle = primaryTitle
        self.detailLine = detailLine
        self.copySummary = copySummary
        self.isActive = isActive
        self.isInSelectedWindow = isInSelectedWindow
        self.isUnpricedOnly = isUnpricedOnly
        self.drillFilter = drillFilter
    }
}

/// Pre-bucketed immutable full-history Activity Rhythm snapshot (7×12 weekday×2h matrix + 12-week calendar)
/// with metric switching (`.cost` vs `.tokens`), amber unpriced coordinates, and O(1) drill lookup (C3/B4).
public struct UsageHistoricalRhythmViewSnapshot: Sendable, Equatable {
    public static let pairMatrixColumnCount: Int = 12
    public static let calendarWeekCount: Int = 12
    public static let weekdayRowCount: Int = 7

    public let metric: UsageHeatmapMetric

    // 7x12 matrix (cols=12 two-hour pairs 0..11, rows=7 weekdays Mon=0...Sun=6)
    public let matrixEmpty: [UsageHeatmapGridCoord]
    public let matrixOutsideWindowEmpty: [UsageHeatmapGridCoord]
    public let matrixBucket1: [UsageHeatmapGridCoord]
    public let matrixBucket2: [UsageHeatmapGridCoord]
    public let matrixBucket3: [UsageHeatmapGridCoord]
    public let matrixBucket4: [UsageHeatmapGridCoord]
    public let matrixUnpricedAmber: [UsageHeatmapGridCoord]
    public let matrixReadoutsByID: [String: UsageHistoricalRhythmCellReadout]
    public let matrixReadoutGrid: [UsageHistoricalRhythmCellReadout?] // 7 * 12 = 84 O(1) index `[row * 12 + col]`
    public let matrixSummaryText: String?

    // 12-week calendar (cols=12 weeks 0...11, rows=7 weekdays Mon=0...Sun=6)
    public let calendarEmpty: [UsageHeatmapGridCoord]
    public let calendarOutsideWindowEmpty: [UsageHeatmapGridCoord]
    public let calendarBucket1: [UsageHeatmapGridCoord]
    public let calendarBucket2: [UsageHeatmapGridCoord]
    public let calendarBucket3: [UsageHeatmapGridCoord]
    public let calendarBucket4: [UsageHeatmapGridCoord]
    public let calendarUnpricedAmber: [UsageHeatmapGridCoord]
    public let calendarReadoutsByID: [String: UsageHistoricalRhythmCellReadout]
    public let calendarReadoutGrid: [UsageHistoricalRhythmCellReadout?] // 12 * 7 = 84 O(1) index `[col * 7 + row]`
    public let calendarActiveDays: Int
    public let calendarSummaryText: String
    public let calendarStartLabel: String
    public let calendarMidLabel: String
    public let calendarEndLabel: String

    // Rolling 5h local burn rate & C4 cost isolation
    public let burnRateState: UsageBurnRateState
    public let burnRateDetail: UsageBurnRateDetail
    public let hasPricedData: Bool
    public let hasAnyTimestampedData: Bool

    public nonisolated func readout(for mode: UsageActivityViewMode, id: String) -> UsageHistoricalRhythmCellReadout? {
        switch mode {
        case .weekdayHour: return matrixReadoutsByID[id]
        case .calendar24Weeks: return calendarReadoutsByID[id]
        }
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
}

public enum UsageCacheTone: Sendable, Equatable {
    case warm
    case partial
    case cold
    case unavailable

    public static func classify(_ hitRate: Double?) -> UsageCacheTone {
        guard let hitRate, hitRate.isFinite else {
            return .unavailable
        }
        if hitRate >= 0.70 {
            return .warm
        }
        if hitRate >= 0.10 {
            return .partial
        }
        return .cold
    }
}

public enum UsagePermissionMonitorState: Sendable, Equatable {
    case inactive
    case monitoring
}

public enum UsageAutoRefreshState: Sendable, Equatable {
    case stopped
    case running(intervalSeconds: Int, generation: UInt64)
}

public enum UsageRequestQueryState: Sendable, Equatable {
    case synchronized
    case deferred(resetScroll: Bool)
    case filtering(generation: UInt64, resetScroll: Bool)

    public var isFiltering: Bool {
        if case .filtering = self {
            return true
        }
        return false
    }
}

public struct UsageTrendPointSnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let axisLabel: String
    public let tooltipLabel: String
    public let value: Double
    public let hasData: Bool
    public let requestCount: Int
    public let pricedRequestCount: Int
    public let unpricedRequestCount: Int
    public let longContextRequestCount: Int
    public let isAlert: Bool
    public let formattedValue: String
    public let secondaryDetail: String

    public nonisolated var hasUnpricedTurns: Bool {
        unpricedRequestCount > 0
    }

    public nonisolated var isCompletelyUnpriced: Bool {
        requestCount > 0 && pricedRequestCount == 0
    }

    public nonisolated init(
        id: String,
        axisLabel: String,
        tooltipLabel: String,
        value: Double,
        hasData: Bool,
        requestCount: Int,
        pricedRequestCount: Int = 0,
        unpricedRequestCount: Int = 0,
        longContextRequestCount: Int = 0,
        isAlert: Bool = false,
        formattedValue: String,
        secondaryDetail: String
    ) {
        self.id = id
        self.axisLabel = axisLabel
        self.tooltipLabel = tooltipLabel
        self.value = value
        self.hasData = hasData
        self.requestCount = requestCount
        self.pricedRequestCount = max(0, pricedRequestCount)
        self.unpricedRequestCount = max(0, unpricedRequestCount)
        self.longContextRequestCount = max(0, longContextRequestCount)
        self.isAlert = isAlert
        self.formattedValue = formattedValue
        self.secondaryDetail = secondaryDetail
    }
}

public struct UsageTrendSeriesSnapshot: Sendable, Equatable {
    public let points: [UsageTrendPointSnapshot]
    public let yMin: Double
    public let yMax: Double
    public let yTickLabels: [String]
    public let isHourly: Bool
    public let metric: UsageOverviewMetric
    public let hasAnyData: Bool
    public let hasAlertBuckets: Bool
    public let hasUnpricedBuckets: Bool

    public nonisolated init(
        points: [UsageTrendPointSnapshot],
        yMin: Double,
        yMax: Double,
        yTickLabels: [String],
        isHourly: Bool,
        metric: UsageOverviewMetric,
        hasAnyData: Bool,
        hasAlertBuckets: Bool = false,
        hasUnpricedBuckets: Bool = false
    ) {
        self.points = points
        self.yMin = yMin
        self.yMax = yMax
        self.yTickLabels = yTickLabels
        self.isHourly = isHourly
        self.metric = metric
        self.hasAnyData = hasAnyData
        self.hasAlertBuckets = hasAlertBuckets
        self.hasUnpricedBuckets = hasUnpricedBuckets
    }
}

public struct UsageRequestModelFilterOption: Identifiable, Sendable, Equatable, Hashable {
    public var id: String { canonicalFamilyID }
    public let canonicalFamilyID: String
    public let displayName: String
    public let requestCount: Int

    public nonisolated init(canonicalFamilyID: String, displayName: String, requestCount: Int) {
        self.canonicalFamilyID = canonicalFamilyID
        self.displayName = displayName
        self.requestCount = requestCount
    }
}

private enum UsageTriggerOrigin: Sendable, Equatable {
    case none
    case automatic
    case manual
}

// MARK: - Pre-Formatted Pure-Value Row Snapshots (DisplayLink-Safe & Memoized)

public struct UsageRateLineSnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let label: String
    public let value: String

    public nonisolated init(id: String? = nil, label: String, value: String) {
        self.id = id ?? label
        self.label = label
        self.value = value
    }
}

public struct UsageModelDetailSnapshot: Sendable, Equatable {
    public let displayName: String
    public let canonicalFamilyID: String
    public let sourceLabel: String
    public let sourceValue: String
    public let unitRatesHeader: String
    public let rateLines: [UsageRateLineSnapshot]
    public let aboveTierLabel: String?
    public let aboveTierValue: String?
    public let unpricedHint: String?
    public let telemetryHeader: String
    public let requestsLabel: String
    public let requestsValue: String
    public let inputLabel: String
    public let inputValue: String
    public let outputLabel: String
    public let outputValue: String
    public let thinkingLabel: String?
    public let thinkingValue: String?
    public let cacheReadLabel: String
    public let cacheReadValue: String
    public let cacheWriteLabel: String?
    public let cacheWriteValue: String?
    public let decodeSpeedLabel: String
    public let decodeSpeedValue: String
    public let e2eSpeedLabel: String
    public let e2eSpeedValue: String
    public let ttftLabel: String
    public let ttftValue: String

    public init(
        displayName: String,
        canonicalFamilyID: String,
        sourceLabel: String,
        sourceValue: String,
        unitRatesHeader: String,
        rateLines: [UsageRateLineSnapshot],
        aboveTierLabel: String?,
        aboveTierValue: String?,
        unpricedHint: String?,
        telemetryHeader: String,
        requestsLabel: String,
        requestsValue: String,
        inputLabel: String,
        inputValue: String,
        outputLabel: String,
        outputValue: String,
        thinkingLabel: String?,
        thinkingValue: String?,
        cacheReadLabel: String,
        cacheReadValue: String,
        cacheWriteLabel: String?,
        cacheWriteValue: String?,
        decodeSpeedLabel: String,
        decodeSpeedValue: String,
        e2eSpeedLabel: String,
        e2eSpeedValue: String,
        ttftLabel: String,
        ttftValue: String
    ) {
        self.displayName = displayName
        self.canonicalFamilyID = canonicalFamilyID
        self.sourceLabel = sourceLabel
        self.sourceValue = sourceValue
        self.unitRatesHeader = unitRatesHeader
        self.rateLines = rateLines
        self.aboveTierLabel = aboveTierLabel
        self.aboveTierValue = aboveTierValue
        self.unpricedHint = unpricedHint
        self.telemetryHeader = telemetryHeader
        self.requestsLabel = requestsLabel
        self.requestsValue = requestsValue
        self.inputLabel = inputLabel
        self.inputValue = inputValue
        self.outputLabel = outputLabel
        self.outputValue = outputValue
        self.thinkingLabel = thinkingLabel
        self.thinkingValue = thinkingValue
        self.cacheReadLabel = cacheReadLabel
        self.cacheReadValue = cacheReadValue
        self.cacheWriteLabel = cacheWriteLabel
        self.cacheWriteValue = cacheWriteValue
        self.decodeSpeedLabel = decodeSpeedLabel
        self.decodeSpeedValue = decodeSpeedValue
        self.e2eSpeedLabel = e2eSpeedLabel
        self.e2eSpeedValue = e2eSpeedValue
        self.ttftLabel = ttftLabel
        self.ttftValue = ttftValue
    }
}

public struct UsageModelRowSnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let requestsSubtitle: String
    public let isUnpriced: Bool
    public let unpricedShortLabel: String
    public let hasHistoricalRateBadge: Bool
    public let estimatedSpeedText: String
    public let isPrimarySpeedBufferedFallback: Bool
    public let speedTooltip: String
    public let ttftText: String
    public let ccSwitchTTFTText: String
    public let cacheHitText: String
    public let cacheFillFraction: Double?
    public let cacheTone: UsageCacheTone
    public let totalTokensText: String
    public let tokenBreakdownText: String
    public let costText: String
    public let provenanceShortText: String
    public let showTopDivider: Bool
    public let detail: UsageModelDetailSnapshot

    public init(
        id: String,
        displayName: String,
        requestsSubtitle: String,
        isUnpriced: Bool,
        unpricedShortLabel: String,
        hasHistoricalRateBadge: Bool,
        decodeSpeedText: String = "—",
        estimatedSpeedText: String = "—",
        isPrimarySpeedBufferedFallback: Bool = false,
        speedTooltip: String = "",
        ttftText: String,
        ccSwitchTTFTText: String = "—",
        cacheHitText: String,
        cacheFillFraction: Double?,
        cacheTone: UsageCacheTone,
        totalTokensText: String,
        tokenBreakdownText: String,
        costText: String,
        provenanceShortText: String,
        showTopDivider: Bool,
        detail: UsageModelDetailSnapshot
    ) {
        self.id = id
        self.displayName = displayName
        self.requestsSubtitle = requestsSubtitle
        self.isUnpriced = isUnpriced
        self.unpricedShortLabel = unpricedShortLabel
        self.hasHistoricalRateBadge = hasHistoricalRateBadge
        _ = decodeSpeedText
        self.estimatedSpeedText = estimatedSpeedText
        self.isPrimarySpeedBufferedFallback = isPrimarySpeedBufferedFallback
        self.speedTooltip = speedTooltip
        self.ttftText = ttftText
        self.ccSwitchTTFTText = ccSwitchTTFTText
        self.cacheHitText = cacheHitText
        self.cacheFillFraction = cacheFillFraction
        self.cacheTone = cacheTone
        self.totalTokensText = totalTokensText
        self.tokenBreakdownText = tokenBreakdownText
        self.costText = costText
        self.provenanceShortText = provenanceShortText
        self.showTopDivider = showTopDivider
        self.detail = detail
    }
}

/// Compact scalar projection for the 4-metric hero strip & FinOps ledger so SwiftUI never diffs or retains
/// `UsageAggregateSnapshot.requests` (up to 100k+ records) when evaluating hero strip updates.
public struct UsageHeroMetricSnapshot: Sendable, Equatable {
    public let totalCostUSD: Decimal
    public let totalRequests: Int
    public let pricedRequests: Int
    public let unpricedRequests: Int
    public let totalTokens: Int64
    public let totalInputTokens: Int64
    public let totalOutputTokens: Int64
    public let totalCacheReadTokens: Int64
    public let totalCacheWriteTokens: Int64
    public let overallCacheHitRate: Double?
    public let weightedDecodeTokensPerSecond: Double?
    public let weightedEstimatedTokensPerSecond: Double?
    public let medianTTFTMs: Double?
    public let finOps: UsageFinOpsSummary
    public let sessionCount: Int
    public let pricingCoverage: UsagePricingCoverageState
    public let metadataAvailability: UsageMetadataAvailability

    public var hasUnpricedTurns: Bool {
        unpricedRequests > 0
    }

    public var hasPricedData: Bool {
        pricingCoverage.hasPricedData
    }

    public var hasConversationMetadata: Bool {
        if case .available = metadataAvailability { return true }
        return false
    }

    public nonisolated init(
        totalCostUSD: Decimal,
        totalRequests: Int,
        pricedRequests: Int,
        unpricedRequests: Int,
        totalTokens: Int64,
        totalInputTokens: Int64,
        totalOutputTokens: Int64,
        totalCacheReadTokens: Int64,
        totalCacheWriteTokens: Int64,
        overallCacheHitRate: Double?,
        weightedDecodeTokensPerSecond: Double?,
        weightedEstimatedTokensPerSecond: Double?,
        medianTTFTMs: Double?,
        finOps: UsageFinOpsSummary,
        sessionCount: Int,
        pricingCoverage: UsagePricingCoverageState,
        metadataAvailability: UsageMetadataAvailability
    ) {
        self.totalCostUSD = totalCostUSD
        self.totalRequests = totalRequests
        self.pricedRequests = pricedRequests
        self.unpricedRequests = unpricedRequests
        self.totalTokens = totalTokens
        self.totalInputTokens = totalInputTokens
        self.totalOutputTokens = totalOutputTokens
        self.totalCacheReadTokens = totalCacheReadTokens
        self.totalCacheWriteTokens = totalCacheWriteTokens
        self.overallCacheHitRate = overallCacheHitRate
        self.weightedDecodeTokensPerSecond = weightedDecodeTokensPerSecond
        self.weightedEstimatedTokensPerSecond = weightedEstimatedTokensPerSecond
        self.medianTTFTMs = medianTTFTMs
        self.finOps = finOps
        self.sessionCount = sessionCount
        self.pricingCoverage = pricingCoverage
        self.metadataAvailability = metadataAvailability
    }

    public nonisolated init(from snapshot: UsageAggregateSnapshot) {
        self.totalCostUSD = snapshot.totalCostUSD
        self.totalRequests = snapshot.totalRequests
        self.pricedRequests = snapshot.pricedRequests
        self.unpricedRequests = snapshot.unpricedRequests
        self.totalTokens = snapshot.totalTokens
        self.totalInputTokens = snapshot.totalInputTokens
        self.totalOutputTokens = snapshot.totalOutputTokens
        self.totalCacheReadTokens = snapshot.totalCacheReadTokens
        self.totalCacheWriteTokens = snapshot.totalCacheWriteTokens
        self.overallCacheHitRate = snapshot.overallCacheHitRate
        self.weightedDecodeTokensPerSecond = snapshot.weightedDecodeTokensPerSecond
        self.weightedEstimatedTokensPerSecond = snapshot.weightedEstimatedTokensPerSecond
        self.medianTTFTMs = snapshot.medianTTFTMs
        self.finOps = snapshot.finOps
        self.sessionCount = snapshot.sessionTrees.count
        self.pricingCoverage = snapshot.pricingCoverage
        self.metadataAvailability = snapshot.metadataAvailability
    }
}

// MARK: - Usage P1 Precomputed Immutable Row Snapshots (Zero Formatting / Zero NSDecimalNumber in SwiftUI Body)

public enum UsageSignedValueTone: Sendable, Equatable, Hashable {
    case positive
    case negative
    case neutral
    case unavailable
}

public struct UsageWorkspaceRowSnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let workspaceID: String
    public let displayTitle: String
    public let canonicalPath: String?
    public let isUnassigned: Bool
    public let sessionCountText: String
    public let requestCountText: String
    public let longContextRequestCount: Int
    public let costText: String
    public let sharePctText: String
    public let clampedShare: Double
    public let savingsText: String
    public let savingsTone: UsageSignedValueTone
    public let showTopDivider: Bool

    public nonisolated init(
        workspaceID: String,
        displayTitle: String,
        canonicalPath: String?,
        isUnassigned: Bool,
        sessionCountText: String,
        requestCountText: String = "0",
        longContextRequestCount: Int = 0,
        costText: String,
        sharePctText: String,
        clampedShare: Double,
        savingsText: String,
        savingsTone: UsageSignedValueTone,
        showTopDivider: Bool
    ) {
        self.id = workspaceID
        self.workspaceID = workspaceID
        self.displayTitle = displayTitle
        self.canonicalPath = canonicalPath
        self.isUnassigned = isUnassigned
        self.sessionCountText = sessionCountText
        self.requestCountText = requestCountText
        self.longContextRequestCount = max(0, longContextRequestCount)
        self.costText = costText
        self.sharePctText = sharePctText
        self.clampedShare = clampedShare
        self.savingsText = savingsText
        self.savingsTone = savingsTone
        self.showTopDivider = showTopDivider
    }
}

public struct UsageSubagentRowSnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let agentName: String
    public let clampedIndentLevel: Int
    public let requestCountText: String
    public let totalTokensText: String
    public let costText: String
    public let costShareFraction: Double

    public nonisolated init(
        id: String,
        agentName: String,
        clampedIndentLevel: Int,
        requestCountText: String,
        totalTokensText: String,
        costText: String,
        costShareFraction: Double
    ) {
        self.id = id
        self.agentName = agentName
        self.clampedIndentLevel = clampedIndentLevel
        self.requestCountText = requestCountText
        self.totalTokensText = totalTokensText
        self.costText = costText
        self.costShareFraction = costShareFraction
    }
}

public struct UsageSessionRowSnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let rootConversationID: String
    public let title: String
    public let subtitle: String
    public let longContextRequestCount: Int
    public let longContextHelpText: String?
    public let canExpand: Bool
    public let requestCountText: String
    public let totalTokensText: String
    public let costText: String
    public let amplificationText: String
    public let hasAmplification: Bool
    public let showTopDivider: Bool
    public let inlineSubagents: [UsageSubagentRowSnapshot]
    public let viewAllSubagentsLabel: String?

    public nonisolated init(
        rootConversationID: String,
        title: String,
        subtitle: String,
        longContextRequestCount: Int,
        longContextHelpText: String?,
        canExpand: Bool,
        requestCountText: String,
        totalTokensText: String,
        costText: String,
        amplificationText: String,
        hasAmplification: Bool,
        showTopDivider: Bool,
        inlineSubagents: [UsageSubagentRowSnapshot],
        viewAllSubagentsLabel: String?
    ) {
        self.id = rootConversationID
        self.rootConversationID = rootConversationID
        self.title = title
        self.subtitle = subtitle
        self.longContextRequestCount = longContextRequestCount
        self.longContextHelpText = longContextHelpText
        self.canExpand = canExpand
        self.requestCountText = requestCountText
        self.totalTokensText = totalTokensText
        self.costText = costText
        self.amplificationText = amplificationText
        self.hasAmplification = hasAmplification
        self.showTopDivider = showTopDivider
        self.inlineSubagents = inlineSubagents
        self.viewAllSubagentsLabel = viewAllSubagentsLabel
    }
}

public struct UsageSessionsViewSnapshot: Sendable, Equatable {
    public let summary: UsageSessionsSummarySnapshot
    public let rows: [UsageSessionRowSnapshot]

    public nonisolated init(summary: UsageSessionsSummarySnapshot, rows: [UsageSessionRowSnapshot]) {
        self.summary = summary
        self.rows = rows
    }
}

// MARK: - Usage Cost Anatomy, Top Driver & Full-Width In-Page Session Detail Snapshots

public enum UsageCostAnatomyBucketKind: String, Sendable, Equatable, Hashable, CaseIterable {
    case outputAndThinking
    case cacheWrite
    case freshInput
    case cacheRead
}

public struct UsageCostAnatomyBucketSnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let kind: UsageCostAnatomyBucketKind
    public let label: String
    public let costText: String
    public let sharePctText: String
    public let share: Double
    public let compactTokensText: String
    public let exactTokensText: String
    public let helpText: String

    public nonisolated init(
        kind: UsageCostAnatomyBucketKind,
        label: String,
        costText: String,
        sharePctText: String,
        share: Double,
        compactTokensText: String,
        exactTokensText: String,
        helpText: String
    ) {
        self.id = kind.rawValue
        self.kind = kind
        self.label = label
        self.costText = costText
        self.sharePctText = sharePctText
        self.share = share
        self.compactTokensText = compactTokensText
        self.exactTokensText = exactTokensText
        self.helpText = helpText
    }
}

public struct UsageOverviewCostAnatomySnapshot: Sendable, Equatable {
    public let hasPricedData: Bool
    public let totalTokens: Int64
    public let totalCostText: String
    public let buckets: [UsageCostAnatomyBucketSnapshot]
    public let segmentShares: [Double]

    public nonisolated init(
        hasPricedData: Bool,
        totalTokens: Int64,
        totalCostText: String,
        buckets: [UsageCostAnatomyBucketSnapshot]
    ) {
        self.hasPricedData = hasPricedData
        self.totalTokens = totalTokens
        self.totalCostText = totalCostText
        self.buckets = buckets
        self.segmentShares = buckets.map(\.share)
    }
}

public struct UsageAttributionTopDriverSnapshot: Sendable, Equatable {
    public let rootConversationID: String
    public let title: String
    public let costText: String
    public let sharePctText: String
    public let subagentShareNote: String?
    public let hasPricedData: Bool

    public nonisolated init(
        rootConversationID: String,
        title: String,
        costText: String,
        sharePctText: String,
        subagentShareNote: String?,
        hasPricedData: Bool
    ) {
        self.rootConversationID = rootConversationID
        self.title = title
        self.costText = costText
        self.sharePctText = sharePctText
        self.subagentShareNote = subagentShareNote
        self.hasPricedData = hasPricedData
    }
}

public struct UsageSessionDetailKPISnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let label: String
    public let value: String
    public let subtitle: String?
    public let subtitleTone: UsageSignedValueTone

    public nonisolated init(
        id: String,
        label: String,
        value: String,
        subtitle: String? = nil,
        subtitleTone: UsageSignedValueTone = .neutral
    ) {
        self.id = id
        self.label = label
        self.value = value
        self.subtitle = subtitle
        self.subtitleTone = subtitleTone
    }
}

public struct UsageSessionModelSliceRowSnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let effortLabel: String
    public let isStandardEffort: Bool
    public let requestCountText: String
    public let totalTokensText: String
    public let costText: String
    public let sharePctText: String
    public let clampedShare: Double
    public let showTopDivider: Bool

    public nonisolated init(
        id: String,
        displayName: String,
        effortLabel: String,
        isStandardEffort: Bool,
        requestCountText: String,
        totalTokensText: String,
        costText: String,
        sharePctText: String,
        clampedShare: Double,
        showTopDivider: Bool
    ) {
        self.id = id
        self.displayName = displayName
        self.effortLabel = effortLabel
        self.isStandardEffort = isStandardEffort
        self.requestCountText = requestCountText
        self.totalTokensText = totalTokensText
        self.costText = costText
        self.sharePctText = sharePctText
        self.clampedShare = clampedShare
        self.showTopDivider = showTopDivider
    }
}

public struct UsageSessionActorChipSnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let actorID: String?
    public let label: String
    public let costText: String?
    public let isSelected: Bool

    public nonisolated init(
        id: String,
        actorID: String?,
        label: String,
        costText: String?,
        isSelected: Bool
    ) {
        self.id = id
        self.actorID = actorID
        self.label = label
        self.costText = costText
        self.isSelected = isSelected
    }
}

public struct UsageSessionContextStepSnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let idx: Int
    public let actorID: String
    public let nx: CGFloat
    public let ny: CGFloat
    public let isSubagent: Bool
    public let usedAboveThreshold: Bool
    public let step: UsageSessionStepPoint

    public nonisolated init(
        id: String,
        idx: Int,
        actorID: String,
        nx: CGFloat,
        ny: CGFloat,
        isSubagent: Bool,
        usedAboveThreshold: Bool,
        step: UsageSessionStepPoint
    ) {
        self.id = id
        self.idx = idx
        self.actorID = actorID
        self.nx = nx
        self.ny = ny
        self.isSubagent = isSubagent
        self.usedAboveThreshold = usedAboveThreshold
        self.step = step
    }
}

public struct UsageSessionDetailSubagentRowSnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let conversationID: String
    public let agentName: String
    public let clampedIndentLevel: Int
    public let requestCountText: String
    public let peakContextText: String
    public let costText: String
    public let sharePctText: String
    public let costShareFraction: Double
    public let isSelected: Bool
    public let showTopDivider: Bool

    public nonisolated init(
        conversationID: String,
        agentName: String,
        clampedIndentLevel: Int,
        requestCountText: String,
        peakContextText: String,
        costText: String,
        sharePctText: String,
        costShareFraction: Double,
        isSelected: Bool,
        showTopDivider: Bool
    ) {
        self.id = conversationID
        self.conversationID = conversationID
        self.agentName = agentName
        self.clampedIndentLevel = clampedIndentLevel
        self.requestCountText = requestCountText
        self.peakContextText = peakContextText
        self.costText = costText
        self.sharePctText = sharePctText
        self.costShareFraction = costShareFraction
        self.isSelected = isSelected
        self.showTopDivider = showTopDivider
    }
}

public struct UsageSessionTopStepRowSnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let stepIndex: Int
    public let actorID: String
    public let actorLabel: String
    public let isSubagent: Bool
    public let modelDisplayName: String
    public let effortLabel: String?
    public let promptTokensText: String
    public let outputTokensText: String
    public let costText: String
    public let cacheHitText: String
    public let timestampText: String
    public let usedAboveThreshold: Bool
    public let miniAnatomy: UsageOverviewCostAnatomySnapshot
    public let freshInputTokensText: String
    public let cacheReadTokensText: String
    public let cacheWriteTokensText: String
    public let outputDetailTokensText: String
    public let thinkingTokensText: String?
    public let primaryTokensPerSecond: Double?
    public let ttftMs: Int64?
    public let primarySpeedText: String
    public let ttftText: String
    public let step: UsageSessionStepPoint
    public let showTopDivider: Bool

    public nonisolated init(
        id: String,
        stepIndex: Int,
        actorID: String,
        actorLabel: String,
        isSubagent: Bool,
        modelDisplayName: String,
        effortLabel: String?,
        promptTokensText: String,
        outputTokensText: String,
        costText: String,
        cacheHitText: String,
        timestampText: String,
        usedAboveThreshold: Bool,
        miniAnatomy: UsageOverviewCostAnatomySnapshot,
        freshInputTokensText: String,
        cacheReadTokensText: String,
        cacheWriteTokensText: String,
        outputDetailTokensText: String,
        thinkingTokensText: String?,
        primaryTokensPerSecond: Double? = nil,
        ttftMs: Int64? = nil,
        primarySpeedText: String = "—",
        ttftText: String = "—",
        step: UsageSessionStepPoint,
        showTopDivider: Bool
    ) {
        self.id = id
        self.stepIndex = stepIndex
        self.actorID = actorID
        self.actorLabel = actorLabel
        self.isSubagent = isSubagent
        self.modelDisplayName = modelDisplayName
        self.effortLabel = effortLabel
        self.promptTokensText = promptTokensText
        self.outputTokensText = outputTokensText
        self.costText = costText
        self.cacheHitText = cacheHitText
        self.timestampText = timestampText
        self.usedAboveThreshold = usedAboveThreshold
        self.miniAnatomy = miniAnatomy
        self.freshInputTokensText = freshInputTokensText
        self.cacheReadTokensText = cacheReadTokensText
        self.cacheWriteTokensText = cacheWriteTokensText
        self.outputDetailTokensText = outputDetailTokensText
        self.thinkingTokensText = thinkingTokensText
        self.primaryTokensPerSecond = primaryTokensPerSecond
        self.ttftMs = ttftMs
        self.primarySpeedText = primarySpeedText
        self.ttftText = ttftText
        self.step = step
        self.showTopDivider = showTopDivider
    }
}

public struct UsageSessionDetailViewSnapshot: Sendable, Equatable {
    public let rootConversationID: String
    public let title: String
    public let metadataLine: String
    public let hasPricedData: Bool
    public let kpiItems: [UsageSessionDetailKPISnapshot]
    public let costAnatomy: UsageOverviewCostAnatomySnapshot
    public let anatomyFooterParts: [String]
    public let modelSlices: [UsageSessionModelSliceRowSnapshot]
    public let actorChips: [UsageSessionActorChipSnapshot]
    public let selectedActorID: String?
    public let selectedActorLabel: String?
    public let contextSteps: [UsageSessionContextStepSnapshot]
    public let maxPromptTokens: Int64
    public let yMaxTokens: Double
    public let show200KLine: Bool
    public let longContextRequestCount: Int
    public let firstLongContextStepIndex: Int?
    public let subagentRows: [UsageSessionDetailSubagentRowSnapshot]
    public let topStepsSort: UsageSessionTopStepSort
    public let topSteps: [UsageSessionTopStepRowSnapshot]

    public nonisolated init(
        rootConversationID: String,
        title: String,
        metadataLine: String,
        hasPricedData: Bool,
        kpiItems: [UsageSessionDetailKPISnapshot],
        costAnatomy: UsageOverviewCostAnatomySnapshot,
        anatomyFooterParts: [String],
        modelSlices: [UsageSessionModelSliceRowSnapshot],
        actorChips: [UsageSessionActorChipSnapshot],
        selectedActorID: String?,
        selectedActorLabel: String?,
        contextSteps: [UsageSessionContextStepSnapshot],
        maxPromptTokens: Int64,
        yMaxTokens: Double,
        show200KLine: Bool,
        longContextRequestCount: Int,
        firstLongContextStepIndex: Int?,
        subagentRows: [UsageSessionDetailSubagentRowSnapshot],
        topStepsSort: UsageSessionTopStepSort,
        topSteps: [UsageSessionTopStepRowSnapshot]
    ) {
        self.rootConversationID = rootConversationID
        self.title = title
        self.metadataLine = metadataLine
        self.hasPricedData = hasPricedData
        self.kpiItems = kpiItems
        self.costAnatomy = costAnatomy
        self.anatomyFooterParts = anatomyFooterParts
        self.modelSlices = modelSlices
        self.actorChips = actorChips
        self.selectedActorID = selectedActorID
        self.selectedActorLabel = selectedActorLabel
        self.contextSteps = contextSteps
        self.maxPromptTokens = maxPromptTokens
        self.yMaxTokens = yMaxTokens
        self.show200KLine = show200KLine
        self.longContextRequestCount = longContextRequestCount
        self.firstLongContextStepIndex = firstLongContextStepIndex
        self.subagentRows = subagentRows
        self.topStepsSort = topStepsSort
        self.topSteps = topSteps
    }
}

// MARK: - Usage P2 Precomputed Immutable Row & Activity Heatmap Snapshots

public struct UsageEffortRowSnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let tier: UsageEffortTier
    public let displayTitle: String
    public let requestCountText: String
    public let costText: String
    public let sharePctText: String
    public let clampedShare: Double
    public let thinkingShareText: String
    public let thinkingReportedRequestCount: Int
    public let savingsText: String
    public let savingsTone: UsageSignedValueTone
    public let helpText: String
    public let showTopDivider: Bool

    public nonisolated init(
        tier: UsageEffortTier,
        displayTitle: String,
        requestCountText: String,
        costText: String,
        sharePctText: String,
        clampedShare: Double,
        thinkingShareText: String,
        thinkingReportedRequestCount: Int = 0,
        savingsText: String,
        savingsTone: UsageSignedValueTone,
        helpText: String,
        showTopDivider: Bool
    ) {
        self.id = tier.rawValue
        self.tier = tier
        self.displayTitle = displayTitle
        self.requestCountText = requestCountText
        self.costText = costText
        self.sharePctText = sharePctText
        self.clampedShare = clampedShare
        self.thinkingShareText = thinkingShareText
        self.thinkingReportedRequestCount = max(0, thinkingReportedRequestCount)
        self.savingsText = savingsText
        self.savingsTone = savingsTone
        self.helpText = helpText
        self.showTopDivider = showTopDivider
    }
}

public struct UsageClientSurfaceRowSnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let surface: UsageClientSurface
    public let displayTitle: String
    public let isUnknown: Bool
    public let requestCountText: String
    public let sessionCountText: String
    public let subagentCount: Int
    public let costText: String
    public let sharePctText: String
    public let clampedShare: Double
    public let savingsText: String
    public let savingsTone: UsageSignedValueTone
    public let helpText: String
    public let showTopDivider: Bool

    public nonisolated init(
        surface: UsageClientSurface,
        displayTitle: String,
        isUnknown: Bool,
        requestCountText: String,
        sessionCountText: String = "0",
        subagentCount: Int = 0,
        costText: String,
        sharePctText: String,
        clampedShare: Double,
        savingsText: String,
        savingsTone: UsageSignedValueTone,
        helpText: String,
        showTopDivider: Bool
    ) {
        self.id = surface.rawValue
        self.surface = surface
        self.displayTitle = displayTitle
        self.isUnknown = isUnknown
        self.requestCountText = requestCountText
        self.sessionCountText = sessionCountText
        self.subagentCount = max(0, subagentCount)
        self.costText = costText
        self.sharePctText = sharePctText
        self.clampedShare = clampedShare
        self.savingsText = savingsText
        self.savingsTone = savingsTone
        self.helpText = helpText
        self.showTopDivider = showTopDivider
    }
}

/// Grid coordinate `(col, row)` for zero-`ForEach` nonisolated 5-layer heatmap `Shape` rendering.
public struct UsageHeatmapGridCoord: Sendable, Equatable, Hashable {
    public let col: Int
    public let row: Int

    public nonisolated init(col: Int, row: Int) {
        self.col = col
        self.row = row
    }
}

public struct UsageActivityCellReadout: Sendable, Equatable {
    public let id: String
    public let col: Int
    public let row: Int
    public let primaryTitle: String
    public let detailLine: String
    public let copySummary: String
    public let isActive: Bool
    public let isOutsideWindow: Bool

    public nonisolated init(
        id: String,
        col: Int,
        row: Int,
        primaryTitle: String,
        detailLine: String,
        copySummary: String,
        isActive: Bool,
        isOutsideWindow: Bool
    ) {
        self.id = id
        self.col = col
        self.row = row
        self.primaryTitle = primaryTitle
        self.detailLine = detailLine
        self.copySummary = copySummary
        self.isActive = isActive
        self.isOutsideWindow = isOutsideWindow
    }
}

/// Pre-bucketed 5-layer geometry + O(1) lookup tables for BOTH `7×24` Weekday×Hour and `24-Week` Calendar heatmaps.
public struct UsageActivityHeatmapViewSnapshot: Sendable, Equatable {
    public static let matrixColumnCount: Int = 24
    public static let calendarWeekCount: Int = 24
    public static let weekdayRowCount: Int = 7

    // 7x24 matrix (cols=24 hours 0...23, rows=7 weekdays Mon=0...Sun=6)
    public let matrixOutside: [UsageHeatmapGridCoord]
    public let matrixEmpty: [UsageHeatmapGridCoord]
    public let matrixBucket1: [UsageHeatmapGridCoord]
    public let matrixBucket2: [UsageHeatmapGridCoord]
    public let matrixBucket3: [UsageHeatmapGridCoord]
    public let matrixBucket4: [UsageHeatmapGridCoord]
    public let matrixReadoutsByID: [String: UsageActivityCellReadout]
    public let matrixReadoutGrid: [UsageActivityCellReadout?] // 7 * 24 = 168 O(1) index `[row * 24 + col]`
    public let matrixActiveCount: Int
    public let matrixSummaryText: String?

    // 24-week calendar (cols=24 weeks 0...23, rows=7 weekdays Mon=0...Sun=6)
    public let calendarOutside: [UsageHeatmapGridCoord]
    public let calendarEmpty: [UsageHeatmapGridCoord]
    public let calendarBucket1: [UsageHeatmapGridCoord]
    public let calendarBucket2: [UsageHeatmapGridCoord]
    public let calendarBucket3: [UsageHeatmapGridCoord]
    public let calendarBucket4: [UsageHeatmapGridCoord]
    public let calendarReadoutsByID: [String: UsageActivityCellReadout]
    public let calendarReadoutGrid: [UsageActivityCellReadout?] // 24 * 7 = 168 O(1) index `[col * 7 + row]`
    public let calendarActiveDays: Int
    public let calendarSummaryText: String
    public let calendarStartLabel: String
    public let calendarMidLabel: String
    public let calendarEndLabel: String

    // Rolling 5h local burn rate
    public let burnRateState: UsageBurnRateState
    public let hasPricedData: Bool
    public let hasAnyTimestampedData: Bool

    public nonisolated func readout(for mode: UsageActivityViewMode, id: String) -> UsageActivityCellReadout? {
        switch mode {
        case .weekdayHour: return matrixReadoutsByID[id]
        case .calendar24Weeks: return calendarReadoutsByID[id]
        }
    }

    /// O(1) direct arithmetic lookup from grid `(col, row)` with zero linear scan.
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
    public let sessionCount: Int
    public let totalSubagentCount: Int
    public let subagentCostShare: Double
    public let medianAmplificationRatio: Double?
    public let hasConversationMetadata: Bool

    public nonisolated init(
        sessionCount: Int,
        totalSubagentCount: Int,
        subagentCostShare: Double,
        medianAmplificationRatio: Double?,
        hasConversationMetadata: Bool
    ) {
        self.sessionCount = sessionCount
        self.totalSubagentCount = totalSubagentCount
        self.subagentCostShare = subagentCostShare
        self.medianAmplificationRatio = medianAmplificationRatio
        self.hasConversationMetadata = hasConversationMetadata
    }
}

public enum UsageScatterDotLayer: Sendable, Equatable {
    case normal
    case amberOutlier
    case redOutlier
}

public struct UsageScatterDotGeometry: Sendable, Equatable {
    public let nx: CGFloat
    public let ny: CGFloat
    public let diameter: CGFloat

    public nonisolated init(nx: CGFloat, ny: CGFloat, diameter: CGFloat) {
        self.nx = nx
        self.ny = ny
        self.diameter = diameter
    }
}

public struct UsageScatterAxisTick: Identifiable, Sendable, Equatable {
    public let id: Int
    public let power10: Int
    public let t: CGFloat
    public let label: String

    public nonisolated init(power10: Int, t: CGFloat, label: String) {
        self.id = power10
        self.power10 = power10
        self.t = t
        self.label = label
    }
}

public struct UsageScatterIsoCostLine: Identifiable, Sendable, Equatable {
    public let id: Double
    public let ratePerMillion: Double
    public let label: String
    public let nx1: CGFloat
    public let ny1: CGFloat
    public let nx2: CGFloat
    public let ny2: CGFloat
    public let exitsTop: Bool

    public nonisolated init(
        ratePerMillion: Double,
        label: String,
        nx1: CGFloat,
        ny1: CGFloat,
        nx2: CGFloat,
        ny2: CGFloat,
        exitsTop: Bool
    ) {
        self.id = ratePerMillion
        self.ratePerMillion = ratePerMillion
        self.label = label
        self.nx1 = nx1
        self.ny1 = ny1
        self.nx2 = nx2
        self.ny2 = ny2
        self.exitsTop = exitsTop
    }
}

public struct UsageScatterRenderedPoint: Identifiable, Sendable, Equatable {
    public let id: String
    public let point: UsageScatterPoint
    public let nx: CGFloat
    public let ny: CGFloat
    public let diameter: CGFloat
    public let layer: UsageScatterDotLayer

    public nonisolated init(
        point: UsageScatterPoint,
        nx: CGFloat,
        ny: CGFloat,
        diameter: CGFloat,
        layer: UsageScatterDotLayer
    ) {
        self.id = point.id
        self.point = point
        self.nx = nx
        self.ny = ny
        self.diameter = diameter
        self.layer = layer
    }
}

/// Precomputed double-log (`log10`) scatter plot geometry, iso-cost reference lines, 3-layer dot arrays,
/// and X-sorted binary-search hit index cached by `(rowDataRevision, granularity)` on `UsageViewModel`.
public struct UsageScatterPlotModel: Sendable, Equatable {
    public nonisolated static let maxRequestPoints: Int = 2_000
    public nonisolated static let isoCostRatesPerMillion: [Double] = [0.1, 0.3, 1.0, 3.0, 10.0, 30.0, 100.0]
    public nonisolated static let maxIsoCostLines: Int = 4

    public let granularity: UsageScatterGranularity
    public let rawTotalCount: Int
    public let plottedCount: Int
    public let unpricedOrZeroOmittedCount: Int
    public let isTruncated: Bool
    public let xMinLog: Double
    public let xMaxLog: Double
    public let yMinLog: Double
    public let yMaxLog: Double
    public let xTicks: [UsageScatterAxisTick]
    public let yTicks: [UsageScatterAxisTick]
    public let isoCostLines: [UsageScatterIsoCostLine]
    public let pointsSortedByX: [UsageScatterRenderedPoint]
    public let normalDots: [UsageScatterDotGeometry]
    public let amberDots: [UsageScatterDotGeometry]
    public let redDots: [UsageScatterDotGeometry]
    public let hasRedOutliers: Bool
    public let hasAmberOutliers: Bool

    public nonisolated var isEmpty: Bool {
        pointsSortedByX.isEmpty
    }

    public nonisolated func point(forID id: String) -> UsageScatterRenderedPoint? {
        pointsSortedByX.first { $0.id == id }
    }

    /// O(log N) binary-search nearest-neighbor lookup in pixel coordinates with hysteresis
    /// (acquire radius `max(12, r + 6)`; keep current until cursor > 20pt away or another point is ≥3pt closer).
    public nonisolated func nearestPoint(
        to location: CGPoint,
        in size: CGSize,
        currentHoveredID: String?
    ) -> UsageScatterRenderedPoint? {
        let count = pointsSortedByX.count
        guard count > 0,
              location.x.isFinite, location.y.isFinite,
              size.width.isFinite, size.height.isFinite,
              size.width > 1, size.height > 1 else {
            return nil
        }

        let inset: CGFloat = 10
        let plotW = max(1, size.width - inset * 2)
        let plotH = max(1, size.height - inset * 2)

        func pixelCenter(for item: UsageScatterRenderedPoint) -> CGPoint {
            let px = round(inset + item.nx * plotW)
            let py = round(inset + (1.0 - item.ny) * plotH)
            return CGPoint(x: px, y: py)
        }

        var currentMatch: (item: UsageScatterRenderedPoint, dist: CGFloat)? = nil
        if let currentHoveredID, let currentItem = point(forID: currentHoveredID) {
            let c = pixelCenter(for: currentItem)
            let dist = hypot(location.x - c.x, location.y - c.y)
            if dist <= 20.0 {
                currentMatch = (currentItem, dist)
            }
        }

        // Binary search window: max possible acquire radius is max(12, 7 + 6) = 13pt, use 22pt margin.
        let searchMarginPx: CGFloat = 22.0
        let minNX = max(0.0, (location.x - searchMarginPx - inset) / plotW)
        let maxNX = min(1.0, (location.x + searchMarginPx - inset) / plotW)

        var lo = 0
        var hi = count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if pointsSortedByX[mid].nx < minNX {
                lo = mid + 1
            } else {
                hi = mid
            }
        }

        var best: (item: UsageScatterRenderedPoint, dist: CGFloat)? = nil
        var idx = lo
        while idx < count {
            let candidate = pointsSortedByX[idx]
            if candidate.nx > maxNX { break }
            let c = pixelCenter(for: candidate)
            let dist = hypot(location.x - c.x, location.y - c.y)
            let acquireRadius = max(12.0, candidate.diameter * 0.5 + 6.0)
            if dist <= acquireRadius {
                if let existing = best {
                    if dist < existing.dist {
                        best = (candidate, dist)
                    }
                } else {
                    best = (candidate, dist)
                }
            }
            idx += 1
        }

        if let current = currentMatch {
            if let candidate = best,
               candidate.item.id != current.item.id,
               candidate.dist + 3.0 < current.dist {
                return candidate.item
            }
            return current.item
        }

        return best?.item
    }

    public nonisolated static func build(
        from snapshot: UsageAggregateSnapshot,
        granularity: UsageScatterGranularity,
        focusedBucketInterval: DateInterval? = nil
    ) -> UsageScatterPlotModel {
        let rawPoints: [UsageScatterPoint]
        let rawValidCount: Int
        let omittedCount: Int

        switch granularity {
        case .session:
            let allSessions = focusedBucketInterval.map {
                snapshot.sessionScatterPoints(overlappingBucketInterval: $0)
            } ?? snapshot.sessionScatterPoints
            let valid = allSessions.filter { $0.totalTokens > 0 && $0.totalCostUSD.isFinite && $0.totalCostUSD > 0 }
            rawValidCount = valid.count
            omittedCount = max(0, allSessions.count - valid.count)
            rawPoints = valid

        case .request:
            let baseRequests = snapshot.scatterPoints(granularity: .request, limit: nil)
            let scopedRequests: [UsageScatterPoint] = if let interval = focusedBucketInterval {
                baseRequests.filter { pt in
                    guard let ts = pt.timestamp else { return false }
                    return ts >= interval.start && ts < interval.end
                }
            } else {
                baseRequests
            }
            let allValid = scopedRequests
                .filter { $0.totalTokens > 0 && $0.totalCostUSD.isFinite && $0.totalCostUSD > 0 }
            rawValidCount = allValid.count
            omittedCount = max(0, scopedRequests.count - allValid.count)
            if allValid.count > maxRequestPoints {
                // Keep ALL outliers, then fill remaining budget with most recent normal requests.
                let outliers = allValid.filter(\.isOutlier).sorted { lhs, rhs in
                    if lhs.totalCostUSD != rhs.totalCostUSD { return lhs.totalCostUSD > rhs.totalCostUSD }
                    return lhs.id < rhs.id
                }
                if outliers.count >= maxRequestPoints {
                    rawPoints = Array(outliers.prefix(maxRequestPoints))
                } else {
                    let budget = maxRequestPoints - outliers.count
                    let normals = allValid.filter { !$0.isOutlier }.sorted { lhs, rhs in
                        let lt = lhs.timestamp?.timeIntervalSince1970 ?? -.infinity
                        let rt = rhs.timestamp?.timeIntervalSince1970 ?? -.infinity
                        if lt != rt { return lt > rt }
                        return lhs.id < rhs.id
                    }
                    var combined: [UsageScatterPoint] = []
                    combined.reserveCapacity(maxRequestPoints)
                    combined.append(contentsOf: outliers)
                    combined.append(contentsOf: normals.prefix(budget))
                    rawPoints = combined
                }
            } else {
                rawPoints = allValid
            }
        }

        guard !rawPoints.isEmpty else {
            return UsageScatterPlotModel(
                granularity: granularity,
                rawTotalCount: rawValidCount,
                plottedCount: 0,
                unpricedOrZeroOmittedCount: omittedCount,
                isTruncated: false,
                xMinLog: 3,
                xMaxLog: 5,
                yMinLog: -2,
                yMaxLog: 0,
                xTicks: [],
                yTicks: [],
                isoCostLines: [],
                pointsSortedByX: [],
                normalDots: [],
                amberDots: [],
                redDots: [],
                hasRedOutliers: false,
                hasAmberOutliers: false
            )
        }

        var minLogX = Double.infinity
        var maxLogX = -Double.infinity
        var minLogY = Double.infinity
        var maxLogY = -Double.infinity
        var maxReqCount = 1

        for pt in rawPoints {
            let lx = log10(Double(pt.totalTokens))
            let ly = log10(pt.totalCostUSD)
            if lx < minLogX { minLogX = lx }
            if lx > maxLogX { maxLogX = lx }
            if ly < minLogY { minLogY = ly }
            if ly > maxLogY { maxLogY = ly }
            if pt.requestCount > maxReqCount { maxReqCount = pt.requestCount }
        }

        var xMin = floor(minLogX)
        var xMax = ceil(maxLogX)
        if xMax - xMin < 2.0 {
            let needed = 2.0 - (xMax - xMin)
            let leftPad = floor(needed / 2.0)
            let rightPad = needed - leftPad
            xMin -= leftPad
            xMax += rightPad
        }

        var yMin = floor(minLogY)
        var yMax = ceil(maxLogY)
        if yMax - yMin < 2.0 {
            let needed = 2.0 - (yMax - yMin)
            let bottomPad = floor(needed / 2.0)
            let topPad = needed - bottomPad
            yMin -= bottomPad
            yMax += topPad
        }

        let xSpan = max(1.0, xMax - xMin)
        let ySpan = max(1.0, yMax - yMin)

        let xTicks: [UsageScatterAxisTick] = (Int(xMin)...Int(xMax)).map { p in
            UsageScatterAxisTick(
                power10: p,
                t: CGFloat((Double(p) - xMin) / xSpan),
                label: UsageViewModel.formatLogTokenTick(p)
            )
        }
        let yTicks: [UsageScatterAxisTick] = (Int(yMin)...Int(yMax)).map { p in
            UsageScatterAxisTick(
                power10: p,
                t: CGFloat((Double(p) - yMin) / ySpan),
                label: UsageViewModel.formatLogDollarTick(p)
            )
        }

        // Iso-cost lines: y = x + log10(rate) - 6, clipped to [xMin, xMax] x [yMin, yMax], max 4 lines.
        var intersectingLines: [UsageScatterIsoCostLine] = []
        for rate in isoCostRatesPerMillion {
            let c = log10(rate) - 6.0
            let tStart = max(xMin, yMin - c)
            let tEnd = min(xMax, yMax - c)
            guard tEnd - tStart > 0.18 else { continue }
            let x1 = tStart
            let y1 = tStart + c
            let x2 = tEnd
            let y2 = tEnd + c
            let nx1 = CGFloat(min(max((x1 - xMin) / xSpan, 0.0), 1.0))
            let ny1 = CGFloat(min(max((y1 - yMin) / ySpan, 0.0), 1.0))
            let nx2 = CGFloat(min(max((x2 - xMin) / xSpan, 0.0), 1.0))
            let ny2 = CGFloat(min(max((y2 - yMin) / ySpan, 0.0), 1.0))
            let exitsTop = abs(y2 - yMax) < 1e-6
            let label = UsageViewModel.formatIsoCostLabel(rate)
            intersectingLines.append(
                UsageScatterIsoCostLine(
                    ratePerMillion: rate,
                    label: label,
                    nx1: nx1,
                    ny1: ny1,
                    nx2: nx2,
                    ny2: ny2,
                    exitsTop: exitsTop
                )
            )
        }

        let selectedIsoLines: [UsageScatterIsoCostLine]
        if intersectingLines.count <= maxIsoCostLines {
            selectedIsoLines = intersectingLines
        } else {
            var picked: [UsageScatterIsoCostLine] = []
            picked.reserveCapacity(maxIsoCostLines)
            let lastIdx = intersectingLines.count - 1
            for step in 0..<maxIsoCostLines {
                let idx = Int((Double(step) * Double(lastIdx) / Double(maxIsoCostLines - 1)).rounded())
                let line = intersectingLines[idx]
                if picked.last?.id != line.id {
                    picked.append(line)
                }
            }
            selectedIsoLines = picked
        }

        let maxReqDouble = Double(max(1, maxReqCount))
        var rendered: [UsageScatterRenderedPoint] = []
        rendered.reserveCapacity(rawPoints.count)
        var normalDots: [UsageScatterDotGeometry] = []
        var amberDots: [UsageScatterDotGeometry] = []
        var redDots: [UsageScatterDotGeometry] = []

        for pt in rawPoints {
            let lx = log10(Double(pt.totalTokens))
            let ly = log10(pt.totalCostUSD)
            let nx = CGFloat(min(max((lx - xMin) / xSpan, 0.0), 1.0))
            let ny = CGFloat(min(max((ly - yMin) / ySpan, 0.0), 1.0))
            let diameter: CGFloat = switch granularity {
            case .session:
                min(14.0, max(5.0, CGFloat(5.0 + 9.0 * sqrt(Double(max(1, pt.requestCount)) / maxReqDouble))))
            case .request:
                5.0
            }
            let layer: UsageScatterDotLayer
            if pt.isOutlier {
                if pt.usedAboveThreshold || pt.outlierReason == .longContextSurcharge {
                    layer = .redOutlier
                } else {
                    layer = .amberOutlier
                }
            } else {
                layer = .normal
            }
            let dot = UsageScatterDotGeometry(nx: nx, ny: ny, diameter: diameter)
            switch layer {
            case .normal: normalDots.append(dot)
            case .amberOutlier: amberDots.append(dot)
            case .redOutlier: redDots.append(dot)
            }
            rendered.append(
                UsageScatterRenderedPoint(
                    point: pt,
                    nx: nx,
                    ny: ny,
                    diameter: diameter,
                    layer: layer
                )
            )
        }

        rendered.sort { lhs, rhs in
            if lhs.nx != rhs.nx { return lhs.nx < rhs.nx }
            return lhs.id < rhs.id
        }

        return UsageScatterPlotModel(
            granularity: granularity,
            rawTotalCount: rawValidCount,
            plottedCount: rendered.count,
            unpricedOrZeroOmittedCount: omittedCount,
            isTruncated: granularity == .request && rawValidCount > rendered.count,
            xMinLog: xMin,
            xMaxLog: xMax,
            yMinLog: yMin,
            yMaxLog: yMax,
            xTicks: xTicks,
            yTicks: yTicks,
            isoCostLines: selectedIsoLines,
            pointsSortedByX: rendered,
            normalDots: normalDots,
            amberDots: amberDots,
            redDots: redDots,
            hasRedOutliers: !redDots.isEmpty,
            hasAmberOutliers: !amberDots.isEmpty
        )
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

    // Explicit formal state machines (zero loose boolean flags)
    public private(set) var telemetryMachine: UsageTelemetryMachine {
        didSet {
            if telemetryMachine != oldValue {
                syncSidebarBadgeTone()
            }
        }
    }
    public private(set) var pricingMachine: PricingCatalogMachine {
        didSet {
            if pricingMachine != oldValue {
                syncSidebarBadgeTone()
            }
        }
    }
    public private(set) var activationState: UsageActivationState {
        didSet {
            if activationState != oldValue {
                syncSidebarBadgeTone()
            }
        }
    }
    public private(set) var hitstopMachine: UsageHitstopConfirmationMachine = UsageHitstopConfirmationMachine()
    public private(set) var customDateDraftMachine: UsageCustomDateDraftMachine = UsageCustomDateDraftMachine()
    public private(set) var searchMachine: UsageDebouncedSearchMachine = UsageDebouncedSearchMachine()
    public private(set) var autoRefreshState: UsageAutoRefreshState = .stopped
    public private(set) var activeScanTaskID: UInt64 = 0

    // Observable telemetry & pricing projections
    public private(set) var snapshot: UsageAggregateSnapshot
    public private(set) var heroMetrics: UsageHeroMetricSnapshot
    public private(set) var hasRequestsInWindow: Bool
    /// Deduplicated sidebar status dot tone for `.usage` so `MainWorkspaceRootView` and `AppShellView`
    /// never rebuild on time-range switches when the badge tone stays unchanged.
    public private(set) var sidebarBadgeTone: StatusDotTone?
    public private(set) var sortedModels: [ModelUsageSummary]
    public private(set) var filteredRequests: [UsageRequestRecord] = []
    public private(set) var availableRequestModels: [UsageRequestModelFilterOption] = []
    public private(set) var catalog: PricingCatalog
    public private(set) var rowDataRevision: UInt64 = 0
    public private(set) var requestDataRevision: UInt64 = 0
    public private(set) var requestScrollToTopToken: UInt64 = 0
    public private(set) var requestQueryState: UsageRequestQueryState = .synchronized
    public private(set) var lastPricingRefreshedAt: Date?
    public private(set) var lastSyncedAt: Date?
    public private(set) var backoffUntil: Date?
    public private(set) var lastScanErrorMessage: String?
    public private(set) var lastPricingErrorMessage: String?
    public private(set) var lastCollectionResult: UsageCollectionResult?
    /// Read-only 3-tier pricing chain diagnostic report (`models.dev -> LiteLLM -> bundledSnapshot`, C1).
    public private(set) var pricingTierReport: PricingTierAttemptReport

    /// Explicit total FSM owning active tab, attribution lens, activity heatmap lens, explore lens,
    /// heatmap metric, time-window selection, scope/diagnostic/attribution filters, workspace filter,
    /// session sort, expanded session tree IDs, and mutually-exclusive in-page detail navigation.
    public private(set) var navigationMachine: UsageNavigationMachine = UsageNavigationMachine()

    /// Explicit total single-flight export FSM with monotonic generation immunity.
    public private(set) var exportMachine: UsageExportMachine = UsageExportMachine()

    public var isExporting: Bool {
        exportMachine.isRunning
    }

    public var activeTab: UsageViewTab {
        get { navigationMachine.activeTab }
        set {
            let oldValue = navigationMachine.activeTab
            guard newValue != oldValue else { return }
            navigationMachine.transition(.selectTab(newValue))
            if newValue == .requests, case .deferred(let resetScroll) = requestQueryState {
                refreshFilteredRequests(resetScroll: resetScroll, clearStaleOnAsyncStart: true)
            }
        }
    }

    public var attributionLens: UsageAttributionLens {
        get { navigationMachine.attributionLens }
        set {
            guard navigationMachine.attributionLens != newValue else { return }
            navigationMachine.transition(.selectAttributionLens(newValue))
        }
    }

    public var activityViewMode: UsageActivityViewMode {
        get { navigationMachine.activityViewMode }
        set {
            guard navigationMachine.activityViewMode != newValue else { return }
            navigationMachine.transition(.selectActivityViewMode(newValue))
        }
    }

    public var exploreLens: UsageExploreLens {
        get { navigationMachine.exploreLens }
        set {
            guard navigationMachine.exploreLens != newValue else { return }
            navigationMachine.transition(.selectExploreLens(newValue))
        }
    }

    public var heatmapMetric: UsageHeatmapMetric {
        get { navigationMachine.heatmapMetric }
        set {
            guard navigationMachine.heatmapMetric != newValue else { return }
            navigationMachine.transition(.selectHeatmapMetric(newValue))
            historicalRhythmSnapshotCache = nil
            bumpRowDataRevision()
        }
    }

    public var scatterGranularity: UsageScatterGranularity = .session

    public var sessionSortKey: UsageSessionSortKey {
        get { navigationMachine.sessionSort }
        set {
            guard navigationMachine.sessionSort != newValue else { return }
            navigationMachine.transition(.selectSessionSort(newValue))
        }
    }

    public var workspaceFilterState: UsageWorkspaceFilterState {
        navigationMachine.workspaceFilter
    }

    public var selectedWorkspaceFilterID: String? {
        get { navigationMachine.workspaceFilter.workspaceID }
        set {
            if let id = newValue {
                let name = resolvedWorkspaceDisplayName(for: id)
                navigationMachine.transition(.drillIntoWorkspace(id: id, displayName: name))
            } else {
                navigationMachine.transition(.clearWorkspaceFilter)
            }
        }
    }

    public var expandedSessionIDs: Set<String> {
        navigationMachine.expandedSessionIDs
    }

    // MARK: - Unified Time Window & Scope Projections

    public var timeWindowSelection: UsageTimeWindowSelection {
        navigationMachine.timeWindowSelection
    }

    public var selectedPresetSelection: UsageRangePreset? {
        navigationMachine.selectedRangePreset
    }

    public var customDateRange: UsageCustomDateRange? {
        navigationMachine.customDateRange
    }

    public var customDateDraft: UsageCustomDateDraftMachine.State {
        customDateDraftMachine.state
    }

    // Bridge for Track 2A/2B/2C & GUISmokeRunner
    public var selectedRangePreset: UsageRangePreset {
        navigationMachine.selectedRangePreset ?? UsageRangePreset.from(navigationMachine.equivalentTimeRange)
    }

    // Bridge for Track 2A/2B/2C
    public var selectedTimeRange: UsageTimeRange {
        get { navigationMachine.equivalentTimeRange }
        set {
            let preset = UsageRangePreset.from(newValue)
            selectRangePreset(preset)
        }
    }

    public var focusedBucketID: String? {
        navigationMachine.focusedBucketID
    }

    public var focusedBucket: UsageTrendBucketFocus? {
        guard let bucketID = navigationMachine.focusedBucketID else { return nil }
        return snapshot.bucketFocus(
            forBucketID: bucketID,
            isHourly: navigationMachine.timeWindowSelection.isHourlyTrend,
            calendar: .current
        )
    }

    public var heatmapDrillState: UsageHeatmapDrillState {
        navigationMachine.heatmapDrillState
    }

    public var heatmapDrillFilter: UsageHeatmapDrillFilter? {
        navigationMachine.heatmapDrillFilter
    }

    public var requestDiagnosticFilter: UsageRequestDiagnosticFilter {
        navigationMachine.requestDiagnosticFilter
    }

    public var requestAttributionFilter: UsageRequestAttributionFilter? {
        navigationMachine.requestAttributionFilter
    }

    public var hasActiveScopeFilters: Bool {
        navigationMachine.hasActiveScopeFilters
    }

    public var searchQueryText: String {
        searchMachine.activeQuery
    }

    public var appliedSearchQuery: String {
        searchMachine.appliedQuery
    }

    public var isSearchPending: Bool {
        searchMachine.isDebouncing || searchMachine.isApplying
    }

    public var activeOverviewMetric: UsageOverviewMetric = .tokens
    // Bridge for Track 2A/2B/2C (remove in Step 2.D once UsageModuleView drops legacy hero breakdown)
    public var tokenBreakdownState: UsageTokenBreakdownState = .collapsed
    public var trendChartStyle: UsageTrendChartStyle = .bar
    public var visibleRequestColumns: Set<UsageRequestColumnID> = UsageRequestColumnID.defaultVisibleSet

    public var sortKey: UsageModelSortKey {
        didSet {
            guard sortKey != oldValue else { return }
            resortInMemory()
        }
    }

    public var requestSortKey: UsageRequestSortKey = .timeDescending {
        didSet {
            guard requestSortKey != oldValue else { return }
            refreshFilteredRequests(resetScroll: true)
        }
    }

    public var selectedRequestModelFilter: String? = nil {
        didSet {
            guard selectedRequestModelFilter != oldValue else { return }
            refreshFilteredRequests(resetScroll: true)
        }
    }

    public var requestTimingFilter: UsageRequestTimingFilter = .all {
        didSet {
            guard requestTimingFilter != oldValue else { return }
            refreshFilteredRequests(resetScroll: true)
        }
    }

    public var selectedRequestKey: TurnKey? = nil

    /// Explicit total in-page push navigation route backed by `UsageNavigationMachine` (zero modal popups).
    public var detailRoute: UsageDetailRoute {
        navigationMachine.detailRoute
    }

    /// Single mutually-exclusive inspection target projection backed by `UsageNavigationMachine`.
    /// Simultaneous session + request inspection is compile-time and runtime impossible.
    public var inspectionTarget: UsageInspectionTarget? {
        get { navigationMachine.inspectionTarget }
        set {
            if let target = newValue {
                navigationMachine.transition(.openInspection(target))
            } else {
                navigationMachine.transition(.popDetail)
            }
        }
    }

    public var inspectedRequestKey: TurnKey? {
        get { navigationMachine.detailRoute.requestKey }
        set {
            if let key = newValue {
                navigationMachine.transition(.pushRequestDetail(turnKey: key))
            } else if case .requestDetail = navigationMachine.detailRoute {
                navigationMachine.transition(.popDetail)
            }
        }
    }

    public var inspectedSessionID: String? {
        get { navigationMachine.detailRoute.sessionID }
        set {
            if let id = newValue {
                navigationMachine.transition(.pushSessionDetail(rootConversationID: id))
            } else if case .sessionDetail = navigationMachine.detailRoute {
                navigationMachine.transition(.popDetail)
            }
        }
    }

    public var refreshInterval: UsageRefreshInterval {
        didSet {
            guard refreshInterval != oldValue else { return }
            if let preferencesController, preferencesController.usageRefreshInterval != refreshInterval {
                preferencesController.usageRefreshInterval = refreshInterval
            }
            syncAutoRefreshLoop()
        }
    }

    public let enableIO: Bool

    private struct PreparedCacheKey: Sendable, Equatable, Hashable {
        let turnsGeneration: UInt64
        let catalogGeneration: UInt64
    }

    private struct PrecomputedRangesCache: Sendable {
        let key: PreparedCacheKey
        let bundle: UsageTimeRangeSnapshotBundle
        let modelOptionsByRange: [UsageTimeRange: [UsageRequestModelFilterOption]]
    }

    private struct RowSnapshotCacheKey: Hashable {
        let snapshotKey: PreparedCacheKey
        let windowRange: Range<Int>
        let timeWindowSelection: UsageTimeWindowSelection
        let sortKey: UsageModelSortKey
        let language: ResolvedLanguage
    }

    private struct ResolvedPricingCacheKey: Hashable {
        let catalogGeneration: UInt64
        let canonicalFamilyID: String
        let displayName: String
        let timestampSeconds: Double?
    }

    private struct RequestQueryCacheKey: Sendable, Hashable {
        let snapshotKey: PreparedCacheKey
        let windowRange: Range<Int>
        let timeWindowSelection: UsageTimeWindowSelection
        let modelFilter: String?
        let timingFilter: UsageRequestTimingFilter
        let focusedBucketID: String?
        let heatmapDrillFilter: UsageHeatmapDrillFilter?
        let diagnosticFilter: UsageRequestDiagnosticFilter
        let attributionFilter: UsageRequestAttributionFilter?
        let searchQuery: String
        let sortKey: UsageRequestSortKey
    }

    private struct ResliceTarget: Equatable {
        let key: PreparedCacheKey
        let day24h: Int?
        let days7: Int?
        let days30: Int?
        let all: Int?
    }

    private struct InFlightReslice: Equatable {
        let target: ResliceTarget
        let isInteractive: Bool
    }

    private struct PresetSnapshotCacheEntry: Sendable {
        let key: PreparedCacheKey
        let selection: UsageTimeWindowSelection
        let windowRange: Range<Int>
        let snapshot: UsageAggregateSnapshot
        let modelOptions: [UsageRequestModelFilterOption]
    }

    private struct TrendSeriesCacheEntry {
        let revision: UInt64
        let metric: UsageOverviewMetric
        let selection: UsageTimeWindowSelection
        let language: ResolvedLanguage
        let series: UsageTrendSeriesSnapshot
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
    @ObservationIgnored private var activeSnapshotKey: PreparedCacheKey = PreparedCacheKey(turnsGeneration: 0, catalogGeneration: 0)
    @ObservationIgnored private var activeWindowRange: Range<Int> = 0..<0
    @ObservationIgnored private var activeTimeWindowSelection: UsageTimeWindowSelection = .preset(.all)
    @ObservationIgnored private var preparedIndex: (key: PreparedCacheKey, index: UsagePreparedIndex)?
    @ObservationIgnored private var precomputedRanges: PrecomputedRangesCache?
    @ObservationIgnored private var windowSelectionSnapshotCache: [UsageTimeWindowSelection: PresetSnapshotCacheEntry] = [:]
    @ObservationIgnored private var windowSelectionCacheOrder: [UsageTimeWindowSelection] = []
    @ObservationIgnored private var inFlightRebuildKey: PreparedCacheKey?
    @ObservationIgnored private var inFlightReslice: InFlightReslice?
    @ObservationIgnored private var overrideRequestByKey: [TurnKey: UsageRequestRecord] = [:]
    @ObservationIgnored private var rowSnapshotCache: (revision: UInt64, language: ResolvedLanguage, rows: [UsageModelRowSnapshot])?
    @ObservationIgnored private var workspaceRowSnapshotCache: (revision: UInt64, language: ResolvedLanguage, rows: [UsageWorkspaceRowSnapshot])?
    @ObservationIgnored private var effortRowSnapshotCache: (revision: UInt64, language: ResolvedLanguage, rows: [UsageEffortRowSnapshot])?
    @ObservationIgnored private var clientSurfaceRowSnapshotCache: (revision: UInt64, language: ResolvedLanguage, rows: [UsageClientSurfaceRowSnapshot])?
    @ObservationIgnored private var activityHeatmapSnapshotCache: (revision: UInt64, language: ResolvedLanguage, snapshot: UsageActivityHeatmapViewSnapshot)?
    @ObservationIgnored private var historicalRhythmSnapshotCache: (revision: UInt64, metric: UsageHeatmapMetric, language: ResolvedLanguage, snapshot: UsageHistoricalRhythmViewSnapshot)?
    @ObservationIgnored private var overviewCostAnatomyCache: (revision: UInt64, language: ResolvedLanguage, snapshot: UsageOverviewCostAnatomySnapshot)?
    @ObservationIgnored private var attributionTopDriverCache: (revision: UInt64, language: ResolvedLanguage, driver: UsageAttributionTopDriverSnapshot?)?
    @ObservationIgnored private var sessionDetailViewSnapshotCache: (
        revision: UInt64,
        sessionID: String,
        selectedActorID: String?,
        topStepsSort: UsageSessionTopStepSort,
        language: ResolvedLanguage,
        snapshot: UsageSessionDetailViewSnapshot
    )?
    @ObservationIgnored private var sessionViewSnapshotCache: (
        revision: UInt64,
        workspaceFilter: UsageWorkspaceFilterState,
        focusedBucketID: String?,
        sortKey: UsageSessionSortKey,
        language: ResolvedLanguage,
        viewSnapshot: UsageSessionsViewSnapshot
    )?
    @ObservationIgnored private var trendSeriesCache: TrendSeriesCacheEntry?
    @ObservationIgnored private var scatterPlotCache: (revision: UInt64, granularity: UsageScatterGranularity, focusedBucketID: String?, model: UsageScatterPlotModel)?
    @ObservationIgnored private var rowSnapshotsByKey: [RowSnapshotCacheKey: [UsageModelRowSnapshot]] = [:]
    @ObservationIgnored private var resolvedPricingCache: [ResolvedPricingCacheKey: ResolvedModelPricing?] = [:]
    @ObservationIgnored private var requestQueryCache: [RequestQueryCacheKey: [UsageRequestRecord]] = [:]
    @ObservationIgnored private var requestQueryCacheOrder: [RequestQueryCacheKey] = []
    @ObservationIgnored private var scanTriggerOrigin: UsageTriggerOrigin = .none
    @ObservationIgnored private var pricingTriggerOrigin: UsageTriggerOrigin = .none
    @ObservationIgnored private var nextScanTaskID: UInt64 = 0
    @ObservationIgnored private var scanGeneration: UInt64 = 0
    @ObservationIgnored private var pricingGeneration: UInt64 = 0
    @ObservationIgnored private var aggregationGeneration: UInt64 = 0
    @ObservationIgnored private var requestFilterGeneration: UInt64 = 0
    @ObservationIgnored private var autoRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var autoRefreshWatcherAttempted: Bool = false
    @ObservationIgnored private var hasLoggedPermissionDenied = false

    private enum ManagedTaskSlot: Hashable, Sendable {
        case autoRefresh
        case didBecomeActive
        case scan
        case pricing
        case hydration
        case aggregation
        case requestFilter
        case searchDebounce
        case confirmation
        case backoff
        case export
    }

    @ObservationIgnored private let managedTasksLock = OSAllocatedUnfairLock<[ManagedTaskSlot: Task<Void, Never>]>(initialState: [:])
    @ObservationIgnored private var confirmationTask: Task<Void, Never>?
    @ObservationIgnored private var backoffTask: Task<Void, Never>?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var pricingTask: Task<Void, Never>?
    @ObservationIgnored private var hydrationTask: Task<Void, Never>?
    @ObservationIgnored private var aggregationTask: Task<Void, Never>?
    @ObservationIgnored private var requestFilterTask: Task<Void, Never>?
    @ObservationIgnored private var searchDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var permissionMonitorState: UsagePermissionMonitorState = .inactive
    @ObservationIgnored private var viewVisibilityState: UsageVisibilityState = .hidden
    @ObservationIgnored private var windowActivityState: UsageWindowActivityState = .active
    public private(set) var lastValidSnapshotAt: Date?

    private enum UsageVisibilityState: Equatable {
        case hidden
        case visible
    }

    private enum UsageWindowActivityState: Equatable {
        case inactive
        case active
    }

    private nonisolated static let backgroundAggregationThreshold: Int = 500
    private nonisolated static let backgroundResliceThreshold: Int = 2_000
    private nonisolated static let asyncRequestSortThreshold: Int = 2_000
    private nonisolated static let maxRequestQueryCacheEntries: Int = 8
    private nonisolated static let maxRowSnapshotCacheEntries: Int = 16
    private nonisolated static let maxWindowSelectionCacheEntries: Int = 12
    private nonisolated static let watcherFallbackIntervalSeconds: Int = 60
    private nonisolated static let coldStartRecentWindowSeconds: TimeInterval = 7 * 86_400
    private nonisolated static let usdSubTenthMilliThreshold = Decimal(sign: .plus, exponent: -4, significand: 1)
    private nonisolated static let usdTenthDollarThreshold = Decimal(sign: .plus, exponent: -1, significand: 1)

    public init(
        proxyHub: ProxyHubViewModel? = nil,
        preferencesController: AppPreferencesController? = nil,
        paths: AppSupportPaths = AppSupportPaths(),
        enableIO: Bool = true,
        collector: AntigravityUsageCollector? = nil,
        pricingService: ModelPricingService? = nil,
        overrideSnapshot: UsageAggregateSnapshot? = nil,
        overridePricingBaseline: PricingCatalogMachine.Baseline? = nil,
        overridePricingRefreshedAt: Date? = nil,
        overrideReferenceDate: Date? = nil,
        autoRefreshSleepProvider: (@Sendable (Int) async throws -> Void)? = nil,
        scanTimeoutSeconds: TimeInterval = 30.0,
        pricingRefreshTimeoutSeconds: TimeInterval = 20.0,
        collectOverride: (@Sendable (Date) async throws -> UsageCollectionResult)? = nil
    ) {
        self.proxyHub = proxyHub
        self.preferencesController = preferencesController
        self.enableIO = enableIO
        self.overrideSnapshot = overrideSnapshot
        self.overrideReferenceDate = overrideReferenceDate ?? overrideSnapshot?.generatedAt
        self.autoRefreshSleepProvider = autoRefreshSleepProvider
        self.scanTimeoutSeconds = scanTimeoutSeconds
        self.pricingRefreshTimeoutSeconds = pricingRefreshTimeoutSeconds
        self.collectOverride = collectOverride
        self.refreshInterval = preferencesController?.usageRefreshInterval ?? .seconds60

        // Zero disk or network IO in init(): actors and directory watcher only store paths until activated.
        let resolvedCollector = collector ?? AntigravityUsageCollector(
            roots: AntigravityUsageCollector.defaultRoots(),
            cacheFileURL: enableIO ? AntigravityUsageCollector.defaultCacheFileURL(paths: paths) : nil
        )
        self.collector = resolvedCollector
        self.directoryWatcher = (enableIO && autoRefreshSleepProvider == nil)
            ? UsageDirectoryWatcher(roots: resolvedCollector.roots, debounceInterval: 0.25)
            : nil
        self.pricingService = pricingService ?? ModelPricingService(
            cacheDirectory: enableIO ? ModelPricingService.defaultCacheDirectory(paths: paths) : nil
        )
        self.catalog = BundledPricingSnapshot.defaultCatalog
        self.sortKey = .costDescending

        if let overrideSnapshot {
            let presence: SnapshotPresence = overrideSnapshot.isEmpty ? .empty : .populated
            let initialSelection = UsageTimeWindowSelection.timeRange(overrideSnapshot.timeRange)
            let baseline = overridePricingBaseline ?? .remoteCached(source: .modelsDev, isStale: false)
            self.navigationMachine = UsageNavigationMachine(
                activeTab: .overview,
                timeWindowSelection: initialSelection
            )
            self.activeWindowRange = 0..<overrideSnapshot.requests.count
            self.activeTimeWindowSelection = initialSelection
            self.snapshot = overrideSnapshot
            self.heroMetrics = UsageHeroMetricSnapshot(from: overrideSnapshot)
            self.hasRequestsInWindow = !overrideSnapshot.requests.isEmpty
            self.sortedModels = overrideSnapshot.sortedModels(by: .costDescending)
            self.telemetryMachine = UsageTelemetryMachine(initialState: .ready(presence: presence))
            self.pricingMachine = PricingCatalogMachine(initialState: .idle(baseline))
            self.pricingTierReport = Self.resolveInitialTierReport(baseline: baseline)
            self.lastPricingRefreshedAt = overridePricingRefreshedAt ?? overrideSnapshot.generatedAt
            self.lastSyncedAt = overrideSnapshot.generatedAt
            self.lastValidSnapshotAt = overrideSnapshot.isEmpty ? nil : overrideSnapshot.generatedAt
            self.activationState = .active
            self.sidebarBadgeTone = Self.resolveSidebarBadgeTone(
                telemetryMachine: self.telemetryMachine,
                pricingMachine: self.pricingMachine,
                activationState: self.activationState,
                hasUnpricedTurns: overrideSnapshot.hasUnpricedTurns
            )
            self.syncOverrideRequestIndexes(from: overrideSnapshot, resetScroll: false)
        } else {
            let isLiveAppContext = (preferencesController != nil)
            let initialPreset: UsageRangePreset = isLiveAppContext ? .today : .days7
            let initialRange: UsageTimeRange = initialPreset.equivalentTimeRange
            let baseline = overridePricingBaseline ?? .bundledOnly
            self.navigationMachine = UsageNavigationMachine(
                activeTab: .overview,
                timeWindowSelection: .preset(initialPreset)
            )
            self.activeTimeWindowSelection = .preset(initialPreset)
            let empty = UsageAggregateSnapshot.empty(timeRange: initialRange)
            self.snapshot = empty
            self.heroMetrics = UsageHeroMetricSnapshot(from: empty)
            self.hasRequestsInWindow = false
            self.sortedModels = []
            self.telemetryMachine = UsageTelemetryMachine(initialState: .idle)
            self.pricingMachine = PricingCatalogMachine(initialState: .idle(baseline))
            self.pricingTierReport = Self.resolveInitialTierReport(baseline: baseline)
            self.lastPricingRefreshedAt = overridePricingRefreshedAt
            self.lastSyncedAt = nil
            self.lastValidSnapshotAt = nil
            self.activationState = .dormant
            self.sidebarBadgeTone = Self.resolveSidebarBadgeTone(
                telemetryMachine: self.telemetryMachine,
                pricingMachine: self.pricingMachine,
                activationState: self.activationState,
                hasUnpricedTurns: false
            )
        }
    }

    deinit {
        directoryWatcher?.stop()
        let tasks = managedTasksLock.withLock { table -> [Task<Void, Never>] in
            let active = Array(table.values)
            table.removeAll()
            return active
        }
        for task in tasks {
            task.cancel()
        }
    }

    private func setManagedTask(_ task: Task<Void, Never>?, for slot: ManagedTaskSlot) {
        let previous = managedTasksLock.withLock { table -> Task<Void, Never>? in
            let old = table[slot]
            if let task {
                table[slot] = task
            } else {
                table.removeValue(forKey: slot)
            }
            return old
        }
        if let previous, previous != task {
            previous.cancel()
        }
    }

    // MARK: - Derived Projections

    public var isScanning: Bool {
        telemetryMachine.isScanning
    }

    public var isRefreshingPrices: Bool {
        pricingMachine.isRefreshing
    }

    public var isScanConfirmed: Bool {
        hitstopMachine.isConfirmed(.rescan)
    }

    public var isPricingRefreshConfirmed: Bool {
        hitstopMachine.isConfirmed(.refreshPrices)
    }

    public func isCopyConfirmed(_ target: UsageHitstopTarget) -> Bool {
        hitstopMachine.isConfirmed(target)
    }

    public var skippedBusyDatabases: Int {
        lastCollectionResult?.skippedBusyDatabases ?? 0
    }

    public var skippedBusySummaryDBs: Int {
        lastCollectionResult?.skippedBusySummaryDBs ?? 0
    }

    public var totalSkippedBusyDBs: Int {
        skippedBusyDatabases + skippedBusySummaryDBs
    }

    public var pricingCoverage: UsagePricingCoverageState {
        heroMetrics.pricingCoverage
    }

    public var hasUnpricedRequests: Bool {
        heroMetrics.unpricedRequests > 0
    }

    public var isPartiallyPriced: Bool {
        if case .partiallyPriced = heroMetrics.pricingCoverage { return true }
        return false
    }

    public var isAllUnpriced: Bool {
        heroMetrics.pricingCoverage == .completelyUnpriced
    }

    public var pricedRequestCount: Int {
        heroMetrics.pricedRequests
    }

    public var unpricedRequestCount: Int {
        heroMetrics.unpricedRequests
    }

    public var hasConversationMetadata: Bool {
        heroMetrics.hasConversationMetadata
    }

    public var historicalRhythm: UsageHistoricalRhythmSnapshot {
        snapshot.historicalRhythm
    }

    public var rolling5hBurnRate: UsageBurnRateState {
        snapshot.rolling5hBurnRate
    }

    public var rolling5hBurnRateDetail: UsageBurnRateDetail {
        snapshot.rolling5hBurnRateDetail
    }

    /// C6: Switches ONLY the 4 primary hero scalars and pricing coverage when a trend bucket is focused;
    /// falls back cleanly to `heroMetrics` when no bucket is focused.
    public var focusedHeroMetrics: UsageHeroMetricSnapshot {
        guard let focus = focusedBucket else { return heroMetrics }
        if focus.isHourly, let bucket = snapshot.hourlyBuckets.first(where: { $0.hourKey == focus.bucketID }) {
            return UsageHeroMetricSnapshot(
                totalCostUSD: bucket.totalCostUSD,
                totalRequests: bucket.requestCount,
                pricedRequests: bucket.pricedRequestCount,
                unpricedRequests: bucket.unpricedRequestCount,
                totalTokens: bucket.totalTokens,
                totalInputTokens: bucket.inputTokens,
                totalOutputTokens: bucket.outputTokens,
                totalCacheReadTokens: bucket.cacheReadTokens,
                totalCacheWriteTokens: bucket.cacheWriteTokens,
                overallCacheHitRate: bucket.cacheHitRate,
                weightedDecodeTokensPerSecond: heroMetrics.weightedDecodeTokensPerSecond,
                weightedEstimatedTokensPerSecond: heroMetrics.weightedEstimatedTokensPerSecond,
                medianTTFTMs: heroMetrics.medianTTFTMs,
                finOps: heroMetrics.finOps,
                sessionCount: heroMetrics.sessionCount,
                pricingCoverage: bucket.pricingCoverage,
                metadataAvailability: heroMetrics.metadataAvailability
            )
        }
        if !focus.isHourly, let bucket = snapshot.dailyBuckets.first(where: { $0.dayKey == focus.bucketID }) {
            return UsageHeroMetricSnapshot(
                totalCostUSD: bucket.totalCostUSD,
                totalRequests: bucket.requestCount,
                pricedRequests: bucket.pricedRequestCount,
                unpricedRequests: bucket.unpricedRequestCount,
                totalTokens: bucket.totalTokens,
                totalInputTokens: bucket.inputTokens,
                totalOutputTokens: bucket.outputTokens,
                totalCacheReadTokens: bucket.cacheReadTokens,
                totalCacheWriteTokens: bucket.cacheWriteTokens,
                overallCacheHitRate: bucket.cacheHitRate,
                weightedDecodeTokensPerSecond: heroMetrics.weightedDecodeTokensPerSecond,
                weightedEstimatedTokensPerSecond: heroMetrics.weightedEstimatedTokensPerSecond,
                medianTTFTMs: heroMetrics.medianTTFTMs,
                finOps: heroMetrics.finOps,
                sessionCount: heroMetrics.sessionCount,
                pricingCoverage: bucket.pricingCoverage,
                metadataAvailability: heroMetrics.metadataAvailability
            )
        }
        return heroMetrics
    }

    private nonisolated static func resolveInitialTierReport(
        baseline: PricingCatalogMachine.Baseline
    ) -> PricingTierAttemptReport {
        switch baseline {
        case .bundledOnly:
            return .bundledOnly
        case .remoteCached(let source, let isStale):
            return .forHydratedCache(source: source, isStale: isStale)
        }
    }

    private func syncSidebarBadgeTone() {
        let next = Self.resolveSidebarBadgeTone(
            telemetryMachine: telemetryMachine,
            pricingMachine: pricingMachine,
            activationState: activationState,
            hasUnpricedTurns: snapshot.hasUnpricedTurns
        )
        if sidebarBadgeTone != next {
            sidebarBadgeTone = next
        }
    }

    private nonisolated static func resolveSidebarBadgeTone(
        telemetryMachine: UsageTelemetryMachine,
        pricingMachine: PricingCatalogMachine,
        activationState: UsageActivationState,
        hasUnpricedTurns: Bool
    ) -> StatusDotTone? {
        if telemetryMachine.errorKind != nil {
            return .red
        }
        if hasUnpricedTurns || pricingMachine.backoffReason != nil {
            return .amber
        }
        if telemetryMachine.snapshotPresence == .populated {
            return .green
        }
        if activationState == .dormant {
            return nil
        }
        return .neutral
    }

    public var pricingBadgeTone: StatusDotTone {
        if pricingMachine.backoffReason != nil {
            return .amber
        }
        switch pricingMachine.baseline {
        case .bundledOnly:
            return .neutral
        case .remoteCached(_, let isStale):
            return isStale ? .amber : .green
        }
    }

    public var effectiveReferenceDate: Date {
        overrideReferenceDate ?? Date()
    }

    public var isPermissionDenied: Bool {
        telemetryMachine.errorKind == .permissionDenied
    }

    public var isOfflineSnapshotDegraded: Bool {
        guard telemetryMachine.snapshotPresence == .populated else {
            return false
        }
        if telemetryMachine.errorKind != nil {
            return true
        }
        if pricingMachine.backoffReason != nil {
            return true
        }
        if activationState == .active, pricingMachine.baseline == .bundledOnly {
            return true
        }
        return false
    }

    public func offlineSnapshotBadgeText(l10n: L10n) -> String {
        if let snapshotTime = lastValidSnapshotAt {
            let formatted = Self.formatShortClockTime(snapshotTime)
            return l10n.usageOfflineSnapshotWithTime(formatted)
        }
        return l10n.usageOfflineSnapshotLabel
    }

    public var hasRawRecordsAcrossAllRanges: Bool {
        !rawTurns.isEmpty || (overrideSnapshot?.isEmpty == false)
    }

    /// Resolves the outbound network policy for public pricing catalog refreshes, honoring both
    /// `ProxyConfig.routingMode` and `AppPreferences.updateProxyPolicy`.
    ///
    /// Privacy rule: NEVER silently bypasses system proxy via `.direct`; under `.appProxyOnly`,
    /// unavailable/invalid proxies fail closed with `.blockedFailClosed`.
    public func resolvePricingNetworkPolicy() -> PricingNetworkPolicy {
        let updatePolicy = preferencesController?.preferences.updateProxyPolicy ?? .automatic
        let probeReport: AppUpdateProxyProbeReport?
        if case .completed(let report, _) = proxyHub?.probeState {
            probeReport = AppUpdateProxyProbeReport(
                socksReachable: report.socksReachable,
                httpOnlyDetected: report.httpOnlyDetected,
                httpsReachable: report.httpsReachable
            )
        } else {
            probeReport = nil
        }

        let decision = AppUpdateRouteResolver.resolve(
            policy: updatePolicy,
            config: proxyHub?.config,
            probeCompletedReport: probeReport
        )
        switch decision {
        case .systemProxy:
            return .systemProxy
        case .appProxy(let resolvedConfig, let transport):
            let mapped: AppProxyTransport = (transport == .socks5) ? .socks5 : .httpConnect
            return .useProxy(resolvedConfig, transport: mapped)
        case .blockedFailClosed:
            return .blockedFailClosed
        case .needsExternalProbe:
            return updatePolicy == .appProxyOnly ? .blockedFailClosed : .systemProxy
        }
    }

    private func resolveEffectivePricingRoutePreflightAsync() async -> AppUpdateRoutePreflightOutcome {
        await AppUpdateRouteCoordinator.resolve(
            policyProvider: { [weak self] in
                await MainActor.run {
                    self?.preferencesController?.preferences.updateProxyPolicy ?? .automatic
                }
            },
            configProvider: { [weak self] in
                await MainActor.run {
                    self?.proxyHub?.config
                }
            },
            probe: { [weak self] config, timeoutMs in
                if let proxyHub = await MainActor.run(body: { self?.proxyHub }) {
                    return await proxyHub.probeForGate(config: config, timeoutMs: timeoutMs)
                }
                return await ProxyHealthProbe.probe(config: config, timeoutMs: timeoutMs)
            },
            timeoutMs: 1500
        )
    }

    private nonisolated static func pricingPolicy(from route: HTTPProxyRoute) -> PricingNetworkPolicy {
        switch route {
        case .direct:
            return .direct
        case .systemProxy:
            return .systemProxy
        case .appProxy(let config, let transport):
            return .useProxy(config, transport: transport)
        }
    }

    // MARK: - Visibility, Window Activity, Auto-Refresh & Full Disk Access Auto-Recheck Loop

    public func setVisible(_ visible: Bool) {
        let next: UsageVisibilityState = visible ? .visible : .hidden
        guard viewVisibilityState != next else { return }
        viewVisibilityState = next
        syncPermissionRecheckMonitoring()
        syncAutoRefreshLoop()
        if visible,
           enableIO,
           activationState == .active,
           telemetryMachine.errorKind == .permissionDenied,
           !telemetryMachine.isScanning {
            requestScan(origin: .automatic)
        }
    }

    public func setWindowActive(_ active: Bool) {
        let next: UsageWindowActivityState = active ? .active : .inactive
        guard windowActivityState != next else { return }
        windowActivityState = next
        syncAutoRefreshLoop()
    }

    public func selectRefreshInterval(_ interval: UsageRefreshInterval) {
        guard refreshInterval != interval else { return }
        refreshInterval = interval
    }

    public func handleExternalRefreshIntervalChanged(_ interval: UsageRefreshInterval) {
        guard refreshInterval != interval else { return }
        refreshInterval = interval
    }

    public func resetTimeRangeFilter() {
        selectPresetRange(.all)
    }

    /// Selects a CC Switch date range preset (`Today`, `24H`, `7D`, `14D`, `30D`, `All`) with O(1) cache lookup.
    public func selectRangePreset(_ preset: UsageRangePreset) {
        selectPresetRange(preset)
    }

    /// Unified preset selector wired directly to `UsageNavigationMachine` and `UsageTimeWindowSelection`.
    public func selectPresetRange(_ preset: UsageRangePreset) {
        selectTimeWindow(.preset(preset))
    }

    /// Selects an inclusive local civil custom date range (`yyyy-MM-dd`) wired to `UsageNavigationMachine`.
    public func selectCustomDateRange(_ range: UsageCustomDateRange) {
        selectTimeWindow(.custom(range))
    }

    public func selectTimeWindow(_ selection: UsageTimeWindowSelection) {
        if customDateDraftMachine.isOpen {
            customDateDraftMachine.transition(.cancel)
        }
        guard navigationMachine.timeWindowSelection != selection else { return }
        cancelSearchDebounceAndReset()
        navigationMachine.transition(.selectTimeWindow(selection))
        applySelectedTimeWindowChange()
    }

    // MARK: - Custom Date Draft FSM Actions

    private var currentMaxDayKey: String {
        Self.localDayKey(for: effectiveReferenceDate)
    }

    public func openCustomDateDraft() {
        let maxDay = currentMaxDayKey
        let defaultEnd = maxDay
        let defaultStart: String = switch navigationMachine.timeWindowSelection {
        case .custom(let range):
            range.startDay
        case .preset(let preset):
            if let cutoff = preset.cutoffDate(relativeTo: effectiveReferenceDate, calendar: .current) {
                Self.localDayKey(for: cutoff)
            } else {
                snapshot.dailyBuckets.first?.dayKey ?? maxDay
            }
        }
        _ = customDateDraftMachine.transition(
            .openFromSelection(
                navigationMachine.timeWindowSelection,
                defaultStartDay: defaultStart,
                defaultEndDay: defaultEnd,
                maxDay: maxDay
            )
        )
    }

    public func updateCustomDateStart(_ day: String) {
        _ = customDateDraftMachine.transition(.updateStartDay(day, maxDay: currentMaxDayKey))
    }

    public func updateCustomDateEnd(_ day: String) {
        _ = customDateDraftMachine.transition(.updateEndDay(day, maxDay: currentMaxDayKey))
    }

    @discardableResult
    public func applyQuickCustomDateRange(startDay: String, endDay: String) -> Bool {
        let effects = customDateDraftMachine.transition(
            .applyQuickRange(startDay: startDay, endDay: endDay, maxDay: currentMaxDayKey)
        )
        for effect in effects {
            if case .commitRange(let range) = effect {
                selectCustomDateRange(range)
                return true
            }
        }
        return false
    }

    @discardableResult
    public func commitCustomDateDraft() -> Bool {
        let effects = customDateDraftMachine.transition(.commit(maxDay: currentMaxDayKey))
        for effect in effects {
            if case .commitRange(let range) = effect {
                selectCustomDateRange(range)
                return true
            }
        }
        return false
    }

    public func cancelCustomDateDraft() {
        _ = customDateDraftMachine.transition(.cancel)
    }

    // MARK: - Explore Lens, Bucket Focus, Heatmap Drill (C3), Diagnostics & Attribution Scope Filters

    public func selectExploreLens(_ lens: UsageExploreLens) {
        guard navigationMachine.exploreLens != lens else { return }
        navigationMachine.transition(.selectExploreLens(lens))
    }

    public func selectHeatmapMetric(_ metric: UsageHeatmapMetric) {
        guard navigationMachine.heatmapMetric != metric else { return }
        navigationMachine.transition(.selectHeatmapMetric(metric))
        historicalRhythmSnapshotCache = nil
        bumpRowDataRevision()
    }

    public func toggleFocusedBucket(_ bucketID: String) {
        navigationMachine.transition(.toggleFocusedBucket(bucketID))
        refreshFilteredRequests(resetScroll: true)
        bumpRowDataRevision()
    }

    public func clearFocusedBucket() {
        guard navigationMachine.focusedBucketID != nil else { return }
        navigationMachine.transition(.clearFocusedBucket)
        refreshFilteredRequests(resetScroll: true)
        bumpRowDataRevision()
    }

    /// C3 Scheme A: Drills from any historical Activity Rhythm cell (12-week calendar or 7×12 matrix)
    /// into the Requests tab, atomically switching the active time window to the target single day
    /// (or `.all` for weekday×hour cells outside narrow windows) when the cell lies outside the current window.
    public func drillIntoHeatmapCell(_ filter: UsageHeatmapDrillFilter) {
        let switchedWindow = resolveHeatmapDrillTargetWindow(for: filter)
        if switchedWindow != nil {
            if customDateDraftMachine.isOpen {
                customDateDraftMachine.transition(.cancel)
            }
            cancelSearchDebounceAndReset()
        }
        navigationMachine.transition(.drillIntoHeatmapCell(filter, timeWindow: switchedWindow))
        if switchedWindow != nil {
            applySelectedTimeWindowChange()
        } else {
            refreshFilteredRequests(resetScroll: true)
            bumpRowDataRevision()
        }
    }

    public func clearHeatmapDrillFilter() {
        guard navigationMachine.heatmapDrillState.isActive else { return }
        navigationMachine.transition(.clearHeatmapDrillFilter)
        refreshFilteredRequests(resetScroll: true)
        bumpRowDataRevision()
    }

    public func returnFromHeatmapDrill() {
        guard navigationMachine.heatmapDrillState.isActive else { return }
        navigationMachine.transition(.returnFromHeatmapDrill)
        refreshFilteredRequests(resetScroll: true)
        bumpRowDataRevision()
    }

    private func resolveHeatmapDrillTargetWindow(for filter: UsageHeatmapDrillFilter) -> UsageTimeWindowSelection? {
        let currentSelection = navigationMachine.timeWindowSelection
        if case .preset(.all) = currentSelection {
            return nil
        }
        let hasMatchesInActiveWindow = !UsageAggregator.filterAndSortRequests(
            snapshot.requests,
            assumePreSortedByTimeDescending: true,
            heatmapDrillFilter: filter,
            calendar: .current
        ).isEmpty
        if hasMatchesInActiveWindow {
            return nil
        }
        switch filter {
        case .calendarDay(let dayKey):
            guard let targetRange = UsageCustomDateRange.singleDay(dayKey) else { return nil }
            let targetSelection = UsageTimeWindowSelection.custom(targetRange)
            return (currentSelection == targetSelection) ? nil : targetSelection

        case .weekdayHourPair:
            return .preset(.all)
        }
    }

    public func selectRequestDiagnosticFilter(_ filter: UsageRequestDiagnosticFilter) {
        guard navigationMachine.requestDiagnosticFilter != filter else { return }
        navigationMachine.transition(.selectRequestDiagnosticFilter(filter))
        refreshFilteredRequests(resetScroll: true)
    }

    public func drillIntoDiagnosticRequests(_ filter: UsageRequestDiagnosticFilter) {
        let changed = (navigationMachine.requestDiagnosticFilter != filter)
        navigationMachine.transition(.drillIntoDiagnosticRequests(filter))
        if changed {
            refreshFilteredRequests(resetScroll: true)
        } else if case .deferred(let resetScroll) = requestQueryState {
            refreshFilteredRequests(resetScroll: resetScroll, clearStaleOnAsyncStart: true)
        } else {
            requestScrollToTopToken &+= 1
        }
    }

    public func selectRequestAttributionFilter(_ filter: UsageRequestAttributionFilter?) {
        guard navigationMachine.requestAttributionFilter != filter else { return }
        navigationMachine.transition(.selectRequestAttributionFilter(filter))
        refreshFilteredRequests(resetScroll: true)
    }

    public func drillIntoAttributionRequests(_ filter: UsageRequestAttributionFilter) {
        let changed = (navigationMachine.requestAttributionFilter != filter)
        navigationMachine.transition(.drillIntoAttributionRequests(filter))
        if changed {
            refreshFilteredRequests(resetScroll: true)
        } else if case .deferred(let resetScroll) = requestQueryState {
            refreshFilteredRequests(resetScroll: resetScroll, clearStaleOnAsyncStart: true)
        } else {
            requestScrollToTopToken &+= 1
        }
    }

    /// Unified read-only list of active scope filter chips for Track 2A/2B/2C bar rendering.
    public func activeScopeChips(l10n: L10n) -> [UsageScopeFilterChipSnapshot] {
        var chips: [UsageScopeFilterChipSnapshot] = []

        if let bucketID = navigationMachine.focusedBucketID {
            let label: String
            if bucketID.count >= 13, let tIdx = bucketID.firstIndex(of: "T") {
                let hourPart = bucketID[bucketID.index(after: tIdx)...]
                let hourInt = Int(hourPart) ?? 0
                let nextHour = (hourInt + 1) % 24
                let span = "\(Self.twoDigitString(hourInt)):00–\(Self.twoDigitString(nextHour)):00"
                if let custom = navigationMachine.customDateRange, custom.dayCount > 1 {
                    label = "\(bucketID[..<tIdx]) \(span)"
                } else {
                    label = span
                }
            } else {
                label = bucketID
            }
            chips.append(
                UsageScopeFilterChipSnapshot(
                    id: "bucket:\(bucketID)",
                    kind: .focusedBucket(id: bucketID),
                    label: l10n.usageScopeChipFormatted(
                        prefix: l10n.usageScopeChipPrefixFocus,
                        value: label
                    )
                )
            )
        }

        if let drill = navigationMachine.heatmapDrillFilter {
            let drillValue = l10n.usageHeatmapDrillChipLabel(drill)
            chips.append(
                UsageScopeFilterChipSnapshot(
                    id: "heatmap:\(drillValue)",
                    kind: .heatmapDrill(drill),
                    label: l10n.usageScopeChipFormatted(
                        prefix: l10n.usageScopeChipPrefixRhythm,
                        value: drillValue
                    )
                )
            )
        }

        if let wsName = selectedWorkspaceFilterDisplayName(l10n: l10n),
           let wsID = navigationMachine.workspaceFilter.workspaceID {
            chips.append(
                UsageScopeFilterChipSnapshot(
                    id: "workspace:\(wsID)",
                    kind: .workspace(id: wsID),
                    label: l10n.usageScopeChipFormatted(
                        prefix: l10n.usageScopeChipPrefixProject,
                        value: wsName
                    )
                )
            )
        }

        if let attribution = navigationMachine.requestAttributionFilter {
            let prefix: String
            let value: String
            switch attribution {
            case .modelFamily(let famID):
                prefix = l10n.usageScopeChipPrefixModel
                value = availableRequestModels.first(where: { $0.canonicalFamilyID == famID })?.displayName
                    ?? snapshot.models.first(where: { $0.canonicalFamilyID == famID })?.displayName
                    ?? famID
            case .effortTier(let tier):
                prefix = l10n.usageScopeChipPrefixEffort
                value = l10n.usageEffortTierLabel(tier)
            case .clientSurface(let surface):
                prefix = l10n.usageScopeChipPrefixClient
                value = l10n.usageClientSurfaceLabel(surface)
            }
            chips.append(
                UsageScopeFilterChipSnapshot(
                    id: "attribution:\(value)",
                    kind: .attribution(attribution),
                    label: l10n.usageScopeChipFormatted(prefix: prefix, value: value)
                )
            )
        }

        if navigationMachine.requestDiagnosticFilter != .all {
            let diag = navigationMachine.requestDiagnosticFilter
            chips.append(
                UsageScopeFilterChipSnapshot(
                    id: "diagnostic:\(diag.rawValue)",
                    kind: .diagnostic(diag),
                    label: l10n.usageScopeChipFormatted(
                        prefix: l10n.usageScopeChipPrefixDiagnostic,
                        value: l10n.usageRequestDiagnosticFilterLabel(diag)
                    )
                )
            )
        }

        return chips
    }

    public func removeScopeChip(_ kind: UsageScopeFilterChipKind) {
        switch kind {
        case .focusedBucket:
            clearFocusedBucket()
        case .heatmapDrill:
            clearHeatmapDrillFilter()
        case .workspace:
            clearWorkspaceFilter()
        case .attribution:
            selectRequestAttributionFilter(nil)
        case .diagnostic:
            selectRequestDiagnosticFilter(.all)
        }
    }

    public func resetAllFilters() {
        let hadScope = navigationMachine.hasActiveScopeFilters
        let hadBucket = navigationMachine.focusedBucketID != nil
        navigationMachine.transition(.resetAllFilters)
        selectedRequestModelFilter = nil
        requestTimingFilter = .all
        cancelSearchDebounceAndReset()
        if hadBucket {
            bumpRowDataRevision()
        }
        if hadScope || hasActiveRequestFilters {
            refreshFilteredRequests(resetScroll: true)
        }
    }

    /// Handles `Esc` hierarchically: closes open custom date draft first, otherwise pops detail or
    /// strips one active scope filter layer at a time via `UsageNavigationMachine`. Returns `true` if consumed.
    @discardableResult
    public func handleEscape() -> Bool {
        if customDateDraftMachine.isOpen {
            cancelCustomDateDraft()
            return true
        }
        let previous = navigationMachine
        navigationMachine.transition(.handleEscape)
        guard navigationMachine != previous else { return false }
        if previous.focusedBucketID != navigationMachine.focusedBucketID {
            bumpRowDataRevision()
        }
        if previous.hasActiveScopeFilters != navigationMachine.hasActiveScopeFilters
            || previous.heatmapDrillFilter != navigationMachine.heatmapDrillFilter
            || previous.focusedBucketID != navigationMachine.focusedBucketID
            || previous.requestAttributionFilter != navigationMachine.requestAttributionFilter
            || previous.requestDiagnosticFilter != navigationMachine.requestDiagnosticFilter {
            refreshFilteredRequests(resetScroll: true)
        }
        return true
    }

    /// Handles `1` / `2` / `3` root tab shortcuts (strictly ignored when in a pushed detail view).
    @discardableResult
    public func handleTabShortcut(_ keyNumber: Int) -> Bool {
        let previous = navigationMachine
        navigationMachine.transition(.handleTabShortcut(keyNumber))
        guard navigationMachine != previous else { return false }
        if navigationMachine.activeTab == .requests, case .deferred(let resetScroll) = requestQueryState {
            refreshFilteredRequests(resetScroll: resetScroll, clearStaleOnAsyncStart: true)
        }
        return true
    }

    // MARK: - 150ms Linearized Debounced Search

    public func updateRequestSearchQuery(_ rawQuery: String) {
        let effects = searchMachine.transition(.queryChanged(rawQuery))
        applySearchEffects(effects)
    }

    public func submitRequestSearchImmediately(_ rawQuery: String) {
        let effects = searchMachine.transition(.submitImmediate(rawQuery))
        applySearchEffects(effects)
    }

    public func clearRequestSearch() {
        let effects = searchMachine.transition(.clear)
        applySearchEffects(effects)
    }

    private func cancelSearchDebounceAndReset() {
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        setManagedTask(nil, for: .searchDebounce)
        _ = searchMachine.transition(.reset)
    }

    private func applySearchEffects(_ effects: [UsageDebouncedSearchMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .none:
                break
            case .cancelDebounce:
                searchDebounceTask?.cancel()
                searchDebounceTask = nil
                setManagedTask(nil, for: .searchDebounce)
            case .scheduleDebounce(_, let generation, let delayMs):
                searchDebounceTask?.cancel()
                let task = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(for: .milliseconds(delayMs))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, let self else { return }
                    self.searchDebounceTask = nil
                    self.setManagedTask(nil, for: .searchDebounce)
                    let fireEffects = self.searchMachine.transition(.debounceFired(generation: generation))
                    self.applySearchEffects(fireEffects)
                }
                searchDebounceTask = task
                setManagedTask(task, for: .searchDebounce)
            case .cancelApply:
                cancelPendingRequestFilter()
            case .beginApply(_, let generation):
                refreshFilteredRequests(resetScroll: true, searchGeneration: generation)
            case .clearAppliedQuery:
                refreshFilteredRequests(resetScroll: true)
            }
        }
    }

    public func selectOverviewMetric(_ metric: UsageOverviewMetric) {
        guard activeOverviewMetric != metric else { return }
        activeOverviewMetric = metric
    }

    public func toggleTokenBreakdown() {
        tokenBreakdownState = (tokenBreakdownState == .expanded) ? .collapsed : .expanded
    }

    public func selectTrendChartStyle(_ style: UsageTrendChartStyle) {
        guard trendChartStyle != style else { return }
        trendChartStyle = style
    }

    public func toggleRequestColumn(_ column: UsageRequestColumnID) {
        guard column.isToggleable else { return }
        if visibleRequestColumns.contains(column) {
            visibleRequestColumns.remove(column)
        } else {
            visibleRequestColumns.insert(column)
        }
    }

    public func resetRequestColumns() {
        visibleRequestColumns = UsageRequestColumnID.defaultVisibleSet
    }

    /// Relative sync status label matching CC Switch (`刚刚同步`, `3 分钟前同步`, etc.).
    public func syncStatusText(l10n: L10n) -> String {
        guard let synced = lastSyncedAt else {
            return l10n.rescan
        }
        let delta = max(0, effectiveReferenceDate.timeIntervalSince(synced))
        let minutes = Int(delta / 60)
        if minutes < 1 {
            return l10n.usageSyncedJustNow
        }
        if minutes < 60 {
            return l10n.usageSyncedMinutesAgo(minutes)
        }
        let hours = minutes / 60
        if hours < 24 {
            return l10n.usageSyncedHoursAgo(hours)
        }
        return l10n.usageSyncedDaysAgo(hours / 24)
    }

    // MARK: - Per-Request Inspection, Filtering, Sorting & Drill-Down

    public var inspectedRequest: UsageRequestRecord? {
        guard let key = inspectedRequestKey else { return nil }
        return lookupRequestInActiveWindow(for: key)
    }

    public var hasActiveRequestFilters: Bool {
        selectedRequestModelFilter != nil
            || requestTimingFilter != .all
            || navigationMachine.hasActiveScopeFilters
            || !searchMachine.activeQuery.isEmpty
    }

    public func selectActiveTab(_ tab: UsageViewTab) {
        guard activeTab != tab else { return }
        activeTab = tab
    }

    public func selectRequestSortKey(_ key: UsageRequestSortKey) {
        guard requestSortKey != key else { return }
        requestSortKey = key
    }

    public func selectRequestModelFilter(_ canonicalFamilyID: String?) {
        guard selectedRequestModelFilter != canonicalFamilyID else { return }
        selectedRequestModelFilter = canonicalFamilyID
    }

    public func toggleTimedOnlyFilter() {
        requestTimingFilter = (requestTimingFilter == .all) ? .timedOnly : .all
    }

    public func resetRequestFilters() {
        let hadScope = navigationMachine.hasActiveScopeFilters
        let hadBucket = navigationMachine.focusedBucketID != nil
        navigationMachine.transition(.resetAllFilters)
        var changed = hadScope
        if selectedRequestModelFilter != nil {
            selectedRequestModelFilter = nil
            changed = true
        }
        if requestTimingFilter != .all {
            requestTimingFilter = .all
            changed = true
        }
        if !searchMachine.isIdle {
            cancelSearchDebounceAndReset()
            changed = true
        }
        if hadBucket {
            bumpRowDataRevision()
        }
        if changed {
            refreshFilteredRequests(resetScroll: true)
        } else {
            refreshFilteredRequests(resetScroll: true)
        }
    }

    /// Jumps from the aggregated Models table directly into Per-Request telemetry filtered to the chosen model.
    public func inspectRequests(forModelFamilyID canonicalFamilyID: String) {
        let filterChanged = (selectedRequestModelFilter != canonicalFamilyID)
        let needsTabSwitch = (activeTab != .requests)

        if filterChanged {
            selectedRequestModelFilter = canonicalFamilyID
            if needsTabSwitch {
                activeTab = .requests
            }
        } else if needsTabSwitch {
            if case .deferred = requestQueryState {
                requestQueryState = .deferred(resetScroll: true)
                activeTab = .requests
            } else {
                activeTab = .requests
                requestScrollToTopToken &+= 1
            }
        } else {
            requestScrollToTopToken &+= 1
        }
    }

    public func selectRequestRow(_ key: TurnKey?) {
        selectedRequestKey = key
    }

    public func inspectRequest(_ key: TurnKey) {
        selectedRequestKey = key
        navigationMachine.transition(.pushRequestDetail(turnKey: key))
    }

    public func pushRequestDetail(_ key: TurnKey) {
        inspectRequest(key)
    }

    public func dismissRequestDetail() {
        if case .requestDetail = navigationMachine.detailRoute {
            navigationMachine.transition(.popDetail)
        }
    }

    // MARK: - Sessions, Workspaces & Scatter Plot In-Page Inspection (Zero Modal Popups + Cached Snapshots)

    public var inspectedSession: UsageSessionTreeSummary? {
        guard let sessionID = navigationMachine.detailRoute.sessionID else { return nil }
        return snapshot.sessionTrees.first { $0.rootConversationID == sessionID }
    }

    public func inspectSession(_ rootConversationID: String) {
        navigationMachine.transition(.pushSessionDetail(rootConversationID: rootConversationID))
    }

    public func pushSessionDetail(_ rootConversationID: String) {
        inspectSession(rootConversationID)
    }

    public func dismissSessionDetail() {
        if case .sessionDetail = navigationMachine.detailRoute {
            navigationMachine.transition(.popDetail)
        }
    }

    public func popDetail() {
        navigationMachine.transition(.popDetail)
    }

    public func dismissInspection() {
        navigationMachine.transition(.popDetail)
    }

    public func selectDetailActorFilter(_ actorID: String?) {
        navigationMachine.transition(.selectDetailActorFilter(actorID))
    }

    public func selectDetailTopStepSort(_ sort: UsageSessionTopStepSort) {
        navigationMachine.transition(.selectDetailTopStepSort(sort))
    }

    public func toggleDetailExpandedStep(_ stepID: String) {
        navigationMachine.transition(.toggleDetailExpandedStep(stepID))
    }

    public func toggleSessionExpanded(_ rootConversationID: String) {
        navigationMachine.transition(.toggleSessionExpanded(rootConversationID: rootConversationID))
    }

    public func copySessionID(_ sessionID: String, l10n: L10n) {
        copyToPasteboard(sessionID)
        triggerCopyConfirmation(.copySessionID)
        _ = HimalayaToastCenter.shared.show(l10n.usageSessionSheetIDCopied, tone: .success)
    }

    public func copySessionSummary(_ session: UsageSessionTreeSummary, l10n: L10n) {
        let cost = heroMetrics.hasPricedData ? Self.formatCostUSD(session.totalCostUSD) : "—"
        let rootCost = heroMetrics.hasPricedData ? Self.formatCostUSD(session.rootCostUSD) : "—"
        let subCost = heroMetrics.hasPricedData ? Self.formatCostUSD(session.subagentCostUSD) : "—"
        let amp = (heroMetrics.hasConversationMetadata && session.subagentCount > 0)
            ? Self.formatAmplification(session.subagentAmplificationRatio)
            : "—"
        let hit = Self.formatCCSwitchHitRate(session.cacheHitRate)
        let lines: [String] = [
            "Session: \(session.title) (\(session.rootConversationID))",
            "Project: \(session.workspacePath ?? l10n.usageWorkspaceUnassigned) | Model: \(session.primaryModelName) | Client: \(l10n.usageClientSurfaceLabel(session.clientSurface))",
            "Cost: \(cost) (Main \(rootCost) / Subagents \(subCost), Amp \(amp))",
            "Requests: \(session.requestCount) | Tokens: \(Self.formatCCSwitchTokens(session.totalTokens)) | Max Prompt: \(Self.formatCompactTokens(session.maxPromptTokens)) | Cache Hit: \(hit)"
        ]
        copyToPasteboard(lines.joined(separator: "\n"))
        triggerCopyConfirmation(.copySessionSummary)
        _ = HimalayaToastCenter.shared.show(l10n.usageSessionSheetSummaryCopied, tone: .success)
    }

    public func copySessionStepSummary(_ step: UsageSessionStepPoint, l10n: L10n) {
        let role = step.isSubagent
            ? (step.agentName ?? l10n.usageSessionSheetSubagentCost)
            : l10n.usageSessionSheetMainAgentLabel
        let cost = heroMetrics.hasPricedData ? Self.formatCostUSD(step.costUSD) : "—"
        let hit = Self.formatWholePercent(step.cacheHitRate)
        let tier = step.usedAboveThreshold ? " [>200K]" : ""
        let text = "#\(step.stepIndex) [\(role)] Prompt \(Self.formatCompactTokens(step.totalPromptTokens)) · Out \(Self.formatCompactTokens(step.outputTokens)) · \(cost) · Cache \(hit) · \(step.modelDisplayName)\(tier)"
        copyToPasteboard(text)
        triggerCopyConfirmation(.copyStepSummary)
        _ = HimalayaToastCenter.shared.show(l10n.usageSessionSheetStepCopied, tone: .success)
    }

    public func selectAttributionLens(_ lens: UsageAttributionLens) {
        guard navigationMachine.attributionLens != lens else { return }
        navigationMachine.transition(.selectAttributionLens(lens))
    }

    public func selectActivityViewMode(_ mode: UsageActivityViewMode) {
        guard navigationMachine.activityViewMode != mode else { return }
        navigationMachine.transition(.selectActivityViewMode(mode))
    }

    public func copyActivityCellSummary(_ summary: String, l10n: L10n) {
        copyToPasteboard(summary)
        triggerCopyConfirmation(.copyActivityCell)
        _ = HimalayaToastCenter.shared.show(l10n.usageActivityCellCopied, tone: .success)
    }

    /// Unified 900ms Hitstop checkmark confirmation trigger for copy/action targets.
    public func triggerCopyConfirmation(_ target: UsageHitstopTarget) {
        applyHitstopEffects(hitstopMachine.transition(.trigger(target)))
    }

    // MARK: - Structured CSV / JSON Export (Off-MainActor + AtomicFileStore + UsageExportMachine)

    /// Opens an `NSSavePanel` and exports the active Usage snapshot off-main-actor via `UsageExporter` + `AtomicFileStore`.
    public func promptAndExportUsageData(
        scope: UsageExportScope,
        format: UsageExportFormat,
        l10n: L10n
    ) {
        guard !exportMachine.isRunning else { return }

        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = Self.suggestedExportFilename(
            scope: scope,
            format: format,
            selection: navigationMachine.timeWindowSelection,
            referenceDate: effectiveReferenceDate
        )
        panel.allowedContentTypes = format == .csv ? [.commaSeparatedText] : [.json]

        guard panel.runModal() == .OK, let destinationURL = panel.url else {
            return
        }
        exportUsageData(scope: scope, format: format, to: destinationURL, l10n: l10n)
    }

    /// Runs `UsageExporter.export(...)` off-`@MainActor` and writes atomically via `AtomicFileStore`.
    /// Guarded by `UsageExportMachine` single-flight + monotonic generation immunity.
    /// Returns `true` when accepted and launched, or `false` when rejected by single-flight guard.
    @discardableResult
    public func exportUsageData(
        scope: UsageExportScope,
        format: UsageExportFormat,
        to destinationURL: URL,
        l10n: L10n,
        toastCenter: HimalayaToastCenter = .shared
    ) -> Bool {
        let effects = exportMachine.transition(.start(scope: scope, format: format))
        var activeGen: UInt64?
        for effect in effects {
            if case .beginExport(let gen, _, _) = effect {
                activeGen = gen
            }
        }
        guard let generation = activeGen else { return false }

        let activeSnapshot = snapshot
        let exportTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let doc = try UsageExporter.export(
                    snapshot: activeSnapshot,
                    scope: scope,
                    format: format
                )
                guard !Task.isCancelled else {
                    await MainActor.run { [weak self] in
                        _ = self?.exportMachine.transition(.cancel(generation: generation))
                        self?.setManagedTask(nil, for: .export)
                    }
                    return
                }
                try AtomicFileStore.writeAtomically(doc.data, to: destinationURL, permissions: 0o644)
                let filename = destinationURL.lastPathComponent
                let rowCount = doc.rowCount
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    guard self.exportMachine.phase.activeGeneration == generation else { return }
                    _ = self.exportMachine.transition(.finish(generation: generation))
                    self.setManagedTask(nil, for: .export)
                    _ = toastCenter.show(
                        l10n.usageExportSuccessToast(filename: filename, rows: rowCount),
                        tone: .success
                    )
                }
            } catch {
                let detail = error.localizedDescription
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    guard self.exportMachine.phase.activeGeneration == generation else { return }
                    _ = self.exportMachine.transition(.fail(generation: generation))
                    self.setManagedTask(nil, for: .export)
                    _ = toastCenter.show(
                        l10n.usageExportFailureToast(detail),
                        tone: .error
                    )
                }
            }
        }
        setManagedTask(exportTask, for: .export)
        return true
    }

    public func cancelActiveExport() {
        guard let gen = exportMachine.phase.activeGeneration else { return }
        _ = exportMachine.transition(.cancel(generation: gen))
        setManagedTask(nil, for: .export)
    }

    public nonisolated static func suggestedExportFilename(
        scope: UsageExportScope,
        format: UsageExportFormat,
        timeRange: UsageTimeRange,
        referenceDate: Date
    ) -> String {
        let rangeSlug: String = switch timeRange {
        case .day24h: "24h"
        case .days7: "7d"
        case .days30: "30d"
        case .all: "all"
        }
        let dateStamp = formatCompactUTCDateStamp(referenceDate)
        return "himalaya-usage-\(scope.rawValue)-\(rangeSlug)-\(dateStamp).\(format.fileExtension)"
    }

    public nonisolated static func suggestedExportFilename(
        scope: UsageExportScope,
        format: UsageExportFormat,
        selection: UsageTimeWindowSelection,
        referenceDate: Date
    ) -> String {
        let rangeSlug: String = switch selection {
        case .preset(.today): "today"
        case .preset(.last24h): "24h"
        case .preset(.days7): "7d"
        case .preset(.days14): "14d"
        case .preset(.days30): "30d"
        case .preset(.all): "all"
        case .custom(let range): "\(range.startDay)_\(range.endDay)"
        }
        let dateStamp = formatCompactUTCDateStamp(referenceDate)
        return "himalaya-usage-\(scope.rawValue)-\(rangeSlug)-\(dateStamp).\(format.fileExtension)"
    }

    private nonisolated static func formatCompactUTCDateStamp(_ date: Date) -> String {
        let floored = floor(date.timeIntervalSince1970)
        guard floored.isFinite, floored >= minSafePosixEpochSeconds, floored <= maxSafePosixEpochSeconds else {
            return "export"
        }
        var t = time_t(floored)
        var utc = tm()
        gmtime_r(&t, &utc)
        let y = Int(utc.tm_year) + 1900
        let m = Int(utc.tm_mon) + 1
        let d = Int(utc.tm_mday)
        let mStr = m < 10 ? "0\(m)" : "\(m)"
        let dStr = d < 10 ? "0\(d)" : "\(d)"
        return "\(y)\(mStr)\(dStr)"
    }

    /// Memoized immutable Effort Tier row snapshots cached by `(rowDataRevision, l10n.lang)`.
    public func effortRowSnapshots(l10n: L10n) -> [UsageEffortRowSnapshot] {
        if let cached = effortRowSnapshotCache,
           cached.revision == rowDataRevision,
           cached.language == l10n.lang {
            return cached.rows
        }
        let hasPriced = heroMetrics.hasPricedData
        let rows: [UsageEffortRowSnapshot] = snapshot.effortTiers.enumerated().map { index, item in
            let rowPriced = hasPriced && item.hasPricedTurns
            let costText = rowPriced ? Self.formatCostUSD(item.estimatedCostUSD) : "—"
            let sharePctText = rowPriced ? Self.formatWholePercent(item.costShare) : Self.formatWholePercent(item.tokenShare)
            let effectiveShare = rowPriced ? item.costShare : item.tokenShare
            let thinkingText = Self.formatWholePercent(item.thinkingShareOfOutput)
            let savingsText = Self.formatSignedCostUSD(
                item.cacheNetSavingsUSD,
                hasPricedData: rowPriced,
                includeNegativeSign: true
            )
            let tone: UsageSignedValueTone = {
                guard rowPriced else { return .unavailable }
                if item.cacheNetSavingsUSD > .zero { return .positive }
                if item.cacheNetSavingsUSD < .zero { return .negative }
                return .neutral
            }()
            let avgTokens = item.requestCount > 0 ? item.totalTokens / Int64(item.requestCount) : 0
            let reqText = Self.formatExactInteger(Int64(item.requestCount))
            let helpText = l10n.usageEffortRowHelp(
                requests: reqText,
                avgTokens: Self.formatCompactTokens(avgTokens),
                thinkingPct: thinkingText
            )
            return UsageEffortRowSnapshot(
                tier: item.tier,
                displayTitle: l10n.usageEffortTierLabel(item.tier),
                requestCountText: reqText,
                costText: costText,
                sharePctText: sharePctText,
                clampedShare: min(max(effectiveShare, 0.0), 1.0),
                thinkingShareText: thinkingText,
                thinkingReportedRequestCount: item.thinkingReportedRequestCount,
                savingsText: savingsText,
                savingsTone: tone,
                helpText: helpText,
                showTopDivider: index > 0
            )
        }
        effortRowSnapshotCache = (revision: rowDataRevision, language: l10n.lang, rows: rows)
        return rows
    }

    /// Memoized immutable Client Surface row snapshots cached by `(rowDataRevision, l10n.lang)`.
    public func clientSurfaceRowSnapshots(l10n: L10n) -> [UsageClientSurfaceRowSnapshot] {
        if let cached = clientSurfaceRowSnapshotCache,
           cached.revision == rowDataRevision,
           cached.language == l10n.lang {
            return cached.rows
        }
        let hasPriced = heroMetrics.hasPricedData
        let rows: [UsageClientSurfaceRowSnapshot] = snapshot.clientSurfaces.enumerated().map { index, item in
            let rowPriced = hasPriced && item.hasPricedTurns
            let costText = rowPriced ? Self.formatCostUSD(item.estimatedCostUSD) : "—"
            let costShareText = rowPriced ? Self.formatWholePercent(item.costShare) : "—"
            let tokenShareText = Self.formatWholePercent(item.tokenShare)
            let sharePctText = rowPriced ? costShareText : tokenShareText
            let effectiveShare = rowPriced ? item.costShare : item.tokenShare
            let savingsText = Self.formatSignedCostUSD(
                item.cacheNetSavingsUSD,
                hasPricedData: rowPriced,
                includeNegativeSign: true
            )
            let tone: UsageSignedValueTone = {
                guard rowPriced else { return .unavailable }
                if item.cacheNetSavingsUSD > .zero { return .positive }
                if item.cacheNetSavingsUSD < .zero { return .negative }
                return .neutral
            }()
            let reqText = Self.formatExactInteger(Int64(item.requestCount))
            let sessText = Self.formatExactInteger(Int64(item.sessionCount))
            let helpText = l10n.usageClientRowHelp(
                requests: reqText,
                tokenShare: tokenShareText,
                costShare: costShareText
            )
            return UsageClientSurfaceRowSnapshot(
                surface: item.surface,
                displayTitle: l10n.usageClientSurfaceLabel(item.surface),
                isUnknown: item.surface == .unknown,
                requestCountText: reqText,
                sessionCountText: sessText,
                subagentCount: item.subagentCount,
                costText: costText,
                sharePctText: sharePctText,
                clampedShare: min(max(effectiveShare, 0.0), 1.0),
                savingsText: savingsText,
                savingsTone: tone,
                helpText: helpText,
                showTopDivider: index > 0
            )
        }
        clientSurfaceRowSnapshotCache = (revision: rowDataRevision, language: l10n.lang, rows: rows)
        return rows
    }

    /// Pre-bucketed immutable Activity Rhythm snapshot (5-layer `Shape` coords + O(1) lookup grids)
    /// cached by `(rowDataRevision, l10n.lang)`.
    public func activityHeatmapSnapshot(l10n: L10n) -> UsageActivityHeatmapViewSnapshot {
        if let cached = activityHeatmapSnapshotCache,
           cached.revision == rowDataRevision,
           cached.language == l10n.lang {
            return cached.snapshot
        }

        let hasPriced = heroMetrics.hasPricedData
        let matrix = snapshot.activityMatrix
        let calendar = snapshot.calendarHeatmap

        var mOutside: [UsageHeatmapGridCoord] = []
        var mEmpty: [UsageHeatmapGridCoord] = []
        var mB1: [UsageHeatmapGridCoord] = []
        var mB2: [UsageHeatmapGridCoord] = []
        var mB3: [UsageHeatmapGridCoord] = []
        var mB4: [UsageHeatmapGridCoord] = []
        var mReadoutsByID: [String: UsageActivityCellReadout] = [:]
        mReadoutsByID.reserveCapacity(168)
        var mGrid = Array<UsageActivityCellReadout?>(repeating: nil, count: 168)

        let maxMatrixTokens = max(Int64(1), matrix.maxCellTokens)
        var peakMatrixTitle: String? = nil

        for cell in matrix.cells {
            let coord = UsageHeatmapGridCoord(col: cell.hour, row: cell.weekdayIndex)
            let isOutside: Bool
            let isActive: Bool
            switch cell.state {
            case .outsideWindow:
                mOutside.append(coord)
                isOutside = true
                isActive = false
            case .empty:
                mEmpty.append(coord)
                isOutside = false
                isActive = false
            case .active(let bucket):
                isOutside = false
                isActive = true
                switch bucket {
                case 1: mB1.append(coord)
                case 2: mB2.append(coord)
                case 3: mB3.append(coord)
                default: mB4.append(coord)
                }
            }

            let hStart = cell.hour < 10 ? "0\(cell.hour):00" : "\(cell.hour):00"
            let nextH = (cell.hour + 1) % 24
            let hEnd = nextH < 10 ? "0\(nextH):00" : "\(nextH):00"
            let weekdayName = l10n.usageActivityWeekdayFull(cell.weekdayIndex)
            let title = "\(weekdayName) \(hStart)–\(hEnd)"
            if cell.id == matrix.peakCellID {
                peakMatrixTitle = "\(weekdayName) \(hStart)"
            }

            let detail: String
            if isOutside {
                detail = l10n.usageActivityOutsideWindowNote
            } else if !isActive {
                detail = l10n.usageActivityNoRequestsInSlot
            } else {
                let tok = Self.formatCompactTokens(cell.totalTokens)
                let cost = hasPriced ? Self.formatCostUSD(cell.estimatedCostUSD) : "—"
                let reqs = "\(Self.formatExactInteger(Int64(cell.requestCount))) \(l10n.usageRequestsShort)"
                let peakShare = Double(cell.totalTokens) / Double(maxMatrixTokens)
                let peakPct = l10n.usageActivityShareOfPeak(Self.formatWholePercent(peakShare))
                detail = "\(tok) tok · \(cost) · \(reqs) · \(peakPct)"
            }

            let readout = UsageActivityCellReadout(
                id: cell.id,
                col: cell.hour,
                row: cell.weekdayIndex,
                primaryTitle: title,
                detailLine: detail,
                copySummary: "\(title) — \(detail)",
                isActive: isActive,
                isOutsideWindow: isOutside
            )
            mReadoutsByID[cell.id] = readout
            if cell.weekdayIndex >= 0, cell.weekdayIndex < 7, cell.hour >= 0, cell.hour < 24 {
                mGrid[cell.weekdayIndex * 24 + cell.hour] = readout
            }
        }

        let matrixSummary: String? = peakMatrixTitle.map { peak in
            l10n.usageActivityMatrixSummary(activeCells: matrix.activeCellCount, peakLabel: peak)
        }

        let calendarWeekCount = UsageActivityHeatmapViewSnapshot.calendarWeekCount
        let calendarGridSize = calendarWeekCount * UsageActivityHeatmapViewSnapshot.weekdayRowCount
        var cOutside: [UsageHeatmapGridCoord] = []
        var cEmpty: [UsageHeatmapGridCoord] = []
        var cB1: [UsageHeatmapGridCoord] = []
        var cB2: [UsageHeatmapGridCoord] = []
        var cB3: [UsageHeatmapGridCoord] = []
        var cB4: [UsageHeatmapGridCoord] = []
        var cReadoutsByID: [String: UsageActivityCellReadout] = [:]
        cReadoutsByID.reserveCapacity(calendarGridSize)
        var cGrid = Array<UsageActivityCellReadout?>(repeating: nil, count: calendarGridSize)

        let maxCalTokens = max(Int64(1), calendar.maxDayTokens)

        for cell in calendar.cells {
            let coord = UsageHeatmapGridCoord(col: cell.weekIndex, row: cell.weekdayIndex)
            let isOutside: Bool
            let isActive: Bool
            switch cell.state {
            case .outsideWindow:
                cOutside.append(coord)
                isOutside = true
                isActive = false
            case .empty:
                cEmpty.append(coord)
                isOutside = false
                isActive = false
            case .active(let bucket):
                isOutside = false
                isActive = true
                switch bucket {
                case 1: cB1.append(coord)
                case 2: cB2.append(coord)
                case 3: cB3.append(coord)
                default: cB4.append(coord)
                }
            }

            let weekdayName = l10n.usageActivityWeekdayFull(cell.weekdayIndex)
            let title = "\(cell.id) · \(weekdayName)"
            let detail: String
            if isOutside {
                detail = l10n.usageActivityOutsideWindowNote
            } else if !isActive {
                detail = l10n.usageActivityNoRequestsInSlot
            } else {
                let tok = Self.formatCompactTokens(cell.totalTokens)
                let cost = hasPriced ? Self.formatCostUSD(cell.estimatedCostUSD) : "—"
                let reqs = "\(Self.formatExactInteger(Int64(cell.requestCount))) \(l10n.usageRequestsShort)"
                let peakShare = Double(cell.totalTokens) / Double(maxCalTokens)
                let peakPct = l10n.usageActivityShareOfPeak(Self.formatWholePercent(peakShare))
                detail = "\(tok) tok · \(cost) · \(reqs) · \(peakPct)"
            }

            let readout = UsageActivityCellReadout(
                id: cell.id,
                col: cell.weekIndex,
                row: cell.weekdayIndex,
                primaryTitle: title,
                detailLine: detail,
                copySummary: "\(title) — \(detail)",
                isActive: isActive,
                isOutsideWindow: isOutside
            )
            cReadoutsByID[cell.id] = readout
            if cell.weekIndex >= 0, cell.weekIndex < calendarWeekCount, cell.weekdayIndex >= 0, cell.weekdayIndex < 7 {
                cGrid[cell.weekIndex * 7 + cell.weekdayIndex] = readout
            }
        }

        let startLabel = calendar.cells.first.map { String($0.id.dropFirst(5)) } ?? ""
        let midIndex = calendar.cells.count / 2
        let midLabel = calendar.cells.indices.contains(midIndex) ? String(calendar.cells[midIndex].id.dropFirst(5)) : ""
        let endLabel = (calendar.referenceDayID ?? calendar.cells.last?.id).map { String($0.dropFirst(5)) } ?? ""
        let calendarSummary = l10n.usageActivityCalendarSummary(
            activeDays: calendar.activeDayCount,
            streak: calendar.currentStreakDays,
            longest: calendar.longestStreakDays
        )

        let built = UsageActivityHeatmapViewSnapshot(
            matrixOutside: mOutside,
            matrixEmpty: mEmpty,
            matrixBucket1: mB1,
            matrixBucket2: mB2,
            matrixBucket3: mB3,
            matrixBucket4: mB4,
            matrixReadoutsByID: mReadoutsByID,
            matrixReadoutGrid: mGrid,
            matrixActiveCount: matrix.activeCellCount,
            matrixSummaryText: matrixSummary,
            calendarOutside: cOutside,
            calendarEmpty: cEmpty,
            calendarBucket1: cB1,
            calendarBucket2: cB2,
            calendarBucket3: cB3,
            calendarBucket4: cB4,
            calendarReadoutsByID: cReadoutsByID,
            calendarReadoutGrid: cGrid,
            calendarActiveDays: calendar.activeDayCount,
            calendarSummaryText: calendarSummary,
            calendarStartLabel: startLabel,
            calendarMidLabel: midLabel,
            calendarEndLabel: endLabel,
            burnRateState: snapshot.rolling5hBurnRate,
            hasPricedData: hasPriced,
            hasAnyTimestampedData: matrix.timestampedTurnCount > 0 || calendar.activeDayCount > 0
        )
        activityHeatmapSnapshotCache = (revision: rowDataRevision, language: l10n.lang, snapshot: built)
        return built
    }

    /// Pre-bucketed full-history Activity Rhythm snapshot (7×12 weekday×2h matrix + 12-week calendar)
    /// supporting `.cost` vs `.tokens` metric switching, amber unpriced cells, and O(1) drill lookup (C3/B4/C4).
    public func historicalRhythmSnapshot(
        metric: UsageHeatmapMetric? = nil,
        l10n: L10n
    ) -> UsageHistoricalRhythmViewSnapshot {
        let targetMetric = metric ?? navigationMachine.heatmapMetric
        if let cached = historicalRhythmSnapshotCache,
           cached.revision == rowDataRevision,
           cached.metric == targetMetric,
           cached.language == l10n.lang {
            return cached.snapshot
        }

        let rhythm = snapshot.historicalRhythm
        let hasPriced = heroMetrics.hasPricedData || rhythm.maxDayCostUSD12Weeks > .zero || rhythm.maxPairCostUSD > .zero

        var mEmpty: [UsageHeatmapGridCoord] = []
        var mOutsideEmpty: [UsageHeatmapGridCoord] = []
        var mB1: [UsageHeatmapGridCoord] = []
        var mB2: [UsageHeatmapGridCoord] = []
        var mB3: [UsageHeatmapGridCoord] = []
        var mB4: [UsageHeatmapGridCoord] = []
        var mAmber: [UsageHeatmapGridCoord] = []
        var mReadoutsByID: [String: UsageHistoricalRhythmCellReadout] = [:]
        mReadoutsByID.reserveCapacity(UsageHistoricalRhythmSnapshot.pairMatrixCellCount)
        var mGrid = Array<UsageHistoricalRhythmCellReadout?>(
            repeating: nil,
            count: UsageHistoricalRhythmSnapshot.pairMatrixCellCount
        )

        let maxPairTokens = max(Int64(1), rhythm.maxPairTokens)
        let maxPairCost = Self.decimalToDouble(rhythm.maxPairCostUSD)
        var peakMatrixTitle: String? = nil

        for cell in rhythm.weekdayHourPairs {
            let col = cell.hourPairStart / 2
            let coord = UsageHeatmapGridCoord(col: col, row: cell.weekdayIndex)
            let isActive = cell.requestCount > 0
            let isUnpricedOnly = targetMetric == .cost && cell.isUnpricedOnly

            if !isActive {
                if cell.inSelectedWindow {
                    mEmpty.append(coord)
                } else {
                    mOutsideEmpty.append(coord)
                }
            } else if isUnpricedOnly {
                mAmber.append(coord)
            } else {
                switch cell.intensityBucket(for: targetMetric) {
                case 1: mB1.append(coord)
                case 2: mB2.append(coord)
                case 3: mB3.append(coord)
                case 4: mB4.append(coord)
                default:
                    if cell.inSelectedWindow {
                        mEmpty.append(coord)
                    } else {
                        mOutsideEmpty.append(coord)
                    }
                }
            }

            let hStart = "\(Self.twoDigitString(cell.hourPairStart)):00"
            let hEnd = "\(Self.twoDigitString((cell.hourPairStart + 2) % 24)):00"
            let weekdayName = l10n.usageActivityWeekdayFull(cell.weekdayIndex)
            let title = "\(weekdayName) \(hStart)–\(hEnd)"
            if cell.id == rhythm.peakPairID {
                peakMatrixTitle = "\(weekdayName) \(hStart)"
            }

            let detail: String
            if !isActive {
                detail = l10n.usageActivityNoRequestsInSlot
            } else {
                let tok = Self.formatCompactTokens(cell.totalTokens)
                let cost = cell.pricedRequestCount > 0 ? Self.formatCostUSD(cell.estimatedCostUSD) : "—"
                let reqs = "\(Self.formatExactInteger(Int64(cell.requestCount))) \(l10n.usageRequestsShort)"
                let peakShare: Double = switch targetMetric {
                case .tokens:
                    Double(cell.totalTokens) / Double(maxPairTokens)
                case .cost:
                    (cell.pricedRequestCount > 0 && maxPairCost > 0)
                        ? Self.decimalToDouble(cell.estimatedCostUSD) / maxPairCost
                        : 0.0
                }
                let peakPct = l10n.usageActivityShareOfPeak(Self.formatWholePercent(peakShare))
                detail = "\(tok) tok · \(cost) · \(reqs) · \(peakPct)"
            }

            let readout = UsageHistoricalRhythmCellReadout(
                id: cell.id,
                col: col,
                row: cell.weekdayIndex,
                primaryTitle: title,
                detailLine: detail,
                copySummary: "\(title) — \(detail)",
                isActive: isActive,
                isInSelectedWindow: cell.inSelectedWindow,
                isUnpricedOnly: cell.isUnpricedOnly,
                drillFilter: cell.drillFilter
            )
            mReadoutsByID[cell.id] = readout
            if cell.weekdayIndex >= 0, cell.weekdayIndex < 7, col >= 0, col < 12 {
                mGrid[cell.weekdayIndex * 12 + col] = readout
            }
        }

        let activeMatrixCount = rhythm.weekdayHourPairs.reduce(0) { $0 + ($1.requestCount > 0 ? 1 : 0) }
        let matrixSummary: String? = peakMatrixTitle.map { peak in
            l10n.usageActivityMatrixSummary(activeCells: activeMatrixCount, peakLabel: peak)
        }

        let calendarWeekCount = UsageHistoricalRhythmViewSnapshot.calendarWeekCount
        let calendarGridSize = calendarWeekCount * UsageHistoricalRhythmViewSnapshot.weekdayRowCount
        var cEmpty: [UsageHeatmapGridCoord] = []
        var cOutsideEmpty: [UsageHeatmapGridCoord] = []
        var cB1: [UsageHeatmapGridCoord] = []
        var cB2: [UsageHeatmapGridCoord] = []
        var cB3: [UsageHeatmapGridCoord] = []
        var cB4: [UsageHeatmapGridCoord] = []
        var cAmber: [UsageHeatmapGridCoord] = []
        var cReadoutsByID: [String: UsageHistoricalRhythmCellReadout] = [:]
        cReadoutsByID.reserveCapacity(calendarGridSize)
        var cGrid = Array<UsageHistoricalRhythmCellReadout?>(repeating: nil, count: calendarGridSize)

        let maxCalTokens = max(Int64(1), rhythm.maxDayTokens12Weeks)
        let maxCalCost = Self.decimalToDouble(rhythm.maxDayCostUSD12Weeks)

        for cell in rhythm.calendar12Weeks {
            let coord = UsageHeatmapGridCoord(col: cell.weekIndex, row: cell.weekdayIndex)
            let isActive = cell.requestCount > 0
            let isUnpricedOnly = targetMetric == .cost && cell.isUnpricedOnly

            if !isActive {
                if cell.inSelectedWindow {
                    cEmpty.append(coord)
                } else {
                    cOutsideEmpty.append(coord)
                }
            } else if isUnpricedOnly {
                cAmber.append(coord)
            } else {
                switch cell.intensityBucket(for: targetMetric) {
                case 1: cB1.append(coord)
                case 2: cB2.append(coord)
                case 3: cB3.append(coord)
                case 4: cB4.append(coord)
                default:
                    if cell.inSelectedWindow {
                        cEmpty.append(coord)
                    } else {
                        cOutsideEmpty.append(coord)
                    }
                }
            }

            let weekdayName = l10n.usageActivityWeekdayFull(cell.weekdayIndex)
            let title = "\(cell.id) · \(weekdayName)"
            let detail: String
            if !isActive {
                detail = l10n.usageActivityNoRequestsInSlot
            } else {
                let tok = Self.formatCompactTokens(cell.totalTokens)
                let cost = cell.pricedRequestCount > 0 ? Self.formatCostUSD(cell.estimatedCostUSD) : "—"
                let reqs = "\(Self.formatExactInteger(Int64(cell.requestCount))) \(l10n.usageRequestsShort)"
                let peakShare: Double = switch targetMetric {
                case .tokens:
                    Double(cell.totalTokens) / Double(maxCalTokens)
                case .cost:
                    (cell.pricedRequestCount > 0 && maxCalCost > 0)
                        ? Self.decimalToDouble(cell.estimatedCostUSD) / maxCalCost
                        : 0.0
                }
                let peakPct = l10n.usageActivityShareOfPeak(Self.formatWholePercent(peakShare))
                detail = "\(tok) tok · \(cost) · \(reqs) · \(peakPct)"
            }

            let readout = UsageHistoricalRhythmCellReadout(
                id: cell.id,
                col: cell.weekIndex,
                row: cell.weekdayIndex,
                primaryTitle: title,
                detailLine: detail,
                copySummary: "\(title) — \(detail)",
                isActive: isActive,
                isInSelectedWindow: cell.inSelectedWindow,
                isUnpricedOnly: cell.isUnpricedOnly,
                drillFilter: cell.drillFilter
            )
            cReadoutsByID[cell.id] = readout
            if cell.weekIndex >= 0, cell.weekIndex < calendarWeekCount, cell.weekdayIndex >= 0, cell.weekdayIndex < 7 {
                cGrid[cell.weekIndex * 7 + cell.weekdayIndex] = readout
            }
        }

        let startLabel = rhythm.calendar12Weeks.first.map { String($0.id.dropFirst(5)) } ?? ""
        let midIndex = rhythm.calendar12Weeks.count / 2
        let midLabel = rhythm.calendar12Weeks.indices.contains(midIndex) ? String(rhythm.calendar12Weeks[midIndex].id.dropFirst(5)) : ""
        let endLabel = (rhythm.referenceDayID ?? rhythm.calendar12Weeks.last?.id).map { String($0.dropFirst(5)) } ?? ""
        let calendarSummary = l10n.usageActivityCalendarSummary(
            activeDays: rhythm.activeDayCount12Weeks,
            streak: rhythm.currentStreakDays,
            longest: rhythm.longestStreakDays
        )

        let built = UsageHistoricalRhythmViewSnapshot(
            metric: targetMetric,
            matrixEmpty: mEmpty,
            matrixOutsideWindowEmpty: mOutsideEmpty,
            matrixBucket1: mB1,
            matrixBucket2: mB2,
            matrixBucket3: mB3,
            matrixBucket4: mB4,
            matrixUnpricedAmber: mAmber,
            matrixReadoutsByID: mReadoutsByID,
            matrixReadoutGrid: mGrid,
            matrixSummaryText: matrixSummary,
            calendarEmpty: cEmpty,
            calendarOutsideWindowEmpty: cOutsideEmpty,
            calendarBucket1: cB1,
            calendarBucket2: cB2,
            calendarBucket3: cB3,
            calendarBucket4: cB4,
            calendarUnpricedAmber: cAmber,
            calendarReadoutsByID: cReadoutsByID,
            calendarReadoutGrid: cGrid,
            calendarActiveDays: rhythm.activeDayCount12Weeks,
            calendarSummaryText: calendarSummary,
            calendarStartLabel: startLabel,
            calendarMidLabel: midLabel,
            calendarEndLabel: endLabel,
            burnRateState: snapshot.rolling5hBurnRate,
            burnRateDetail: snapshot.rolling5hBurnRateDetail,
            hasPricedData: hasPriced,
            hasAnyTimestampedData: rhythm.timestampedTurnCount > 0 || rhythm.activeDayCount12Weeks > 0
        )
        historicalRhythmSnapshotCache = (revision: rowDataRevision, metric: targetMetric, language: l10n.lang, snapshot: built)
        return built
    }

    public func selectScatterGranularity(_ granularity: UsageScatterGranularity) {
        guard scatterGranularity != granularity else { return }
        scatterGranularity = granularity
    }

    public func selectSessionSortKey(_ key: UsageSessionSortKey) {
        guard navigationMachine.sessionSort != key else { return }
        navigationMachine.transition(.selectSessionSort(key))
    }

    public func inspectWorkspaceSessions(_ workspaceID: String) {
        let name = resolvedWorkspaceDisplayName(for: workspaceID)
        navigationMachine.transition(.drillIntoWorkspace(id: workspaceID, displayName: name))
    }

    public func clearWorkspaceFilter() {
        navigationMachine.transition(.clearWorkspaceFilter)
    }

    private func resolvedWorkspaceDisplayName(for workspaceID: String) -> String {
        snapshot.workspaces.first(where: { $0.workspaceID == workspaceID })?.displayName ?? workspaceID
    }

    public func selectedWorkspaceFilterDisplayName(l10n: L10n) -> String? {
        guard case .workspace(let workspaceID, let fallbackName) = navigationMachine.workspaceFilter else {
            return nil
        }
        if let ws = snapshot.workspaces.first(where: { $0.workspaceID == workspaceID }) {
            return ws.isUnassigned ? l10n.usageWorkspaceUnassigned : ws.displayName
        }
        return fallbackName
    }

    public func inspectScatterPoint(_ point: UsageScatterPoint) {
        switch point.granularity {
        case .session:
            if !point.conversationID.isEmpty {
                inspectSession(point.conversationID)
            }
        case .request:
            if !point.conversationID.isEmpty, let stepIndex = point.stepIndex {
                inspectRequest(TurnKey(conversationID: point.conversationID, stepIndex: stepIndex))
            }
        }
    }

    public func scatterPlotModel(granularity: UsageScatterGranularity? = nil) -> UsageScatterPlotModel {
        let targetGranularity = granularity ?? scatterGranularity
        let activeBucketID = navigationMachine.focusedBucketID
        if let cached = scatterPlotCache,
           cached.revision == rowDataRevision,
           cached.granularity == targetGranularity,
           cached.focusedBucketID == activeBucketID {
            return cached.model
        }
        let built = UsageScatterPlotModel.build(
            from: snapshot,
            granularity: targetGranularity,
            focusedBucketInterval: focusedBucket?.interval
        )
        scatterPlotCache = (
            revision: rowDataRevision,
            granularity: targetGranularity,
            focusedBucketID: activeBucketID,
            model: built
        )
        return built
    }

    /// Pure-Swift zero-`NSDecimalNumber` Decimal -> Double conversion used only inside cached snapshot builders.
    public nonisolated static func decimalToDouble(_ value: Decimal) -> Double {
        guard !value.isNaN else { return 0.0 }
        var copy = value
        return Double(NSDecimalString(&copy, nil)) ?? 0.0
    }

    /// Pure precomputed 4-bucket cost anatomy builder reused across Overview Card 1,
    /// Session Detail Card 2, Top Step inline expansion, and Request Detail Page.
    public nonisolated static func buildCostAnatomySnapshot(
        from anatomy: UsageCostAnatomy,
        hasPricedData: Bool,
        l10n: L10n
    ) -> UsageOverviewCostAnatomySnapshot {
        let isPricedAndPositive = hasPricedData && anatomy.totalCostUSD > .zero
        let totalCostText = hasPricedData ? formatCostUSD(anatomy.totalCostUSD) : "—"

        func makeBucket(
            kind: UsageCostAnatomyBucketKind,
            label: String,
            tokens: Int64,
            cost: Decimal,
            share: Double,
            thinkingTokens: Int64? = nil
        ) -> UsageCostAnatomyBucketSnapshot {
            let clampedShare = isPricedAndPositive ? min(max(share.isFinite ? share : 0.0, 0.0), 1.0) : 0.0
            let exactTokens = formatExactInteger(tokens)
            let thinkingExact: String? = if let thinking = thinkingTokens, thinking > 0 {
                formatExactInteger(thinking)
            } else {
                nil
            }
            return UsageCostAnatomyBucketSnapshot(
                kind: kind,
                label: label,
                costText: hasPricedData ? formatCostUSD(cost) : "—",
                sharePctText: isPricedAndPositive ? formatWholePercent(clampedShare) : "—",
                share: clampedShare,
                compactTokensText: formatCompactTokens(tokens),
                exactTokensText: exactTokens,
                helpText: l10n.usageCostAnatomyBucketHelp(
                    label: label,
                    exactTokens: exactTokens,
                    thinkingTokens: thinkingExact
                )
            )
        }

        let buckets: [UsageCostAnatomyBucketSnapshot] = [
            makeBucket(
                kind: .outputAndThinking,
                label: l10n.usageCostAnatomyOutputThinking,
                tokens: anatomy.outputTokens,
                cost: anatomy.outputCostUSD,
                share: anatomy.outputShare,
                thinkingTokens: anatomy.thinkingTokens
            ),
            makeBucket(
                kind: .cacheWrite,
                label: l10n.usageCostAnatomyCacheWrite,
                tokens: anatomy.cacheWriteTokens,
                cost: anatomy.cacheWriteCostUSD,
                share: anatomy.cacheWriteShare
            ),
            makeBucket(
                kind: .freshInput,
                label: l10n.usageCostAnatomyFreshInput,
                tokens: anatomy.freshInputTokens,
                cost: anatomy.freshInputCostUSD,
                share: anatomy.freshInputShare
            ),
            makeBucket(
                kind: .cacheRead,
                label: l10n.usageCostAnatomyCacheRead,
                tokens: anatomy.cacheReadTokens,
                cost: anatomy.cacheReadCostUSD,
                share: anatomy.cacheReadShare
            )
        ]

        return UsageOverviewCostAnatomySnapshot(
            hasPricedData: hasPricedData,
            totalTokens: anatomy.totalTokens,
            totalCostText: totalCostText,
            buckets: buckets
        )
    }

    public nonisolated static func requestCostAnatomySnapshot(
        for record: UsageRequestRecord,
        l10n: L10n
    ) -> UsageOverviewCostAnatomySnapshot {
        let cwCost = (record.costBreakdown.cacheWrite5mUSD ?? .zero) + (record.costBreakdown.cacheWrite1hUSD ?? .zero)
        let anatomy = UsageCostAnatomy(
            freshInputTokens: record.inputTokens,
            freshInputCostUSD: record.costBreakdown.inputUSD ?? .zero,
            cacheReadTokens: record.cacheReadTokens,
            cacheReadCostUSD: record.costBreakdown.cacheReadUSD ?? .zero,
            cacheWriteTokens: record.cacheWriteTokens,
            cacheWriteCostUSD: cwCost,
            outputTokens: record.outputTokens,
            outputCostUSD: record.costBreakdown.outputUSD ?? .zero,
            thinkingTokens: record.thinkingTokens ?? 0
        )
        return buildCostAnatomySnapshot(from: anatomy, hasPricedData: record.isPriced, l10n: l10n)
    }

    /// Memoized immutable Overview 4-bucket Cost Anatomy cached by `(rowDataRevision, l10n.lang)`.
    public func overviewCostAnatomySnapshot(l10n: L10n) -> UsageOverviewCostAnatomySnapshot {
        if let cached = overviewCostAnatomyCache,
           cached.revision == rowDataRevision,
           cached.language == l10n.lang {
            return cached.snapshot
        }
        // C5 Scheme A: under `partiallyPriced`, isolate unpriced turns so the 4-bucket cost
        // spectrum uses strictly priced-only token denominators matching `totalCostUSD`.
        let effectiveAnatomy = snapshot.costAnatomy.hasUnpricedTurns
            ? snapshot.costAnatomy.pricedSubsetAnatomy
            : snapshot.costAnatomy
        let built = Self.buildCostAnatomySnapshot(
            from: effectiveAnatomy,
            hasPricedData: heroMetrics.hasPricedData,
            l10n: l10n
        )
        overviewCostAnatomyCache = (revision: rowDataRevision, language: l10n.lang, snapshot: built)
        return built
    }

    /// Memoized single highest-cost session driver row for Overview Card 3 ("归属"),
    /// cached by `(rowDataRevision, l10n.lang)`.
    public func attributionTopDriverSnapshot(l10n: L10n) -> UsageAttributionTopDriverSnapshot? {
        if let cached = attributionTopDriverCache,
           cached.revision == rowDataRevision,
           cached.language == l10n.lang {
            return cached.driver
        }
        guard let topSession = snapshot.sessionTrees.max(by: { lhs, rhs in
            if lhs.totalCostUSD != rhs.totalCostUSD { return lhs.totalCostUSD < rhs.totalCostUSD }
            if lhs.totalTokens != rhs.totalTokens { return lhs.totalTokens < rhs.totalTokens }
            return lhs.rootConversationID > rhs.rootConversationID
        }) else {
            attributionTopDriverCache = (revision: rowDataRevision, language: l10n.lang, driver: nil)
            return nil
        }

        let hasPriced = heroMetrics.hasPricedData
        let totalWindowCost = Self.decimalToDouble(snapshot.totalCostUSD)
        let sessionCost = Self.decimalToDouble(topSession.totalCostUSD)
        let share: Double = (hasPriced && totalWindowCost > 0)
            ? min(max(sessionCost / totalWindowCost, 0.0), 1.0)
            : 0.0
        let subagentNote: String? = {
            guard heroMetrics.hasConversationMetadata,
                  topSession.subagentCount > 0,
                  topSession.subagentCostShare > 0 else {
                return nil
            }
            return l10n.usageAttributionTopDriverSubagentShare(Self.formatWholePercent(topSession.subagentCostShare))
        }()

        let driver = UsageAttributionTopDriverSnapshot(
            rootConversationID: topSession.rootConversationID,
            title: topSession.title,
            costText: hasPriced ? Self.formatCostUSD(topSession.totalCostUSD) : "—",
            sharePctText: hasPriced ? Self.formatWholePercent(share) : "—",
            subagentShareNote: subagentNote,
            hasPricedData: hasPriced
        )
        attributionTopDriverCache = (revision: rowDataRevision, language: l10n.lang, driver: driver)
        return driver
    }

    /// Memoized immutable full-width Session Detail snapshot cached by
    /// `(rowDataRevision, sessionID, selectedActorID, topStepsSort, l10n.lang)`.
    public func sessionDetailViewSnapshot(l10n: L10n) -> UsageSessionDetailViewSnapshot? {
        guard case .sessionDetail(let rootID, _, let selectedActorID, let topStepsSort, _) = navigationMachine.detailRoute,
              let session = snapshot.sessionTrees.first(where: { $0.rootConversationID == rootID }) else {
            return nil
        }
        if let cached = sessionDetailViewSnapshotCache,
           cached.revision == rowDataRevision,
           cached.sessionID == rootID,
           cached.selectedActorID == selectedActorID,
           cached.topStepsSort == topStepsSort,
           cached.language == l10n.lang {
            return cached.snapshot
        }

        let built = Self.buildSessionDetailViewSnapshot(
            session: session,
            selectedActorID: selectedActorID,
            topStepsSort: topStepsSort,
            hasPricedData: heroMetrics.hasPricedData,
            hasConversationMetadata: heroMetrics.hasConversationMetadata,
            requestLookup: { [self] key in
                lookupRequestInActiveWindow(for: key)
            },
            l10n: l10n
        )
        sessionDetailViewSnapshotCache = (
            revision: rowDataRevision,
            sessionID: rootID,
            selectedActorID: selectedActorID,
            topStepsSort: topStepsSort,
            language: l10n.lang,
            snapshot: built
        )
        return built
    }

    public static func buildSessionDetailViewSnapshot(
        session: UsageSessionTreeSummary,
        selectedActorID: String?,
        topStepsSort: UsageSessionTopStepSort,
        hasPricedData: Bool,
        hasConversationMetadata: Bool,
        requestLookup: (TurnKey) -> UsageRequestRecord?,
        l10n: L10n
    ) -> UsageSessionDetailViewSnapshot {
        // Card 1: 6-KPI summary grid
        let totalCostText = hasPricedData ? formatCostUSD(session.totalCostUSD) : "—"
        let mainSubValue: String
        let mainSubSubtitle: String?
        if hasConversationMetadata && session.subagentCount > 0 && hasPricedData {
            let rootShare = max(0.0, 1.0 - session.subagentCostShare)
            mainSubValue = "\(formatCostUSD(session.rootCostUSD)) / \(formatCostUSD(session.subagentCostUSD))"
            mainSubSubtitle = "\(l10n.usageSessionSheetMainAgentLabel) \(formatWholePercent(rootShare)) · \(l10n.usageSessionSheetSubagentCost) \(formatWholePercent(session.subagentCostShare))"
        } else if hasPricedData {
            mainSubValue = formatCostUSD(session.rootCostUSD)
            mainSubSubtitle = "\(l10n.usageSessionSheetMainAgentLabel) 100%"
        } else {
            mainSubValue = "—"
            mainSubSubtitle = nil
        }

        let ampValue: String = (hasConversationMetadata && session.subagentCount > 0)
            ? formatAmplification(session.subagentAmplificationRatio)
            : "—"
        let ampSubtitle: String? = (hasConversationMetadata && session.subagentCount > 0)
            ? l10n.usageSessionSubagentCount(session.subagentCount)
            : nil

        let reqValue = formatExactInteger(Int64(session.requestCount))
        let reqSubtitle: String? = (hasConversationMetadata && session.subagentRequestCount > 0)
            ? "\(l10n.usageSessionSheetMainAgentLabel) \(formatExactInteger(Int64(session.rootRequestCount))) · \(l10n.usageSessionSheetSubagentCost) \(formatExactInteger(Int64(session.subagentRequestCount)))"
            : nil

        let totalTokensValue = formatCCSwitchTokens(session.totalTokens)
        let totalTokensSubtitle = "\(formatCompactTokens(session.totalPromptTokens)) in · \(formatCompactTokens(session.totalOutputTokens)) out"

        let peakContextValue = formatCompactTokens(session.maxPromptTokens)
        let cacheHitText = formatCCSwitchHitRate(session.cacheHitRate)
        let peakSubtitle = "\(l10n.usageSessionSheetCacheHit) \(cacheHitText)"
        let peakTone: UsageSignedValueTone = session.longContextRequestCount > 0
            ? .negative
            : (UsageCacheTone.classify(session.cacheHitRate) == .warm ? .positive : .neutral)

        let kpiItems: [UsageSessionDetailKPISnapshot] = [
            UsageSessionDetailKPISnapshot(
                id: "totalCost",
                label: l10n.usageSessionSheetTotalCost,
                value: totalCostText
            ),
            UsageSessionDetailKPISnapshot(
                id: "mainSub",
                label: l10n.usageSessionDetailKPIMainSub,
                value: mainSubValue,
                subtitle: mainSubSubtitle
            ),
            UsageSessionDetailKPISnapshot(
                id: "amplification",
                label: l10n.usageSessionSheetAmplification,
                value: ampValue,
                subtitle: ampSubtitle
            ),
            UsageSessionDetailKPISnapshot(
                id: "requests",
                label: l10n.usageSessionSheetRequests,
                value: reqValue,
                subtitle: reqSubtitle
            ),
            UsageSessionDetailKPISnapshot(
                id: "totalTokens",
                label: l10n.usageSessionDetailKPITotalTokens,
                value: totalTokensValue,
                subtitle: totalTokensSubtitle
            ),
            UsageSessionDetailKPISnapshot(
                id: "peakContext",
                label: l10n.usageSessionDetailKPIPeakContext,
                value: peakContextValue,
                subtitle: peakSubtitle,
                subtitleTone: peakTone
            )
        ]

        let workspaceLabel = session.workspacePath ?? l10n.usageWorkspaceUnassigned
        let clientLabel = l10n.usageClientSurfaceLabel(session.clientSurface)
        let metadataLine = "\(workspaceLabel) · \(session.primaryModelName) · \(clientLabel)"

        // Card 2: Cost anatomy & Model x Effort breakdown
        let costAnatomy = buildCostAnatomySnapshot(
            from: session.costAnatomy,
            hasPricedData: hasPricedData,
            l10n: l10n
        )

        var footerParts: [String] = []
        if hasPricedData && session.costAnatomy.cacheReadTokens > 0 && session.costAnatomy.freshInputTokens > 0 {
            let freshPerTok = decimalToDouble(session.costAnatomy.freshInputCostUSD) / Double(session.costAnatomy.freshInputTokens)
            let readPerTok = decimalToDouble(session.costAnatomy.cacheReadCostUSD) / Double(session.costAnatomy.cacheReadTokens)
            let baselinePromptCost = freshPerTok * Double(session.costAnatomy.cacheReadTokens + session.costAnatomy.cacheWriteTokens)
            let actualCacheCost = readPerTok * Double(session.costAnatomy.cacheReadTokens) + decimalToDouble(session.costAnatomy.cacheWriteCostUSD)
            let netSavings = baselinePromptCost - actualCacheCost
            if netSavings.isFinite && abs(netSavings) >= 0.0005 {
                let netDecimal = Decimal(netSavings)
                let label = netSavings >= 0 ? l10n.usageFinOpsCacheNetSavings : l10n.usageFinOpsCacheNetLoss
                let signed = formatSignedCostUSD(netDecimal, hasPricedData: true, includeNegativeSign: true)
                footerParts.append("\(label) \(signed)")
            }
        }
        if session.longContextRequestCount > 0 {
            footerParts.append(l10n.usageSessionDetailFooterLongContext(session.longContextRequestCount))
        }
        if let thinkingShare = session.costAnatomy.thinkingShareOfOutput, session.costAnatomy.thinkingTokens > 0 {
            footerParts.append(l10n.usageSessionDetailFooterThinking(formatWholePercent(thinkingShare)))
        }

        let modelSlices: [UsageSessionModelSliceRowSnapshot] = session.modelBreakdown.enumerated().map { idx, slice in
            UsageSessionModelSliceRowSnapshot(
                id: slice.id,
                displayName: slice.displayName,
                effortLabel: l10n.usageEffortTierLabel(slice.effortTier),
                isStandardEffort: slice.effortTier == .standard,
                requestCountText: formatExactInteger(Int64(slice.requestCount)),
                totalTokensText: formatCCSwitchTokens(slice.totalTokens),
                costText: hasPricedData ? formatCostUSD(slice.estimatedCostUSD) : "—",
                sharePctText: hasPricedData ? formatWholePercent(slice.costShare) : "—",
                clampedShare: hasPricedData ? min(max(slice.costShare, 0.0), 1.0) : 0.0,
                showTopDivider: idx > 0
            )
        }

        // Peak context per actor conversationID (for Card 4 subagent peak ctx column)
        var peakPromptByActor: [String: Int64] = [:]
        for step in session.stepTrajectory {
            let current = peakPromptByActor[step.conversationID] ?? 0
            if step.totalPromptTokens > current {
                peakPromptByActor[step.conversationID] = step.totalPromptTokens
            }
        }

        // Card 4: ALL subagents sorted deterministically by cost desc
        let parentCostDouble = decimalToDouble(session.totalCostUSD)
        let sortedSubagents = session.subagents.sorted { lhs, rhs in
            if lhs.totalCostUSD != rhs.totalCostUSD { return lhs.totalCostUSD > rhs.totalCostUSD }
            if lhs.totalTokens != rhs.totalTokens { return lhs.totalTokens > rhs.totalTokens }
            return lhs.conversationID < rhs.conversationID
        }

        let subagentRows: [UsageSessionDetailSubagentRowSnapshot] = sortedSubagents.enumerated().map { idx, sub in
            let subCostDouble = decimalToDouble(sub.totalCostUSD)
            let share: Double = (hasPricedData && parentCostDouble > 0)
                ? min(max(subCostDouble / parentCostDouble, 0.0), 1.0)
                : 0.0
            let peakPrompt = peakPromptByActor[sub.conversationID] ?? 0
            return UsageSessionDetailSubagentRowSnapshot(
                conversationID: sub.conversationID,
                agentName: sub.agentName,
                clampedIndentLevel: min(max(0, sub.nestingDepth - 1), 1),
                requestCountText: formatExactInteger(Int64(sub.requestCount)),
                peakContextText: peakPrompt > 0 ? formatCompactTokens(peakPrompt) : "—",
                costText: hasPricedData ? formatCostUSD(sub.totalCostUSD) : "—",
                sharePctText: hasPricedData ? formatWholePercent(share) : "—",
                costShareFraction: share,
                isSelected: selectedActorID == sub.conversationID,
                showTopDivider: idx > 0
            )
        }

        // Card 3: Actor chips + Context Growth steps
        var actorChips: [UsageSessionActorChipSnapshot] = [
            UsageSessionActorChipSnapshot(
                id: "all",
                actorID: nil,
                label: l10n.usageSessionDetailFilterAll,
                costText: hasPricedData ? formatCostUSD(session.totalCostUSD) : nil,
                isSelected: selectedActorID == nil
            ),
            UsageSessionActorChipSnapshot(
                id: session.rootConversationID,
                actorID: session.rootConversationID,
                label: l10n.usageSessionSheetMainAgentLabel,
                costText: hasPricedData ? formatCostUSD(session.rootCostUSD) : nil,
                isSelected: selectedActorID == session.rootConversationID
            )
        ]
        for sub in sortedSubagents {
            actorChips.append(
                UsageSessionActorChipSnapshot(
                    id: sub.conversationID,
                    actorID: sub.conversationID,
                    label: sub.agentName,
                    costText: hasPricedData ? formatCostUSD(sub.totalCostUSD) : nil,
                    isSelected: selectedActorID == sub.conversationID
                )
            )
        }

        let selectedActorLabel: String? = {
            guard let selectedActorID else { return nil }
            if selectedActorID == session.rootConversationID {
                return l10n.usageSessionSheetMainAgentLabel
            }
            return sortedSubagents.first(where: { $0.conversationID == selectedActorID })?.agentName
        }()

        let show200KLine = session.maxPromptTokens >= 150_000
        let yMaxTokens: Double = {
            let peak = Double(max(session.maxPromptTokens, 1_000))
            let target = show200KLine ? max(peak * 1.10, 220_000.0) : peak * 1.12
            let magnitude = pow(10.0, floor(log10(max(target, 1.0))))
            let nice = ceil(target / (magnitude * 0.5)) * (magnitude * 0.5)
            return max(nice, 1_000.0)
        }()

        let stepCount = session.stepTrajectory.count
        let denom = max(1, stepCount - 1)
        let contextSteps: [UsageSessionContextStepSnapshot] = session.stepTrajectory.enumerated().map { idx, step in
            let nx: CGFloat = stepCount == 1 ? 0.5 : CGFloat(idx) / CGFloat(denom)
            let ny = CGFloat(min(max(Double(step.totalPromptTokens) / yMaxTokens, 0.0), 1.0))
            return UsageSessionContextStepSnapshot(
                id: step.id,
                idx: idx,
                actorID: step.conversationID,
                nx: nx,
                ny: ny,
                isSubagent: step.isSubagent,
                usedAboveThreshold: step.usedAboveThreshold,
                step: step
            )
        }

        // Card 5: Top 12 high-cost / high-context steps (actor-filtered)
        let filteredSteps: [UsageSessionStepPoint] = if let selectedActorID {
            session.stepTrajectory.filter { $0.conversationID == selectedActorID }
        } else {
            session.stepTrajectory
        }

        let rankedSteps: [UsageSessionStepPoint] = switch topStepsSort {
        case .costDescending:
            if selectedActorID == nil {
                session.topStepsByCost(limit: 12)
            } else {
                Array(
                    filteredSteps.sorted { lhs, rhs in
                        if lhs.costUSD != rhs.costUSD { return lhs.costUSD > rhs.costUSD }
                        if lhs.totalPromptTokens != rhs.totalPromptTokens { return lhs.totalPromptTokens > rhs.totalPromptTokens }
                        if lhs.stepIndex != rhs.stepIndex { return lhs.stepIndex < rhs.stepIndex }
                        return lhs.conversationID < rhs.conversationID
                    }.prefix(12)
                )
            }
        case .promptDescending:
            Array(
                filteredSteps.sorted { lhs, rhs in
                    if lhs.totalPromptTokens != rhs.totalPromptTokens { return lhs.totalPromptTokens > rhs.totalPromptTokens }
                    if lhs.costUSD != rhs.costUSD { return lhs.costUSD > rhs.costUSD }
                    if lhs.stepIndex != rhs.stepIndex { return lhs.stepIndex < rhs.stepIndex }
                    return lhs.conversationID < rhs.conversationID
                }.prefix(12)
            )
        }

        let topSteps: [UsageSessionTopStepRowSnapshot] = rankedSteps.enumerated().map { idx, step in
            let turnKey = TurnKey(conversationID: step.conversationID, stepIndex: step.stepIndex)
            let matchedRecord = requestLookup(turnKey)

            let actorLabel = step.isSubagent
                ? (step.agentName ?? l10n.usageSessionSheetSubagentCost)
                : l10n.usageSessionSheetMainAgentLabel

            let effortTier: UsageEffortTier = if let record = matchedRecord {
                ModelIDNormalizer.extractEffortTier(rawModelID: record.rawModelID, displayLabel: record.displayName)
            } else {
                ModelIDNormalizer.extractEffortTier(rawModelID: step.modelDisplayName, displayLabel: step.modelDisplayName)
            }
            let effortLabel: String? = effortTier == .standard ? nil : l10n.usageEffortTierLabel(effortTier)

            let miniAnatomy: UsageOverviewCostAnatomySnapshot
            let freshTok: Int64
            let readTok: Int64
            let writeTok: Int64
            let outTok: Int64
            let thinkTok: Int64

            if let record = matchedRecord {
                miniAnatomy = requestCostAnatomySnapshot(for: record, l10n: l10n)
                freshTok = record.inputTokens
                readTok = record.cacheReadTokens
                writeTok = record.cacheWriteTokens
                outTok = record.outputTokens
                thinkTok = record.thinkingTokens ?? 0
            } else {
                let approxRead = Int64((Double(step.totalPromptTokens) * (step.cacheHitRate ?? 0.0)).rounded())
                let approxFresh = max(Int64(0), step.totalPromptTokens - approxRead)
                let fallbackAnatomy = UsageCostAnatomy(
                    freshInputTokens: approxFresh,
                    freshInputCostUSD: step.costUSD,
                    cacheReadTokens: approxRead,
                    cacheReadCostUSD: .zero,
                    cacheWriteTokens: 0,
                    cacheWriteCostUSD: .zero,
                    outputTokens: step.outputTokens,
                    outputCostUSD: .zero,
                    thinkingTokens: 0
                )
                miniAnatomy = buildCostAnatomySnapshot(from: fallbackAnatomy, hasPricedData: hasPricedData, l10n: l10n)
                freshTok = approxFresh
                readTok = approxRead
                writeTok = 0
                outTok = step.outputTokens
                thinkTok = 0
            }

            // B9: Pass through native request throughput & TTFT (Fail-Closed nil for JSONL without native timing).
            let primaryTPS = matchedRecord?.primaryTokensPerSecond
            let recordTTFT = matchedRecord?.ttftMs
            let primarySpeedText = matchedRecord.map { formatPrimaryRequestSpeed($0, l10n: l10n) } ?? "—"
            let ttftText = recordTTFT.map { formatExactSeconds(Double($0)) } ?? "—"

            return UsageSessionTopStepRowSnapshot(
                id: step.id,
                stepIndex: step.stepIndex,
                actorID: step.conversationID,
                actorLabel: actorLabel,
                isSubagent: step.isSubagent,
                modelDisplayName: step.modelDisplayName,
                effortLabel: effortLabel,
                promptTokensText: formatCompactTokens(step.totalPromptTokens),
                outputTokensText: formatCompactTokens(step.outputTokens),
                costText: hasPricedData ? formatCostUSD(step.costUSD) : "—",
                cacheHitText: formatWholePercent(step.cacheHitRate),
                timestampText: formatRequestFullTime(step.timestamp),
                usedAboveThreshold: step.usedAboveThreshold,
                miniAnatomy: miniAnatomy,
                freshInputTokensText: formatExactInteger(freshTok),
                cacheReadTokensText: formatExactInteger(readTok),
                cacheWriteTokensText: formatExactInteger(writeTok),
                outputDetailTokensText: formatExactInteger(outTok),
                thinkingTokensText: thinkTok > 0 ? formatExactInteger(thinkTok) : nil,
                primaryTokensPerSecond: primaryTPS,
                ttftMs: recordTTFT,
                primarySpeedText: primarySpeedText,
                ttftText: ttftText,
                step: step,
                showTopDivider: idx > 0
            )
        }

        return UsageSessionDetailViewSnapshot(
            rootConversationID: session.rootConversationID,
            title: session.title,
            metadataLine: metadataLine,
            hasPricedData: hasPricedData,
            kpiItems: kpiItems,
            costAnatomy: costAnatomy,
            anatomyFooterParts: footerParts,
            modelSlices: modelSlices,
            actorChips: actorChips,
            selectedActorID: selectedActorID,
            selectedActorLabel: selectedActorLabel,
            contextSteps: contextSteps,
            maxPromptTokens: session.maxPromptTokens,
            yMaxTokens: yMaxTokens,
            show200KLine: show200KLine,
            longContextRequestCount: session.longContextRequestCount,
            firstLongContextStepIndex: session.firstLongContextStepIndex,
            subagentRows: subagentRows,
            topStepsSort: topStepsSort,
            topSteps: topSteps
        )
    }

    /// Memoized immutable workspace row snapshots cached by `(rowDataRevision, l10n.lang)`.
    public func workspaceRowSnapshots(l10n: L10n) -> [UsageWorkspaceRowSnapshot] {
        if let cached = workspaceRowSnapshotCache,
           cached.revision == rowDataRevision,
           cached.language == l10n.lang {
            return cached.rows
        }
        let hasPriced = heroMetrics.hasPricedData
        let rows: [UsageWorkspaceRowSnapshot] = snapshot.workspaces.enumerated().map { index, ws in
            let title = ws.isUnassigned ? l10n.usageWorkspaceUnassigned : ws.displayName
            let costText = hasPriced ? Self.formatCostUSD(ws.totalCostUSD) : "—"
            let sharePctText = hasPriced ? Self.formatWholePercent(ws.costShare) : "—"
            let savingsText = Self.formatSignedCostUSD(
                ws.cacheNetSavingsUSD,
                hasPricedData: hasPriced,
                includeNegativeSign: true
            )
            let tone: UsageSignedValueTone = {
                guard hasPriced else { return .unavailable }
                if ws.cacheNetSavingsUSD > .zero { return .positive }
                if ws.cacheNetSavingsUSD < .zero { return .negative }
                return .neutral
            }()
            return UsageWorkspaceRowSnapshot(
                workspaceID: ws.workspaceID,
                displayTitle: title,
                canonicalPath: ws.canonicalPath,
                isUnassigned: ws.isUnassigned,
                sessionCountText: Self.formatExactInteger(Int64(ws.sessionCount)),
                requestCountText: Self.formatExactInteger(Int64(ws.requestCount)),
                longContextRequestCount: ws.longContextRequestCount,
                costText: costText,
                sharePctText: sharePctText,
                clampedShare: min(max(ws.costShare, 0.0), 1.0),
                savingsText: savingsText,
                savingsTone: tone,
                showTopDivider: index > 0
            )
        }
        workspaceRowSnapshotCache = (revision: rowDataRevision, language: l10n.lang, rows: rows)
        return rows
    }

    /// Memoized immutable session summary + pre-formatted row snapshots cached by
    /// `(rowDataRevision, workspaceFilter, focusedBucketID, sessionSort, l10n.lang)` for O(1) Sessions scrolling.
    public func sessionsViewSnapshot(l10n: L10n, maxInlineSubagents: Int = 6) -> UsageSessionsViewSnapshot {
        let filter = navigationMachine.workspaceFilter
        let activeBucketID = navigationMachine.focusedBucketID
        let sort = navigationMachine.sessionSort
        if let cached = sessionViewSnapshotCache,
           cached.revision == rowDataRevision,
           cached.workspaceFilter == filter,
           cached.focusedBucketID == activeBucketID,
           cached.sortKey == sort,
           cached.language == l10n.lang {
            return cached.viewSnapshot
        }

        let sessions = filteredAndSortedSessions()
        let summary = computeSessionsSummary(from: sessions)
        let hasPriced = heroMetrics.hasPricedData
        let hasMetadata = summary.hasConversationMetadata
        let refDate = effectiveReferenceDate

        let rows: [UsageSessionRowSnapshot] = sessions.enumerated().map { index, session in
            let canExpand = hasMetadata && !session.subagents.isEmpty
            let costText = hasPriced ? Self.formatCostUSD(session.totalCostUSD) : "—"
            let ampText: String = {
                guard hasMetadata, session.subagentCount > 0 else { return "—" }
                return Self.formatAmplification(session.subagentAmplificationRatio)
            }()
            let wsLabel = session.workspacePath == nil ? l10n.usageWorkspaceUnassigned : session.workspaceName
            let relTime = Self.formatRelativeSessionTime(
                session.lastActivityAt ?? session.startedAt,
                referenceDate: refDate,
                l10n: l10n
            )
            var parts: [String] = [wsLabel, session.primaryModelName]
            if canExpand {
                parts.append(l10n.usageSessionSubagentCount(session.subagentCount))
            }
            parts.append(relTime)
            let subtitle = parts.joined(separator: " · ")

            let sortedSubagents = Self.buildSubagentRowSnapshots(
                from: session,
                hasPricedData: hasPriced,
                limit: maxInlineSubagents
            )
            let moreLabel: String? = (canExpand && session.subagents.count > maxInlineSubagents)
                ? l10n.usageSessionViewAllSubagents(session.subagents.count)
                : nil

            return UsageSessionRowSnapshot(
                rootConversationID: session.rootConversationID,
                title: session.title,
                subtitle: subtitle,
                longContextRequestCount: session.longContextRequestCount,
                longContextHelpText: session.longContextRequestCount > 0
                    ? l10n.usageSessionLongContextHelp(session.longContextRequestCount)
                    : nil,
                canExpand: canExpand,
                requestCountText: Self.formatExactInteger(Int64(session.requestCount)),
                totalTokensText: Self.formatCCSwitchTokens(session.totalTokens),
                costText: costText,
                amplificationText: ampText,
                hasAmplification: ampText != "—",
                showTopDivider: index > 0,
                inlineSubagents: canExpand ? sortedSubagents : [],
                viewAllSubagentsLabel: moreLabel
            )
        }

        let built = UsageSessionsViewSnapshot(summary: summary, rows: rows)
        sessionViewSnapshotCache = (
            revision: rowDataRevision,
            workspaceFilter: filter,
            focusedBucketID: activeBucketID,
            sortKey: sort,
            language: l10n.lang,
            viewSnapshot: built
        )
        return built
    }

    public nonisolated static func buildSubagentRowSnapshots(
        from session: UsageSessionTreeSummary,
        hasPricedData: Bool,
        limit: Int? = nil
    ) -> [UsageSubagentRowSnapshot] {
        guard !session.subagents.isEmpty else { return [] }
        let parentCost = decimalToDouble(session.totalCostUSD)
        let sorted = session.subagents.sorted { lhs, rhs in
            if lhs.totalCostUSD != rhs.totalCostUSD { return lhs.totalCostUSD > rhs.totalCostUSD }
            if lhs.totalTokens != rhs.totalTokens { return lhs.totalTokens > rhs.totalTokens }
            return lhs.conversationID < rhs.conversationID
        }
        let slice = limit.map { Array(sorted.prefix($0)) } ?? sorted
        return slice.map { sub in
            let subCost = decimalToDouble(sub.totalCostUSD)
            let share: Double = (hasPricedData && parentCost > 0)
                ? min(max(subCost / parentCost, 0.0), 1.0)
                : 0.0
            return UsageSubagentRowSnapshot(
                id: sub.conversationID,
                agentName: sub.agentName,
                clampedIndentLevel: min(max(0, sub.nestingDepth - 1), 1),
                requestCountText: formatExactInteger(Int64(sub.requestCount)),
                totalTokensText: formatCCSwitchTokens(sub.totalTokens),
                costText: hasPricedData ? formatCostUSD(sub.totalCostUSD) : "—",
                costShareFraction: share
            )
        }
    }

    public func filteredAndSortedSessions() -> [UsageSessionTreeSummary] {
        let bucketScoped: [UsageSessionTreeSummary] = if let focus = focusedBucket {
            snapshot.sessionTrees(overlappingBucketInterval: focus.interval)
        } else {
            snapshot.sessionTrees
        }

        let base: [UsageSessionTreeSummary]
        if case .workspace(let workspaceFilterID, _) = navigationMachine.workspaceFilter {
            let matchedWorkspace = snapshot.workspaces.first { $0.workspaceID == workspaceFilterID }
            base = bucketScoped.filter { session in
                if let ws = matchedWorkspace {
                    if ws.isUnassigned {
                        return session.workspacePath == nil
                    }
                    if let wsPath = ws.canonicalPath, let sPath = session.workspacePath {
                        return sPath == wsPath
                    }
                    return session.workspaceName == ws.displayName
                }
                return session.workspacePath == workspaceFilterID || session.workspaceName == workspaceFilterID
            }
        } else {
            base = bucketScoped
        }

        let sort = navigationMachine.sessionSort
        return base.sorted { lhs, rhs in
            switch sort {
            case .costDescending:
                if lhs.totalCostUSD != rhs.totalCostUSD { return lhs.totalCostUSD > rhs.totalCostUSD }
                if lhs.totalTokens != rhs.totalTokens { return lhs.totalTokens > rhs.totalTokens }
                return lhs.rootConversationID < rhs.rootConversationID
            case .recentDescending:
                let lt = (lhs.lastActivityAt ?? lhs.startedAt)?.timeIntervalSince1970 ?? -.infinity
                let rt = (rhs.lastActivityAt ?? rhs.startedAt)?.timeIntervalSince1970 ?? -.infinity
                if lt != rt { return lt > rt }
                return lhs.rootConversationID < rhs.rootConversationID
            case .amplificationDescending:
                let la = lhs.subagentAmplificationRatio ?? -1.0
                let ra = rhs.subagentAmplificationRatio ?? -1.0
                if la != ra { return la > ra }
                if lhs.totalCostUSD != rhs.totalCostUSD { return lhs.totalCostUSD > rhs.totalCostUSD }
                return lhs.rootConversationID < rhs.rootConversationID
            case .tokensDescending:
                if lhs.totalTokens != rhs.totalTokens { return lhs.totalTokens > rhs.totalTokens }
                return lhs.rootConversationID < rhs.rootConversationID
            }
        }
    }

    public func sessionsSummaryMetrics() -> UsageSessionsSummarySnapshot {
        computeSessionsSummary(from: filteredAndSortedSessions())
    }

    private func computeSessionsSummary(from sessions: [UsageSessionTreeSummary]) -> UsageSessionsSummarySnapshot {
        let totalCost = sessions.reduce(Decimal(0)) { $0 + $1.totalCostUSD }
        let subagentCost = sessions.reduce(Decimal(0)) { $0 + $1.subagentCostUSD }
        let totalSubagents = sessions.reduce(0) { $0 + $1.subagentCount }
        let totalCostDouble = Self.decimalToDouble(totalCost)
        let subagentShare: Double = totalCostDouble > 0
            ? Self.decimalToDouble(subagentCost) / totalCostDouble
            : 0.0

        let ratios = sessions
            .filter { $0.subagentCount > 0 }
            .compactMap(\.subagentAmplificationRatio)
            .filter { $0.isFinite && $0 > 0 }
            .sorted()

        let medianAmp: Double?
        if ratios.isEmpty {
            medianAmp = nil
        } else {
            let mid = ratios.count / 2
            if ratios.count % 2 == 1 {
                medianAmp = ratios[mid]
            } else {
                medianAmp = (ratios[mid - 1] + ratios[mid]) / 2.0
            }
        }

        return UsageSessionsSummarySnapshot(
            sessionCount: sessions.count,
            totalSubagentCount: totalSubagents,
            subagentCostShare: min(max(subagentShare, 0.0), 1.0),
            medianAmplificationRatio: medianAmp,
            hasConversationMetadata: snapshot.hasConversationMetadata
        )
    }

    public func copyRequestSummary(_ record: UsageRequestRecord, l10n: L10n) {
        let text = Self.formatRequestSummaryText(record)
        copyToPasteboard(text)
        triggerCopyConfirmation(.copyStepSummary)
        _ = HimalayaToastCenter.shared.show(l10n.usageRequestSummaryCopied, tone: .success)
    }

    public func copyRequestJSON(_ record: UsageRequestRecord, l10n: L10n) {
        let text = Self.formatRequestJSON(record)
        copyToPasteboard(text)
        triggerCopyConfirmation(.copyRequestJSON)
        _ = HimalayaToastCenter.shared.show(l10n.usageRequestJSONCopied, tone: .success)
    }

    public func copyRequestField(_ value: String, toastMessage: String) {
        copyToPasteboard(value)
        triggerCopyConfirmation(.copyRequestField)
        _ = HimalayaToastCenter.shared.show(toastMessage, tone: .success)
    }

    private func copyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Test-only read-only state exposing whether the FSEvents directory watcher is currently running.
    internal var isDirectoryWatcherActiveForTesting: Bool {
        directoryWatcher?.isRunning ?? false
    }

    private func syncAutoRefreshLoop() {
        let shouldRun = enableIO
            && viewVisibilityState == .visible
            && windowActivityState == .active
            && telemetryMachine.errorKind != .permissionDenied

        guard shouldRun, let seconds = refreshInterval.intervalSeconds else {
            stopAutoRefreshLoop()
            return
        }

        let isWatcherRunning = (autoRefreshSleepProvider == nil) && (directoryWatcher?.isRunning == true)
        let expectedEffectiveSeconds = isWatcherRunning ? max(seconds, Self.watcherFallbackIntervalSeconds) : seconds

        if case .running(let activeSeconds, _) = autoRefreshState,
           activeSeconds == expectedEffectiveSeconds,
           (isWatcherRunning || autoRefreshWatcherAttempted || autoRefreshSleepProvider != nil || directoryWatcher == nil) {
            return
        }

        stopAutoRefreshLoop()
        autoRefreshGeneration &+= 1
        if autoRefreshGeneration == 0 {
            autoRefreshGeneration = 1
        }
        let gen = autoRefreshGeneration

        var watcherActive = false
        if let watcher = directoryWatcher, autoRefreshSleepProvider == nil {
            autoRefreshWatcherAttempted = true
            watcherActive = watcher.start { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.handleDirectoryWatcherChange(generation: gen)
                }
            }
        }

        let effectiveSeconds = watcherActive ? max(seconds, Self.watcherFallbackIntervalSeconds) : seconds
        autoRefreshState = .running(intervalSeconds: effectiveSeconds, generation: gen)

        let sleepProvider = autoRefreshSleepProvider
        let loopTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    if let sleepProvider {
                        try await sleepProvider(effectiveSeconds)
                    } else {
                        try await Task.sleep(for: .seconds(effectiveSeconds))
                    }
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                guard case .running(_, let activeGen) = self.autoRefreshState, activeGen == gen else {
                    return
                }
                guard self.viewVisibilityState == .visible,
                      self.windowActivityState == .active,
                      self.telemetryMachine.errorKind != .permissionDenied else {
                    self.stopAutoRefreshLoop()
                    return
                }
                if !self.telemetryMachine.isScanning && self.inFlightRebuildKey == nil {
                    if self.activationState == .dormant {
                        self.activateIfNeeded()
                    } else if self.activationState == .active {
                        self.requestScan(origin: .automatic)
                    }
                }
            }
        }
        setManagedTask(loopTask, for: .autoRefresh)
    }

    private func handleDirectoryWatcherChange(generation: UInt64) {
        guard case .running(_, let activeGen) = autoRefreshState, activeGen == generation else {
            return
        }
        guard enableIO,
              viewVisibilityState == .visible,
              windowActivityState == .active,
              telemetryMachine.errorKind != .permissionDenied else {
            stopAutoRefreshLoop()
            return
        }
        guard !telemetryMachine.isScanning, inFlightRebuildKey == nil else {
            return
        }
        if activationState == .dormant {
            activateIfNeeded()
        } else if activationState == .active {
            requestScan(origin: .automatic)
        }
    }

    private func stopAutoRefreshLoop() {
        directoryWatcher?.stop()
        autoRefreshWatcherAttempted = false
        autoRefreshState = .stopped
        setManagedTask(nil, for: .autoRefresh)
    }

    private func syncPermissionRecheckMonitoring() {
        let shouldMonitor = enableIO
            && viewVisibilityState == .visible
            && telemetryMachine.errorKind == .permissionDenied

        if shouldMonitor {
            guard permissionMonitorState == .inactive else { return }
            permissionMonitorState = .monitoring
            startPermissionRecheckLoop()
        } else {
            stopPermissionRecheckLoop()
        }
    }

    private func startPermissionRecheckLoop() {
        stopPermissionRecheckLoop()
        permissionMonitorState = .monitoring

        let activeTask = Self.makeDidBecomeActiveTask { [weak self] in
            guard let self else { return false }
            guard self.viewVisibilityState == .visible,
                  self.telemetryMachine.errorKind == .permissionDenied
            else {
                self.stopPermissionRecheckLoop()
                return false
            }
            if !self.telemetryMachine.isScanning {
                self.requestScan(origin: .automatic)
            }
            return true
        }
        setManagedTask(activeTask, for: .didBecomeActive)
    }

    private func stopPermissionRecheckLoop() {
        permissionMonitorState = .inactive
        setManagedTask(nil, for: .didBecomeActive)
    }

    private nonisolated static func makeDidBecomeActiveTask(
        onActive: @escaping @MainActor @Sendable () -> Bool
    ) -> Task<Void, Never> {
        Task {
            for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
                if Task.isCancelled { break }
                let shouldContinue = await onActive()
                if !shouldContinue { break }
            }
        }
    }

    public nonisolated static func formatShortClockTime(_ date: Date) -> String {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        return String(format: "%02d:%02d", locale: posixLocale, hour, minute)
    }

    // MARK: - Lifecycle & User Actions

    /// Lazily activates telemetry scanning and pricing hydration/refresh when the user navigates to `.usage`.
    /// Never called during app startup or `init()`.
    public func activateIfNeeded() {
        guard enableIO else { return }

        switch activationState {
        case .dormant:
            beginHydration(initialIntent: .automatic)
        case .hydrating(let pendingIntent):
            activationState = .hydrating(pendingIntent: pendingIntent.coalesced(with: .automatic))
        case .active:
            reconcileBackoffAndTTL(now: effectiveReferenceDate)
            requestScan(origin: .automatic)
            requestAutoPricingRefresh()
        }
    }

    /// Manual user-triggered local telemetry rescan (shows 1.2s green `✓` on completion).
    public func manualRescan() {
        guard enableIO else {
            flashConfirmation(.rescan)
            return
        }
        hasLoggedPermissionDenied = false
        clearConfirmationIfShowing(.rescan)
        switch activationState {
        case .dormant:
            beginHydration(initialIntent: .manualRescan)
        case .hydrating(let pendingIntent):
            activationState = .hydrating(pendingIntent: pendingIntent.coalesced(with: .manualRescan))
        case .active:
            requestScan(origin: .manual)
        }
    }

    /// Cancels any in-flight local telemetry scan and cleanly exits `.scanning` without recording a fake error.
    public func cancelActiveScan() {
        scanGeneration &+= 1
        if scanGeneration == 0 {
            scanGeneration = 1
        }
        scanTask?.cancel()
        scanTask = nil
        setManagedTask(nil, for: .scan)
        activeScanTaskID = 0
        scanTriggerOrigin = .none
        restoreTelemetryStateAfterCancellation()
    }

    /// Manual user-triggered remote pricing refresh (bypasses backoff via `.forceRefreshRequested`).
    public func manualRefreshPrices() {
        guard enableIO else {
            flashConfirmation(.refreshPrices)
            return
        }
        clearConfirmationIfShowing(.refreshPrices)
        switch activationState {
        case .dormant:
            beginHydration(initialIntent: .manualRefreshPrices)
        case .hydrating(let pendingIntent):
            activationState = .hydrating(pendingIntent: pendingIntent.coalesced(with: .manualRefreshPrices))
        case .active:
            executeManualRefreshPrices()
        }
    }

    /// Cancels any in-flight remote pricing refresh and cleanly exits `.refreshing` without triggering backoff.
    public func cancelActivePricingRefresh() {
        pricingGeneration &+= 1
        if pricingGeneration == 0 {
            pricingGeneration = 1
        }
        pricingTask?.cancel()
        pricingTask = nil
        setManagedTask(nil, for: .pricing)
        pricingTriggerOrigin = .none
        restorePricingStateAfterCancellation()
    }

    /// Selects a table sort column (instant pure in-memory re-sort).
    public func selectSortKey(_ key: UsageModelSortKey) {
        guard sortKey != key else { return }
        sortKey = key
    }

    /// Resolves effective unit pricing rates for hover/click progressive disclosure on a model row,
    /// anchored to the model's `latestPricedTimestamp` so historical rows display their exact billed rates.
    public func resolvedPricing(for summary: ModelUsageSummary) -> ResolvedModelPricing? {
        let key = ResolvedPricingCacheKey(
            catalogGeneration: catalogGeneration,
            canonicalFamilyID: summary.canonicalFamilyID,
            displayName: summary.displayName,
            timestampSeconds: summary.latestPricedTimestamp?.timeIntervalSinceReferenceDate
        )
        if let cached = resolvedPricingCache[key] {
            return cached
        }
        let targetTimestamp = summary.latestPricedTimestamp ?? effectiveReferenceDate
        let resolved: ResolvedModelPricing?
        if let prepared = preparedIndex,
           prepared.key.catalogGeneration == catalogGeneration,
           let fastResolved = prepared.index.resolvePricing(
               forFamilyID: summary.canonicalFamilyID,
               at: targetTimestamp
           ) {
            resolved = fastResolved
        } else {
            resolved = catalog.resolvePricing(
                for: summary.canonicalFamilyID,
                displayLabel: summary.displayName,
                at: targetTimestamp
            )
        }
        if resolvedPricingCache.count >= 128 {
            resolvedPricingCache.removeAll(keepingCapacity: true)
        }
        resolvedPricingCache[key] = resolved
        return resolved
    }

    /// O(1) row index lookup in `filteredRequests` when the active query is default `.timeDescending`
    /// with no filters (uses `UsagePreparedIndex.recordIndexByKey`), returning `nil` to signal fallback
    /// when a filter or non-time sort is active.
    public func fastRowIndexInFilteredRequests(for key: TurnKey) -> Int? {
        guard requestQueryState == .synchronized,
              selectedRequestModelFilter == nil,
              requestTimingFilter == .all,
              !navigationMachine.hasActiveScopeFilters,
              searchMachine.appliedQuery.isEmpty,
              requestSortKey == .timeDescending,
              let prepared = preparedIndex,
              prepared.key == activeSnapshotKey,
              let idx = prepared.index.recordIndexByKey[key],
              activeWindowRange.contains(idx) else {
            return nil
        }
        let localIdx = idx - activeWindowRange.lowerBound
        return localIdx < filteredRequests.count ? localIdx : nil
    }

    /// Returns memoized, pre-formatted pure-value row snapshots for `UsageModelsTableSectionView`.
    /// Tracks ONLY `rowDataRevision` (and rebuilds lazily on revision or `l10n.lang` change) without
    /// mutating any `@Observable` property during SwiftUI `body` evaluation.
    public func rowSnapshots(l10n: L10n) -> [UsageModelRowSnapshot] {
        let revision = rowDataRevision
        if let cached = rowSnapshotCache,
           cached.revision == revision,
           cached.language == l10n.lang {
            return cached.rows
        }
        let multiKey = RowSnapshotCacheKey(
            snapshotKey: activeSnapshotKey,
            windowRange: activeWindowRange,
            timeWindowSelection: navigationMachine.timeWindowSelection,
            sortKey: sortKey,
            language: l10n.lang
        )
        if let memoized = rowSnapshotsByKey[multiKey] {
            rowSnapshotCache = (revision: revision, language: l10n.lang, rows: memoized)
            return memoized
        }
        let built = buildRowSnapshots(models: sortedModels, l10n: l10n)
        if rowSnapshotsByKey.count >= Self.maxRowSnapshotCacheEntries {
            rowSnapshotsByKey.removeAll(keepingCapacity: true)
        }
        rowSnapshotsByKey[multiKey] = built
        rowSnapshotCache = (revision: revision, language: l10n.lang, rows: built)
        return built
    }

    /// Returns memoized, pure-value trend chart series for `UsageTrendChartView`.
    /// Recomputes lazily only when `(rowDataRevision, activeOverviewMetric, timeWindowSelection, l10n.lang)` changes.
    public func trendChartSeries(l10n: L10n) -> UsageTrendSeriesSnapshot {
        let revision = rowDataRevision
        let metric = activeOverviewMetric
        let selection = navigationMachine.timeWindowSelection
        if let cached = trendSeriesCache,
           cached.revision == revision,
           cached.metric == metric,
           cached.selection == selection,
           cached.language == l10n.lang {
            return cached.series
        }
        let built = buildTrendChartSeries(
            snapshot: snapshot,
            metric: metric,
            selection: selection,
            referenceDate: effectiveReferenceDate,
            l10n: l10n
        )
        trendSeriesCache = TrendSeriesCacheEntry(
            revision: revision,
            metric: metric,
            selection: selection,
            language: l10n.lang,
            series: built
        )
        return built
    }

    private func buildTrendChartSeries(
        snapshot: UsageAggregateSnapshot,
        metric: UsageOverviewMetric,
        selection: UsageTimeWindowSelection,
        referenceDate: Date,
        l10n: L10n
    ) -> UsageTrendSeriesSnapshot {
        let calendar = Calendar.current
        let useHourly = selection.isHourlyTrend && (!snapshot.hourlyBuckets.isEmpty || snapshot.dailyBuckets.isEmpty)

        struct RawPoint {
            let id: String
            let axisLabel: String
            let tooltipLabel: String
            let requests: Int
            let pricedRequestCount: Int
            let unpricedRequestCount: Int
            let longContextRequestCount: Int
            let isAlert: Bool
            let totalTokens: Int64
            let totalCostUSD: Decimal
            let cacheHitRate: Double?
        }

        var rawPoints: [RawPoint] = []
        if useHourly {
            var byHourKey: [String: HourlyUsageBucket] = [:]
            byHourKey.reserveCapacity(snapshot.hourlyBuckets.count)
            for bucket in snapshot.hourlyBuckets {
                byHourKey[bucket.hourKey] = bucket
            }

            switch selection {
            case .preset(.today):
                let dayStart = calendar.startOfDay(for: referenceDate)
                let comps = calendar.dateComponents([.year, .month, .day], from: dayStart)
                let dayKey = Self.formatCalendarDayKey(
                    year: comps.year ?? 1970,
                    month: comps.month ?? 1,
                    day: comps.day ?? 1
                )
                rawPoints.reserveCapacity(24)
                for hour in 0..<24 {
                    let hh = Self.twoDigitString(hour)
                    let hourKey = "\(dayKey)T\(hh)"
                    let bucket = byHourKey[hourKey]
                    let label = "\(hh):00"
                    rawPoints.append(
                        RawPoint(
                            id: hourKey,
                            axisLabel: label,
                            tooltipLabel: "\(dayKey) \(label)",
                            requests: bucket?.requestCount ?? 0,
                            pricedRequestCount: bucket?.pricedRequestCount ?? 0,
                            unpricedRequestCount: bucket?.unpricedRequestCount ?? 0,
                            longContextRequestCount: bucket?.longContextRequestCount ?? 0,
                            isAlert: bucket?.isAlert ?? false,
                            totalTokens: bucket?.totalTokens ?? 0,
                            totalCostUSD: bucket?.totalCostUSD ?? .zero,
                            cacheHitRate: bucket?.cacheHitRate
                        )
                    )
                }

            case .custom(let customRange):
                let dayCount = max(1, min(customRange.dayCount, 2))
                let startDayDate = customRange.startDate(calendar: calendar) ?? calendar.startOfDay(for: referenceDate)
                rawPoints.reserveCapacity(dayCount * 24)
                for dayOffset in 0..<dayCount {
                    let dayDate = calendar.date(byAdding: .day, value: dayOffset, to: startDayDate)
                        ?? startDayDate.addingTimeInterval(Double(dayOffset) * 86_400)
                    let comps = calendar.dateComponents([.year, .month, .day], from: dayDate)
                    let mo = comps.month ?? 1
                    let d = comps.day ?? 1
                    let dayKey = Self.formatCalendarDayKey(
                        year: comps.year ?? 1970,
                        month: mo,
                        day: d
                    )
                    for hour in 0..<24 {
                        let hh = Self.twoDigitString(hour)
                        let hourKey = "\(dayKey)T\(hh)"
                        let bucket = byHourKey[hourKey]
                        let axisLabel = (dayCount > 1 && hour == 0 && dayOffset > 0)
                            ? "\(Self.twoDigitString(mo))-\(Self.twoDigitString(d))"
                            : "\(hh):00"
                        rawPoints.append(
                            RawPoint(
                                id: hourKey,
                                axisLabel: axisLabel,
                                tooltipLabel: "\(dayKey) \(hh):00",
                                requests: bucket?.requestCount ?? 0,
                                pricedRequestCount: bucket?.pricedRequestCount ?? 0,
                                unpricedRequestCount: bucket?.unpricedRequestCount ?? 0,
                                longContextRequestCount: bucket?.longContextRequestCount ?? 0,
                                isAlert: bucket?.isAlert ?? false,
                                totalTokens: bucket?.totalTokens ?? 0,
                                totalCostUSD: bucket?.totalCostUSD ?? .zero,
                                cacheHitRate: bucket?.cacheHitRate
                            )
                        )
                    }
                }

            default:
                // Rolling 24H ending at the current local hour
                let currentHourStart = calendar.dateInterval(of: .hour, for: referenceDate)?.start ?? referenceDate
                let startHour = calendar.date(byAdding: .hour, value: -23, to: currentHourStart) ?? currentHourStart.addingTimeInterval(-23 * 3_600)
                rawPoints.reserveCapacity(24)
                for offset in 0..<24 {
                    let slotDate = calendar.date(byAdding: .hour, value: offset, to: startHour) ?? startHour.addingTimeInterval(Double(offset) * 3_600)
                    let comps = calendar.dateComponents([.year, .month, .day, .hour], from: slotDate)
                    let y = comps.year ?? 1970
                    let mo = comps.month ?? 1
                    let d = comps.day ?? 1
                    let h = comps.hour ?? 0
                    let dayKey = Self.formatCalendarDayKey(year: y, month: mo, day: d)
                    let hh = Self.twoDigitString(h)
                    let hourKey = "\(dayKey)T\(hh)"
                    let bucket = byHourKey[hourKey]
                    let axisLabel = (h == 0 && offset > 0)
                        ? "\(Self.twoDigitString(mo))-\(Self.twoDigitString(d))"
                        : "\(hh):00"
                    rawPoints.append(
                        RawPoint(
                            id: hourKey,
                            axisLabel: axisLabel,
                            tooltipLabel: "\(dayKey) \(hh):00",
                            requests: bucket?.requestCount ?? 0,
                            pricedRequestCount: bucket?.pricedRequestCount ?? 0,
                            unpricedRequestCount: bucket?.unpricedRequestCount ?? 0,
                            longContextRequestCount: bucket?.longContextRequestCount ?? 0,
                            isAlert: bucket?.isAlert ?? false,
                            totalTokens: bucket?.totalTokens ?? 0,
                            totalCostUSD: bucket?.totalCostUSD ?? .zero,
                            cacheHitRate: bucket?.cacheHitRate
                        )
                    )
                }
            }
        } else {
            var byDayKey: [String: DailyUsageBucket] = [:]
            byDayKey.reserveCapacity(snapshot.dailyBuckets.count)
            for bucket in snapshot.dailyBuckets {
                byDayKey[bucket.dayKey] = bucket
            }

            switch selection {
            case .custom(let customRange):
                let dayCount = max(1, customRange.dayCount)
                let startDay = customRange.startDate(calendar: calendar) ?? calendar.startOfDay(for: referenceDate)
                rawPoints.reserveCapacity(dayCount)
                for offset in 0..<dayCount {
                    let slotDate = calendar.date(byAdding: .day, value: offset, to: startDay)
                        ?? startDay.addingTimeInterval(Double(offset) * 86_400)
                    let comps = calendar.dateComponents([.year, .month, .day], from: slotDate)
                    let y = comps.year ?? 1970
                    let mo = comps.month ?? 1
                    let d = comps.day ?? 1
                    let dayKey = Self.formatCalendarDayKey(year: y, month: mo, day: d)
                    let bucket = byDayKey[dayKey]
                    let axisLabel = "\(Self.twoDigitString(mo))-\(Self.twoDigitString(d))"
                    rawPoints.append(
                        RawPoint(
                            id: dayKey,
                            axisLabel: axisLabel,
                            tooltipLabel: dayKey,
                            requests: bucket?.requestCount ?? 0,
                            pricedRequestCount: bucket?.pricedRequestCount ?? 0,
                            unpricedRequestCount: bucket?.unpricedRequestCount ?? 0,
                            longContextRequestCount: bucket?.longContextRequestCount ?? 0,
                            isAlert: bucket?.isAlert ?? false,
                            totalTokens: bucket?.totalTokens ?? 0,
                            totalCostUSD: bucket?.totalCostUSD ?? .zero,
                            cacheHitRate: bucket?.cacheHitRate
                        )
                    )
                }

            case .preset(let preset) where preset == .days7 || preset == .days14 || preset == .days30:
                let dayCount = switch preset {
                case .days7: 7
                case .days14: 14
                default: 30
                }
                let todayStart = calendar.startOfDay(for: referenceDate)
                let startDay = calendar.date(byAdding: .day, value: -(dayCount - 1), to: todayStart) ?? todayStart
                rawPoints.reserveCapacity(dayCount)
                for offset in 0..<dayCount {
                    let slotDate = calendar.date(byAdding: .day, value: offset, to: startDay) ?? startDay.addingTimeInterval(Double(offset) * 86_400)
                    let comps = calendar.dateComponents([.year, .month, .day], from: slotDate)
                    let y = comps.year ?? 1970
                    let mo = comps.month ?? 1
                    let d = comps.day ?? 1
                    let dayKey = Self.formatCalendarDayKey(year: y, month: mo, day: d)
                    let bucket = byDayKey[dayKey]
                    let axisLabel = "\(Self.twoDigitString(mo))-\(Self.twoDigitString(d))"
                    rawPoints.append(
                        RawPoint(
                            id: dayKey,
                            axisLabel: axisLabel,
                            tooltipLabel: dayKey,
                            requests: bucket?.requestCount ?? 0,
                            pricedRequestCount: bucket?.pricedRequestCount ?? 0,
                            unpricedRequestCount: bucket?.unpricedRequestCount ?? 0,
                            longContextRequestCount: bucket?.longContextRequestCount ?? 0,
                            isAlert: bucket?.isAlert ?? false,
                            totalTokens: bucket?.totalTokens ?? 0,
                            totalCostUSD: bucket?.totalCostUSD ?? .zero,
                            cacheHitRate: bucket?.cacheHitRate
                        )
                    )
                }

            default:
                rawPoints.reserveCapacity(snapshot.dailyBuckets.count)
                for bucket in snapshot.dailyBuckets {
                    let shortLabel = bucket.dayKey.count >= 10
                        ? String(bucket.dayKey.dropFirst(5))
                        : bucket.dayKey
                    rawPoints.append(
                        RawPoint(
                            id: bucket.dayKey,
                            axisLabel: shortLabel,
                            tooltipLabel: bucket.dayKey,
                            requests: bucket.requestCount,
                            pricedRequestCount: bucket.pricedRequestCount,
                            unpricedRequestCount: bucket.unpricedRequestCount,
                            longContextRequestCount: bucket.longContextRequestCount,
                            isAlert: bucket.isAlert,
                            totalTokens: bucket.totalTokens,
                            totalCostUSD: bucket.totalCostUSD,
                            cacheHitRate: bucket.cacheHitRate
                        )
                    )
                }
            }
        }

        var hasAnyData = false
        var hasAlertBuckets = false
        var hasUnpricedBuckets = false
        var rawMax: Double = 0
        var hitRates: [Double?] = []
        if metric == .hitRate {
            hitRates.reserveCapacity(rawPoints.count)
        }

        var points: [UsageTrendPointSnapshot] = []
        points.reserveCapacity(rawPoints.count)

        for pt in rawPoints {
            let hasPointData = pt.requests > 0
            if hasPointData {
                hasAnyData = true
            }
            if pt.isAlert {
                hasAlertBuckets = true
            }
            if pt.unpricedRequestCount > 0 {
                hasUnpricedBuckets = true
            }
            let isCompletelyUnpriced = pt.requests > 0 && pt.pricedRequestCount == 0
            let metricValue: Double
            let formattedPrimary: String
            switch metric {
            case .cost:
                let costVal = max(0.0, Self.decimalToDouble(pt.totalCostUSD))
                metricValue = (costVal.isFinite && !isCompletelyUnpriced) ? costVal : 0.0
                formattedPrimary = isCompletelyUnpriced ? "—" : Self.formatCostUSD(pt.totalCostUSD)
            case .requests:
                metricValue = Double(max(0, pt.requests))
                formattedPrimary = Self.formatExactInteger(Int64(pt.requests))
            case .tokens:
                metricValue = Double(max(0, pt.totalTokens))
                formattedPrimary = Self.formatCCSwitchTokens(pt.totalTokens)
            case .hitRate:
                let rate = hasPointData ? pt.cacheHitRate : nil
                hitRates.append(rate)
                metricValue = rate ?? 0.0
                formattedPrimary = Self.formatCCSwitchHitRate(rate)
            }
            if metricValue > rawMax {
                rawMax = metricValue
            }
            let detailCost = isCompletelyUnpriced ? "—" : Self.formatCostUSD(pt.totalCostUSD)
            let secondary = "\(Self.formatExactInteger(Int64(pt.requests))) \(l10n.usageRequestsShort) · \(detailCost)"
            points.append(
                UsageTrendPointSnapshot(
                    id: pt.id,
                    axisLabel: pt.axisLabel,
                    tooltipLabel: pt.tooltipLabel,
                    value: metricValue,
                    hasData: metric == .hitRate ? (hasPointData && pt.cacheHitRate != nil) : hasPointData,
                    requestCount: pt.requests,
                    pricedRequestCount: pt.pricedRequestCount,
                    unpricedRequestCount: pt.unpricedRequestCount,
                    longContextRequestCount: pt.longContextRequestCount,
                    isAlert: pt.isAlert,
                    formattedValue: formattedPrimary,
                    secondaryDetail: secondary
                )
            )
        }

        let yMin: Double
        let yMax: Double
        let yTickLabels: [String]
        switch metric {
        case .hitRate:
            yMin = Self.hitRateAxisFloor(hitRates)
            yMax = 1.0
            let mid = (yMin + yMax) / 2.0
            yTickLabels = [
                "100%",
                Self.formatCCSwitchHitRate(mid),
                "\(Int((yMin * 100.0).rounded()))%"
            ]
        case .cost:
            yMin = 0.0
            yMax = Self.niceAxisCeiling(rawMax > 0 ? rawMax : 1.0)
            yTickLabels = [
                Self.formatAxisCostTick(yMax),
                Self.formatAxisCostTick(yMax / 2.0),
                "$0"
            ]
        case .requests:
            yMin = 0.0
            let ceilVal = max(1.0, Self.niceAxisCeiling(rawMax > 0 ? rawMax : 4.0))
            yMax = ceilVal
            yTickLabels = [
                Self.formatCCSwitchTokens(Int64(ceilVal.rounded())),
                Self.formatCCSwitchTokens(Int64((ceilVal / 2.0).rounded())),
                "0"
            ]
        case .tokens:
            yMin = 0.0
            let ceilVal = max(1.0, Self.niceAxisCeiling(rawMax > 0 ? rawMax : 1_000.0))
            yMax = ceilVal
            yTickLabels = [
                Self.formatCCSwitchTokens(Int64(ceilVal.rounded())),
                Self.formatCCSwitchTokens(Int64((ceilVal / 2.0).rounded())),
                "0"
            ]
        }

        return UsageTrendSeriesSnapshot(
            points: points,
            yMin: yMin,
            yMax: yMax,
            yTickLabels: yTickLabels,
            isHourly: useHourly,
            metric: metric,
            hasAnyData: hasAnyData,
            hasAlertBuckets: hasAlertBuckets,
            hasUnpricedBuckets: hasUnpricedBuckets
        )
    }

    private nonisolated static func niceAxisCeiling(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 1.0 }
        let exp = floor(log10(value))
        let base = pow(10.0, exp)
        let norm = value / base
        let nice: Double
        if norm <= 1.0 {
            nice = 1.0
        } else if norm <= 1.5 {
            nice = 1.5
        } else if norm <= 2.0 {
            nice = 2.0
        } else if norm <= 3.0 {
            nice = 3.0
        } else if norm <= 5.0 {
            nice = 5.0
        } else if norm <= 8.0 {
            nice = 8.0
        } else {
            nice = 10.0
        }
        return nice * base
    }

    private nonisolated static func formatAxisCostTick(_ usd: Double) -> String {
        if usd <= 0 { return "$0" }
        if usd >= 10 {
            return "$\(formatExactInteger(Int64(usd.rounded())))"
        }
        if usd >= 1 {
            let raw = formatPositiveFixedDecimal(usd, fractionDigits: 1, suffix: "")
            return "$" + trimTrailingDecimalZeros(raw)
        }
        return formatCostUSD(Decimal(usd))
    }

    private nonisolated static func formatCalendarDayKey(year: Int, month: Int, day: Int) -> String {
        let y = min(max(0, year), 9999)
        let yStr: String
        if y >= 1000 { yStr = "\(y)" }
        else if y >= 100 { yStr = "0\(y)" }
        else if y >= 10 { yStr = "00\(y)" }
        else { yStr = "000\(y)" }
        return "\(yStr)-\(twoDigitString(month))-\(twoDigitString(day))"
    }

    private nonisolated static func twoDigitString(_ value: Int) -> String {
        let clamped = min(max(0, value), 99)
        return clamped >= 10 ? "\(clamped)" : "0\(clamped)"
    }

    /// Localized error banner message (only scan failures disrupt the footer error slot;
    /// pricing backoff stays calmly in the pricing status pill so local telemetry remains uninterrupted).
    public func localizedScanErrorBanner(l10n: L10n) -> String? {
        guard let kind = telemetryMachine.errorKind else {
            return nil
        }
        if let detail = lastScanErrorMessage, !detail.isEmpty {
            return "\(l10n.usageScanErrorTitle(kind)) · \(detail)"
        }
        return l10n.usageScanErrorTitle(kind)
    }

    /// Concise status pill label (`models.dev · 2m`, `LiteLLM · 5m`, `Offline`, `Fail-Closed`).
    public func pricingStatusPillText(l10n: L10n) -> String {
        if pricingMachine.backoffReason == .proxyBlockedFailClosed {
            return l10n.usagePricingFailClosed
        }
        switch pricingMachine.baseline {
        case .bundledOnly:
            return l10n.usagePricingOffline
        case .remoteCached(let source, _):
            let sourceName = Self.remoteSourceDisplayName(source)
            if let age = formattedPricingAge(l10n: l10n) {
                return "\(sourceName) · \(age)"
            }
            return sourceName
        }
    }

    /// Detailed tooltip for the pricing status badge.
    public func pricingStatusTooltip(l10n: L10n) -> String {
        if let reason = pricingMachine.backoffReason {
            let reasonText = l10n.usagePricingFailureReason(reason)
            if let detail = lastPricingErrorMessage, !detail.isEmpty {
                return "\(reasonText) — \(detail)"
            }
            return reasonText
        }
        switch pricingMachine.baseline {
        case .bundledOnly:
            return l10n.usagePricingBundledTooltip
        case .remoteCached(let source, let isStale):
            let sourceName = Self.remoteSourceDisplayName(source)
            if isStale {
                return l10n.usagePricingStaleTooltip(source: sourceName)
            }
            return l10n.usagePricingLiveTooltip(source: sourceName, modelCount: catalog.totalModelCount)
        }
    }

    // MARK: - Formatting Helpers (Pure, POSIX Decimal, Monospaced-Safe)

    public nonisolated static func remoteSourceDisplayName(_ source: RemotePricingSource) -> String {
        switch source {
        case .modelsDev:
            return "models.dev"
        case .liteLLM:
            return "LiteLLM"
        }
    }

    public nonisolated static func formatCostUSD(_ cost: Decimal?) -> String {
        guard let cost, !cost.isNaN else {
            return "—"
        }
        if cost <= .zero {
            return "$0.00"
        }
        if cost < usdSubMilliThreshold {
            return "<$0.001"
        }
        var source = cost
        var rounded = Decimal()
        if cost < usdCentThreshold {
            NSDecimalRound(&rounded, &source, 3, .bankers)
            return formatGroupedDecimalUSD(rounded, fractionDigits: 3)
        }
        NSDecimalRound(&rounded, &source, 2, .bankers)
        return formatGroupedDecimalUSD(rounded, fractionDigits: 2)
    }

    public nonisolated static func formatRatePerMillion(_ rate: Decimal) -> String {
        guard !rate.isNaN else { return "—" }
        if rate == .zero {
            return "$0"
        }
        var source = rate
        var rounded = Decimal()
        if rate > .zero && rate < usdTenthDollarThreshold {
            NSDecimalRound(&rounded, &source, 3, .bankers)
            let formatted = formatUngroupedDecimalUSD(rounded, fractionDigits: 3)
            if formatted.hasSuffix("0") {
                return String(formatted.dropLast())
            }
            return formatted
        }
        NSDecimalRound(&rounded, &source, 2, .bankers)
        return formatUngroupedDecimalUSD(rounded, fractionDigits: 2)
    }

    private nonisolated static func formatUngroupedDecimalUSD(_ rounded: Decimal, fractionDigits: Int) -> String {
        var copy = rounded
        let raw = NSDecimalString(&copy, nil)
        let utf8 = raw.utf8
        let isNegative = utf8.first == 0x2D // '-'
        let bodyStart = isNegative ? utf8.index(after: utf8.startIndex) : utf8.startIndex
        let body = utf8[bodyStart...]

        let dotIndex = body.firstIndex(of: 0x2E) // '.'
        let intSlice = dotIndex.map { body[..<$0] } ?? body[...]
        let fracSlice = dotIndex.map { body[body.index(after: $0)...] } ?? body[body.endIndex..<body.endIndex]
        let intCount = intSlice.isEmpty ? 1 : intSlice.count
        let totalBytes = 1 + (isNegative ? 1 : 0) + intCount + 1 + fractionDigits

        return String(unsafeUninitializedCapacity: totalBytes) { buffer in
            var writeIdx = 0
            buffer[writeIdx] = 0x24 // '$'
            writeIdx += 1
            if isNegative {
                buffer[writeIdx] = 0x2D // '-'
                writeIdx += 1
            }
            if intSlice.isEmpty {
                buffer[writeIdx] = 0x30 // '0'
                writeIdx += 1
            } else {
                for byte in intSlice {
                    buffer[writeIdx] = byte
                    writeIdx += 1
                }
            }
            buffer[writeIdx] = 0x2E // '.'
            writeIdx += 1
            var fracWritten = 0
            for byte in fracSlice {
                if fracWritten >= fractionDigits { break }
                buffer[writeIdx] = byte
                writeIdx += 1
                fracWritten += 1
            }
            while fracWritten < fractionDigits {
                buffer[writeIdx] = 0x30 // '0'
                writeIdx += 1
                fracWritten += 1
            }
            return writeIdx
        }
    }

    public nonisolated static func formatCompactTokens(_ count: Int64) -> String {
        let clamped = max(0, count)
        if clamped < 1_000 {
            return "\(clamped)"
        }
        if clamped < 100_000 {
            return formatPositiveFixedDecimal(Double(clamped) / 1_000.0, fractionDigits: 1, suffix: "K")
        }
        if clamped < 1_000_000 {
            let rounded = Int64((Double(clamped) / 1_000.0).rounded(.toNearestOrEven))
            return "\(rounded)K"
        }
        if clamped < 100_000_000 {
            return formatPositiveFixedDecimal(Double(clamped) / 1_000_000.0, fractionDigits: 2, suffix: "M")
        }
        if clamped < 1_000_000_000 {
            return formatPositiveFixedDecimal(Double(clamped) / 1_000_000.0, fractionDigits: 1, suffix: "M")
        }
        return formatPositiveFixedDecimal(Double(clamped) / 1_000_000_000.0, fractionDigits: 2, suffix: "B")
    }

    public nonisolated static func formatExactInteger(_ count: Int64) -> String {
        let clamped = max(0, count)
        if clamped == 0 {
            return "0"
        }
        return formatGroupedUInt64(UInt64(clamped))
    }

    /// Pure-Swift zero-ICU ASCII thousand-separator formatter (`1,234,567`).
    /// Uses inline SmallString storage with zero heap allocation for values up to `999,999,999,999`.
    private nonisolated static func formatGroupedUInt64(_ value: UInt64) -> String {
        var tmp = value
        var digitCount = 0
        while tmp > 0 {
            tmp /= 10
            digitCount += 1
        }
        let byteCount = digitCount + (digitCount - 1) / 3
        return String(unsafeUninitializedCapacity: byteCount) { buffer in
            var remaining = value
            var writeIdx = byteCount
            var groupDigits = 0
            while remaining > 0 {
                if groupDigits == 3 {
                    writeIdx -= 1
                    buffer[writeIdx] = 0x2C // ','
                    groupDigits = 0
                }
                let digit = UInt8(remaining % 10)
                remaining /= 10
                writeIdx -= 1
                buffer[writeIdx] = 0x30 &+ digit // '0' + digit
                groupDigits += 1
            }
            return byteCount
        }
    }

    /// Pure-Swift zero-ICU POSIX USD currency formatter with `,` grouping and exact fixed fractional digits.
    private nonisolated static func formatGroupedDecimalUSD(_ rounded: Decimal, fractionDigits: Int) -> String {
        var copy = rounded
        let raw = NSDecimalString(&copy, nil)
        let utf8 = raw.utf8

        let dotIndex = utf8.firstIndex(of: 0x2E) // '.'
        let intSlice = dotIndex.map { utf8[..<$0] } ?? utf8[...]
        let fracSlice = dotIndex.map { utf8[utf8.index(after: $0)...] } ?? utf8[utf8.endIndex..<utf8.endIndex]

        let hasIntDigits = !intSlice.isEmpty
        let intCount = hasIntDigits ? intSlice.count : 1
        let commaCount = intCount > 3 ? (intCount - 1) / 3 : 0
        let totalBytes = 1 + intCount + commaCount + 1 + fractionDigits

        return String(unsafeUninitializedCapacity: totalBytes) { buffer in
            var writeIdx = 0
            buffer[writeIdx] = 0x24 // '$'
            writeIdx += 1

            if hasIntDigits {
                var digitOffset = 0
                for byte in intSlice {
                    if digitOffset > 0 && (intCount - digitOffset) % 3 == 0 {
                        buffer[writeIdx] = 0x2C // ','
                        writeIdx += 1
                    }
                    buffer[writeIdx] = byte
                    writeIdx += 1
                    digitOffset += 1
                }
            } else {
                buffer[writeIdx] = 0x30 // '0'
                writeIdx += 1
            }

            buffer[writeIdx] = 0x2E // '.'
            writeIdx += 1

            var fracWritten = 0
            for byte in fracSlice {
                if fracWritten >= fractionDigits { break }
                buffer[writeIdx] = byte
                writeIdx += 1
                fracWritten += 1
            }
            while fracWritten < fractionDigits {
                buffer[writeIdx] = 0x30 // '0'
                writeIdx += 1
                fracWritten += 1
            }

            return writeIdx
        }
    }

    public nonisolated static func formatCacheHitRate(_ rate: Double?) -> String {
        guard let rate, rate.isFinite else {
            return "—"
        }
        let clampedPct = min(max(rate * 100.0, 0.0), 100.0)
        return formatPositiveFixedDecimal(clampedPct, fractionDigits: 1, suffix: "%")
    }

    public nonisolated static func formatSpeedNumber(_ tokPerSec: Double?) -> String {
        guard let tokPerSec, tokPerSec.isFinite, tokPerSec > 0 else {
            return "—"
        }
        return formatPositiveFixedDecimal(tokPerSec, fractionDigits: 1, suffix: "")
    }

    public nonisolated static func formatSpeedWithUnit(_ tokPerSec: Double?) -> String {
        guard let tokPerSec, tokPerSec.isFinite, tokPerSec > 0 else {
            return "—"
        }
        return formatPositiveFixedDecimal(tokPerSec, fractionDigits: 1, suffix: " tok/s")
    }

    public nonisolated static func formatLatencyMs(_ ms: Double?) -> String {
        guard let ms, ms.isFinite, ms >= 0 else {
            return "—"
        }
        if ms < 1_000.0 {
            return "\(Int(ms.rounded()))ms"
        }
        return formatPositiveFixedDecimal(ms / 1_000.0, fractionDigits: 2, suffix: "s")
    }

    // MARK: - CC Switch-Aligned Formatters (Pure Swift, Zero ICU)

    /// CC Switch `formatTokensCompact`: exact grouped integer below `10,000` (`2,805`, `1,811`),
    /// 3 significant digits with `K` / `M` / `B` at or above `10,000` (`48.2K`, `153K`, `112M`, `1.25B`).
    public nonisolated static func formatCCSwitchTokens(_ count: Int64) -> String {
        let clamped = max(0, count)
        if clamped < 10_000 {
            return formatExactInteger(clamped)
        }
        let d = Double(clamped)
        let units: [(Double, String)] = [
            (1_000_000_000.0, "B"),
            (1_000_000.0, "M"),
            (1_000.0, "K")
        ]
        for idx in units.indices {
            let (scale, suffix) = units[idx]
            if d >= scale {
                let raw = d / scale
                if raw >= 999.5, idx > 0 {
                    let (bigScale, bigSuffix) = units[idx - 1]
                    return formatThreeSigFigs(d / bigScale) + bigSuffix
                }
                return formatThreeSigFigs(raw) + suffix
            }
        }
        return formatExactInteger(clamped)
    }

    private nonisolated static func formatThreeSigFigs(_ value: Double) -> String {
        let v = max(0.0, value)
        if v >= 99.95 {
            return "\(Int64(v.rounded(.toNearestOrEven)))"
        }
        if v >= 9.995 {
            let raw = formatPositiveFixedDecimal(v, fractionDigits: 1, suffix: "")
            return trimTrailingDecimalZeros(raw)
        }
        let raw = formatPositiveFixedDecimal(v, fractionDigits: 2, suffix: "")
        return trimTrailingDecimalZeros(raw)
    }

    private nonisolated static func trimTrailingDecimalZeros(_ raw: String) -> String {
        guard raw.contains(".") else { return raw }
        var end = raw.endIndex
        while end > raw.startIndex {
            let prev = raw.index(before: end)
            if raw[prev] == "0" {
                end = prev
            } else if raw[prev] == "." {
                end = prev
                break
            } else {
                break
            }
        }
        return String(raw[..<end])
    }

    /// CC Switch `formatHitRatePercent`: `98.2%`; values rounding to `100.0` show `100%`.
    public nonisolated static func formatCCSwitchHitRate(_ rate: Double?) -> String {
        guard let rate, rate.isFinite else {
            return "—"
        }
        let pct = min(max(rate * 100.0, 0.0), 100.0)
        if pct >= 99.95 {
            return "100%"
        }
        return formatPositiveFixedDecimal(pct, fractionDigits: 1, suffix: "%")
    }

    private nonisolated static let maxSafeIntegerSpeedDouble: Double = Double(Int64.max / 2)

    /// CC Switch estimated throughput: `≈60 tok/s` (`>= 1` integer, `< 1` 1 decimal).
    /// Overflow-safe: rejects non-finite or extreme values (`>= Int64.max / 2`) without trapping.
    public nonisolated static func formatCCSwitchEstimatedSpeed(_ tps: Double?) -> String {
        guard let tps, tps.isFinite, tps > 0, tps < maxSafeIntegerSpeedDouble else {
            return "—"
        }
        if tps >= 1.0 {
            let rounded = Int64(tps.rounded(.toNearestOrEven))
            return "≈\(formatExactInteger(rounded)) tok/s"
        }
        if tps < 0.05 {
            return "≈<0.1 tok/s"
        }
        return "≈" + formatPositiveFixedDecimal(tps, fractionDigits: 1, suffix: " tok/s")
    }

    /// CC Switch estimated latency/first-token in seconds: `≈8.5s`, `≈30.4s`.
    public nonisolated static func formatCCSwitchSeconds(_ ms: Double?) -> String {
        guard let ms, ms.isFinite, ms >= 0 else {
            return "—"
        }
        return "≈" + formatPositiveFixedDecimal(ms / 1_000.0, fractionDigits: 1, suffix: "s")
    }

    /// Exact native protobuf duration in seconds (zero fake `≈`): `5.0s`, `43.2s`.
    public nonisolated static func formatExactSeconds(_ ms: Double?) -> String {
        guard let ms, ms.isFinite, ms >= 0 else {
            return "—"
        }
        return formatPositiveFixedDecimal(ms / 1_000.0, fractionDigits: 1, suffix: "s")
    }

    /// Compact exact throughput without `≈`: `145 tok/s` (`>= 1` integer, `< 1` 1 decimal).
    /// Overflow-safe: rejects `>= Int64.max / 2` without trapping.
    public nonisolated static func formatExactSpeedInteger(_ tps: Double?) -> String {
        guard let tps, tps.isFinite, tps > 0, tps < maxSafeIntegerSpeedDouble else {
            return "—"
        }
        if tps >= 1.0 {
            let rounded = Int64(tps.rounded(.toNearestOrEven))
            return "\(formatExactInteger(rounded)) tok/s"
        }
        if tps < 0.05 {
            return "<0.1 tok/s"
        }
        return formatPositiveFixedDecimal(tps, fractionDigits: 1, suffix: " tok/s")
    }

    /// Compact conserved E2E fallback throughput with localized suffix (`29/s 含首字` / `29/s E2E`).
    /// Uses compact `/s` unit so the semantic badge never truncates in narrow table columns.
    public nonisolated static func formatBufferedE2ESpeed(_ tps: Double?, suffix: String = "E2E") -> String {
        guard let tps, tps.isFinite, tps > 0, tps < maxSafeIntegerSpeedDouble else {
            return "—"
        }
        if tps >= 1.0 {
            let rounded = Int64(tps.rounded(.toNearestOrEven))
            return "\(formatExactInteger(rounded))/s \(suffix)"
        }
        if tps < 0.05 {
            return "<0.1/s \(suffix)"
        }
        return formatPositiveFixedDecimal(tps, fractionDigits: 1, suffix: "/s ") + suffix
    }

    /// H-PATE v2 Scheme A primary request-row speed text (zero blank holes on native-timed rows).
    public nonisolated static func formatPrimaryRequestSpeed(_ record: UsageRequestRecord, l10n: L10n? = nil) -> String {
        switch record.speedMeasurementKind {
        case .exactDecode:
            return formatExactSpeedInteger(record.decodeTokensPerSecond)
        case .bufferedE2E:
            let suffix = l10n?.usageSpeedBufferedSuffix ?? "E2E"
            return formatBufferedE2ESpeed(record.e2eTokensPerSecond, suffix: suffix)
        case .unmeasured:
            return "—"
        }
    }

    /// H-PATE v2 primary model-row speed text: pure weighted decode speed, falling back to conserved E2E only
    /// when every turn for the model was server-buffered or stalled.
    public nonisolated static func formatModelPrimarySpeed(_ model: ModelUsageSummary, l10n: L10n? = nil) -> String {
        if let decode = model.decodeTokensPerSecond {
            return formatExactSpeedInteger(decode)
        }
        if let e2e = model.e2eTokensPerSecond {
            let suffix = l10n?.usageSpeedBufferedSuffix ?? "E2E"
            return formatBufferedE2ESpeed(e2e, suffix: suffix)
        }
        return "—"
    }

    /// Tooltip explaining the exact physical basis of a request row's displayed speed.
    public nonisolated static func speedTooltip(for record: UsageRequestRecord, l10n: L10n) -> String {
        switch record.speedMeasurementKind {
        case .exactDecode:
            return l10n.usageSpeedTooltipExactDecode
        case .bufferedE2E:
            return l10n.usageSpeedTooltipBufferedE2E(record.speedExclusionReason)
        case .unmeasured:
            if let reason = record.speedExclusionReason {
                return l10n.usageSpeedExclusionDetail(reason, hasE2EFallback: false)
            }
            return l10n.usageSpeedExclusionDetail(.noNativeTiming, hasE2EFallback: false)
        }
    }

    /// CC Switch `hitRateAxisFloor`: zooms the cache-hit-rate Y-axis floor to 5% increments
    /// when all data points sit well above 50% so 95%–99% variance remains readable.
    public nonisolated static func hitRateAxisFloor(_ rates: [Double?]) -> Double {
        var minRate: Double?
        for rate in rates {
            guard let r = rate, r.isFinite else { continue }
            if let current = minRate {
                if r < current { minRate = r }
            } else {
                minRate = r
            }
        }
        guard let minVal = minRate else { return 0.0 }
        let padded = minVal - max((1.0 - minVal) / 2.0, 0.02)
        let stepped = floor(padded * 20.0 + 1e-9) / 20.0
        return stepped < 0.5 ? 0.0 : min(stepped, 0.95)
    }

    // MARK: - Usage P1 FinOps, Scatter & Session Formatters (Pure Swift, Zero ICU)

    /// Formats a signed USD amount for FinOps & workspace columns.
    /// Fails closed to `"—"` when `hasPricedData == false` or `value` is `nil`/NaN.
    public nonisolated static func formatSignedCostUSD(
        _ value: Decimal?,
        hasPricedData: Bool,
        includeNegativeSign: Bool = true
    ) -> String {
        guard hasPricedData, let value, !value.isNaN else {
            return "—"
        }
        if value == .zero {
            return "$0"
        }
        let isNegative = value < .zero
        let magnitude = isNegative ? -value : value
        let formattedMag = formatCostUSD(magnitude)
        if isNegative && includeNegativeSign {
            return "-\(formattedMag)"
        }
        return formattedMag
    }

    /// Formats a non-negative USD cost that shows `"$0"` when zero and `"—"` when unpriced.
    public nonisolated static func formatCompactDollarOrZero(_ value: Decimal, hasPricedData: Bool) -> String {
        guard hasPricedData, !value.isNaN else {
            return "—"
        }
        if value <= .zero {
            return "$0"
        }
        return formatCostUSD(value)
    }

    /// Formats a session subagent amplification ratio (`2.4×`), or `"—"` when unavailable.
    public nonisolated static func formatAmplification(_ ratio: Double?) -> String {
        guard let ratio, ratio.isFinite, ratio > 0 else {
            return "—"
        }
        return formatPositiveFixedDecimal(ratio, fractionDigits: 1, suffix: "×")
    }

    /// Formats a ratio `0.0...1.0` as an integer percentage (`31%`, `6%`), or `"—"` when nil.
    public nonisolated static func formatWholePercent(_ ratio: Double?) -> String {
        guard let ratio, ratio.isFinite else {
            return "—"
        }
        let pct = Int64(min(max(ratio * 100.0, 0.0), 100.0).rounded(.toNearestOrEven))
        return "\(pct)%"
    }

    /// Formats a decade power of 10 token tick (`10K`, `100K`, `1M`, `10M`).
    public nonisolated static func formatLogTokenTick(_ power10: Int) -> String {
        switch power10 {
        case ..<0: return "0"
        case 0: return "1"
        case 1: return "10"
        case 2: return "100"
        case 3: return "1K"
        case 4: return "10K"
        case 5: return "100K"
        case 6: return "1M"
        case 7: return "10M"
        case 8: return "100M"
        case 9: return "1B"
        default: return "10^\(power10)"
        }
    }

    /// Formats a decade power of 10 USD tick (`$0.001`, `$0.01`, `$0.1`, `$1`, `$10`).
    public nonisolated static func formatLogDollarTick(_ power10: Int) -> String {
        switch power10 {
        case -4: return "$0.0001"
        case -3: return "$0.001"
        case -2: return "$0.01"
        case -1: return "$0.1"
        case 0: return "$1"
        case 1: return "$10"
        case 2: return "$100"
        case 3: return "$1K"
        case 4: return "$10K"
        default:
            if power10 < -4 { return "<$0.0001" }
            return "$10^\(power10)"
        }
    }

    /// Formats an iso-cost reference label such as `"$0.1/1M"`, `"$3/1M"`, `"$100/1M"`.
    public nonisolated static func formatIsoCostLabel(_ ratePerMillion: Double) -> String {
        if ratePerMillion < 1.0 {
            return "$" + formatPositiveFixedDecimal(ratePerMillion, fractionDigits: 1, suffix: "/1M")
        }
        let rounded = Int64(ratePerMillion.rounded(.toNearestOrEven))
        return "$\(rounded)/1M"
    }

    /// Formats a blended $/1M rate for the scatter readout bar (`$2.84/1M`).
    public nonisolated static func formatBlendedRatePerMillion(_ usdPerMillion: Double?) -> String {
        guard let rate = usdPerMillion, rate.isFinite, rate >= 0 else {
            return "—"
        }
        if rate == 0 { return "$0/1M" }
        if rate < 0.1 {
            return "$" + formatPositiveFixedDecimal(rate, fractionDigits: 2, suffix: "/1M")
        }
        if rate < 10.0 {
            return "$" + formatPositiveFixedDecimal(rate, fractionDigits: 2, suffix: "/1M")
        }
        return "$" + formatPositiveFixedDecimal(rate, fractionDigits: 1, suffix: "/1M")
    }

    /// Formats relative session recency (`2 小时前` / `2h ago`) without ICU formatters.
    public nonisolated static func formatRelativeSessionTime(
        _ date: Date?,
        referenceDate: Date,
        l10n: L10n
    ) -> String {
        guard let date else { return "—" }
        let delta = max(0, referenceDate.timeIntervalSince(date))
        let minutes = Int(delta / 60)
        if minutes < 1 { return l10n.usageRelativeJustNow }
        if minutes < 60 { return l10n.usageRelativeMinutesAgo(minutes) }
        let hours = minutes / 60
        if hours < 24 { return l10n.usageRelativeHoursAgo(hours) }
        return l10n.usageRelativeDaysAgo(hours / 24)
    }

    /// Pure-Swift zero-ObjC / zero-ICU positive fixed-decimal formatter (1 or 2 fractional digits).
    /// Matches POSIX `printf` `.toNearestOrEven` rounding with inline SmallString storage.
    private nonisolated static func formatPositiveFixedDecimal(
        _ value: Double,
        fractionDigits: Int,
        suffix: StaticString
    ) -> String {
        let clamped = max(0.0, value)
        let scale: Double = fractionDigits == 1 ? 10.0 : 100.0
        let scaledDouble = (clamped * scale).rounded(.toNearestOrEven)
        guard scaledDouble.isFinite, scaledDouble < Double(UInt64.max / 2) else {
            return String(format: fractionDigits == 1 ? "%.1f%s" : "%.2f%s", locale: posixLocale, clamped, suffix.utf8Start)
        }
        let scaledInt = UInt64(scaledDouble)
        let divisor: UInt64 = fractionDigits == 1 ? 10 : 100
        let intPart = scaledInt / divisor
        let fracPart = scaledInt % divisor

        var intDigits = 1
        var tmp = intPart / 10
        while tmp > 0 {
            intDigits += 1
            tmp /= 10
        }

        let suffixCount = suffix.utf8CodeUnitCount
        let totalBytes = intDigits + 1 + fractionDigits + suffixCount
        return String(unsafeUninitializedCapacity: totalBytes) { buf in
            var remaining = intPart
            var writeIdx = intDigits
            repeat {
                writeIdx -= 1
                buf[writeIdx] = 0x30 &+ UInt8(remaining % 10)
                remaining /= 10
            } while remaining > 0

            var cursor = intDigits
            buf[cursor] = 0x2E // '.'
            cursor += 1

            if fractionDigits == 1 {
                buf[cursor] = 0x30 &+ UInt8(fracPart)
                cursor += 1
            } else {
                buf[cursor] = 0x30 &+ UInt8(fracPart / 10)
                buf[cursor + 1] = 0x30 &+ UInt8(fracPart % 10)
                cursor += 2
            }

            if suffixCount > 0 {
                let start = suffix.utf8Start
                for i in 0..<suffixCount {
                    buf[cursor + i] = start[i]
                }
                cursor += suffixCount
            }
            return cursor
        }
    }

    private nonisolated static let minSafePosixEpochSeconds: Double = -62_135_596_800.0 // 0001-01-01T00:00:00Z
    private nonisolated static let maxSafePosixEpochSeconds: Double = 253_402_300_799.0 // 9999-12-31T23:59:59Z

    /// Extracts local POSIX `(tm_year, tm_yday)` once per reference date for zero-ICU row time formatting.
    public nonisolated static func localYearAndDay(for date: Date) -> (year: Int32, yearDay: Int32) {
        let floored = floor(date.timeIntervalSince1970)
        guard floored.isFinite,
              floored >= minSafePosixEpochSeconds,
              floored <= maxSafePosixEpochSeconds else {
            return (70, 0)
        }
        var epochSec = time_t(floored)
        var localTm = tm()
        guard localtime_r(&epochSec, &localTm) != nil else {
            return (70, 0)
        }
        return (localTm.tm_year, localTm.tm_yday)
    }

    /// Pure-POSIX zero-ICU local row timestamp (`HH:mm:ss` when same local calendar day, else `MM-dd HH:mm`).
    /// Eliminates `Calendar.current` CFCalendar locks during NSTableView reloads and 120fps scrolling.
    public nonisolated static func formatLocalRequestRowTime(
        _ date: Date?,
        referenceYear: Int32,
        referenceYearDay: Int32
    ) -> String {
        guard let date else { return "—" }
        let floored = floor(date.timeIntervalSince1970)
        guard floored.isFinite,
              floored >= minSafePosixEpochSeconds,
              floored <= maxSafePosixEpochSeconds else {
            return "—"
        }
        var epochSec = time_t(floored)
        var localTm = tm()
        guard localtime_r(&epochSec, &localTm) != nil else {
            return "—"
        }
        let sameDay = localTm.tm_year == referenceYear && localTm.tm_yday == referenceYearDay
        let hh = clampTwoDigits(Int(localTm.tm_hour))
        let mm = clampTwoDigits(Int(localTm.tm_min))

        if sameDay {
            let ss = clampTwoDigits(Int(localTm.tm_sec))
            return String(unsafeUninitializedCapacity: 8) { buf in
                writeTwoDigits(hh, into: buf, at: 0)
                buf[2] = 0x3A // ':'
                writeTwoDigits(mm, into: buf, at: 3)
                buf[5] = 0x3A // ':'
                writeTwoDigits(ss, into: buf, at: 6)
                return 8
            }
        } else {
            let mo = clampTwoDigits(Int(localTm.tm_mon) + 1)
            let dd = clampTwoDigits(Int(localTm.tm_mday))
            return String(unsafeUninitializedCapacity: 11) { buf in
                writeTwoDigits(mo, into: buf, at: 0)
                buf[2] = 0x2D // '-'
                writeTwoDigits(dd, into: buf, at: 3)
                buf[5] = 0x20 // ' '
                writeTwoDigits(hh, into: buf, at: 6)
                buf[8] = 0x3A // ':'
                writeTwoDigits(mm, into: buf, at: 9)
                return 11
            }
        }
    }

    public nonisolated static func formatDetailedCostUSD(_ cost: Decimal?) -> String {
        guard let cost, !cost.isNaN else {
            return "—"
        }
        if cost <= .zero {
            return "$0.0000"
        }
        if cost < usdSubTenthMilliThreshold {
            return "<$0.0001"
        }
        var source = cost
        var rounded = Decimal()
        NSDecimalRound(&rounded, &source, 4, .bankers)
        return formatGroupedDecimalUSD(rounded, fractionDigits: 4)
    }

    /// Pure-Swift zero-ICU compact row timestamp (`HH:mm:ss` when same local calendar day as `referenceDate`,
    /// otherwise `MM-dd HH:mm`). Zero ICU formatter allocations.
    public nonisolated static func formatRequestRowTime(
        _ date: Date?,
        referenceDate: Date,
        calendar: Calendar = .current
    ) -> String {
        guard let date else { return "—" }
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let refComps = calendar.dateComponents([.year, .month, .day], from: referenceDate)
        let sameDay = comps.year == refComps.year && comps.month == refComps.month && comps.day == refComps.day
        let hh = clampTwoDigits(comps.hour ?? 0)
        let mm = clampTwoDigits(comps.minute ?? 0)

        if sameDay {
            let ss = clampTwoDigits(comps.second ?? 0)
            return String(unsafeUninitializedCapacity: 8) { buf in
                writeTwoDigits(hh, into: buf, at: 0)
                buf[2] = 0x3A // ':'
                writeTwoDigits(mm, into: buf, at: 3)
                buf[5] = 0x3A // ':'
                writeTwoDigits(ss, into: buf, at: 6)
                return 8
            }
        } else {
            let mo = clampTwoDigits(comps.month ?? 1)
            let dd = clampTwoDigits(comps.day ?? 1)
            return String(unsafeUninitializedCapacity: 11) { buf in
                writeTwoDigits(mo, into: buf, at: 0)
                buf[2] = 0x2D // '-'
                writeTwoDigits(dd, into: buf, at: 3)
                buf[5] = 0x20 // ' '
                writeTwoDigits(hh, into: buf, at: 6)
                buf[8] = 0x3A // ':'
                writeTwoDigits(mm, into: buf, at: 9)
                return 11
            }
        }
    }

    /// Pure-Swift zero-ICU full local timestamp (`yyyy-MM-dd HH:mm:ss`). Zero ICU formatter allocations.
    public nonisolated static func formatRequestFullTime(
        _ date: Date?,
        calendar: Calendar = .current
    ) -> String {
        guard let date else { return "—" }
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = min(max(0, comps.year ?? 1970), 9999)
        let mo = clampTwoDigits(comps.month ?? 1)
        let dd = clampTwoDigits(comps.day ?? 1)
        let hh = clampTwoDigits(comps.hour ?? 0)
        let mm = clampTwoDigits(comps.minute ?? 0)
        let ss = clampTwoDigits(comps.second ?? 0)
        return String(unsafeUninitializedCapacity: 19) { buf in
            buf[0] = 0x30 &+ UInt8((year / 1000) % 10)
            buf[1] = 0x30 &+ UInt8((year / 100) % 10)
            buf[2] = 0x30 &+ UInt8((year / 10) % 10)
            buf[3] = 0x30 &+ UInt8(year % 10)
            buf[4] = 0x2D // '-'
            writeTwoDigits(mo, into: buf, at: 5)
            buf[7] = 0x2D // '-'
            writeTwoDigits(dd, into: buf, at: 8)
            buf[10] = 0x20 // ' '
            writeTwoDigits(hh, into: buf, at: 11)
            buf[13] = 0x3A // ':'
            writeTwoDigits(mm, into: buf, at: 14)
            buf[16] = 0x3A // ':'
            writeTwoDigits(ss, into: buf, at: 17)
            return 19
        }
    }

    public nonisolated static func formatRequestSummaryText(_ record: UsageRequestRecord) -> String {
        let time = formatRequestFullTime(record.timestamp)
        let speed = formatPrimaryRequestSpeed(record)
        let ttft = formatLatencyMs(record.ttftMs.map(Double.init))
        let tokens = formatExactInteger(record.totalTokens)
        let cost = formatDetailedCostUSD(record.totalCostUSD)
        return "\(time) | \(record.displayName) (#\(record.turnKey.stepIndex)) | \(speed) | TTFT \(ttft) | Tokens \(tokens) (in \(formatExactInteger(record.inputTokens)) / out \(formatExactInteger(record.outputTokens)) / cacheR \(formatExactInteger(record.cacheReadTokens))) | Cost \(cost)"
    }

    public nonisolated static func formatRequestJSON(_ record: UsageRequestRecord) -> String {
        let timestampJSON: String = record.timestamp.map { "\"\(UsageExporter.formatISO8601UTC($0))\"" } ?? "null"
        let decodeStr = record.decodeTokensPerSecond
            .flatMap { $0.isFinite ? String(format: "%.2f", locale: posixLocale, $0) : nil } ?? "null"
        let e2eStr = record.e2eTokensPerSecond
            .flatMap { $0.isFinite ? String(format: "%.2f", locale: posixLocale, $0) : nil } ?? "null"
        let exclusionStr = record.speedExclusionReason.map { "\"\($0.rawValue)\"" } ?? "null"
        let ttftStr = record.ttftMs.map(String.init) ?? "null"
        let streamStr = record.streamingMs.map(String.init) ?? "null"
        let totalDurStr = record.totalDurationMs.map(String.init) ?? "null"
        let thinkingStr = record.thinkingTokens.map(String.init) ?? "null"
        let costStr: String = {
            guard var usd = record.totalCostUSD, !usd.isNaN else { return "null" }
            return NSDecimalString(&usd, nil)
        }()
        let responseStr = record.responseID.map { "\"\(escapeJSONString($0))\"" } ?? "null"
        return """
        {
          "conversationID": "\(escapeJSONString(record.turnKey.conversationID))",
          "stepIndex": \(record.turnKey.stepIndex),
          "responseID": \(responseStr),
          "timestamp": \(timestampJSON),
          "model": "\(escapeJSONString(record.rawModelID))",
          "displayName": "\(escapeJSONString(record.displayName))",
          "source": "\(record.source.rawValue)",
          "inputTokens": \(record.inputTokens),
          "outputTokens": \(record.outputTokens),
          "thinkingTokens": \(thinkingStr),
          "cacheReadTokens": \(record.cacheReadTokens),
          "cacheWriteTokens": \(record.cacheWriteTokens),
          "totalTokens": \(record.totalTokens),
          "decodeTokensPerSecond": \(decodeStr),
          "e2eTokensPerSecond": \(e2eStr),
          "speedMeasurementKind": "\(record.speedMeasurementKind.rawValue)",
          "speedExclusionReason": \(exclusionStr),
          "ttftMs": \(ttftStr),
          "streamingMs": \(streamStr),
          "totalDurationMs": \(totalDurStr),
          "totalCostUSD": \(costStr)
        }
        """
    }

    private nonisolated static func clampTwoDigits(_ value: Int) -> UInt8 {
        UInt8(min(max(0, value), 99))
    }

    private nonisolated static func writeTwoDigits(
        _ value: UInt8,
        into buffer: UnsafeMutableBufferPointer<UInt8>,
        at index: Int
    ) {
        buffer[index] = 0x30 &+ (value / 10)
        buffer[index + 1] = 0x30 &+ (value % 10)
    }

    private nonisolated static func escapeJSONString(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for ch in raw {
            switch ch {
            case "\\": out.append("\\\\")
            case "\"": out.append("\\\"")
            case "\n": out.append("\\n")
            case "\r": out.append("\\r")
            case "\t": out.append("\\t")
            default: out.append(ch)
            }
        }
        return out
    }

    // MARK: - Private Orchestration

    private func beginHydration(initialIntent: PendingActivationIntent) {
        activationState = .hydrating(pendingIntent: initialIntent)
        hydrationTask?.cancel()
        let referenceDate = effectiveReferenceDate
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.hydrationTask = nil
                self.setManagedTask(nil, for: .hydration)
            }
            let cached = await self.pricingService.loadCachedState(now: referenceDate)
            guard !Task.isCancelled else { return }
            self.completeHydration(
                catalog: cached.catalog,
                source: cached.source,
                isStale: cached.isStale,
                refreshedAt: cached.lastRefreshedAt
            )
        }
        hydrationTask = task
        setManagedTask(task, for: .hydration)
    }

    private func completeHydration(
        catalog hydratedCatalog: PricingCatalog,
        source: RemotePricingSource?,
        isStale: Bool,
        refreshedAt: Date?
    ) {
        let pendingIntent: PendingActivationIntent
        switch activationState {
        case .hydrating(let intent):
            pendingIntent = intent
        case .dormant:
            pendingIntent = .automatic
        case .active:
            return
        }

        hydrationTask = nil
        activationState = .active
        applyHydratedPricing(
            catalog: hydratedCatalog,
            source: source,
            isStale: isStale,
            refreshedAt: refreshedAt
        )

        switch pendingIntent {
        case .automatic:
            requestScan(origin: .automatic)
            requestAutoPricingRefresh()
        case .manualRescan:
            requestScan(origin: .manual)
        case .manualRefreshPrices:
            executeManualRefreshPrices()
        case .manualRescanAndAutoPricing:
            requestScan(origin: .manual)
            requestAutoPricingRefresh()
        case .autoScanAndManualRefreshPrices:
            requestScan(origin: .automatic)
            executeManualRefreshPrices()
        case .manualRescanAndManualRefreshPrices:
            requestScan(origin: .manual)
            executeManualRefreshPrices()
        }
    }

    private func executeManualRefreshPrices() {
        backoffTask?.cancel()
        backoffTask = nil
        setManagedTask(nil, for: .backoff)
        backoffUntil = nil
        pricingTriggerOrigin = .manual

        let effect = pricingMachine.transition(event: .forceRefreshRequested)
        if case .fetchRemote(let force) = effect {
            launchPricingRefreshTask(force: force)
        }
    }

    private func applyHydratedPricing(
        catalog hydratedCatalog: PricingCatalog,
        source: RemotePricingSource?,
        isStale: Bool,
        refreshedAt: Date?
    ) {
        // Never overwrite a newer live refresh if one already succeeded.
        guard !pricingMachine.baseline.isRemoteCached else { return }
        let catalogChanged = self.catalog != hydratedCatalog
        self.catalog = hydratedCatalog
        self.lastPricingRefreshedAt = refreshedAt
        if let source {
            _ = pricingMachine.transition(event: .hydratedFromDisk(source: source, isStale: isStale))
        }
        self.pricingTierReport = PricingTierAttemptReport.forHydratedCache(source: source, isStale: isStale)
        if catalogChanged {
            self.catalogGeneration &+= 1
            invalidatePricingDerivedCaches()
            if !rawTurns.isEmpty {
                rebuildPreparedIndexAndApply()
            } else {
                bumpRowDataRevision()
            }
        } else {
            bumpRowDataRevision()
        }
    }

    private func reconcileBackoffAndTTL(now: Date) {
        if let until = backoffUntil, now >= until {
            backoffTask?.cancel()
            backoffTask = nil
            setManagedTask(nil, for: .backoff)
            backoffUntil = nil
            _ = pricingMachine.transition(event: .backoffElapsed)
        }
        if let lastRefreshed = lastPricingRefreshedAt,
           now.timeIntervalSince(lastRefreshed) >= pricingService.ttl {
            _ = pricingMachine.transition(event: .cacheExpired)
        }
    }

    private func requestScan(origin: UsageTriggerOrigin) {
        if origin == .manual {
            scanTriggerOrigin = .manual
        } else if scanTriggerOrigin == .none {
            scanTriggerOrigin = .automatic
        }

        let effect = telemetryMachine.transition(event: .scanRequested)
        if effect == .startScan {
            launchScanTask()
        }
    }

    private func requestAutoPricingRefresh() {
        reconcileBackoffAndTTL(now: effectiveReferenceDate)
        if pricingTriggerOrigin == .none {
            pricingTriggerOrigin = .automatic
        }
        let effect = pricingMachine.transition(event: .autoRefreshRequested)
        if case .fetchRemote(let force) = effect {
            launchPricingRefreshTask(force: force)
        } else if pricingTriggerOrigin == .automatic && !pricingMachine.isRefreshing {
            pricingTriggerOrigin = .none
        }
    }

    private func launchScanTask(forcedScope: UsageCollectionScope? = nil) {
        nextScanTaskID &+= 1
        if nextScanTaskID == 0 {
            nextScanTaskID = 1
        }
        scanGeneration &+= 1
        if scanGeneration == 0 {
            scanGeneration = 1
        }
        let gen = scanGeneration
        activeScanTaskID = nextScanTaskID
        let referenceDate = effectiveReferenceDate
        let timeoutSeconds = scanTimeoutSeconds
        let collectorRef = collector
        let overrideCollect = collectOverride
        let scanScope: UsageCollectionScope = {
            if let forcedScope {
                return forcedScope
            }
            if enableIO && rawTurns.isEmpty && lastCollectionResult == nil {
                return .recentPriority(windowSeconds: Self.coldStartRecentWindowSeconds)
            }
            return .full
        }()

        scanTask?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.scanGeneration == gen {
                    self.scanTask = nil
                    self.setManagedTask(nil, for: .scan)
                }
            }
            do {
                let result = try await Self.runWithTimeout(
                    seconds: timeoutSeconds,
                    timeoutError: .scanTimedOut(seconds: timeoutSeconds)
                ) {
                    if let overrideCollect {
                        return try await overrideCollect(referenceDate)
                    }
                    return try await collectorRef.collect(now: referenceDate, scope: scanScope)
                }
                guard self.scanGeneration == gen else { return }
                guard !Task.isCancelled else {
                    self.activeScanTaskID = 0
                    self.scanTriggerOrigin = .none
                    self.restoreTelemetryStateAfterCancellation()
                    return
                }
                self.handleScanSucceeded(result, completedScope: scanScope)
            } catch is CancellationError {
                guard self.scanGeneration == gen else { return }
                self.activeScanTaskID = 0
                self.scanTriggerOrigin = .none
                self.restoreTelemetryStateAfterCancellation()
            } catch {
                guard self.scanGeneration == gen else { return }
                if Task.isCancelled {
                    self.activeScanTaskID = 0
                    self.scanTriggerOrigin = .none
                    self.restoreTelemetryStateAfterCancellation()
                    return
                }
                self.handleScanFailed(error)
            }
        }
        scanTask = task
        setManagedTask(task, for: .scan)
    }

    private func restoreTelemetryStateAfterCancellation() {
        if case .scanning(let previous, _) = telemetryMachine.state {
            switch previous {
            case .none:
                telemetryMachine = UsageTelemetryMachine(initialState: .idle)
            case .empty, .populated:
                telemetryMachine = UsageTelemetryMachine(initialState: .ready(presence: previous))
            }
            syncPermissionRecheckMonitoring()
            syncAutoRefreshLoop()
        }
    }

    private func handleScanSucceeded(
        _ result: UsageCollectionResult,
        completedScope: UsageCollectionScope = .full
    ) {
        activeScanTaskID = 0
        hasLoggedPermissionDenied = false
        let shouldIgnorePartialOverwrite = result.isPartialHydration
            && !rawTurns.isEmpty
            && (lastCollectionResult?.isPartialHydration == false)

        if !shouldIgnorePartialOverwrite {
            lastCollectionResult = result
            lastScanErrorMessage = nil
            lastSyncedAt = result.collectedAt
            if !result.turns.isEmpty {
                lastValidSnapshotAt = result.collectedAt
            }

            let currentKey = currentPreparedCacheKey
            // Evaluate turn content equality INDEPENDENTLY of `preparedIndex?.key == currentKey`
            // so an overlapping 100%-cache-hit auto-refresh or manual click NEVER cancels and restarts
            // an already running background index rebuild (eliminating the 5s refresh livelock).
            let metadataUnchanged = (result.conversationMetadata == rawConversationMetadata)
            let contentUnchanged: Bool = {
                guard metadataUnchanged else { return false }
                if let rev = result.contentRevision,
                   let lastRev = lastHandledContentRevision,
                   rev == lastRev,
                   result.turns.count == rawTurns.count {
                    return true
                }
                guard result.scannedDatabases == 0,
                      result.scannedTranscripts == 0,
                      result.turns.count == rawTurns.count else {
                    return false
                }
                return result.turns == rawTurns
            }()

            if contentUnchanged {
                if let prepared = preparedIndex, prepared.key == currentKey {
                    // 100% cache hit with identical turns & ready index: check exact O(log N) window boundaries.
                    let liveCounts = prepared.index.windowCounts(now: result.collectedAt)
                    if let cached = precomputedRanges,
                       cached.key == currentKey,
                       cached.bundle.windowCounts == liveCounts {
                        // Check non-precomputed selections (.today / .days14 / .custom) boundary as well.
                        let activeSelection = navigationMachine.timeWindowSelection
                        if activeSelection.preset?.directTimeRange == nil {
                            let liveRange = prepared.index.windowRange(for: activeSelection, now: result.collectedAt)
                            let cachedEntry = windowSelectionSnapshotCache[activeSelection]
                            if cachedEntry?.key != currentKey
                                || cachedEntry?.windowRange != liveRange
                                || activeWindowRange != liveRange
                                || activeTimeWindowSelection != activeSelection {
                                commitSelectionFromPreparedIndex(
                                    index: prepared.index,
                                    cacheKey: currentKey,
                                    selection: activeSelection,
                                    now: result.collectedAt
                                )
                            }
                        }
                    } else {
                        reslicePreparedIndexAndApply(
                            index: prepared.index,
                            cacheKey: currentKey,
                            liveCounts: liveCounts,
                            now: result.collectedAt,
                            upTo: .days30,
                            isInteractive: false
                        )
                    }
                } else if aggregationTask != nil && inFlightRebuildKey == currentKey {
                    // Identical turns & catalog are ALREADY rebuilding in the background — let it finish!
                } else if !rawTurns.isEmpty {
                    rebuildPreparedIndexAndApply(now: result.collectedAt)
                }
            } else {
                let oldTurns = rawTurns
                let oldMetadata = rawConversationMetadata
                rawTurns = result.turns
                rawConversationMetadata = result.conversationMetadata
                releaseInBackground(oldTurns)
                releaseInBackground(oldMetadata)
                lastHandledContentRevision = result.isPartialHydration ? nil : result.contentRevision
                rawTurnsGeneration &+= 1
                windowSelectionSnapshotCache.removeAll(keepingCapacity: true)
                windowSelectionCacheOrder.removeAll(keepingCapacity: true)
                rebuildPreparedIndexAndApply(now: result.collectedAt)
            }
        }

        logApp(
            .info,
            "Usage scan completed (turns=\(result.turns.count), dbs=\(result.scannedDatabases), transcripts=\(result.scannedTranscripts), cacheHits=\(result.cacheHits), busySkipped=\(result.skippedBusyDatabases), busySummarySkipped=\(result.skippedBusySummaryDBs), partial=\(result.isPartialHydration))"
        )

        let nextEffect = telemetryMachine.transition(event: .scanSucceeded(isEmpty: rawTurns.isEmpty))
        syncPermissionRecheckMonitoring()
        syncAutoRefreshLoop()
        if nextEffect == .startScan {
            launchScanTask(forcedScope: .full)
            return
        }

        // Progressive cold-start pass 2: commit recent turns immediately, then hydrate full history once.
        if result.isPartialHydration && completedScope != .full {
            let followUpEffect = telemetryMachine.transition(event: .scanRequested)
            if followUpEffect == .startScan {
                launchScanTask(forcedScope: .full)
                return
            }
        }

        let completedOrigin = scanTriggerOrigin
        scanTriggerOrigin = .none
        if completedOrigin == .manual {
            flashConfirmation(.rescan)
        }
    }

    private func handleScanFailed(_ error: any Error) {
        activeScanTaskID = 0
        let kind: UsageScanErrorKind = (error as? AntigravityUsageCollectorError)?.scanErrorKind ?? .ioFailure
        lastScanErrorMessage = error.localizedDescription

        if kind == .permissionDenied && hasLoggedPermissionDenied && scanTriggerOrigin != .manual {
            logApp(.debug, "Usage telemetry scan retry still lacks Full Disk Access: \(error.localizedDescription)")
        } else {
            if kind == .permissionDenied {
                hasLoggedPermissionDenied = true
            }
            Self.logger.error("Usage telemetry scan failed (\(kind.rawValue, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            logApp(.error, "Usage telemetry scan failed (\(kind.rawValue)): \(error.localizedDescription)")
        }

        let nextEffect = telemetryMachine.transition(event: .scanFailed(kind: kind))
        syncPermissionRecheckMonitoring()
        syncAutoRefreshLoop()
        if nextEffect == .startScan {
            launchScanTask()
            return
        }
        scanTriggerOrigin = .none
    }

    private func launchPricingRefreshTask(force: Bool) {
        pricingGeneration &+= 1
        if pricingGeneration == 0 {
            pricingGeneration = 1
        }
        let gen = pricingGeneration
        let referenceDate = effectiveReferenceDate
        let timeoutSeconds = pricingRefreshTimeoutSeconds
        let pricingServiceRef = pricingService
        let origin = pricingTriggerOrigin

        pricingTask?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.pricingGeneration == gen {
                    self.pricingTask = nil
                    self.setManagedTask(nil, for: .pricing)
                }
            }
            do {
                let policy: PricingNetworkPolicy
                let outcomeRoute = await self.resolveEffectivePricingRoutePreflightAsync()
                guard self.pricingGeneration == gen else { return }
                guard !Task.isCancelled else {
                    self.pricingTriggerOrigin = .none
                    self.restorePricingStateAfterCancellation()
                    return
                }
                switch outcomeRoute {
                case .blockedFailClosed:
                    policy = .blockedFailClosed
                case .route(let route, let fallbackNote):
                    if let fallbackNote {
                        self.logApp(origin == .manual ? .warning : .debug, fallbackNote)
                    }
                    policy = Self.pricingPolicy(from: route)
                }

                self.logApp(.debug, "Starting pricing refresh (force=\(force), policy=\(Self.policyDescription(policy)))")

                let outcome = try await Self.runWithTimeout(
                    seconds: timeoutSeconds,
                    timeoutError: .pricingRefreshTimedOut(seconds: timeoutSeconds)
                ) {
                    try await pricingServiceRef.refreshRemote(policy: policy, now: referenceDate)
                }
                guard self.pricingGeneration == gen else { return }
                guard !Task.isCancelled else {
                    self.pricingTriggerOrigin = .none
                    self.restorePricingStateAfterCancellation()
                    return
                }
                self.handlePricingRefreshSucceeded(outcome)
            } catch is CancellationError {
                guard self.pricingGeneration == gen else { return }
                self.pricingTriggerOrigin = .none
                self.restorePricingStateAfterCancellation()
            } catch {
                guard self.pricingGeneration == gen else { return }
                if Task.isCancelled {
                    self.pricingTriggerOrigin = .none
                    self.restorePricingStateAfterCancellation()
                    return
                }
                self.handlePricingRefreshFailed(error)
            }
        }
        pricingTask = task
        setManagedTask(task, for: .pricing)
    }

    private func restorePricingStateAfterCancellation() {
        if case .refreshing(let baseline, _) = pricingMachine.state {
            pricingMachine = PricingCatalogMachine(initialState: .idle(baseline))
        }
    }

    private func handlePricingRefreshSucceeded(_ outcome: PricingRefreshOutcome) {
        backoffTask?.cancel()
        backoffTask = nil
        setManagedTask(nil, for: .backoff)
        backoffUntil = nil
        lastPricingErrorMessage = nil

        let catalogChanged = !outcome.wasNotModified || catalog != outcome.catalog
        catalog = outcome.catalog
        lastPricingRefreshedAt = outcome.refreshedAt
        pricingTierReport = outcome.tierReport
        if catalogChanged {
            catalogGeneration &+= 1
            invalidatePricingDerivedCaches()
            // Re-aggregate instantaneously in memory using updated catalog — ZERO disk rescan.
            rebuildPreparedIndexAndApply()
        } else {
            bumpRowDataRevision()
        }

        logApp(
            .info,
            "Pricing catalog refreshed (source=\(outcome.source.rawValue), notModified=\(outcome.wasNotModified), models=\(outcome.catalog.totalModelCount))"
        )

        let event: PricingCatalogMachine.Event = outcome.wasNotModified
            ? .refreshNotModified(source: outcome.source)
            : .refreshSucceeded(source: outcome.source)
        let nextEffect = pricingMachine.transition(event: event)
        if case .fetchRemote(let nextForce) = nextEffect {
            launchPricingRefreshTask(force: nextForce)
            return
        }

        let completedOrigin = pricingTriggerOrigin
        pricingTriggerOrigin = .none
        if completedOrigin == .manual {
            flashConfirmation(.refreshPrices)
        }
    }

    private func handlePricingRefreshFailed(_ error: any Error) {
        let pricingError = error as? PricingRefreshError
        let reason: PricingRefreshFailureKind = pricingError?.failureKind ?? .networkError
        lastPricingErrorMessage = error.localizedDescription
        pricingTierReport = pricingError?.tierReport ?? PricingTierAttemptReport.externalFailure(
            reason,
            hasRemoteCache: pricingMachine.baseline.isRemoteCached
        )

        Self.logger.warning("Pricing refresh failed (\(reason.rawValue, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        logApp(.warning, "Pricing refresh failed (\(reason.rawValue)): \(error.localizedDescription)")

        let nextEffect = pricingMachine.transition(event: .refreshFailed(reason: reason))
        if case .fetchRemote(let nextForce) = nextEffect {
            launchPricingRefreshTask(force: nextForce)
            return
        }

        pricingTriggerOrigin = .none
        scheduleBackoffTimer(from: effectiveReferenceDate)
    }

    private func scheduleBackoffTimer(from now: Date) {
        backoffTask?.cancel()
        let interval = pricingService.backoffInterval
        let deadline = now.addingTimeInterval(interval)
        backoffUntil = deadline

        let task = Task { [weak self] in
            if interval > 0 {
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            self.backoffTask = nil
            self.setManagedTask(nil, for: .backoff)
            self.backoffUntil = nil
            _ = self.pricingMachine.transition(event: .backoffElapsed)
        }
        backoffTask = task
        setManagedTask(task, for: .backoff)
    }

    private var currentPreparedCacheKey: PreparedCacheKey {
        PreparedCacheKey(turnsGeneration: rawTurnsGeneration, catalogGeneration: catalogGeneration)
    }

    /// Handles interactive `Today` / `24H` / `7D` / `14D` / `30D` / `All` / custom range switches
    /// with O(1) synchronous lookup validated by exact O(log N) boundary ranges (`windowRange(for:now:)`),
    /// eliminating prefix-count collisions across equal-sized custom date ranges.
    private func applySelectedTimeWindowChange() {
        if rawTurns.isEmpty, let overrideSnapshot {
            commitOverrideSnapshot(overrideSnapshot)
            return
        }

        let cacheKey = currentPreparedCacheKey
        let refDate = effectiveReferenceDate
        let selection = navigationMachine.timeWindowSelection

        // Non-precomputed selection fast path (`.today`, `.days14`, or `.custom`): O(1) cache hit validated by O(log N) `Range<Int>`.
        if selection.preset?.directTimeRange == nil, let prepared = preparedIndex, prepared.key == cacheKey {
            commitSelectionFromPreparedIndex(
                index: prepared.index,
                cacheKey: cacheKey,
                selection: selection,
                now: refDate
            )
            return
        }

        let targetRange = selection.equivalentTimeRange

        // Fast path 1 (99.9%+ of clicks): O(log N) exact boundary verification against precomputed 4-range cache.
        if let cached = precomputedRanges, cached.key == cacheKey {
            if overrideReferenceDate != nil {
                let targetSnapshot = cached.bundle[targetRange]
                let options = cached.modelOptionsByRange[targetRange] ?? []
                commitActiveWindowSnapshot(
                    targetSnapshot,
                    windowRange: 0..<targetSnapshot.requests.count,
                    preSortedModels: (sortKey == .costDescending) ? targetSnapshot.models : nil,
                    modelOptions: options,
                    resetScroll: false
                )
                return
            }
            if let prepared = preparedIndex, prepared.key == cacheKey {
                let liveCounts = prepared.index.windowCounts(now: refDate)
                if cached.bundle.windowCounts == liveCounts
                    || cached.bundle.windowCounts[targetRange] == liveCounts[targetRange] {
                    // The clicked range's exact record prefix is unchanged — zero reslice, O(1) instant commit.
                    let targetSnapshot = cached.bundle[targetRange]
                    let options = cached.modelOptionsByRange[targetRange] ?? []
                    commitActiveWindowSnapshot(
                        targetSnapshot,
                        windowRange: 0..<targetSnapshot.requests.count,
                        preSortedModels: (sortKey == .costDescending) ? targetSnapshot.models : nil,
                        modelOptions: options,
                        resetScroll: false
                    )
                    return
                }
                reslicePreparedIndexAndApply(
                    index: prepared.index,
                    cacheKey: cacheKey,
                    liveCounts: liveCounts,
                    now: refDate,
                    upTo: targetRange,
                    isInteractive: true
                )
                return
            }
        }

        // Fast path 2: `preparedIndex` already built (zero dedup/pricing/Calendar/Decimal div), bundle absent.
        if let prepared = preparedIndex, prepared.key == cacheKey {
            let liveCounts = prepared.index.windowCounts(now: refDate)
            reslicePreparedIndexAndApply(
                index: prepared.index,
                cacheKey: cacheKey,
                liveCounts: liveCounts,
                now: refDate,
                upTo: .all,
                isInteractive: true
            )
            return
        }

        // If an index build for the current `(turns, catalog)` is already running, let it finish and apply
        // the live `navigationMachine.timeWindowSelection` upon completion instead of restarting.
        if aggregationTask != nil {
            return
        }

        rebuildPreparedIndexAndApply(now: refDate)
    }

    private func cacheWindowSelectionSnapshot(_ entry: PresetSnapshotCacheEntry) {
        if let existingIdx = windowSelectionCacheOrder.firstIndex(of: entry.selection) {
            windowSelectionCacheOrder.remove(at: existingIdx)
        }
        windowSelectionCacheOrder.append(entry.selection)
        windowSelectionSnapshotCache[entry.selection] = entry
        while windowSelectionCacheOrder.count > Self.maxWindowSelectionCacheEntries {
            let evicted = windowSelectionCacheOrder.removeFirst()
            windowSelectionSnapshotCache.removeValue(forKey: evicted)
        }
    }

    private func commitSelectionFromPreparedIndex(
        index: UsagePreparedIndex,
        cacheKey: PreparedCacheKey,
        selection: UsageTimeWindowSelection,
        now refDate: Date
    ) {
        let liveRange = index.windowRange(for: selection, now: refDate)
        if let cached = windowSelectionSnapshotCache[selection],
           cached.key == cacheKey,
           cached.windowRange == liveRange {
            activeSnapshotKey = cacheKey
            commitActiveWindowSnapshot(
                cached.snapshot,
                windowRange: liveRange,
                preSortedModels: (sortKey == .costDescending) ? cached.snapshot.models : nil,
                modelOptions: cached.modelOptions,
                resetScroll: false
            )
            return
        }
        let computed = index.aggregate(selection: selection, now: refDate)
        let options = Self.buildModelFilterOptions(from: computed.models)
        cacheWindowSelectionSnapshot(
            PresetSnapshotCacheEntry(
                key: cacheKey,
                selection: selection,
                windowRange: liveRange,
                snapshot: computed,
                modelOptions: options
            )
        )
        activeSnapshotKey = cacheKey
        commitActiveWindowSnapshot(
            computed,
            windowRange: liveRange,
            preSortedModels: (sortKey == .costDescending) ? computed.models : nil,
            modelOptions: options,
            resetScroll: false
        )
    }

    private func cancelPendingAggregation() {
        aggregationTask?.cancel()
        aggregationTask = nil
        setManagedTask(nil, for: .aggregation)
        inFlightRebuildKey = nil
        inFlightReslice = nil
        aggregationGeneration &+= 1
        if aggregationGeneration == 0 {
            aggregationGeneration = 1
        }
    }

    private func cancelPendingRequestFilter() {
        requestFilterTask?.cancel()
        requestFilterTask = nil
        setManagedTask(nil, for: .requestFilter)
        requestFilterGeneration &+= 1
        if requestFilterGeneration == 0 {
            requestFilterGeneration = 1
        }
    }

    private func rebuildPreparedIndexAndApply(now: Date? = nil) {
        cancelPendingAggregation()

        if rawTurns.isEmpty, let overrideSnapshot {
            commitOverrideSnapshot(overrideSnapshot)
            return
        }

        let turns = rawTurns
        let metadata = rawConversationMetadata
        let activeCatalog = catalog
        let cacheKey = currentPreparedCacheKey
        let referenceDate = now ?? effectiveReferenceDate
        let previousIndexForDelta: UsagePreparedIndex? = {
            guard let existing = preparedIndex,
                  existing.key.catalogGeneration == cacheKey.catalogGeneration else {
                return nil
            }
            return existing.index
        }()

        if turns.isEmpty {
            let empty = UsageAggregateSnapshot.empty(
                timeRange: selectedTimeRange,
                generatedAt: referenceDate,
                hasConversationMetadata: !metadata.isEmpty
            )
            replacePreparedIndex(with: nil)
            replacePrecomputedRanges(with: nil)
            clearDerivedDataCaches()
            activeSnapshotKey = cacheKey
            commitActiveWindowSnapshot(empty, windowRange: 0..<0, modelOptions: [], resetScroll: false)
            return
        }

        // Offload large batch index + 4-range precomputation (500+ turns) off @MainActor while
        // keeping small/test datasets synchronous and deterministic.
        if enableIO && turns.count >= Self.backgroundAggregationThreshold {
            let gen = aggregationGeneration
            let expectedSelection = navigationMachine.timeWindowSelection
            let expectedRange = expectedSelection.equivalentTimeRange
            let expectedTab = activeTab
            let expectedModelSort = sortKey
            let expectedModelFilter = selectedRequestModelFilter
            let expectedTimingFilter = requestTimingFilter
            let expectedReqSort = requestSortKey
            let hasExtraScopes = hasActiveRequestLevelScopeFilters
            inFlightRebuildKey = cacheKey

            let task = Task.detached(priority: .userInitiated) { [weak self] in
                guard !Task.isCancelled else { return }
                let index: UsagePreparedIndex
                if let previousIndexForDelta {
                    index = UsageAggregator.updatePreparedIndex(
                        previous: previousIndexForDelta,
                        turns: turns,
                        pricingCatalog: activeCatalog,
                        calendar: .current,
                        conversationMetadata: metadata
                    ).index
                } else {
                    index = UsageAggregator.prepareIndex(
                        turns: turns,
                        catalog: activeCatalog,
                        assumeDeduplicated: true,
                        conversationMetadata: metadata
                    )
                }
                guard !Task.isCancelled else { return }
                let bundle = index.aggregateAllRanges(now: referenceDate)
                let optionsByRange = Self.buildModelFilterOptionsByRange(from: bundle)
                guard !Task.isCancelled else { return }

                let preSelectionEntry: PresetSnapshotCacheEntry?
                let expectedSnapshot: UsageAggregateSnapshot
                let expectedWindowRange: Range<Int>
                let preOptions: [UsageRequestModelFilterOption]
                if expectedSelection.preset?.directTimeRange == nil {
                    let selectionSnap = index.aggregate(selection: expectedSelection, now: referenceDate)
                    let selectionOpts = Self.buildModelFilterOptions(from: selectionSnap.models)
                    let selectionRange = index.windowRange(for: expectedSelection, now: referenceDate)
                    preSelectionEntry = PresetSnapshotCacheEntry(
                        key: cacheKey,
                        selection: expectedSelection,
                        windowRange: selectionRange,
                        snapshot: selectionSnap,
                        modelOptions: selectionOpts
                    )
                    expectedSnapshot = selectionSnap
                    expectedWindowRange = selectionRange
                    preOptions = selectionOpts
                } else {
                    preSelectionEntry = nil
                    expectedSnapshot = bundle[expectedRange]
                    expectedWindowRange = 0..<expectedSnapshot.requests.count
                    preOptions = optionsByRange[expectedRange] ?? []
                }

                let preSortedModels = (expectedModelSort == .costDescending)
                    ? expectedSnapshot.models
                    : expectedSnapshot.sortedModels(by: expectedModelSort)
                let preEffectiveFilter: String? = {
                    guard let expectedModelFilter else { return nil }
                    return preOptions.contains(where: { $0.canonicalFamilyID == expectedModelFilter }) ? expectedModelFilter : nil
                }()
                let shouldPrecomputeRequests = !hasExtraScopes && (
                    (expectedTab == .requests)
                        || (preEffectiveFilter == nil && expectedTimingFilter == .all && expectedReqSort == .timeDescending)
                )
                let preFilteredRequests: [UsageRequestRecord]? = shouldPrecomputeRequests
                    ? UsageAggregator.filterAndSortRequests(
                        expectedSnapshot.requests,
                        modelFamilyID: preEffectiveFilter,
                        timingFilter: expectedTimingFilter,
                        sortKey: expectedReqSort,
                        assumePreSortedByTimeDescending: true
                    )
                    : nil
                let rangeCache = PrecomputedRangesCache(
                    key: cacheKey,
                    bundle: bundle,
                    modelOptionsByRange: optionsByRange
                )
                guard !Task.isCancelled else { return }

                await MainActor.run { [weak self] in
                    guard !Task.isCancelled, let self, self.aggregationGeneration == gen else { return }
                    self.aggregationTask = nil
                    self.setManagedTask(nil, for: .aggregation)
                    self.inFlightRebuildKey = nil
                    self.inFlightReslice = nil
                    self.replacePreparedIndex(with: (key: cacheKey, index: index))
                    self.replacePrecomputedRanges(with: rangeCache)
                    self.clearDerivedDataCaches()
                    if let preSelectionEntry {
                        self.cacheWindowSelectionSnapshot(preSelectionEntry)
                    }
                    self.activeSnapshotKey = cacheKey

                    let liveSelection = self.navigationMachine.timeWindowSelection
                    if liveSelection == expectedSelection && self.sortKey == expectedModelSort {
                        self.commitActiveWindowSnapshot(
                            expectedSnapshot,
                            windowRange: expectedWindowRange,
                            preSortedModels: preSortedModels,
                            modelOptions: preOptions,
                            preFilteredRequests: preFilteredRequests.map { records in
                                (
                                    modelFilter: preEffectiveFilter,
                                    timingFilter: expectedTimingFilter,
                                    sortKey: expectedReqSort,
                                    records: records
                                )
                            },
                            resetScroll: false
                        )
                    } else if liveSelection.preset?.directTimeRange == nil {
                        self.commitSelectionFromPreparedIndex(
                            index: index,
                            cacheKey: cacheKey,
                            selection: liveSelection,
                            now: referenceDate
                        )
                    } else {
                        let liveRange = liveSelection.equivalentTimeRange
                        let liveSnapshot = bundle[liveRange]
                        let liveOptions = optionsByRange[liveRange] ?? []
                        self.commitActiveWindowSnapshot(
                            liveSnapshot,
                            windowRange: 0..<liveSnapshot.requests.count,
                            preSortedModels: (self.sortKey == .costDescending) ? liveSnapshot.models : nil,
                            modelOptions: liveOptions,
                            resetScroll: false
                        )
                    }
                }
            }
            aggregationTask = task
            setManagedTask(task, for: .aggregation)
            return
        }

        let index: UsagePreparedIndex
        if let previousIndexForDelta {
            index = UsageAggregator.updatePreparedIndex(
                previous: previousIndexForDelta,
                turns: turns,
                pricingCatalog: activeCatalog,
                calendar: .current,
                conversationMetadata: metadata
            ).index
        } else {
            index = UsageAggregator.prepareIndex(
                turns: turns,
                catalog: activeCatalog,
                assumeDeduplicated: true,
                conversationMetadata: metadata
            )
        }
        let bundle = index.aggregateAllRanges(now: referenceDate)
        let optionsByRange = Self.buildModelFilterOptionsByRange(from: bundle)
        replacePreparedIndex(with: (key: cacheKey, index: index))
        replacePrecomputedRanges(
            with: PrecomputedRangesCache(
                key: cacheKey,
                bundle: bundle,
                modelOptionsByRange: optionsByRange
            )
        )
        clearDerivedDataCaches()
        activeSnapshotKey = cacheKey
        let liveSelection = navigationMachine.timeWindowSelection
        if liveSelection.preset?.directTimeRange == nil {
            commitSelectionFromPreparedIndex(
                index: index,
                cacheKey: cacheKey,
                selection: liveSelection,
                now: referenceDate
            )
        } else {
            let liveRange = liveSelection.equivalentTimeRange
            let initialSnapshot = bundle[liveRange]
            commitActiveWindowSnapshot(
                initialSnapshot,
                windowRange: 0..<initialSnapshot.requests.count,
                preSortedModels: (sortKey == .costDescending) ? initialSnapshot.models : nil,
                modelOptions: optionsByRange[liveRange] ?? [],
                resetScroll: false
            )
        }
    }

    private func reslicePreparedIndexAndApply(
        index: UsagePreparedIndex,
        cacheKey: PreparedCacheKey,
        liveCounts: UsageTimeRangeWindowCounts,
        now referenceDate: Date,
        upTo maxRange: UsageTimeRange,
        isInteractive: Bool
    ) {
        let previousCache: PrecomputedRangesCache? = (precomputedRanges?.key == cacheKey) ? precomputedRanges : nil
        let target: ResliceTarget
        let workCount: Int
        if let previousCache {
            let prev = previousCache.bundle.windowCounts
            let need24h = (liveCounts.day24h != prev.day24h)
            let need7d = (maxRange != .day24h) && (liveCounts.days7 != prev.days7)
            let need30d = (maxRange == .days30 || maxRange == .all) && (liveCounts.days30 != prev.days30)
            let needAll = (maxRange == .all) && (liveCounts.all != prev.all)
            target = ResliceTarget(
                key: cacheKey,
                day24h: need24h ? liveCounts.day24h : nil,
                days7: need7d ? liveCounts.days7 : nil,
                days30: need30d ? liveCounts.days30 : nil,
                all: needAll ? liveCounts.all : nil
            )
            workCount = UsagePreparedIndex.resliceWorkCount(
                from: prev,
                to: liveCounts,
                upTo: maxRange
            )
        } else {
            target = ResliceTarget(
                key: cacheKey,
                day24h: liveCounts.day24h,
                days7: liveCounts.days7,
                days30: liveCounts.days30,
                all: liveCounts.all
            )
            workCount = index.records.count
        }

        if aggregationTask != nil, let active = inFlightReslice {
            if active.target == target {
                // Identical reslice already in flight — let it finish and commit the live selection.
                return
            }
            if !isInteractive && active.isInteractive {
                // Never allow a background auto-refresh tick to cancel a user's interactive range click.
                return
            }
        }

        // Background auto-refresh (`!isInteractive`) NEVER blocks `@MainActor` when `enableIO == true`;
        // interactive clicks offload when `workCount >= backgroundResliceThreshold`.
        let shouldRunInBackground = enableIO && (!isInteractive || workCount >= Self.backgroundResliceThreshold)
        if shouldRunInBackground {
            cancelPendingAggregation()
            let gen = aggregationGeneration
            inFlightReslice = InFlightReslice(target: target, isInteractive: isInteractive)
            let taskPriority: TaskPriority = isInteractive ? .userInitiated : .utility

            let task = Task.detached(priority: taskPriority) { [weak self] in
                guard !Task.isCancelled else { return }
                let bundle: UsageTimeRangeSnapshotBundle
                let optionsByRange: [UsageTimeRange: [UsageRequestModelFilterOption]]
                if let previousCache {
                    bundle = index.resliceChangedRanges(
                        from: previousCache.bundle,
                        now: referenceDate,
                        upTo: maxRange
                    )
                    optionsByRange = Self.mergeModelFilterOptionsByRange(
                        previous: previousCache,
                        updatedBundle: bundle
                    )
                } else {
                    bundle = index.aggregateAllRanges(now: referenceDate)
                    optionsByRange = Self.buildModelFilterOptionsByRange(from: bundle)
                }
                let rangeCache = PrecomputedRangesCache(
                    key: cacheKey,
                    bundle: bundle,
                    modelOptionsByRange: optionsByRange
                )
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard !Task.isCancelled, let self, self.aggregationGeneration == gen else { return }
                    self.aggregationTask = nil
                    self.setManagedTask(nil, for: .aggregation)
                    self.inFlightReslice = nil
                    self.replacePrecomputedRanges(with: rangeCache)
                    let liveSelection = self.navigationMachine.timeWindowSelection
                    if liveSelection.preset?.directTimeRange == nil {
                        self.commitSelectionFromPreparedIndex(
                            index: index,
                            cacheKey: cacheKey,
                            selection: liveSelection,
                            now: referenceDate
                        )
                        return
                    }
                    let liveRange = liveSelection.equivalentTimeRange
                    let liveSnapshot = bundle[liveRange]
                    let liveWindowRange = 0..<liveSnapshot.requests.count
                    let alreadyShowingExactSnapshot = self.activeSnapshotKey == cacheKey
                        && self.snapshot.timeRange == liveRange
                        && self.activeWindowRange == liveWindowRange
                        && self.activeTimeWindowSelection == liveSelection
                    self.activeSnapshotKey = cacheKey
                    if alreadyShowingExactSnapshot {
                        return
                    }
                    self.commitActiveWindowSnapshot(
                        liveSnapshot,
                        windowRange: liveWindowRange,
                        preSortedModels: (self.sortKey == .costDescending) ? liveSnapshot.models : nil,
                        modelOptions: optionsByRange[liveRange] ?? [],
                        resetScroll: false
                    )
                }
            }
            aggregationTask = task
            setManagedTask(task, for: .aggregation)
            return
        }

        cancelPendingAggregation()

        let bundle: UsageTimeRangeSnapshotBundle
        let optionsByRange: [UsageTimeRange: [UsageRequestModelFilterOption]]
        if let previousCache {
            bundle = index.resliceChangedRanges(
                from: previousCache.bundle,
                now: referenceDate,
                upTo: maxRange
            )
            optionsByRange = Self.mergeModelFilterOptionsByRange(
                previous: previousCache,
                updatedBundle: bundle
            )
        } else {
            bundle = index.aggregateAllRanges(now: referenceDate)
            optionsByRange = Self.buildModelFilterOptionsByRange(from: bundle)
        }
        replacePrecomputedRanges(
            with: PrecomputedRangesCache(
                key: cacheKey,
                bundle: bundle,
                modelOptionsByRange: optionsByRange
            )
        )
        let liveSelection = navigationMachine.timeWindowSelection
        if liveSelection.preset?.directTimeRange == nil {
            commitSelectionFromPreparedIndex(
                index: index,
                cacheKey: cacheKey,
                selection: liveSelection,
                now: referenceDate
            )
            return
        }
        let liveRange = liveSelection.equivalentTimeRange
        let liveSnapshot = bundle[liveRange]
        let liveWindowRange = 0..<liveSnapshot.requests.count
        let alreadyShowingExactSnapshot = activeSnapshotKey == cacheKey
            && snapshot.timeRange == liveRange
            && activeWindowRange == liveWindowRange
            && activeTimeWindowSelection == liveSelection
        activeSnapshotKey = cacheKey
        if alreadyShowingExactSnapshot {
            return
        }
        commitActiveWindowSnapshot(
            liveSnapshot,
            windowRange: liveWindowRange,
            preSortedModels: (sortKey == .costDescending) ? liveSnapshot.models : nil,
            modelOptions: optionsByRange[liveRange] ?? [],
            resetScroll: false
        )
    }

    /// Smoke/test helper for exercising real `UsageViewModel` ingestion & time-range switching
    /// with deterministic synthetic turn sets without touching host disk paths.
    internal func loadSyntheticTurnsForSmoke(
        _ turns: [RawUsageTurn],
        conversationMetadata: [String: UsageConversationMetadata] = [:],
        collectedAt: Date
    ) {
        let deduped = UsageAggregator.deduplicateTurns(turns)
        let nextRev: UInt64 = (lastHandledContentRevision ?? 0) &+ 1
        handleScanSucceeded(
            UsageCollectionResult(
                turns: deduped,
                scannedDatabases: 1,
                scannedTranscripts: 0,
                skippedBusyDatabases: 0,
                cacheHits: 0,
                collectedAt: collectedAt,
                contentRevision: nextRev,
                conversationMetadata: conversationMetadata
            )
        )
    }

    /// Smoke/test helper simulating a 100% cache-hit auto-refresh scan at `collectedAt`.
    internal func simulateCacheHitAutoRefreshForSmoke(collectedAt: Date) {
        handleScanSucceeded(
            UsageCollectionResult(
                turns: rawTurns,
                scannedDatabases: 0,
                scannedTranscripts: 0,
                skippedBusyDatabases: 0,
                cacheHits: 1,
                collectedAt: collectedAt,
                contentRevision: lastHandledContentRevision,
                conversationMetadata: rawConversationMetadata
            )
        )
    }

    /// Smoke/test helper reflecting whether an async aggregation/reslice or filter task is still pending.
    internal var hasPendingAsyncWorkForSmoke: Bool {
        aggregationTask != nil || requestFilterTask != nil
    }

    /// Smoke/test helper exposing the current aggregation generation to verify cache-hit scans
    /// never cancel an identical in-flight index rebuild.
    internal var aggregationGenerationForSmoke: UInt64 {
        aggregationGeneration
    }

    private func replacePreparedIndex(with next: (key: PreparedCacheKey, index: UsagePreparedIndex)?) {
        let previous = preparedIndex
        preparedIndex = next
        if let previous {
            releaseInBackground(previous.index)
        }
    }

    private func replacePrecomputedRanges(with next: PrecomputedRangesCache?) {
        let previous = precomputedRanges
        precomputedRanges = next
        if let previous {
            releaseInBackground(previous)
        }
    }

    private func invalidatePricingDerivedCaches() {
        resolvedPricingCache.removeAll(keepingCapacity: true)
        clearDerivedDataCaches()
    }

    private func clearDerivedDataCaches() {
        rowSnapshotCache = nil
        workspaceRowSnapshotCache = nil
        effortRowSnapshotCache = nil
        clientSurfaceRowSnapshotCache = nil
        activityHeatmapSnapshotCache = nil
        historicalRhythmSnapshotCache = nil
        overviewCostAnatomyCache = nil
        attributionTopDriverCache = nil
        sessionDetailViewSnapshotCache = nil
        sessionViewSnapshotCache = nil
        trendSeriesCache = nil
        scatterPlotCache = nil
        windowSelectionSnapshotCache.removeAll(keepingCapacity: true)
        windowSelectionCacheOrder.removeAll(keepingCapacity: true)
        rowSnapshotsByKey.removeAll(keepingCapacity: true)
        if !requestQueryCache.isEmpty {
            let oldCache = requestQueryCache
            requestQueryCache.removeAll(keepingCapacity: true)
            requestQueryCacheOrder.removeAll(keepingCapacity: true)
            releaseInBackground(oldCache)
        }
    }

    private func cacheRequestQueryResult(_ records: [UsageRequestRecord], for key: RequestQueryCacheKey) {
        if let existingIdx = requestQueryCacheOrder.firstIndex(of: key) {
            requestQueryCacheOrder.remove(at: existingIdx)
        }
        requestQueryCacheOrder.append(key)
        requestQueryCache[key] = records
        while requestQueryCacheOrder.count > Self.maxRequestQueryCacheEntries {
            let evictedKey = requestQueryCacheOrder.removeFirst()
            if let evictedRecords = requestQueryCache.removeValue(forKey: evictedKey) {
                releaseInBackground(evictedRecords)
            }
        }
    }

    private func releaseInBackground<T: Sendable>(_ value: T) {
        guard enableIO else { return }
        Task.detached(priority: .utility) {
            _ = value
        }
    }

    private func commitOverrideSnapshot(_ overrideSnapshot: UsageAggregateSnapshot) {
        activeTimeWindowSelection = navigationMachine.timeWindowSelection
        snapshot = overrideSnapshot
        let nextHero = UsageHeroMetricSnapshot(from: overrideSnapshot)
        if heroMetrics != nextHero {
            heroMetrics = nextHero
        }
        let nextHasReqs = !overrideSnapshot.requests.isEmpty
        if hasRequestsInWindow != nextHasReqs {
            hasRequestsInWindow = nextHasReqs
        }
        sortedModels = overrideSnapshot.sortedModels(by: sortKey)
        syncSidebarBadgeTone()
        syncOverrideRequestIndexes(from: overrideSnapshot, resetScroll: false)
        bumpRowDataRevision()
    }

    private var effectiveAppliedSearchQuery: String {
        switch searchMachine.phase {
        case .applying(let query, _), .applied(let query, _):
            return query
        case .idle, .debouncing:
            return ""
        }
    }

    private var hasActiveRequestLevelScopeFilters: Bool {
        navigationMachine.focusedBucketID != nil
            || navigationMachine.heatmapDrillState.isActive
            || navigationMachine.requestAttributionFilter != nil
            || navigationMachine.requestDiagnosticFilter != .all
            || !effectiveAppliedSearchQuery.isEmpty
    }

    private func commitActiveWindowSnapshot(
        _ updated: UsageAggregateSnapshot,
        windowRange: Range<Int>,
        preSortedModels: [ModelUsageSummary]? = nil,
        modelOptions: [UsageRequestModelFilterOption],
        preFilteredRequests: (
            modelFilter: String?,
            timingFilter: UsageRequestTimingFilter,
            sortKey: UsageRequestSortKey,
            records: [UsageRequestRecord]
        )? = nil,
        resetScroll: Bool
    ) {
        cancelPendingRequestFilter()

        activeWindowRange = windowRange
        activeTimeWindowSelection = navigationMachine.timeWindowSelection
        snapshot = updated
        let nextHero = UsageHeroMetricSnapshot(from: updated)
        if heroMetrics != nextHero {
            heroMetrics = nextHero
        }
        let nextHasReqs = !updated.requests.isEmpty
        if hasRequestsInWindow != nextHasReqs {
            hasRequestsInWindow = nextHasReqs
        }
        sortedModels = preSortedModels ?? updated.sortedModels(by: sortKey)
        if availableRequestModels != modelOptions {
            availableRequestModels = modelOptions
        }
        syncSidebarBadgeTone()

        // Validate the LIVE model filter against the active window's models (never clobber a valid user choice).
        if let liveFilter = selectedRequestModelFilter,
           !modelOptions.contains(where: { $0.canonicalFamilyID == liveFilter }) {
            // `didSet` invokes `refreshFilteredRequests(resetScroll: true)` once.
            selectedRequestModelFilter = nil
            bumpRowDataRevision()
            return
        }

        if let preFiltered = preFilteredRequests,
           !hasActiveRequestLevelScopeFilters,
           selectedRequestModelFilter == preFiltered.modelFilter,
           requestTimingFilter == preFiltered.timingFilter,
           requestSortKey == preFiltered.sortKey {
            if preFiltered.modelFilter != nil
                || preFiltered.timingFilter != .all
                || preFiltered.sortKey != .timeDescending {
                let queryKey = RequestQueryCacheKey(
                    snapshotKey: activeSnapshotKey,
                    windowRange: windowRange,
                    timeWindowSelection: navigationMachine.timeWindowSelection,
                    modelFilter: preFiltered.modelFilter,
                    timingFilter: preFiltered.timingFilter,
                    focusedBucketID: nil,
                    heatmapDrillFilter: nil,
                    diagnosticFilter: .all,
                    attributionFilter: nil,
                    searchQuery: "",
                    sortKey: preFiltered.sortKey
                )
                cacheRequestQueryResult(preFiltered.records, for: queryKey)
            }
            if requestQueryState != .synchronized {
                requestQueryState = .synchronized
            }
            let oldFiltered = filteredRequests
            filteredRequests = preFiltered.records
            if oldFiltered.count >= 1_000 {
                releaseInBackground(oldFiltered)
            }
            reconcileRequestSelections()
            requestDataRevision &+= 1
            if resetScroll {
                requestScrollToTopToken &+= 1
            }
        } else {
            refreshFilteredRequests(resetScroll: resetScroll)
        }
        bumpRowDataRevision()
    }

    private func syncOverrideRequestIndexes(from snapshot: UsageAggregateSnapshot, resetScroll: Bool) {
        var byKey: [TurnKey: UsageRequestRecord] = [:]
        byKey.reserveCapacity(snapshot.requests.count)
        for record in snapshot.requests {
            byKey[record.turnKey] = record
        }
        overrideRequestByKey = byKey
        activeWindowRange = 0..<snapshot.requests.count
        let options = Self.buildModelFilterOptions(from: snapshot.models)
        if availableRequestModels != options {
            availableRequestModels = options
        }
        if let activeFilter = selectedRequestModelFilter,
           !availableRequestModels.contains(where: { $0.canonicalFamilyID == activeFilter }) {
            // `didSet` triggers `refreshFilteredRequests(resetScroll: true)` once.
            selectedRequestModelFilter = nil
            return
        }
        refreshFilteredRequests(resetScroll: resetScroll)
    }

    private func refreshFilteredRequests(
        resetScroll: Bool,
        clearStaleOnAsyncStart: Bool = false,
        searchGeneration: UInt64? = nil
    ) {
        cancelPendingRequestFilter()

        let sourceRequests = snapshot.requests
        let windowRange = activeWindowRange
        let windowSelection = navigationMachine.timeWindowSelection
        let modelFilter = selectedRequestModelFilter
        let timingFilter = requestTimingFilter
        let focusedBucketID = navigationMachine.focusedBucketID
        let focusedInterval = focusedBucket?.interval
        let heatmapDrill = navigationMachine.heatmapDrillFilter
        let diagnosticFilter = navigationMachine.requestDiagnosticFilter
        let attributionFilter = navigationMachine.requestAttributionFilter
        let appliedQuery = effectiveAppliedSearchQuery
        let conversationMetadata = rawConversationMetadata
        let reqSort = requestSortKey

        // Fast path 0: empty window (e.g. empty 24H) always clears `filteredRequests` immediately in O(1)
        // so stale records from a wider range are never retained even while on the Models tab.
        if sourceRequests.isEmpty {
            if requestQueryState != .synchronized {
                requestQueryState = .synchronized
            }
            let oldFiltered = filteredRequests
            filteredRequests = []
            if oldFiltered.count >= 1_000 {
                releaseInBackground(oldFiltered)
            }
            if let searchGeneration {
                _ = searchMachine.transition(.applyCompleted(generation: searchGeneration))
            }
            reconcileRequestSelections()
            requestDataRevision &+= 1
            if resetScroll {
                requestScrollToTopToken &+= 1
            }
            return
        }

        // Fast path 1: default `.timeDescending` with no filters or scope constraints is an O(1) zero-copy pass.
        if modelFilter == nil,
           timingFilter == .all,
           focusedBucketID == nil,
           heatmapDrill == nil,
           diagnosticFilter == .all,
           attributionFilter == nil,
           appliedQuery.isEmpty,
           reqSort == .timeDescending {
            if requestQueryState != .synchronized {
                requestQueryState = .synchronized
            }
            let oldFiltered = filteredRequests
            filteredRequests = sourceRequests
            if oldFiltered.count >= 1_000 {
                releaseInBackground(oldFiltered)
            }
            if let searchGeneration {
                _ = searchMachine.transition(.applyCompleted(generation: searchGeneration))
            }
            reconcileRequestSelections()
            requestDataRevision &+= 1
            if resetScroll {
                requestScrollToTopToken &+= 1
            }
            return
        }

        // Fast path 2: O(1) hit in bounded multi-dimensional request query cache.
        let queryKey = RequestQueryCacheKey(
            snapshotKey: activeSnapshotKey,
            windowRange: windowRange,
            timeWindowSelection: windowSelection,
            modelFilter: modelFilter,
            timingFilter: timingFilter,
            focusedBucketID: focusedBucketID,
            heatmapDrillFilter: heatmapDrill,
            diagnosticFilter: diagnosticFilter,
            attributionFilter: attributionFilter,
            searchQuery: appliedQuery,
            sortKey: reqSort
        )
        if let cached = requestQueryCache[queryKey] {
            if requestQueryState != .synchronized {
                requestQueryState = .synchronized
            }
            let oldFiltered = filteredRequests
            filteredRequests = cached
            if oldFiltered.count >= 1_000 {
                releaseInBackground(oldFiltered)
            }
            if let searchGeneration {
                _ = searchMachine.transition(.applyCompleted(generation: searchGeneration))
            }
            reconcileRequestSelections()
            requestDataRevision &+= 1
            if resetScroll {
                requestScrollToTopToken &+= 1
            }
            return
        }

        // Fast path 3: when viewing Overview/Sessions in live mode (`enableIO == true`) without an active
        // search apply generation, defer uncached filter/sort work until opening the Requests tab.
        if enableIO && activeTab != .requests && searchGeneration == nil {
            let mergedReset: Bool = if case .deferred(let existingReset) = requestQueryState {
                existingReset || resetScroll
            } else {
                resetScroll
            }
            requestQueryState = .deferred(resetScroll: mergedReset)
            reconcileRequestSelections()
            return
        }

        // Offload uncached filter/sort on large request sets while keeping Hero metrics & Models synchronous.
        if enableIO && sourceRequests.count >= Self.asyncRequestSortThreshold {
            let gen = requestFilterGeneration
            requestQueryState = .filtering(generation: gen, resetScroll: resetScroll)
            if clearStaleOnAsyncStart && !filteredRequests.isEmpty {
                let oldFiltered = filteredRequests
                filteredRequests = []
                if oldFiltered.count >= 1_000 {
                    releaseInBackground(oldFiltered)
                }
                requestDataRevision &+= 1
            }
            reconcileRequestSelections()
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                guard !Task.isCancelled else {
                    if let searchGeneration {
                        await MainActor.run { [weak self] in
                            _ = self?.searchMachine.transition(.applyFailedOrCancelled(generation: searchGeneration))
                        }
                    }
                    return
                }
                let computed = UsageAggregator.filterAndSortRequests(
                    sourceRequests,
                    modelFamilyID: modelFilter,
                    timingFilter: timingFilter,
                    sortKey: reqSort,
                    assumePreSortedByTimeDescending: true,
                    focusedBucketInterval: focusedInterval,
                    heatmapDrillFilter: heatmapDrill,
                    diagnosticFilter: diagnosticFilter,
                    requestAttributionFilter: attributionFilter,
                    searchQuery: appliedQuery.isEmpty ? nil : appliedQuery,
                    conversationMetadata: conversationMetadata,
                    calendar: .current
                )
                guard !Task.isCancelled else {
                    if let searchGeneration {
                        await MainActor.run { [weak self] in
                            _ = self?.searchMachine.transition(.applyFailedOrCancelled(generation: searchGeneration))
                        }
                    }
                    return
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    guard !Task.isCancelled, self.requestFilterGeneration == gen else {
                        if let searchGeneration {
                            _ = self.searchMachine.transition(.applyFailedOrCancelled(generation: searchGeneration))
                        }
                        return
                    }
                    self.requestFilterTask = nil
                    self.setManagedTask(nil, for: .requestFilter)
                    self.requestQueryState = .synchronized
                    if self.activeSnapshotKey == queryKey.snapshotKey && self.activeWindowRange == queryKey.windowRange {
                        self.cacheRequestQueryResult(computed, for: queryKey)
                    }
                    let oldFiltered = self.filteredRequests
                    self.filteredRequests = computed
                    if oldFiltered.count >= 1_000 {
                        self.releaseInBackground(oldFiltered)
                    }
                    if let searchGeneration {
                        _ = self.searchMachine.transition(.applyCompleted(generation: searchGeneration))
                    }
                    self.reconcileRequestSelections()
                    self.requestDataRevision &+= 1
                    if resetScroll {
                        self.requestScrollToTopToken &+= 1
                    }
                }
            }
            requestFilterTask = task
            setManagedTask(task, for: .requestFilter)
            return
        }

        if requestQueryState != .synchronized {
            requestQueryState = .synchronized
        }
        let computed = UsageAggregator.filterAndSortRequests(
            sourceRequests,
            modelFamilyID: modelFilter,
            timingFilter: timingFilter,
            sortKey: reqSort,
            assumePreSortedByTimeDescending: true,
            focusedBucketInterval: focusedInterval,
            heatmapDrillFilter: heatmapDrill,
            diagnosticFilter: diagnosticFilter,
            requestAttributionFilter: attributionFilter,
            searchQuery: appliedQuery.isEmpty ? nil : appliedQuery,
            conversationMetadata: conversationMetadata,
            calendar: .current
        )
        cacheRequestQueryResult(computed, for: queryKey)
        let oldFiltered = filteredRequests
        filteredRequests = computed
        if oldFiltered.count >= 1_000 {
            releaseInBackground(oldFiltered)
        }
        if let searchGeneration {
            _ = searchMachine.transition(.applyCompleted(generation: searchGeneration))
        }
        reconcileRequestSelections()
        requestDataRevision &+= 1
        if resetScroll {
            requestScrollToTopToken &+= 1
        }
    }

    private func lookupRequestInActiveWindow(for key: TurnKey) -> UsageRequestRecord? {
        if let prepared = preparedIndex, prepared.key == activeSnapshotKey {
            return prepared.index.record(for: key, inRange: activeWindowRange)
        }
        return overrideRequestByKey[key]
    }

    private func matchesActiveRequestFilters(_ record: UsageRequestRecord) -> Bool {
        if let modelFilter = selectedRequestModelFilter, record.canonicalFamilyID != modelFilter {
            return false
        }
        if requestTimingFilter == .timedOnly && record.primaryTokensPerSecond == nil {
            return false
        }
        if hasActiveRequestLevelScopeFilters {
            let appliedQuery = effectiveAppliedSearchQuery
            let matched = UsageAggregator.filterAndSortRequests(
                [record],
                modelFamilyID: selectedRequestModelFilter,
                timingFilter: requestTimingFilter,
                sortKey: .timeDescending,
                assumePreSortedByTimeDescending: true,
                focusedBucketInterval: focusedBucket?.interval,
                heatmapDrillFilter: navigationMachine.heatmapDrillFilter,
                diagnosticFilter: navigationMachine.requestDiagnosticFilter,
                requestAttributionFilter: navigationMachine.requestAttributionFilter,
                searchQuery: appliedQuery.isEmpty ? nil : appliedQuery,
                conversationMetadata: rawConversationMetadata,
                calendar: .current
            )
            return !matched.isEmpty
        }
        return true
    }

    private func reconcileRequestSelections() {
        let validWorkspaceIDs = Set(snapshot.workspaces.map(\.workspaceID))
        let validSessionIDs = Set(snapshot.sessionTrees.map(\.rootConversationID))
        var workspaceNames: [String: String] = [:]
        workspaceNames.reserveCapacity(snapshot.workspaces.count)
        for ws in snapshot.workspaces {
            workspaceNames[ws.workspaceID] = ws.displayName
        }

        let validBucketIDs: Set<String> = navigationMachine.timeWindowSelection.isHourlyTrend
            ? Set(snapshot.hourlyBuckets.map(\.hourKey))
            : Set(snapshot.dailyBuckets.map(\.dayKey))

        var validHeatmapDrillFilters: Set<UsageHeatmapDrillFilter> = []
        if let activeDrill = navigationMachine.heatmapDrillFilter {
            let hasDrillMatches = !UsageAggregator.filterAndSortRequests(
                snapshot.requests,
                assumePreSortedByTimeDescending: true,
                heatmapDrillFilter: activeDrill,
                calendar: .current
            ).isEmpty
            if hasDrillMatches {
                validHeatmapDrillFilters.insert(activeDrill)
            }
        }

        var validAttributionFilters: Set<UsageRequestAttributionFilter> = []
        validAttributionFilters.reserveCapacity(
            snapshot.models.count + snapshot.effortTiers.count + snapshot.clientSurfaces.count
        )
        for model in snapshot.models {
            validAttributionFilters.insert(.modelFamily(model.canonicalFamilyID))
        }
        for effort in snapshot.effortTiers where effort.requestCount > 0 {
            validAttributionFilters.insert(.effortTier(effort.tier))
        }
        for client in snapshot.clientSurfaces where client.requestCount > 0 {
            validAttributionFilters.insert(.clientSurface(client.surface))
        }

        let validRequestKeys: Set<TurnKey>
        if case .requestDetail(let inspectedKey, _) = navigationMachine.detailRoute,
           lookupRequestInActiveWindow(for: inspectedKey) != nil {
            validRequestKeys = [inspectedKey]
        } else {
            validRequestKeys = []
        }

        var validDetailActorIDs: Set<String> = []
        var validDetailStepIDs: Set<String> = []
        if case .sessionDetail(let rootID, _, _, _, _) = navigationMachine.detailRoute,
           let session = snapshot.sessionTrees.first(where: { $0.rootConversationID == rootID }) {
            validDetailActorIDs.insert(session.rootConversationID)
            for sub in session.subagents {
                validDetailActorIDs.insert(sub.conversationID)
            }
            for step in session.stepTrajectory {
                validDetailStepIDs.insert(step.id)
            }
        }

        navigationMachine.transition(
            .reconcileSnapshot(
                validWorkspaceIDs: validWorkspaceIDs,
                validSessionIDs: validSessionIDs,
                validRequestKeys: validRequestKeys,
                validDetailActorIDs: validDetailActorIDs,
                validDetailStepIDs: validDetailStepIDs,
                workspaceDisplayNames: workspaceNames,
                validBucketIDs: validBucketIDs,
                validHeatmapDrillFilters: validHeatmapDrillFilters,
                validAttributionFilters: validAttributionFilters
            )
        )

        if let selected = selectedRequestKey {
            guard let record = lookupRequestInActiveWindow(for: selected),
                  matchesActiveRequestFilters(record) else {
                selectedRequestKey = nil
                return
            }
        }
    }

    private nonisolated static func mergeModelFilterOptionsByRange(
        previous: PrecomputedRangesCache,
        updatedBundle: UsageTimeRangeSnapshotBundle
    ) -> [UsageTimeRange: [UsageRequestModelFilterOption]] {
        let prevCounts = previous.bundle.windowCounts
        let nextCounts = updatedBundle.windowCounts
        return [
            .day24h: (prevCounts.day24h == nextCounts.day24h)
                ? (previous.modelOptionsByRange[.day24h] ?? buildModelFilterOptions(from: updatedBundle.day24h.models))
                : buildModelFilterOptions(from: updatedBundle.day24h.models),
            .days7: (prevCounts.days7 == nextCounts.days7)
                ? (previous.modelOptionsByRange[.days7] ?? buildModelFilterOptions(from: updatedBundle.days7.models))
                : buildModelFilterOptions(from: updatedBundle.days7.models),
            .days30: (prevCounts.days30 == nextCounts.days30)
                ? (previous.modelOptionsByRange[.days30] ?? buildModelFilterOptions(from: updatedBundle.days30.models))
                : buildModelFilterOptions(from: updatedBundle.days30.models),
            .all: (prevCounts.all == nextCounts.all)
                ? (previous.modelOptionsByRange[.all] ?? buildModelFilterOptions(from: updatedBundle.all.models))
                : buildModelFilterOptions(from: updatedBundle.all.models)
        ]
    }

    private nonisolated static func buildModelFilterOptionsByRange(
        from bundle: UsageTimeRangeSnapshotBundle
    ) -> [UsageTimeRange: [UsageRequestModelFilterOption]] {
        [
            .day24h: buildModelFilterOptions(from: bundle.day24h.models),
            .days7: buildModelFilterOptions(from: bundle.days7.models),
            .days30: buildModelFilterOptions(from: bundle.days30.models),
            .all: buildModelFilterOptions(from: bundle.all.models)
        ]
    }

    private nonisolated static func buildModelFilterOptions(
        from models: [ModelUsageSummary]
    ) -> [UsageRequestModelFilterOption] {
        models
            .sorted { lhs, rhs in
                if lhs.requestCount != rhs.requestCount {
                    return lhs.requestCount > rhs.requestCount
                }
                return lhs.canonicalFamilyID < rhs.canonicalFamilyID
            }
            .map {
                UsageRequestModelFilterOption(
                    canonicalFamilyID: $0.canonicalFamilyID,
                    displayName: $0.displayName,
                    requestCount: $0.requestCount
                )
            }
    }

    private func resortInMemory() {
        sortedModels = snapshot.sortedModels(by: sortKey)
        bumpRowDataRevision()
    }

    private func bumpRowDataRevision() {
        rowDataRevision &+= 1
        rowSnapshotCache = nil
        workspaceRowSnapshotCache = nil
        effortRowSnapshotCache = nil
        clientSurfaceRowSnapshotCache = nil
        activityHeatmapSnapshotCache = nil
        historicalRhythmSnapshotCache = nil
        overviewCostAnatomyCache = nil
        attributionTopDriverCache = nil
        sessionDetailViewSnapshotCache = nil
        sessionViewSnapshotCache = nil
        trendSeriesCache = nil
        scatterPlotCache = nil
    }

    /// Pre-computes all formatted strings, fractions, tones, and hover-detail snapshots on `@MainActor`
    /// once per `(rowDataRevision, l10n.lang)` before entering `ForEach`, guaranteeing zero per-body
    /// string allocations and zero `@MainActor` executor checks on the DisplayLink thread.
    private func buildRowSnapshots(models: [ModelUsageSummary], l10n: L10n) -> [UsageModelRowSnapshot] {
        var result: [UsageModelRowSnapshot] = []
        result.reserveCapacity(models.count)

        for (index, model) in models.enumerated() {
            let resolvedPricing = resolvedPricing(for: model)
            let isUnpriced = !model.costProvenance.isPriced || model.totalCostUSD == nil
            let provenanceShort: String = if let tier = model.costProvenance.sourceTier {
                l10n.usageSourceTierShort(tier)
            } else {
                l10n.usageUnpricedShort
            }
            let provenanceFull: String = if let tier = model.costProvenance.sourceTier {
                l10n.usageSourceTierLabel(tier)
            } else {
                l10n.usageUnpricedShort
            }

            let cacheTone = UsageCacheTone.classify(model.cacheHitRate)
            let cacheFraction: Double? = model.cacheHitRate.map { min(max($0, 0.0), 1.0) }
            let ttftFormatted = Self.formatLatencyMs(model.medianTTFTMs)
            let ttftDisplay = model.medianTTFTMs != nil ? "TTFT \(ttftFormatted)" : "—"

            let inCompact = Self.formatCompactTokens(model.inputTokens)
            let outCompact = Self.formatCompactTokens(model.outputTokens)
            let cacheRCompact = Self.formatCompactTokens(model.cacheReadTokens)

            let rateItems = buildRateLines(resolvedPricing: resolvedPricing, l10n: l10n)
            let aboveTierSummary = buildAboveTierSummary(resolvedPricing: resolvedPricing)

            let detail = UsageModelDetailSnapshot(
                displayName: model.displayName,
                canonicalFamilyID: model.canonicalFamilyID,
                sourceLabel: l10n.usageDetailSource,
                sourceValue: provenanceFull,
                unitRatesHeader: l10n.usageDetailUnitRates,
                rateLines: rateItems,
                aboveTierLabel: aboveTierSummary != nil ? l10n.usageDetailAboveTier : nil,
                aboveTierValue: aboveTierSummary,
                unpricedHint: isUnpriced ? l10n.usageDetailUnpricedHint : nil,
                telemetryHeader: l10n.usageDetailTelemetry,
                requestsLabel: l10n.usageColRequests,
                requestsValue: Self.formatExactInteger(Int64(model.requestCount)),
                inputLabel: l10n.usageDetailInput,
                inputValue: Self.formatExactInteger(model.inputTokens),
                outputLabel: l10n.usageDetailOutput,
                outputValue: Self.formatExactInteger(model.outputTokens),
                thinkingLabel: model.thinkingTokens > 0 ? l10n.usageDetailThinking : nil,
                thinkingValue: model.thinkingTokens > 0
                    ? Self.formatExactInteger(model.thinkingTokens)
                    : nil,
                cacheReadLabel: l10n.usageDetailCacheRead,
                cacheReadValue: Self.formatExactInteger(model.cacheReadTokens),
                cacheWriteLabel: model.cacheWriteTokens > 0 ? l10n.usageDetailCacheWrite5m : nil,
                cacheWriteValue: model.cacheWriteTokens > 0
                    ? Self.formatExactInteger(model.cacheWriteTokens)
                    : nil,
                decodeSpeedLabel: l10n.usageMethodologyDecodeTitle,
                decodeSpeedValue: {
                    let base = Self.formatSpeedWithUnit(model.decodeTokensPerSecond)
                    if model.decodeTokensPerSecond != nil && model.requestCount > 0 && model.speedSampleCount < model.requestCount {
                        return "\(base) (\(model.speedSampleCount)/\(model.requestCount))"
                    }
                    return base
                }(),
                e2eSpeedLabel: l10n.usageDetailE2ESpeed,
                e2eSpeedValue: Self.formatSpeedWithUnit(model.e2eTokensPerSecond),
                ttftLabel: l10n.usageMethodologyTTFTTitle,
                ttftValue: ttftFormatted
            )

            let row = UsageModelRowSnapshot(
                id: model.canonicalFamilyID,
                displayName: model.displayName,
                requestsSubtitle: "\(model.requestCount) \(l10n.usageRequestsShort)",
                isUnpriced: isUnpriced,
                unpricedShortLabel: l10n.usageUnpricedShort,
                hasHistoricalRateBadge: model.costProvenance.sourceTier == .rateSchedule,
                estimatedSpeedText: Self.formatModelPrimarySpeed(model, l10n: l10n),
                isPrimarySpeedBufferedFallback: model.isPrimarySpeedBufferedFallback,
                speedTooltip: l10n.usageModelSpeedTooltip(
                    isFallback: model.isPrimarySpeedBufferedFallback,
                    sampleCount: model.speedSampleCount,
                    total: model.requestCount
                ),
                ttftText: ttftDisplay,
                ccSwitchTTFTText: Self.formatExactSeconds(model.medianTTFTMs),
                cacheHitText: Self.formatCCSwitchHitRate(model.cacheHitRate),
                cacheFillFraction: cacheFraction,
                cacheTone: cacheTone,
                totalTokensText: Self.formatCCSwitchTokens(model.totalTokens),
                tokenBreakdownText: "\(inCompact) / \(outCompact) / \(cacheRCompact)",
                costText: Self.formatCostUSD(model.totalCostUSD),
                provenanceShortText: provenanceShort,
                showTopDivider: index > 0,
                detail: detail
            )
            result.append(row)
        }

        return result
    }

    private func buildRateLines(
        resolvedPricing: ResolvedModelPricing?,
        l10n: L10n
    ) -> [UsageRateLineSnapshot] {
        guard let pricing = resolvedPricing else {
            return []
        }
        let rates = pricing.baseRates
        var lines: [UsageRateLineSnapshot] = [
            UsageRateLineSnapshot(
                label: l10n.usageDetailInput,
                value: Self.formatRatePerMillion(rates.inputPerMillion)
            ),
            UsageRateLineSnapshot(
                label: l10n.usageDetailOutput,
                value: Self.formatRatePerMillion(rates.outputPerMillion)
            )
        ]
        if let cacheRead = rates.cacheReadPerMillion {
            lines.append(
                UsageRateLineSnapshot(
                    label: l10n.usageDetailCacheRead,
                    value: Self.formatRatePerMillion(cacheRead)
                )
            )
        }
        if let cacheWrite5m = rates.cacheWrite5mPerMillion {
            lines.append(
                UsageRateLineSnapshot(
                    label: l10n.usageDetailCacheWrite5m,
                    value: Self.formatRatePerMillion(cacheWrite5m)
                )
            )
        }
        if let cacheWrite1h = rates.cacheWrite1hPerMillion {
            lines.append(
                UsageRateLineSnapshot(
                    label: l10n.usageDetailCacheWrite1h,
                    value: Self.formatRatePerMillion(cacheWrite1h)
                )
            )
        }
        return lines
    }

    private func buildAboveTierSummary(resolvedPricing: ResolvedModelPricing?) -> String? {
        guard let pricing = resolvedPricing, let above = pricing.aboveThreshold else {
            return nil
        }
        let threshold = pricing.contextThresholdTokens ?? UsageAggregator.defaultContextThresholdTokens
        let thresholdLabel = Self.formatCompactTokens(threshold)
        let inRate = Self.formatRatePerMillion(above.inputPerMillion)
        let outRate = Self.formatRatePerMillion(above.outputPerMillion)
        return ">\(thresholdLabel): \(inRate) / \(outRate)"
    }

    private nonisolated static func localDayKey(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return formatCalendarDayKey(
            year: comps.year ?? 1970,
            month: comps.month ?? 1,
            day: comps.day ?? 1
        )
    }

    private func clearConfirmationIfShowing(_ target: UsageHitstopTarget) {
        applyHitstopEffects(hitstopMachine.transition(.clearTarget(target)))
    }

    private func flashConfirmation(_ target: UsageHitstopTarget) {
        applyHitstopEffects(hitstopMachine.transition(.trigger(target)))
    }

    private func applyHitstopEffects(_ effects: [UsageHitstopConfirmationMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .none:
                break
            case .cancelTimer:
                confirmationTask?.cancel()
                confirmationTask = nil
                setManagedTask(nil, for: .confirmation)
            case .scheduleTimer(let generation, let durationMs):
                confirmationTask?.cancel()
                let task = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(for: .milliseconds(durationMs))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, let self else { return }
                    self.confirmationTask = nil
                    self.setManagedTask(nil, for: .confirmation)
                    let fireEffects = self.hitstopMachine.transition(.timerFired(generation: generation))
                    self.applyHitstopEffects(fireEffects)
                }
                confirmationTask = task
                setManagedTask(task, for: .confirmation)
            }
        }
    }

    private enum UsageOperationTimeoutError: LocalizedError, Sendable {
        case scanTimedOut(seconds: TimeInterval)
        case pricingRefreshTimedOut(seconds: TimeInterval)

        var errorDescription: String? {
            switch self {
            case .scanTimedOut(let seconds):
                return "Usage telemetry scan timed out after \(Int(ceil(seconds)))s"
            case .pricingRefreshTimedOut(let seconds):
                return "Model pricing refresh timed out after \(Int(ceil(seconds)))s"
            }
        }
    }

    private nonisolated static func runWithTimeout<T: Sendable>(
        seconds: TimeInterval,
        timeoutError: UsageOperationTimeoutError,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard seconds > 0 else {
            return try await operation()
        }
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                try Task.checkCancellation()
                throw timeoutError
            }
            defer { group.cancelAll() }
            guard let firstResult = try await group.next() else {
                throw CancellationError()
            }
            return firstResult
        }
    }

    private func formattedPricingAge(l10n: L10n) -> String? {
        guard let refreshedAt = lastPricingRefreshedAt else {
            return nil
        }
        let delta = max(0, effectiveReferenceDate.timeIntervalSince(refreshedAt))
        if delta < 60 {
            return l10n.usageAgeJustNow
        }
        let minutes = Int(delta / 60)
        if minutes < 60 {
            return "\(minutes)m"
        }
        let hours = Int(delta / 3_600)
        if hours < 24 {
            return "\(hours)h"
        }
        let days = Int(delta / 86_400)
        return "\(days)d"
    }

    private static func policyDescription(_ policy: PricingNetworkPolicy) -> String {
        switch policy {
        case .useProxy(let config, let transport):
            let port = (transport == .httpConnect) ? config.effectiveHttpsPort : config.effectiveSocksPort
            return "proxy(\(transport.rawValue):\(config.normalizedHost):\(port))"
        case .systemProxy:
            return "systemProxy"
        case .direct:
            return "direct"
        case .blockedFailClosed:
            return "blockedFailClosed"
        }
    }

    private func logApp(_ level: AppLogLevel, _ message: String) {
        guard enableIO else { return }
        AppLogCenter.shared.log(level, category: .antigravity, source: "UsageViewModel", message)
    }
}
