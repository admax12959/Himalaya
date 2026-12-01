import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import os
import SwiftUI

public enum ProbeTrigger: Equatable, Sendable {
    case auto
    case manual
}

public enum ProbeMachineState: Equatable, Sendable {
    case unprobed
    case probing(trigger: ProbeTrigger, generation: UInt64, lastKnown: ProxyHealthReport?)
    case evaluated(report: ProxyHealthReport, generation: UInt64)

    public var report: ProxyHealthReport? {
        switch self {
        case .unprobed:
            return nil
        case .probing(_, _, let lastKnown):
            return lastKnown
        case .evaluated(let report, _):
            return report
        }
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
    private let enableIO: Bool
    private let l10nProvider: (@MainActor () -> L10n)?
    private let persistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.proxy.fifo")
    private var confirmationTask: Task<Void, Never>?
    private var scheduledProbeTask: Task<Void, Never>?
    private var activeProbeTask: Task<Void, Never>?
    var externalDiscoveryTask: Task<Void, Never>?
    private var probeGeneration: UInt64 = 0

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
            self.probeState = .evaluated(report: overrideHealth, generation: 1)
        } else {
            self.probeState = .unprobed
        }

        self.workflowState = .idle(banner: initialBanner)
    }

    public func bootstrap() async {
        guard enableIO else { return }
        logApp(.debug, category: .proxy, "Bootstrapping proxy hub (mode=\(config.sourceMode.rawValue), endpoint=\(config.normalizedHost):\(config.effectiveSocksPort))")
        await refreshSingBoxStatus()
        await runAutoProbe()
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

    // MARK: - Explicit Port Validation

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

    // MARK: - Derived State Projections

    public var lastHealthReport: ProxyHealthReport? {
        probeState.report
    }

    public var isHealthy: Bool {
        probeState.report?.isHealthy == true
    }

    public var isManualProbing: Bool {
        probeState.isManualProbing
    }

    public var isAutoProbing: Bool {
        probeState.isAutoProbing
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

    public var sidebarBadgeTone: StatusDotTone? {
        if config.sourceMode == .managedSingBox && !singBoxStatus.isRunning {
            return nil
        }
        guard let report = probeState.report else { return nil }
        if report.isHealthy { return .green }
        if report.httpOnlyDetected { return .amber }
        return .red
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
        if let report = probeState.report {
            if report.isHealthy { return .green }
            if report.httpOnlyDetected { return .amber }
            return .red
        }
        return .neutral
    }

    public func statusPillText(l10n: L10n) -> String {
        let port = config.effectiveSocksPort
        if config.sourceMode == .managedSingBox && !singBoxStatus.isRunning {
            return "\(port) · \(l10n.statusStopped)"
        }
        if let report = probeState.report {
            if report.isHealthy, let ms = report.latencyMs {
                return "\(port) · \(ms) ms"
            }
            if report.httpOnlyDetected {
                return "\(port) · \(l10n.statusHTTPOnly)"
            }
            return "\(port) · \(l10n.statusOffline)"
        }
        return "\(port) · \(l10n.statusOffline)"
    }

    // MARK: - Actions & Transitions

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
        } else {
            config.sourceMode = .external
        }
        logApp(.info, category: .proxy, "Switched proxy source mode to \(mode.rawValue) (\(config.normalizedHost):\(config.effectiveSocksPort))")
        scheduleAutoProbe()
    }

    public func testProxy(l10n: L10n? = nil) {
        guard enableIO else {
            flashConfirmation(.statusProbe)
            return
        }
        let activeL10n = l10n ?? l10nProvider?() ?? L10n(.system)
        scheduledProbeTask?.cancel()
        activeProbeTask?.cancel()

        probeGeneration &+= 1
        let generation = probeGeneration
        let snapshot = config
        probeState = .probing(trigger: .manual, generation: generation, lastKnown: probeState.report)
        logApp(.info, category: .proxy, "Manual proxy probe started (\(snapshot.normalizedHost):\(snapshot.effectiveSocksPort))")

        activeProbeTask = Task { [weak self] in
            let report = await ProxyHealthProbe.probe(config: snapshot)
            guard !Task.isCancelled, let self, self.probeGeneration == generation else { return }
            self.probeState = .evaluated(report: report, generation: generation)
            let makeErrorBanner: (String) -> ProxyFeedbackBanner = { message in
                snapshot.sourceMode == .managedSingBox ? .singBoxError(message) : .externalError(message)
            }
            if report.isHealthy {
                self.logApp(.info, category: .proxy, "Manual proxy probe healthy: \(snapshot.normalizedHost):\(snapshot.effectiveSocksPort) (latency=\(report.latencyMs ?? 0)ms, socks5=\(report.socksReachable), http=\(report.httpReachable))")
                self.flashConfirmation(.statusProbe)
            } else if report.httpOnlyDetected {
                self.logApp(.warning, category: .proxy, "Manual proxy probe detected HTTP-only port on \(snapshot.normalizedHost):\(snapshot.effectiveSocksPort)")
                self.setFeedbackBannerIfIdle(makeErrorBanner(activeL10n.httpOnlyWarning))
            } else if report.authRequired {
                self.logApp(.warning, category: .proxy, "Manual proxy probe detected SOCKS5 auth required on \(snapshot.normalizedHost):\(snapshot.effectiveSocksPort)")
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
                self.logApp(.warning, category: .proxy, "Manual proxy probe offline on \(snapshot.normalizedHost):\(snapshot.effectiveSocksPort) (socks5=\(report.socksReachable), http=\(report.httpReachable))")
                self.setFeedbackBannerIfIdle(makeErrorBanner(msg))
            }
        }
    }

    public func runAutoProbe() async {
        guard enableIO else { return }
        if probeState.isManualProbing {
            return
        }
        activeProbeTask?.cancel()

        probeGeneration &+= 1
        let generation = probeGeneration
        let snapshot = config
        probeState = .probing(trigger: .auto, generation: generation, lastKnown: probeState.report)

        let task = Task { [weak self] in
            let report = await ProxyHealthProbe.probe(config: snapshot)
            guard !Task.isCancelled, let self, self.probeGeneration == generation else { return }
            self.probeState = .evaluated(report: report, generation: generation)
            self.logApp(.debug, category: .proxy, "Auto proxy probe finished: \(snapshot.normalizedHost):\(snapshot.effectiveSocksPort) (healthy=\(report.isHealthy), latency=\(report.latencyMs ?? -1)ms, httpOnly=\(report.httpOnlyDetected))")
        }
        activeProbeTask = task
        await task.value
    }

    func invalidateProbeForInvalidPort() {
        scheduledProbeTask?.cancel()
        activeProbeTask?.cancel()
        probeGeneration &+= 1
        probeState = .unprobed
    }

    public func scheduleAutoProbe() {
        guard enableIO else { return }
        scheduledProbeTask?.cancel()
        scheduledProbeTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(180))
            } catch {
                return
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
        workflowState = .idle(banner: nil)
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
        persistenceQueue.enqueue { [weak self] in
            do {
                try AtomicFileStore.writeJSON(cfg, to: cfgURL, permissions: 0o600)
                let envText = ProxyEnvCodec.encode(config: cfg)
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
