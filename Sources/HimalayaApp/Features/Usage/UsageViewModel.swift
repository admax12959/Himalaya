import AppKit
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
    public private(set) var telemetryMachine: UsageTelemetryMachine
    public private(set) var pricingMachine: PricingCatalogMachine
    public private(set) var activationState: UsageActivationState
    public private(set) var confirmationState: UsageConfirmationState = .none
    public private(set) var activeScanTaskID: UInt64 = 0

    // Observable telemetry & pricing projections
    public private(set) var snapshot: UsageAggregateSnapshot
    public private(set) var sortedModels: [ModelUsageSummary]
    public private(set) var catalog: PricingCatalog
    public private(set) var rowDataRevision: UInt64 = 0
    public private(set) var lastPricingRefreshedAt: Date?
    public private(set) var backoffUntil: Date?
    public private(set) var lastScanErrorMessage: String?
    public private(set) var lastPricingErrorMessage: String?
    public private(set) var lastCollectionResult: UsageCollectionResult?

    public var selectedTimeRange: UsageTimeRange {
        didSet {
            guard selectedTimeRange != oldValue else { return }
            reaggregateInMemory()
        }
    }

    public var sortKey: UsageModelSortKey {
        didSet {
            guard sortKey != oldValue else { return }
            resortInMemory()
        }
    }

    public let enableIO: Bool

    @ObservationIgnored private let proxyHub: ProxyHubViewModel?
    @ObservationIgnored private let collector: AntigravityUsageCollector
    @ObservationIgnored private let pricingService: ModelPricingService
    @ObservationIgnored private let overrideSnapshot: UsageAggregateSnapshot?
    @ObservationIgnored private let overrideReferenceDate: Date?

    @ObservationIgnored private var rawTurns: [RawUsageTurn] = []
    @ObservationIgnored private var rowSnapshotCache: (revision: UInt64, language: ResolvedLanguage, rows: [UsageModelRowSnapshot])?
    @ObservationIgnored private var scanTriggerOrigin: UsageTriggerOrigin = .none
    @ObservationIgnored private var pricingTriggerOrigin: UsageTriggerOrigin = .none
    @ObservationIgnored private var nextScanTaskID: UInt64 = 0
    @ObservationIgnored private var confirmationGeneration: UInt64 = 0

    @ObservationIgnored private var confirmationTask: Task<Void, Never>?
    @ObservationIgnored private var backoffTask: Task<Void, Never>?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var pricingTask: Task<Void, Never>?
    @ObservationIgnored private var hydrationTask: Task<Void, Never>?
    @ObservationIgnored private let permissionPollTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    @ObservationIgnored private let didBecomeActiveTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    @ObservationIgnored private var permissionMonitorState: UsagePermissionMonitorState = .inactive
    @ObservationIgnored private var viewVisibilityState: UsageVisibilityState = .hidden
    public private(set) var lastValidSnapshotAt: Date?

    private enum UsageVisibilityState: Equatable {
        case hidden
        case visible
    }

    public init(
        proxyHub: ProxyHubViewModel? = nil,
        paths: AppSupportPaths = AppSupportPaths(),
        enableIO: Bool = true,
        collector: AntigravityUsageCollector? = nil,
        pricingService: ModelPricingService? = nil,
        overrideSnapshot: UsageAggregateSnapshot? = nil,
        overridePricingBaseline: PricingCatalogMachine.Baseline? = nil,
        overridePricingRefreshedAt: Date? = nil,
        overrideReferenceDate: Date? = nil
    ) {
        self.proxyHub = proxyHub
        self.enableIO = enableIO
        self.overrideSnapshot = overrideSnapshot
        self.overrideReferenceDate = overrideReferenceDate ?? overrideSnapshot?.generatedAt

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
            self.sortedModels = overrideSnapshot.sortedModels(by: .costDescending)
            self.telemetryMachine = UsageTelemetryMachine(initialState: .ready(presence: presence))
            self.pricingMachine = PricingCatalogMachine(
                initialState: .idle(overridePricingBaseline ?? .remoteCached(source: .modelsDev, isStale: false))
            )
            self.lastPricingRefreshedAt = overridePricingRefreshedAt ?? overrideSnapshot.generatedAt
            self.lastValidSnapshotAt = overrideSnapshot.isEmpty ? nil : overrideSnapshot.generatedAt
            self.activationState = .active
        } else {
            self.selectedTimeRange = .days7
            let empty = UsageAggregateSnapshot.empty(timeRange: .days7)
            self.snapshot = empty
            self.sortedModels = []
            self.telemetryMachine = UsageTelemetryMachine(initialState: .idle)
            self.pricingMachine = PricingCatalogMachine(
                initialState: .idle(overridePricingBaseline ?? .bundledOnly)
            )
            self.lastPricingRefreshedAt = overridePricingRefreshedAt
            self.lastValidSnapshotAt = nil
            self.activationState = .dormant
        }
    }

    deinit {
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

    /// Authoritative sidebar status dot tone for `.usage`.
    public var sidebarBadgeTone: StatusDotTone? {
        if telemetryMachine.errorKind != nil {
            return .red
        }
        if snapshot.hasUnpricedTurns || pricingMachine.backoffReason != nil {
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

    // MARK: - Visibility & Full Disk Access Auto-Recheck Loop

    public func setVisible(_ visible: Bool) {
        let next: UsageVisibilityState = visible ? .visible : .hidden
        guard viewVisibilityState != next else { return }
        viewVisibilityState = next
        syncPermissionRecheckMonitoring()
    }

    public func resetTimeRangeFilter() {
        selectedTimeRange = .all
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
        catalog.resolvePricing(
            for: summary.canonicalFamilyID,
            displayLabel: summary.displayName,
            at: summary.latestPricedTimestamp ?? effectiveReferenceDate
        )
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
        let built = buildRowSnapshots(models: sortedModels, l10n: l10n)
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
        let value = NSDecimalNumber(decimal: rate).doubleValue
        guard value.isFinite else { return "—" }
        if value == 0 {
            return "$0"
        }
        if value < 0.10 {
            let formatted = String(format: "%.3f", locale: posixLocale, value)
            let trimmed = formatted.hasSuffix("0") ? String(formatted.dropLast()) : formatted
            return "$\(trimmed)"
        }
        return String(format: "$%.2f", locale: posixLocale, value)
    }

    public nonisolated static func formatCompactTokens(_ count: Int64) -> String {
        let clamped = max(0, count)
        if clamped < 1_000 {
            return "\(clamped)"
        }
        if clamped < 100_000 {
            return String(format: "%.1fK", locale: posixLocale, Double(clamped) / 1_000.0)
        }
        if clamped < 1_000_000 {
            return String(format: "%.0fK", locale: posixLocale, Double(clamped) / 1_000.0)
        }
        if clamped < 100_000_000 {
            return String(format: "%.2fM", locale: posixLocale, Double(clamped) / 1_000_000.0)
        }
        if clamped < 1_000_000_000 {
            return String(format: "%.1fM", locale: posixLocale, Double(clamped) / 1_000_000.0)
        }
        return String(format: "%.2fB", locale: posixLocale, Double(clamped) / 1_000_000_000.0)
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
        return String(format: "%.1f%%", locale: posixLocale, clampedPct)
    }

    public nonisolated static func formatSpeedNumber(_ tokPerSec: Double?) -> String {
        guard let tokPerSec, tokPerSec.isFinite, tokPerSec > 0 else {
            return "—"
        }
        return String(format: "%.1f", locale: posixLocale, tokPerSec)
    }

    public nonisolated static func formatSpeedWithUnit(_ tokPerSec: Double?) -> String {
        guard let tokPerSec, tokPerSec.isFinite, tokPerSec > 0 else {
            return "—"
        }
        return String(format: "%.1f tok/s", locale: posixLocale, tokPerSec)
    }

    public nonisolated static func formatLatencyMs(_ ms: Double?) -> String {
        guard let ms, ms.isFinite, ms >= 0 else {
            return "—"
        }
        if ms < 1_000.0 {
            return "\(Int(ms.rounded()))ms"
        }
        return String(format: "%.2fs", locale: posixLocale, ms / 1_000.0)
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
        self.catalog = hydratedCatalog
        self.lastPricingRefreshedAt = refreshedAt
        if let source {
            _ = pricingMachine.transition(event: .hydratedFromDisk(source: source, isStale: isStale))
        }
        if !rawTurns.isEmpty {
            reaggregateInMemory()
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
        rawTurns = result.turns
        lastCollectionResult = result
        lastScanErrorMessage = nil
        if !result.turns.isEmpty {
            lastValidSnapshotAt = result.collectedAt
        }
        reaggregateInMemory(now: result.collectedAt)

        logApp(
            .info,
            "Usage scan completed (turns=\(result.turns.count), dbs=\(result.scannedDatabases), transcripts=\(result.scannedTranscripts), cacheHits=\(result.cacheHits), busySkipped=\(result.skippedBusyDatabases))"
        )

        let nextEffect = telemetryMachine.transition(event: .scanSucceeded(isEmpty: rawTurns.isEmpty))
        syncPermissionRecheckMonitoring()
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

        catalog = outcome.catalog
        lastPricingRefreshedAt = outcome.refreshedAt
        // Re-aggregate instantaneously in memory using updated catalog — ZERO disk rescan.
        reaggregateInMemory()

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

    private func reaggregateInMemory(now: Date? = nil) {
        if rawTurns.isEmpty, let overrideSnapshot {
            snapshot = overrideSnapshot
            sortedModels = overrideSnapshot.sortedModels(by: sortKey)
            bumpRowDataRevision()
            return
        }
        let referenceDate = now ?? effectiveReferenceDate
        let updated = UsageAggregator.aggregate(
            turns: rawTurns,
            catalog: catalog,
            timeRange: selectedTimeRange,
            now: referenceDate
        )
        snapshot = updated
        sortedModels = updated.sortedModels(by: sortKey)
        bumpRowDataRevision()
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
