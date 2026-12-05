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
    case connectivity
    case routePath
    case leakAudit

    public var id: String { rawValue }
}

public enum ProxySweepPhase: Equatable, Sendable {
    case idle
    case sweeping(runID: UInt64)
    case canceling(runID: UInt64)

    public var isBusy: Bool {
        switch self {
        case .idle: return false
        case .sweeping, .canceling: return true
        }
    }

    public var activeRunID: UInt64 {
        switch self {
        case .idle: return 0
        case .sweeping(let id), .canceling(let id): return id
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

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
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
    case hidden
    case presented

    public var isPresented: Bool {
        get { self == .presented }
        set { self = newValue ? .presented : .hidden }
    }
}

public enum ProxyEgressMaskPhase: Equatable, Sendable {
    case masked
    case revealed

    public var isRevealed: Bool {
        self == .revealed
    }
}

public enum SentinelConfirmBadge: Equatable, Sendable {
    case none
    case sweep
    case routeTrace
    case leakAudit
    case copiedIP
}

/// High-performance `@Observable` coordinator for the 3-section Proxy Sentinel workspace
/// (Connectivity / Route Path / Leak Security).
///
/// Formal invariants enforced:
/// - **O(1) Main-Thread Projections**: `persistedState` is `@ObservationIgnored`; SwiftUI views observe
///   precomputed `metricsByTargetID`, `latestSampleByTargetID`, `routeTraceState`, `routeReport`,
///   `leakTruthState`, `events`, `probingTargetIDs`, `sweepPhase`, and `lastSweepSettledAt`.
/// - **40ms Batching & 250ms Coalesced Persistence**: Target completions coalesce through a 40ms UI
///   commit buffer backed by off-main-thread `SentinelMetricsEngine`; disk writes coalesce over 250ms.
/// - **C4 (Dual-Generation Cancellation)**: `cancelSweep` advances BOTH `sweepGeneration` and ALL
///   `targetGenerations` and clears pending buffered samples; callbacks verify both stamps.
/// - **C5 (Endpoint-Verified Health Ingestion)**: `proxyHub.ingestSentinelHealthReport(_:forConfig:)`
///   prevents stale port sweeps from overwriting `.stale` on newly switched configs.
/// - **C6 (Atomic Config-Switch Clear)**: `handleProxyConfigChanged` cancels active sweeps/routes/audits
///   and atomically resets egress, route, IPv6, dual-path, policy, drift, and timezone state.
/// - **C8 (Non-Cancellation Failure Transparency)**: Non-cancellation exceptions record structured
///   `ProxySentinelEventKind` failures and update `lastErrorMessage` / alert state instead of dropping silently.
@MainActor
@Observable
public final class ProxySentinelViewModel {
    private static let logger = Logger(subsystem: "dev.himalaya.app", category: "ProxySentinelViewModel")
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
        }
    }
    public var selectedTargetID: String?
    public var selectedTimeRange: ProxyMonitorTimeRange = .recent {
        didSet {
            guard selectedTimeRange != oldValue else { return }
            recomputeAllMetricsForSelectedRange()
        }
    }
    public var selectedRange: ProxyMonitorTimeRange {
        get { selectedTimeRange }
        set { selectedTimeRange = newValue }
    }

    // Fine-grained @Observable projections (UI reads these O(1) snapshots)
    public private(set) var targets: [ProbeTarget]
    public private(set) var metricsByTargetID: [String: ProxyTargetMetricsSnapshot] = [:]
    public private(set) var latestSampleByTargetID: [String: ProbeTargetSample] = [:]
    public private(set) var probingTargetIDs: Set<String> = []
    public private(set) var sweepPhase: ProxySweepPhase = .idle
    public private(set) var lastSweepSettledAt: Date?
    public private(set) var lastSweepDurationMs: Int?

    // Route tracing state & report
    public private(set) var routeTraceState: RouteTraceMachine.State = .idle
    public private(set) var routeReport: RouteTraceReport? = nil
    public private(set) var lastRoutePath: ProxyRoutePathSnapshot?
    public var routeTargetKind: RouteTraceTargetKind = .vpnEgress
    public var customProxyHostText: String = ""

    // Leak truth state & egress
    public private(set) var leakTruthState: LeakAuditSnapshot
    public private(set) var leakAuditPhase: ActiveLeakAuditPhase = .idle
    public private(set) var lastEgress: ProxyEgressIdentity?
    public private(set) var lastDriftSummary: String?
    public private(set) var timezoneReport: TimezoneAlignmentReport
    public private(set) var alertOnTimezoneMismatch: Bool = false
    public private(set) var events: [ProxySentinelEvent]
    public private(set) var alertSnapshot: ProxySentinelAlertSnapshot = .initial
    public private(set) var lastErrorMessage: String? = nil

    // Sheet, preflight & masking states
    public private(set) var preflightState: CustomTargetPreflightState = .idle
    public private(set) var confirmBadge: SentinelConfirmBadge = .none
    public private(set) var inMemoryRawEgressIP: String? = nil
    public var configSheetPhase: ProxySheetPhase = .hidden
    public var targetCatalogSheetPhase: ProxySheetPhase = .hidden
    public var egressMaskPhase: ProxyEgressMaskPhase = .masked

    // Explicit FSMs (non-persisted runtime truth)
    public private(set) var alertMachine: ProxySentinelAlertMachine = ProxySentinelAlertMachine()
    @ObservationIgnored public private(set) var routeTraceMachine: RouteTraceMachine = RouteTraceMachine()
    @ObservationIgnored public private(set) var leakTruthMachine: LeakAuditTruthMachine

    /// `@ObservationIgnored` backing store so internal mutations never cause broad SwiftUI invalidation.
    @ObservationIgnored private var persistedState: ProxySentinelPersistedState
    public var persisted: ProxySentinelPersistedState { persistedState }

    @ObservationIgnored public var onAlertSnapshotChanged: (@MainActor (ProxySentinelAlertSnapshot) -> Void)?

    @ObservationIgnored private let probeService: any ProxySentinelProbing
    @ObservationIgnored private let metricsEngine: SentinelMetricsEngine
    @ObservationIgnored private let enableIO: Bool
    @ObservationIgnored private let autoStartTasks: Bool
    @ObservationIgnored private let persistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.proxy.sentinel.fifo")

    @ObservationIgnored private var isMetricsEngineHydrated: Bool = false
    @ObservationIgnored private var sweepGeneration: UInt64 = 0
    @ObservationIgnored private var leakAuditGeneration: UInt64 = 0
    @ObservationIgnored private var preflightGeneration: UInt64 = 0
    @ObservationIgnored private var rangeRecomputeGeneration: UInt64 = 0
    @ObservationIgnored private var targetGenerations: [String: UInt64] = [:]
    @ObservationIgnored private var targetTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeSweepTask: Task<Void, Never>?
    @ObservationIgnored private var activeRouteTask: Task<Void, Never>?
    @ObservationIgnored private var activeLeakTask: Task<Void, Never>?
    @ObservationIgnored private var activePreflightTask: Task<Void, Never>?
    @ObservationIgnored private var rangeRecomputeTask: Task<Void, Never>?
    @ObservationIgnored private var schedulerTask: Task<Void, Never>?
    @ObservationIgnored private var networkDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var wakeGraceTask: Task<Void, Never>?
    @ObservationIgnored private var confirmResetTask: Task<Void, Never>?
    @ObservationIgnored private var sampleCoalesceTask: Task<Void, Never>?
    @ObservationIgnored private var persistDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSampleCommits: [PendingSampleCommit] = []
    @ObservationIgnored private var hasDirtyPersistence: Bool = false
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private let pathMonitorQueue = DispatchQueue(label: "dev.himalaya.proxy.sentinel.netpath")
    @ObservationIgnored private var lastPathFingerprint: String?
    @ObservationIgnored private var sleepObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var wakeObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var isSystemSleeping: Bool = false

