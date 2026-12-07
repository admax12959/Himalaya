import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import Network
import os
import SwiftUI

// MARK: - Explicit State Enums (Zero Loose Lifecycle Booleans)

public enum ProxyWorkspaceSection: String, CaseIterable, Identifiable, Sendable, Equatable, Hashable {
    case connectivity, routePath, leakAudit
    public var id: String { rawValue }
}

public enum ProxySweepPhase: Equatable, Sendable {
    case idle
    case sweeping(runID: UInt64)
    case canceling(runID: UInt64)

    public var isBusy: Bool { self != .idle }
    public var activeRunID: UInt64 {
        switch self {
        case .idle: 0
        case .sweeping(let id), .canceling(let id): id
        }
    }
}

public enum RouteProbePhase: Equatable, Sendable {
    case idle
    case probing(runID: UInt64)

    public var isProbing: Bool {
        if case .probing = self { return true }
        return false
    }
}

public enum ActiveLeakAuditPhase: Equatable, Sendable {
    case idle
    case running(runID: UInt64)
    case canceling(runID: UInt64)

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
    public var isCanceling: Bool {
        if case .canceling = self { return true }
        return false
    }
    public var isBusy: Bool { self != .idle }
    public var activeRunID: UInt64 {
        switch self {
        case .idle: 0
        case .running(let id), .canceling(let id): id
        }
    }
}

public enum CustomTargetPreflightState: Equatable, Sendable {
    case idle
    case probing(runID: UInt64, urlString: String)
    case completed(ProbeTargetSample)
    case failed(String)

    public var isProbing: Bool {
        if case .probing = self { return true }
        return false
    }
}

public enum ProxySheetPhase: Equatable, Sendable {
    case hidden, presented
    public var isPresented: Bool {
        get { self == .presented }
        set { self = newValue ? .presented : .hidden }
    }
}

public enum ProxyEgressMaskPhase: Equatable, Sendable {
    case masked, revealed
    public var isRevealed: Bool { self == .revealed }
}

public enum SentinelConfirmBadge: Equatable, Sendable {
    case none, sweep, routeTrace, leakAudit, copiedIP
}

/// High-performance `@Observable` coordinator for the 3-section Proxy Sentinel workspace
/// (Connectivity / Route Path / Leak Security).
///
/// Formal invariants enforced:
/// - **O(1) Main-Thread Projections**: `persistedState` is `@ObservationIgnored`; SwiftUI views observe
///   precomputed snapshots and projections (`leakSecuritySnapshot`, `connectivitySnapshot`, `routeReport`, etc.).
/// - **40ms Batching & 250ms Coalesced Persistence**: Target completions coalesce through a 40ms UI
///   commit buffer backed by off-main-thread `SentinelMetricsEngine`; disk writes coalesce over 250ms.
/// - **C4 / C5 / C6 / C8**: Dual-generation cancellation, endpoint-verified health ingestion, atomic
///   config-switch state reset, and structured non-cancellation failure recording.
@MainActor
@Observable
public final class ProxySentinelViewModel {
    nonisolated static let logger = Logger(subsystem: "dev.himalaya.app", category: "ProxySentinelViewModel")
    public static let networkChangeDebounceMs: Int = 1_500
    public static let wakeGraceSeconds: Int = 5
    public static let sampleBatchCoalesceMs: Int = 40
    public static let persistenceCoalesceMs: Int = 250

    public let proxyHub: ProxyHubViewModel
    public let preferencesController: AppPreferencesController
    public let paths: AppSupportPaths

    // Separated workspace tabs & filters
    public var activeSection: ProxyWorkspaceSection = .connectivity
    public var selectedCategory: ProbeCategoryFilter = .all {
        didSet {
            ensureValidSelectedTarget()
            syncConnectivitySnapshot()
        }
    }
    public var selectedTargetID: String? {
        didSet {
            guard selectedTargetID != oldValue else { return }
            syncConnectivitySnapshot()
        }
    }
    public var selectedTimeRange: ProxyMonitorTimeRange = .recent {
        didSet {
            guard selectedTimeRange != oldValue else { return }
            recomputeAllMetricsForSelectedRange()
            syncConnectivitySnapshot()
        }
    }
    public var selectedRange: ProxyMonitorTimeRange {
        get { selectedTimeRange }
        set { selectedTimeRange = newValue }
    }

    // Fine-grained @Observable projections (UI reads these O(1) snapshots)
    public private(set) var targets: [ProbeTarget]
    public internal(set) var metricsByTargetID: [String: ProxyTargetMetricsSnapshot] = [:]
    public internal(set) var latestSampleByTargetID: [String: ProbeTargetSample] = [:]
    public internal(set) var probingTargetIDs: Set<String> = []
    public internal(set) var sweepPhase: ProxySweepPhase = .idle
    public internal(set) var lastSweepSettledAt: Date?
    public internal(set) var lastSweepDurationMs: Int?

