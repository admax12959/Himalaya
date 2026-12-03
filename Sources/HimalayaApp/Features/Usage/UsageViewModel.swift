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
    public let ttftText: String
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
        ttftText: String,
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
        self.ttftText = ttftText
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
    public let overallCacheHitRate: Double?
    public let weightedDecodeTokensPerSecond: Double?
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
        self.overallCacheHitRate = snapshot.overallCacheHitRate
        self.weightedDecodeTokensPerSecond = snapshot.weightedDecodeTokensPerSecond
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

    public var selectedTimeRange: UsageTimeRange {
        didSet {
            guard selectedTimeRange != oldValue else { return }
            applySelectedTimeRangeChange()
        }
    }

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

    @ObservationIgnored private let proxyHub: ProxyHubViewModel?
    @ObservationIgnored private let preferencesController: AppPreferencesController?
    @ObservationIgnored private let collector: AntigravityUsageCollector
    @ObservationIgnored private let pricingService: ModelPricingService
    @ObservationIgnored private let overrideSnapshot: UsageAggregateSnapshot?
    @ObservationIgnored private let overrideReferenceDate: Date?
    @ObservationIgnored private let autoRefreshSleepProvider: (@Sendable (Int) async throws -> Void)?

    @ObservationIgnored private var rawTurns: [RawUsageTurn] = []
    @ObservationIgnored private var rawTurnsGeneration: UInt64 = 0
    @ObservationIgnored private var catalogGeneration: UInt64 = 0
    @ObservationIgnored private var lastHandledContentRevision: UInt64?
    @ObservationIgnored private var activeSnapshotKey: PreparedCacheKey = PreparedCacheKey(turnsGeneration: 0, catalogGeneration: 0)
    @ObservationIgnored private var preparedIndex: (key: PreparedCacheKey, index: UsagePreparedIndex)?
    @ObservationIgnored private var precomputedRanges: PrecomputedRangesCache?
    @ObservationIgnored private var inFlightReslice: InFlightReslice?
    @ObservationIgnored private var overrideRequestByKey: [TurnKey: UsageRequestRecord] = [:]
    @ObservationIgnored private var rowSnapshotCache: (revision: UInt64, language: ResolvedLanguage, rows: [UsageModelRowSnapshot])?
    @ObservationIgnored private var rowSnapshotsByKey: [RowSnapshotCacheKey: [UsageModelRowSnapshot]] = [:]
    @ObservationIgnored private var resolvedPricingCache: [ResolvedPricingCacheKey: ResolvedModelPricing?] = [:]
    @ObservationIgnored private var requestQueryCache: [RequestQueryCacheKey: [UsageRequestRecord]] = [:]
    @ObservationIgnored private var requestQueryCacheOrder: [RequestQueryCacheKey] = []
    @ObservationIgnored private var scanTriggerOrigin: UsageTriggerOrigin = .none
    @ObservationIgnored private var pricingTriggerOrigin: UsageTriggerOrigin = .none
    @ObservationIgnored private var nextScanTaskID: UInt64 = 0
    @ObservationIgnored private var confirmationGeneration: UInt64 = 0
    @ObservationIgnored private var aggregationGeneration: UInt64 = 0
    @ObservationIgnored private var requestFilterGeneration: UInt64 = 0
    @ObservationIgnored private var autoRefreshGeneration: UInt64 = 0

    @ObservationIgnored private var confirmationTask: Task<Void, Never>?
    @ObservationIgnored private var backoffTask: Task<Void, Never>?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var pricingTask: Task<Void, Never>?
    @ObservationIgnored private var hydrationTask: Task<Void, Never>?
    @ObservationIgnored private var aggregationTask: Task<Void, Never>?
    @ObservationIgnored private var requestFilterTask: Task<Void, Never>?
    @ObservationIgnored private let autoRefreshTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    @ObservationIgnored private let permissionPollTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    @ObservationIgnored private let didBecomeActiveTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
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
        autoRefreshSleepProvider: (@Sendable (Int) async throws -> Void)? = nil
    ) {
        self.proxyHub = proxyHub
        self.preferencesController = preferencesController
        self.enableIO = enableIO
        self.overrideSnapshot = overrideSnapshot
        self.overrideReferenceDate = overrideReferenceDate ?? overrideSnapshot?.generatedAt
        self.autoRefreshSleepProvider = autoRefreshSleepProvider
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
            self.snapshot = overrideSnapshot
            self.heroMetrics = UsageHeroMetricSnapshot(from: overrideSnapshot)
            self.hasRequestsInWindow = !overrideSnapshot.requests.isEmpty
            self.sortedModels = overrideSnapshot.sortedModels(by: .costDescending)
            self.telemetryMachine = UsageTelemetryMachine(initialState: .ready(presence: presence))
            self.pricingMachine = PricingCatalogMachine(
                initialState: .idle(overridePricingBaseline ?? .remoteCached(source: .modelsDev, isStale: false))
            )
            self.lastPricingRefreshedAt = overridePricingRefreshedAt ?? overrideSnapshot.generatedAt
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
            self.selectedTimeRange = .days7
            let empty = UsageAggregateSnapshot.empty(timeRange: .days7)
            self.snapshot = empty
            self.heroMetrics = UsageHeroMetricSnapshot(from: empty)
            self.hasRequestsInWindow = false
            self.sortedModels = []
            self.telemetryMachine = UsageTelemetryMachine(initialState: .idle)
            self.pricingMachine = PricingCatalogMachine(
                initialState: .idle(overridePricingBaseline ?? .bundledOnly)
            )
            self.lastPricingRefreshedAt = overridePricingRefreshedAt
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
        autoRefreshTaskLock.withLock { task in
            task?.cancel()
            task = nil
        }
        permissionPollTaskLock.withLock { task in
            task?.cancel()
            task = nil
        }
        didBecomeActiveTaskLock.withLock { task in
            task?.cancel()
            task = nil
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

    /// Resolves the external-proxy network policy for public pricing catalog refreshes.
    /// Falls back to `.direct` when no valid external proxy is configured or the latest probe failed.
    public func resolvePricingNetworkPolicy() -> PricingNetworkPolicy {
        guard let proxyHub, (try? proxyHub.config.validate()) != nil else {
            return .direct
        }
        if case .completed(let report, _) = proxyHub.probeState, !report.isHealthy {
            return .direct
        }
        return .useProxy(proxyHub.config)
    }

    // MARK: - Visibility, Window Activity, Auto-Refresh & Full Disk Access Auto-Recheck Loop

    public func setVisible(_ visible: Bool) {
        let next: UsageVisibilityState = visible ? .visible : .hidden
        guard viewVisibilityState != next else { return }
        viewVisibilityState = next
        syncPermissionRecheckMonitoring()
        syncAutoRefreshLoop()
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
        selectedTimeRange = .all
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
                if !self.telemetryMachine.isScanning {
                    if self.activationState == .dormant {
                        self.activateIfNeeded()
                    } else if self.activationState == .active {
                        self.requestScan(origin: .automatic)
                    }
                }
            }
        }
        autoRefreshTaskLock.withLock { $0 = loopTask }
    }

    private func stopAutoRefreshLoop() {
        autoRefreshState = .stopped
        autoRefreshTaskLock.withLock { task in
            task?.cancel()
            task = nil
        }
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
        didBecomeActiveTaskLock.withLock { $0 = activeTask }

        let pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                guard self.viewVisibilityState == .visible,
                      self.telemetryMachine.errorKind == .permissionDenied
                else {
                    self.stopPermissionRecheckLoop()
                    return
                }
                if NSApp?.isActive == true && !self.telemetryMachine.isScanning {
                    self.requestScan(origin: .automatic)
                }
            }
        }
        permissionPollTaskLock.withLock { $0 = pollTask }
    }

    private func stopPermissionRecheckLoop() {
        permissionMonitorState = .inactive
        permissionPollTaskLock.withLock { task in
            task?.cancel()
            task = nil
        }
        didBecomeActiveTaskLock.withLock { task in
            task?.cancel()
            task = nil
        }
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
        hydrationTask = Task { [weak self] in
            guard let self else { return }
            let cached = await self.pricingService.loadCachedState(now: referenceDate)
            guard !Task.isCancelled else { return }
            self.completeHydration(
                catalog: cached.catalog,
                source: cached.source,
                isStale: cached.isStale,
                refreshedAt: cached.lastRefreshedAt
            )
        }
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
        activeScanTaskID = nextScanTaskID
        let referenceDate = effectiveReferenceDate
        scanTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.collector.collect(now: referenceDate)
                guard !Task.isCancelled else { return }
                self.handleScanSucceeded(result)
            } catch {
                guard !Task.isCancelled else { return }
                self.handleScanFailed(error)
            }
        }
    }

    private func handleScanSucceeded(_ result: UsageCollectionResult) {
        activeScanTaskID = 0
        lastCollectionResult = result
        lastScanErrorMessage = nil
        if !result.turns.isEmpty {
            lastValidSnapshotAt = result.collectedAt
        }

        let currentKey = currentPreparedCacheKey
        let turnsUnchanged: Bool = {
            guard result.scannedDatabases == 0,
                  result.scannedTranscripts == 0,
                  result.turns.count == rawTurns.count,
                  preparedIndex?.key == currentKey else {
                return false
            }
            if let rev = result.contentRevision, let lastRev = lastHandledContentRevision {
                return rev == lastRev
            }
            return result.turns == rawTurns
        }()

        if turnsUnchanged, let prepared = preparedIndex {
            // 100% cache hit with identical turns: skip full index rebuild and check exact O(log N) window boundaries.
            let liveCounts = prepared.index.windowCounts(now: result.collectedAt)
            if let cached = precomputedRanges,
               cached.key == currentKey,
               cached.bundle.windowCounts == liveCounts {
                // Zero turns crossed any 24H/7D/30D cutoff — existing 4-range bundle is bit-exact.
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
        } else {
            let oldTurns = rawTurns
            rawTurns = result.turns
            releaseInBackground(oldTurns)
            lastHandledContentRevision = result.contentRevision
            rawTurnsGeneration &+= 1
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

        Self.logger.error("Usage telemetry scan failed (\(kind.rawValue, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        logApp(.error, "Usage telemetry scan failed (\(kind.rawValue)): \(error.localizedDescription)")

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
        let policy = resolvePricingNetworkPolicy()

        logApp(.debug, "Starting pricing refresh (force=\(force), policy=\(Self.policyDescription(policy)))")

        let referenceDate = effectiveReferenceDate
        pricingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let outcome = try await self.pricingService.refreshRemote(policy: policy, now: referenceDate)
                guard !Task.isCancelled else { return }
                self.handlePricingRefreshSucceeded(outcome)
            } catch {
                guard !Task.isCancelled else { return }
                self.handlePricingRefreshFailed(error)
            }
        }
    }

    private func handlePricingRefreshSucceeded(_ outcome: PricingRefreshOutcome) {
        backoffTask?.cancel()
        backoffTask = nil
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

        backoffTask = Task { [weak self] in
            if interval > 0 {
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            self.backoffUntil = nil
            _ = self.pricingMachine.transition(event: .backoffElapsed)
        }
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
        // the live `selectedTimeRange` upon completion instead of restarting the full index build.
        if aggregationTask != nil {
            return
        }

        rebuildPreparedIndexAndApply(now: refDate)
    }

    private func cancelPendingAggregation() {
        aggregationTask?.cancel()
        aggregationTask = nil
        inFlightReslice = nil
        aggregationGeneration &+= 1
        if aggregationGeneration == 0 {
            aggregationGeneration = 1
        }
    }

    private func cancelPendingRequestFilter() {
        requestFilterTask?.cancel()
        requestFilterTask = nil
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
            let expectedRange = selectedTimeRange
            let expectedTab = activeTab
            let expectedModelSort = sortKey
            let expectedModelFilter = selectedRequestModelFilter
            let expectedTimingFilter = requestTimingFilter
            let expectedReqSort = requestSortKey

            aggregationTask = Task.detached(priority: .userInitiated) { [weak self] in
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

                let expectedSnapshot = bundle[expectedRange]
                let preSortedModels = (expectedModelSort == .costDescending)
                    ? expectedSnapshot.models
                    : expectedSnapshot.sortedModels(by: expectedModelSort)
                let preOptions = optionsByRange[expectedRange] ?? []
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
                    self.inFlightReslice = nil
                    self.replacePreparedIndex(with: (key: cacheKey, index: index))
                    self.replacePrecomputedRanges(with: rangeCache)
                    self.clearDerivedDataCaches()
                    self.activeSnapshotKey = cacheKey

                    let liveRange = self.selectedTimeRange
                    let liveSnapshot = bundle[liveRange]
                    let liveOptions = optionsByRange[liveRange] ?? []

                    if liveRange == expectedRange && self.sortKey == expectedModelSort {
                        self.commitActiveWindowSnapshot(
                            liveSnapshot,
                            preSortedModels: preSortedModels,
                            modelOptions: liveOptions,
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
                    } else {
                        self.commitActiveWindowSnapshot(
                            liveSnapshot,
                            preSortedModels: (self.sortKey == .costDescending) ? liveSnapshot.models : nil,
                            modelOptions: liveOptions,
                            resetScroll: false
                        )
                    }
                }
            }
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
        let initialSnapshot = bundle[selectedTimeRange]
        commitActiveWindowSnapshot(
            initialSnapshot,
            preSortedModels: (sortKey == .costDescending) ? initialSnapshot.models : nil,
            modelOptions: optionsByRange[selectedTimeRange] ?? [],
            resetScroll: false
        )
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

            aggregationTask = Task.detached(priority: taskPriority) { [weak self] in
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
                    self.inFlightReslice = nil
                    self.replacePrecomputedRanges(with: rangeCache)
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
            requestFilterTask = Task.detached(priority: .userInitiated) { [weak self] in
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
                ttftText: ttftDisplay,
                cacheHitText: Self.formatCacheHitRate(model.cacheHitRate),
                cacheFillFraction: cacheFraction,
                cacheTone: cacheTone,
                totalTokensText: Self.formatCompactTokens(model.totalTokens),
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

        confirmationTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Self.confirmationDurationMs))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            if case .confirmed(_, let activeGen) = self.confirmationState, activeGen == gen {
                self.confirmationState = .none
            }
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
        case .useProxy(let config):
            return "proxy(\(config.normalizedHost):\(config.effectiveSocksPort))"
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
