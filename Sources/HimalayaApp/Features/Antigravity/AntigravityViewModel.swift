import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import os

public enum AntigravityHomebrewState: Equatable, Sendable {
    case idle
    case installing
    case failed(String)
}

public enum AntigravityRescanFeedback: Equatable, Sendable {
    case idle
    case confirmed
}

public enum AgyCLILaunchFeedback: Equatable, Sendable {
    case idle
    case launching
    case launched
    case copied
}

public enum DiagnosticsDetailsDisclosure: Equatable, Sendable {
    case collapsed
    case expanded
}

public enum EgressIPMaskState: Equatable, Sendable {
    case masked
    case revealed

    public var isRevealed: Bool {
        self == .revealed
    }
}

@MainActor
@Observable
public final class AntigravityViewModel {
    private nonisolated static let logger = Logger(subsystem: "dev.himalaya.app", category: "AntigravityViewModel")

    // Explicit finite state machines & value states (zero loose boolean combinations)
    public private(set) var diagnosticsMachine: NetworkDiagnosticsMachine = NetworkDiagnosticsMachine()
    public private(set) var launchGateMachine: LaunchGateMachine = LaunchGateMachine()
    public private(set) var processState: DirectLaunchProcessState = .notRunning
    public private(set) var homebrewState: AntigravityHomebrewState = .idle
    public private(set) var rescanFeedback: AntigravityRescanFeedback = .idle
    public private(set) var agyCLIFeedback: AgyCLILaunchFeedback = .idle
    public var detailsDisclosure: DiagnosticsDetailsDisclosure = .collapsed
    public var egressIPMaskState: EgressIPMaskState = .masked

    public private(set) var discoveredApps: [DiscoveredApp]
    public private(set) var discoveredAgyCLI: DiscoveredAgyCLI?
    public private(set) var lastLaunchErrorMessage: String?
    public private(set) var lastAgyCLIErrorMessage: String?
    public private(set) var lastDiagnosticsCompletedAt: Date?
    public let homebrewAvailable: Bool

    public let proxyHub: ProxyHubViewModel
    public let paths: AppSupportPaths

    private let conflictDetector: OriginalAppConflictDetector
    private let diagnosticsService: any NetworkDiagnosticsProbing
    private let systemBridge: SystemBridge
    private let agyTerminalOpener: (@MainActor (URL) async throws -> Void)?
    private let homebrewInstaller: @Sendable (ProxyConfig) async throws -> Void
    private let enableIO: Bool
    private let autoStartTasks: Bool
    private let l10nProvider: (@MainActor () -> L10n)?

    private enum ManagedTaskSlot: Hashable, Sendable {
        case diagnostics
        case launch
        case agyLaunch
        case agyFeedbackReset
        case homebrew
        case rescanReset
    }

    @ObservationIgnored private let managedTasksLock = OSAllocatedUnfairLock<[ManagedTaskSlot: Task<Void, Never>]>(initialState: [:])
    @ObservationIgnored private var diagnosticsTask: Task<Void, Never>?
    @ObservationIgnored private var launchTask: Task<Void, Never>?
    @ObservationIgnored private var agyLaunchTask: Task<Void, Never>?
    @ObservationIgnored private var agyFeedbackResetTask: Task<Void, Never>?
    @ObservationIgnored private var homebrewTask: Task<Void, Never>?
    @ObservationIgnored private var rescanResetTask: Task<Void, Never>?
    @ObservationIgnored private var launchEpoch: UInt64 = 0
    @ObservationIgnored private var homebrewGeneration: UInt64 = 0
    @ObservationIgnored private var agyLaunchGeneration: UInt64 = 0
    @ObservationIgnored private var pendingLaunchSourceApp: DiscoveredApp?