    // Route tracing state & report
    public internal(set) var routeTraceState: RouteTraceMachine.State = .idle
    public internal(set) var routeReport: RouteTraceReport? = nil
    public internal(set) var lastRoutePath: ProxyRoutePathSnapshot?
    public var routeTargetKind: RouteTraceTargetKind = .vpnEgress
    public var customProxyHostText: String = ""

    // Leak truth state & egress
    public internal(set) var leakTruthState: LeakAuditSnapshot
    public internal(set) var leakAuditPhase: ActiveLeakAuditPhase = .idle
    public internal(set) var leakAuditRevealPhase: ProbingRevealPhase = .hidden
    public internal(set) var lastLeakAuditAt: Date? = nil
    public internal(set) var lastEgress: ProxyEgressIdentity?
    public internal(set) var lastDriftSummary: String?
    public internal(set) var timezoneReport: TimezoneAlignmentReport
    public internal(set) var alertOnTimezoneMismatch: Bool = false
    public internal(set) var events: [ProxySentinelEvent]
    public internal(set) var alertSnapshot: ProxySentinelAlertSnapshot = .initial
    public internal(set) var lastErrorMessage: String? = nil

    /// Single fine-grained `Equatable` snapshot for the Leak Security tab.
    public internal(set) var leakSecuritySnapshot: LeakSecurityViewSnapshot

    /// Single fine-grained `Equatable` snapshot for the Connectivity (Ridgeline) tab.
    public internal(set) var connectivitySnapshot: ConnectivityWorkspaceSnapshot

    // Sheet, preflight & masking states
    public private(set) var preflightState: CustomTargetPreflightState = .idle
    public private(set) var confirmBadge: SentinelConfirmBadge = .none
    public internal(set) var inMemoryRawEgressIP: String? = nil
    public var configSheetPhase: ProxySheetPhase = .hidden
    public var targetCatalogSheetPhase: ProxySheetPhase = .hidden
    public var egressMaskPhase: ProxyEgressMaskPhase = .masked

    // Explicit FSMs (non-persisted runtime truth)
    public internal(set) var alertMachine: ProxySentinelAlertMachine = ProxySentinelAlertMachine()
    @ObservationIgnored public internal(set) var routeTraceMachine: RouteTraceMachine = RouteTraceMachine()
    @ObservationIgnored public internal(set) var leakTruthMachine: LeakAuditTruthMachine
    @ObservationIgnored public internal(set) var clearHistoryGate: LeakClearHistoryGate = LeakClearHistoryGate()
    @ObservationIgnored public internal(set) var timezoneAlertMachine: LeakTimezoneAlertOptimisticMachine
    @ObservationIgnored public internal(set) var leakHitstopMachine: LeakHitstopSlotMachine = LeakHitstopSlotMachine()
    @ObservationIgnored public internal(set) var sweepSleepMachine: SentinelSweepSleepMachine = SentinelSweepSleepMachine()

    /// `@ObservationIgnored` backing store so internal mutations never cause broad SwiftUI invalidation.
    @ObservationIgnored var persistedState: ProxySentinelPersistedState
    public var persisted: ProxySentinelPersistedState { persistedState }

    @ObservationIgnored public var onAlertSnapshotChanged: (@MainActor (ProxySentinelAlertSnapshot) -> Void)?

    @ObservationIgnored let probeService: any ProxySentinelProbing
    @ObservationIgnored let metricsEngine: SentinelMetricsEngine
    @ObservationIgnored let enableIO: Bool
    @ObservationIgnored let autoStartTasks: Bool
    @ObservationIgnored let timezoneAlertPersister: (@Sendable (Bool) async throws -> Void)?
    @ObservationIgnored let clearHistoryPersister: (@Sendable () async throws -> Void)?
    @ObservationIgnored let leakAuditRevealDelayMs: Int
    @ObservationIgnored let hitstopDurationMs: Int
    @ObservationIgnored let clearHistoryArmTimeoutMs: Int
    @ObservationIgnored let leakAuditCancelWatchdogMs: Int
    @ObservationIgnored let persistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.proxy.sentinel.fifo")

