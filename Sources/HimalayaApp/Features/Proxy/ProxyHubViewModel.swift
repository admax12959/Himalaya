import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import os
import SwiftUI

public enum ProbeOrigin: String, Equatable, Sendable {
    case manual
    case auto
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
        origin: ProbeOrigin,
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

    public var isManualProbing: Bool {
        if case .probing(.manual, _, _) = self {
            return true
        }
        return false
    }

    public var isAutoProbing: Bool {
        if case .probing(.auto, _, _) = self {
            return true
        }
        return false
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
    case installingSingBox
    case importingLocalSingBox
    case importingNodes
    case compilingConfig
    case togglingSingBox
    case updatingAutoStart
    case scanningExternal
    case readingSystemProxy
}

public enum ConfirmationBadge: Equatable, Sendable {
    case statusProbe
    case systemProxy(port: Int)
    case autoScan(port: Int)
    case importNodes
    case compileConfig

    public var portBadgeText: String? {
        switch self {
        case .systemProxy(let port), .autoScan(let port):
            return ":\(port)"
        case .statusProbe, .importNodes, .compileConfig:
            return nil
        }
    }
}

public enum ProxyFeedbackBanner: Equatable, Sendable {
    case confirmed(ConfirmationBadge)
    case externalError(String)
    case singBoxError(String)
}

public enum ProxyWorkflowState: Equatable, Sendable {
    case idle(banner: ProxyFeedbackBanner?)
    case executing(job: ProxyJob, queuedRecompile: Bool)

    public var isIdle: Bool {
        if case .idle = self {
            return true
        }
        return false
    }