    private struct PendingSampleCommit {
        let sample: ProbeTargetSample
        let sweepGeneration: UInt64?
        let targetGeneration: UInt64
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
        overrideRouteReport: RouteTraceReport? = nil
    ) {
        self.proxyHub = proxyHub
        self.preferencesController = preferencesController
        self.paths = paths
        self.probeService = probeService
        self.metricsEngine = metricsEngine
        self.enableIO = enableIO
        self.autoStartTasks = autoStartTasks

        let loadedState: ProxySentinelPersistedState
        if let overridePersisted {
            loadedState = overridePersisted
        } else if enableIO && FileManager.default.fileExists(atPath: paths.proxySentinelHistoryURL.path) {
            do {
                loadedState = try AtomicFileStore.readJSON(
                    ProxySentinelPersistedState.self,
                    from: paths.proxySentinelHistoryURL
                )
            } catch {
                Self.logger.warning(
                    "Failed loading proxy sentinel history: \(error.localizedDescription, privacy: .private)"
                )
                loadedState = ProxySentinelPersistedState()
            }
        } else {
            loadedState = ProxySentinelPersistedState()
        }

        self.persistedState = loadedState
        self.targets = loadedState.targets
        self.lastEgress = loadedState.lastEgress
        self.lastRoutePath = loadedState.lastRoutePath
        self.lastDriftSummary = loadedState.lastDriftSummary
        self.lastSweepSettledAt = loadedState.lastSweepAt
        self.lastSweepDurationMs = loadedState.lastSweepDurationMs
        self.events = loadedState.events

        var latestByID: [String: ProbeTargetSample] = [:]
        var initialMetrics: [String: ProxyTargetMetricsSnapshot] = [:]
        for target in loadedState.targets {
            let targetSamples = loadedState.samples(for: target.id)
            if let last = targetSamples.last {
                latestByID[target.id] = last
            }
            initialMetrics[target.id] = ProxySentinelAggregator.metrics(
                for: target,
                samples: targetSamples,
                range: .recent
            )
        }
        self.latestSampleByTargetID = latestByID
        self.metricsByTargetID = initialMetrics

        let initialLeakSnapshot = LeakAuditSnapshot(
            dualPath: loadedState.lastDualPathStatus,
            ipv6: loadedState.lastIPv6Status,
            policy: loadedState.lastPolicy,
            directMaskedIP: loadedState.lastDirectMaskedIP
        )
        self.leakTruthMachine = LeakAuditTruthMachine(snapshot: initialLeakSnapshot)
        self.leakTruthState = initialLeakSnapshot

        self.timezoneReport = TimezoneAlignmentReport.evaluate(
            localTimeZone: .current,
            egressTimezoneID: loadedState.lastEgress?.timezoneID,
            hasVerifiedEgress: loadedState.lastEgress != nil
        )
        self.selectedTargetID = loadedState.enabledTargets.first?.id
        if let overrideRouteReport {
            self.routeReport = overrideRouteReport
            self.routeTraceState = .completed(overrideRouteReport)
        }

        recomputeAlertFromCurrentState(trigger: .scheduled, notifyCallback: false)
    }

    // MARK: - Derived Projections

    public var isSweeping: Bool {
        sweepPhase.isBusy
    }

    public var activeSweepRunID: UInt64 {
        sweepPhase.activeRunID
    }

    public var routeProbePhase: RouteProbePhase {
        routeTraceState.isBusy ? .probing(runID: routeTraceState.activeGeneration) : .idle
    }

    public var isProbingRoute: Bool {
        routeTraceState.isBusy
    }

    public var isRunningLeakAudit: Bool {
        leakAuditPhase.isRunning
    }

    public var inFlightTargetIDs: Set<String> {
        probingTargetIDs
    }

    public func isProbingTarget(_ id: String) -> Bool {
        probingTargetIDs.contains(id)
    }

    public var allTargets: [ProbeTarget] {
        targets
    }

    public var enabledTargets: [ProbeTarget] {
        targets.filter(\.isEnabled)
    }

    public var visibleEnabledTargets: [ProbeTarget] {
        enabledTargets.filter { selectedCategory.matches($0.category) }
    }

    public var selectedTarget: ProbeTarget? {
        if let id = selectedTargetID,
           let match = visibleEnabledTargets.first(where: { $0.id == id })
        {
            return match
        }
        return visibleEnabledTargets.first
    }

