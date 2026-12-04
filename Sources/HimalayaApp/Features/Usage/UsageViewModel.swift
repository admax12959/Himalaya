import AppKit
import Darwin
import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import os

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

public enum UsageConfirmationKind: Sendable, Equatable {
    case rescan
    case refreshPrices
}

public enum UsageConfirmationState: Sendable, Equatable {
    case none
    case confirmed(UsageConfirmationKind, generation: UInt64)

    public func isConfirmed(_ kind: UsageConfirmationKind) -> Bool {
        if case .confirmed(let active, _) = self {
            return active == kind
        }
        return false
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

public enum UsageTokenBreakdownState: Sendable, Equatable {
    case collapsed
    case expanded
}

public struct UsageTrendPointSnapshot: Identifiable, Sendable, Equatable {
    public let id: String
    public let axisLabel: String
    public let tooltipLabel: String
    public let value: Double
    public let hasData: Bool
    public let requestCount: Int
    public let formattedValue: String
    public let secondaryDetail: String

    public nonisolated init(
        id: String,
        axisLabel: String,
        tooltipLabel: String,
        value: Double,
        hasData: Bool,
        requestCount: Int,
        formattedValue: String,
        secondaryDetail: String
    ) {
        self.id = id
        self.axisLabel = axisLabel
        self.tooltipLabel = tooltipLabel
        self.value = value
        self.hasData = hasData
        self.requestCount = requestCount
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

    public nonisolated init(
        points: [UsageTrendPointSnapshot],
        yMin: Double,
        yMax: Double,
        yTickLabels: [String],
        isHourly: Bool,
        metric: UsageOverviewMetric,
        hasAnyData: Bool
    ) {
        self.points = points
        self.yMin = yMin
        self.yMax = yMax
        self.yTickLabels = yTickLabels
        self.isHourly = isHourly
        self.metric = metric
        self.hasAnyData = hasAnyData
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
    public let decodeSpeedText: String
    public let estimatedSpeedText: String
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
        decodeSpeedText: String,
        estimatedSpeedText: String = "—",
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
        self.decodeSpeedText = decodeSpeedText
        self.estimatedSpeedText = estimatedSpeedText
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

/// Compact scalar projection for the 4-metric hero strip so SwiftUI never diffs or retains
/// `UsageAggregateSnapshot.requests` (up to 100k+ records) when evaluating hero strip updates.
public struct UsageHeroMetricSnapshot: Sendable, Equatable {
    public let totalCostUSD: Decimal
    public let totalRequests: Int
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

    public var hasUnpricedTurns: Bool {
        unpricedRequests > 0
    }

    public nonisolated init(from snapshot: UsageAggregateSnapshot) {
        self.totalCostUSD = snapshot.totalCostUSD
        self.totalRequests = snapshot.totalRequests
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
    private nonisolated static let confirmationDurationMs: Int = 1_200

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
    public private(set) var confirmationState: UsageConfirmationState = .none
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

    public var activeTab: UsageViewTab = .models {
        didSet {
            guard activeTab != oldValue else { return }
            if activeTab == .requests, case .deferred(let resetScroll) = requestQueryState {
                refreshFilteredRequests(resetScroll: resetScroll, clearStaleOnAsyncStart: true)
            }
        }
    }

    public private(set) var selectedRangePreset: UsageRangePreset = .days7

    public var selectedTimeRange: UsageTimeRange {
        didSet {
            guard selectedTimeRange != oldValue else { return }
            if !suppressSelectedTimeRangeSync {
                let mapped = UsageRangePreset.from(selectedTimeRange)
                if selectedRangePreset != mapped {
                    selectedRangePreset = mapped
                }
                applySelectedTimeRangeChange()
            }
        }
    }

    public var activeOverviewMetric: UsageOverviewMetric = .tokens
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
    public var inspectedRequestKey: TurnKey? = nil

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
        let windowCount: Int
        let range: UsageTimeRange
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
        let windowCount: Int
        let modelFilter: String?
        let timingFilter: UsageRequestTimingFilter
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
        let windowCount: Int
        let snapshot: UsageAggregateSnapshot
        let modelOptions: [UsageRequestModelFilterOption]
    }

    private struct TrendSeriesCacheEntry {
        let revision: UInt64
        let metric: UsageOverviewMetric
        let preset: UsageRangePreset
        let language: ResolvedLanguage
        let series: UsageTrendSeriesSnapshot
    }

    @ObservationIgnored private let proxyHub: ProxyHubViewModel?
    @ObservationIgnored private let preferencesController: AppPreferencesController?
    @ObservationIgnored private let collector: AntigravityUsageCollector
    @ObservationIgnored private let pricingService: ModelPricingService
    @ObservationIgnored private let overrideSnapshot: UsageAggregateSnapshot?
    @ObservationIgnored private let overrideReferenceDate: Date?
    @ObservationIgnored private let autoRefreshSleepProvider: (@Sendable (Int) async throws -> Void)?
    @ObservationIgnored private let collectOverride: (@Sendable (Date) async throws -> UsageCollectionResult)?
    @ObservationIgnored private let scanTimeoutSeconds: TimeInterval
    @ObservationIgnored private let pricingRefreshTimeoutSeconds: TimeInterval

    @ObservationIgnored private var suppressSelectedTimeRangeSync: Bool = false
    @ObservationIgnored private var rawTurns: [RawUsageTurn] = []
    @ObservationIgnored private var rawTurnsGeneration: UInt64 = 0
    @ObservationIgnored private var catalogGeneration: UInt64 = 0
    @ObservationIgnored private var lastHandledContentRevision: UInt64?
    @ObservationIgnored private var activeSnapshotKey: PreparedCacheKey = PreparedCacheKey(turnsGeneration: 0, catalogGeneration: 0)
    @ObservationIgnored private var preparedIndex: (key: PreparedCacheKey, index: UsagePreparedIndex)?
    @ObservationIgnored private var precomputedRanges: PrecomputedRangesCache?
    @ObservationIgnored private var presetSnapshotCache: [UsageRangePreset: PresetSnapshotCacheEntry] = [:]
    @ObservationIgnored private var inFlightRebuildKey: PreparedCacheKey?
    @ObservationIgnored private var inFlightReslice: InFlightReslice?
    @ObservationIgnored private var overrideRequestByKey: [TurnKey: UsageRequestRecord] = [:]
    @ObservationIgnored private var rowSnapshotCache: (revision: UInt64, language: ResolvedLanguage, rows: [UsageModelRowSnapshot])?
    @ObservationIgnored private var trendSeriesCache: TrendSeriesCacheEntry?
    @ObservationIgnored private var rowSnapshotsByKey: [RowSnapshotCacheKey: [UsageModelRowSnapshot]] = [:]
    @ObservationIgnored private var resolvedPricingCache: [ResolvedPricingCacheKey: ResolvedModelPricing?] = [:]
    @ObservationIgnored private var requestQueryCache: [RequestQueryCacheKey: [UsageRequestRecord]] = [:]
    @ObservationIgnored private var requestQueryCacheOrder: [RequestQueryCacheKey] = []
    @ObservationIgnored private var scanTriggerOrigin: UsageTriggerOrigin = .none
    @ObservationIgnored private var pricingTriggerOrigin: UsageTriggerOrigin = .none
    @ObservationIgnored private var nextScanTaskID: UInt64 = 0
    @ObservationIgnored private var scanGeneration: UInt64 = 0
    @ObservationIgnored private var pricingGeneration: UInt64 = 0
    @ObservationIgnored private var confirmationGeneration: UInt64 = 0
    @ObservationIgnored private var aggregationGeneration: UInt64 = 0
    @ObservationIgnored private var requestFilterGeneration: UInt64 = 0
    @ObservationIgnored private var autoRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var hasLoggedPermissionDenied = false

    private enum ManagedTaskSlot: Hashable, Sendable {
        case autoRefresh
        case didBecomeActive
        case scan
        case pricing
        case hydration
        case aggregation
        case requestFilter
        case confirmation
        case backoff
    }

    @ObservationIgnored private let managedTasksLock = OSAllocatedUnfairLock<[ManagedTaskSlot: Task<Void, Never>]>(initialState: [:])
    @ObservationIgnored private var confirmationTask: Task<Void, Never>?
    @ObservationIgnored private var backoffTask: Task<Void, Never>?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var pricingTask: Task<Void, Never>?
    @ObservationIgnored private var hydrationTask: Task<Void, Never>?
    @ObservationIgnored private var aggregationTask: Task<Void, Never>?
    @ObservationIgnored private var requestFilterTask: Task<Void, Never>?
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

        // Zero disk or network IO in init(): actors only store configuration paths until called.
        self.collector = collector ?? AntigravityUsageCollector(
            roots: AntigravityUsageCollector.defaultRoots(),
            cacheFileURL: enableIO ? AntigravityUsageCollector.defaultCacheFileURL(paths: paths) : nil
        )
        self.pricingService = pricingService ?? ModelPricingService(
            cacheDirectory: enableIO ? ModelPricingService.defaultCacheDirectory(paths: paths) : nil
        )
        self.catalog = BundledPricingSnapshot.defaultCatalog
        self.sortKey = .costDescending

        if let overrideSnapshot {
            let presence: SnapshotPresence = overrideSnapshot.isEmpty ? .empty : .populated
            self.selectedTimeRange = overrideSnapshot.timeRange
            self.selectedRangePreset = UsageRangePreset.from(overrideSnapshot.timeRange)
            self.activeTab = .requests
            self.snapshot = overrideSnapshot
            self.heroMetrics = UsageHeroMetricSnapshot(from: overrideSnapshot)
            self.hasRequestsInWindow = !overrideSnapshot.requests.isEmpty
            self.sortedModels = overrideSnapshot.sortedModels(by: .costDescending)
            self.telemetryMachine = UsageTelemetryMachine(initialState: .ready(presence: presence))
            self.pricingMachine = PricingCatalogMachine(
                initialState: .idle(overridePricingBaseline ?? .remoteCached(source: .modelsDev, isStale: false))
            )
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
            self.selectedRangePreset = initialPreset
            self.selectedTimeRange = initialRange
            self.activeTab = isLiveAppContext ? .requests : .models
            let empty = UsageAggregateSnapshot.empty(timeRange: initialRange)
            self.snapshot = empty
            self.heroMetrics = UsageHeroMetricSnapshot(from: empty)
            self.hasRequestsInWindow = false
            self.sortedModels = []
            self.telemetryMachine = UsageTelemetryMachine(initialState: .idle)
            self.pricingMachine = PricingCatalogMachine(
                initialState: .idle(overridePricingBaseline ?? .bundledOnly)
            )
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
        confirmationState.isConfirmed(.rescan)
    }

    public var isPricingRefreshConfirmed: Bool {
        confirmationState.isConfirmed(.refreshPrices)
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
        selectRangePreset(.all)
    }

    /// Selects a CC Switch date range preset (`Today`, `24H`, `7D`, `14D`, `30D`, `All`) with O(1) cache lookup.
    public func selectRangePreset(_ preset: UsageRangePreset) {
        guard selectedRangePreset != preset else { return }
        selectedRangePreset = preset
        let mappedRange = preset.equivalentTimeRange
        if selectedTimeRange != mappedRange {
            suppressSelectedTimeRangeSync = true
            selectedTimeRange = mappedRange
            suppressSelectedTimeRangeSync = false
        }
        applySelectedTimeRangeChange()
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
        selectedRequestModelFilter != nil || requestTimingFilter != .all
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
        var changed = false
        if selectedRequestModelFilter != nil {
            selectedRequestModelFilter = nil
            changed = true
        }
        if requestTimingFilter != .all {
            requestTimingFilter = .all
            changed = true
        }
        if !changed {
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
        inspectedRequestKey = key
    }

    public func dismissRequestDetail() {
        inspectedRequestKey = nil
    }

    public func copyRequestSummary(_ record: UsageRequestRecord, l10n: L10n) {
        let text = Self.formatRequestSummaryText(record)
        copyToPasteboard(text)
        _ = HimalayaToastCenter.shared.show(l10n.usageRequestSummaryCopied, tone: .success)
    }

    public func copyRequestJSON(_ record: UsageRequestRecord, l10n: L10n) {
        let text = Self.formatRequestJSON(record)
        copyToPasteboard(text)
        _ = HimalayaToastCenter.shared.show(l10n.usageRequestJSONCopied, tone: .success)
    }

    public func copyRequestField(_ value: String, toastMessage: String) {
        copyToPasteboard(value)
        _ = HimalayaToastCenter.shared.show(toastMessage, tone: .success)
    }

    private func copyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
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

        if case .running(let activeSeconds, _) = autoRefreshState, activeSeconds == seconds {
            return
        }

        stopAutoRefreshLoop()
        autoRefreshGeneration &+= 1
        if autoRefreshGeneration == 0 {
            autoRefreshGeneration = 1
        }
        let gen = autoRefreshGeneration
        autoRefreshState = .running(intervalSeconds: seconds, generation: gen)

        let sleepProvider = autoRefreshSleepProvider
        let loopTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    if let sleepProvider {
                        try await sleepProvider(seconds)
                    } else {
                        try await Task.sleep(for: .seconds(seconds))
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

    private func stopAutoRefreshLoop() {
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

    private nonisolated static func formatShortClockTime(_ date: Date) -> String {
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
              requestSortKey == .timeDescending,
              let prepared = preparedIndex,
              prepared.key == activeSnapshotKey,
              let idx = prepared.index.recordIndexByKey[key],
              idx < filteredRequests.count else {
            return nil
        }
        return idx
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
            windowCount: snapshot.requests.count,
            range: snapshot.timeRange,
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
    /// Recomputes lazily only when `(rowDataRevision, activeOverviewMetric, selectedRangePreset, l10n.lang)` changes.
    public func trendChartSeries(l10n: L10n) -> UsageTrendSeriesSnapshot {
        let revision = rowDataRevision
        let metric = activeOverviewMetric
        let preset = selectedRangePreset
        if let cached = trendSeriesCache,
           cached.revision == revision,
           cached.metric == metric,
           cached.preset == preset,
           cached.language == l10n.lang {
            return cached.series
        }
        let built = buildTrendChartSeries(
            snapshot: snapshot,
            metric: metric,
            preset: preset,
            referenceDate: effectiveReferenceDate,
            l10n: l10n
        )
        trendSeriesCache = TrendSeriesCacheEntry(
            revision: revision,
            metric: metric,
            preset: preset,
            language: l10n.lang,
            series: built
        )
        return built
    }

    private func buildTrendChartSeries(
        snapshot: UsageAggregateSnapshot,
        metric: UsageOverviewMetric,
        preset: UsageRangePreset,
        referenceDate: Date,
        l10n: L10n
    ) -> UsageTrendSeriesSnapshot {
        let calendar = Calendar.current
        let useHourly = preset.isHourlyChart && (!snapshot.hourlyBuckets.isEmpty || snapshot.dailyBuckets.isEmpty)

        struct RawPoint {
            let id: String
            let axisLabel: String
            let tooltipLabel: String
            let requests: Int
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

            if preset == .today {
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
                            totalTokens: bucket?.totalTokens ?? 0,
                            totalCostUSD: bucket?.totalCostUSD ?? .zero,
                            cacheHitRate: bucket?.cacheHitRate
                        )
                    )
                }
            } else {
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

            let fixedDayCount: Int? = switch preset {
            case .days7: 7
            case .days14: 14
            case .days30: 30
            default: nil
            }

            if let dayCount = fixedDayCount {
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
                            totalTokens: bucket?.totalTokens ?? 0,
                            totalCostUSD: bucket?.totalCostUSD ?? .zero,
                            cacheHitRate: bucket?.cacheHitRate
                        )
                    )
                }
            } else {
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
                            totalTokens: bucket.totalTokens,
                            totalCostUSD: bucket.totalCostUSD,
                            cacheHitRate: bucket.cacheHitRate
                        )
                    )
                }
            }
        }

        var hasAnyData = false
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
            let metricValue: Double
            let formattedPrimary: String
            switch metric {
            case .cost:
                let costVal = max(0.0, NSDecimalNumber(decimal: pt.totalCostUSD).doubleValue)
                metricValue = costVal.isFinite ? costVal : 0.0
                formattedPrimary = Self.formatCostUSD(pt.totalCostUSD)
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
            let secondary = "\(Self.formatExactInteger(Int64(pt.requests))) \(l10n.usageRequestsShort) · \(Self.formatCostUSD(pt.totalCostUSD))"
            points.append(
                UsageTrendPointSnapshot(
                    id: pt.id,
                    axisLabel: pt.axisLabel,
                    tooltipLabel: pt.tooltipLabel,
                    value: metricValue,
                    hasData: metric == .hitRate ? (hasPointData && pt.cacheHitRate != nil) : hasPointData,
                    requestCount: pt.requests,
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
            hasAnyData: hasAnyData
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

    /// CC Switch estimated throughput: `≈60 tok/s` (`>= 1` integer, `< 1` 1 decimal).
    public nonisolated static func formatCCSwitchEstimatedSpeed(_ tps: Double?) -> String {
        guard let tps, tps.isFinite, tps > 0 else {
            return "—"
        }
        if tps >= 1.0 {
            let rounded = Int64(tps.rounded(.toNearestOrEven))
            return "≈\(formatExactInteger(rounded)) tok/s"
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
        let speed = formatSpeedWithUnit(record.decodeTokensPerSecond)
        let ttft = formatLatencyMs(record.ttftMs.map(Double.init))
        let tokens = formatExactInteger(record.totalTokens)
        let cost = formatDetailedCostUSD(record.totalCostUSD)
        return "\(time) | \(record.displayName) (#\(record.turnKey.stepIndex)) | \(speed) | TTFT \(ttft) | Tokens \(tokens) (in \(formatExactInteger(record.inputTokens)) / out \(formatExactInteger(record.outputTokens)) / cacheR \(formatExactInteger(record.cacheReadTokens))) | Cost \(cost)"
    }

    public nonisolated static func formatRequestJSON(_ record: UsageRequestRecord) -> String {
        let time = formatRequestFullTime(record.timestamp)
        let decodeStr = record.decodeTokensPerSecond.map { String(format: "%.2f", locale: posixLocale, $0) } ?? "null"
        let e2eStr = record.e2eTokensPerSecond.map { String(format: "%.2f", locale: posixLocale, $0) } ?? "null"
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
          "timestamp": "\(time)",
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

    private func launchScanTask() {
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
                    return try await collectorRef.collect(now: referenceDate)
                }
                guard self.scanGeneration == gen else { return }
                guard !Task.isCancelled else {
                    self.activeScanTaskID = 0
                    self.scanTriggerOrigin = .none
                    self.restoreTelemetryStateAfterCancellation()
                    return
                }
                self.handleScanSucceeded(result)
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

    private func handleScanSucceeded(_ result: UsageCollectionResult) {
        activeScanTaskID = 0
        hasLoggedPermissionDenied = false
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
        let contentUnchanged: Bool = {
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
                    // Check custom preset (.today / .days14) boundary as well.
                    if selectedRangePreset.directTimeRange == nil {
                        let livePresetCount = prepared.index.windowCount(for: selectedRangePreset, now: result.collectedAt)
                        if presetSnapshotCache[selectedRangePreset]?.windowCount != livePresetCount
                            || snapshot.requests.count != livePresetCount {
                            commitPresetFromPreparedIndex(
                                index: prepared.index,
                                cacheKey: currentKey,
                                preset: selectedRangePreset,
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
            rawTurns = result.turns
            releaseInBackground(oldTurns)
            lastHandledContentRevision = result.contentRevision
            rawTurnsGeneration &+= 1
            presetSnapshotCache.removeAll(keepingCapacity: true)
            rebuildPreparedIndexAndApply(now: result.collectedAt)
        }

        logApp(
            .info,
            "Usage scan completed (turns=\(result.turns.count), dbs=\(result.scannedDatabases), transcripts=\(result.scannedTranscripts), cacheHits=\(result.cacheHits), busySkipped=\(result.skippedBusyDatabases))"
        )

        let nextEffect = telemetryMachine.transition(event: .scanSucceeded(isEmpty: rawTurns.isEmpty))
        syncPermissionRecheckMonitoring()
        syncAutoRefreshLoop()
        if nextEffect == .startScan {
            launchScanTask()
            return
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
        let reason: PricingRefreshFailureKind = (error as? PricingRefreshError)?.failureKind ?? .networkError
        lastPricingErrorMessage = error.localizedDescription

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

    /// Handles interactive `24H` / `7D` / `30D` / `All` switches with O(1) synchronous lookup from
    /// `precomputedRanges` validated by exact O(log N) boundary counts (`windowCounts(now:)`), eliminating
    /// both arbitrary wall-clock expiry cliffs and rapid-click cancellation storms.
    private func applySelectedTimeRangeChange() {
        if rawTurns.isEmpty, let overrideSnapshot {
            commitOverrideSnapshot(overrideSnapshot)
            return
        }

        let cacheKey = currentPreparedCacheKey
        let refDate = effectiveReferenceDate
        let activePreset = selectedRangePreset

        // Custom preset fast path (`.today`, `.days14`): O(1) cache hit validated by O(log N) prefix count.
        if activePreset.directTimeRange == nil, let prepared = preparedIndex, prepared.key == cacheKey {
            commitPresetFromPreparedIndex(
                index: prepared.index,
                cacheKey: cacheKey,
                preset: activePreset,
                now: refDate
            )
            return
        }

        // Fast path 1 (99.9%+ of clicks): O(log N) exact boundary verification against precomputed 4-range cache.
        if let cached = precomputedRanges, cached.key == cacheKey {
            if overrideReferenceDate != nil {
                let targetSnapshot = cached.bundle[selectedTimeRange]
                let options = cached.modelOptionsByRange[selectedTimeRange] ?? []
                commitActiveWindowSnapshot(
                    targetSnapshot,
                    preSortedModels: (sortKey == .costDescending) ? targetSnapshot.models : nil,
                    modelOptions: options,
                    resetScroll: false
                )
                return
            }
            if let prepared = preparedIndex, prepared.key == cacheKey {
                let liveCounts = prepared.index.windowCounts(now: refDate)
                if cached.bundle.windowCounts == liveCounts
                    || cached.bundle.windowCounts[selectedTimeRange] == liveCounts[selectedTimeRange] {
                    // The clicked range's exact record prefix is unchanged — zero reslice, O(1) instant commit.
                    let targetSnapshot = cached.bundle[selectedTimeRange]
                    let options = cached.modelOptionsByRange[selectedTimeRange] ?? []
                    commitActiveWindowSnapshot(
                        targetSnapshot,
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
                    upTo: selectedTimeRange,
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
        // the live `selectedRangePreset` / `selectedTimeRange` upon completion instead of restarting.
        if aggregationTask != nil {
            return
        }

        rebuildPreparedIndexAndApply(now: refDate)
    }

    private func commitPresetFromPreparedIndex(
        index: UsagePreparedIndex,
        cacheKey: PreparedCacheKey,
        preset: UsageRangePreset,
        now refDate: Date
    ) {
        let liveCount = index.windowCount(for: preset, now: refDate)
        if let cached = presetSnapshotCache[preset],
           cached.key == cacheKey,
           cached.windowCount == liveCount {
            activeSnapshotKey = cacheKey
            commitActiveWindowSnapshot(
                cached.snapshot,
                preSortedModels: (sortKey == .costDescending) ? cached.snapshot.models : nil,
                modelOptions: cached.modelOptions,
                resetScroll: false
            )
            return
        }
        let computed = index.aggregate(preset: preset, now: refDate)
        let options = Self.buildModelFilterOptions(from: computed.models)
        presetSnapshotCache[preset] = PresetSnapshotCacheEntry(
            key: cacheKey,
            windowCount: liveCount,
            snapshot: computed,
            modelOptions: options
        )
        activeSnapshotKey = cacheKey
        commitActiveWindowSnapshot(
            computed,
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
        let activeCatalog = catalog
        let cacheKey = currentPreparedCacheKey
        let referenceDate = now ?? effectiveReferenceDate

        if turns.isEmpty {
            let empty = UsageAggregateSnapshot.empty(timeRange: selectedTimeRange, generatedAt: referenceDate)
            replacePreparedIndex(with: nil)
            replacePrecomputedRanges(with: nil)
            clearDerivedDataCaches()
            activeSnapshotKey = cacheKey
            commitActiveWindowSnapshot(empty, modelOptions: [], resetScroll: false)
            return
        }

        // Offload large batch index + 4-range precomputation (500+ turns) off @MainActor while
        // keeping small/test datasets synchronous and deterministic.
        if enableIO && turns.count >= Self.backgroundAggregationThreshold {
            let gen = aggregationGeneration
            let expectedPreset = selectedRangePreset
            let expectedRange = selectedTimeRange
            let expectedTab = activeTab
            let expectedModelSort = sortKey
            let expectedModelFilter = selectedRequestModelFilter
            let expectedTimingFilter = requestTimingFilter
            let expectedReqSort = requestSortKey
            inFlightRebuildKey = cacheKey

            let task = Task.detached(priority: .userInitiated) { [weak self] in
                guard !Task.isCancelled else { return }
                let index = UsageAggregator.prepareIndex(
                    turns: turns,
                    catalog: activeCatalog,
                    assumeDeduplicated: true
                )
                guard !Task.isCancelled else { return }
                let bundle = index.aggregateAllRanges(now: referenceDate)
                let optionsByRange = Self.buildModelFilterOptionsByRange(from: bundle)
                guard !Task.isCancelled else { return }

                let prePresetEntry: PresetSnapshotCacheEntry?
                let expectedSnapshot: UsageAggregateSnapshot
                let preOptions: [UsageRequestModelFilterOption]
                if expectedPreset.directTimeRange == nil {
                    let presetSnap = index.aggregate(preset: expectedPreset, now: referenceDate)
                    let presetOpts = Self.buildModelFilterOptions(from: presetSnap.models)
                    let presetCount = index.windowCount(for: expectedPreset, now: referenceDate)
                    prePresetEntry = PresetSnapshotCacheEntry(
                        key: cacheKey,
                        windowCount: presetCount,
                        snapshot: presetSnap,
                        modelOptions: presetOpts
                    )
                    expectedSnapshot = presetSnap
                    preOptions = presetOpts
                } else {
                    prePresetEntry = nil
                    expectedSnapshot = bundle[expectedRange]
                    preOptions = optionsByRange[expectedRange] ?? []
                }

                let preSortedModels = (expectedModelSort == .costDescending)
                    ? expectedSnapshot.models
                    : expectedSnapshot.sortedModels(by: expectedModelSort)
                let preEffectiveFilter: String? = {
                    guard let expectedModelFilter else { return nil }
                    return preOptions.contains(where: { $0.canonicalFamilyID == expectedModelFilter }) ? expectedModelFilter : nil
                }()
                let shouldPrecomputeRequests = (expectedTab == .requests)
                    || (preEffectiveFilter == nil && expectedTimingFilter == .all && expectedReqSort == .timeDescending)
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
                    if let prePresetEntry {
                        self.presetSnapshotCache[expectedPreset] = prePresetEntry
                    }
                    self.activeSnapshotKey = cacheKey

                    let livePreset = self.selectedRangePreset
                    if livePreset == expectedPreset && self.sortKey == expectedModelSort {
                        self.commitActiveWindowSnapshot(
                            expectedSnapshot,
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
                    } else if livePreset.directTimeRange == nil {
                        self.commitPresetFromPreparedIndex(
                            index: index,
                            cacheKey: cacheKey,
                            preset: livePreset,
                            now: referenceDate
                        )
                    } else {
                        let liveRange = self.selectedTimeRange
                        let liveSnapshot = bundle[liveRange]
                        let liveOptions = optionsByRange[liveRange] ?? []
                        self.commitActiveWindowSnapshot(
                            liveSnapshot,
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

        let index = UsageAggregator.prepareIndex(
            turns: turns,
            catalog: activeCatalog,
            assumeDeduplicated: true
        )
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
        if selectedRangePreset.directTimeRange == nil {
            commitPresetFromPreparedIndex(
                index: index,
                cacheKey: cacheKey,
                preset: selectedRangePreset,
                now: referenceDate
            )
        } else {
            let initialSnapshot = bundle[selectedTimeRange]
            commitActiveWindowSnapshot(
                initialSnapshot,
                preSortedModels: (sortKey == .costDescending) ? initialSnapshot.models : nil,
                modelOptions: optionsByRange[selectedTimeRange] ?? [],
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
                // Identical reslice already in flight — let it finish and commit the live `selectedTimeRange`.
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
                    if self.selectedRangePreset.directTimeRange == nil {
                        self.commitPresetFromPreparedIndex(
                            index: index,
                            cacheKey: cacheKey,
                            preset: self.selectedRangePreset,
                            now: referenceDate
                        )
                        return
                    }
                    let liveRange = self.selectedTimeRange
                    let liveSnapshot = bundle[liveRange]
                    let alreadyShowingExactSnapshot = self.activeSnapshotKey == cacheKey
                        && self.snapshot.timeRange == liveRange
                        && self.snapshot.requests.count == liveSnapshot.requests.count
                    self.activeSnapshotKey = cacheKey
                    if alreadyShowingExactSnapshot {
                        return
                    }
                    self.commitActiveWindowSnapshot(
                        liveSnapshot,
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
        let liveSnapshot = bundle[selectedTimeRange]
        let alreadyShowingExactSnapshot = activeSnapshotKey == cacheKey
            && snapshot.timeRange == selectedTimeRange
            && snapshot.requests.count == liveSnapshot.requests.count
        activeSnapshotKey = cacheKey
        if alreadyShowingExactSnapshot {
            return
        }
        commitActiveWindowSnapshot(
            liveSnapshot,
            preSortedModels: (sortKey == .costDescending) ? liveSnapshot.models : nil,
            modelOptions: optionsByRange[selectedTimeRange] ?? [],
            resetScroll: false
        )
    }

    /// Smoke/test helper for exercising real `UsageViewModel` ingestion & time-range switching
    /// with deterministic synthetic turn sets without touching host disk paths.
    internal func loadSyntheticTurnsForSmoke(_ turns: [RawUsageTurn], collectedAt: Date) {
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
                contentRevision: nextRev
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
                contentRevision: lastHandledContentRevision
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
        trendSeriesCache = nil
        presetSnapshotCache.removeAll(keepingCapacity: true)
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

    private func commitActiveWindowSnapshot(
        _ updated: UsageAggregateSnapshot,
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
           selectedRequestModelFilter == preFiltered.modelFilter,
           requestTimingFilter == preFiltered.timingFilter,
           requestSortKey == preFiltered.sortKey {
            if preFiltered.modelFilter != nil
                || preFiltered.timingFilter != .all
                || preFiltered.sortKey != .timeDescending {
                let queryKey = RequestQueryCacheKey(
                    snapshotKey: activeSnapshotKey,
                    windowCount: updated.requests.count,
                    modelFilter: preFiltered.modelFilter,
                    timingFilter: preFiltered.timingFilter,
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
        clearStaleOnAsyncStart: Bool = false
    ) {
        cancelPendingRequestFilter()

        let sourceRequests = snapshot.requests
        let modelFilter = selectedRequestModelFilter
        let timingFilter = requestTimingFilter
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
            reconcileRequestSelections()
            requestDataRevision &+= 1
            if resetScroll {
                requestScrollToTopToken &+= 1
            }
            return
        }

        // Fast path 1: default `.timeDescending` with no filters is an O(1) zero-copy reference pass.
        if modelFilter == nil && timingFilter == .all && reqSort == .timeDescending {
            if requestQueryState != .synchronized {
                requestQueryState = .synchronized
            }
            let oldFiltered = filteredRequests
            filteredRequests = sourceRequests
            if oldFiltered.count >= 1_000 {
                releaseInBackground(oldFiltered)
            }
            reconcileRequestSelections()
            requestDataRevision &+= 1
            if resetScroll {
                requestScrollToTopToken &+= 1
            }
            return
        }

        // Fast path 2: O(1) hit in bounded per-window request query cache (eliminates repeated sorting/filtering
        // when toggling 24H / 7D / 30D / All with cost/speed/token sorts or filters active).
        let queryKey = RequestQueryCacheKey(
            snapshotKey: activeSnapshotKey,
            windowCount: sourceRequests.count,
            modelFilter: modelFilter,
            timingFilter: timingFilter,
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
            reconcileRequestSelections()
            requestDataRevision &+= 1
            if resetScroll {
                requestScrollToTopToken &+= 1
            }
            return
        }

        // Fast path 3: when viewing the Models tab in live interactive mode (`enableIO == true`), defer
        // uncached filter/sort work until the user opens the Requests tab so 24H/7D/30D/All clicks stay O(1).
        if enableIO && activeTab == .models {
            let mergedReset: Bool = if case .deferred(let existingReset) = requestQueryState {
                existingReset || resetScroll
            } else {
                resetScroll
            }
            requestQueryState = .deferred(resetScroll: mergedReset)
            reconcileRequestSelections()
            return
        }

        // Offload any uncached filter or sort on large request sets while keeping Hero metrics & Models table synchronous.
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
                guard !Task.isCancelled else { return }
                let computed = UsageAggregator.filterAndSortRequests(
                    sourceRequests,
                    modelFamilyID: modelFilter,
                    timingFilter: timingFilter,
                    sortKey: reqSort,
                    assumePreSortedByTimeDescending: true
                )
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard !Task.isCancelled, let self, self.requestFilterGeneration == gen else { return }
                    self.requestFilterTask = nil
                    self.setManagedTask(nil, for: .requestFilter)
                    self.requestQueryState = .synchronized
                    if self.activeSnapshotKey == queryKey.snapshotKey {
                        self.cacheRequestQueryResult(computed, for: queryKey)
                    }
                    let oldFiltered = self.filteredRequests
                    self.filteredRequests = computed
                    if oldFiltered.count >= 1_000 {
                        self.releaseInBackground(oldFiltered)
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
            assumePreSortedByTimeDescending: true
        )
        cacheRequestQueryResult(computed, for: queryKey)
        let oldFiltered = filteredRequests
        filteredRequests = computed
        if oldFiltered.count >= 1_000 {
            releaseInBackground(oldFiltered)
        }
        reconcileRequestSelections()
        requestDataRevision &+= 1
        if resetScroll {
            requestScrollToTopToken &+= 1
        }
    }

    private func lookupRequestInActiveWindow(for key: TurnKey) -> UsageRequestRecord? {
        if let prepared = preparedIndex, prepared.key == activeSnapshotKey {
            return prepared.index.record(for: key, inWindowCount: snapshot.requests.count)
        }
        return overrideRequestByKey[key]
    }

    private func matchesActiveRequestFilters(_ record: UsageRequestRecord) -> Bool {
        if let modelFilter = selectedRequestModelFilter, record.canonicalFamilyID != modelFilter {
            return false
        }
        if requestTimingFilter == .timedOnly && record.decodeTokensPerSecond == nil {
            return false
        }
        return true
    }

    private func reconcileRequestSelections() {
        if let inspected = inspectedRequestKey, lookupRequestInActiveWindow(for: inspected) == nil {
            inspectedRequestKey = nil
        }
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
        trendSeriesCache = nil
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
                decodeSpeedValue: Self.formatSpeedWithUnit(model.decodeTokensPerSecond),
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
                decodeSpeedText: Self.formatSpeedWithUnit(model.decodeTokensPerSecond),
                estimatedSpeedText: Self.formatCCSwitchEstimatedSpeed(model.estimatedTokensPerSecond),
                ttftText: ttftDisplay,
                ccSwitchTTFTText: Self.formatCCSwitchSeconds(model.medianTTFTMs),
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

    private func clearConfirmationIfShowing(_ kind: UsageConfirmationKind) {
        guard confirmationState.isConfirmed(kind) else { return }
        confirmationTask?.cancel()
        confirmationTask = nil
        setManagedTask(nil, for: .confirmation)
        confirmationState = .none
    }

    private func flashConfirmation(_ kind: UsageConfirmationKind) {
        confirmationTask?.cancel()
        confirmationGeneration &+= 1
        if confirmationGeneration == 0 {
            confirmationGeneration = 1
        }
        let gen = confirmationGeneration
        confirmationState = .confirmed(kind, generation: gen)

        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Self.confirmationDurationMs))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.confirmationTask = nil
            self.setManagedTask(nil, for: .confirmation)
            if case .confirmed(_, let activeGen) = self.confirmationState, activeGen == gen {
                self.confirmationState = .none
            }
        }
        confirmationTask = task
        setManagedTask(task, for: .confirmation)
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
