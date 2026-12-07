import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import os
import SwiftUI

public enum DiscoveredProxyChannelKind: Sendable, Equatable, Hashable {
    case externalProxy(
        host: String,
        port: Int,
        portMode: ProxyPortMode,
        preset: ProxyPreset,
        httpPort: Int,
        httpsPort: Int,
        latencyMs: Int
    )
    case transparentTUN(interface: String)
    case transparentGateway(interface: String)
}

public struct DiscoveredProxyChannel: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let title: String
    public let detail: String
    public let protocolSummary: String
    public let kind: DiscoveredProxyChannelKind

    public init(
        id: String,
        title: String,
        detail: String,
        protocolSummary: String,
        kind: DiscoveredProxyChannelKind
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.protocolSummary = protocolSummary
        self.kind = kind
    }
}

public enum ProxyProbeReason: String, Sendable, Equatable {
    case launch
    case configCommitted
    case manual
    case gate
}

public enum ProbeBaselineState: Equatable, Sendable {
    case unprobed
    case stale
    case completed(ProxyHealthReport, checkedAt: Date)

    public var report: ProxyHealthReport? {
        if case .completed(let report, _) = self {
            return report
        }
        return nil
    }

    public var checkedAt: Date? {
        if case .completed(_, let checkedAt) = self {
            return checkedAt
        }
        return nil
    }
}

public enum ProbeMachineState: Equatable, Sendable {
    case unprobed
    case stale(previous: ProxyHealthReport?)
    case probing(
        reason: ProxyProbeReason,
        endpoint: String,
        baseline: ProbeBaselineState = .unprobed
    )
    case completed(ProxyHealthReport, checkedAt: Date)

    /// Explicit baseline state preserved during the 150ms anti-flicker window before showing `.probing`.
    public var probingBaseline: ProbeBaselineState {
        switch self {
        case .unprobed:
            return .unprobed
        case .stale:
            return .stale
        case .completed(let report, let checkedAt):
            return .completed(report, checkedAt: checkedAt)
        case .probing(_, _, let baseline):
            return baseline
        }
    }

    /// Returns the verified health report ONLY when the current endpoint has completed probing.
    /// Never leaks stale latency/reachability from a previously edited host or port.
    public var report: ProxyHealthReport? {
        if case .completed(let report, _) = self {
            return report
        }
        return nil
    }

    /// Returns the stable health report for UI display without flickering during in-flight retests.
    /// Clears on `.stale` and `.unprobed` so edited endpoints never display outdated health.
    public var displayReport: ProxyHealthReport? {
        switch self {
        case .completed(let report, _):
            return report
        case .probing(_, _, let baseline):
            return baseline.report
        case .stale, .unprobed:
            return nil
        }
    }

    /// Returns the stable check timestamp for UI display without flickering during in-flight retests.
    public var displayCheckedAt: Date? {
        switch self {
        case .completed(_, let checkedAt):
            return checkedAt
        case .probing(_, _, let baseline):
            return baseline.checkedAt
        case .stale, .unprobed:
            return nil
        }
    }

    /// Indicates whether the current in-flight probe has a valid previous result for the same endpoint
    /// and is eligible for the 150ms silent retest window.
    public var isSilentRetestWindowCandidate: Bool {
        if case .probing(_, _, .completed) = self {
            return true
        }
        return false
    }

    /// Returns the most recent report associated with this state (completed, prior stale snapshot, or in-flight probing).
    public var previousReport: ProxyHealthReport? {
        switch self {
        case .unprobed:
            return nil
        case .stale(let previous):
            return previous
        case .probing(_, _, let baseline):
            return baseline.report
        case .completed(let report, _):
            return report
        }
    }

    public var checkedAt: Date? {
        if case .completed(_, let checkedAt) = self {
            return checkedAt
        }
        return nil
    }

    public var isProbing: Bool {
        if case .probing = self {
            return true
        }
        return false
    }

    public var probingReason: ProxyProbeReason? {
        if case .probing(let reason, _, _) = self {
            return reason
        }
        return nil
    }

    public var probingEndpoint: String? {
        if case .probing(_, let endpoint, _) = self {
            return endpoint
        }
        return nil
    }

    public var isStale: Bool {
        if case .stale = self {
            return true
        }
        return false
    }
}

public enum ProxyJob: Equatable, Sendable {
    case scanningExternal
    case readingSystemProxy
}

public enum ConfirmationBadge: Equatable, Sendable {
    case statusProbe
    case systemProxy(port: Int)
    case autoScan(port: Int)

    public var portBadgeText: String? {
        switch self {
        case .systemProxy(let port), .autoScan(let port):
            return ":\(port)"
        case .statusProbe:
            return nil
        }
    }
}

public enum ProxyFeedbackBanner: Equatable, Sendable {
    case confirmed(ConfirmationBadge)
    case externalError(String)
}

public enum ProxyWorkflowState: Equatable, Sendable {
    case idle(banner: ProxyFeedbackBanner?)
    case executing(job: ProxyJob)

    public var isIdle: Bool {
        if case .idle = self {
            return true
        }
        return false
    }

    public var activeJob: ProxyJob? {
        if case .executing(let job) = self {
            return job
        }
        return nil
    }

    public var banner: ProxyFeedbackBanner? {
        if case .idle(let banner) = self {
            return banner
        }
        return nil
    }
}

public enum CandidatePickerState: Equatable, Sendable {
    case closed
    case presenting([DetectedProxyCandidate])

    public var candidates: [DetectedProxyCandidate] {
        switch self {
        case .closed:
            return []
        case .presenting(let list):
            return list
        }
    }