    public init(
        proxyHub: ProxyHubViewModel,
        paths: AppSupportPaths = AppSupportPaths(),
        conflictDetector: OriginalAppConflictDetector = .live(),
        diagnosticsService: any NetworkDiagnosticsProbing = NetworkDiagnosticsService.live(),
        enableIO: Bool = true,
        overrideDiscoveredApps: [DiscoveredApp]? = nil,
        overrideDiscoveredAgyCLI: DiscoveredAgyCLI?? = nil,
        overrideHomebrewAvailable: Bool? = nil,
        agyTerminalOpener: (@MainActor (URL) async throws -> Void)? = nil,
        autoStartTasks: Bool = true,
        l10nProvider: (@MainActor () -> L10n)? = nil,
        homebrewInstaller: (@Sendable (ProxyConfig) async throws -> Void)? = nil
    ) {
        self.proxyHub = proxyHub
        self.paths = paths
        self.conflictDetector = conflictDetector
        self.diagnosticsService = diagnosticsService
        self.systemBridge = SystemBridge()
        self.agyTerminalOpener = agyTerminalOpener
        self.homebrewInstaller = homebrewInstaller ?? { config in
            try await AntigravityInstaller.installViaHomebrew(proxyConfig: config)
        }
        self.enableIO = enableIO
        self.autoStartTasks = autoStartTasks
        self.l10nProvider = l10nProvider

        let apps = overrideDiscoveredApps ?? (enableIO ? AppDiscovery.discoverAntigravityApps() : [])
        self.discoveredApps = apps
        if let overrideDiscoveredAgyCLI {
            self.discoveredAgyCLI = overrideDiscoveredAgyCLI
        } else {
            self.discoveredAgyCLI = enableIO ? AgyCLIDiscovery.discover() : nil
        }
        self.homebrewAvailable = overrideHomebrewAvailable ?? (enableIO && AntigravityInstaller.detectHomebrewPath() != nil)

        if enableIO {
            logApp(.debug, "Initialized AntigravityViewModel (discoveredApps=\(apps.count), agyCLI=\(self.discoveredAgyCLI != nil), homebrew=\(self.homebrewAvailable))")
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

    private func resolveL10n(_ explicit: L10n?) -> L10n {
        explicit ?? l10nProvider?() ?? L10n(.system)
    }

    private func logApp(_ level: AppLogLevel, category: AppLogCategory = .antigravity, _ message: String) {
        guard enableIO else { return }
        AppLogCenter.shared.log(level, category: category, source: "AntigravityViewModel", message)
    }

    // MARK: - Bootstrap & App Lifecycle

    public func bootstrap() async {
        guard enableIO, autoStartTasks else { return }
        refreshInstalledAppsSilently()
    }

    /// App termination hook (`HimalayaApp.swift`): cancels only pending diagnostics, gate, and Homebrew tasks.
    /// Hard Host Safety Red Line (`AGENTS.md`): NEVER terminates any launched original Antigravity.app process.
    public func handleApplicationWillTerminate() {
        launchEpoch &+= 1
        homebrewGeneration &+= 1
        agyLaunchGeneration &+= 1
        pendingLaunchSourceApp = nil
        diagnosticsTask?.cancel()
        diagnosticsTask = nil
        launchTask?.cancel()
        launchTask = nil
        agyLaunchTask?.cancel()
        agyLaunchTask = nil
        agyFeedbackResetTask?.cancel()
        agyFeedbackResetTask = nil
        homebrewTask?.cancel()
        homebrewTask = nil
        rescanResetTask?.cancel()
        rescanResetTask = nil
        let tasks = managedTasksLock.withLock { table -> [Task<Void, Never>] in
            let active = Array(table.values)
            table.removeAll()
            return active
        }
        for task in tasks {
            task.cancel()
        }
    }

    // MARK: - Policy & Target App Bindings

    public var selectedSourceApp: DiscoveredApp? {
        get {
            if let savedPath = proxyHub.config.selectedSourceAppPath,
               let match = discoveredApps.first(where: { $0.path == savedPath }) {
                return match
            }
            return discoveredApps.first
        }
        set {
            let nextPath = newValue?.path
            guard proxyHub.config.selectedSourceAppPath != nextPath else { return }
            proxyHub.config.selectedSourceAppPath = nextPath
            logApp(.info, "Selected target Antigravity app: \(nextPath ?? "none")")
            invalidateDiagnostics(reason: .targetAppChanged)
        }
    }

    public var preLaunchGateEnabled: Bool {
        get { proxyHub.config.preLaunchGateEnabled }
        set {
            guard proxyHub.config.preLaunchGateEnabled != newValue else { return }
            proxyHub.config.preLaunchGateEnabled = newValue
            logApp(.info, "Pre-Launch Gate toggled: enabled=\(newValue)")
            invalidateDiagnostics(reason: .launchPolicyChanged)
        }
    }

    public var blockUDP: Bool {
        get { proxyHub.config.blockUDP }
        set {
            guard proxyHub.config.blockUDP != newValue else { return }
            proxyHub.config.blockUDP = newValue
            logApp(.info, "Block UDP / QUIC toggled: enabled=\(newValue)")
            invalidateDiagnostics(reason: .launchPolicyChanged)
        }
    }

    // MARK: - Read-Only Projections

    public var architectureLabel: String {
        AntigravityInstaller.currentArchitecture
    }

    public var isRunningDiagnostics: Bool {
        diagnosticsMachine.isBusy
    }

    public var isLaunchingOrGateActive: Bool {
        launchGateMachine.isBusy || processState.isLaunching
    }

    public var isInstallingHomebrew: Bool {
        homebrewState == .installing
    }

    public var isBusy: Bool {
        isRunningDiagnostics || isLaunchingOrGateActive || isInstallingHomebrew
    }

    public var isRescanConfirmed: Bool {
        rescanFeedback == .confirmed
    }

    public var diagnosticsVerdict: DiagnosticVerdict? {
        diagnosticsMachine.verdict
    }

    public var activeDiagnosticsRunID: UInt64 {
        diagnosticsMachine.activeRunID
    }

    public var isActivityPillVisible: Bool {
        diagnosticsMachine.isBusy || homebrewState == .installing
    }

    public var hasTechnicalDetails: Bool {
        guard let result = diagnosticsMachine.latestResult else { return false }
        return result.rows.contains { !$0.detailLines.isEmpty }
    }

    public var sidebarBadgeTone: StatusDotTone? {
        if diagnosticsMachine.isBusy || launchGateMachine.isBusy || homebrewState == .installing {
            return .amber
        }
        if let blockReason = launchGateMachine.blockReason, blockReason != .cancelled {
            return .red
        }
        switch diagnosticsMachine.verdict {
        case .blocked:
            return .red
        case .restricted:
            return .amber
        case .ready:
            return .green
        case .none:
            return processState.isRunning ? .green : nil
        }
    }

    // MARK: - Proxy Config Invalidation Hook

    public func handleProxyConfigChanged() {
        invalidateDiagnostics(reason: .proxyConfigChanged)
    }

    private func invalidateDiagnostics(reason: DiagnosticInvalidationReason) {
        launchEpoch &+= 1
        let effects = diagnosticsMachine.transition(.invalidate(reason))
        for effect in effects {
            if case .cancelExecution(let runID) = effect {
                cancelDiagnosticsTask(for: runID)
            }
        }
        switch launchGateMachine.state {
        case .checkingConflict:
            launchTask?.cancel()
            launchTask = nil
            pendingLaunchSourceApp = nil
            _ = launchGateMachine.transition(event: .cancel)
            _ = launchGateMachine.transition(event: .reset)
            lastLaunchErrorMessage = nil
            logApp(.info, "Reset active conflict-check gate after invalidation (\(reason.rawValue))")
        case .runningDiagnostics:
            launchTask?.cancel()
            launchTask = nil
            pendingLaunchSourceApp = nil
            _ = launchGateMachine.transition(event: .cancel)
            _ = launchGateMachine.transition(event: .reset)
            lastLaunchErrorMessage = nil
            logApp(.info, "Reset active diagnostics gate after invalidation (\(reason.rawValue))")
        case .blocked:
            pendingLaunchSourceApp = nil
            _ = launchGateMachine.transition(event: .reset)
            lastLaunchErrorMessage = nil
        case .idle, .readyToExec:
            pendingLaunchSourceApp = nil
        }
        detailsDisclosure = .collapsed
    }

    // MARK: - App Discovery & Installation

    public func rescanInstalledApps() {
        guard enableIO else {
            flashRescanConfirmed()
            return
        }
        refreshInstalledAppsSilently()
        logApp(.info, "Rescanned installed Antigravity apps (count=\(discoveredApps.count))")
        flashRescanConfirmed()
    }

    private func refreshInstalledAppsSilently() {
        let found = AppDiscovery.discoverAntigravityApps()
        discoveredApps = found
        discoveredAgyCLI = AgyCLIDiscovery.discover()
        if let saved = proxyHub.config.selectedSourceAppPath,
           !found.contains(where: { $0.path == saved }) {
            proxyHub.config.selectedSourceAppPath = found.first?.path
        }
    }

    // MARK: - Antigravity CLI (`agy`) Terminal Login & Launch

    public func agyCLILaunchPlan() throws -> AgyCLILaunchPlan {
        let executablePath = discoveredAgyCLI?.path ?? "agy"
        return try AgyCLILauncher.buildLaunchPlan(
            executablePath: executablePath,
            config: proxyHub.config
        )
    }

    public func launchAgyCLIInTerminal(l10n: L10n? = nil) {
        let activeL10n = resolveL10n(l10n)
        lastAgyCLIErrorMessage = nil

        guard let discoveredAgyCLI else {
            lastAgyCLIErrorMessage = activeL10n.agAgyNotDetected
            return
        }

        let plan: AgyCLILaunchPlan
        do {
            plan = try AgyCLILauncher.buildLaunchPlan(
                executablePath: discoveredAgyCLI.path,
                config: proxyHub.config
            )
        } catch {
            let message = error.localizedDescription
            lastAgyCLIErrorMessage = message
            logApp(.error, "Failed preparing agy terminal launch plan: \(message)")
            return
        }

        guard enableIO || agyTerminalOpener != nil else {
            flashAgyCLIFeedback(.launched)
            return
        }

        agyCLIFeedback = .launching
        agyLaunchTask?.cancel()
        agyLaunchGeneration &+= 1
        let expectedGeneration = agyLaunchGeneration
        let opener = agyTerminalOpener
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.agyLaunchGeneration == expectedGeneration {
                    self.agyLaunchTask = nil
                    self.setManagedTask(nil, for: .agyLaunch)
                }
            }
            do {
                _ = try await AgyCLILauncher.openInTerminal(
                    plan: plan,
                    terminalOpener: opener
                )
                guard self.agyLaunchGeneration == expectedGeneration else { return }
                guard !Task.isCancelled else {
                    self.agyCLIFeedback = .idle
                    return
                }
                self.lastAgyCLIErrorMessage = nil
                self.flashAgyCLIFeedback(.launched)
                HimalayaHaptics.success()
                self.logApp(.info, "Opened Terminal for agy CLI login/launch (\(plan.routeSummary))")
                HimalayaToastCenter.shared.show(
                    activeL10n.agAgyTerminalLaunchedToast,
                    tone: .success,
                    deduplicationKey: "antigravity.agy.launch"
                )
            } catch is CancellationError {
                guard self.agyLaunchGeneration == expectedGeneration else { return }
                self.agyCLIFeedback = .idle
            } catch {
                guard self.agyLaunchGeneration == expectedGeneration else { return }
                self.agyCLIFeedback = .idle
                if Task.isCancelled {
                    return
                }
                let message = error.localizedDescription
                self.lastAgyCLIErrorMessage = message
                self.logApp(.error, "Failed opening Terminal for agy CLI: \(message)")
            }
        }
        agyLaunchTask = task
        setManagedTask(task, for: .agyLaunch)
    }

