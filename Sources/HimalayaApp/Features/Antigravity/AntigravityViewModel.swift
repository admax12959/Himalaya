import AppKit
import Foundation
import HimalayaCore
import HimalayaInfra
import os

public enum AntigravityConfirmationKey: Hashable, Sendable {
    case rescan
    case rebuildCopy
}

public enum AntigravityFeedback: Equatable, Sendable {
    case confirmed(AntigravityConfirmationKey)
    case failed(String)
}

public enum AntigravityActivityState: Equatable, Sendable {
    case idle(feedback: AntigravityFeedback?)
    case installingHomebrew
    case rebuilding(stage: RuntimeBuildStage)
    case gatingAndLaunching(gate: LaunchGateMachine.State)

    public var isIdle: Bool {
        if case .idle = self {
            return true
        }
        return false
    }

    public var isInstallingHomebrew: Bool {
        if case .installingHomebrew = self {
            return true
        }
        return false
    }

    public var isRebuilding: Bool {
        if case .rebuilding = self {
            return true
        }
        return false
    }

    public var isLaunching: Bool {
        if case .gatingAndLaunching = self {
            return true
        }
        return false
    }

    public var feedback: AntigravityFeedback? {
        if case .idle(let feedback) = self {
            return feedback
        }
        return nil
    }
}

@MainActor
@Observable
public final class AntigravityViewModel {
    private nonisolated static let logger = Logger(subsystem: "dev.himalaya.app", category: "AntigravityViewModel")

    public var discoveredApps: [DiscoveredApp]
    public private(set) var buildMachine: RuntimeBuildMachine
    public private(set) var activityState: AntigravityActivityState = .idle(feedback: nil)
    public let homebrewAvailable: Bool

    public let proxyHub: ProxyHubViewModel
    public let paths: AppSupportPaths
    private let systemBridge: SystemBridge
    private let enableIO: Bool
    private var confirmationTask: Task<Void, Never>?

    public init(
        proxyHub: ProxyHubViewModel,
        paths: AppSupportPaths = AppSupportPaths(),
        systemBridge: SystemBridge = SystemBridge(),
        enableIO: Bool = true,
        overrideDiscoveredApps: [DiscoveredApp]? = nil,
        overrideRuntimeExists: Bool? = nil,
        overrideHomebrewAvailable: Bool? = nil
    ) {
        self.proxyHub = proxyHub
        self.paths = paths
        self.systemBridge = systemBridge
        self.enableIO = enableIO

        let apps = overrideDiscoveredApps ?? (enableIO ? AppDiscovery.discoverAntigravityApps() : [])
        self.discoveredApps = apps

        let runtimeURL = paths.runtimeAppURL(appName: "Antigravity.app")
        let initialRuntimeExists = overrideRuntimeExists ?? (enableIO && FileManager.default.fileExists(atPath: runtimeURL.path))
        self.buildMachine = RuntimeBuildMachine(initialState: initialRuntimeExists ? .hotReady : .notBuilt)
        self.homebrewAvailable = overrideHomebrewAvailable ?? (enableIO && AntigravityInstaller.detectHomebrewPath() != nil)

        if enableIO {
            syncOriginalAppGuard()
        }
    }

    // MARK: - Writable Properties (KeyPath Bindings)

    public var engineMode: AntigravityEngineMode {
        get { proxyHub.config.engineMode }
        set {
            guard proxyHub.config.engineMode != newValue else { return }
            proxyHub.config.engineMode = newValue
        }
    }

    public var preLaunchGateEnabled: Bool {
        get { proxyHub.config.preLaunchGateEnabled }
        set {
            guard proxyHub.config.preLaunchGateEnabled != newValue else { return }
            proxyHub.config.preLaunchGateEnabled = newValue
        }
    }

    public var blockUDP: Bool {
        get { proxyHub.config.blockUDP }
        set {
            guard proxyHub.config.blockUDP != newValue else { return }
            proxyHub.config.blockUDP = newValue
        }
    }

    public var guardOriginalApp: Bool {
        get { proxyHub.config.guardOriginalApp }
        set {
            guard proxyHub.config.guardOriginalApp != newValue else { return }
            proxyHub.config.guardOriginalApp = newValue
            syncOriginalAppGuard()
        }
    }

    // MARK: - Derived State Projections

    public var runtimeCopyExists: Bool {
        buildMachine.hasUsableRuntime
    }

    public var isBusy: Bool {
        !activityState.isIdle
    }

    public var isLaunching: Bool {
        activityState.isLaunching
    }

    public var isRebuilding: Bool {
        activityState.isRebuilding
    }

    public var isInstallingHomebrew: Bool {
        activityState.isInstallingHomebrew
    }

    public var errorMessage: String? {
        if case .failed(let message) = activityState.feedback {
            return message
        }
        return nil
    }