    @ObservationIgnored var isMetricsEngineHydrated: Bool = false
    @ObservationIgnored var isSyncingTimezonePreference: Bool = false
    @ObservationIgnored var auditSettledSequence: UInt64 = 0
    @ObservationIgnored var leakSnapshotBatchDepth: Int = 0
    @ObservationIgnored var leakSnapshotNeedsSync: Bool = false
    @ObservationIgnored var sweepGeneration: UInt64 = 0
    @ObservationIgnored var preflightGeneration: UInt64 = 0
    @ObservationIgnored var rangeRecomputeGeneration: UInt64 = 0
    @ObservationIgnored var targetGenerations: [String: UInt64] = [:]
    @ObservationIgnored var targetTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var activeSweepTask: Task<Void, Never>?
    @ObservationIgnored var activeRouteTask: Task<Void, Never>?
    @ObservationIgnored var activeLeakTask: Task<Void, Never>?
    @ObservationIgnored var clearHistoryCommitTask: Task<Void, Never>?
    @ObservationIgnored var timezonePersistTasks: [UInt64: Task<Void, Never>] = [:]
    @ObservationIgnored var activePreflightTask: Task<Void, Never>?
    @ObservationIgnored var rangeRecomputeTask: Task<Void, Never>?
    @ObservationIgnored var schedulerTask: Task<Void, Never>?
    @ObservationIgnored var delayedTasks: [DelayedTaskSlot: (token: UInt64, task: Task<Void, Never>)] = [:]
    @ObservationIgnored var delayedTaskSequence: UInt64 = 0
    @ObservationIgnored var pendingSampleCommits: [PendingSampleCommit] = []
    @ObservationIgnored var hasDirtyPersistence: Bool = false
    @ObservationIgnored var pathMonitor: NWPathMonitor?
    @ObservationIgnored let pathMonitorQueue = DispatchQueue(label: "dev.himalaya.proxy.sentinel.netpath")
    @ObservationIgnored var lastPathFingerprint: String?
    @ObservationIgnored var powerObservers: [any NSObjectProtocol] = []

    struct PendingSampleCommit {
        let sample: ProbeTargetSample
        let sweepGeneration: UInt64?
        let targetGeneration: UInt64
    }

    enum DelayedTaskSlot: Hashable, Sendable {
        case wakeGrace, leakAuditCancelWatchdog, leakAuditReveal, leakHitstop
        case clearHistoryDisarm, sampleCoalesce, networkDebounce, confirmReset, persistDebounce
    }

    public init(
        proxyHub: ProxyHubViewModel,
        preferencesController: AppPreferencesController,
        paths: AppSupportPaths = AppSupportPaths(),
        probeService: any ProxySentinelProbing = ProxySentinelProbeService.live(),
        metricsEngine: SentinelMetricsEngine = SentinelMetricsEngine(),
        enableIO: Bool = true,
        autoStartTasks: Bool = true,
        overridePersisted: ProxySentinelPersistedState? = nil,
        overrideRouteReport: RouteTraceReport? = nil,
        timezoneAlertPersister: (@Sendable (Bool) async throws -> Void)? = nil,
        clearHistoryPersister: (@Sendable () async throws -> Void)? = nil,
        leakAuditRevealDelayMs: Int = 150,
        hitstopDurationMs: Int = 900,
        clearHistoryArmTimeoutMs: Int = 3_500,
        leakAuditCancelWatchdogMs: Int = 300
    ) {
        self.proxyHub = proxyHub
        self.preferencesController = preferencesController
        self.paths = paths
        self.probeService = probeService
        self.metricsEngine = metricsEngine
        self.enableIO = enableIO
        self.autoStartTasks = autoStartTasks
        self.timezoneAlertPersister = timezoneAlertPersister
        self.clearHistoryPersister = clearHistoryPersister
        self.leakAuditRevealDelayMs = max(0, leakAuditRevealDelayMs)
        self.hitstopDurationMs = max(1, hitstopDurationMs)
        self.clearHistoryArmTimeoutMs = max(1, clearHistoryArmTimeoutMs)
        self.leakAuditCancelWatchdogMs = max(1, leakAuditCancelWatchdogMs)

        let loadedState = Self.loadInitialPersistedState(
            overridePersisted: overridePersisted,
            enableIO: enableIO,
            url: paths.proxySentinelHistoryURL
        )

        self.persistedState = loadedState
        self.targets = loadedState.targets
        self.lastEgress = loadedState.lastEgress
        self.lastRoutePath = loadedState.lastRoutePath
        self.lastDriftSummary = loadedState.lastDriftSummary
        self.lastSweepSettledAt = loadedState.lastSweepAt
        self.lastSweepDurationMs = loadedState.lastSweepDurationMs
        self.events = loadedState.events

        let initialTzAlert = loadedState.alertOnTimezoneMismatch
        let initialTzMachine = LeakTimezoneAlertOptimisticMachine(initialEnabled: initialTzAlert)
        self.alertOnTimezoneMismatch = initialTzAlert
        self.timezoneAlertMachine = initialTzMachine

        var latestByID: [String: ProbeTargetSample] = [:]
        for target in loadedState.targets {
            if let last = loadedState.samples(for: target.id).last {
                latestByID[target.id] = last
            }
        }
        let initialMetrics = Self.computeMetrics(for: loadedState, range: .recent)
        self.latestSampleByTargetID = latestByID
        self.metricsByTargetID = initialMetrics

        let initialLeakSnapshot = LeakAuditSnapshot(
            dualPath: loadedState.lastDualPathStatus,
            ipv6: loadedState.lastIPv6Status,
            policy: loadedState.lastPolicy,
            directMaskedIP: loadedState.lastDirectMaskedIP
        )
        let initialTruthMachine = LeakAuditTruthMachine(snapshot: initialLeakSnapshot)
        self.leakTruthMachine = initialTruthMachine
        self.leakTruthState = initialLeakSnapshot

        let initialTimezoneReport = TimezoneAlignmentReport.evaluate(
            localTimeZone: .current,
            egressTimezoneID: loadedState.lastEgress?.timezoneID,
            hasVerifiedEgress: loadedState.lastEgress != nil
        )
        self.timezoneReport = initialTimezoneReport
        self.selectedTargetID = loadedState.enabledTargets.first?.id
        if let overrideRouteReport {
            self.routeReport = overrideRouteReport
            self.routeTraceState = .completed(overrideRouteReport)
        }

        self.leakSecuritySnapshot = Self.buildLeakSecuritySnapshot(
            proxyHub: proxyHub,
            persisted: loadedState,
            truthMachine: initialTruthMachine,
            timezoneReport: initialTimezoneReport,
            timezoneMachine: initialTzMachine
        )
        self.connectivitySnapshot = ConnectivityWorkspaceSnapshot.build(
            enabledTargets: loadedState.enabledTargets,
            metricsByTargetID: initialMetrics,
            selectedTargetID: loadedState.enabledTargets.first?.id,
            selectedCategory: .all,
            selectedRange: .recent,
            probingTargetIDs: [],
            isSweeping: false,
            activeSweepRunID: 0
        )

        recomputeAlertFromCurrentState(trigger: .scheduled, notifyCallback: false)
    }

