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

public enum UsageSpinnerRevealPhase: Sendable, Equatable {
    case hidden
    case waiting(generation: UInt64)
    case visible(generation: UInt64)

    public func isVisible(for generation: UInt64) -> Bool {
        generation != 0 && self == .visible(generation: generation)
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

private enum UsageTriggerOrigin: Sendable, Equatable {
    case none
    case automatic
    case manual
}

// MARK: - UsageViewModel

@MainActor
@Observable
public final class UsageViewModel {
    private nonisolated static let logger = Logger(subsystem: "dev.himalaya.app", category: "UsageViewModel")
    private nonisolated static let posixLocale = Locale(identifier: "en_US_POSIX")
    private nonisolated static let spinnerDelayMs: Int = 150
    private nonisolated static let confirmationDurationMs: Int = 1_200

    // Explicit formal state machines (zero loose boolean flags)
    public private(set) var telemetryMachine: UsageTelemetryMachine
    public private(set) var pricingMachine: PricingCatalogMachine
    public private(set) var activationState: UsageActivationState
    public private(set) var scanSpinnerPhase: UsageSpinnerRevealPhase = .hidden
    public private(set) var pricingSpinnerPhase: UsageSpinnerRevealPhase = .hidden
    public private(set) var confirmationState: UsageConfirmationState = .none

    // Observable telemetry & pricing projections
    public private(set) var snapshot: UsageAggregateSnapshot
    public private(set) var sortedModels: [ModelUsageSummary]
    public private(set) var catalog: PricingCatalog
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
    @ObservationIgnored private var scanTriggerOrigin: UsageTriggerOrigin = .none
    @ObservationIgnored private var pricingTriggerOrigin: UsageTriggerOrigin = .none
    @ObservationIgnored private var scanSpinnerGeneration: UInt64 = 0
    @ObservationIgnored private var pricingSpinnerGeneration: UInt64 = 0
    @ObservationIgnored private var confirmationGeneration: UInt64 = 0

    @ObservationIgnored private var scanSpinnerTask: Task<Void, Never>?
    @ObservationIgnored private var pricingSpinnerTask: Task<Void, Never>?
    @ObservationIgnored private var confirmationTask: Task<Void, Never>?
    @ObservationIgnored private var backoffTask: Task<Void, Never>?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var pricingTask: Task<Void, Never>?
    @ObservationIgnored private var hydrationTask: Task<Void, Never>?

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
            self.activationState = .dormant
        }
    }

    // MARK: - Derived Projections

    public var isScanning: Bool {
        telemetryMachine.isScanning
    }

    public var isRefreshingPrices: Bool {
        pricingMachine.isRefreshing
    }

    public var isScanSpinnerVisible: Bool {
        telemetryMachine.isScanning && scanSpinnerPhase.isVisible(for: scanSpinnerGeneration)
    }

    public var isPricingSpinnerVisible: Bool {
        pricingMachine.isRefreshing && pricingSpinnerPhase.isVisible(for: pricingSpinnerGeneration)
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

    /// Resolves the active proxy policy strictly honoring `managedSingBox` fail-closed semantics
    /// and external `probeMode == .manual` (unprobed) non-bypass rules.
    public func resolvePricingNetworkPolicy() -> PricingNetworkPolicy {
        guard let proxyHub else {
            return .direct
        }
        switch proxyHub.config.sourceMode {
        case .managedSingBox:
            if proxyHub.singBoxStatus.isRunning {
                return .useProxy(proxyHub.config)
            }
            if proxyHub.singBoxProfile.routingMode == .failClosed2081 {
                return .blockedFailClosed
            }
            return .direct
        case .external:
            if case .completed(let report, _) = proxyHub.probeState, !report.isHealthy {
                return .direct
            }
            return .useProxy(proxyHub.config)
        }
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
        let value = NSDecimalNumber(decimal: cost).doubleValue
        if !value.isFinite {
            return "—"
        }
        if value <= 0 {
            return "$0.00"
        }
        if value < 0.001 {
            return "<$0.001"
        }
        if value < 0.01 {
            return String(format: "$%.3f", locale: posixLocale, value)
        }
        if value < 1_000 {
            return String(format: "$%.2f", locale: posixLocale, value)
        }
        let formatter = NumberFormatter()
        formatter.locale = posixLocale
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        let formatted = formatter.string(from: NSNumber(value: value))
            ?? String(format: "%.2f", locale: posixLocale, value)
        return "$\(formatted)"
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
        let formatter = NumberFormatter()
        formatter.locale = posixLocale
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: max(0, count))) ?? "\(max(0, count))"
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
        startScanSpinnerDelay()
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
        stopScanSpinnerDelay()
        rawTurns = result.turns
        lastCollectionResult = result
        lastScanErrorMessage = nil
        reaggregateInMemory(now: result.collectedAt)

        logApp(
            .info,
            "Usage scan completed (turns=\(result.turns.count), dbs=\(result.scannedDatabases), transcripts=\(result.scannedTranscripts), cacheHits=\(result.cacheHits), busySkipped=\(result.skippedBusyDatabases))"
        )

        let nextEffect = telemetryMachine.transition(event: .scanSucceeded(isEmpty: rawTurns.isEmpty))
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
        stopScanSpinnerDelay()
        let kind: UsageScanErrorKind = (error as? AntigravityUsageCollectorError)?.scanErrorKind ?? .ioFailure
        lastScanErrorMessage = error.localizedDescription

        Self.logger.error("Usage telemetry scan failed (\(kind.rawValue, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        logApp(.error, "Usage telemetry scan failed (\(kind.rawValue)): \(error.localizedDescription)")

        let nextEffect = telemetryMachine.transition(event: .scanFailed(kind: kind))
        if nextEffect == .startScan {
            launchScanTask()
            return
        }
        scanTriggerOrigin = .none
    }

    private func launchPricingRefreshTask(force: Bool) {
        startPricingSpinnerDelay()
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
        stopPricingSpinnerDelay()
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
        stopPricingSpinnerDelay()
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
    }

    private func resortInMemory() {
        sortedModels = snapshot.sortedModels(by: sortKey)
    }

    private func startScanSpinnerDelay() {
        scanSpinnerTask?.cancel()
        scanSpinnerGeneration &+= 1
        if scanSpinnerGeneration == 0 {
            scanSpinnerGeneration = 1
        }
        let gen = scanSpinnerGeneration
        scanSpinnerPhase = .waiting(generation: gen)
        scanSpinnerTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Self.spinnerDelayMs))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            if self.telemetryMachine.isScanning && self.scanSpinnerGeneration == gen {
                self.scanSpinnerPhase = .visible(generation: gen)
            }
        }
    }

    private func stopScanSpinnerDelay() {
        scanSpinnerTask?.cancel()
        scanSpinnerTask = nil
        scanSpinnerPhase = .hidden
    }

    private func startPricingSpinnerDelay() {
        pricingSpinnerTask?.cancel()
        pricingSpinnerGeneration &+= 1
        if pricingSpinnerGeneration == 0 {
            pricingSpinnerGeneration = 1
        }
        let gen = pricingSpinnerGeneration
        pricingSpinnerPhase = .waiting(generation: gen)
        pricingSpinnerTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Self.spinnerDelayMs))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            if self.pricingMachine.isRefreshing && self.pricingSpinnerGeneration == gen {
                self.pricingSpinnerPhase = .visible(generation: gen)
            }
        }
    }

    private func stopPricingSpinnerDelay() {
        pricingSpinnerTask?.cancel()
        pricingSpinnerTask = nil
        pricingSpinnerPhase = .hidden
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