    public var isPresented: Bool {
        get {
            if case .presenting = self {
                return true
            }
            return false
        }
        set {
            if !newValue {
                self = .closed
            }
        }
    }
}

@MainActor
@Observable
public final class ProxyHubViewModel {
    nonisolated static let logger = Logger(subsystem: "dev.himalaya.app", category: "ProxyHubViewModel")

    public var config: ProxyConfig {
        didSet {
            guard config != oldValue else { return }
            hasExplicitConfig = true
            persistConfig()
            if Self.hasProxyEndpointChanged(from: oldValue, to: config) {
                onConfigChanged?()
            }
        }
    }

    public private(set) var hasExplicitConfig: Bool
    public private(set) var profiles: [ProxyProfile]
    public private(set) var activeProfileID: UUID?

    // Three orthogonal explicit state machines (zero loose boolean flags)
    public private(set) var probeState: ProbeMachineState
    public private(set) var workflowState: ProxyWorkflowState = .idle(banner: nil)
    public var candidatePickerState: CandidatePickerState = .closed
    public var discoveredChannels: [DiscoveredProxyChannel] = []
    public var isScanningChannels: Bool = false

    // Text field buffers for external proxy editing
    public var hostText: String
    public var mixedPortText: String
    public var socksPortText: String
    public var httpPortText: String
    public var httpsPortText: String
    public var noProxyText: String
    public var smartEndpointText: String = ""

    public let paths: AppSupportPaths
    @ObservationIgnored public var onProbeCompleted: (@MainActor (ProxyHealthReport) -> Void)?
    @ObservationIgnored public var onConfigChanged: (@MainActor () -> Void)?

    enum ManagedTaskSlot: Hashable, Sendable {
        case confirmation
        case scheduledProbe
        case activeProbe
        case externalDiscovery
        case channelScan
        case portCommitDebounce
        case noProxyCommitDebounce
    }

    enum PendingPortCommitKind: Equatable, Sendable {
        case mixed
        case socks5Only
        case split
    }

    let enableIO: Bool
    private let autoStartTasks: Bool
    private let l10nProvider: (@MainActor () -> L10n)?
    let systemProxyReader: @Sendable () -> SystemProxySnapshot?
    private let persistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.proxy.fifo")
    @ObservationIgnored private let managedTaskCancelLock = OSAllocatedUnfairLock<[ManagedTaskSlot: @Sendable () -> Void]>(initialState: [:])
    @ObservationIgnored private var confirmationTask: Task<Void, Never>?
    @ObservationIgnored private var confirmationGeneration: UInt64 = 0
    @ObservationIgnored private var scheduledProbeTask: Task<Void, Never>?
    @ObservationIgnored private var scheduledProbeGeneration: UInt64 = 0
    @ObservationIgnored private var activeProbeTask: Task<ProxyHealthReport?, Never>?
    @ObservationIgnored var externalDiscoveryTask: Task<Void, Never>?
    @ObservationIgnored var externalDiscoveryGeneration: UInt64 = 0
    @ObservationIgnored var channelScanTask: Task<Void, Never>?
    @ObservationIgnored var channelScanGeneration: UInt64 = 0
    @ObservationIgnored var portCommitDebounceTask: Task<Void, Never>?
    @ObservationIgnored var portCommitDebounceGeneration: UInt64 = 0
    @ObservationIgnored var pendingPortCommitKind: PendingPortCommitKind?
    @ObservationIgnored var noProxyCommitDebounceTask: Task<Void, Never>?
    @ObservationIgnored var noProxyCommitDebounceGeneration: UInt64 = 0
    @ObservationIgnored var probeGeneration: UInt64 = 0
    @ObservationIgnored private var lastCompletedProbeGeneration: UInt64 = 0

    public init(
        paths: AppSupportPaths = AppSupportPaths(),
        enableIO: Bool = true,
        overrideConfig: ProxyConfig? = nil,
        overrideHealth: ProxyHealthReport? = nil,
        overrideHasExplicitConfig: Bool? = nil,
        overrideProfiles: ProxyProfileStoreState? = nil,
        autoStartTasks: Bool = true,
        l10nProvider: (@MainActor () -> L10n)? = nil,
        systemProxyReader: (@Sendable () -> SystemProxySnapshot?)? = nil
    ) {
        self.paths = paths
        self.enableIO = enableIO
        self.autoStartTasks = autoStartTasks
        self.l10nProvider = l10nProvider
        self.systemProxyReader = systemProxyReader ?? { SystemProxyReader.readCurrent() }

        var initialBanner: ProxyFeedbackBanner? = nil

        let loadedConfig: ProxyConfig
        let resolvedHasExplicitConfig: Bool
        if let overrideConfig {
            loadedConfig = overrideConfig
            resolvedHasExplicitConfig = overrideHasExplicitConfig ?? true
        } else if enableIO && FileManager.default.fileExists(atPath: paths.configURL.path) {
            do {
                loadedConfig = try AtomicFileStore.readJSON(ProxyConfig.self, from: paths.configURL)
            } catch {
                Self.logger.error("Failed reading config.json: \(error.localizedDescription, privacy: .public)")
                AppLogCenter.shared.error(
                    category: .storage,
                    source: "ProxyHubViewModel",
                    "Failed reading config.json: \(error.localizedDescription)"
                )
                loadedConfig = ProxyConfig()
                initialBanner = .externalError(error.localizedDescription)
            }
            resolvedHasExplicitConfig = overrideHasExplicitConfig ?? true
        } else {
            loadedConfig = ProxyConfig()
            resolvedHasExplicitConfig = overrideHasExplicitConfig ?? !enableIO
        }

        let loadedProfilesState: ProxyProfileStoreState
        if let overrideProfiles {
            loadedProfilesState = ProxyProfileStoreState(
                profiles: overrideProfiles.profiles,
                activeProfileID: overrideProfiles.activeProfileID
            )
        } else if enableIO && FileManager.default.fileExists(atPath: paths.proxyProfilesURL.path) {
            do {
                loadedProfilesState = try AtomicFileStore.readJSON(
                    ProxyProfileStoreState.self,
                    from: paths.proxyProfilesURL
                )
            } catch {
                Self.logger.error("Failed reading proxy-profiles.json: \(error.localizedDescription, privacy: .public)")
                AppLogCenter.shared.error(
                    category: .storage,
                    source: "ProxyHubViewModel",
                    "Failed reading proxy-profiles.json: \(error.localizedDescription)"
                )
                loadedProfilesState = ProxyProfileStoreState()
            }
        } else {
            loadedProfilesState = ProxyProfileStoreState()
        }

        self.config = loadedConfig
        self.hasExplicitConfig = resolvedHasExplicitConfig
        self.profiles = loadedProfilesState.profiles
        self.activeProfileID = loadedProfilesState.activeProfileID
        self.hostText = loadedConfig.host
        self.mixedPortText = String(loadedConfig.mixedPort)
        self.socksPortText = String(loadedConfig.socksPort)
        self.httpPortText = String(loadedConfig.httpPort)
        self.httpsPortText = String(loadedConfig.httpsPort)
        self.noProxyText = loadedConfig.noProxy
        self.smartEndpointText = Self.formatSmartEndpoint(for: loadedConfig)

        if let overrideHealth {
            self.probeGeneration = 1
            self.probeState = .completed(overrideHealth, checkedAt: overrideHealth.checkedAt)
        } else {
            self.probeState = .unprobed
        }

        self.workflowState = .idle(banner: initialBanner)
    }