    private static func loadInitialPersistedState(
        overridePersisted: ProxySentinelPersistedState?,
        enableIO: Bool,
        url: URL
    ) -> ProxySentinelPersistedState {
        if let overridePersisted { return overridePersisted }
        guard enableIO, FileManager.default.fileExists(atPath: url.path) else {
            return ProxySentinelPersistedState()
        }
        do {
            return try AtomicFileStore.readJSON(ProxySentinelPersistedState.self, from: url)
        } catch {
            Self.logger.warning("Failed loading proxy sentinel history: \(error.localizedDescription, privacy: .private)")
            return ProxySentinelPersistedState()
        }
    }

    // MARK: - Derived Projections

    public var isSweeping: Bool { sweepPhase.isBusy }
    public var activeSweepRunID: UInt64 { sweepPhase.activeRunID }
    public var routeProbePhase: RouteProbePhase {
        routeTraceState.isBusy ? .probing(runID: routeTraceState.activeGeneration) : .idle
    }
    public var isProbingRoute: Bool { routeTraceState.isBusy }
    public var isRunningLeakAudit: Bool { leakAuditPhase.isRunning }
    public var isCancelingLeakAudit: Bool { leakAuditPhase.isCanceling }
    public var isLeakAuditRevealed: Bool {
        leakTruthMachine.isAuditing && leakAuditRevealPhase.isRevealed(for: leakTruthMachine.activeGeneration)
    }
    public var inFlightTargetIDs: Set<String> { probingTargetIDs }
    public func isProbingTarget(_ id: String) -> Bool { probingTargetIDs.contains(id) }
    public var allTargets: [ProbeTarget] { targets }
    public var enabledTargets: [ProbeTarget] { targets.filter(\.isEnabled) }
    public var visibleEnabledTargets: [ProbeTarget] {
        enabledTargets.filter { selectedCategory.matches($0.category) }
    }

    public var selectedTarget: ProbeTarget? {
        if let id = selectedTargetID, let match = visibleEnabledTargets.first(where: { $0.id == id }) {
            return match
        }
        return visibleEnabledTargets.first
    }

    public var selectedTargetMetrics: ProxyTargetMetricsSnapshot? {
        selectedTarget.map { metrics(for: $0) }
    }

    public func metrics(for target: ProbeTarget) -> ProxyTargetMetricsSnapshot {
        if let cached = metricsByTargetID[target.id], cached.range == selectedTimeRange {
            return cached
        }
        return ProxySentinelAggregator.metrics(
            for: target,
            samples: persistedState.samples(for: target.id),
            range: selectedTimeRange
        )
    }

    public var sidebarBadgeTone: StatusDotTone? {
        switch alertSnapshot.severity {
        case .critical: .red
        case .warning: .amber
        case .healthy: .green
        case .neutral: proxyHub.sidebarBadgeTone
        }
    }

    public var displayEgressIPText: String {
        if egressMaskPhase.isRevealed, let raw = inMemoryRawEgressIP, !raw.isEmpty {
            return raw
        }
        return lastEgress?.maskedIP ?? "—"
    }

    public var canRevealEgressIP: Bool {
        !(inMemoryRawEgressIP ?? "").isEmpty
    }

    var currentKnownEgressOutput: ProxyEgressProbeOutput? {
        guard let id = lastEgress, let raw = inMemoryRawEgressIP, !raw.isEmpty else { return nil }
        return ProxyEgressProbeOutput(identity: id, rawIPForMemoryOnly: raw)
    }