    public func copyAgyCLICommand(l10n: L10n? = nil) {
        let activeL10n = resolveL10n(l10n)
        lastAgyCLIErrorMessage = nil
        do {
            let plan = try agyCLILaunchPlan()
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(plan.shellCommand, forType: .string)
            flashAgyCLIFeedback(.copied)
            HimalayaToastCenter.shared.show(
                activeL10n.copiedToast,
                tone: .success,
                deduplicationKey: "antigravity.agy.copied"
            )
        } catch {
            lastAgyCLIErrorMessage = error.localizedDescription
        }
    }

    private func flashAgyCLIFeedback(_ state: AgyCLILaunchFeedback) {
        agyFeedbackResetTask?.cancel()
        agyCLIFeedback = state
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(1200))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.agyFeedbackResetTask = nil
            self.setManagedTask(nil, for: .agyFeedbackReset)
            if self.agyCLIFeedback == state {
                self.agyCLIFeedback = .idle
            }
        }
        agyFeedbackResetTask = task
        setManagedTask(task, for: .agyFeedbackReset)
    }

    private func flashRescanConfirmed() {
        rescanResetTask?.cancel()
        rescanFeedback = .confirmed
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(1200))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.rescanResetTask = nil
            self.setManagedTask(nil, for: .rescanReset)
            self.rescanFeedback = .idle
        }
        rescanResetTask = task
        setManagedTask(task, for: .rescanReset)
    }

    public func openOfficialDownload() {
        systemBridge.openExternalURL(AntigravityInstaller.officialDownloadURL)
    }

    public func installWithHomebrew() {
        guard homebrewAvailable, !isBusy else { return }
        lastLaunchErrorMessage = nil
        homebrewState = .installing
        let configSnapshot = proxyHub.config
        let installer = homebrewInstaller
        logApp(.info, "Starting Homebrew cask installation for antigravity")

        homebrewTask?.cancel()
        homebrewGeneration &+= 1
        let expectedGeneration = homebrewGeneration
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.homebrewGeneration == expectedGeneration {
                    self.homebrewTask = nil
                    self.setManagedTask(nil, for: .homebrew)
                }
            }
            do {
                try await installer(configSnapshot)
                guard self.homebrewGeneration == expectedGeneration else { return }
                guard !Task.isCancelled else {
                    self.homebrewState = .idle
                    return
                }
                self.homebrewState = .idle
                self.refreshInstalledAppsSilently()
                HimalayaHaptics.success()
                self.logApp(.info, "Homebrew install finished (discoveredApps=\(self.discoveredApps.count))")
            } catch is CancellationError {
                guard self.homebrewGeneration == expectedGeneration else { return }
                self.homebrewState = .idle
                self.logApp(.info, "Homebrew installation cancelled")
            } catch {
                guard self.homebrewGeneration == expectedGeneration else { return }
                if Task.isCancelled {
                    self.homebrewState = .idle
                    self.logApp(.info, "Homebrew installation cancelled")
                    return
                }
                let message = error.localizedDescription
                self.homebrewState = .failed(message)
                self.lastLaunchErrorMessage = message
                self.logApp(.error, "Homebrew installation failed: \(message)")
            }
        }
        homebrewTask = task
        setManagedTask(task, for: .homebrew)
    }

    public func cancelHomebrewInstall() {
        guard homebrewState == .installing else { return }
        homebrewGeneration &+= 1
        homebrewTask?.cancel()
        homebrewTask = nil
        setManagedTask(nil, for: .homebrew)
        homebrewState = .idle
        logApp(.info, "Cancelled Homebrew installation")
    }

    // MARK: - Network Diagnostics (Explicit NetworkDiagnosticsMachine)

    public func runNetworkDiagnostics(l10n: L10n? = nil) {
        guard !launchGateMachine.isBusy else { return }
        if case .blocked = launchGateMachine.state {
            launchGateMachine.transition(event: .reset)
            lastLaunchErrorMessage = nil
        }
        _ = startDiagnostics(trigger: .manual, l10n: l10n)
    }

    public func cancelNetworkDiagnostics() {
        guard diagnosticsMachine.isRunning else { return }
        let effects = diagnosticsMachine.transition(.requestCancel)
        for effect in effects {
            if case .cancelExecution(let runID) = effect {
                cancelDiagnosticsTask(for: runID)
            }
        }
    }

    public func toggleNetworkDiagnostics(l10n: L10n? = nil) {
        if diagnosticsMachine.isRunning {
            if launchGateMachine.activeDiagnosticsRunID != nil {
                cancelLaunch()
            } else {
                cancelNetworkDiagnostics()
            }
        } else if !diagnosticsMachine.isCanceling {
            runNetworkDiagnostics(l10n: l10n)
        }
    }

    @discardableResult
    private func startDiagnostics(
        trigger: DiagnosticRunTrigger,
        targetApp: DiscoveredApp? = nil,
        l10n: L10n?
    ) -> UInt64? {
        guard !diagnosticsMachine.isBusy else { return nil }
        let activeL10n = resolveL10n(l10n)
        let effects = diagnosticsMachine.transition(.start(trigger: trigger))

        var startedRunID: UInt64?
        for effect in effects {
            if case .beginExecution(let runID, _) = effect {
                startedRunID = runID
            }
        }
        guard let runID = startedRunID else { return nil }

        detailsDisclosure = .collapsed
        let selectedApp = targetApp ?? selectedSourceApp
        let context = NetworkDiagnosticsContext(
            config: proxyHub.config,
            sourceAppURL: selectedApp?.url,
            sourceBundleIdentifier: selectedApp?.bundleIdentifier,
            managedPID: processState.pid
        )
        let service = diagnosticsService

        diagnosticsTask?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.diagnosticsMachine.activeRunID == runID || !self.diagnosticsMachine.isBusy {
                    self.diagnosticsTask = nil
                    self.setManagedTask(nil, for: .diagnostics)
                }
            }
            do {
                let output = try await service.runDiagnostics(
                    context: context,
                    onProbeStarted: { @Sendable probe in
                        await MainActor.run { [weak self] in
                            _ = self?.diagnosticsMachine.transition(.probeStarted(runID: runID, probe: probe))
                        }
                    },
                    onProbeCompleted: { @Sendable result in
                        await MainActor.run { [weak self] in
                            _ = self?.diagnosticsMachine.transition(.probeCompleted(runID: runID, result: result))
                        }
                    }
                )

                if Task.isCancelled {
                    self.settleCancelledDiagnostics(runID: runID)
                    return
                }

                // Strictly enforce the 5-probe callback protocol (zero silent row backfill):
                // `finishRun` rejects incomplete runs and keeps `.running`, which we detect and
                // recover cleanly to prevent any permanent `.running` deadlock.
                let finishEffects = self.diagnosticsMachine.transition(
                    .finishRun(
                        runID: runID,
                        endpointSummary: output.endpointSummary,
                        elapsedMs: output.elapsedMs
                    )
                )

                if self.diagnosticsMachine.isRunning && self.diagnosticsMachine.activeRunID == runID {
                    let completedCount = self.diagnosticsMachine.state.completedProbeCount
                    let violationMessage =
                        "Diagnostics service protocol violation: run #\(runID) completed only \(completedCount)/\(NetworkDiagnosticsMachine.probeCount) probes before finishing"
                    self.logApp(.error, category: .diagnostics, violationMessage)
                    Self.logger.error("\(violationMessage, privacy: .public)")

                    let wasGateWaiting = self.launchGateMachine.activeDiagnosticsRunID == runID
                    if wasGateWaiting {
                        self.pendingLaunchSourceApp = nil
                        let blockedEffects = self.launchGateMachine.transition(
                            event: .diagnosticsBlocked(runID: runID, reason: .internetFailed)
                        )
                        self.processLaunchGateEffects(
                            blockedEffects,
                            sourceApp: nil,
                            restrictedWarning: false,
                            l10n: activeL10n
                        )
                    }

                    _ = self.diagnosticsMachine.transition(.requestCancel)
                    self.settleCancelledDiagnostics(runID: runID)

                    if self.lastLaunchErrorMessage == nil {
                        self.lastLaunchErrorMessage = activeL10n.gateBlockedReason(
                            .internetFailed,
                            host: self.proxyHub.config.formattedHostForURL,
                            port: self.proxyHub.config.effectiveSocksPort
                        )
                    }
                    return
                }

                self.handleDiagnosticsEffects(finishEffects, l10n: activeL10n)
            } catch is CancellationError {
                self.settleCancelledDiagnostics(runID: runID)
            } catch {
                self.logApp(.error, category: .diagnostics, "Unexpected diagnostics execution error: \(error.localizedDescription)")
                if self.diagnosticsMachine.isRunning && self.diagnosticsMachine.activeRunID == runID {
                    _ = self.diagnosticsMachine.transition(.requestCancel)
                }
                self.settleCancelledDiagnostics(runID: runID)
                self.lastLaunchErrorMessage = error.localizedDescription
            }
        }
        diagnosticsTask = task
        setManagedTask(task, for: .diagnostics)

        return runID
    }

    private func cancelDiagnosticsTask(for runID: UInt64) {
        if let task = diagnosticsTask {
            task.cancel()
        } else {
            settleCancelledDiagnostics(runID: runID)
        }
    }

    private func settleCancelledDiagnostics(runID: UInt64) {
        let effects = diagnosticsMachine.transition(.cancelSettled(runID: runID))
        for effect in effects {
            if case .notifyCancelled(let cancelledRunID) = effect {
                logApp(.info, category: .diagnostics, "Diagnostics session #\(cancelledRunID) cancelled")
                if launchGateMachine.activeDiagnosticsRunID == cancelledRunID {
                    pendingLaunchSourceApp = nil
                    _ = launchGateMachine.transition(event: .cancel)
                    _ = launchGateMachine.transition(event: .reset)
                }
            }
        }
    }

    private func handleDiagnosticsEffects(_ effects: [NetworkDiagnosticsMachine.Effect], l10n: L10n) {
        for effect in effects {
            switch effect {
            case .notifyVerdict(let runID, let result):
                lastDiagnosticsCompletedAt = Date()
                handleCompletedDiagnosticsVerdict(runID: runID, result: result, l10n: l10n)
            case .notifyCancelled(let runID):
                if launchGateMachine.activeDiagnosticsRunID == runID {
                    pendingLaunchSourceApp = nil
                    _ = launchGateMachine.transition(event: .cancel)
                    _ = launchGateMachine.transition(event: .reset)
                }
            case .none, .beginExecution, .cancelExecution:
                break
            }
        }
    }

    private func handleCompletedDiagnosticsVerdict(
        runID: UInt64,
        result: DiagnosticSessionResult,
        l10n: L10n
    ) {
        guard launchGateMachine.activeDiagnosticsRunID == runID else {
            return
        }

        let verifiedSourceApp = pendingLaunchSourceApp
        pendingLaunchSourceApp = nil

        switch result.verdict {
        case .ready:
            let gateEffects = launchGateMachine.transition(event: .diagnosticsPassed(runID: runID))
            processLaunchGateEffects(gateEffects, sourceApp: verifiedSourceApp, restrictedWarning: false, l10n: l10n)

        case .restricted:
            let gateEffects = launchGateMachine.transition(event: .diagnosticsPassed(runID: runID))
            processLaunchGateEffects(gateEffects, sourceApp: verifiedSourceApp, restrictedWarning: true, l10n: l10n)

        case .blocked(let reason):
            let gateEffects = launchGateMachine.transition(
                event: .diagnosticsBlocked(runID: runID, reason: reason)
            )
            processLaunchGateEffects(gateEffects, sourceApp: nil, restrictedWarning: false, l10n: l10n)
        }
    }

    // MARK: - Compliant Direct Launch (Explicit LaunchGateMachine + DirectLaunchProcessState)

    public func launchAntigravity(l10n: L10n? = nil) {
        let activeL10n = resolveL10n(l10n)
        guard let sourceApp = selectedSourceApp else { return }
        guard !isBusy, !processState.isRunning else { return }

        lastLaunchErrorMessage = nil
        let requireDiagnostics = preLaunchGateEnabled
        let effects = launchGateMachine.transition(event: .startLaunch(requireDiagnostics: requireDiagnostics))
        guard effects.contains(.checkSingleInstanceConflict) else { return }

        launchEpoch &+= 1
        let expectedEpoch = launchEpoch
        pendingLaunchSourceApp = sourceApp

        let detector = conflictDetector
        let trackedPID = processState.pid

        launchTask?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.launchEpoch == expectedEpoch {
                    self.launchTask = nil
                    self.setManagedTask(nil, for: .launch)
                }
            }

            let conflictResult = detector.detect(source: sourceApp, managedPID: trackedPID)
            guard !Task.isCancelled,
                  self.launchEpoch == expectedEpoch,
                  self.launchGateMachine.state == .checkingConflict else {
                return
            }

            switch conflictResult.status {
            case .externalConflict(let detail):
                self.pendingLaunchSourceApp = nil
                self.logApp(.warning, "Blocked launch: external original Antigravity running (\(detail.summary))")
                let blockedEffects = self.launchGateMachine.transition(event: .conflictDetected)
                self.processLaunchGateEffects(blockedEffects, sourceApp: nil, restrictedWarning: false, l10n: activeL10n)

            case .managedInstanceRunning(let pid):
                self.pendingLaunchSourceApp = nil
                self.processState = .running(pid: pid)
                _ = self.launchGateMachine.transition(event: .reset)
                self.logApp(.info, "Managed Antigravity instance already running (PID \(pid))")

            case .clear:
                if requireDiagnostics {
                    guard let diagRunID = self.startDiagnostics(
                        trigger: .preLaunchGate,
                        targetApp: sourceApp,
                        l10n: activeL10n
                    ) else {
                        self.pendingLaunchSourceApp = nil
                        _ = self.launchGateMachine.transition(event: .cancel)
                        _ = self.launchGateMachine.transition(event: .reset)
                        return
                    }
                    let gateEffects = self.launchGateMachine.transition(
                        event: .conflictCleared(requireDiagnostics: true, diagnosticsRunID: diagRunID)
                    )
                    self.processLaunchGateEffects(gateEffects, sourceApp: sourceApp, restrictedWarning: false, l10n: activeL10n)
                } else {
                    self.pendingLaunchSourceApp = nil
                    let gateEffects = self.launchGateMachine.transition(
                        event: .conflictCleared(requireDiagnostics: false, diagnosticsRunID: 0)
                    )
                    self.processLaunchGateEffects(gateEffects, sourceApp: sourceApp, restrictedWarning: false, l10n: activeL10n)
                }
            }
        }
        launchTask = task
        setManagedTask(task, for: .launch)
    }

    public func cancelLaunch() {
        switch launchGateMachine.state {
        case .checkingConflict:
            launchEpoch &+= 1
            pendingLaunchSourceApp = nil
            launchTask?.cancel()
            launchTask = nil
            _ = launchGateMachine.transition(event: .cancel)
            _ = launchGateMachine.transition(event: .reset)
            logApp(.info, "Cancelled launch during single-instance conflict check")

        case .runningDiagnostics:
            launchEpoch &+= 1
            pendingLaunchSourceApp = nil
            let effects = launchGateMachine.transition(event: .cancel)
            for effect in effects {
                if case .cancelDiagnostics = effect {
                    cancelNetworkDiagnostics()
                }
            }
            _ = launchGateMachine.transition(event: .reset)
            logApp(.info, "Cancelled launch during pre-launch diagnostics")

        case .idle, .readyToExec, .blocked:
            break
        }
    }

    public func toggleLaunch(l10n: L10n? = nil) {
        if launchGateMachine.isBusy {
            cancelLaunch()
        } else {
            launchAntigravity(l10n: l10n)
        }
    }

    private func processLaunchGateEffects(
        _ effects: [LaunchGateMachine.Effect],
        sourceApp: DiscoveredApp?,
        restrictedWarning: Bool,
        l10n: L10n
    ) {
        for effect in effects {
            switch effect {
            case .execTarget:
                guard let sourceApp else {
                    logApp(.warning, "Aborted direct launch: conflict-verified target app snapshot was invalidated")
                    _ = launchGateMachine.transition(event: .reset)
                    return
                }
                executeDirectLaunch(sourceApp: sourceApp, restrictedWarning: restrictedWarning, l10n: l10n)

            case .reportBlocked(let reason):
                if reason == .cancelled {
                    lastLaunchErrorMessage = nil
                } else {
                    let host = proxyHub.config.formattedHostForURL
                    let port = proxyHub.config.effectiveSocksPort
                    lastLaunchErrorMessage = l10n.gateBlockedReason(reason, host: host, port: port)
                }

            case .cancelDiagnostics:
                cancelNetworkDiagnostics()

            case .none, .checkSingleInstanceConflict, .triggerDiagnostics:
                break
            }
        }
    }

    private func executeDirectLaunch(
        sourceApp: DiscoveredApp,
        restrictedWarning: Bool,
        l10n: L10n
    ) {
        processState = .launching
        let engine = DirectOriginalEngine()

        let plan: LaunchPlan
        do {
            plan = try engine.prepareLaunchPlan(sourceAppURL: sourceApp.url, config: proxyHub.config)
        } catch {
            processState = .notRunning
            _ = launchGateMachine.transition(event: .reset)
            let message = error.localizedDescription
            lastLaunchErrorMessage = message
            logApp(.error, "Failed preparing direct launch plan: \(message)")
            return
        }

        guard enableIO else {
            processState = .notRunning
            _ = launchGateMachine.transition(event: .reset)
            return
        }

        let process = Process()
        process.executableURL = plan.executableURL
        process.arguments = plan.arguments
        process.environment = DirectOriginalEngine.applyEnvironment(
            plan.environment,
            for: proxyHub.config,
            to: ProcessInfo.processInfo.environment
        )

        process.terminationHandler = { [weak self] terminated in
            let exitedPID = terminated.processIdentifier
            let exitCode = terminated.terminationStatus
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.processState == .running(pid: exitedPID) {
                    self.processState = .notRunning
                }
                self.logApp(.info, "Direct-launched Antigravity process exited (PID \(exitedPID), status \(exitCode))")
            }
        }

        do {
            try process.run()
            let pid = process.processIdentifier
            processState = .running(pid: pid)
            _ = launchGateMachine.transition(event: .reset)
            lastLaunchErrorMessage = nil
            HimalayaHaptics.success()

            logApp(
                .info,
                "Launched original Antigravity directly (PID \(pid), endpoint=\(proxyHub.endpointDisplayString()), restricted=\(restrictedWarning))"
            )

            if restrictedWarning {
                HimalayaToastCenter.shared.show(
                    l10n.agLaunchedRestrictedToast,
                    tone: .warning,
                    deduplicationKey: "antigravity.launch.result"
                )
            } else {
                HimalayaToastCenter.shared.show(
                    l10n.agLaunchedToast,
                    tone: .success,
                    deduplicationKey: "antigravity.launch.result"
                )
            }
        } catch {
            processState = .notRunning
            _ = launchGateMachine.transition(event: .reset)
            let message = error.localizedDescription
            lastLaunchErrorMessage = message
            logApp(.error, "Failed spawning original Antigravity binary: \(message)")
        }
    }

    // MARK: - Presentation & Diagnostics Export Helpers

    public func toggleEgressIPMask() {
        egressIPMaskState = egressIPMaskState.isRevealed ? .masked : .revealed
    }

    public func openTechnicalDetails() {
        guard hasTechnicalDetails else { return }
        detailsDisclosure = .expanded
    }

    public func toggleTechnicalDetails() {
        guard hasTechnicalDetails else {
            detailsDisclosure = .collapsed
            return
        }
        detailsDisclosure = detailsDisclosure == .expanded ? .collapsed : .expanded
    }

    public func formattedTechnicalDetails() -> String {
        guard let result = diagnosticsMachine.latestResult else { return "" }
        var sections: [String] = []
        for row in result.rows where !row.detailLines.isEmpty {
            let header = "[\(row.probe.rawValue + 1)] \(row.probe) (\(row.severity.rawValue))"
            let body = row.detailLines.joined(separator: "\n  ")
            sections.append("\(header)\n  \(body)")
        }
        return sections.joined(separator: "\n\n")
    }

    public func formattedDiagnosticSummary(l10n: L10n) -> String {
        guard let result = diagnosticsMachine.latestResult else { return "" }
        let timeStr = lastDiagnosticsCompletedAt.map(ProxyHubViewModel.formatProbeTimestamp) ?? "—"
        let durationStr = Self.formatDuration(result.elapsedMs)
        let verdictLabel: String = switch result.verdict {
        case .ready: l10n.diagVerdictReady
        case .restricted: l10n.diagVerdictRestricted
        case .blocked: l10n.diagVerdictBlocked
        }

        var lines: [String] = [
            "Himalaya · \(l10n.sectionNetworkDiagnostics) · \(timeStr)",
            "\(verdictLabel) · \(durationStr) · \(result.endpointSummary)"
        ]

        for row in result.rows {
            let mark: String = switch row.severity {
            case .pass: "✓"
            case .warn: "⚠"
            case .fail: "✗"
            case .skipped: "–"
            }
            var detail = row.summary
            if let ip = row.egressIP {
                let displayedIP = egressIPMaskState.isRevealed ? ip : NetworkDiagnosticsService.maskEgressIP(ip)
                detail += " · \(displayedIP)"
            }
            lines.append("\(row.probe.rawValue + 1). \(l10n.diagProbeTitle(row.probe)) — \(mark) \(detail)")
        }
        return lines.joined(separator: "\n")
    }

    public func launchParametersSummary(l10n: L10n) -> String {
        do {
            let params = try DirectOriginalEngine.buildLaunchParameters(config: proxyHub.config)
            let firstArg = params.arguments.first ?? ""
            let extraCount = max(0, params.arguments.count - 1)
            return "\(firstArg) · \(l10n.agArgumentsSummary(extraArgCount: extraCount, envCount: params.environment.count))"
        } catch {
            return error.localizedDescription
        }
    }

    public nonisolated static func formatDuration(_ ms: Int) -> String {
        if ms >= 1000 {
            return String(format: "%.1f s", locale: Locale(identifier: "en_US_POSIX"), Double(ms) / 1000.0)
        }
        return "\(ms) ms"
    }
}