    deinit {
        let cancellers = managedTaskCancelLock.withLock { table -> [@Sendable () -> Void] in
            let active = Array(table.values)
            table.removeAll()
            return active
        }
        for cancel in cancellers {
            cancel()
        }
    }

    func registerManagedTask<T>(_ task: Task<T, Never>?, for slot: ManagedTaskSlot) {
        managedTaskCancelLock.withLock { table in
            if let task {
                table[slot] = { task.cancel() }
            } else {
                table.removeValue(forKey: slot)
            }
        }
    }

    nonisolated static func runDetachedCancellable<T: Sendable>(
        priority: TaskPriority = .userInitiated,
        _ operation: @escaping @Sendable () -> T
    ) async -> T {
        let detached = Task.detached(priority: priority, operation: operation)
        return await withTaskCancellationHandler {
            await detached.value
        } onCancel: {
            detached.cancel()
        }
    }

    public func confirmCurrentConfig() {
        let wasExplicit = hasExplicitConfig
        hasExplicitConfig = true
        if !wasExplicit {
            persistConfig()
        }
    }

    public func bootstrap() async {
        guard enableIO, autoStartTasks else { return }
        guard hasExplicitConfig else {
            logApp(.debug, category: .proxy, "Bootstrapping proxy hub without saved config.json (awaiting user selection)")
            return
        }
        guard config.routingMode == .externalProxy else {
            logApp(.debug, category: .proxy, "Bootstrapping proxy hub in direct/transparent mode (skipping local port probe)")
            return
        }
        logApp(
            .debug,
            category: .proxy,
            "Bootstrapping external proxy hub (endpoint=\(config.normalizedHost):\(config.effectiveSocksPort))"
        )
        if isExternalEndpointValid {
            let activeL10n = l10nProvider?() ?? L10n(.system)
            _ = await probeAndAwait(reason: .launch, l10n: activeL10n)
        }
    }

    public func flushPersistence() async {
        guard enableIO else { return }
        await persistenceQueue.flush()
    }

    func logApp(_ level: AppLogLevel, category: AppLogCategory = .proxy, _ message: String) {
        guard enableIO else { return }
        AppLogCenter.shared.log(level, category: category, source: "ProxyHubViewModel", message)
    }

    private static func hasProxyEndpointChanged(from old: ProxyConfig, to new: ProxyConfig) -> Bool {
        old.routingMode != new.routingMode
            || old.preset != new.preset
            || old.portMode != new.portMode
            || old.host != new.host
            || old.mixedPort != new.mixedPort
            || old.socksPort != new.socksPort
            || old.httpPort != new.httpPort
            || old.httpsPort != new.httpsPort
            || old.noProxy != new.noProxy
    }

    // MARK: - Writable Properties (KeyPath Bindings)

    public var routingMode: ProxyRoutingMode {
        get { config.routingMode }
        set {
            guard config.routingMode != newValue else { return }
            setRoutingMode(newValue)
        }
    }

    public var portMode: ProxyPortMode {
        get { config.portMode }
        set {
            guard config.portMode != newValue else { return }
            setPortMode(newValue)
        }
    }

    public var blockUDP: Bool {
        get { config.blockUDP }
        set {
            guard config.blockUDP != newValue else { return }
            var updated = config
            updated.blockUDP = newValue
            config = updated
            logApp(.info, category: .proxy, "Updated blockUDP to \(newValue)")
        }
    }

    // MARK: - Explicit Port & Endpoint Validation

    public static func isValidPortText(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let port = Int(trimmed),
              (1...65535).contains(port)
        else {
            return false
        }
        return true
    }