    public var isRescanConfirmed: Bool {
        activityState.feedback == .confirmed(.rescan)
    }

    public var isRebuildCopyConfirmed: Bool {
        activityState.feedback == .confirmed(.rebuildCopy)
    }

    public var selectedApp: DiscoveredApp? {
        if let path = proxyHub.config.selectedSourceAppPath,
           let match = discoveredApps.first(where: { $0.path == path }) {
            return match
        }
        return discoveredApps.first
    }

    public var runtimeCopyPath: String {
        paths.runtimeAppURL(appName: "Antigravity.app").path
    }

    public var architectureLabel: String {
        AntigravityInstaller.currentArchitecture
    }

    // MARK: - Actions

    public func rescanApps() {
        if enableIO {
            let apps = AppDiscovery.discoverAntigravityApps()
            discoveredApps = apps
            if let current = proxyHub.config.selectedSourceAppPath,
               !apps.contains(where: { $0.path == current }) {
                proxyHub.config.selectedSourceAppPath = apps.first?.path
            } else if proxyHub.config.selectedSourceAppPath == nil, let first = apps.first {
                proxyHub.config.selectedSourceAppPath = first.path
            }
            if activityState.isIdle {
                syncBuildMachineWithDisk()
            }
            syncOriginalAppGuard()
        }
        if activityState.isIdle {
            flashConfirmation(.rescan)
        }
    }

    public func selectSourceApp(_ app: DiscoveredApp) {
        guard proxyHub.config.selectedSourceAppPath != app.path else { return }
        proxyHub.config.selectedSourceAppPath = app.path
        syncOriginalAppGuard()
    }

    public func openOfficialDownload() {
        guard enableIO else { return }
        systemBridge.openExternalURL(AntigravityInstaller.officialDownloadURL)
    }

    public func installWithHomebrew() {
        guard activityState.isIdle else { return }
        guard enableIO else { return }
        confirmationTask?.cancel()
        activityState = .installingHomebrew
        let cfg = proxyHub.config

        Task { [weak self] in
            guard let self else { return }
            do {
                try await AntigravityInstaller.installViaHomebrew(proxyConfig: cfg)
                self.activityState = .idle(feedback: nil)
                self.rescanApps()
            } catch {
                Self.logger.error("Homebrew installation failed: \(error.localizedDescription, privacy: .public)")
                self.activityState = .idle(feedback: .failed(error.localizedDescription))
            }
        }
    }