    // MARK: - Lifecycle Bootstrap & Teardown

    public func bootstrap() async {
        await ensureMetricsEngineHydrated()
        guard enableIO, autoStartTasks else { return }
        installPowerObserversIfNeeded()
        startNetworkPathMonitorIfNeeded()
        restartSchedulerLoop()
        if proxyHub.hasExplicitConfig {
            runConcurrentSweep(trigger: .scheduled)
        }
    }

    public func shutdown() {
        withBatchedLeakSnapshot {
            applySweepSleepEffects(sweepSleepMachine.transition(.shutdown))
            cancelRouteTrace()
            forceSettleLeakAuditShutdown()
            cancelAllDelayedTasks()
            leakAuditRevealPhase = .hidden
            _ = leakHitstopMachine.transition(.clear)
            clearHistoryCommitTask?.cancel()
            clearHistoryCommitTask = nil
            _ = clearHistoryGate.transition(.reset)
            for task in timezonePersistTasks.values { task.cancel() }
            timezonePersistTasks.removeAll()
            activePreflightTask?.cancel()
            activePreflightTask = nil
            rangeRecomputeTask?.cancel()
            rangeRecomputeTask = nil
            schedulerTask?.cancel()
            schedulerTask = nil
            pathMonitor?.cancel()
            pathMonitor = nil
            for observer in powerObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
            powerObservers.removeAll()
            syncLeakSecuritySnapshot()
        }
    }

    public func flushPersistence() async {
        await flushPendingSamplesNow()
        guard enableIO else { return }
        cancelDelayedTask(.persistDebounce)
        enqueueLatestSnapshotWrite()
        await persistenceQueue.flush()
    }

    // MARK: - Target Catalog Customization (Presets + Custom Endpoints + Preflight + Invariant I5)

    public func openTargetCatalogSheet() { targetCatalogSheetPhase = .presented }

    public func closeTargetCatalogSheet() {
        targetCatalogSheetPhase = .hidden
        resetPreflightState()
    }

    public func toggleTargetEnabled(id: String) {
        guard let idx = persistedState.targets.firstIndex(where: { $0.id == id }) else { return }
        persistedState.targets[idx].isEnabled.toggle()
        let updatedTarget = persistedState.targets[idx]
        refreshMetricsTargetMetadata(updatedTarget)
        commitTargetCatalogMutation(reprobeTargetID: updatedTarget.isEnabled ? id : nil)
    }

    @discardableResult
    public func addCustomTarget(name: String, urlString: String, category: ProbeCategory) -> Bool {
        guard let normalized = Self.normalizeCustomTargetInput(name: name, urlString: urlString) else {
            return false
        }
        let target = ProbeTarget(
            id: "custom.\(UUID().uuidString.lowercased())",
            name: normalized.name,
            urlString: normalized.urlString,
            category: category,
            expectation: .websiteReachable,
            isEnabled: true,
            isBuiltIn: false
        )
        persistedState.targets.append(target)
        metricsByTargetID[target.id] = ProxySentinelAggregator.metrics(for: target, samples: [], range: selectedTimeRange)
        commitTargetCatalogMutation(ensuringCategory: category, selectingTargetID: target.id, reprobeTargetID: target.id)
        return true
    }

    @discardableResult
    public func updateCustomTarget(id: String, name: String, urlString: String, category: ProbeCategory) -> Bool {
        guard let idx = persistedState.targets.firstIndex(where: { $0.id == id && !$0.isBuiltIn }),
              let normalized = Self.normalizeCustomTargetInput(name: name, urlString: urlString)
        else {
            return false
        }
        let urlChanged = persistedState.targets[idx].urlString != normalized.urlString
        persistedState.targets[idx].name = normalized.name
        persistedState.targets[idx].urlString = normalized.urlString
        persistedState.targets[idx].category = category
        let updatedTarget = persistedState.targets[idx]

        if urlChanged {
            purgeTargetRuntimeState(id: id)
            metricsByTargetID[id] = ProxySentinelAggregator.metrics(for: updatedTarget, samples: [], range: selectedTimeRange)
        } else {
            refreshMetricsTargetMetadata(updatedTarget)
        }
        commitTargetCatalogMutation(ensuringCategory: category, reprobeTargetID: (updatedTarget.isEnabled && urlChanged) ? id : nil)
        return true
    }

    public func deleteCustomTarget(id: String) {
        guard let idx = persistedState.targets.firstIndex(where: { $0.id == id && !$0.isBuiltIn }) else { return }
        purgeTargetRuntimeState(id: id)
        persistedState.targets.remove(at: idx)
        metricsByTargetID.removeValue(forKey: id)
        commitTargetCatalogMutation()
    }