    public var activeJob: ProxyJob? {
        if case .executing(let job, _) = self {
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

public enum ActiveProxySheet: String, Identifiable, Sendable {
    case templateEditor
    case configPreview

    public var id: String { rawValue }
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
            persistConfigAndProxyEnv()
        }
    }

    public var singBoxProfile: SingBoxProfileConfig {
        didSet {
            guard singBoxProfile != oldValue else { return }
            persistSingBoxProfile()
        }
    }

    public var singBoxStatus: ManagedSingBoxStatus

    // Four orthogonal explicit state machines (zero loose boolean flags)
    public private(set) var probeState: ProbeMachineState
    public private(set) var workflowState: ProxyWorkflowState = .idle(banner: nil)
    public var activeSheet: ActiveProxySheet? = nil
    public var candidatePickerState: CandidatePickerState = .closed

    // Text field buffers for external proxy editing
    public var hostText: String
    public var mixedPortText: String
    public var socksPortText: String
    public var httpPortText: String
    public var httpsPortText: String

    // Text field buffer for sing-box node/subscription import
    public var nodeInputText: String

    public let paths: AppSupportPaths
    public let singBoxController: ManagedSingBoxController
    @ObservationIgnored public var onProbeCompleted: ((ProxyHealthReport) -> Void)?
    private let enableIO: Bool
    private let l10nProvider: (@MainActor () -> L10n)?
    private let persistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.proxy.fifo")
    private var confirmationTask: Task<Void, Never>?
    private var scheduledProbeTask: Task<Void, Never>?
    private var activeProbeTask: Task<Void, Never>?
    var externalDiscoveryTask: Task<Void, Never>?
    var probeGeneration: UInt64 = 0

    public init(
        paths: AppSupportPaths = AppSupportPaths(),
        enableIO: Bool = true,
        overrideConfig: ProxyConfig? = nil,
        overrideProfile: SingBoxProfileConfig? = nil,
        overrideSingBoxStatus: ManagedSingBoxStatus? = nil,
        overrideHealth: ProxyHealthReport? = nil,
        l10nProvider: (@MainActor () -> L10n)? = nil
    ) {
        self.paths = paths
        self.singBoxController = ManagedSingBoxController(paths: paths)
        self.enableIO = enableIO
        self.l10nProvider = l10nProvider

        var initialBanner: ProxyFeedbackBanner? = nil

        let loadedConfig: ProxyConfig
        if let overrideConfig {
            loadedConfig = overrideConfig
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
        } else {
            loadedConfig = ProxyConfig()
        }

        let loadedProfile: SingBoxProfileConfig
        if let overrideProfile {
            loadedProfile = overrideProfile
        } else if enableIO && FileManager.default.fileExists(atPath: paths.singBoxProfileURL.path) {
            do {
                loadedProfile = try AtomicFileStore.readJSON(SingBoxProfileConfig.self, from: paths.singBoxProfileURL)
            } catch {
                Self.logger.error("Failed reading singbox_profile.json: \(error.localizedDescription, privacy: .public)")
                AppLogCenter.shared.error(
                    category: .storage,
                    source: "ProxyHubViewModel",
                    "Failed reading singbox_profile.json: \(error.localizedDescription)"
                )
                loadedProfile = SingBoxProfileConfig()
                if initialBanner == nil {
                    initialBanner = .singBoxError(error.localizedDescription)
                }
            }
        } else {
            loadedProfile = SingBoxProfileConfig()
        }

        self.config = loadedConfig
        self.singBoxProfile = loadedProfile
        self.hostText = loadedConfig.host
        self.mixedPortText = String(loadedConfig.mixedPort)
        self.socksPortText = String(loadedConfig.socksPort)
        self.httpPortText = String(loadedConfig.httpPort)
        self.httpsPortText = String(loadedConfig.httpsPort)
        self.nodeInputText = loadedProfile.subscriptionURL ?? loadedProfile.rawNodeInput

        self.singBoxStatus = overrideSingBoxStatus ?? ManagedSingBoxStatus(
            isInstalled: false,
            version: nil,
            isRunning: false,
            runningPID: nil,
            hasValidConfig: false,
            isLaunchAgentEnabled: false,
            isManuallyPaused: false,
            localImportCandidatePath: nil
        )

        if let overrideHealth {
            self.probeGeneration = 1
            self.probeState = .completed(overrideHealth, checkedAt: overrideHealth.checkedAt)
        } else {
            self.probeState = .unprobed
        }

        self.workflowState = .idle(banner: initialBanner)
    }

    public func bootstrap() async {
        guard enableIO else { return }
        logApp(.debug, category: .proxy, "Bootstrapping proxy hub (mode=\(config.sourceMode.rawValue), endpoint=\(config.normalizedHost):\(config.effectiveSocksPort), probeMode=\(config.probeMode.rawValue))")
        ensureProxyEnvUpToDate()
        await refreshSingBoxStatus()
        if config.sourceMode == .managedSingBox || config.probeMode == .auto {
            await runAutoProbe()
        }
    }

    public func flushPersistence() async {
        guard enableIO else { return }
        await persistenceQueue.flush()
    }

    private func ensureProxyEnvUpToDate() {
        let envURL = paths.proxyEnvURL
        let expectedSock = paths.interposeTelemetrySocketURL.path
        let sockValid = expectedSock.utf8.count <= 103
        let expectedTokenHex: String? = sockValid
            ? InterposeTelemetryTokenStore.loadOrCreateFailOpen(at: paths.telemetryTokenURL).map(ProxyEnvCodec.formatTelemetryToken)
            : nil

        let needsRefresh: Bool
        if let data = try? AtomicFileStore.readData(at: envURL),
           let text = String(data: data, encoding: .utf8) {
            let decoded = ProxyEnvCodec.decode(text)
            if sockValid, let expectedTokenHex {
                needsRefresh = decoded["HIMALAYA_TELEMETRY_SOCK"] != expectedSock
                    || decoded["HIMALAYA_TELEMETRY_TOKEN"] != expectedTokenHex
            } else {
                needsRefresh = false
            }
        } else {
            needsRefresh = true
        }
        if needsRefresh {
            persistConfigAndProxyEnv()
        }
    }

    func logApp(_ level: AppLogLevel, category: AppLogCategory = .proxy, _ message: String) {
        guard enableIO else { return }
        AppLogCenter.shared.log(level, category: category, source: "ProxyHubViewModel", message)
    }

    // MARK: - Writable Properties (KeyPath Bindings)

    public var sourceMode: ProxySourceMode {
        get { config.sourceMode }
        set {
            guard config.sourceMode != newValue else { return }
            switchSourceMode(to: newValue)
        }
    }

    public var routingMode: SingBoxRoutingMode {
        get { singBoxProfile.routingMode }
        set {
            guard singBoxProfile.routingMode != newValue else { return }
            setRoutingMode(newValue)
        }
    }

    public var autoStartOnLogin: Bool {
        get { singBoxProfile.autoStartOnLogin }
        set {
            guard singBoxProfile.autoStartOnLogin != newValue else { return }
            setSingBoxAutoStart(newValue)
        }
    }

    public var portMode: ProxyPortMode {
        get { config.portMode }
        set {
            guard config.portMode != newValue else { return }
            setPortMode(newValue)
        }
    }

    public var probeMode: ProxyProbeMode {
        get { config.probeMode }
        set {
            guard config.probeMode != newValue else { return }
            setProbeMode(newValue)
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
        let host = config.formattedHostForURL.isEmpty ? config.host : config.formattedHostForURL
        return "\(host):\(config.effectiveSocksPort)"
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
        guard isHostValid else { return false }
        switch config.portMode {
        case .mixed:
            return isMixedPortValid
        case .split:
            return isSocksPortValid && isHttpPortValid && isHttpsPortValid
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

    public var isManualProbing: Bool {
        probeState.isManualProbing
    }

    public var isAutoProbing: Bool {
        probeState.isAutoProbing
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

    public var isImportNodesConfirmed: Bool {
        workflowState.banner == .confirmed(.importNodes)
    }

    public var isCompileConfigConfirmed: Bool {
        workflowState.banner == .confirmed(.compileConfig)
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

    public var singBoxErrorMessage: String? {
        if case .singBoxError(let message) = workflowState.banner {
            return message
        }
        return nil
    }

    public var activeErrorMessage: String? {
        switch workflowState.banner {
        case .externalError(let message), .singBoxError(let message):
            return message
        case .confirmed, .none:
            return nil
        }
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
        if config.sourceMode == .managedSingBox && !singBoxStatus.isRunning {
            return nil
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
        if config.sourceMode == .managedSingBox && !singBoxStatus.isRunning {
            return .neutral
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
        let port = config.effectiveSocksPort
        if config.sourceMode == .managedSingBox && !singBoxStatus.isRunning {
            return "\(port) · \(l10n.statusStopped)"
        }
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

    // MARK: - Actions & Transitions

    public func setProbeMode(_ mode: ProxyProbeMode) {
        guard config.probeMode != mode else { return }
        let previous = config.probeMode
        config.probeMode = mode
        logApp(.info, category: .proxy, "Switched external probe mode from \(previous.rawValue) to \(mode.rawValue)")

        if mode == .manual {
            scheduledProbeTask?.cancel()
            scheduledProbeTask = nil
            if probeState.isAutoProbing {
                cancelProbe()
            }
        } else if previous == .manual && mode == .auto {
            switch probeState {
            case .unprobed, .stale:
                if config.sourceMode == .external && isExternalEndpointValid {
                    scheduleAutoProbe(delayMs: 0)
                }
            case .probing, .completed:
                break
            }
        }
    }

    public func switchSourceMode(to mode: ProxySourceMode) {
        guard config.sourceMode != mode else { return }
        externalDiscoveryTask?.cancel()
        externalDiscoveryTask = nil
        if workflowState.activeJob == .scanningExternal || workflowState.activeJob == .readingSystemProxy {
            finishWorkflowJob(banner: nil, drainQueuedRecompile: false)
        } else {
            clearFeedbackBannerIfIdle()
        }
        candidatePickerState = .closed
        if mode == .managedSingBox {
            config.syncManagedSingBox(port: singBoxProfile.listenPort)
            syncTextFieldsFromConfig()
            logApp(.info, category: .proxy, "Switched proxy source mode to \(mode.rawValue) (\(config.normalizedHost):\(config.effectiveSocksPort))")
            markProbeStale()
            scheduleAutoProbe(delayMs: 180)
        } else {
            config.restoreExternalProfile()
            syncTextFieldsFromConfig()
            logApp(.info, category: .proxy, "Switched proxy source mode to \(mode.rawValue) (\(config.normalizedHost):\(config.effectiveSocksPort))")
            handleExternalConfigEdited()
        }
    }

    private func nextProbeGeneration() -> UInt64 {
        probeGeneration &+= 1
        if probeGeneration == 0 {
            probeGeneration = 1
        }
        return probeGeneration
    }

    public func cancelProbe() {
        guard probeState.isProbing else { return }
        scheduledProbeTask?.cancel()
        scheduledProbeTask = nil
        activeProbeTask?.cancel()
        activeProbeTask = nil
        _ = nextProbeGeneration()
        switch probeState.probingBaseline {
        case .completed(let previous, _):
            probeState = .stale(previous: previous)
        case .stale:
            probeState = .stale(previous: nil)
        case .unprobed:
            probeState = .unprobed
        }
        logApp(.info, category: .proxy, "Cancelled in-flight proxy probe (\(Self.endpointDisplayString(for: config)))")
    }

    func markProbeStale() {
        scheduledProbeTask?.cancel()
        scheduledProbeTask = nil
        activeProbeTask?.cancel()
        activeProbeTask = nil
        _ = nextProbeGeneration()
        let previous = probeState.report ?? probeState.previousReport
        probeState = .stale(previous: previous)
    }

    func handleExternalConfigEdited() {
        markProbeStale()
        guard config.sourceMode == .external else {
            scheduleAutoProbe(delayMs: 220)
            return
        }
        if config.probeMode == .auto && isExternalEndpointValid {
            scheduleAutoProbe(delayMs: 220)
        }
    }

    private func externalEndpointValidationError(l10n: L10n) -> String? {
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

    public func testProxy(l10n: L10n? = nil) {
        let activeL10n = l10n ?? l10nProvider?() ?? L10n(.system)
        if config.sourceMode == .external, let validationError = externalEndpointValidationError(l10n: activeL10n) {
            invalidateProbeForInvalidPort()
            setFeedbackBannerIfIdle(.externalError(validationError))
            logApp(.warning, category: .proxy, "Rejected manual proxy probe due to invalid endpoint: \(validationError)")
            return
        }
        guard enableIO else {
            flashConfirmation(.statusProbe)
            return
        }
        clearFeedbackBannerIfIdle()
        scheduledProbeTask?.cancel()
        scheduledProbeTask = nil
        activeProbeTask?.cancel()

        let generation = nextProbeGeneration()
        let snapshot = config
        let endpoint = Self.endpointDisplayString(for: snapshot)
        let baseline = probeState.probingBaseline
        probeState = .probing(
            origin: .manual,
            endpoint: endpoint,
            baseline: baseline
        )
        logApp(.info, category: .proxy, "Manual proxy probe started (\(endpoint))")

        activeProbeTask = Task { [weak self] in
            let report = await ProxyHealthProbe.probe(config: snapshot)
            guard !Task.isCancelled, let self, self.probeGeneration == generation else { return }
            self.probeState = .completed(report, checkedAt: report.checkedAt)
            if self.enableIO {
                self.onProbeCompleted?(report)
            }
            let makeErrorBanner: (String) -> ProxyFeedbackBanner = { message in
                snapshot.sourceMode == .managedSingBox ? .singBoxError(message) : .externalError(message)
            }
            if report.isHealthy {
                self.logApp(.info, category: .proxy, "Manual proxy probe healthy: \(endpoint) (latency=\(report.latencyMs ?? 0)ms, socks5=\(report.socksReachable), http=\(report.httpReachable))")
                self.flashConfirmation(.statusProbe)
            } else if report.httpOnlyDetected {
                self.logApp(.warning, category: .proxy, "Manual proxy probe detected HTTP-only port on \(endpoint)")
                self.setFeedbackBannerIfIdle(makeErrorBanner(activeL10n.httpOnlyWarning))
            } else if report.authRequired {
                self.logApp(.warning, category: .proxy, "Manual proxy probe detected SOCKS5 auth required on \(endpoint)")
                self.setFeedbackBannerIfIdle(makeErrorBanner(activeL10n.probeAuthRequired))
            } else if report.socksReachable && (!report.httpReachable || !report.httpsReachable) {
                let msg = activeL10n.probeSplitHttpUnreachable(
                    host: snapshot.normalizedHost,
                    httpPort: snapshot.effectiveHttpPort,
                    httpsPort: snapshot.effectiveHttpsPort
                )
                self.logApp(.warning, category: .proxy, "Manual proxy probe split HTTP/HTTPS unreachable on \(snapshot.normalizedHost) (http=\(report.httpReachable), https=\(report.httpsReachable))")
                self.setFeedbackBannerIfIdle(makeErrorBanner(msg))
            } else {
                let msg = activeL10n.probeUnreachable(
                    host: snapshot.normalizedHost,
                    port: snapshot.effectiveSocksPort
                )
                self.logApp(.warning, category: .proxy, "Manual proxy probe offline on \(endpoint) (socks5=\(report.socksReachable), http=\(report.httpReachable))")
                self.setFeedbackBannerIfIdle(makeErrorBanner(msg))
            }
        }
    }

    public func runAutoProbe() async {
        _ = await executeAutoProbe()
    }

    @discardableResult
    func executeAutoProbe() async -> UInt64? {
        guard enableIO else { return nil }
        if probeState.isManualProbing {
            return nil
        }
        if config.sourceMode == .external && !isExternalEndpointValid {
            return nil
        }
        scheduledProbeTask?.cancel()
        scheduledProbeTask = nil
        activeProbeTask?.cancel()

        let generation = nextProbeGeneration()
        let snapshot = config
        let endpoint = Self.endpointDisplayString(for: snapshot)
        let baseline = probeState.probingBaseline
        probeState = .probing(
            origin: .auto,
            endpoint: endpoint,
            baseline: baseline
        )
        logApp(.debug, category: .proxy, "Auto proxy probe started (\(endpoint))")

        let task = Task { [weak self] in
            let report = await ProxyHealthProbe.probe(config: snapshot)
            guard !Task.isCancelled, let self, self.probeGeneration == generation else { return }
            self.probeState = .completed(report, checkedAt: report.checkedAt)
            if self.enableIO {
                self.onProbeCompleted?(report)
            }
            if report.isHealthy {
                // Flash 1.2s confirmation without clobbering active quick-fill or sing-box confirmations
                switch self.workflowState {
                case .idle(banner: .none),
                     .idle(banner: .confirmed(.statusProbe)),
                     .idle(banner: .externalError),
                     .idle(banner: .singBoxError):
                    self.flashConfirmation(.statusProbe)
                default:
                    break
                }
            }
            self.logApp(.debug, category: .proxy, "Auto proxy probe finished: \(endpoint) (healthy=\(report.isHealthy), latency=\(report.latencyMs ?? -1)ms, httpOnly=\(report.httpOnlyDetected))")
        }
        activeProbeTask = task
        await task.value
        return generation
    }

    func invalidateProbeForInvalidPort() {
        scheduledProbeTask?.cancel()
        scheduledProbeTask = nil
        activeProbeTask?.cancel()
        activeProbeTask = nil
        _ = nextProbeGeneration()
        probeState = .unprobed
    }

    public func scheduleAutoProbe(delayMs: Int = 220) {
        guard enableIO else { return }
        scheduledProbeTask?.cancel()
        scheduledProbeTask = Task { [weak self] in
            if delayMs > 0 {
                do {
                    try await Task.sleep(for: .milliseconds(delayMs))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            await self.runAutoProbe()
        }
    }

    // MARK: - Workflow State Machine Helpers

    @discardableResult
    func beginWorkflowJob(_ job: ProxyJob) -> Bool {
        guard workflowState.isIdle else { return false }
        confirmationTask?.cancel()
        workflowState = .executing(job: job, queuedRecompile: false)
        return true
    }

    func markQueuedRecompileIfBusy() {
        if case .executing(let job, _) = workflowState {
            workflowState = .executing(job: job, queuedRecompile: true)
        }
    }

    func finishWorkflowJob(
        banner: ProxyFeedbackBanner? = nil,
        drainQueuedRecompile: Bool = true
    ) {
        let shouldDrainRecompile: Bool
        if case .executing(_, let queued) = workflowState {
            shouldDrainRecompile = queued
        } else {
            shouldDrainRecompile = false
        }

        workflowState = .idle(banner: banner)
        if case .confirmed(let badge) = banner {
            scheduleConfirmationAutoClear(for: badge)
        } else {
            confirmationTask?.cancel()
        }

        if drainQueuedRecompile && shouldDrainRecompile && singBoxStatus.isInstalled && !singBoxProfile.parsedNodes.isEmpty {
            compileAndVerifyConfig(autoRestartIfRunning: true)
        }
    }

    func setFeedbackBannerIfIdle(_ banner: ProxyFeedbackBanner?) {
        guard workflowState.isIdle else { return }
        workflowState = .idle(banner: banner)
        if case .confirmed(let badge) = banner {
            scheduleConfirmationAutoClear(for: badge)
        } else {
            confirmationTask?.cancel()
        }
    }

    func clearFeedbackBannerIfIdle() {
        guard workflowState.isIdle else { return }
        confirmationTask?.cancel()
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
        confirmationTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(1200))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            if self.workflowState == .idle(banner: .confirmed(badge)) {
                self.workflowState = .idle(banner: nil)
            }
        }
    }

    public func syncTextFieldsFromConfig() {
        hostText = config.host
        mixedPortText = String(config.mixedPort)
        socksPortText = String(config.socksPort)
        httpPortText = String(config.httpPort)
        httpsPortText = String(config.httpsPort)
    }

    // MARK: - Persistence (Zero Swallowed Exceptions)

    private func persistConfigAndProxyEnv() {
        guard enableIO else { return }
        let cfg = config
        let cfgURL = paths.configURL
        let envURL = paths.proxyEnvURL
        let tokenURL = paths.telemetryTokenURL
        let sockPath = paths.interposeTelemetrySocketURL.path
        persistenceQueue.enqueue { [weak self] in
            do {
                try AtomicFileStore.writeJSON(cfg, to: cfgURL, permissions: 0o600)
                let token = InterposeTelemetryTokenStore.loadOrCreateFailOpen(at: tokenURL)
                let envText = ProxyEnvCodec.encode(
                    config: cfg,
                    telemetrySocketPath: token != nil ? sockPath : nil,
                    telemetryTokenHex: token.map(ProxyEnvCodec.formatTelemetryToken)
                )
                try AtomicFileStore.writeAtomically(Data(envText.utf8), to: envURL, permissions: 0o600)
            } catch {
                Self.logger.error("Failed persisting proxy config/env: \(error.localizedDescription, privacy: .public)")
                AppLogCenter.shared.error(
                    category: .storage,
                    source: "ProxyHubViewModel",
                    "Failed persisting proxy config/env: \(error.localizedDescription)"
                )
                let message = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.setFeedbackBannerIfIdle(.externalError(message))
                }
            }
        }
    }

    private func persistSingBoxProfile() {
        guard enableIO else { return }
        let prof = singBoxProfile
        let url = paths.singBoxProfileURL
        persistenceQueue.enqueue { [weak self] in
            do {
                try AtomicFileStore.writeJSON(prof, to: url, permissions: 0o600)
            } catch {
                Self.logger.error("Failed persisting singbox_profile.json: \(error.localizedDescription, privacy: .public)")
                AppLogCenter.shared.error(
                    category: .storage,
                    source: "ProxyHubViewModel",
                    "Failed persisting singbox_profile.json: \(error.localizedDescription)"
                )
                let message = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.setFeedbackBannerIfIdle(.singBoxError(message))
                }
            }
        }
    }
}