    public static func isValidHostText(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let unwrapped: String
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count > 2 {
            unwrapped = String(trimmed.dropFirst().dropLast())
        } else {
            unwrapped = trimmed
        }
        guard !unwrapped.isEmpty else { return false }
        return !unwrapped.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "@" || $0 == "\n" || $0 == "\r" })
    }

    public static func endpointDisplayString(for config: ProxyConfig) -> String {
        if config.routingMode == .direct {
            return "Direct / Transparent"
        }
        let host = config.formattedHostForURL.isEmpty ? config.host : config.formattedHostForURL
        return "\(host):\(config.effectiveSocksPort)"
    }

    public func endpointDisplayString(for config: ProxyConfig? = nil) -> String {
        Self.endpointDisplayString(for: config ?? self.config)
    }

    public static func formatProbeTimestamp(_ date: Date) -> String {
        let comps = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d:%02d:%02d", comps.hour ?? 0, comps.minute ?? 0, comps.second ?? 0)
    }

    public var isHostValid: Bool {
        Self.isValidHostText(hostText)
    }

    public var isMixedPortValid: Bool {
        Self.isValidPortText(mixedPortText)
    }

    public var isSocksPortValid: Bool {
        Self.isValidPortText(socksPortText)
    }

    public var isHttpPortValid: Bool {
        Self.isValidPortText(httpPortText)
    }

    public var isHttpsPortValid: Bool {
        Self.isValidPortText(httpsPortText)
    }

    public var isExternalEndpointValid: Bool {
        if config.routingMode == .direct {
            return false
        }
        guard isHostValid else { return false }
        switch config.portMode {
        case .mixed:
            return isMixedPortValid
        case .split:
            return isSocksPortValid && isHttpPortValid && isHttpsPortValid
        case .socks5Only:
            return isSocksPortValid
        }
    }

    // MARK: - Derived State Projections

    public var lastHealthReport: ProxyHealthReport? {
        probeState.report
    }

    public var isHealthy: Bool {
        probeState.report?.isHealthy == true
    }

    public var isProbing: Bool {
        probeState.isProbing
    }

    public var activeProbeTaskID: UInt64 {
        isProbing ? probeGeneration : 0
    }

    public var probingEndpoint: String? {
        probeState.probingEndpoint
    }

    public var lastProbeCheckedAt: Date? {
        probeState.checkedAt
    }

    public var isStatusProbeConfirmed: Bool {
        workflowState.banner == .confirmed(.statusProbe)
    }

    public var isSystemProxyConfirmed: Bool {
        if case .confirmed(.systemProxy) = workflowState.banner {
            return true
        }
        return false
    }

    public var confirmedSystemProxyBadgeText: String? {
        if case .confirmed(.systemProxy(let port)) = workflowState.banner {
            return ":\(port)"
        }
        return nil
    }

    public var isAutoScanConfirmed: Bool {
        if case .confirmed(.autoScan) = workflowState.banner {
            return true
        }
        return false
    }

    public var confirmedAutoScanBadgeText: String? {
        if case .confirmed(.autoScan(let port)) = workflowState.banner {
            return ":\(port)"
        }
        return nil
    }

    public var externalErrorMessage: String? {
        if case .externalError(let message) = workflowState.banner {
            return message
        }
        return nil
    }

    public var activeErrorMessage: String? {
        externalErrorMessage
    }

    public var activeJob: ProxyJob? {
        workflowState.activeJob
    }

    private static func statusTone(for report: ProxyHealthReport) -> StatusDotTone {
        if report.isHealthy { return .green }
        if report.httpOnlyDetected { return .amber }
        return .red
    }

    private static func statusPillSummary(port: Int, report: ProxyHealthReport, l10n: L10n) -> String {
        if report.isHealthy {
            if let ms = report.latencyMs {
                return "\(port) · \(ms) ms"
            }
            return "\(port) · \(l10n.probeConnected(latencyMs: nil))"
        }
        if report.httpOnlyDetected {
            return "\(port) · \(l10n.statusHTTPOnly)"
        }
        return "\(port) · \(l10n.statusOffline)"
    }

    public var sidebarBadgeTone: StatusDotTone? {
        if config.routingMode == .direct {
            return .green
        }
        guard let report = probeState.displayReport else { return nil }
        return Self.statusTone(for: report)
    }

    public func sidebarBadgeColor(isDark: Bool) -> Color? {
        switch sidebarBadgeTone {
        case .green: return HimalayaColor.statusGreen(isDark)
        case .amber: return HimalayaColor.statusAmber(isDark)
        case .red: return HimalayaColor.statusRed(isDark)
        case .neutral, .none: return nil
        }
    }

    public var statusPillTone: StatusDotTone {
        if config.routingMode == .direct {
            return .green
        }
        switch probeState {
        case .completed(let report, _):
            return Self.statusTone(for: report)
        case .probing(_, _, let baseline):
            if let previous = baseline.report {
                return Self.statusTone(for: previous)
            }
            return .amber
        case .stale:
            return .amber
        case .unprobed:
            return .neutral
        }
    }

    public func statusPillText(l10n: L10n) -> String {
        if config.routingMode == .direct {
            return l10n.routingModeDirectShort
        }
        let port = config.effectiveSocksPort
        switch probeState {
        case .completed(let report, _):
            return Self.statusPillSummary(port: port, report: report, l10n: l10n)
        case .probing(_, _, let baseline):
            if let previous = baseline.report {
                return Self.statusPillSummary(port: port, report: previous, l10n: l10n)
            }
            return "\(port) · \(l10n.statusProbing)"
        case .stale, .unprobed:
            return "\(port) · \(l10n.statusPendingProbe)"
        }
    }

    /// Shared latency capsule presentation consumed identically by Proxy Status card & Menu Bar.
    public func latencyCapsulePresentation(l10n: L10n) -> (tone: StatusDotTone, text: String) {
        if config.routingMode == .direct {
            return (.green, l10n.routingModeDirectBadge)
        }
        guard let report = probeState.displayReport else {
            return (.neutral, "— ms")
        }
        if report.isHealthy {
            if let ms = report.latencyMs {
                return (.green, HimalayaLatencyCapsule.formatLatencyMs(ms))
            }
            return (.green, "<1 ms")
        }
        if report.httpOnlyDetected {
            return (.amber, "HTTP")
        }
        return (.red, l10n.proxyUnreachableShort)
    }

    // MARK: - Actions & Transitions (4 Event-Driven Single-Flight Probe Triggers, Zero Polling)

    public static let configCommitDebounceMs: Int = 600
    public static let fieldEditDebounceMs: Int = 350

    private func nextProbeGeneration() -> UInt64 {
        probeGeneration &+= 1
        if probeGeneration == 0 {
            probeGeneration = 1
        }
        return probeGeneration
    }

    /// Unified single-flight probe entry point for all 4 event triggers
    /// (`.launch`, `.configCommitted`, `.manual`, `.gate`).
    /// Cancels any pending debounce or in-flight probe and discards stale callbacks by `probeGeneration`.
    public func probe(reason: ProxyProbeReason, l10n: L10n) {
        _ = startSingleFlightProbe(reason: reason, l10n: l10n)
    }

    @discardableResult
    public func probeAndAwait(
        reason: ProxyProbeReason,
        timeoutMs: Int = 1200,
        l10n: L10n
    ) async -> ProxyHealthReport? {
        guard let task = startSingleFlightProbe(reason: reason, timeoutMs: timeoutMs, l10n: l10n) else {
            return nil
        }
        return await task.value
    }

    /// Dedicated Pre-Launch Gate probe bridge: always performs a fresh local proxy probe through
    /// the unified single-flight pipeline so Proxy Status & Menu Bar remain in lockstep with gate checks.
    /// Never false-positives as `.unreachable` when the outer gate task is NOT cancelled (`!Task.isCancelled`)
    /// and the single-flight task was superseded (e.g. manual Test) or locally cancelled from Proxy UI.
    public func probeForGate(
        config targetConfig: ProxyConfig,
        timeoutMs: Int = 1500,
        l10n: L10n? = nil
    ) async -> ProxyHealthReport {
        guard enableIO, targetConfig == config else {
            return await ProxyHealthProbe.probe(config: targetConfig, timeoutMs: timeoutMs)
        }
        let activeL10n = l10n ?? l10nProvider?() ?? L10n(.system)
        guard let task = startSingleFlightProbe(reason: .gate, timeoutMs: timeoutMs, l10n: activeL10n) else {
            return await ProxyHealthProbe.probe(config: targetConfig, timeoutMs: timeoutMs)
        }
        let generation = probeGeneration
        let singleFlightReport: ProxyHealthReport? = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.probeGeneration == generation, self.probeState.isProbing else { return }
                self.cancelProbe()
            }
        }
        if let singleFlightReport {
            return singleFlightReport
        }
        if Task.isCancelled {
            return Self.cancelledHealthReport()
        }
        // Outer gate task is still active (`!Task.isCancelled`), so single-flight was either
        // superseded on the same endpoint or locally cancelled via Proxy UI.
        if config == targetConfig, probeGeneration != generation {
            if let replacementTask = activeProbeTask,
               let reusedReport = await replacementTask.value {
                return reusedReport
            }
            if Task.isCancelled {
                return Self.cancelledHealthReport()
            }
            if lastCompletedProbeGeneration > generation,
               case .completed(let freshReport, _) = probeState {
                return freshReport
            }
        }
        if Task.isCancelled {
            return Self.cancelledHealthReport()
        }
        return await ProxyHealthProbe.probe(config: targetConfig, timeoutMs: timeoutMs)
    }

    private static func cancelledHealthReport() -> ProxyHealthReport {
        ProxyHealthReport(
            isHealthy: false,
            latencyMs: nil,
            socksReachable: false,
            httpReachable: false,
            httpsReachable: false,
            errorSummary: "Cancelled"
        )
    }

    public func probeToggle(l10n: L10n? = nil) {
        if probeState.isProbing {
            cancelProbe()
            if enableIO {
                let activeL10n = l10n ?? l10nProvider?() ?? L10n(.system)
                HimalayaToastCenter.shared.show(
                    activeL10n.proxyProbeCancelledToast,
                    tone: .info,
                    deduplicationKey: "proxy.probe.cancelled"
                )
            }
        } else {
            testProxy(l10n: l10n)
        }
    }

    public func testProxy(l10n: L10n? = nil) {
        let activeL10n = l10n ?? l10nProvider?() ?? L10n(.system)
        probe(reason: .manual, l10n: activeL10n)
    }

    public func cancelProbe() {
        guard probeState.isProbing else { return }
        scheduledProbeGeneration &+= 1
        scheduledProbeTask?.cancel()
        scheduledProbeTask = nil
        registerManagedTask(nil as Task<Void, Never>?, for: .scheduledProbe)
        activeProbeTask?.cancel()
        activeProbeTask = nil
        registerManagedTask(nil as Task<ProxyHealthReport?, Never>?, for: .activeProbe)
        _ = nextProbeGeneration()
        switch probeState.probingBaseline {
        case .completed(let previous, let checkedAt):
            probeState = .completed(previous, checkedAt: checkedAt)
        case .stale:
            probeState = .stale(previous: nil)
        case .unprobed:
            probeState = .unprobed
        }
        logApp(.info, category: .proxy, "Cancelled in-flight proxy probe (\(Self.endpointDisplayString(for: config)))")
    }

    func cancelScheduledProbe() {
        scheduledProbeGeneration &+= 1
        scheduledProbeTask?.cancel()
        scheduledProbeTask = nil
        registerManagedTask(nil as Task<Void, Never>?, for: .scheduledProbe)
    }

    /// Restores the 600ms debounced `.configCommitted` probe when an invalid draft cancelled the pending
    /// timer and the user subsequently restored the field back to the already-committed valid value.
    func resumeCommittedProbeIfStale() {
        guard isExternalEndpointValid,
              (probeState.isStale || probeState == .unprobed),
              scheduledProbeTask == nil,
              !probeState.isProbing else {
            return
        }
        handleExternalConfigCommitted()
    }

    func markProbeStale() {
        scheduledProbeGeneration &+= 1
        scheduledProbeTask?.cancel()
        scheduledProbeTask = nil
        registerManagedTask(nil as Task<Void, Never>?, for: .scheduledProbe)
        activeProbeTask?.cancel()
        activeProbeTask = nil
        registerManagedTask(nil as Task<ProxyHealthReport?, Never>?, for: .activeProbe)
        _ = nextProbeGeneration()
        let previous = probeState.report ?? probeState.previousReport
        probeState = .stale(previous: previous)
    }

    func handleExternalConfigCommitted(delayMs: Int = ProxyHubViewModel.configCommitDebounceMs) {
        markProbeStale()
        guard enableIO, autoStartTasks, isExternalEndpointValid else { return }
        scheduledProbeTask?.cancel()
        scheduledProbeGeneration &+= 1
        let expectedGen = scheduledProbeGeneration
        let activeL10n = l10nProvider?() ?? L10n(.system)
        let task = Task { [weak self] in
            defer {
                if let self, self.scheduledProbeGeneration == expectedGen {
                    self.scheduledProbeTask = nil
                    self.registerManagedTask(nil as Task<Void, Never>?, for: .scheduledProbe)
                }
            }
            if delayMs > 0 {
                do {
                    try await Task.sleep(for: .milliseconds(delayMs))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self, self.scheduledProbeGeneration == expectedGen, self.isExternalEndpointValid else { return }
            self.probe(reason: .configCommitted, l10n: activeL10n)
        }
        scheduledProbeTask = task
        registerManagedTask(task, for: .scheduledProbe)
    }

    private func externalEndpointValidationError(l10n: L10n) -> String? {
        if config.routingMode == .direct {
            return nil
        }
        guard isHostValid else {
            return l10n.probeInvalidHost
        }
        switch config.portMode {
        case .mixed:
            guard isMixedPortValid else { return l10n.probeInvalidPort }
        case .split:
            guard isSocksPortValid && isHttpPortValid && isHttpsPortValid else {
                return l10n.probeInvalidPort
            }
        case .socks5Only:
            guard isSocksPortValid else { return l10n.probeInvalidPort }
        }
        do {
            try config.validate()
        } catch {
            switch error {
            case .emptyHost, .invalidHostCharacters:
                return l10n.probeInvalidHost
            case .invalidSocksPort, .invalidHttpPort, .invalidHttpsPort:
                return l10n.probeInvalidPort
            }
        }
        return nil
    }

    @discardableResult
    private func startSingleFlightProbe(
        reason: ProxyProbeReason,
        timeoutMs: Int = 1200,
        l10n: L10n
    ) -> Task<ProxyHealthReport?, Never>? {
        if let validationError = externalEndpointValidationError(l10n: l10n) {
            cancelScheduledProbe()
            if reason == .manual {
                logApp(.warning, category: .proxy, "Rejected manual proxy probe due to invalid endpoint: \(validationError)")
            }
            return nil
        }
        guard enableIO else {
            if reason == .manual {
                flashConfirmation(.statusProbe)
            }
            return nil
        }
        if reason == .manual {
            clearFeedbackBannerIfIdle()
        }
        scheduledProbeGeneration &+= 1
        scheduledProbeTask?.cancel()
        scheduledProbeTask = nil
        registerManagedTask(nil as Task<Void, Never>?, for: .scheduledProbe)
        activeProbeTask?.cancel()
        registerManagedTask(nil as Task<ProxyHealthReport?, Never>?, for: .activeProbe)

        let generation = nextProbeGeneration()
        let snapshot = config
        let endpoint = Self.endpointDisplayString(for: snapshot)
        let baseline = probeState.probingBaseline
        probeState = .probing(
            reason: reason,
            endpoint: endpoint,
            baseline: baseline
        )
        logApp(
            reason == .manual ? .info : .debug,
            category: .proxy,
            "Proxy probe started (reason=\(reason.rawValue), endpoint=\(endpoint))"
        )

        let task = Task<ProxyHealthReport?, Never> { [weak self] in
            defer {
                if let self, self.probeGeneration == generation {
                    self.activeProbeTask = nil
                    self.registerManagedTask(nil as Task<ProxyHealthReport?, Never>?, for: .activeProbe)
                }
            }
            let report = await ProxyHealthProbe.probe(config: snapshot, timeoutMs: timeoutMs)
            guard !Task.isCancelled, let self, self.probeGeneration == generation else {
                return nil
            }
            self.activeProbeTask = nil
            self.registerManagedTask(nil as Task<ProxyHealthReport?, Never>?, for: .activeProbe)
            self.lastCompletedProbeGeneration = generation
            self.probeState = .completed(report, checkedAt: report.checkedAt)
            if self.enableIO {
                self.onProbeCompleted?(report)
            }
            self.handleCompletedProbeOutcome(
                report: report,
                snapshot: snapshot,
                endpoint: endpoint,
                reason: reason,
                l10n: l10n
            )
            return report
        }
        activeProbeTask = task
        registerManagedTask(task, for: .activeProbe)
        return task
    }

    private func handleCompletedProbeOutcome(
        report: ProxyHealthReport,
        snapshot: ProxyConfig,
        endpoint: String,
        reason: ProxyProbeReason,
        l10n: L10n
    ) {
        if report.isHealthy {
            logApp(
                reason == .manual ? .info : .debug,
                category: .proxy,
                "Proxy probe healthy (reason=\(reason.rawValue), endpoint=\(endpoint), latency=\(report.latencyMs ?? 0)ms, socks5=\(report.socksReachable), http=\(report.httpReachable))"
            )
            if reason == .manual {
                flashConfirmation(.statusProbe)
            } else if case .idle(banner: .externalError) = workflowState {
                clearFeedbackBannerIfIdle()
            }
            return
        }

        if report.httpOnlyDetected {
            logApp(.warning, category: .proxy, "Proxy probe detected HTTP-only port (reason=\(reason.rawValue), endpoint=\(endpoint))")
            if reason == .manual {
                setFeedbackBannerIfIdle(.externalError(l10n.httpOnlyWarning))
            }
        } else if report.authRequired {
            logApp(.warning, category: .proxy, "Proxy probe detected SOCKS5 auth required (reason=\(reason.rawValue), endpoint=\(endpoint))")
            if reason == .manual {
                setFeedbackBannerIfIdle(.externalError(l10n.probeAuthRequired))
            }
        } else if report.socksReachable && (!report.httpReachable || !report.httpsReachable) {
            let msg = l10n.probeSplitHttpUnreachable(
                host: snapshot.normalizedHost,
                httpPort: snapshot.effectiveHttpPort,
                httpsPort: snapshot.effectiveHttpsPort
            )
            logApp(
                .warning,
                category: .proxy,
                "Proxy probe split HTTP/HTTPS unreachable (reason=\(reason.rawValue), host=\(snapshot.normalizedHost), http=\(report.httpReachable), https=\(report.httpsReachable))"
            )
            if reason == .manual {
                setFeedbackBannerIfIdle(.externalError(msg))
            }
        } else {
            let msg = l10n.probeUnreachable(
                host: snapshot.normalizedHost,
                port: snapshot.effectiveSocksPort
            )
            logApp(
                .warning,
                category: .proxy,
                "Proxy probe offline (reason=\(reason.rawValue), endpoint=\(endpoint), socks5=\(report.socksReachable), http=\(report.httpReachable))"
            )
            if reason == .manual {
                setFeedbackBannerIfIdle(.externalError(msg))
            }
        }
    }

    func activeL10n() -> L10n {
        l10nProvider?() ?? L10n(.system)
    }

    // MARK: - Workflow State Machine Helpers

    private func cancelConfirmationAutoClear() {
        confirmationGeneration &+= 1
        confirmationTask?.cancel()
        confirmationTask = nil
        registerManagedTask(nil as Task<Void, Never>?, for: .confirmation)
    }

    @discardableResult
    func beginWorkflowJob(_ job: ProxyJob) -> Bool {
        guard workflowState.isIdle else { return false }
        cancelConfirmationAutoClear()
        workflowState = .executing(job: job)
        return true
    }

    func finishWorkflowJob(banner: ProxyFeedbackBanner? = nil) {
        workflowState = .idle(banner: banner)
        if case .confirmed(let badge) = banner {
            scheduleConfirmationAutoClear(for: badge)
        } else {
            cancelConfirmationAutoClear()
        }
    }

    func setFeedbackBannerIfIdle(_ banner: ProxyFeedbackBanner?) {
        guard workflowState.isIdle else { return }
        workflowState = .idle(banner: banner)
        if case .confirmed(let badge) = banner {
            scheduleConfirmationAutoClear(for: badge)
        } else {
            cancelConfirmationAutoClear()
        }
    }

    func clearFeedbackBannerIfIdle() {
        guard workflowState.isIdle else { return }
        cancelConfirmationAutoClear()
        if workflowState != .idle(banner: nil) {
            workflowState = .idle(banner: nil)
        }
    }

    public func flashConfirmation(_ badge: ConfirmationBadge) {
        guard workflowState.isIdle else { return }
        workflowState = .idle(banner: .confirmed(badge))
        scheduleConfirmationAutoClear(for: badge)
    }

    private func scheduleConfirmationAutoClear(for badge: ConfirmationBadge) {
        confirmationTask?.cancel()
        confirmationGeneration &+= 1
        let expectedGen = confirmationGeneration
        let task = Task { [weak self] in
            defer {
                if let self, self.confirmationGeneration == expectedGen {
                    self.confirmationTask = nil
                    self.registerManagedTask(nil as Task<Void, Never>?, for: .confirmation)
                }
            }
            do {
                try await Task.sleep(for: .milliseconds(1200))
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.confirmationGeneration == expectedGen else { return }
            if self.workflowState == .idle(banner: .confirmed(badge)) {
                self.workflowState = .idle(banner: nil)
            }
        }
        confirmationTask = task
        registerManagedTask(task, for: .confirmation)
    }

    static func formatSmartEndpoint(for config: ProxyConfig) -> String {
        let host = config.formattedHostForURL.isEmpty ? config.normalizedHost : config.formattedHostForURL
        return "\(host):\(config.effectiveSocksPort)"
    }

    public func syncTextFieldsFromConfig() {
        cancelPendingFieldCommits()
        hostText = config.host
        mixedPortText = String(config.mixedPort)
        socksPortText = String(config.socksPort)
        httpPortText = String(config.httpPort)
        httpsPortText = String(config.httpsPort)
        noProxyText = config.noProxy
        smartEndpointText = Self.formatSmartEndpoint(for: config)
    }

    /// Synchronizes a freshly observed local proxy health report from the concurrent Sentinel sweep
    /// back into `ProxyHubViewModel` so Antigravity Launch Gate, sidebar badges, and Update checks
    /// share one unified truth without running duplicate local handshakes.
    ///
    /// Enforces C5 linearizability: rejects reports whose `forConfig` endpoint no longer matches
    /// the current `config` (or when an external endpoint draft is invalid), preventing a stale port's
    /// report from overwriting a `.stale` state on a newly switched port.
    public func ingestSentinelHealthReport(
        _ report: ProxyHealthReport,
        forConfig expectedConfig: ProxyConfig? = nil
    ) {
        guard !probeState.isProbing else { return }
        if let expectedConfig, Self.hasProxyEndpointChanged(from: expectedConfig, to: config) {
            return
        }
        if config.routingMode == .externalProxy && !isExternalEndpointValid {
            return
        }
        probeState = .completed(report, checkedAt: report.checkedAt)
        if enableIO {
            onProbeCompleted?(report)
        }
    }

    // MARK: - Proxy Profiles & Shell Export

    private var profileStoreState: ProxyProfileStoreState {
        ProxyProfileStoreState(profiles: profiles, activeProfileID: activeProfileID)
    }

    public var activeProfile: ProxyProfile? {
        profileStoreState.activeProfile
    }

    public var matchedProfile: ProxyProfile? {
        profileStoreState.matchedProfile(for: config)
    }

    public var isActiveProfileModified: Bool {
        profileStoreState.isActiveProfileModified(for: config)
    }

    @discardableResult
    public func selectProfile(id: UUID) -> ProxyProfile? {
        var state = profileStoreState
        guard let profile = state.select(id: id) else { return nil }
        activeProfileID = state.activeProfileID
        persistProfiles()

        clearFeedbackBannerIfIdle()
        let updated = profile.endpoint.applying(to: config)
        let endpointChanged = Self.hasProxyEndpointChanged(from: config, to: updated)
        config = updated
        syncTextFieldsFromConfig()
        confirmCurrentConfig()
        if endpointChanged {
            markProbeStale()
        }
        logApp(
            .info,
            category: .proxy,
            "Switched proxy profile to \(profile.name) (\(Self.endpointDisplayString(for: config)))"
        )
        return profile
    }

    @discardableResult
    public func saveCurrentAsProfile(name: String) -> Result<ProxyProfile, ProxyProfileError> {
        var state = profileStoreState
        let result = state.saveNew(name: name, config: config)
        if case .success(let profile) = result {
            profiles = state.profiles
            activeProfileID = state.activeProfileID
            persistProfiles()
            logApp(
                .info,
                category: .proxy,
                "Saved proxy profile \(profile.name) (\(Self.endpointDisplayString(for: config)))"
            )
        }
        return result
    }

    @discardableResult
    public func updateActiveProfile() -> Result<ProxyProfile, ProxyProfileError> {
        guard let activeID = activeProfileID else {
            return .failure(.notFound)
        }
        var state = profileStoreState
        let result = state.update(id: activeID, config: config)
        if case .success(let profile) = result {
            profiles = state.profiles
            activeProfileID = state.activeProfileID
            persistProfiles()
            logApp(
                .info,
                category: .proxy,
                "Updated proxy profile \(profile.name) (\(Self.endpointDisplayString(for: config)))"
            )
        }
        return result
    }

    @discardableResult
    public func renameProfile(id: UUID, name: String) -> Result<ProxyProfile, ProxyProfileError> {
        var state = profileStoreState
        let result = state.rename(id: id, name: name)
        if case .success(let profile) = result {
            profiles = state.profiles
            persistProfiles()
            logApp(.info, category: .proxy, "Renamed proxy profile to \(profile.name)")
        }
        return result
    }

    @discardableResult
    public func deleteProfile(id: UUID) -> ProxyProfile? {
        var state = profileStoreState
        guard let removed = state.delete(id: id) else { return nil }
        profiles = state.profiles
        activeProfileID = state.activeProfileID
        persistProfiles()
        logApp(.info, category: .proxy, "Deleted proxy profile \(removed.name)")
        return removed
    }

    public func shellProxyExportCommand(shell: ProxyShellSyntax = .posix) -> String {
        ProxyShellSyntax.exportCommand(for: config, shell: shell)
    }

    // MARK: - Persistence (config.json & proxy-profiles.json)

    private func persistConfig() {
        guard enableIO else { return }
        let cfg = config
        let cfgURL = paths.configURL
        persistenceQueue.enqueue { [weak self] in
            do {
                try AtomicFileStore.writeJSON(cfg, to: cfgURL, permissions: 0o600)
            } catch {
                Self.logger.error("Failed persisting config.json: \(error.localizedDescription, privacy: .public)")
                AppLogCenter.shared.error(
                    category: .storage,
                    source: "ProxyHubViewModel",
                    "Failed persisting config.json: \(error.localizedDescription)"
                )
                let message = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.setFeedbackBannerIfIdle(.externalError(message))
                }
            }
        }
    }

    private func persistProfiles() {
        guard enableIO else { return }
        let state = profileStoreState
        let profilesURL = paths.proxyProfilesURL
        persistenceQueue.enqueue {
            do {
                try AtomicFileStore.writeJSON(state, to: profilesURL, permissions: 0o600)
            } catch {
                Self.logger.error("Failed persisting proxy-profiles.json: \(error.localizedDescription, privacy: .public)")
                AppLogCenter.shared.error(
                    category: .storage,
                    source: "ProxyHubViewModel",
                    "Failed persisting proxy-profiles.json: \(error.localizedDescription)"
                )
            }
        }
    }
}