    public func resetDefaultTargets() {
        for task in targetTasks.values { task.cancel() }
        targetTasks.removeAll()
        for id in Set(targetGenerations.keys).union(probingTargetIDs) {
            _ = nextTargetGeneration(for: id)
        }
        probingTargetIDs.removeAll()
        pendingSampleCommits.removeAll()
        persistedState.targets = ProbeTargetPresets.builtInTargets
        recomputeMetricsSynchronouslyFromPersisted()
        commitTargetCatalogMutation()
    }

    public func preflightCustomTarget(urlString: String) {
        activePreflightTask?.cancel()
        let generation = Self.advanceGeneration(&preflightGeneration)
        guard let validURL = ProbeTarget.validateHTTPSURLString(urlString) else {
            preflightState = .failed("Invalid HTTPS URL")
            return
        }
        preflightState = .probing(runID: generation, urlString: validURL.absoluteString)
        let configSnapshot = proxyHub.config
        let service = probeService

        activePreflightTask = Task { [weak self] in
            guard let self else { return }
            do {
                let sample = try await service.preflightCustomTarget(url: validURL, config: configSnapshot)
                guard !Task.isCancelled, self.preflightGeneration == generation else { return }
                self.activePreflightTask = nil
                self.preflightState = .completed(sample)
            } catch {
                guard self.preflightGeneration == generation else { return }
                self.activePreflightTask = nil
                self.preflightState = (error is CancellationError)
                    ? .idle
                    : .failed(String(error.localizedDescription.prefix(80)))
            }
        }
    }

    public func resetPreflightState() {
        _ = Self.advanceGeneration(&preflightGeneration)
        activePreflightTask?.cancel()
        activePreflightTask = nil
        preflightState = .idle
    }