    public func rebuildRuntimeCopy() {
        // Mutual exclusion: never allow rebuilding concurrently with launch/install/another rebuild,
        // and never flash a false-positive green checkmark while already busy.
        guard activityState.isIdle else { return }
        guard enableIO else {
            flashConfirmation(.rebuildCopy)
            return
        }
        guard let source = selectedApp else { return }
        guard let payloads = RuntimePayloads.locateDefault() else {
            activityState = .idle(feedback: .failed(RuntimeBuilderError.missingPayloads.localizedDescription))
            return
        }

        confirmationTask?.cancel()
        syncBuildMachineWithDisk()
        _ = buildMachine.transition(event: .forceRebuild)
        activityState = .rebuilding(stage: .stagingCopy)

        let builder = RuntimeBuilder(paths: paths)
        let sourceURL = source.url

        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await builder.buildIsolatedCopyAsync(
                    sourceAppURL: sourceURL,
                    payloads: payloads,
                    targetAppName: "Antigravity.app"
                ) { [weak self] stage in
                    Task { @MainActor [weak self] in
                        self?.handleRebuildStageProgress(stage, updateActivityState: true)
                    }
                }
                self.completeBuildMachineSuccess()
                self.activityState = .idle(feedback: nil)
                self.flashConfirmation(.rebuildCopy)
            } catch {
                Self.logger.error("Isolated runtime copy rebuild failed: \(error.localizedDescription, privacy: .public)")
                _ = self.buildMachine.transition(event: .stageFailed)
                self.activityState = .idle(feedback: .failed(error.localizedDescription))
            }
        }
    }

    public func launchAntigravity() {
        guard activityState.isIdle else { return }
        guard enableIO else { return }
        guard let source = selectedApp else { return }

        confirmationTask?.cancel()
        let cfg = proxyHub.config
        let sourceURL = source.url
        let runtimeURL = paths.runtimeAppURL(appName: "Antigravity.app")
        let pathsCopy = paths

        var gate = LaunchGateMachine(maxAttempts: 3)
        if cfg.preLaunchGateEnabled {
            _ = gate.transition(event: .startGate(requireInternetProbe: false))
            activityState = .gatingAndLaunching(gate: gate.state)
        } else {
            activityState = .gatingAndLaunching(gate: .readyToExec)
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                // 1. Pre-launch fail-closed gate via LaunchGateMachine
                if cfg.preLaunchGateEnabled {
                    while case .probingSocks5 = gate.state {
                        let outcome = await ProxyHealthProbe.probeSocks5(
                            host: cfg.normalizedHost,
                            port: cfg.effectiveSocksPort,
                            timeoutMs: 1200
                        )
                        switch outcome {
                        case .reachable:
                            _ = gate.transition(event: .socks5Succeeded(requireInternetProbe: false))
                        case .httpOnlyPort:
                            _ = gate.transition(event: .socks5HttpOnlyDetected)
                        case .authRequired:
                            _ = gate.transition(event: .socks5AuthRequired)
                        case .unreachable:
                            _ = gate.transition(event: .socks5TransientFailure)
                        }
                        self.activityState = .gatingAndLaunching(gate: gate.state)
                    }

                    if case .blocked(let reason) = gate.state {
                        self.activityState = .idle(feedback: .failed("Gate blocked launch: \(reason.rawValue)"))
                        return
                    }
                }

                // 2. Ensure isolated runtime copy exists when in isolatedCopy mode
                if cfg.engineMode == .isolatedCopy && !FileManager.default.fileExists(atPath: runtimeURL.path) {
                    guard let payloads = RuntimePayloads.locateDefault() else {
                        throw RuntimeBuilderError.missingPayloads
                    }
                    self.syncBuildMachineWithDisk()
                    _ = self.buildMachine.transition(event: .forceRebuild)

                    let builder = RuntimeBuilder(paths: pathsCopy)
                    do {
                        _ = try await builder.buildIsolatedCopyAsync(
                            sourceAppURL: sourceURL,
                            payloads: payloads,
                            targetAppName: "Antigravity.app"
                        ) { [weak self] stage in
                            Task { @MainActor [weak self] in
                                self?.handleRebuildStageProgress(stage, updateActivityState: false)
                            }
                        }
                        self.completeBuildMachineSuccess()
                    } catch {
                        _ = self.buildMachine.transition(event: .stageFailed)
                        throw error
                    }
                }

                // 3. Prepare launch plan & spawn
                let strategy: any ProxyEngineStrategy = (cfg.engineMode == .isolatedCopy)
                    ? IsolatedCopyEngine()
                    : DirectOriginalEngine()
                let plan = try strategy.prepareLaunchPlan(
                    sourceAppURL: sourceURL,
                    runtimeAppURL: runtimeURL,
                    config: cfg,
                    paths: pathsCopy
                )

                let proc = Process()
                proc.executableURL = plan.executableURL
                proc.arguments = plan.arguments
                var env = ProcessInfo.processInfo.environment
                for (k, v) in plan.environment {
                    env[k] = v
                }
                proc.environment = env
                try proc.run()
                self.activityState = .idle(feedback: nil)
            } catch {
                Self.logger.error("Antigravity launch failed: \(error.localizedDescription, privacy: .public)")
                self.activityState = .idle(feedback: .failed(error.localizedDescription))
            }
        }
    }

    public func syncOriginalAppGuard() {
        guard enableIO else { return }
        systemBridge.configureOriginalAppGuard(
            enabled: proxyHub.config.guardOriginalApp,
            originalAppPaths: discoveredApps.map(\.path),
            runtimeAppPath: runtimeCopyPath
        ) { [weak self] in
            self?.launchAntigravity()
        }
    }

    // MARK: - RuntimeBuildMachine & Feedback Helpers

    private func syncBuildMachineWithDisk() {
        let exists = FileManager.default.fileExists(atPath: runtimeCopyPath)
        if exists {
            if !buildMachine.hasUsableRuntime {
                _ = buildMachine.transition(event: .checkRuntime)
                _ = buildMachine.transition(event: .runtimeUpToDate)
            }
        } else {
            _ = buildMachine.transition(event: .invalidate)
        }
    }

    private func handleRebuildStageProgress(_ reportedStage: RuntimeBuildStage, updateActivityState: Bool) {
        while case .rebuilding(let currentStage, _) = buildMachine.state, currentStage < reportedStage {
            _ = buildMachine.transition(event: .stageSucceeded)
        }
        if updateActivityState, case .rebuilding = activityState {
            activityState = .rebuilding(stage: reportedStage)
        }
    }

    private func completeBuildMachineSuccess() {
        while case .rebuilding = buildMachine.state {
            _ = buildMachine.transition(event: .stageSucceeded)
        }
    }

    private func flashConfirmation(_ key: AntigravityConfirmationKey) {
        guard activityState.isIdle else { return }
        confirmationTask?.cancel()
        activityState = .idle(feedback: .confirmed(key))
        confirmationTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(1200))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            if self.activityState == .idle(feedback: .confirmed(key)) {
                self.activityState = .idle(feedback: nil)
            }
        }
    }
}