    public var selectedTargetMetrics: ProxyTargetMetricsSnapshot? {
        guard let target = selectedTarget else { return nil }
        return metrics(for: target)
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
        case .critical: return .red
        case .warning: return .amber
        case .healthy: return .green
        case .neutral: return proxyHub.sidebarBadgeTone
        }
    }

    public var displayEgressIPText: String {
        if egressMaskPhase.isRevealed, let raw = inMemoryRawEgressIP, !raw.isEmpty {
            return raw
        }
        return lastEgress?.maskedIP ?? "—"
    }

    public var canRevealEgressIP: Bool {
        guard let raw = inMemoryRawEgressIP else { return false }
        return !raw.isEmpty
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
        cancelSweep()
        cancelRouteTrace()
        cancelActiveLeakAudit()
        activePreflightTask?.cancel()
        activePreflightTask = nil
        rangeRecomputeTask?.cancel()
        rangeRecomputeTask = nil
        schedulerTask?.cancel()
        schedulerTask = nil
        networkDebounceTask?.cancel()
        networkDebounceTask = nil
        wakeGraceTask?.cancel()
        wakeGraceTask = nil
        confirmResetTask?.cancel()
        confirmResetTask = nil
        sampleCoalesceTask?.cancel()
        sampleCoalesceTask = nil
        persistDebounceTask?.cancel()
        persistDebounceTask = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
            self.sleepObserver = nil
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    public func flushPersistence() async {
        await flushPendingSamplesNow()
        guard enableIO else { return }
        persistDebounceTask?.cancel()
        persistDebounceTask = nil
        enqueueLatestSnapshotWrite()
        await persistenceQueue.flush()
    }

    // MARK: - Target Catalog Customization (Presets + Custom Endpoints + Preflight + Invariant I5)

    public func openTargetCatalogSheet() {
        targetCatalogSheetPhase = .presented
    }

    public func closeTargetCatalogSheet() {
        targetCatalogSheetPhase = .hidden
        resetPreflightState()
    }

    public func toggleTargetEnabled(id: String) {
        guard let idx = persistedState.targets.firstIndex(where: { $0.id == id }) else { return }
        persistedState.targets[idx].isEnabled.toggle()
        let updatedTarget = persistedState.targets[idx]
        targets = persistedState.targets
        if let existing = metricsByTargetID[id] {
            metricsByTargetID[id] = ProxyTargetMetricsSnapshot(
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
        ensureValidSelectedTarget()
        scheduleCoalescedPersist(immediate: true)
        recomputeAlertFromCurrentState(trigger: .manual, notifyCallback: true)
        if updatedTarget.isEnabled && enableIO {
            reprobeSingleTarget(id: id)
        }
    }

    @discardableResult
    public func addCustomTarget(
        name: String,
        urlString: String,
        category: ProbeCategory
    ) -> Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let validURL = ProbeTarget.validateHTTPSURLString(urlString) else {
            return false
        }
        let resolvedName = trimmedName.isEmpty ? (validURL.host ?? "Custom") : trimmedName
        let target = ProbeTarget(
            id: "custom.\(UUID().uuidString.lowercased())",
            name: resolvedName,
            urlString: validURL.absoluteString,
            category: category,
            expectation: .websiteReachable,
            isEnabled: true,
            isBuiltIn: false
        )
        persistedState.targets.append(target)
        targets = persistedState.targets
        metricsByTargetID[target.id] = ProxySentinelAggregator.metrics(
            for: target,
            samples: [],
            range: selectedTimeRange
        )
        if selectedCategory != .all && !selectedCategory.matches(category) {
            selectedCategory = .all
        }
        selectedTargetID = target.id
        scheduleCoalescedPersist(immediate: true)
        recomputeAlertFromCurrentState(trigger: .manual, notifyCallback: true)
        if enableIO {
            reprobeSingleTarget(id: target.id)
        }
        return true
    }

    @discardableResult
    public func updateCustomTarget(
        id: String,
        name: String,
        urlString: String,
        category: ProbeCategory
    ) -> Bool {
        guard let idx = persistedState.targets.firstIndex(where: { $0.id == id && !$0.isBuiltIn }),
              let validURL = ProbeTarget.validateHTTPSURLString(urlString)
        else {
            return false
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty ? (validURL.host ?? "Custom") : trimmedName
        let urlChanged = persistedState.targets[idx].urlString != validURL.absoluteString

        persistedState.targets[idx].name = resolvedName
        persistedState.targets[idx].urlString = validURL.absoluteString
        persistedState.targets[idx].category = category
        let updatedTarget = persistedState.targets[idx]
        targets = persistedState.targets

        if urlChanged {
            targetTasks[id]?.cancel()
            targetTasks.removeValue(forKey: id)
            _ = nextTargetGeneration(for: id)
            probingTargetIDs.remove(id)
            persistedState.samplesByTargetID.removeValue(forKey: id)
            latestSampleByTargetID.removeValue(forKey: id)
            Task { [metricsEngine] in
                await metricsEngine.removeTarget(id: id)
            }
            metricsByTargetID[id] = ProxySentinelAggregator.metrics(
                for: updatedTarget,
                samples: [],
                range: selectedTimeRange
            )
        } else if let existing = metricsByTargetID[id] {
            metricsByTargetID[id] = ProxyTargetMetricsSnapshot(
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

        if selectedCategory != .all && !selectedCategory.matches(category) {
            selectedCategory = .all
        }
        ensureValidSelectedTarget()
        scheduleCoalescedPersist(immediate: true)
        recomputeAlertFromCurrentState(trigger: .manual, notifyCallback: true)
        if updatedTarget.isEnabled && enableIO && urlChanged {
            reprobeSingleTarget(id: id)
        }
        return true
    }

    public func deleteCustomTarget(id: String) {
        guard let idx = persistedState.targets.firstIndex(where: { $0.id == id && !$0.isBuiltIn }) else {
            return
        }
        targetTasks[id]?.cancel()
        targetTasks.removeValue(forKey: id)
        _ = nextTargetGeneration(for: id)
        probingTargetIDs.remove(id)
        pendingSampleCommits.removeAll { $0.sample.targetID == id }
        persistedState.targets.remove(at: idx)
        persistedState.samplesByTargetID.removeValue(forKey: id)
        targets = persistedState.targets
        latestSampleByTargetID.removeValue(forKey: id)
        metricsByTargetID.removeValue(forKey: id)
        Task { [metricsEngine] in
            await metricsEngine.removeTarget(id: id)
        }
        ensureValidSelectedTarget()
        scheduleCoalescedPersist(immediate: true)
        recomputeAlertFromCurrentState(trigger: .manual, notifyCallback: true)
    }

    public func resetDefaultTargets() {
        for (_, task) in targetTasks { task.cancel() }
        targetTasks.removeAll()
        for id in Set(targetGenerations.keys).union(probingTargetIDs) {
            _ = nextTargetGeneration(for: id)
        }
        probingTargetIDs.removeAll()
        pendingSampleCommits.removeAll()
        persistedState.targets = ProbeTargetPresets.builtInTargets
        targets = persistedState.targets
        recomputeMetricsSynchronouslyFromPersisted()
        ensureValidSelectedTarget()
        scheduleCoalescedPersist(immediate: true)
        recomputeAlertFromCurrentState(trigger: .manual, notifyCallback: true)
    }

    public func preflightCustomTarget(urlString: String) {
        activePreflightTask?.cancel()
        let generation = nextPreflightGeneration()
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
            } catch is CancellationError {
                guard self.preflightGeneration == generation else { return }
                self.activePreflightTask = nil
                self.preflightState = .idle
            } catch {
                guard self.preflightGeneration == generation else { return }
                self.activePreflightTask = nil
                self.preflightState = .failed(String(error.localizedDescription.prefix(80)))
            }
        }
    }

    public func resetPreflightState() {
        _ = nextPreflightGeneration()
        activePreflightTask?.cancel()
        activePreflightTask = nil
        preflightState = .idle
    }

    private func ensureValidSelectedTarget() {
        if let id = selectedTargetID,
           visibleEnabledTargets.contains(where: { $0.id == id })
        {
            return
        }
        selectedTargetID = visibleEnabledTargets.first?.id
    }

    // MARK: - Sheet, Masking & Settings Actions

    public func openConfigSheet() {
        configSheetPhase = .presented
    }

    public func closeConfigSheet(triggerProbe: Bool) {
        configSheetPhase = .hidden
        if triggerProbe {
            proxyHub.confirmCurrentConfig()
            runConcurrentSweep(trigger: .manual)
        }
    }

    public func toggleEgressIPMask() {
        guard canRevealEgressIP else {
            egressMaskPhase = .masked
            return
        }
        egressMaskPhase = egressMaskPhase.isRevealed ? .masked : .revealed
    }

    public func copyEgressIP(l10n: L10n) {
        let text = displayEgressIPText
        guard !text.isEmpty, text != "—" else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        flashConfirm(.copiedIP)
        if enableIO {
            HimalayaToastCenter.shared.show(
                l10n.copiedToast,
                tone: .success,
                deduplicationKey: "proxy.sentinel.copy.ip"
            )
        }
    }

    /// Toggles or sets whether timezone mismatch elevates alert severity (informational / muted by default).
    public func toggleTimezoneAlert(_ enabled: Bool? = nil) {
        let next = enabled ?? !alertOnTimezoneMismatch
        alertOnTimezoneMismatch = next
        _ = alertMachine.transition(.timezoneAlertSettingChanged(enabled: next))
        alertSnapshot = alertMachine.snapshot
        onAlertSnapshotChanged?(alertSnapshot)
    }

    public func toggleTimezoneAlertMute() {
        preferencesController.muteTimezoneMismatchAlert.toggle()
        handleTimezoneMuteChanged(preferencesController.muteTimezoneMismatchAlert)
    }

    public func handleMonitorIntervalChanged(_ interval: ProxyMonitorInterval) {
        restartSchedulerLoop()
    }

    public func handleTimezoneMuteChanged(_ muted: Bool) {
        toggleTimezoneAlert(!muted)
    }

    /// C6: Atomically resets stale egress, route, IPv6, dual-path, policy, drift summary, and generations
    /// whenever proxy endpoint/routing configuration changes.
    public func handleProxyConfigChanged() {
        cancelSweep()
        invalidateRouteTraceForConfigChange()
        invalidateLeakAuditForConfigChange()

        inMemoryRawEgressIP = nil
        egressMaskPhase = .masked
        lastErrorMessage = nil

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

        recomputeAlertFromCurrentState(trigger: .networkChange, notifyCallback: true)
        scheduleCoalescedPersist(immediate: true)
        guard enableIO, autoStartTasks else { return }
        runConcurrentSweep(trigger: .networkChange)
    }

    public func clearHistory() {
        persistedState = ProxySentinelPersistedState(
            targets: persistedState.targets,
            lastEgress: persistedState.lastEgress,
            lastRoutePath: persistedState.lastRoutePath,
            lastPolicy: persistedState.lastPolicy,
            lastIPv6Status: persistedState.lastIPv6Status,
            lastDualPathStatus: persistedState.lastDualPathStatus,
            lastDirectMaskedIP: persistedState.lastDirectMaskedIP
        )
        events = []
        lastDriftSummary = nil
        latestSampleByTargetID.removeAll()
        pendingSampleCommits.removeAll()
        Task { [metricsEngine] in
            await metricsEngine.clearHistory()
        }
        recomputeMetricsSynchronouslyFromPersisted()
        scheduleCoalescedPersist(immediate: true)
        recomputeAlertFromCurrentState(trigger: .manual, notifyCallback: true)
    }

    public func toggleSweep(l10n: L10n) {
        if sweepPhase.isBusy {
            cancelSweep()
        } else {
            runConcurrentSweep(trigger: .manual)
        }
    }

    // MARK: - Concurrent Streaming Full Sweep (40ms Coalesced UI Commits + C4/C5/C8)

    public func runConcurrentSweep(trigger: ProxyAlertTriggerKind) {
        activeSweepTask?.cancel()
        let generation = nextSweepGeneration()
        let configSnapshot = proxyHub.config
        let targetsSnapshot = persistedState.enabledTargets
        sweepPhase = .sweeping(runID: generation)
        lastErrorMessage = nil

        var sweepTargetGens: [String: UInt64] = [:]
        for t in targetsSnapshot {
            targetTasks[t.id]?.cancel()
            targetTasks.removeValue(forKey: t.id)
            let tg = nextTargetGeneration(for: t.id)
            sweepTargetGens[t.id] = tg
            probingTargetIDs.insert(t.id)
        }
        pendingSampleCommits.removeAll { commit in
            sweepTargetGens[commit.sample.targetID] != nil
        }

        let service = probeService
        activeSweepTask = Task { [weak self] in
            guard let self else { return }
            do {
                let output = try await service.runConcurrentSweep(
                    config: configSnapshot,
                    targets: targetsSnapshot,
                    onLocalHealthCompleted: { [weak self] report in
                        await MainActor.run {
                            guard let self, self.sweepGeneration == generation else { return }
                            self.proxyHub.ingestSentinelHealthReport(report, forConfig: configSnapshot)
                            self.recomputeAlertFromCurrentState(trigger: trigger, notifyCallback: true)
                        }
                    },
                    onTargetCompleted: { [weak self] sample in
                        await MainActor.run {
                            guard let self,
                                  self.sweepGeneration == generation,
                                  let expectedTargetGen = sweepTargetGens[sample.targetID],
                                  self.targetGenerations[sample.targetID] == expectedTargetGen
                            else {
                                return
                            }
                            self.enqueueSampleCommit(
                                sample: sample,
                                sweepGeneration: generation,
                                targetGeneration: expectedTargetGen
                            )
                        }
                    },
                    onEgressCompleted: { [weak self] egressOutput in
                        await MainActor.run {
                            guard let self, self.sweepGeneration == generation else { return }
                            self.applyEgressUpdate(egressOutput)
                        }
                    },
                    onRouteCompleted: { [weak self] routeSnapshot in
                        await MainActor.run {
                            guard let self, self.sweepGeneration == generation else { return }
                            self.persistedState.lastRoutePath = routeSnapshot
                            self.lastRoutePath = routeSnapshot
                        }
                    },
                    onPolicyCompleted: { [weak self] policy, passiveIPv6 in
                        await MainActor.run {
                            guard let self, self.sweepGeneration == generation else { return }
                            let localHealthy = configSnapshot.routingMode == .direct
                                || (self.proxyHub.probeState.displayReport?.isHealthy ?? false)
                            let hasGlobalV6 = (passiveIPv6 == .localInterfaceExposed)
                            _ = self.leakTruthMachine.transition(
                                .passiveObserved(
                                    routingMode: configSnapshot.routingMode,
                                    localProxyReachable: localHealthy,
                                    hasGlobalIPv6: hasGlobalV6,
                                    egressCountryCode: self.lastEgress?.countryCode,
                                    policy: policy
                                )
                            )
                            self.syncLeakTruthFromMachine()
                        }
                    }
                )

                await self.flushPendingSamplesNow()
                guard !Task.isCancelled, self.sweepGeneration == generation else { return }

                self.activeSweepTask = nil
                self.sweepPhase = .idle
                for t in targetsSnapshot where self.targetGenerations[t.id] == sweepTargetGens[t.id] {
                    self.probingTargetIDs.remove(t.id)
                }

                let settledAt = Date()
                self.persistedState.lastSweepDurationMs = output.elapsedMs
                self.persistedState.lastSweepAt = settledAt
                self.lastSweepDurationMs = output.elapsedMs
                self.lastSweepSettledAt = settledAt

                // Re-sync passive leak posture with final sweep output
                let localHealthy = configSnapshot.routingMode == .direct || output.localHealth.isHealthy
                let hasGlobalV6 = (output.passiveIPv6Status == .localInterfaceExposed)
                _ = self.leakTruthMachine.transition(
                    .passiveObserved(
                        routingMode: configSnapshot.routingMode,
                        localProxyReachable: localHealthy,
                        hasGlobalIPv6: hasGlobalV6,
                        egressCountryCode: output.egress?.identity.countryCode,
                        policy: output.policy
                    )
                )
                self.syncLeakTruthFromMachine()

                self.recordStateTransitionEventsIfNeeded(output: output, trigger: trigger)
                self.recomputeAlertFromCurrentState(trigger: trigger, notifyCallback: true)
                self.scheduleCoalescedPersist(immediate: false)
                if trigger == .manual {
                    self.flashConfirm(.sweep)
                }
            } catch is CancellationError {
                guard self.sweepGeneration == generation else { return }
                self.activeSweepTask = nil
                self.sweepPhase = .idle
                for t in targetsSnapshot where self.targetGenerations[t.id] == sweepTargetGens[t.id] {
                    self.probingTargetIDs.remove(t.id)
                }
            } catch {
                guard self.sweepGeneration == generation else { return }
                self.activeSweepTask = nil
                self.sweepPhase = .idle
                for t in targetsSnapshot where self.targetGenerations[t.id] == sweepTargetGens[t.id] {
                    self.probingTargetIDs.remove(t.id)
                }
                // C8: Explicit structured error logging & alert recompute (never drop silently to .idle)
                let summary = Self.conciseErrorDescription(error)
                self.lastErrorMessage = summary
                self.appendEvent(ProxySentinelEvent(kind: .sweepFailed(reason: summary)))
                self.recomputeAlertFromCurrentState(trigger: trigger, notifyCallback: true)
                self.scheduleCoalescedPersist(immediate: false)
                Self.logger.error("Concurrent sentinel sweep failed: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    /// C4: Advances BOTH `sweepGeneration` AND every `targetGenerations` entry, purges buffered
    /// samples, and clears `probingTargetIDs` so late callbacks from the cancelled run never mutate state.
    public func cancelSweep() {
        let wasBusy = sweepPhase.isBusy
        if wasBusy {
            let currentRun = sweepPhase.activeRunID
            sweepPhase = .canceling(runID: currentRun)
        }
        _ = nextSweepGeneration()
        for id in Set(targetGenerations.keys).union(probingTargetIDs).union(targets.map(\.id)) {
            _ = nextTargetGeneration(for: id)
        }
        activeSweepTask?.cancel()
        activeSweepTask = nil
        for (_, task) in targetTasks { task.cancel() }
        targetTasks.removeAll()
        sampleCoalesceTask?.cancel()
        sampleCoalesceTask = nil
        pendingSampleCommits.removeAll()
        probingTargetIDs.removeAll()
        sweepPhase = .idle
    }

    // MARK: - Independent Single Target Re-Probe (Invariant I2: Zero Cross-Target Interference)

    public func reprobeSingleTarget(id targetID: String) {
        guard let target = persistedState.targets.first(where: { $0.id == targetID }) else { return }
        targetTasks[targetID]?.cancel()
        let generation = nextTargetGeneration(for: targetID)
        probingTargetIDs.insert(targetID)

        let configSnapshot = proxyHub.config
        let service = probeService

        targetTasks[targetID] = Task { [weak self] in
            guard let self else { return }
            do {
                let sample = try await service.probeSingleTarget(target, config: configSnapshot)
                guard !Task.isCancelled, self.targetGenerations[targetID] == generation else { return }
                self.targetTasks.removeValue(forKey: targetID)
                self.enqueueSampleCommit(
                    sample: sample,
                    sweepGeneration: nil,
                    targetGeneration: generation
                )
                await self.flushPendingSamplesNow()
                guard self.targetGenerations[targetID] == generation else { return }
                self.recomputeAlertFromCurrentState(trigger: .manual, notifyCallback: true)
                self.scheduleCoalescedPersist(immediate: false)
            } catch is CancellationError {
                guard self.targetGenerations[targetID] == generation else { return }
                self.targetTasks.removeValue(forKey: targetID)
                self.probingTargetIDs.remove(targetID)
            } catch {
                guard self.targetGenerations[targetID] == generation else { return }
                self.targetTasks.removeValue(forKey: targetID)
                self.probingTargetIDs.remove(targetID)
                let summary = Self.conciseErrorDescription(error)
                self.lastErrorMessage = summary
                self.appendEvent(ProxySentinelEvent(kind: .sweepFailed(reason: summary)))
                self.scheduleCoalescedPersist(immediate: false)
            }
        }
    }

    public func reprobeSingleTarget(_ targetID: String) {
        reprobeSingleTarget(id: targetID)
    }

    // MARK: - Two-Phase Streaming Route Trace (Driven by RouteTraceMachine)

    public func startRouteTrace(target: RouteTraceTargetKind? = nil) {
        let chosenTarget = target ?? routeTargetKind
        routeTargetKind = chosenTarget
        guard !routeTraceMachine.isBusy else { return }

        let targetDisplay: String = switch chosenTarget {
        case .vpnEgress:
            lastEgress.map { "\($0.countryCode ?? "—") · \($0.maskedIP)" }
                ?? proxyHub.endpointDisplayString()
        case .proxyHost(let host):
            host.trimmingCharacters(in: .whitespacesAndNewlines)
        case .probeTarget(let spec):
            URL(string: spec)?.host ?? spec
        }

        let effects = routeTraceMachine.transition(
            .start(targetKind: chosenTarget, targetDisplay: targetDisplay)
        )
        routeTraceState = routeTraceMachine.state
        lastErrorMessage = nil

        for effect in effects {
            switch effect {
            case .reportBlocked(let reason):
                routeReport = RouteTraceReport(
                    targetKind: chosenTarget,
                    targetDisplay: targetDisplay,
                    resolvedIP: nil,
                    hops: [],
                    verdict: RouteDetourVerdict(status: .blocked, summary: reason.rawValue),
                    earlyStoppedReason: reason == .fakeIPTarget ? .fakeIPHop : nil,
                    isPartial: false
                )

            case .resolveTarget(let gen, let kind, let display):
                launchStreamingRouteTraceTask(generation: gen, targetKind: kind, targetDisplay: display)

            case .none, .launchTraceroute, .terminateTraceroute, .reportCompleted, .reportFailed, .reportCancelled:
                break
            }
        }
    }

    public func cancelRouteTrace() {
        guard routeTraceMachine.isBusy else { return }
        let activeGen = routeTraceMachine.activeGeneration
        _ = routeTraceMachine.transition(.requestCancel)
        routeTraceState = routeTraceMachine.state
        if let task = activeRouteTask {
            task.cancel()
        } else {
            _ = routeTraceMachine.transition(.reaperSettled(generation: activeGen))
            routeTraceState = routeTraceMachine.state
        }
    }

    public func inspectRoutePath() {
        if routeTraceMachine.isBusy {
            cancelRouteTrace()
        } else {
            startRouteTrace(target: routeTargetKind)
        }
    }

    public func cancelRouteInspection() {
        cancelRouteTrace()
    }

    private func launchStreamingRouteTraceTask(
        generation: UInt64,
        targetKind: RouteTraceTargetKind,
        targetDisplay: String
    ) {
        activeRouteTask?.cancel()
        let configSnapshot = proxyHub.config
        let knownEgress: ProxyEgressProbeOutput? = {
            guard let id = lastEgress, let raw = inMemoryRawEgressIP, !raw.isEmpty else {
                return nil
            }
            return ProxyEgressProbeOutput(identity: id, rawIPForMemoryOnly: raw)
        }()
        let service = probeService

        activeRouteTask = Task { [weak self] in
            guard let self else { return }
            do {
                let finalReport = try await service.streamRouteTrace(
                    targetKind: targetKind,
                    config: configSnapshot,
                    knownEgress: knownEgress
                ) { [weak self] update in
                    await MainActor.run {
                        guard let self, self.routeTraceMachine.activeGeneration == generation else { return }
                        switch update {
                        case .egressAnchor(let routeSnapshot, let egress, let resolvedTargetIP):
                            self.persistedState.lastRoutePath = routeSnapshot
                            self.lastRoutePath = routeSnapshot
                            if let egress {
                                self.applyEgressUpdate(egress)
                            }
                            if let resolvedTargetIP, case .resolvingTarget = self.routeTraceMachine.state {
                                let isRestricted = egress?.identity.countryCode.map {
                                    NetworkDiagnosticsService.restrictedRegionCodes.contains($0)
                                } ?? false
                                _ = self.routeTraceMachine.transition(
                                    .targetResolved(
                                        generation: generation,
                                        resolvedIP: resolvedTargetIP,
                                        isRestrictedRegion: isRestricted
                                    )
                                )
                                self.routeTraceState = self.routeTraceMachine.state
                            }

                        case .hopUpdated(let partialReport):
                            if case .resolvingTarget = self.routeTraceMachine.state,
                               let resolvedIP = partialReport.resolvedIP
                            {
                                let isRestricted = self.lastEgress?.countryCode.map {
                                    NetworkDiagnosticsService.restrictedRegionCodes.contains($0)
                                } ?? false
                                _ = self.routeTraceMachine.transition(
                                    .targetResolved(
                                        generation: generation,
                                        resolvedIP: resolvedIP,
                                        isRestrictedRegion: isRestricted
                                    )
                                )
                            }
                            if let lastHop = partialReport.hops.last {
                                _ = self.routeTraceMachine.transition(
                                    .hopReceived(generation: generation, hop: lastHop)
                                )
                            }
                            self.routeReport = partialReport
                            self.routeTraceState = self.routeTraceMachine.state
                        }
                    }
                }

                guard self.routeTraceMachine.activeGeneration == generation else { return }
                self.activeRouteTask = nil

                if self.routeTraceMachine.isCanceling {
                    _ = self.routeTraceMachine.transition(.reaperSettled(generation: generation))
                    self.routeTraceState = self.routeTraceMachine.state
                    if case .completed = self.routeTraceMachine.state {
                        self.routeReport = finalReport
                        self.scheduleCoalescedPersist(immediate: false)
                        self.flashConfirm(.routeTrace)
                    }
                    return
                }

                if finalReport.verdict.status == .blocked {
                    if case .resolvingTarget = self.routeTraceMachine.state {
                        let blockReason: RouteTraceBlockReason = {
                            if finalReport.earlyStoppedReason == .fakeIPHop {
                                return .fakeIPTarget
                            }
                            if finalReport.resolvedIP == nil {
                                if case .vpnEgress = targetKind {
                                    return .proxyUnreachable
                                }
                                return .invalidTarget
                            }
                            return .privateOrReservedIP
                        }()
                        _ = self.routeTraceMachine.transition(
                            .targetBlocked(generation: generation, reason: blockReason)
                        )
                    }
                    self.routeReport = finalReport
                    self.routeTraceState = self.routeTraceMachine.state
                    return
                }

                if finalReport.verdict.status == .failed {
                    if case .resolvingTarget = self.routeTraceMachine.state {
                        _ = self.routeTraceMachine.transition(
                            .targetResolutionFailed(generation: generation, kind: .dnsResolutionFailed)
                        )
                    } else {
                        _ = self.routeTraceMachine.transition(
                            .traceFailed(generation: generation, kind: .unexpectedExit)
                        )
                    }
                    self.routeReport = finalReport
                    self.routeTraceState = self.routeTraceMachine.state
                    self.lastErrorMessage = finalReport.verdict.summary
                    self.appendEvent(ProxySentinelEvent(kind: .routeTraceFailed(reason: finalReport.verdict.summary)))
                    self.scheduleCoalescedPersist(immediate: false)
                    return
                }

                if case .resolvingTarget = self.routeTraceMachine.state, let resolvedIP = finalReport.resolvedIP {
                    _ = self.routeTraceMachine.transition(
                        .targetResolved(generation: generation, resolvedIP: resolvedIP, isRestrictedRegion: false)
                    )
                }
                _ = self.routeTraceMachine.transition(
                    .traceFinished(generation: generation, earlyStopReason: finalReport.earlyStoppedReason)
                )
                self.routeReport = finalReport
                self.routeTraceState = self.routeTraceMachine.state

                if finalReport.verdict.status == .detourDetected,
                   let ratio = finalReport.verdict.detourRatio
                {
                    let corridor = finalReport.verdict.viaCountries.joined(separator: " -> ")
                    self.appendEvent(ProxySentinelEvent(kind: .routeDetourDetected(corridor: corridor, ratio: ratio)))
                }
                self.scheduleCoalescedPersist(immediate: false)
                self.flashConfirm(.routeTrace)
            } catch is CancellationError {
                guard self.routeTraceMachine.activeGeneration == generation else { return }
                self.activeRouteTask = nil
                if !self.routeTraceMachine.isCanceling {
                    _ = self.routeTraceMachine.transition(.requestCancel)
                }
                _ = self.routeTraceMachine.transition(.reaperSettled(generation: generation))
                self.routeTraceState = self.routeTraceMachine.state
            } catch {
                guard self.routeTraceMachine.activeGeneration == generation else { return }
                self.activeRouteTask = nil
                let summary = Self.conciseErrorDescription(error)
                if case .resolvingTarget = self.routeTraceMachine.state {
                    _ = self.routeTraceMachine.transition(
                        .targetResolutionFailed(generation: generation, kind: .dnsResolutionFailed)
                    )
                } else {
                    _ = self.routeTraceMachine.transition(
                        .traceFailed(generation: generation, kind: .unexpectedExit)
                    )
                }
                self.routeTraceState = self.routeTraceMachine.state
                self.lastErrorMessage = summary
                self.appendEvent(ProxySentinelEvent(kind: .routeTraceFailed(reason: summary)))
                self.scheduleCoalescedPersist(immediate: false)
                Self.logger.error("Route trace failed: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func invalidateRouteTraceForConfigChange() {
        let activeGen = routeTraceMachine.activeGeneration
        _ = routeTraceMachine.transition(.invalidate)
        routeTraceState = routeTraceMachine.state
        if let task = activeRouteTask {
            task.cancel()
        } else if routeTraceMachine.isCanceling {
            _ = routeTraceMachine.transition(.reaperSettled(generation: activeGen))
            routeTraceState = routeTraceMachine.state
        }
    }

    // MARK: - Explicit User-Triggered Active Dual-Path & IPv6 Leak Audit (LeakAuditTruthMachine)

    public func runActiveLeakAudit() {
        guard !leakAuditPhase.isRunning else {
            cancelActiveLeakAudit()
            return
        }
        let configSnapshot = proxyHub.config
        let generation = nextLeakAuditGeneration()
        let fsmEffects = leakTruthMachine.transition(.startAudit(routingMode: configSnapshot.routingMode))
        let fsmGen: UInt64 = {
            for effect in fsmEffects {
                if case .beginAudit(let g, _) = effect { return g }
            }
            return leakTruthMachine.activeGeneration
        }()

        leakAuditPhase = .running(runID: generation)
        lastErrorMessage = nil

        let knownEgress: ProxyEgressProbeOutput? = {
            guard let id = lastEgress, let raw = inMemoryRawEgressIP, !raw.isEmpty else {
                return nil
            }
            return ProxyEgressProbeOutput(identity: id, rawIPForMemoryOnly: raw)
        }()
        let service = probeService

        activeLeakTask = Task { [weak self] in
            guard let self else { return }
            do {
                let audit = try await service.runActiveLeakAudit(
                    config: configSnapshot,
                    knownProxyEgress: knownEgress
                )
                guard !Task.isCancelled, self.leakAuditGeneration == generation else { return }
                self.activeLeakTask = nil
                self.leakAuditPhase = .idle
                if let refreshed = audit.refreshedEgress {
                    self.applyEgressUpdate(refreshed)
                }

                if let truthInput = audit.truthInput, self.leakTruthMachine.activeGeneration == fsmGen {
                    _ = self.leakTruthMachine.transition(.auditCompleted(generation: fsmGen, input: truthInput))
                    self.syncLeakTruthFromMachine()
                } else {
                    self.persistedState.lastDualPathStatus = audit.dualPathStatus
                    self.persistedState.lastIPv6Status = audit.ipv6Status
                    self.persistedState.lastDirectMaskedIP = audit.directMaskedIP
                    self.leakTruthState = LeakAuditSnapshot(
                        dualPath: audit.dualPathStatus,
                        ipv6: audit.ipv6Status,
                        policy: self.persistedState.lastPolicy,
                        directMaskedIP: audit.directMaskedIP
                    )
                }

                let effectiveDualPath = self.leakTruthState.dualPath
                let effectiveIPv6 = self.leakTruthState.ipv6

                if case .leaked(let maskedV6) = effectiveIPv6 {
                    self.appendEvent(ProxySentinelEvent(kind: .ipv6LeakDetected(maskedIPv6: maskedV6)))
                }
                if case .leaked(let shared) = effectiveDualPath {
                    self.appendEvent(ProxySentinelEvent(kind: .dualPathLeakDetected(sharedMaskedIP: shared)))
                }
                if case .gatewayManaged = effectiveDualPath {
                    self.appendEvent(ProxySentinelEvent(kind: .transparentModeDetected))
                } else if case .inconclusive(let reason) = effectiveDualPath {
                    self.appendEvent(ProxySentinelEvent(kind: .activeLeakAuditInconclusive(reason: reason)))
                } else if case .inconclusive(let reason) = effectiveIPv6 {
                    self.appendEvent(ProxySentinelEvent(kind: .activeLeakAuditInconclusive(reason: reason)))
                } else if effectiveDualPath.isVerifiedIsolated && effectiveIPv6.isVerifiedClean {
                    self.appendEvent(ProxySentinelEvent(kind: .activeLeakAuditPassed))
                }

                self.recomputeAlertFromCurrentState(trigger: .manual, notifyCallback: true)
                self.scheduleCoalescedPersist(immediate: false)
                self.flashConfirm(.leakAudit)
            } catch is CancellationError {
                guard self.leakAuditGeneration == generation else { return }
                self.activeLeakTask = nil
                self.leakAuditPhase = .idle
                if self.leakTruthMachine.activeGeneration == fsmGen {
                    if !self.leakTruthMachine.isCanceling {
                        _ = self.leakTruthMachine.transition(.requestCancel)
                    }
                    _ = self.leakTruthMachine.transition(.cancelSettled(generation: fsmGen))
                    self.syncLeakTruthFromMachine()
                }
            } catch {
                guard self.leakAuditGeneration == generation else { return }
                self.activeLeakTask = nil
                self.leakAuditPhase = .idle
                let summary = Self.conciseErrorDescription(error)
                let hasGlobalV6 = (self.leakTruthState.ipv6 == .localInterfaceExposed)
                if self.leakTruthMachine.activeGeneration == fsmGen {
                    _ = self.leakTruthMachine.transition(
                        .auditFailed(generation: fsmGen, reason: summary, hasLocalGlobalIPv6: hasGlobalV6)
                    )
                    self.syncLeakTruthFromMachine()
                }
                self.lastErrorMessage = summary
                self.appendEvent(ProxySentinelEvent(kind: .leakAuditFailed(reason: summary)))
                self.recomputeAlertFromCurrentState(trigger: .manual, notifyCallback: true)
                self.scheduleCoalescedPersist(immediate: false)
                Self.logger.error("Active leak audit failed: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    public func cancelActiveLeakAudit() {
        _ = nextLeakAuditGeneration()
        let activeFSMGen = leakTruthMachine.activeGeneration
        if leakTruthMachine.isAuditing {
            _ = leakTruthMachine.transition(.requestCancel)
        }
        activeLeakTask?.cancel()
        activeLeakTask = nil
        leakAuditPhase = .idle
        if leakTruthMachine.isCanceling {
            _ = leakTruthMachine.transition(.cancelSettled(generation: activeFSMGen))
            syncLeakTruthFromMachine()
        }
    }

    private func invalidateLeakAuditForConfigChange() {
        _ = nextLeakAuditGeneration()
        let activeFSMGen = leakTruthMachine.activeGeneration
        activeLeakTask?.cancel()
        activeLeakTask = nil
        leakAuditPhase = .idle
        _ = leakTruthMachine.transition(.proxyConfigChanged)
        if leakTruthMachine.isCanceling {
            _ = leakTruthMachine.transition(.cancelSettled(generation: activeFSMGen))
        }
        syncLeakTruthFromMachine()
    }

    private func syncLeakTruthFromMachine() {
        let snap = leakTruthMachine.snapshot
        leakTruthState = snap
        persistedState.lastDualPathStatus = snap.dualPath
        persistedState.lastIPv6Status = snap.ipv6
        persistedState.lastPolicy = snap.policy
        persistedState.lastDirectMaskedIP = snap.directMaskedIP
    }

    // MARK: - 40ms Coalesced Sample Ingestion & Off-Main Metrics Hydration

    private func enqueueSampleCommit(
        sample: ProbeTargetSample,
        sweepGeneration: UInt64?,
        targetGeneration: UInt64
    ) {
        pendingSampleCommits.append(
            PendingSampleCommit(
                sample: sample,
                sweepGeneration: sweepGeneration,
                targetGeneration: targetGeneration
            )
        )
        guard sampleCoalesceTask == nil else { return }
        sampleCoalesceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Self.sampleBatchCoalesceMs))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.flushPendingSamplesNow()
        }
    }

    private func flushPendingSamplesNow() async {
        sampleCoalesceTask?.cancel()
        sampleCoalesceTask = nil
        guard !pendingSampleCommits.isEmpty else { return }

        let batch = pendingSampleCommits
        pendingSampleCommits.removeAll(keepingCapacity: true)

        func filterValidCommits(_ commits: [PendingSampleCommit]) -> [PendingSampleCommit] {
            commits.filter { commit in
                if let expectedSweepGen = commit.sweepGeneration, expectedSweepGen != sweepGeneration {
                    return false
                }
                return targetGenerations[commit.sample.targetID] == commit.targetGeneration
            }
        }

        let preAwaitCommits = filterValidCommits(batch)
        guard !preAwaitCommits.isEmpty else { return }

        await ensureMetricsEngineHydrated()
        let activeCommits = filterValidCommits(preAwaitCommits)
        guard !activeCommits.isEmpty else { return }

        let now = Date()
        let targetsByID = Dictionary(uniqueKeysWithValues: persistedState.targets.map { ($0.id, $0) })
        let activeSamples = activeCommits.map(\.sample)
        let snapshots = await metricsEngine.recordSamples(
            activeSamples,
            targetsByID: targetsByID,
            range: selectedTimeRange,
            now: now
        )

        let postAwaitCommits = filterValidCommits(activeCommits)
        if postAwaitCommits.count != activeCommits.count {
            // Re-hydrate on next cycle if a sweep/target cancellation occurred while awaiting metricsEngine.
            isMetricsEngineHydrated = false
        }
        for commit in postAwaitCommits {
            let sample = commit.sample
            persistedState.appendSample(sample, now: now)
            latestSampleByTargetID[sample.targetID] = sample
            if let snapshot = snapshots[sample.targetID] {
                metricsByTargetID[sample.targetID] = snapshot
            }
            probingTargetIDs.remove(sample.targetID)
        }
    }

    private func ensureMetricsEngineHydrated() async {
        guard !isMetricsEngineHydrated else { return }
        isMetricsEngineHydrated = true
        let initialSnapshots = await metricsEngine.hydrate(
            targets: persistedState.targets,
            samplesByTargetID: persistedState.samplesByTargetID,
            range: selectedTimeRange,
            now: Date()
        )
        for (id, snapshot) in initialSnapshots {
            metricsByTargetID[id] = snapshot
        }
    }

    private func recomputeAllMetricsForSelectedRange() {
        let range = selectedTimeRange
        let currentTargets = targets
        rangeRecomputeTask?.cancel()
        let gen = nextRangeRecomputeGeneration()

        // Immediate synchronous baseline so UI switches time range without 1-frame lag,
        // while keeping SentinelMetricsEngine synchronized off-main-thread.
        recomputeMetricsSynchronouslyFromPersisted()

        rangeRecomputeTask = Task { [weak self] in
            guard let self else { return }
            await self.ensureMetricsEngineHydrated()
            let updated = await self.metricsEngine.snapshots(
                for: currentTargets,
                range: range,
                now: Date()
            )
            guard !Task.isCancelled, self.rangeRecomputeGeneration == gen else { return }
            self.metricsByTargetID = updated
        }
    }

    private func recomputeMetricsSynchronouslyFromPersisted() {
        let now = Date()
        var next: [String: ProxyTargetMetricsSnapshot] = [:]
        next.reserveCapacity(persistedState.targets.count)
        for target in persistedState.targets {
            next[target.id] = ProxySentinelAggregator.metrics(
                for: target,
                samples: persistedState.samples(for: target.id),
                range: selectedTimeRange,
                now: now
            )
        }
        metricsByTargetID = next
    }

    // MARK: - Internal State, Structured Events & Alert Reduction (C3 & C7)

    private func applyEgressUpdate(_ output: ProxyEgressProbeOutput?) {
        guard let output else {
            inMemoryRawEgressIP = nil
            egressMaskPhase = .masked
            return
        }
        let previous = persistedState.lastEgress
        if let prevCountry = previous?.countryCode,
           let nextCountry = output.identity.countryCode,
           prevCountry != nextCountry
        {
            let driftMsg = "\(prevCountry) -> \(nextCountry) (\(output.identity.maskedIP))"
            persistedState.lastDriftSummary = driftMsg
            lastDriftSummary = driftMsg
            appendEvent(
                ProxySentinelEvent(
                    kind: .egressNodeDrifted(
                        fromCountry: prevCountry,
                        toCountry: nextCountry,
                        maskedIP: output.identity.maskedIP
                    )
                )
            )
        }
        inMemoryRawEgressIP = output.rawIPForMemoryOnly
        persistedState.lastEgress = output.identity
        lastEgress = output.identity
        timezoneReport = TimezoneAlignmentReport.evaluate(
            localTimeZone: .current,
            egressTimezoneID: output.identity.timezoneID,
            hasVerifiedEgress: true
        )
    }

    private func recordStateTransitionEventsIfNeeded(
        output: ProxySentinelSweepOutput,
        trigger: ProxyAlertTriggerKind
    ) {
        let previousSeverity = alertMachine.snapshot.severity
        let allUnreachable = !output.samples.isEmpty
            && output.samples.allSatisfy { $0.status == .unreachable }
        let restrictedIDs = Set(output.samples.filter { $0.status == .restricted }.map(\.targetID))
        let restrictedNames = persistedState.targets.filter { restrictedIDs.contains($0.id) }.map(\.name)

        if !output.localHealth.isHealthy && proxyHub.config.routingMode == .externalProxy {
            appendEvent(
                ProxySentinelEvent(
                    kind: .localProxyUnreachable(endpoint: proxyHub.endpointDisplayString())
                )
            )
        } else if allUnreachable {
            appendEvent(ProxySentinelEvent(kind: .allTargetsUnreachable))
        } else if !restrictedNames.isEmpty {
            appendEvent(ProxySentinelEvent(kind: .targetsRestricted(targetNames: restrictedNames)))
        } else if previousSeverity == .critical && !allUnreachable {
            appendEvent(ProxySentinelEvent(kind: .connectivityRecovered(elapsedMs: output.elapsedMs)))
        } else if trigger == .manual {
            let reachableSamples = output.samples.filter { $0.status.isHealthyOrDegradedReachable }
            let sortedLatencies = reachableSamples.compactMap(\.latencyMs).sorted()
            let medianMs = ProxySentinelAggregator.computePercentile(sortedValues: sortedLatencies, fraction: 0.50)
            appendEvent(
                ProxySentinelEvent(
                    kind: .sweepCompleted(
                        reachableCount: reachableSamples.count,
                        totalCount: output.samples.count,
                        elapsedMs: output.elapsedMs,
                        medianMs: medianMs
                    )
                )
            )
        }
    }

    private func appendEvent(_ event: ProxySentinelEvent) {
        persistedState.appendEvent(event)
        events = persistedState.events
    }

    private func recomputeAlertFromCurrentState(
        trigger: ProxyAlertTriggerKind,
        notifyCallback: Bool
    ) {
        let cfg = proxyHub.config
        let localReport = proxyHub.probeState.displayReport
        // C3: On cold start when localReport == nil in externalProxy mode, proxyHealthKnown MUST be false!
        let proxyHealthKnown = (cfg.routingMode == .direct) || (localReport != nil)
        let proxyReachable: Bool = {
            if cfg.routingMode == .direct { return true }
            return localReport?.isHealthy ?? false
        }()
        let proxyHTTPOnly = (cfg.routingMode == .externalProxy) && (localReport?.httpOnlyDetected == true)

        let enabled = persistedState.enabledTargets
        let latestSamples = enabled.compactMap { persistedState.latestSample(for: $0.id) }
        let unreachableCount = latestSamples.filter { $0.status == .unreachable }.count
        let restrictedCount = latestSamples.filter { $0.status == .restricted }.count
        let highLatencyCount = latestSamples.filter { $0.status == .highLatency }.count

        let ipv6Leaked = leakTruthState.ipv6.isLeaked
        let dualPathLeaked = leakTruthState.dualPath.isLeaked
        let egressCountry = persistedState.lastEgress?.countryCode
        let egressBlocked = egressCountry.map { NetworkDiagnosticsService.hardBlockedRegionCodes.contains($0) } ?? false
        let egressRestricted = !egressBlocked && (egressCountry.map { NetworkDiagnosticsService.restrictedRegionCodes.contains($0) } ?? false)
        let tzMismatch = timezoneReport.status.isMismatched

        let observation = ProxySentinelObservation(
            trigger: trigger,
            proxyHealthKnown: proxyHealthKnown,
            proxyReachable: proxyReachable,
            proxyHTTPOnly: proxyHTTPOnly,
            ipv6Leaked: ipv6Leaked,
            dualPathLeaked: dualPathLeaked,
            egressBlockedRegion: egressBlocked,
            egressRestrictedRegion: egressRestricted,
            unreachableServiceCount: unreachableCount,
            evaluatedServiceCount: latestSamples.count,
            totalServiceCount: enabled.count,
            restrictedServiceCount: restrictedCount,
            highLatencyServiceCount: highLatencyCount,
            timezoneMismatch: tzMismatch,
            alertOnTimezoneMismatch: alertOnTimezoneMismatch
        )
        let updated = alertMachine.transition(.observed(observation))
        alertSnapshot = updated
        if notifyCallback {
            onAlertSnapshotChanged?(updated)
        }
    }

    // MARK: - Background Scheduler, NWPathMonitor & Sleep/Wake Grace (C7)

    private func restartSchedulerLoop() {
        schedulerTask?.cancel()
        schedulerTask = nil
        guard enableIO, autoStartTasks else { return }
        guard let intervalSec = preferencesController.proxyMonitorInterval.intervalSeconds else {
            return
        }
        schedulerTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(intervalSec))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                guard !self.isSystemSleeping else { continue }
                self.runConcurrentSweep(trigger: .scheduled)
            }
        }
    }

    private func startNetworkPathMonitorIfNeeded() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let ifaceNames = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
            let fingerprint = "\(path.status)|\(ifaceNames)"
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.lastPathFingerprint != nil else {
                    self.lastPathFingerprint = fingerprint
                    return
                }
                guard self.lastPathFingerprint != fingerprint else { return }
                self.lastPathFingerprint = fingerprint
                guard !self.isSystemSleeping else { return }
                self.scheduleNetworkChangeSweep()
            }
        }
        monitor.start(queue: pathMonitorQueue)
        pathMonitor = monitor
    }

    private func scheduleNetworkChangeSweep() {
        networkDebounceTask?.cancel()
        networkDebounceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Self.networkChangeDebounceMs))
            } catch {
                return
            }
            guard !Task.isCancelled, let self, !self.isSystemSleeping else { return }
            self.runConcurrentSweep(trigger: .networkChange)
        }
    }

    private func installPowerObserversIfNeeded() {
        let nc = NSWorkspace.shared.notificationCenter
        if sleepObserver == nil {
            sleepObserver = nc.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isSystemSleeping = true
                    self.cancelSweep()
                    self.networkDebounceTask?.cancel()
                    self.wakeGraceTask?.cancel()
                    let snap = self.alertMachine.transition(.systemWillSleep)
                    self.alertSnapshot = snap
                    self.onAlertSnapshotChanged?(snap)
                }
            }
        }
        if wakeObserver == nil {
            wakeObserver = nc.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isSystemSleeping = false
                    let snap = self.alertMachine.transition(.systemDidWake)
                    self.alertSnapshot = snap
                    self.onAlertSnapshotChanged?(snap)
                    self.wakeGraceTask?.cancel()
                    self.wakeGraceTask = Task { [weak self] in
                        do {
                            try await Task.sleep(for: .seconds(Self.wakeGraceSeconds))
                        } catch {
                            return
                        }
                        guard !Task.isCancelled, let self else { return }
                        let settled = self.alertMachine.transition(.wakeGraceExpired)
                        self.alertSnapshot = settled
                        self.onAlertSnapshotChanged?(settled)
                        self.runConcurrentSweep(trigger: .networkChange)
                    }
                }
            }
        }
    }

    // MARK: - Monotonic Generation Counters & 250ms Coalesced Persistence

    private func nextSweepGeneration() -> UInt64 {
        sweepGeneration &+= 1
        if sweepGeneration == 0 { sweepGeneration = 1 }
        return sweepGeneration
    }

    private func nextLeakAuditGeneration() -> UInt64 {
        leakAuditGeneration &+= 1
        if leakAuditGeneration == 0 { leakAuditGeneration = 1 }
        return leakAuditGeneration
    }

    private func nextPreflightGeneration() -> UInt64 {
        preflightGeneration &+= 1
        if preflightGeneration == 0 { preflightGeneration = 1 }
        return preflightGeneration
    }

    private func nextRangeRecomputeGeneration() -> UInt64 {
        rangeRecomputeGeneration &+= 1
        if rangeRecomputeGeneration == 0 { rangeRecomputeGeneration = 1 }
        return rangeRecomputeGeneration
    }

    private func nextTargetGeneration(for targetID: String) -> UInt64 {
        var next = (targetGenerations[targetID] ?? 0) &+ 1
        if next == 0 { next = 1 }
        targetGenerations[targetID] = next
        return next
    }

    private func flashConfirm(_ badge: SentinelConfirmBadge) {
        confirmBadge = badge
        confirmResetTask?.cancel()
        confirmResetTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(1200))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            if self.confirmBadge == badge {
                self.confirmBadge = .none
            }
        }
    }

    private func scheduleCoalescedPersist(immediate: Bool) {
        guard enableIO else { return }
        hasDirtyPersistence = true
        if immediate {
            persistDebounceTask?.cancel()
            persistDebounceTask = nil
            enqueueLatestSnapshotWrite()
            return
        }
        guard persistDebounceTask == nil else { return }
        persistDebounceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Self.persistenceCoalesceMs))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.persistDebounceTask = nil
            self.enqueueLatestSnapshotWrite()
        }
    }

    private func enqueueLatestSnapshotWrite() {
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

    private static func conciseErrorDescription(_ error: any Error) -> String {
        let raw = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return "Operation failed" }
        return String(raw.prefix(96))
    }
}