    private static func normalizeCustomTargetInput(name: String, urlString: String) -> (name: String, urlString: String)? {
        guard let validURL = ProbeTarget.validateHTTPSURLString(urlString) else { return nil }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmedName.isEmpty ? (validURL.host ?? "Custom") : trimmedName, validURL.absoluteString)
    }

    private func refreshMetricsTargetMetadata(_ updatedTarget: ProbeTarget) {
        guard let existing = metricsByTargetID[updatedTarget.id] else { return }
        metricsByTargetID[updatedTarget.id] = ProxyTargetMetricsSnapshot(
            target: updatedTarget,
            range: existing.range,
            latest: existing.latest,
            p50Ms: existing.p50Ms,
            p95Ms: existing.p95Ms,
            jitterMs: existing.jitterMs,
            uptimePercent: existing.uptimePercent,
            sampleCount: existing.sampleCount,
            coverageSeconds: existing.coverageSeconds,
            heatStrip: existing.heatStrip,
            chartPoints: existing.chartPoints,
            chartMaxMs: existing.chartMaxMs
        )
    }

    private func purgeTargetRuntimeState(id: String) {
        targetTasks.removeValue(forKey: id)?.cancel()
        _ = nextTargetGeneration(for: id)
        probingTargetIDs.remove(id)
        pendingSampleCommits.removeAll { $0.sample.targetID == id }
        persistedState.samplesByTargetID.removeValue(forKey: id)
        latestSampleByTargetID.removeValue(forKey: id)
        Task { [metricsEngine] in await metricsEngine.removeTarget(id: id) }
    }

    private func commitTargetCatalogMutation(
        ensuringCategory category: ProbeCategory? = nil,
        selectingTargetID explicitSelectionID: String? = nil,
        reprobeTargetID: String? = nil
    ) {
        targets = persistedState.targets
        if let category, selectedCategory != .all && !selectedCategory.matches(category) {
            selectedCategory = .all
        }
        if let explicitSelectionID {
            selectedTargetID = explicitSelectionID
        } else {
            ensureValidSelectedTarget()
        }
        syncConnectivitySnapshot()
        scheduleCoalescedPersist(immediate: true)
        recomputeAlertFromCurrentState(trigger: .manual, notifyCallback: true)
        if let reprobeTargetID, enableIO {
            reprobeSingleTarget(id: reprobeTargetID)
        }
    }

    private func ensureValidSelectedTarget() {
        if let id = selectedTargetID, visibleEnabledTargets.contains(where: { $0.id == id }) { return }
        selectedTargetID = visibleEnabledTargets.first?.id
    }

    // MARK: - Sheet, Masking & Settings Actions

    public func openConfigSheet() { configSheetPhase = .presented }

    public func closeConfigSheet(triggerProbe: Bool) {
        configSheetPhase = .hidden
        if triggerProbe {
            proxyHub.confirmCurrentConfig()
            runConcurrentSweep(trigger: .manual)
        }
    }

    public func toggleEgressIPMask() {
        egressMaskPhase = canRevealEgressIP && !egressMaskPhase.isRevealed ? .revealed : .masked
        syncLeakSecuritySnapshot()
    }

    public func copyEgressIP(l10n: L10n) {
        let text = displayEgressIPText
        guard !text.isEmpty, text != "—" else { return }
        copyToPasteboard(text, hitstop: .copyIP, toastKey: "proxy.sentinel.copy.ip", l10n: l10n)
    }

    public func copySentinelEventDetail(_ event: ProxySentinelEvent, text: String, l10n: L10n) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        copyToPasteboard(trimmed, hitstop: .copyEvent(event.id), toastKey: "proxy.sentinel.copy.event.\(event.id.uuidString)", l10n: l10n)
    }

    private func copyToPasteboard(
        _ text: String,
        hitstop: LeakHitstopSlotMachine.SlotKind,
        toastKey: String,
        l10n: L10n
    ) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        triggerLeakHitstop(hitstop)
        if enableIO {
            HimalayaToastCenter.shared.show(l10n.copiedToast, tone: .success, deduplicationKey: toastKey)
        }
    }

    public func retryOfflineProxyRecovery() { runConcurrentSweep(trigger: .manual) }
    public func handleMonitorIntervalChanged(_ interval: ProxyMonitorInterval) { restartSchedulerLoop() }

    /// C6: Atomically resets stale egress, route, IPv6, dual-path, policy, drift summary,
    /// revealed plaintext IP, hitstop badge, clear-history arming, and generations whenever proxy config changes.
    public func handleProxyConfigChanged() {
        withBatchedLeakSnapshot {
            cancelSweep()
            invalidateRouteTraceForConfigChange()
            invalidateLeakAuditForConfigChange()

            inMemoryRawEgressIP = nil
            egressMaskPhase = .masked
            lastErrorMessage = nil
            lastLeakAuditAt = nil
            clearLeakHitstop()
            cancelClearHistory()

            persistedState.lastEgress = nil
            persistedState.lastRoutePath = nil
            persistedState.lastPolicy = nil
            persistedState.lastIPv6Status = .untested
            persistedState.lastDualPathStatus = .untested
            persistedState.lastDirectMaskedIP = nil
            persistedState.lastDriftSummary = nil

            lastEgress = nil
            lastRoutePath = nil
            routeReport = nil
            lastDriftSummary = nil
            timezoneReport = TimezoneAlignmentReport.evaluate(
                localTimeZone: .current,
                egressTimezoneID: nil,
                hasVerifiedEgress: false
            )
            auditSettledSequence &+= 1

            recomputeAlertFromCurrentState(trigger: .networkChange, notifyCallback: true)
            syncLeakSecuritySnapshot()
        }
        scheduleCoalescedPersist(immediate: true)
        guard enableIO, autoStartTasks else { return }
        runConcurrentSweep(trigger: .networkChange)
    }

    public func toggleSweep(l10n: L10n) {
        if sweepPhase.isBusy { cancelSweep() } else { runConcurrentSweep(trigger: .manual) }
    }

    public func syncConnectivitySnapshot() {
        let next = ConnectivityWorkspaceSnapshot.build(
            enabledTargets: persistedState.enabledTargets,
            metricsByTargetID: metricsByTargetID,
            selectedTargetID: selectedTargetID,
            selectedCategory: selectedCategory,
            selectedRange: selectedTimeRange,
            probingTargetIDs: probingTargetIDs,
            isSweeping: sweepPhase.isBusy,
            activeSweepRunID: sweepPhase.activeRunID
        )
        if connectivitySnapshot != next { connectivitySnapshot = next }
    }

    // MARK: - Background Scheduler, NWPathMonitor & Sleep/Wake Grace (C7)

    func restartSchedulerLoop() {
        schedulerTask?.cancel()
        schedulerTask = nil
        guard enableIO, autoStartTasks,
              let intervalSec = preferencesController.proxyMonitorInterval.intervalSeconds
        else { return }
        schedulerTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(intervalSec)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                guard !self.sweepSleepMachine.isSleeping && !self.sweepSleepMachine.isInWakeGrace else { continue }
                self.runConcurrentSweep(trigger: .scheduled)
            }
        }
    }

    private func startNetworkPathMonitorIfNeeded() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let fingerprint = "\(path.status)|\(path.availableInterfaces.map(\.name).sorted().joined(separator: ","))"
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let previous = self.lastPathFingerprint else {
                    self.lastPathFingerprint = fingerprint
                    return
                }
                guard previous != fingerprint else { return }
                self.lastPathFingerprint = fingerprint
                guard !self.sweepSleepMachine.isSleeping && !self.sweepSleepMachine.isInWakeGrace else { return }
                self.scheduleNetworkChangeSweep()
            }
        }
        monitor.start(queue: pathMonitorQueue)
        pathMonitor = monitor
    }

    private func scheduleNetworkChangeSweep() {
        scheduleDelayedTask(.networkDebounce, after: .milliseconds(Self.networkChangeDebounceMs)) { vm in
            guard !vm.sweepSleepMachine.isSleeping, !vm.sweepSleepMachine.isInWakeGrace else { return }
            vm.runConcurrentSweep(trigger: .networkChange)
        }
    }

    public func handleSystemSleep() {
        applySweepSleepEffects(sweepSleepMachine.transition(.systemWillSleep))
    }

    public func handleSystemWake() {
        applySweepSleepEffects(sweepSleepMachine.transition(.systemDidWake))
    }

    public func handleWakeGraceExpired(generation: UInt64) {
        applySweepSleepEffects(sweepSleepMachine.transition(.wakeGraceExpired(generation: generation)))
    }

    private func installPowerObserversIfNeeded() {
        guard powerObservers.isEmpty else { return }
        let nc = NSWorkspace.shared.notificationCenter
        powerObservers = [
            nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleSystemSleep() }
            },
            nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleSystemWake() }
            }
        ]
    }

    // MARK: - Delayed Tasks, Generation Counters & Coalesced Persistence

    func scheduleDelayedTask(
        _ slot: DelayedTaskSlot,
        after duration: Duration,
        coalesce: Bool = false,
        action: @escaping @Sendable @MainActor (ProxySentinelViewModel) async -> Void
    ) {
        if coalesce, delayedTasks[slot] != nil { return }
        delayedTasks.removeValue(forKey: slot)?.task.cancel()
        let token = Self.advanceGeneration(&delayedTaskSequence)
        let task = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard !Task.isCancelled, let self, self.delayedTasks[slot]?.token == token else { return }
            self.delayedTasks.removeValue(forKey: slot)
            await action(self)
        }
        delayedTasks[slot] = (token: token, task: task)
    }

    func cancelDelayedTask(_ slot: DelayedTaskSlot) {
        delayedTasks.removeValue(forKey: slot)?.task.cancel()
    }

    func cancelAllDelayedTasks() {
        for entry in delayedTasks.values { entry.task.cancel() }
        delayedTasks.removeAll()
    }

    static func advanceGeneration(_ counter: inout UInt64) -> UInt64 {
        counter &+= 1
        if counter == 0 { counter = 1 }
        return counter
    }

    func nextTargetGeneration(for targetID: String) -> UInt64 {
        var current = targetGenerations[targetID] ?? 0
        let next = Self.advanceGeneration(&current)
        targetGenerations[targetID] = next
        return next
    }

    func flashConfirm(_ badge: SentinelConfirmBadge) {
        confirmBadge = badge
        scheduleDelayedTask(.confirmReset, after: .milliseconds(1_200)) { vm in
            if vm.confirmBadge == badge { vm.confirmBadge = .none }
        }
    }

    func wipeHistoryFieldsInMemory() {
        persistedState.events = []
        persistedState.samplesByTargetID.removeAll()
        persistedState.lastDriftSummary = nil
        events = []
        lastDriftSummary = nil
        latestSampleByTargetID.removeAll()
        pendingSampleCommits.removeAll()
        recomputeMetricsSynchronouslyFromPersisted()
    }

    func scheduleCoalescedPersist(immediate: Bool) {
        guard enableIO else { return }
        hasDirtyPersistence = true
        if immediate {
            cancelDelayedTask(.persistDebounce)
            enqueueLatestSnapshotWrite()
            return
        }
        scheduleDelayedTask(.persistDebounce, after: .milliseconds(Self.persistenceCoalesceMs), coalesce: true) { vm in
            vm.enqueueLatestSnapshotWrite()
        }
    }

    func enqueueLatestSnapshotWrite() {
        guard enableIO, hasDirtyPersistence else { return }
        hasDirtyPersistence = false
        let snapshot = persistedState
        let url = paths.proxySentinelHistoryURL
        let logger = Self.logger
        persistenceQueue.enqueue {
            do {
                try AtomicFileStore.writeJSON(snapshot, to: url, permissions: 0o600)
            } catch {
                logger.error("Failed persisting proxy sentinel history: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    nonisolated static func writePersistedSnapshot(
        _ snapshot: ProxySentinelPersistedState,
        to url: URL,
        on queue: FIFOPersistenceQueue
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.enqueue {
                do {
                    try AtomicFileStore.writeJSON(snapshot, to: url, permissions: 0o600)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func computeMetrics(
        for state: ProxySentinelPersistedState,
        range: ProxyMonitorTimeRange,
        now: Date = Date()
    ) -> [String: ProxyTargetMetricsSnapshot] {
        var result: [String: ProxyTargetMetricsSnapshot] = [:]
        result.reserveCapacity(state.targets.count)
        for target in state.targets {
            result[target.id] = ProxySentinelAggregator.metrics(
                for: target,
                samples: state.samples(for: target.id),
                range: range,
                now: now
            )
        }
        return result
    }

    static func errorDescription(_ error: any Error, maxLength: Int) -> String {
        let raw = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "Operation failed" : String(raw.prefix(maxLength))
    }

    static func conciseErrorDescription(_ error: any Error) -> String { errorDescription(error, maxLength: 96) }
    static func fullErrorDescription(_ error: any Error) -> String { errorDescription(error, maxLength: 2_048) }
}
